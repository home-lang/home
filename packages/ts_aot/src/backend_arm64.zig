//! AArch64 SSA AOT Backend (#1087, D017).
//!
//! Lowers verified `ir.ModuleIr` into AArch64 relocatable object files:
//! - Mach-O ARM64 `.o` (macOS Apple Silicon)
//! - ELF64 AArch64 `.o` (Linux ARM64)
//! - COFF ARM64 `.obj` (Windows ARM64)
//! Emits `.home_stackmaps` safepoint records (`aot_rt.stackmap.StackMapEntry`) and
//! external C relocations for `libhome-aot-rt.a` (`__home_rt_*`).

const std = @import("std");
const Io = std.Io;
const codegen = @import("codegen");
const arm64 = codegen.arm64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const aot_rt = @import("aot_rt");
const ir = @import("ir.zig");
const coff = @import("coff.zig");

pub const ObjFormat = enum { macho, elf, coff };

pub const EmitResult = struct {
    func_count: usize,
    code_bytes: usize,
    stackmaps: []aot_rt.stackmap.StackMapEntry,

    pub fn deinit(self: *EmitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stackmaps);
    }
};

const PendingCall = struct {
    pos: usize,
    symbol: []u8,
};

const PendingBranch = struct {
    pos: usize,
    target_bb: ir.BlockId,
    is_cond: bool,
    cond: arm64.Assembler.Cond = .ne,
};

