//! x86-64 SSA AOT Backend — SysV AMD64 (Linux/macOS) & Win64 ABI (Windows) (#1088, D017).
//!
//! Lowers verified `ir.ModuleIr` into register-allocated x86-64 relocatable object files:
//! - ELF64 x86-64 `.o` (Linux SysV AMD64)
//! - Mach-O x86-64 `.o` (macOS Intel SysV AMD64)
//! - COFF x86-64 `.obj` (Windows x64 ABI with 32-byte shadow space)
//!
//! Register allocation & peephole optimizations:
//! - Callee-saved GPR pool (`rbx, r12, r13, r14, r15`): mutable `alloc_local` slots,
//!   `param`s, and cross-block/cross-call SSA values.
//! - Caller-saved scratch (`r11`) + adjacent `ret`/`store_local`/`call_static` coalescing.
//! - Inline constants (`add/sub/imul/xor/shl/sar` immediate fast paths).
//! - Fused `cmp_* + br_if` (direct `jcc` on CPU flags, no `setcc`) & fallthrough elimination.

const std = @import("std");
const Io = std.Io;
const codegen = @import("codegen");
const x64 = codegen.x64;
const macho = codegen.macho;
const elf = codegen.elf;
const dwarf = codegen.dwarf;
const aot_rt = @import("aot_rt");
const ir = @import("ir.zig");
const coff = @import("coff.zig");

pub const X64Abi = enum { sysv, win64 };
pub const X64ObjFormat = enum { elf, macho, coff };

pub const EmitResult = struct {
    func_count: usize,
    code_bytes: usize,
    stackmaps: []aot_rt.stackmap.StackMapEntry,

    pub fn deinit(self: *EmitResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stackmaps);
    }
};

const PendingCall = struct {
    rel32_pos: usize,
    next_ip: usize,
    symbol: []u8,
};

const PendingBranch = struct {
    rel32_pos: usize,
    next_ip: usize,
    target_bb: ir.BlockId,
};

const CALLEE_REGS = [_]x64.Register{ .rbx, .r12, .r13, .r14, .r15 };
const SCRATCH_REGS = [_]x64.Register{.r11};

const ValLoc = union(enum) {
    none,
    reg: x64.Register,
    spill: i32, // negative rbp offset
    inline_const: i64,
};

const JmpCond = enum { eq, ne, lt, le, gt, ge };

const RegPlan = struct {
    locs: []ValLoc,
    fused_cmp: []bool,
    use_count: []u32,
    used_callee_count: usize,
    has_calls: bool,
    sub_rsp_bytes: u32,
    gc_reg_bitmap: u32,
    gc_slot_bitmap: u64,
    stack_obj_offsets: []i32,
    emit_order: []ir.BlockId,

    fn deinit(self: *RegPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.locs);
        allocator.free(self.fused_cmp);
        allocator.free(self.use_count);
        allocator.free(self.stack_obj_offsets);
        allocator.free(self.emit_order);
    }
};