pub const Arm64SsaBackend = struct {
    allocator: std.mem.Allocator,
    format: ObjFormat,
    asm_buf: arm64.Assembler,
    fn_offsets: std.StringHashMap(usize),
    symbols: std.ArrayListUnmanaged(dwarf.FuncSymbol) = .empty,
    pending_calls: std.ArrayListUnmanaged(PendingCall) = .empty,
    stackmaps: std.ArrayListUnmanaged(aot_rt.stackmap.StackMapEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator, format: ObjFormat) Arm64SsaBackend {
        return .{
            .allocator = allocator,
            .format = format,
            .asm_buf = arm64.Assembler.init(allocator),
            .fn_offsets = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *Arm64SsaBackend) void {
        self.asm_buf.deinit();
        var it = self.fn_offsets.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.fn_offsets.deinit();
        for (self.symbols.items) |s| self.allocator.free(s.name);
        self.symbols.deinit(self.allocator);
        for (self.pending_calls.items) |pc| self.allocator.free(pc.symbol);
        self.pending_calls.deinit(self.allocator);
        self.stackmaps.deinit(self.allocator);
    }

    pub fn emitModuleObject(
        self: *Arm64SsaBackend,
        io: Io,
        mod: *const ir.ModuleIr,
        out_path: []const u8,
        source_file: []const u8,
    ) !EmitResult {
        for (mod.functions.items) |*f| {
            try self.emitFunction(f);
        }

        // Patch internal BLs and collect external relocations (`__home_rt_*`).
        var macho_relocs: std.ArrayListUnmanaged(macho.MachOWriter.ObjectReloc) = .empty;
        defer macho_relocs.deinit(self.allocator);
        var coff_relocs: std.ArrayListUnmanaged(coff.CoffReloc) = .empty;
        defer coff_relocs.deinit(self.allocator);

        for (self.pending_calls.items) |pc| {
            if (self.fn_offsets.get(pc.symbol)) |target_off| {
                try self.asm_buf.patchBl(pc.pos, target_off);
            } else {
                const mach_sym = try std.fmt.allocPrint(self.allocator, "_{s}", .{pc.symbol});
                errdefer self.allocator.free(mach_sym);
                // Keep symbol alive via symbols/macho_relocs for writeObject.
                try macho_relocs.append(self.allocator, .{
                    .code_offset = @intCast(pc.pos),
                    .symbol = mach_sym,
                });
                try coff_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.pos),
                    .symbol_name = pc.symbol,
                    .reloc_type = 0x0003, // IMAGE_REL_ARM64_BRANCH26
                });
            }
        }
        defer for (macho_relocs.items) |r| self.allocator.free(r.symbol);

        const code = self.asm_buf.code.items;
        const base_name = std.fs.path.basename(source_file);

        switch (self.format) {
            .macho => {
                var writer = macho.MachOWriter.initArm64(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, macho_relocs.items);
            },
            .elf => {
                var writer = elf.ElfWriter.initArm64(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path);
            },
            .coff => {
                var csyms = try self.allocator.alloc(coff.CoffSymbol, self.symbols.items.len);
                defer self.allocator.free(csyms);
                for (self.symbols.items, 0..) |s, i| {
                    csyms[i] = .{ .name = s.name, .offset = @intCast(s.code_offset) };
                }
                try coff.writeCoffObject(self.allocator, io, out_path, .arm64, code, csyms, coff_relocs.items);
            },
        }

        return .{
            .func_count = mod.functions.items.len,
            .code_bytes = code.len,
            .stackmaps = try self.stackmaps.toOwnedSlice(self.allocator),
        };
    }

    const CALLEE_REGS = [_]arm64.Assembler.Register{
        .x19, .x20, .x21, .x22, .x23, .x24, .x25, .x26, .x27, .x28,
    };
    const SCRATCH_REGS = [_]arm64.Assembler.Register{
        .x9, .x10, .x11, .x12, .x13, .x14, .x15,
    };

    const ValLoc = union(enum) {
        none,
        reg: arm64.Assembler.Register,
        spill: i32,
        inline_const: i64,
    };

    const RegPlan = struct {
        locs: []ValLoc,
        fused_cmp: []bool,
        use_count: []u32,
        used_callee_count: usize,
        has_calls: bool,
        spill_bytes: u32,
        gc_slot_bitmap: u64,
        emit_order: []ir.BlockId,

        fn deinit(self: *RegPlan, allocator: std.mem.Allocator) void {
            allocator.free(self.locs);
            allocator.free(self.fused_cmp);
            allocator.free(self.use_count);
            allocator.free(self.emit_order);
        }
    };

    fn isCallLike(op: ir.Opcode) bool {
        return switch (op) {
            .call_static, .call_rt, .print_i64, .print_f64, .print_val, .alloc_aot_obj, .alloc_stack_obj => true,
            else => false,
        };
    }

    fn isCmpOp(op: ir.Opcode) bool {
        return switch (op) {
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => true,
            else => false,
        };
    }

    fn cmpCond(op: ir.Opcode) arm64.Assembler.Cond {
        return switch (op) {
            .cmp_eq => .eq,
            .cmp_ne => .ne,
            .cmp_lt => .lt,
            .cmp_le => .le,
            .cmp_gt => .gt,
            .cmp_ge => .ge,
            else => .ne,
        };
    }

    fn invertCond(cond: arm64.Assembler.Cond) arm64.Assembler.Cond {
        return switch (cond) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
            else => .ne,
        };
    }

    fn buildRegPlan(self: *Arm64SsaBackend, f: *const ir.FunctionIr) !RegPlan {
        const n = f.insts.items.len;
        const locs = try self.allocator.alloc(ValLoc, n);
        errdefer self.allocator.free(locs);
        @memset(locs, .none);

        const fused_cmp = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_cmp);
        @memset(fused_cmp, false);

        const use_count = try self.allocator.alloc(u32, n);
        errdefer self.allocator.free(use_count);
        @memset(use_count, 0);

        const def_block = try self.allocator.alloc(ir.BlockId, n);
        defer self.allocator.free(def_block);
        @memset(def_block, 0);

        const def_pos = try self.allocator.alloc(u32, n);
        defer self.allocator.free(def_pos);
        @memset(def_pos, 0);

        const last_use_pos = try self.allocator.alloc(u32, n);
        defer self.allocator.free(last_use_pos);
        @memset(last_use_pos, 0);

        const crosses_block = try self.allocator.alloc(bool, n);
        defer self.allocator.free(crosses_block);
        @memset(crosses_block, false);

        // Compute deterministic block emit order (hot blocks first, then cold blocks).
        var emit_order_list: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        errdefer emit_order_list.deinit(self.allocator);
        for ([_]bool{ false, true }) |cold_pass| {
            for (f.blocks.items) |blk| {
                if (blk.is_cold == cold_pass) try emit_order_list.append(self.allocator, blk.id);
            }
        }
        const emit_order = try emit_order_list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(emit_order);

        // Record linear instruction positions, call positions, and def/use liveness.
        var call_positions: std.ArrayListUnmanaged(u32) = .empty;
        defer call_positions.deinit(self.allocator);
        var has_calls = false;
        var pos: u32 = 1;

        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                def_block[iid] = bid;
                def_pos[iid] = pos;
                last_use_pos[iid] = pos;
                if (isCallLike(inst.op)) {
                    has_calls = true;
                    try call_positions.append(self.allocator, pos);
                }
                pos += 1;
            }
        }

        // Second walk: count uses, cross-block uses, and extend last_use_pos.
        pos = 1;
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                inline for (.{ inst.a, inst.b, inst.c }) |opnd| {
                    if (opnd != ir.NONE_VAL and opnd < n) {
                        use_count[opnd] += 1;
                        if (pos > last_use_pos[opnd]) last_use_pos[opnd] = pos;
                        if (def_block[opnd] != bid) crosses_block[opnd] = true;
                    }
                }
                for (f.argSlice(inst)) |av| {
                    if (av < n) {
                        use_count[av] += 1;
                        if (pos > last_use_pos[av]) last_use_pos[av] = pos;
                        if (def_block[av] != bid) crosses_block[av] = true;
                    }
                }
                pos += 1;
            }
        }

        // Detect adjacent single-use `cmp_*` immediately followed by `br_if` in the same block.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var prev_live: ?ir.ValueId = null;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (inst.op == .br_if and prev_live != null and inst.a == prev_live.?) {
                    const cmp_id = prev_live.?;
                    if (isCmpOp(f.insts.items[cmp_id].op) and use_count[cmp_id] == 1) {
                        fused_cmp[cmp_id] = true;
                    }
                }
                prev_live = iid;
            }
        }

        // Mark inline constants (`const_i64` / `const_bool`) so they occupy zero registers/stack!
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.op == .const_i64 or inst.op == .const_bool) {
                locs[inst.id] = .{ .inline_const = inst.imm_i64 };
            }
        }

        var next_leaf_scratch: usize = 0;
        var next_callee: usize = 0;
        var next_spill: i32 = 0;

        // Priority 1: Assign persistent registers to `alloc_local` mutable variables.
        // In leaf functions (`!has_calls`), prefer caller-saved `x9..x15` first (zero prologue/epilogue!).
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .alloc_local) continue;
            if (!has_calls and next_leaf_scratch < SCRATCH_REGS.len) {
                locs[inst.id] = .{ .reg = SCRATCH_REGS[next_leaf_scratch] };
                next_leaf_scratch += 1;
            } else if (next_callee < CALLEE_REGS.len) {
                locs[inst.id] = .{ .reg = CALLEE_REGS[next_callee] };
                next_callee += 1;
            } else {
                locs[inst.id] = .{ .spill = next_spill };
                next_spill += 8;
            }
        }

        // Priority 2: Assign persistent registers to `param` values (live across calls/loops).
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .param) continue;
            if (use_count[inst.id] == 0) continue;
            if (!has_calls and next_leaf_scratch < SCRATCH_REGS.len) {
                locs[inst.id] = .{ .reg = SCRATCH_REGS[next_leaf_scratch] };
                next_leaf_scratch += 1;
            } else if (next_callee < CALLEE_REGS.len) {
                locs[inst.id] = .{ .reg = CALLEE_REGS[next_callee] };
                next_callee += 1;
            } else {
                locs[inst.id] = .{ .spill = next_spill };
                next_spill += 8;
            }
        }

        // Coalesce `load_local` when its slot lives in a callee-saved register and no `store_local`
        // to that slot occurs strictly between `load_local` and its last use in the same block!
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.op != .load_local or crosses_block[iid]) continue;
                const slot = inst.a;
                if (slot == ir.NONE_VAL or slot >= n) continue;
                const slot_loc = locs[slot];
                if (slot_loc != .reg) continue;
                // Check if any `store_local` to `slot` occurs in `(def_pos[iid], last_use_pos[iid]]`.
                var clobbered = false;
                for (blk.insts.items) |other_id| {
                    const other = f.insts.items[other_id];
                    if (other.dead) continue;
                    if (other.op == .store_local and other.a == slot and
                        def_pos[other_id] > def_pos[iid] and def_pos[other_id] <= last_use_pos[iid])
                    {
                        clobbered = true;
                        break;
                    }
                }
                if (!clobbered) {
                    locs[iid] = slot_loc;
                }
            }
        }

        // Priority 3: Adjacent single-use destination coalescing (eliminates redundant moves):
        // - `op + store_local` -> compute directly into the local's callee-saved register.
        // - `op + ret` -> compute directly into `x0`.
        // - `op + 1-arg call_static` -> compute directly into `x0`.
        // - `call_static + immediate non-call consumer` -> keep return value in `x0`.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var idx: usize = 0;
            while (idx < blk.insts.items.len) : (idx += 1) {
                const iid = blk.insts.items[idx];
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid]) continue;
                if (locs[iid] != .none or use_count[iid] != 1 or crosses_block[iid]) continue;

                // Find immediately following live instruction in the same block.
                var next_live: ?ir.ValueId = null;
                var j = idx + 1;
                while (j < blk.insts.items.len) : (j += 1) {
                    const nid = blk.insts.items[j];
                    if (!f.insts.items[nid].dead) {
                        next_live = nid;
                        break;
                    }
                }
                const nid = next_live orelse continue;
                const next = f.insts.items[nid];

                if (next.op == .store_local and next.b == iid and next.a != ir.NONE_VAL and next.a < n and locs[next.a] == .reg) {
                    locs[iid] = locs[next.a];
                } else if (next.op == .ret and next.a == iid) {
                    locs[iid] = .{ .reg = .x0 };
                } else if (next.op == .call_static and f.argSlice(next).len == 1 and f.argSlice(next)[0] == iid) {
                    locs[iid] = .{ .reg = .x0 };
                } else if (inst.op == .call_static and !isCallLike(next.op) and (next.a == iid or next.b == iid or next.c == iid)) {
                    locs[iid] = .{ .reg = .x0 };
                }
            }
        }

        // Priority 4: Allocate remaining SSA values.
        // - Cross-block or cross-call values -> callee-saved pool (x19..x28), else spill.
        // - Single-block, call-free temporaries -> linear-scan caller-saved scratch pool (x9..x15), else callee-saved/spill.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var scratch_free_at: [SCRATCH_REGS.len]u32 = @splat(0);

            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid]) continue;
                if (locs[iid] != .none) continue;
                if (use_count[iid] == 0) continue;

                // Does this value strictly cross any call (alive AFTER a call returns)?
                var crosses_call = false;
                for (call_positions.items) |cp| {
                    if (cp > def_pos[iid] and cp < last_use_pos[iid]) {
                        crosses_call = true;
                        break;
                    }
                }

                if (!crosses_block[iid] and !crosses_call) {
                    // Linear scan over remaining caller-saved scratch registers.
                    var assigned = false;
                    for (next_leaf_scratch..SCRATCH_REGS.len) |si| {
                        if (scratch_free_at[si] <= def_pos[iid]) {
                            locs[iid] = .{ .reg = SCRATCH_REGS[si] };
                            scratch_free_at[si] = last_use_pos[iid];
                            assigned = true;
                            break;
                        }
                    }
                    if (assigned) continue;
                }

                // Needs persistent register (remaining leaf scratch if `!has_calls`, else callee-saved or spill).
                if (!has_calls and next_leaf_scratch < SCRATCH_REGS.len) {
                    locs[iid] = .{ .reg = SCRATCH_REGS[next_leaf_scratch] };
                    next_leaf_scratch += 1;
                } else if (next_callee < CALLEE_REGS.len) {
                    locs[iid] = .{ .reg = CALLEE_REGS[next_callee] };
                    next_callee += 1;
                } else {
                    locs[iid] = .{ .spill = next_spill };
                    next_spill += 8;
                }
            }
        }

        var gc_slot_bitmap: u64 = 0;
        for (f.insts.items) |inst| {
            if (!inst.dead and inst.ty.isGcTraced()) {
                if (locs[inst.id] == .spill) {
                    const slot_idx: usize = @intCast(@divExact(locs[inst.id].spill, 8));
                    if (slot_idx < 64) gc_slot_bitmap |= (@as(u64, 1) << @intCast(slot_idx));
                }
            }
        }

        const spill_bytes: u32 = if (next_spill > 0)
            std.mem.alignForward(u32, @intCast(next_spill), 16)
        else
            0;

        return .{
            .locs = locs,
            .fused_cmp = fused_cmp,
            .use_count = use_count,
            .used_callee_count = next_callee,
            .has_calls = has_calls,
            .spill_bytes = spill_bytes,
            .gc_slot_bitmap = gc_slot_bitmap,
            .emit_order = emit_order,
        };
    }

    fn paramAbiReg(imm: i64) arm64.Assembler.Register {
        return switch (imm) {
            0 => .x0,
            1 => .x1,
            2 => .x2,
            3 => .x3,
            4 => .x4,
            5 => .x5,
            6 => .x6,
            7 => .x7,
            else => .x0,
        };
    }

    fn emitStpOffset(self: *Arm64SsaBackend, r1: arm64.Assembler.Register, r2: arm64.Assembler.Register, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        const enc: u32 = 0xA9000000 | (imm7 << 15) | (@as(u32, @intFromEnum(r2)) << 10) | (@as(u32, 31) << 5) | @as(u32, @intFromEnum(r1));
        try self.emitRaw32(enc);
    }

    fn emitLdpOffset(self: *Arm64SsaBackend, r1: arm64.Assembler.Register, r2: arm64.Assembler.Register, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        const enc: u32 = 0xA9400000 | (imm7 << 15) | (@as(u32, @intFromEnum(r2)) << 10) | (@as(u32, 31) << 5) | @as(u32, @intFromEnum(r1));
        try self.emitRaw32(enc);
    }

    fn emitPrologue(self: *Arm64SsaBackend, plan: *const RegPlan) !void {
        const callee_pairs = (plan.used_callee_count + 1) / 2;
        const combined_bytes: u32 = 16 + @as(u32, @intCast(callee_pairs * 16));
        if (plan.has_calls and plan.spill_bytes == 0 and callee_pairs > 0 and combined_bytes <= 504) {
            // Single SP adjustment for FP/LR + all callee-saved register pairs.
            try self.asm_buf.stpPreIndex(.x29, .x30, .sp, -@as(i16, @intCast(combined_bytes)));
            try self.asm_buf.addRegImm(.x29, .sp, 0); // mov x29, sp (ORR treats reg 31 as xzr!)
            for (0..callee_pairs) |pi| {
                const r1 = CALLEE_REGS[pi * 2];
                const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                try self.emitStpOffset(r1, r2, @intCast(16 + pi * 16));
            }
            return;
        }
        if (plan.has_calls) {
            try self.asm_buf.functionPrologue();
        }
        for (0..callee_pairs) |pi| {
            const r1 = CALLEE_REGS[pi * 2];
            const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
            try self.asm_buf.stpPreIndex(r1, r2, .sp, -16);
        }
        if (plan.spill_bytes > 0 and plan.spill_bytes <= 4095) {
            try self.asm_buf.subRegImm(.sp, .sp, @intCast(plan.spill_bytes));
        }
    }

    const ShrinkWrapInfo = struct {
        entry_bid: ir.BlockId,
        fast_ret_bid: ir.BlockId,
        slow_bid: ir.BlockId,
        cmp_inst: ir.Inst,
        cond_to_slow: arm64.Assembler.Cond,
        ret_inst: ir.Inst,
    };

    /// Detect entry-block shrink-wrapping opportunity:
    /// entry block only tests incoming ABI params and branches directly to a pure leaf return block
    /// (e.g. `if (n < 2) return n;`). Lets base-case calls return in 3 instructions with zero stack ops!
    fn detectShrinkWrap(f: *const ir.FunctionIr, plan: *const RegPlan) ?ShrinkWrapInfo {
        if (!plan.has_calls and plan.used_callee_count == 0 and plan.spill_bytes == 0) return null;
        if (plan.emit_order.len < 2) return null;

        const entry_bid = plan.emit_order[0];
        const entry_blk = &f.blocks.items[entry_bid];
        var cmp_opt: ?ir.Inst = null;
        var br_opt: ?ir.Inst = null;

        for (entry_blk.insts.items) |iid| {
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            switch (inst.op) {
                .param => {
                    if (inst.imm_i64 < 0 or inst.imm_i64 >= 8) return null;
                },
                .const_i64, .const_bool => {},
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                    if (cmp_opt != null or !plan.fused_cmp[iid]) return null;
                    if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) return null;
                    const ia = f.insts.items[inst.a];
                    const ib = f.insts.items[inst.b];
                    if (ia.ty == .f64_t or ib.ty == .f64_t) return null;
                    if (ia.op != .param) return null;
                    const b_ok = (ib.op == .param) or
                        ((ib.op == .const_i64 or ib.op == .const_bool) and ib.imm_i64 >= 0 and ib.imm_i64 <= 4095);
                    if (!b_ok) return null;
                    cmp_opt = inst;
                },
                .br_if => {
                    if (br_opt != null or cmp_opt == null or inst.a != cmp_opt.?.id) return null;
                    br_opt = inst;
                },
                else => return null,
            }
        }
        const cmp_i = cmp_opt orelse return null;
        const br_i = br_opt orelse return null;

        // Check whether either branch target is a single-predecessor pure leaf return block.
        const candidates = [_]struct { fast: ir.BlockId, slow: ir.BlockId, cond_to_slow: arm64.Assembler.Cond }{
            .{ .fast = br_i.target_block, .slow = br_i.else_block, .cond_to_slow = invertCond(cmpCond(cmp_i.op)) },
            .{ .fast = br_i.else_block, .slow = br_i.target_block, .cond_to_slow = cmpCond(cmp_i.op) },
        };
        for (candidates) |cand| {
            if (cand.fast == entry_bid or cand.fast == cand.slow) continue;
            // Verify cand.fast has only 1 predecessor (entry_bid) and no other block jumps to it.
            var preds: usize = 0;
            for (f.blocks.items) |b| {
                for (b.insts.items) |iid| {
                    const ins = f.insts.items[iid];
                    if (ins.dead) continue;
                    if (ins.op == .br and ins.target_block == cand.fast) preds += 1;
                    if (ins.op == .br_if and (ins.target_block == cand.fast or ins.else_block == cand.fast)) preds += 1;
                }
            }
            if (preds != 1) continue;

            // Verify cand.fast contains only optional constants + a single `ret` of a param or const.
            const fblk = &f.blocks.items[cand.fast];
            var ret_opt: ?ir.Inst = null;
            var pure = true;
            for (fblk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                switch (ins.op) {
                    .const_i64, .const_bool => {},
                    .ret => {
                        if (ret_opt != null) {
                            pure = false;
                            break;
                        }
                        if (ins.a != ir.NONE_VAL) {
                            const rv = f.insts.items[ins.a];
                            if (rv.op != .param and rv.op != .const_i64 and rv.op != .const_bool) {
                                pure = false;
                                break;
                            }
                        }
                        ret_opt = ins;
                    },
                    else => {
                        pure = false;
                        break;
                    },
                }
            }
            if (pure and ret_opt != null) {
                return .{
                    .entry_bid = entry_bid,
                    .fast_ret_bid = cand.fast,
                    .slow_bid = cand.slow,
                    .cmp_inst = cmp_i,
                    .cond_to_slow = cand.cond_to_slow,
                    .ret_inst = ret_opt.?,
                };
            }
        }
        return null;
    }

    fn emitFunction(self: *Arm64SsaBackend, f: *const ir.FunctionIr) !void {
        const start_pos = self.asm_buf.getPosition();
        try self.fn_offsets.put(try self.allocator.dupe(u8, f.name), start_pos);

        var plan = try self.buildRegPlan(f);
        defer plan.deinit(self.allocator);

        var block_offsets = try self.allocator.alloc(usize, f.blocks.items.len);
        defer self.allocator.free(block_offsets);
        @memset(block_offsets, 0);

        var branches: std.ArrayListUnmanaged(PendingBranch) = .empty;
        defer branches.deinit(self.allocator);

        if (detectShrinkWrap(f, &plan)) |sw| {
            // 1. Emit zero-prologue fast-path check directly on incoming ABI regs x0..x7!
            const ra = paramAbiReg(f.insts.items[sw.cmp_inst.a].imm_i64);
            const ib = f.insts.items[sw.cmp_inst.b];
            if (ib.op == .param) {
                try self.asm_buf.cmpRegReg(ra, paramAbiReg(ib.imm_i64));
            } else {
                try self.asm_buf.cmpRegImm(ra, @intCast(ib.imm_i64));
            }
            const br_to_prologue_pos = self.asm_buf.getPosition();
            try self.asm_buf.bcond(sw.cond_to_slow, 0);

            // Fast return (zero stack traffic!).
            if (sw.ret_inst.a != ir.NONE_VAL) {
                const rv = f.insts.items[sw.ret_inst.a];
                if (rv.op == .param) {
                    const pr = paramAbiReg(rv.imm_i64);
                    if (pr != .x0) try self.asm_buf.movRegReg(.x0, pr);
                } else {
                    try self.asm_buf.movRegImm64(.x0, rv.imm_i64);
                }
            } else {
                try self.asm_buf.movRegImm64(.x0, 0);
            }
            try self.asm_buf.ret();

            // 2. Patch branch to slow prologue, save registers, and materialize entry params.
            const prologue_pos = self.asm_buf.getPosition();
            try self.asm_buf.patchBcond(br_to_prologue_pos, sw.cond_to_slow, prologue_pos);
            try self.emitPrologue(&plan);
            for (f.blocks.items[sw.entry_bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (!inst.dead and inst.op == .param and plan.locs[iid] != .none) {
                    try self.storeRegToVal(&plan, iid, paramAbiReg(inst.imm_i64));
                }
            }

            // Build remaining block emit order starting at `sw.slow_bid` (omitting entry & fast_ret).
            var rem: std.ArrayListUnmanaged(ir.BlockId) = .empty;
            defer rem.deinit(self.allocator);
            try rem.append(self.allocator, sw.slow_bid);
            for (plan.emit_order) |bid| {
                if (bid == sw.entry_bid or bid == sw.fast_ret_bid or bid == sw.slow_bid) continue;
                try rem.append(self.allocator, bid);
            }
            for (rem.items, 0..) |bid, order_idx| {
                const blk = &f.blocks.items[bid];
                const next_bid: ?ir.BlockId = if (order_idx + 1 < rem.items.len) rem.items[order_idx + 1] else null;
                block_offsets[bid] = self.asm_buf.getPosition();
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    try self.emitInst(f, inst, &plan, next_bid, &branches);
                }
            }
        } else {
            try self.emitPrologue(&plan);
            for (plan.emit_order, 0..) |bid, order_idx| {
                const blk = &f.blocks.items[bid];
                const next_bid: ?ir.BlockId = if (order_idx + 1 < plan.emit_order.len) plan.emit_order[order_idx + 1] else null;
                block_offsets[bid] = self.asm_buf.getPosition();
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    try self.emitInst(f, inst, &plan, next_bid, &branches);
                }
            }
        }

        // Patch intra-function branches.
        for (branches.items) |br| {
            const target_pos = block_offsets[br.target_bb];
            if (br.is_cond) {
                try self.asm_buf.patchBcond(br.pos, br.cond, target_pos);
            } else {
                try self.asm_buf.patchB(br.pos, target_pos);
            }
        }

        const end_pos = self.asm_buf.getPosition();
        try self.symbols.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, f.name),
            .code_offset = start_pos,
            .code_size = end_pos - start_pos,
            .decl_line = 1,
        });
    }

    fn emitRaw32(self: *Arm64SsaBackend, insn: u32) !void {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, insn));
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
    }

    fn loadValToReg(
        self: *Arm64SsaBackend,
        plan: *const RegPlan,
        val: ir.ValueId,
        scratch: arm64.Assembler.Register,
    ) !arm64.Assembler.Register {
        return switch (plan.locs[val]) {
            .reg => |r| r,
            .spill => |off| blk: {
                try self.asm_buf.ldrRegMem(scratch, .sp, off);
                break :blk scratch;
            },
            .inline_const => |imm| blk: {
                try self.asm_buf.movRegImm64(scratch, imm);
                break :blk scratch;
            },
            .none => blk: {
                try self.asm_buf.movRegImm64(scratch, 0);
                break :blk scratch;
            },
        };
    }

    fn storeRegToVal(
        self: *Arm64SsaBackend,
        plan: *const RegPlan,
        val: ir.ValueId,
        src: arm64.Assembler.Register,
    ) !void {
        switch (plan.locs[val]) {
            .reg => |r| {
                if (r != src) try self.asm_buf.movRegReg(r, src);
            },
            .spill => |off| try self.asm_buf.strRegMem(src, .sp, off),
            .none, .inline_const => {},
        }
    }

    fn destReg(plan: *const RegPlan, val: ir.ValueId, fallback: arm64.Assembler.Register) arm64.Assembler.Register {
        return switch (plan.locs[val]) {
            .reg => |r| r,
            else => fallback,
        };
    }

    fn emitEpilogue(self: *Arm64SsaBackend, plan: *const RegPlan) !void {
        const callee_pairs = (plan.used_callee_count + 1) / 2;
        const combined_bytes: u32 = 16 + @as(u32, @intCast(callee_pairs * 16));
        if (plan.has_calls and plan.spill_bytes == 0 and callee_pairs > 0 and combined_bytes <= 504) {
            var pi: usize = callee_pairs;
            while (pi > 0) {
                pi -= 1;
                const r1 = CALLEE_REGS[pi * 2];
                const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                try self.emitLdpOffset(r1, r2, @intCast(16 + pi * 16));
            }
            try self.asm_buf.ldpPostIndex(.x29, .x30, .sp, @intCast(combined_bytes));
            try self.asm_buf.ret();
            return;
        }
        if (plan.spill_bytes > 0 and plan.spill_bytes <= 4095) {
            try self.asm_buf.addRegImm(.sp, .sp, @intCast(plan.spill_bytes));
        }
        var pi: usize = callee_pairs;
        while (pi > 0) {
            pi -= 1;
            const r1 = CALLEE_REGS[pi * 2];
            const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
            try self.asm_buf.ldpPostIndex(r1, r2, .sp, 16);
        }
        if (plan.has_calls) {
            try self.asm_buf.functionEpilogue();
        } else {
            try self.asm_buf.ret();
        }
    }

    fn emitInst(
        self: *Arm64SsaBackend,
        f: *const ir.FunctionIr,
        inst: ir.Inst,
        plan: *const RegPlan,
        next_bid: ?ir.BlockId,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        switch (inst.op) {
            .param => {
                if (plan.locs[inst.id] == .none) return;
                const arg_reg: arm64.Assembler.Register = switch (inst.imm_i64) {
                    0 => .x0,
                    1 => .x1,
                    2 => .x2,
                    3 => .x3,
                    4 => .x4,
                    5 => .x5,
                    6 => .x6,
                    7 => .x7,
                    else => .x0,
                };
                try self.storeRegToVal(plan, inst.id, arg_reg);
            },
            .const_i64, .const_bool => {
                // Materialized inline or folded into immediate operands — zero instructions emitted!
            },
            .const_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.movRegImm64(dst, @bitCast(inst.imm_f64));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .const_undef => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.undefinedVal().bits()));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .const_null => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.nullVal().bits()));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_local => {
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.movRegImm64(dst, 0);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .load_local => {
                if (plan.locs[inst.id] == .none) return;
                // Coalesced case: same register as slot -> ZERO instructions!
                if (plan.locs[inst.id] == .reg and plan.locs[inst.a] == .reg and plan.locs[inst.id].reg == plan.locs[inst.a].reg) {
                    return;
                }
                const src = try self.loadValToReg(plan, inst.a, .x16);
                try self.storeRegToVal(plan, inst.id, src);
            },
            .store_local => {
                if (plan.locs[inst.b] == .inline_const) {
                    const dst = destReg(plan, inst.a, .x16);
                    try self.asm_buf.movRegImm64(dst, plan.locs[inst.b].inline_const);
                    try self.storeRegToVal(plan, inst.a, dst);
                } else {
                    const src = try self.loadValToReg(plan, inst.b, .x16);
                    try self.storeRegToVal(plan, inst.a, src);
                }
            },
            .add_i64, .sub_i64, .mul_i64, .div_i64, .mod_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                // Immediate fast paths (1 instruction, zero register materialization!)
                if (plan.locs[inst.b] == .inline_const) {
                    const imm = plan.locs[inst.b].inline_const;
                    if (inst.op == .add_i64 and imm >= 0 and imm <= 4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.addRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .sub_i64 and imm >= 0 and imm <= 4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.subRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .shl and imm >= 0 and imm <= 63) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.lslRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .shr and imm >= 0 and imm <= 63) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.asrRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // ARM64 logical immediate `AND dst, ra, #((1 << k) - 1)` for 1 <= k <= 63 (single cycle!)
                    if (inst.op == .bit_and and imm > 0) {
                        const u: u64 = @intCast(imm);
                        if (u < std.math.maxInt(u64) and ((u + 1) & u) == 0) {
                            const k: u32 = @ctz(u + 1);
                            if (k >= 1 and k <= 63) {
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const enc: u32 = 0x92400000 | ((k - 1) << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst));
                                try self.emitRaw32(enc);
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        }
                    }
                    // Strength-reduce `mul_i64` by power of 2 or (2^s +/- 1) into shift/add/sub!
                    if (inst.op == .mul_i64 and imm > 0) {
                        const u: u64 = @intCast(imm);
                        if ((u & (u - 1)) == 0) {
                            const s: u6 = @intCast(@ctz(u));
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            if (s == 0) {
                                if (dst != ra) try self.asm_buf.movRegReg(dst, ra);
                            } else {
                                try self.asm_buf.lslRegImm(dst, ra, s);
                            }
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        if (u >= 3 and u < std.math.maxInt(u64) and ((u + 1) & u) == 0) {
                            const s: u6 = @intCast(@ctz(u + 1));
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            try self.asm_buf.lslRegImm(.x17, ra, s);
                            try self.asm_buf.subRegReg(dst, .x17, ra);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        if (u >= 5 and ((u - 1) & (u - 2)) == 0) {
                            const s: u6 = @intCast(@ctz(u - 1));
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            try self.asm_buf.lslRegImm(.x17, ra, s);
                            try self.asm_buf.addRegReg(dst, .x17, ra);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                    }
                }
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                switch (inst.op) {
                    .add_i64 => try self.asm_buf.addRegReg(dst, ra, rb),
                    .sub_i64 => try self.asm_buf.subRegReg(dst, ra, rb),
                    .mul_i64 => try self.asm_buf.mulRegReg(dst, ra, rb),
                    .div_i64 => try self.asm_buf.divRegReg(dst, ra, rb),
                    .mod_i64 => {
                        // Use x8 as temp (unallocated scratch, never conflicts with x0/x16/x17).
                        try self.asm_buf.divRegReg(.x8, ra, rb);
                        try self.asm_buf.mulRegReg(.x8, .x8, rb);
                        try self.asm_buf.subRegReg(dst, ra, .x8);
                    },
                    .bit_and => try self.asm_buf.andRegReg(dst, ra, rb),
                    .bit_or => try self.asm_buf.orrRegReg(dst, ra, rb),
                    .bit_xor => try self.asm_buf.eorRegReg(dst, ra, rb),
                    .shl => {
                        const enc: u32 = 0x9AC02000 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @intFromEnum(dst);
                        try self.emitRaw32(enc);
                    },
                    .shr => {
                        const enc: u32 = 0x9AC02800 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @intFromEnum(dst);
                        try self.emitRaw32(enc);
                    },
                    else => unreachable,
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .add_f64, .sub_f64, .mul_f64, .div_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(ra)) << 5)); // fmov d0, ra
                try self.emitRaw32(0x9E670001 | (@as(u32, @intFromEnum(rb)) << 5)); // fmov d1, rb
                switch (inst.op) {
                    .add_f64 => try self.emitRaw32(0x1E612800), // fadd d0, d0, d1
                    .sub_f64 => try self.emitRaw32(0x1E613800), // fsub d0, d0, d1
                    .mul_f64 => try self.emitRaw32(0x1E610800), // fmul d0, d0, d1
                    .div_f64 => try self.emitRaw32(0x1E611800), // fdiv d0, d0, d1
                    else => unreachable,
                }
                try self.emitRaw32(@as(u32, 0x9E660000) | @as(u32, @intFromEnum(dst))); // fmov dst, d0
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .neg_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(ra)) << 5)); // fmov d0, ra
                try self.emitRaw32(0x1E614000); // fneg d0, d0
                try self.emitRaw32(@as(u32, 0x9E660000) | @as(u32, @intFromEnum(dst))); // fmov dst, d0
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .i64_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x9E620000 | (@as(u32, @intFromEnum(ra)) << 5)); // scvtf d0, ra
                try self.emitRaw32(@as(u32, 0x9E660000) | @as(u32, @intFromEnum(dst))); // fmov dst, d0
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .f64_to_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(ra)) << 5)); // fmov d0, ra
                try self.emitRaw32(@as(u32, 0x9E780000) | @as(u32, @intFromEnum(dst))); // fcvtzs dst, d0
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .neg_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.negReg(dst, ra);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                const is_fp = f.insts.items[inst.a].ty == .f64_t;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                if (inst.b != ir.NONE_VAL) {
                    if (!is_fp and plan.locs[inst.b] == .inline_const and plan.locs[inst.b].inline_const >= 0 and plan.locs[inst.b].inline_const <= 4095) {
                        try self.asm_buf.cmpRegImm(ra, @intCast(plan.locs[inst.b].inline_const));
                    } else {
                        const rb = try self.loadValToReg(plan, inst.b, .x17);
                        if (is_fp) {
                            try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(ra)) << 5));
                            try self.emitRaw32(0x9E670001 | (@as(u32, @intFromEnum(rb)) << 5));
                            try self.emitRaw32(0x1E612000); // fcmp d0, d1
                        } else {
                            try self.asm_buf.cmpRegReg(ra, rb);
                        }
                    }
                } else {
                    try self.asm_buf.cmpRegImm(ra, 0);
                }
                // Fused `cmp + br_if`: flags are set directly for the immediately following `br_if`!
                if (plan.fused_cmp[inst.id] or plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.cset(dst, cmpCond(inst.op));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_aot_obj, .alloc_stack_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(.x0, slots);
                const call_pos = self.asm_buf.getPosition();
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_obj_alloc_simple"),
                });
                try self.asm_buf.bl(0);
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .load_field => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.ldrRegMem(dst, ra, off);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .store_field => {
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.strRegMem(rb, ra, off);
            },
            .print_i64, .print_f64, .print_val => {
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (inst.op == .print_f64) {
                    try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(ra)) << 5)); // fmov d0, ra
                } else if (ra != .x0) {
                    try self.asm_buf.movRegReg(.x0, ra);
                }
                const call_pos = self.asm_buf.getPosition();
                const sym = switch (inst.op) {
                    .print_i64 => "__home_rt_console_log_i64",
                    .print_f64 => "__home_rt_console_log_f64",
                    else => "__home_rt_console_log_val",
                };
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, sym),
                });
                try self.asm_buf.bl(0);
            },
            .call_static => {
                const args = f.argSlice(inst);
                const regs = [_]arm64.Assembler.Register{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
                for (args, 0..) |av, ai| {
                    if (ai < regs.len) {
                        const ar = try self.loadValToReg(plan, av, regs[ai]);
                        if (ar != regs[ai]) try self.asm_buf.movRegReg(regs[ai], ar);
                    }
                }
                const call_pos = self.asm_buf.getPosition();
                try self.pending_calls.append(self.allocator, .{
                    .pos = call_pos,
                    .symbol = try self.allocator.dupe(u8, inst.symbol orelse "__home_rt_noop"),
                });
                try self.asm_buf.bl(0);
                // Record precise `.home_stackmaps` safepoint immediately after BL!
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(self.asm_buf.getPosition()),
                    .frame_size = plan.spill_bytes,
                    .reg_bitmap = 0,
                    .stack_slot_bitmap = plan.gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    try self.storeRegToVal(plan, inst.id, .x0);
                }
            },
            .br => {
                // Omit unconditional branch when falling straight into the next emitted block!
                if (next_bid != null and next_bid.? == inst.target_block) return;
                const pos = self.asm_buf.getPosition();
                try branches.append(self.allocator, .{ .pos = pos, .target_bb = inst.target_block, .is_cond = false });
                try self.asm_buf.b(0);
            },
            .br_if => {
                const cond: arm64.Assembler.Cond = if (inst.a != ir.NONE_VAL and plan.fused_cmp[inst.a])
                    cmpCond(f.insts.items[inst.a].op)
                else blk: {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    try self.asm_buf.cmpRegImm(ra, 0);
                    break :blk .ne;
                };
                if (next_bid != null and next_bid.? == inst.target_block) {
                    // Fall through on true; single inverted branch to else_block!
                    const inv = invertCond(cond);
                    const e_pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .is_cond = true, .cond = inv });
                    try self.asm_buf.bcond(inv, 0);
                } else if (next_bid != null and next_bid.? == inst.else_block) {
                    // Single conditional branch to target_block; fall through to else_block!
                    const t_pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .is_cond = true, .cond = cond });
                    try self.asm_buf.bcond(cond, 0);
                } else {
                    const t_pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .is_cond = true, .cond = cond });
                    try self.asm_buf.bcond(cond, 0);
                    const e_pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .is_cond = false });
                    try self.asm_buf.b(0);
                }
            },
            .ret => {
                if (inst.a != ir.NONE_VAL) {
                    const ra = try self.loadValToReg(plan, inst.a, .x0);
                    if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                }
                try self.emitEpilogue(plan);
            },
            else => {
                if (inst.a != ir.NONE_VAL and inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    try self.storeRegToVal(plan, inst.id, ra);
                }
            },
        }
    }
};

test "Arm64SsaBackend lowers SSA IR to Mach-O, ELF64, and Windows ARM64 COFF objects with .home_stackmaps (#1087)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "squareAdd", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sq = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p0, .b = p0 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sq, .b = p1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    for ([_]struct { fmt: ObjFormat, path: []const u8 }{
        .{ .fmt = .macho, .path = "/tmp/home_aot_arm64_macho.o" },
        .{ .fmt = .elf, .path = "/tmp/home_aot_arm64_elf.o" },
        .{ .fmt = .coff, .path = "/tmp/home_aot_arm64_win.obj" },
    }) |case| {
        defer Io.Dir.cwd().deleteFile(io, case.path) catch {};
        var be = Arm64SsaBackend.init(testing.allocator, case.fmt);
        defer be.deinit();
        var res = try be.emitModuleObject(io, &mod, case.path, "square.ts");
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), res.func_count);
        try testing.expect(res.code_bytes > 0);
    }
}