pub const X64SsaBackend = struct {
    allocator: std.mem.Allocator,
    abi: X64Abi,
    format: X64ObjFormat,
    asm_buf: x64.Assembler,
    fn_offsets: std.StringHashMap(usize),
    symbols: std.ArrayListUnmanaged(dwarf.FuncSymbol) = .empty,
    pending_calls: std.ArrayListUnmanaged(PendingCall) = .empty,
    stackmaps: std.ArrayListUnmanaged(aot_rt.stackmap.StackMapEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator, abi: X64Abi, format: X64ObjFormat) X64SsaBackend {
        return .{
            .allocator = allocator,
            .abi = abi,
            .format = format,
            .asm_buf = x64.Assembler.init(allocator),
            .fn_offsets = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *X64SsaBackend) void {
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
        self: *X64SsaBackend,
        io: Io,
        mod: *const ir.ModuleIr,
        out_path: []const u8,
        source_file: []const u8,
    ) !EmitResult {
        for (mod.functions.items) |*f| {
            try self.emitFunction(f);
        }

        var coff_relocs: std.ArrayListUnmanaged(coff.CoffReloc) = .empty;
        defer coff_relocs.deinit(self.allocator);

        for (self.pending_calls.items) |pc| {
            if (self.fn_offsets.get(pc.symbol)) |target_off| {
                const delta: i32 = @intCast(@as(i64, @intCast(target_off)) - @as(i64, @intCast(pc.next_ip)));
                std.mem.writeInt(i32, self.asm_buf.code.items[pc.rel32_pos..][0..4], delta, .little);
            } else {
                try coff_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.rel32_pos),
                    .symbol_name = pc.symbol,
                    .reloc_type = 0x0004, // IMAGE_REL_AMD64_REL32
                });
            }
        }

        const code = self.asm_buf.code.items;
        const base_name = std.fs.path.basename(source_file);

        switch (self.format) {
            .elf => {
                var writer = elf.ElfWriter.init(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path);
            },
            .macho => {
                var writer = macho.MachOWriter.init(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, &.{});
            },
            .coff => {
                var csyms = try self.allocator.alloc(coff.CoffSymbol, self.symbols.items.len);
                defer self.allocator.free(csyms);
                for (self.symbols.items, 0..) |s, i| {
                    csyms[i] = .{ .name = s.name, .offset = @intCast(s.code_offset) };
                }
                try coff.writeCoffObject(self.allocator, io, out_path, .amd64, code, csyms, coff_relocs.items);
            },
        }

        return .{
            .func_count = mod.functions.items.len,
            .code_bytes = code.len,
            .stackmaps = try self.stackmaps.toOwnedSlice(self.allocator),
        };
    }

    fn argReg(self: *const X64SsaBackend, idx: usize) x64.Register {
        if (self.abi == .win64) {
            return switch (idx) {
                0 => .rcx,
                1 => .rdx,
                2 => .r8,
                3 => .r9,
                else => .rax,
            };
        }
        return switch (idx) {
            0 => .rdi,
            1 => .rsi,
            2 => .rdx,
            3 => .rcx,
            4 => .r8,
            5 => .r9,
            else => .rax,
        };
    }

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

    fn cmpCond(op: ir.Opcode) JmpCond {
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

    fn invertCond(c: JmpCond) JmpCond {
        return switch (c) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
        };
    }

    fn fitsI32(v: i64) bool {
        return v >= std.math.minInt(i32) and v <= std.math.maxInt(i32);
    }

    fn buildRegPlan(self: *X64SsaBackend, f: *const ir.FunctionIr) !RegPlan {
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

        var emit_order_list: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        errdefer emit_order_list.deinit(self.allocator);
        for ([_]bool{ false, true }) |cold_pass| {
            for (f.blocks.items) |blk| {
                if (!blk.is_dead and blk.is_cold == cold_pass) try emit_order_list.append(self.allocator, blk.id);
            }
        }
        const emit_order = try emit_order_list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(emit_order);

        const stack_obj_offsets = try self.allocator.alloc(i32, n);
        errdefer self.allocator.free(stack_obj_offsets);
        @memset(stack_obj_offsets, 0);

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

        // Fused `cmp_*` immediately before `br_if` in the same block.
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

        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.op == .const_i64 or inst.op == .const_bool) {
                locs[inst.id] = .{ .inline_const = inst.imm_i64 };
            }
        }

        var next_callee: usize = 0;
        var spill_count: u32 = 0;

        // Priority 1: `alloc_local` mutable variables.
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .alloc_local) continue;
            if (next_callee < CALLEE_REGS.len) {
                locs[inst.id] = .{ .reg = CALLEE_REGS[next_callee] };
                next_callee += 1;
            } else {
                locs[inst.id] = .{ .spill = @intCast(spill_count) };
                spill_count += 1;
            }
        }

        // Priority 2: `param` values.
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .param or use_count[inst.id] == 0) continue;
            if (next_callee < CALLEE_REGS.len) {
                locs[inst.id] = .{ .reg = CALLEE_REGS[next_callee] };
                next_callee += 1;
            } else {
                locs[inst.id] = .{ .spill = @intCast(spill_count) };
                spill_count += 1;
            }
        }

        // Coalesce `load_local` when slot lives in a callee-saved reg and isn't clobbered before last use.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.op != .load_local or crosses_block[iid]) continue;
                const slot = inst.a;
                if (slot == ir.NONE_VAL or slot >= n or locs[slot] != .reg) continue;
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
                if (!clobbered) locs[iid] = locs[slot];
            }
        }

        // Priority 3: Adjacent single-use destination coalescing (`op + store_local`, `op + ret`).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var idx: usize = 0;
            while (idx < blk.insts.items.len) : (idx += 1) {
                const iid = blk.insts.items[idx];
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid]) continue;
                if (locs[iid] != .none or use_count[iid] != 1 or crosses_block[iid]) continue;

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
                    locs[iid] = .{ .reg = .rax };
                }
            }
        }

        // Priority 4: Remaining SSA values.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var scratch_free_at: [SCRATCH_REGS.len]u32 = @splat(0);
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid]) continue;
                if (locs[iid] != .none or use_count[iid] == 0) continue;

                var crosses_call = false;
                for (call_positions.items) |cp| {
                    if (cp > def_pos[iid] and cp < last_use_pos[iid]) {
                        crosses_call = true;
                        break;
                    }
                }
                if (!crosses_block[iid] and !crosses_call) {
                    var assigned = false;
                    for (0..SCRATCH_REGS.len) |si| {
                        if (scratch_free_at[si] <= def_pos[iid]) {
                            locs[iid] = .{ .reg = SCRATCH_REGS[si] };
                            scratch_free_at[si] = last_use_pos[iid];
                            assigned = true;
                            break;
                        }
                    }
                    if (assigned) continue;
                }
                if (next_callee < CALLEE_REGS.len) {
                    locs[iid] = .{ .reg = CALLEE_REGS[next_callee] };
                    next_callee += 1;
                } else {
                    locs[iid] = .{ .spill = @intCast(spill_count) };
                    spill_count += 1;
                }
            }
        }

        // Convert spill slot indices into negative rbp offsets below saved callee-saved regs.
        var gc_reg_bitmap: u32 = 0;
        var gc_slot_bitmap: u64 = 0;
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.ty.isGcTraced() and locs[inst.id] == .reg) {
                for (CALLEE_REGS, 0..) |cr, ci| {
                    if (cr == locs[inst.id].reg) {
                        gc_reg_bitmap |= (@as(u32, 1) << @intCast(ci));
                        break;
                    }
                }
            }
            if (locs[inst.id] == .spill) {
                const idx_u: usize = @intCast(locs[inst.id].spill);
                if (inst.ty.isGcTraced() and idx_u < 64) {
                    gc_slot_bitmap |= (@as(u64, 1) << @intCast(idx_u));
                }
                locs[inst.id] = .{ .spill = -@as(i32, @intCast((next_callee + idx_u + 1) * 8)) };
            }
        }

        // Reserve frame space for non-eliminated `alloc_stack_obj` instances!
        var stack_obj_bytes: u32 = 0;
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .alloc_stack_obj) continue;
            const slots: usize = if (inst.imm_i64 > 0) @intCast(inst.imm_i64) else 4;
            const sz: u32 = @intCast(std.mem.alignForward(usize, aot_rt.AotObjectHeader.SLOTS_OFFSET + slots * 8, 16));
            stack_obj_bytes += sz;
            stack_obj_offsets[inst.id] = -@as(i32, @intCast(next_callee * 8 + spill_count * 8 + stack_obj_bytes));
        }

        const shadow: u32 = if (self.abi == .win64 and has_calls) 32 else 0;
        const callee_bytes: u32 = @intCast(next_callee * 8);
        const spill_bytes: u32 = spill_count * 8 + stack_obj_bytes;
        const total_below_rbp: u32 = std.mem.alignForward(u32, callee_bytes + spill_bytes + shadow, 16);
        const sub_rsp_bytes: u32 = if (total_below_rbp > callee_bytes) total_below_rbp - callee_bytes else 0;

        return .{
            .locs = locs,
            .fused_cmp = fused_cmp,
            .use_count = use_count,
            .used_callee_count = next_callee,
            .has_calls = has_calls,
            .sub_rsp_bytes = sub_rsp_bytes,
            .gc_reg_bitmap = gc_reg_bitmap,
            .gc_slot_bitmap = gc_slot_bitmap,
            .stack_obj_offsets = stack_obj_offsets,
            .emit_order = emit_order,
        };
    }

    fn loadValToReg(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, tmp: x64.Register) !x64.Register {
        if (id == ir.NONE_VAL or id >= plan.locs.len) {
            try self.asm_buf.xorRegReg(tmp, tmp);
            return tmp;
        }
        switch (plan.locs[id]) {
            .reg => |r| return r,
            .spill => |off| {
                try self.asm_buf.movRegMem(tmp, .rbp, off);
                return tmp;
            },
            .inline_const => |imm| {
                if (imm == 0) {
                    try self.asm_buf.xorRegReg(tmp, tmp);
                } else if (fitsI32(imm)) {
                    try self.asm_buf.movRegImm32(tmp, @intCast(imm));
                } else {
                    try self.asm_buf.movRegImm64(tmp, imm);
                }
                return tmp;
            },
            .none => {
                try self.asm_buf.xorRegReg(tmp, tmp);
                return tmp;
            },
        }
    }

    fn storeRegToVal(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, src: x64.Register) !void {
        if (id == ir.NONE_VAL or id >= plan.locs.len) return;
        switch (plan.locs[id]) {
            .reg => |r| {
                if (r != src) try self.asm_buf.movRegReg(r, src);
            },
            .spill => |off| try self.asm_buf.movMemReg(.rbp, off, src),
            .inline_const, .none => {},
        }
    }

    fn emitJcc(self: *X64SsaBackend, cond: JmpCond) !usize {
        const pos = self.asm_buf.code.items.len;
        switch (cond) {
            .eq => try self.asm_buf.jeRel32(0),
            .ne => try self.asm_buf.jneRel32(0),
            .lt => try self.asm_buf.jlRel32(0),
            .le => try self.asm_buf.jleRel32(0),
            .gt => try self.asm_buf.jgRel32(0),
            .ge => try self.asm_buf.jgeRel32(0),
        }
        return pos + 2; // 0x0F 0x8x <rel32>
    }

    fn emitPrologue(self: *X64SsaBackend, plan: *const RegPlan) !void {
        if (!plan.has_calls and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0) return;
        try self.asm_buf.pushReg(.rbp);
        try self.asm_buf.movRegReg(.rbp, .rsp);
        for (0..plan.used_callee_count) |i| {
            try self.asm_buf.pushReg(CALLEE_REGS[i]);
        }
        if (plan.sub_rsp_bytes > 0) {
            try self.asm_buf.subRegImm32(.rsp, @intCast(plan.sub_rsp_bytes));
        }
    }

    fn emitEpilogue(self: *X64SsaBackend, plan: *const RegPlan) !void {
        if (!plan.has_calls and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0) {
            try self.asm_buf.ret();
            return;
        }
        if (plan.sub_rsp_bytes > 0) {
            try self.asm_buf.addRegImm32(.rsp, @intCast(plan.sub_rsp_bytes));
        }
        var i: usize = plan.used_callee_count;
        while (i > 0) {
            i -= 1;
            try self.asm_buf.popReg(CALLEE_REGS[i]);
        }
        try self.asm_buf.popReg(.rbp);
        try self.asm_buf.ret();
    }

    fn emitFunction(self: *X64SsaBackend, f: *const ir.FunctionIr) !void {
        const start_pos = self.asm_buf.code.items.len;
        try self.fn_offsets.put(try self.allocator.dupe(u8, f.name), start_pos);

        var plan = try self.buildRegPlan(f);
        defer plan.deinit(self.allocator);

        try self.emitPrologue(&plan);

        var block_offsets = try self.allocator.alloc(usize, f.blocks.items.len);
        defer self.allocator.free(block_offsets);
        @memset(block_offsets, 0);

        var branches: std.ArrayListUnmanaged(PendingBranch) = .empty;
        defer branches.deinit(self.allocator);

        for (plan.emit_order, 0..) |bid, order_idx| {
            const blk = &f.blocks.items[bid];
            block_offsets[bid] = self.asm_buf.code.items.len;
            const next_bid: ?ir.BlockId = if (order_idx + 1 < plan.emit_order.len) plan.emit_order[order_idx + 1] else null;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                try self.emitInst(f, &plan, inst, next_bid, &branches);
            }
        }

        for (branches.items) |br| {
            const target_off = block_offsets[br.target_bb];
            const delta: i32 = @intCast(@as(i64, @intCast(target_off)) - @as(i64, @intCast(br.next_ip)));
            std.mem.writeInt(i32, self.asm_buf.code.items[br.rel32_pos..][0..4], delta, .little);
        }

        const end_pos = self.asm_buf.code.items.len;
        try self.symbols.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, f.name),
            .code_offset = start_pos,
            .code_size = end_pos - start_pos,
            .decl_line = 1,
        });
    }

    fn emitInst(
        self: *X64SsaBackend,
        f: *const ir.FunctionIr,
        plan: *const RegPlan,
        inst: ir.Inst,
        next_bid: ?ir.BlockId,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        switch (inst.op) {
            .param => {
                if (plan.locs[inst.id] == .none) return;
                const reg = self.argReg(@intCast(inst.imm_i64));
                try self.storeRegToVal(plan, inst.id, reg);
            },
            .const_i64, .const_bool => {}, // inlined at uses
            .const_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.movRegImm64(dst, @bitCast(inst.imm_f64));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .const_undef => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.undefinedVal().bits()));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .const_null => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.nullVal().bits()));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_local => {
                if (inst.imm_i64 == 1) return; // skip redundant zero-init
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.xorRegReg(dst, dst);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .load_local => {
                if (plan.locs[inst.id] == .none) return;
                if (plan.locs[inst.id] == .reg and plan.locs[inst.a] == .reg and plan.locs[inst.id].reg == plan.locs[inst.a].reg) {
                    return;
                }
                const src = try self.loadValToReg(plan, inst.a, .rax);
                try self.storeRegToVal(plan, inst.id, src);
            },
            .store_local => {
                if (plan.locs[inst.b] == .inline_const) {
                    const dst: x64.Register = if (plan.locs[inst.a] == .reg) plan.locs[inst.a].reg else .rax;
                    const imm = plan.locs[inst.b].inline_const;
                    if (imm == 0) {
                        try self.asm_buf.xorRegReg(dst, dst);
                    } else if (fitsI32(imm)) {
                        try self.asm_buf.movRegImm32(dst, @intCast(imm));
                    } else {
                        try self.asm_buf.movRegImm64(dst, imm);
                    }
                    try self.storeRegToVal(plan, inst.a, dst);
                } else {
                    const src = try self.loadValToReg(plan, inst.b, .rax);
                    try self.storeRegToVal(plan, inst.a, src);
                }
            },
            .add_i64, .sub_i64, .mul_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                // Compute into `work` so we don't clobber `rb` if `dst == rb`.
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                const dst_conflicts_b = (rb_loc == .reg and rb_loc.reg == dst);
                const work: x64.Register = if (dst_conflicts_b) .rax else dst;

                const ra = try self.loadValToReg(plan, inst.a, work);
                if (ra != work) try self.asm_buf.movRegReg(work, ra);

                // Immediate fast paths.
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    if (inst.op == .add_i64 and fitsI32(imm)) {
                        try self.asm_buf.addRegImm32(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .sub_i64 and fitsI32(imm)) {
                        try self.asm_buf.subRegImm32(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .mul_i64 and fitsI32(imm)) {
                        try self.asm_buf.imulRegImm32(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .bit_xor and fitsI32(imm)) {
                        try self.asm_buf.xorRegImm32(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .shl and imm >= 0 and imm <= 63) {
                        try self.asm_buf.shlRegImm8(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .shr and imm >= 0 and imm <= 63) {
                        // sar r64, imm8: REX.W + C1 /7 ib
                        const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xC1, 0xF8 | work.encodeModRM(), @intCast(imm) });
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                }

                const rb = try self.loadValToReg(plan, inst.b, .r10);
                switch (inst.op) {
                    .add_i64 => try self.asm_buf.addRegReg(work, rb),
                    .sub_i64 => try self.asm_buf.subRegReg(work, rb),
                    .mul_i64 => try self.asm_buf.imulRegReg(work, rb),
                    .bit_and => try self.asm_buf.andRegReg(work, rb),
                    .bit_or => try self.asm_buf.orRegReg(work, rb),
                    .bit_xor => try self.asm_buf.xorRegReg(work, rb),
                    .shl => {
                        if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                        try self.asm_buf.shlRegCl(work);
                    },
                    .shr => {
                        if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                        try self.asm_buf.sarRegCl(work);
                    },
                    else => unreachable,
                }
                try self.storeRegToVal(plan, inst.id, work);
            },
            .div_i64, .mod_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                try self.asm_buf.cqo();
                try self.asm_buf.idivReg(rb);
                const res: x64.Register = if (inst.op == .div_i64) .rax else .rdx;
                try self.storeRegToVal(plan, inst.id, res);
            },
            .neg_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, dst);
                if (ra != dst) try self.asm_buf.movRegReg(dst, ra);
                try self.asm_buf.negReg(dst);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .add_f64, .sub_f64, .mul_f64, .div_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                // movq xmm0, rax; movq xmm1, r10
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0x66, 0x49, 0x0F, 0x6E, 0xCA });
                switch (inst.op) {
                    .add_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x58, 0xC1 }),
                    .sub_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x5C, 0xC1 }),
                    .mul_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x59, 0xC1 }),
                    .div_f64 => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x5E, 0xC1 }),
                    else => unreachable,
                }
                // movq rax, xmm0
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .i64_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x48, 0x0F, 0x2A, 0xC0, 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .f64_to_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0xF2, 0x48, 0x0F, 0x2C, 0xC0 });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                try self.asm_buf.cmpRegReg(ra, rb);
                if (plan.fused_cmp[inst.id] or plan.locs[inst.id] == .none) return;
                try self.asm_buf.xorRegReg(.rax, .rax);
                switch (inst.op) {
                    .cmp_eq => try self.asm_buf.seteReg(.rax),
                    .cmp_ne => try self.asm_buf.setneReg(.rax),
                    .cmp_lt => try self.asm_buf.setlReg(.rax),
                    .cmp_le => try self.asm_buf.setleReg(.rax),
                    .cmp_gt => try self.asm_buf.setgReg(.rax),
                    .cmp_ge => try self.asm_buf.setgeReg(.rax),
                    else => unreachable,
                }
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .alloc_stack_obj => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.leaRegMem(dst, .rbp, plan.stack_obj_offsets[inst.id]);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_aot_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(self.argReg(0), slots);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_obj_alloc_simple"),
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .bit_not => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, dst);
                if (ra != dst) try self.asm_buf.movRegReg(dst, ra);
                try self.asm_buf.notReg(dst);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .ushr => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, dst);
                if (ra != dst) try self.asm_buf.movRegReg(dst, ra);
                if (plan.locs[inst.b] == .inline_const and plan.locs[inst.b].inline_const >= 0 and plan.locs[inst.b].inline_const <= 63) {
                    try self.asm_buf.shrRegImm8(dst, @intCast(plan.locs[inst.b].inline_const));
                } else {
                    const rb = try self.loadValToReg(plan, inst.b, .rcx);
                    if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                    try self.asm_buf.shrRegCl(dst);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .math_sqrt => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                // movq xmm0, rax; sqrtsd xmm0, xmm0 (F2 0F 51 C0); movq rax, xmm0
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0xF2, 0x0F, 0x51, 0xC0, 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .array_len, .str_len => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(dst, ra, 8);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_packed_array => {
                try self.asm_buf.movRegImm64(self.argReg(0), if (inst.imm_i64 > 0) inst.imm_i64 else 8);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_packed_arr_new"),
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_push => {
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_packed_arr_push"),
                });
            },
            .get_packed_elem => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_packed_arr_get"),
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .set_packed_elem => {
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const a2 = self.argReg(2);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                const rc = try self.loadValToReg(plan, inst.c, a2);
                if (rc != a2) try self.asm_buf.movRegReg(a2, rc);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_packed_arr_set"),
                });
            },
            .load_field => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.movRegMem(dst, ra, off);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .store_field => {
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                try self.asm_buf.movMemReg(ra, off, rb);
            },
            .print_i64, .print_f64, .print_val => {
                if (inst.op == .print_f64) {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0 });
                } else {
                    const a0 = self.argReg(0);
                    const ra = try self.loadValToReg(plan, inst.a, a0);
                    if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                }
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                const next_ip = self.asm_buf.code.items.len;
                const sym = switch (inst.op) {
                    .print_i64 => "__home_rt_console_log_i64",
                    .print_f64 => "__home_rt_console_log_f64",
                    else => "__home_rt_console_log_val",
                };
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = next_ip,
                    .symbol = try self.allocator.dupe(u8, sym),
                });
            },
            .call_static => {
                const args = f.argSlice(inst);
                const max_regs: usize = if (self.abi == .win64) 4 else 6;
                for (args, 0..) |av, ai| {
                    if (ai < max_regs) {
                        const target_r = self.argReg(ai);
                        const ar = try self.loadValToReg(plan, av, target_r);
                        if (ar != target_r) try self.asm_buf.movRegReg(target_r, ar);
                    }
                }
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                const next_ip = self.asm_buf.code.items.len;
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = next_ip,
                    .symbol = try self.allocator.dupe(u8, inst.symbol orelse "__home_rt_noop"),
                });
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(next_ip),
                    .frame_size = plan.sub_rsp_bytes,
                    .reg_bitmap = plan.gc_reg_bitmap,
                    .stack_slot_bitmap = plan.gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    try self.storeRegToVal(plan, inst.id, .rax);
                }
            },
            .br => {
                if (next_bid != null and next_bid.? == inst.target_block) return;
                const pos = self.asm_buf.code.items.len;
                try self.asm_buf.jmpRel32(0);
                try branches.append(self.allocator, .{
                    .rel32_pos = pos + 1,
                    .next_ip = self.asm_buf.code.items.len,
                    .target_bb = inst.target_block,
                });
            },
            .br_if => {
                const cond: JmpCond = if (inst.a != ir.NONE_VAL and plan.fused_cmp[inst.a])
                    cmpCond(f.insts.items[inst.a].op)
                else blk: {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    try self.asm_buf.testRegReg(ra, ra);
                    break :blk .ne;
                };
                if (next_bid != null and next_bid.? == inst.target_block) {
                    const rel_pos = try self.emitJcc(invertCond(cond));
                    try branches.append(self.allocator, .{
                        .rel32_pos = rel_pos,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = inst.else_block,
                    });
                } else if (next_bid != null and next_bid.? == inst.else_block) {
                    const rel_pos = try self.emitJcc(cond);
                    try branches.append(self.allocator, .{
                        .rel32_pos = rel_pos,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = inst.target_block,
                    });
                } else {
                    const t_rel = try self.emitJcc(cond);
                    try branches.append(self.allocator, .{
                        .rel32_pos = t_rel,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = inst.target_block,
                    });
                    const e_pos = self.asm_buf.code.items.len;
                    try self.asm_buf.jmpRel32(0);
                    try branches.append(self.allocator, .{
                        .rel32_pos = e_pos + 1,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = inst.else_block,
                    });
                }
            },
            .ret => {
                if (inst.a != ir.NONE_VAL) {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                } else {
                    try self.asm_buf.xorRegReg(.rax, .rax);
                }
                try self.emitEpilogue(plan);
            },
            else => {
                if (inst.a != ir.NONE_VAL and inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    try self.storeRegToVal(plan, inst.id, ra);
                }
            },
        }
    }
};

test "X64SsaBackend lowers SSA IR to Linux ELF64, macOS Mach-O, and Win64 COFF objects (#1088)" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "addMul", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const prod = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p0, .b = p1 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = prod, .b = p0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    for ([_]struct { abi: X64Abi, fmt: X64ObjFormat, path: []const u8 }{
        .{ .abi = .sysv, .fmt = .elf, .path = "/tmp/home_aot_x64_linux.o" },
        .{ .abi = .sysv, .fmt = .macho, .path = "/tmp/home_aot_x64_macos.o" },
        .{ .abi = .win64, .fmt = .coff, .path = "/tmp/home_aot_x64_win.obj" },
    }) |case| {
        defer Io.Dir.cwd().deleteFile(io, case.path) catch {};
        var be = X64SsaBackend.init(testing.allocator, case.abi, case.fmt);
        defer be.deinit();
        var res = try be.emitModuleObject(io, &mod, case.path, "addmul.ts");
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), res.func_count);
        try testing.expect(res.code_bytes > 0);
    }
}
