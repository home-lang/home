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

const PendingRipLea = struct {
    rel32_pos: usize,
    next_ip: usize,
    kind: enum { string_lit, local_fn },
    str_idx: usize = 0,
    symbol: []u8 = &.{},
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
    fused_shift: []bool,
    fused_tst: []bool,
    use_count: []u32,
    used_callee_count: usize,
    has_calls: bool,
    has_stack_params: bool,
    sub_rsp_bytes: u32,
    total_frame_bytes: u32,
    gc_reg_bitmap: u32,
    gc_slot_bitmap: u64,
    stack_obj_offsets: []i32,
    emit_order: []ir.BlockId,

    fn deinit(self: *RegPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.locs);
        allocator.free(self.fused_cmp);
        allocator.free(self.fused_shift);
        allocator.free(self.fused_tst);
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
    pending_leas: std.ArrayListUnmanaged(PendingRipLea) = .empty,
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
        for (self.pending_leas.items) |pl| {
            if (pl.symbol.len > 0) self.allocator.free(pl.symbol);
        }
        self.pending_leas.deinit(self.allocator);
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
            try self.emitFunction(f, mod);
        }

        // Emit 8-byte-aligned PIC string pool after all function code for zero-reloc RIP-relative `lea`!
        var str_offsets = try self.allocator.alloc(usize, mod.strings.items.len);
        defer self.allocator.free(str_offsets);
        if (mod.strings.items.len > 0) {
            while (self.asm_buf.code.items.len % 8 != 0) try self.asm_buf.code.append(self.asm_buf.allocator, 0);
            for (mod.strings.items, 0..) |s, si| {
                str_offsets[si] = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, s);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0);
            }
        }

        // Patch RIP-relative `lea` references to string literals and local closure functions.
        for (self.pending_leas.items) |pl| {
            const target_pos: usize = switch (pl.kind) {
                .string_lit => if (pl.str_idx < str_offsets.len) str_offsets[pl.str_idx] else pl.next_ip,
                .local_fn => self.fn_offsets.get(pl.symbol) orelse pl.next_ip,
            };
            const delta: i32 = @intCast(@as(i64, @intCast(target_pos)) - @as(i64, @intCast(pl.next_ip)));
            std.mem.writeInt(i32, self.asm_buf.code.items[pl.rel32_pos..][0..4], delta, .little);
        }

        var macho_relocs: std.ArrayListUnmanaged(macho.MachOWriter.ObjectReloc) = .empty;
        defer macho_relocs.deinit(self.allocator);
        var macho_sym_bufs: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (macho_sym_bufs.items) |b| self.allocator.free(b);
            macho_sym_bufs.deinit(self.allocator);
        }
        var coff_relocs: std.ArrayListUnmanaged(coff.CoffReloc) = .empty;
        defer coff_relocs.deinit(self.allocator);
        var elf_relocs: std.ArrayListUnmanaged(elf.ElfWriter.ElfReloc) = .empty;
        defer elf_relocs.deinit(self.allocator);

        for (self.pending_calls.items) |pc| {
            if (self.fn_offsets.get(pc.symbol)) |target_off| {
                const delta: i32 = @intCast(@as(i64, @intCast(target_off)) - @as(i64, @intCast(pc.next_ip)));
                std.mem.writeInt(i32, self.asm_buf.code.items[pc.rel32_pos..][0..4], delta, .little);
            } else {
                const m_sym = try std.fmt.allocPrint(self.allocator, "_{s}", .{pc.symbol});
                try macho_sym_bufs.append(self.allocator, m_sym);
                try macho_relocs.append(self.allocator, .{
                    .code_offset = @intCast(pc.rel32_pos),
                    .symbol = m_sym,
                });
                try elf_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.rel32_pos),
                    .symbol = pc.symbol,
                    .r_type = 4, // R_X86_64_PLT32
                    .addend = -4,
                });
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
                try writer.writeObjectWithRelocs(out_path, elf_relocs.items);
            },
            .macho => {
                var writer = macho.MachOWriter.init(self.allocator, code, &.{});
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, macho_relocs.items);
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

    fn isInstCallLike(inst: ir.Inst) bool {
        if (inst.op == .set_packed_elem and inst.shape_id == 1) return false;
        return isCallLike(inst.op);
    }

    fn isCallLike(op: ir.Opcode) bool {
        return switch (op) {
            .call_static,
            .call_closure,
            .call_rt,
            .print_i64,
            .print_f64,
            .print_str,
            .print_val,
            .print_i64_raw,
            .print_f64_raw,
            .print_str_raw,
            .print_val_raw,
            .print_space,
            .print_nl,
            .alloc_aot_obj,
            .const_str,
            .str_concat,
            .str_eq,
            .str_char_code_at,
            .str_index_of,
            .str_slice,
            .str_substring,
            .str_ends_with,
            .str_trim,
            .str_to_upper,
            .str_to_lower,
            .str_repeat,
            .str_to_f64,
            .i64_to_str,
            .f64_to_str,
            .bool_to_str,
            .typeof_val,
            .alloc_packed_array,
            .alloc_packed_array_sized,
            .packed_array_push,
            .packed_array_pop,
            .packed_array_fill,
            .packed_array_index_of,
            .packed_array_reverse,
            .packed_array_slice,
            .packed_array_join,
            .set_packed_elem,
            .alloc_closure,
            .math_round,
            .math_pow,
            .math_sin,
            .math_cos,
            .math_tan,
            .math_exp,
            .math_log,
            .math_log2,
            .math_log10,
            .math_cbrt,
            .math_expm1,
            .math_log1p,
            .throw_exc,
            .catch_exc,
            => true,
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

    fn buildColdAwareRpo(allocator: std.mem.Allocator, f: *const ir.FunctionIr) ![]ir.BlockId {
        const nb = f.blocks.items.len;
        if (nb == 0) return allocator.alloc(ir.BlockId, 0);
        const state = try allocator.alloc(u8, nb);
        defer allocator.free(state);
        @memset(state, 0);

        var postorder: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer postorder.deinit(allocator);
        var stack: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer stack.deinit(allocator);

        if (!f.blocks.items[0].is_dead) try stack.append(allocator, 0);
        while (stack.items.len > 0) {
            const bid = stack.items[stack.items.len - 1];
            if (state[bid] == 2) {
                _ = stack.pop();
                continue;
            }
            if (state[bid] == 1) {
                _ = stack.pop();
                state[bid] = 2;
                try postorder.append(allocator, bid);
                continue;
            }
            state[bid] = 1;
            var hot_succs: std.ArrayListUnmanaged(ir.BlockId) = .empty;
            defer hot_succs.deinit(allocator);
            var cold_succs: std.ArrayListUnmanaged(ir.BlockId) = .empty;
            defer cold_succs.deinit(allocator);

            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.catch_block) |cb| {
                    if (cb < nb and !f.blocks.items[cb].is_dead and state[cb] == 0) try cold_succs.append(allocator, cb);
                }
                if (ins.op == .br) {
                    const tb = ins.target_block;
                    if (tb < nb and !f.blocks.items[tb].is_dead and state[tb] == 0) {
                        if (f.blocks.items[tb].is_cold) try cold_succs.append(allocator, tb) else try hot_succs.append(allocator, tb);
                    }
                } else if (ins.op == .br_if) {
                    for ([_]ir.BlockId{ ins.else_block, ins.target_block }) |tb| {
                        if (tb < nb and !f.blocks.items[tb].is_dead and state[tb] == 0) {
                            if (f.blocks.items[tb].is_cold) try cold_succs.append(allocator, tb) else try hot_succs.append(allocator, tb);
                        }
                    }
                }
            }
            for (hot_succs.items) |s| try stack.append(allocator, s);
            for (cold_succs.items) |s| try stack.append(allocator, s);
        }

        var emit_order: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        errdefer emit_order.deinit(allocator);
        try emit_order.ensureTotalCapacity(allocator, nb);
        var ri = postorder.items.len;
        while (ri > 0) {
            ri -= 1;
            try emit_order.append(allocator, postorder.items[ri]);
        }
        for (f.blocks.items) |blk| {
            if (!blk.is_dead and state[blk.id] != 2) try emit_order.append(allocator, blk.id);
        }
        return emit_order.toOwnedSlice(allocator);
    }

    fn buildRegPlan(self: *X64SsaBackend, f: *const ir.FunctionIr) !RegPlan {
        const n = f.insts.items.len;
        const locs = try self.allocator.alloc(ValLoc, n);
        errdefer self.allocator.free(locs);
        @memset(locs, .none);

        const fused_cmp = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_cmp);
        @memset(fused_cmp, false);

        const fused_shift = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_shift);
        @memset(fused_shift, false);

        const fused_tst = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_tst);
        @memset(fused_tst, false);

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

        // Cold-aware Reverse Post-Order (RPO): places cold blocks after hot blocks while
        // strictly preserving SSA dominance order (`def_pos[v] < use_pos[v]`)!
        const emit_order = try buildColdAwareRpo(self.allocator, f);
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
                if (isInstCallLike(inst)) {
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

        // Fused integer `cmp_*` before `br_if`/`select`, `shl(b, 1|2|3)` before `add_i64` (scaled `LEA`),
        // and `(x & imm32) == 0` / `!= 0` (direct `TEST r64, imm32`)!
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var prev_live: ?ir.ValueId = null;
            for (blk.insts.items, 0..) |iid, bi| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if ((inst.op == .br_if or inst.op == .select) and prev_live != null and inst.a == prev_live.?) {
                    const cmp_id = prev_live.?;
                    const cmp_i = f.insts.items[cmp_id];
                    const is_fp = (cmp_i.a != ir.NONE_VAL and f.insts.items[cmp_i.a].ty == .f64_t) or
                        (cmp_i.b != ir.NONE_VAL and f.insts.items[cmp_i.b].ty == .f64_t);
                    if (isCmpOp(cmp_i.op) and !is_fp and use_count[cmp_id] == 1) {
                        fused_cmp[cmp_id] = true;
                    }
                }
                if (inst.op == .add_i64) {
                    var fused_s = false;
                    inline for (.{ inst.b, inst.a }) |cand_id| {
                        if (!fused_s and cand_id != ir.NONE_VAL and cand_id < n and use_count[cand_id] == 1 and !crosses_block[cand_id] and def_block[cand_id] == bid) {
                            const cand = f.insts.items[cand_id];
                            if (cand.op == .shl and cand.a != ir.NONE_VAL and cand.a < n and cand.b != ir.NONE_VAL and
                                f.insts.items[cand.b].op == .const_i64 and f.insts.items[cand.b].imm_i64 >= 1 and f.insts.items[cand.b].imm_i64 <= 3)
                            {
                                var clean_s = true;
                                var ks = bi;
                                while (ks > 0) {
                                    ks -= 1;
                                    const mid = blk.insts.items[ks];
                                    if (mid == cand_id) break;
                                    const mi = f.insts.items[mid];
                                    if (!mi.dead and (mi.op == .store_local or mi.op == .call_static or mi.op == .call_rt or mi.op == .call_closure)) {
                                        clean_s = false;
                                        break;
                                    }
                                }
                                if (clean_s) {
                                    fused_shift[cand_id] = true;
                                    fused_s = true;
                                    if (def_pos[iid] > last_use_pos[cand.a]) last_use_pos[cand.a] = def_pos[iid];
                                }
                            }
                        }
                    }
                }
                if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and
                    inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n and
                    f.insts.items[inst.a].ty != .f64_t and f.insts.items[inst.b].ty != .f64_t and
                    (f.insts.items[inst.b].op == .const_i64 or f.insts.items[inst.b].op == .const_bool) and
                    f.insts.items[inst.b].imm_i64 == 0 and
                    use_count[inst.a] == 1 and !crosses_block[inst.a] and def_block[inst.a] == bid)
                {
                    const and_i = f.insts.items[inst.a];
                    if (and_i.op == .bit_and and and_i.a != ir.NONE_VAL and and_i.a < n and and_i.b != ir.NONE_VAL and and_i.b < n and
                        f.insts.items[and_i.b].op == .const_i64 and fitsI32(f.insts.items[and_i.b].imm_i64))
                    {
                        var clean_t = true;
                        var kt = bi;
                        while (kt > 0) {
                            kt -= 1;
                            const mid = blk.insts.items[kt];
                            if (mid == inst.a) break;
                            const mi = f.insts.items[mid];
                            if (!mi.dead and (mi.op == .store_local or mi.op == .call_static or mi.op == .call_rt or mi.op == .call_closure)) {
                                clean_t = false;
                                break;
                            }
                        }
                        if (clean_t) {
                            fused_tst[inst.a] = true;
                            if (def_pos[iid] > last_use_pos[and_i.a]) last_use_pos[and_i.a] = def_pos[iid];
                        }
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
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_shift[iid] or fused_tst[iid]) continue;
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
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_shift[iid] or fused_tst[iid]) continue;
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

        var max_outgoing_stack_slots: u32 = 0;
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.op == .call_static or inst.op == .call_closure) {
                const args = f.argSlice(inst);
                const ov = self.countOutgoingStackArgs(f, args);
                if (ov > max_outgoing_stack_slots) max_outgoing_stack_slots = ov;
            }
        }
        const has_stack_params = self.functionHasStackParams(f);

        const shadow: u32 = if (self.abi == .win64 and has_calls) 32 else 0;
        const outgoing_bytes: u32 = max_outgoing_stack_slots * 8;
        const callee_bytes: u32 = @intCast(next_callee * 8);
        const spill_bytes: u32 = spill_count * 8 + stack_obj_bytes;
        const total_below_rbp: u32 = std.mem.alignForward(u32, callee_bytes + spill_bytes + shadow + outgoing_bytes, 16);
        const sub_rsp_bytes: u32 = if (total_below_rbp > callee_bytes) total_below_rbp - callee_bytes else 0;
        const has_frame = has_calls or has_stack_params or next_callee > 0 or sub_rsp_bytes > 0;
        const total_frame_bytes: u32 = if (has_frame) 8 + callee_bytes + sub_rsp_bytes else 0;

        return .{
            .locs = locs,
            .fused_cmp = fused_cmp,
            .fused_shift = fused_shift,
            .fused_tst = fused_tst,
            .use_count = use_count,
            .used_callee_count = next_callee,
            .has_calls = has_calls,
            .has_stack_params = has_stack_params,
            .sub_rsp_bytes = sub_rsp_bytes,
            .total_frame_bytes = total_frame_bytes,
            .gc_reg_bitmap = gc_reg_bitmap,
            .gc_slot_bitmap = gc_slot_bitmap,
            .stack_obj_offsets = stack_obj_offsets,
            .emit_order = emit_order,
        };
    }

    fn countOutgoingStackArgs(self: *const X64SsaBackend, f: *const ir.FunctionIr, args: []const ir.ValueId) u32 {
        if (self.abi == .win64) {
            return if (args.len > 4) @intCast(args.len - 4) else 0;
        }
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_cnt: u32 = 0;
        for (args) |av| {
            if (f.insts.items[av].ty == .f64_t) {
                if (fp_idx < 8) {
                    fp_idx += 1;
                } else {
                    stack_cnt += 1;
                }
            } else {
                if (gpr_idx < 6) {
                    gpr_idx += 1;
                } else {
                    stack_cnt += 1;
                }
            }
        }
        return stack_cnt;
    }

    fn functionHasStackParams(self: *const X64SsaBackend, f: *const ir.FunctionIr) bool {
        if (self.abi == .win64) return f.param_types.items.len > 4;
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        for (f.param_types.items) |pt| {
            if (pt == .f64_t) {
                if (fp_idx < 8) fp_idx += 1 else return true;
            } else {
                if (gpr_idx < 6) gpr_idx += 1 else return true;
            }
        }
        return false;
    }

    fn stackParamOffsetFromRbp(self: *const X64SsaBackend, f: *const ir.FunctionIr, pidx: usize) i32 {
        if (self.abi == .win64) {
            // [rbp+0]=saved rbp, [rbp+8]=ret addr, [rbp+16..+47]=32B shadow, [rbp+48+...]=arg 4+
            return @intCast(16 + 32 + (pidx - 4) * 8);
        }
        // SysV: overflow args pushed left-to-right at [rbp+16 + stack_idx*8].
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_idx: usize = 0;
        const limit = @min(pidx, f.param_types.items.len);
        for (f.param_types.items[0..limit]) |pt| {
            if (pt == .f64_t) {
                if (fp_idx < 8) fp_idx += 1 else stack_idx += 1;
            } else {
                if (gpr_idx < 6) gpr_idx += 1 else stack_idx += 1;
            }
        }
        return @intCast(16 + stack_idx * 8);
    }

    fn emitLoadImm64(self: *X64SsaBackend, dst: x64.Register, imm: i64, preserve_flags: bool) !void {
        if (imm == 0) {
            if (preserve_flags) {
                try self.asm_buf.movRegImmU32(dst, 0);
            } else {
                try self.asm_buf.xorReg32Reg32(dst, dst);
            }
        } else if (imm > 0 and imm <= 0xFFFF_FFFF) {
            try self.asm_buf.movRegImmU32(dst, @intCast(imm));
        } else if (imm >= std.math.minInt(i32) and imm < 0) {
            try self.asm_buf.movRegImm32SignExt(dst, @intCast(imm));
        } else {
            try self.asm_buf.movRegImm64(dst, imm);
        }
    }

    fn loadValToReg(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, tmp: x64.Register) !x64.Register {
        if (id == ir.NONE_VAL or id >= plan.locs.len) {
            try self.asm_buf.xorReg32Reg32(tmp, tmp);
            return tmp;
        }
        switch (plan.locs[id]) {
            .reg => |r| return r,
            .spill => |off| {
                try self.asm_buf.movRegMem(tmp, .rbp, off);
                return tmp;
            },
            .inline_const => |imm| {
                try self.emitLoadImm64(tmp, imm, false);
                return tmp;
            },
            .none => {
                try self.asm_buf.xorReg32Reg32(tmp, tmp);
                return tmp;
            },
        }
    }

    /// Loads a value into a register without clobbering EFLAGS (uses `mov` instead of `xor`).
    fn loadValToRegPreserveFlags(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, tmp: x64.Register) !x64.Register {
        if (id == ir.NONE_VAL or id >= plan.locs.len) {
            try self.asm_buf.movRegImmU32(tmp, 0);
            return tmp;
        }
        switch (plan.locs[id]) {
            .reg => |r| return r,
            .spill => |off| {
                try self.asm_buf.movRegMem(tmp, .rbp, off);
                return tmp;
            },
            .inline_const => |imm| {
                try self.emitLoadImm64(tmp, imm, true);
                return tmp;
            },
            .none => {
                try self.asm_buf.movRegImmU32(tmp, 0);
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
        if (!plan.has_calls and !plan.has_stack_params and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0) return;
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
        if (!plan.has_calls and !plan.has_stack_params and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0) {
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

    fn emitCallSymbol(self: *X64SsaBackend, sym: []const u8) !usize {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
        const rel_pos = self.asm_buf.code.items.len;
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
        const next_ip = self.asm_buf.code.items.len;
        try self.pending_calls.append(self.allocator, .{
            .rel32_pos = rel_pos,
            .next_ip = next_ip,
            .symbol = try self.allocator.dupe(u8, sym),
        });
        return next_ip;
    }

    fn emitLeaRip(self: *X64SsaBackend, dst: x64.Register, pending: PendingRipLea) !void {
        // LEA r64, [rip + rel32]: REX.W (0x48 | (dst.hi<<2)) + 0x8D + ModRM(00, dst.lo, 101) + rel32
        const rex: u8 = if (dst.needsRexPrefix()) 0x4C else 0x48;
        const modrm: u8 = (@as(u8, dst.encodeModRM()) << 3) | 0x05;
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x8D, modrm });
        const rel_pos = self.asm_buf.code.items.len;
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
        var p = pending;
        p.rel32_pos = rel_pos;
        p.next_ip = self.asm_buf.code.items.len;
        try self.pending_leas.append(self.allocator, p);
    }

    fn emitMovqXmmFromRax(self: *X64SsaBackend, xmm_idx: u3) !void {
        // 66 48 0F 6E ModRM(11, xmm_idx, 0=rax)
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0 | (@as(u8, xmm_idx) << 3) });
    }

    fn emitMovqRaxFromXmm(self: *X64SsaBackend, xmm_idx: u3) !void {
        // 66 48 0F 7E ModRM(11, xmm_idx, 0=rax)
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 | (@as(u8, xmm_idx) << 3) });
    }

    fn abiIndexForParam(self: *const X64SsaBackend, f: *const ir.FunctionIr, param_idx: usize, want_fp: bool) usize {
        if (self.abi == .win64) return param_idx;
        var count: usize = 0;
        const limit = @min(param_idx, f.param_types.items.len);
        for (f.param_types.items[0..limit]) |pt| {
            if ((pt == .f64_t) == want_fp) count += 1;
        }
        return count;
    }

    fn emitFunction(self: *X64SsaBackend, f: *const ir.FunctionIr, mod: *const ir.ModuleIr) !void {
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
                try self.emitInst(f, mod, &plan, inst, next_bid, &branches);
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

    fn emitCallArgsX64(self: *X64SsaBackend, f: *const ir.FunctionIr, plan: *const RegPlan, args: []const ir.ValueId) !void {
        const shadow: i32 = if (self.abi == .win64) 32 else 0;
        const max_gpr: usize = if (self.abi == .win64) 4 else 6;
        const max_fp: usize = if (self.abi == .win64) 4 else 8;
        // Pass 1: spill overflow arguments onto pre-allocated outgoing stack frame `[rsp + shadow + k*8]`.
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_idx: i32 = 0;
        for (args, 0..) |av, ai| {
            const is_fp = f.insts.items[av].ty == .f64_t;
            const in_reg = if (self.abi == .win64) (ai < 4) else (if (is_fp) (fp_idx < max_fp) else (gpr_idx < max_gpr));
            if (in_reg) {
                if (is_fp) fp_idx += 1 else gpr_idx += 1;
            } else {
                const ar = try self.loadValToReg(plan, av, .rax);
                try self.asm_buf.movMemReg(.rsp, shadow + stack_idx * 8, ar);
                stack_idx += 1;
            }
        }
        // Pass 2: populate register arguments (Win64 strictly uses rcx/rdx/r8/r9 and xmm0..xmm3; never xmm6..xmm7!).
        gpr_idx = 0;
        fp_idx = 0;
        for (args, 0..) |av, ai| {
            if (f.insts.items[av].ty == .f64_t) {
                const slot_fp = if (self.abi == .win64) ai else fp_idx;
                if (slot_fp < max_fp) {
                    const ar = try self.loadValToReg(plan, av, .rax);
                    if (ar != .rax) try self.asm_buf.movRegReg(.rax, ar);
                    try self.emitMovqXmmFromRax(@intCast(slot_fp));
                    fp_idx += 1;
                }
            } else {
                const slot_g = if (self.abi == .win64) ai else gpr_idx;
                if (slot_g < max_gpr) {
                    const target_r = self.argReg(slot_g);
                    const ar = try self.loadValToReg(plan, av, target_r);
                    if (ar != target_r) try self.asm_buf.movRegReg(target_r, ar);
                    gpr_idx += 1;
                }
            }
        }
    }

    fn emitInst(
        self: *X64SsaBackend,
        f: *const ir.FunctionIr,
        mod: *const ir.ModuleIr,
        plan: *const RegPlan,
        inst: ir.Inst,
        next_bid: ?ir.BlockId,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
        switch (inst.op) {
            .param => {
                if (plan.locs[inst.id] == .none) return;
                const pidx: usize = @intCast(inst.imm_i64);
                const max_fp: usize = if (self.abi == .win64) 4 else 8;
                const max_gpr: usize = if (self.abi == .win64) 4 else 6;
                if (inst.ty == .f64_t) {
                    const fp_i = self.abiIndexForParam(f, pidx, true);
                    if (fp_i < max_fp) {
                        try self.emitMovqRaxFromXmm(@intCast(fp_i));
                        try self.storeRegToVal(plan, inst.id, .rax);
                    } else {
                        const off = self.stackParamOffsetFromRbp(f, pidx);
                        try self.asm_buf.movRegMem(.rax, .rbp, off);
                        try self.storeRegToVal(plan, inst.id, .rax);
                    }
                } else {
                    const gpr_i = self.abiIndexForParam(f, pidx, false);
                    if (gpr_i < max_gpr) {
                        const reg = self.argReg(gpr_i);
                        try self.storeRegToVal(plan, inst.id, reg);
                    } else {
                        const off = self.stackParamOffsetFromRbp(f, pidx);
                        try self.asm_buf.movRegMem(.rax, .rbp, off);
                        try self.storeRegToVal(plan, inst.id, .rax);
                    }
                }
            },
            .const_i64, .const_bool => {}, // inlined at uses
            .const_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.movRegImm64(dst, @bitCast(inst.imm_f64));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .const_str => {
                if (plan.locs[inst.id] == .none) return;
                const sidx: usize = @intCast(inst.imm_i64);
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                try self.emitLeaRip(self.argReg(0), .{
                    .rel32_pos = 0,
                    .next_ip = 0,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.asm_buf.movRegImm64(self.argReg(1), slen);
                _ = try self.emitCallSymbol("__home_rt_str_from_lit");
                try self.storeRegToVal(plan, inst.id, .rax);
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
                    try self.emitLoadImm64(dst, plan.locs[inst.b].inline_const, false);
                    try self.storeRegToVal(plan, inst.a, dst);
                } else {
                    const src = try self.loadValToReg(plan, inst.b, .rax);
                    try self.storeRegToVal(plan, inst.a, src);
                }
            },
            .add_i64, .sub_i64, .mul_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                // Fused 3-operand scaled `LEA dst, [ra + rb*scale]` for `add_i64(a, shl(b, 1|2|3))`!
                if (inst.op == .add_i64 and ((inst.b != ir.NONE_VAL and plan.fused_shift[inst.b]) or (inst.a != ir.NONE_VAL and plan.fused_shift[inst.a]))) {
                    const b_is_s = (inst.b != ir.NONE_VAL and plan.fused_shift[inst.b]);
                    const sh_i = f.insts.items[if (b_is_s) inst.b else inst.a];
                    const base_id = if (b_is_s) inst.a else inst.b;
                    const s_amt = f.insts.items[sh_i.b].imm_i64;
                    const scale: x64.Assembler.SibScale = if (s_amt == 1) .two else if (s_amt == 2) .four else .eight;
                    const ra_s = try self.loadValToReg(plan, base_id, .rax);
                    const rb_s = try self.loadValToReg(plan, sh_i.a, .r10);
                    try self.asm_buf.leaRegMemSib(dst, ra_s, rb_s, scale, 0);
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                // Compute into `work` so we don't clobber `rb` if `dst == rb`.
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                const dst_conflicts_b = (rb_loc == .reg and rb_loc.reg == dst);
                const work: x64.Register = if (dst_conflicts_b) .rax else dst;

                const ra = try self.loadValToReg(plan, inst.a, work);

                // Non-destructive 3-operand `LEA` fast paths (eliminates `mov work, ra` AND 3-cycle `imul`!).
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    if (inst.op == .add_i64 and ra != work and fitsI32(imm)) {
                        try self.asm_buf.leaRegMem(work, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .sub_i64 and ra != work and imm > std.math.minInt(i32) and imm <= std.math.maxInt(i32)) {
                        try self.asm_buf.leaRegMem(work, ra, @intCast(-imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .mul_i64 and ra != .rsp and (imm == 3 or imm == 5 or imm == 9)) {
                        const scale: x64.Assembler.SibScale = if (imm == 3) .two else if (imm == 5) .four else .eight;
                        try self.asm_buf.leaRegMemSib(work, ra, ra, scale, 0);
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    // Non-destructive 3-operand `IMUL r64, r64, imm8/imm32` (saves `mov work, ra` AND uses 4-byte imm8 form!).
                    if (inst.op == .mul_i64 and fitsI32(imm) and !(imm > 0 and ((@as(u64, @intCast(imm)) & (@as(u64, @intCast(imm)) - 1)) == 0))) {
                        const rex: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (ra.needsRexPrefix()) @as(u8, 0x01) else 0);
                        const modrm: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | ra.encodeModRM();
                        if (imm >= -128 and imm <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x6B, modrm, @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            var imm_bytes: [4]u8 = undefined;
                            std.mem.writeInt(i32, &imm_bytes, @intCast(imm), .little);
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x69, modrm, imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                } else if (inst.op == .add_i64 and ra != work) {
                    const rb = try self.loadValToReg(plan, inst.b, .r10);
                    if (rb != .rsp) {
                        try self.asm_buf.leaRegMemSib(work, ra, rb, .one, 0);
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                }

                if (ra != work) try self.asm_buf.movRegReg(work, ra);

                // Immediate fast paths (prefer compact 4-byte `imm8` & 3-byte `shift by 1` encodings!).
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    if (inst.op == .add_i64 and fitsI32(imm)) {
                        const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                        if (imm == 1) {
                            // 3-byte `inc r64`: REX.W + FF /0
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xFF, 0xC0 | work.encodeModRM() });
                        } else if (imm == -1) {
                            // 3-byte `dec r64`: REX.W + FF /1
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xFF, 0xC8 | work.encodeModRM() });
                        } else if (imm >= -128 and imm <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x83, 0xC0 | work.encodeModRM(), @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            try self.asm_buf.addRegImm32(work, @intCast(imm));
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .sub_i64 and fitsI32(imm)) {
                        const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                        if (imm == 1) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xFF, 0xC8 | work.encodeModRM() });
                        } else if (imm == -1) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xFF, 0xC0 | work.encodeModRM() });
                        } else if (imm >= -128 and imm <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x83, 0xE8 | work.encodeModRM(), @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            try self.asm_buf.subRegImm32(work, @intCast(imm));
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .mul_i64 and imm > 0 and ((@as(u64, @intCast(imm)) & (@as(u64, @intCast(imm)) - 1)) == 0)) {
                        const k: u8 = @intCast(@ctz(@as(u64, @intCast(imm))));
                        if (k == 1) {
                            const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xE0 | work.encodeModRM() });
                            try self.storeRegToVal(plan, inst.id, work);
                            return;
                        } else if (k >= 2 and k <= 63) {
                            try self.asm_buf.shlRegImm8(work, k);
                            try self.storeRegToVal(plan, inst.id, work);
                            return;
                        }
                    }
                    if (inst.op == .mul_i64 and fitsI32(imm)) {
                        try self.asm_buf.imulRegImm32(work, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if ((inst.op == .bit_and or inst.op == .bit_or) and fitsI32(imm)) {
                        const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                        const modrm: u8 = (if (inst.op == .bit_and) @as(u8, 0xE0) else @as(u8, 0xC8)) | work.encodeModRM();
                        if (imm >= -128 and imm <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x83, modrm, @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            var imm_bytes: [4]u8 = undefined;
                            std.mem.writeInt(i32, &imm_bytes, @intCast(imm), .little);
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x81, modrm, imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .bit_xor and fitsI32(imm)) {
                        if (imm >= -128 and imm <= 127) {
                            const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x83, 0xF0 | work.encodeModRM(), @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            try self.asm_buf.xorRegImm32(work, @intCast(imm));
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .shl and imm >= 0 and imm <= 63) {
                        if (imm == 1) {
                            const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xE0 | work.encodeModRM() });
                        } else {
                            try self.asm_buf.shlRegImm8(work, @intCast(imm));
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .shr and imm >= 0 and imm <= 63) {
                        const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                        if (imm == 1) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xF8 | work.encodeModRM() });
                        } else {
                            // sar r64, imm8: REX.W + C1 /7 ib
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xC1, 0xF8 | work.encodeModRM(), @intCast(imm) });
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                }

                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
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
                // Signed power-of-2 div/mod strength reduction (4 single-cycle ALU insns vs ~40-cycle `idiv`!):
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    if (imm >= 2) {
                        const u: u64 = @intCast(imm);
                        if ((u & (u - 1)) == 0) {
                            const k: u6 = @intCast(@ctz(u));
                            if (k >= 1 and k <= 62) {
                                // cqo; shr rdx, (64 - k); add rax, rdx
                                try self.asm_buf.cqo();
                                try self.asm_buf.shrRegImm8(.rdx, @intCast(64 - @as(u8, k)));
                                try self.asm_buf.addRegReg(.rax, .rdx);
                                if (inst.op == .div_i64) {
                                    // sar rax, k (48 C1 F8 k)
                                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0xC1, 0xF8, k });
                                } else {
                                    // mod = ((x + bias) & (2^k - 1)) - bias
                                    try self.asm_buf.movRegImm64(.r10, @bitCast(u - 1));
                                    try self.asm_buf.andRegReg(.rax, .r10);
                                    try self.asm_buf.subRegReg(.rax, .rdx);
                                }
                                try self.storeRegToVal(plan, inst.id, .rax);
                                return;
                            }
                        }
                    }
                }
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
                if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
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
            .mod_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                // movq xmm0, rax; movq xmm1, r10; movapd xmm2, xmm0; divsd xmm2, xmm1;
                // roundsd xmm2, xmm2, 3 (trunc); mulsd xmm2, xmm1; subsd xmm0, xmm2; movq rax, xmm0
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
                    0x66, 0x49, 0x0F, 0x6E, 0xCA, // movq xmm1, r10
                    0x66, 0x0F, 0x28, 0xD0, // movapd xmm2, xmm0
                    0xF2, 0x0F, 0x5E, 0xD1, // divsd xmm2, xmm1
                    0x66, 0x0F, 0x3A, 0x0B, 0xD2, 0x03, // roundsd xmm2, xmm2, 3
                    0xF2, 0x0F, 0x59, 0xD1, // mulsd xmm2, xmm1
                    0xF2, 0x0F, 0x5C, 0xC2, // subsd xmm0, xmm2
                    0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .neg_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, dst);
                if (ra != dst) try self.asm_buf.movRegReg(dst, ra);
                try self.asm_buf.movRegImm64(.r10, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
                try self.asm_buf.xorRegReg(dst, .r10);
                try self.storeRegToVal(plan, inst.id, dst);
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
                const is_fp = (inst.a != ir.NONE_VAL and f.insts.items[inst.a].ty == .f64_t) or
                    (inst.b != ir.NONE_VAL and f.insts.items[inst.b].ty == .f64_t);
                if (is_fp) {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                    const rb = try self.loadValToReg(plan, inst.b, .r10);
                    if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                    // movq xmm0, rax; movq xmm1, r10
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0, 0x66, 0x49, 0x0F, 0x6E, 0xCA });
                    try self.asm_buf.xorRegReg(.rax, .rax);
                    if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
        switch (inst.op) {
                        .cmp_gt => {
                            // ucomisd xmm0, xmm1; seta al (CF=0 && ZF=0 -> false on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC1, 0x0F, 0x97, 0xC0 });
                        },
                        .cmp_ge => {
                            // ucomisd xmm0, xmm1; setae al (CF=0 -> false on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC1, 0x0F, 0x93, 0xC0 });
                        },
                        .cmp_lt => {
                            // ucomisd xmm1, xmm0; seta al (b > a -> false on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC8, 0x0F, 0x97, 0xC0 });
                        },
                        .cmp_le => {
                            // ucomisd xmm1, xmm0; setae al (b >= a -> false on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC8, 0x0F, 0x93, 0xC0 });
                        },
                        .cmp_eq => {
                            // ucomisd xmm0, xmm1; sete al; setnp dl; and al, dl (ZF=1 && PF=0 -> false on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC1, 0x0F, 0x94, 0xC0, 0x0F, 0x9B, 0xC2, 0x20, 0xD0 });
                        },
                        .cmp_ne => {
                            // ucomisd xmm0, xmm1; setne al; setp dl; or al, dl (ZF=0 || PF=1 -> true on NaN!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x2E, 0xC1, 0x0F, 0x95, 0xC0, 0x0F, 0x9A, 0xC2, 0x08, 0xD0 });
                        },
                        else => unreachable,
                    }
                    try self.storeRegToVal(plan, inst.id, .rax);
                    return;
                }
                if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and inst.a != ir.NONE_VAL and plan.fused_tst[inst.a]) {
                    // Direct `TEST r64, imm32` (REX.W + F7 /0 id) for `(x & imm32) == 0` / `!= 0`!
                    const and_i = f.insts.items[inst.a];
                    const rx = try self.loadValToReg(plan, and_i.a, .rax);
                    const rex: u8 = if (rx.needsRexPrefix()) 0x49 else 0x48;
                    var imm_bytes: [4]u8 = undefined;
                    std.mem.writeInt(i32, &imm_bytes, @intCast(f.insts.items[and_i.b].imm_i64), .little);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xF7, 0xC0 | rx.encodeModRM(), imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                } else {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                    if (rb_loc == .inline_const and rb_loc.inline_const == 0) {
                        // 3-byte `test ra, ra` sets ZF, SF, and clears OF=0 — valid for ALL 6 signed comparisons against 0!
                        try self.asm_buf.testRegReg(ra, ra);
                    } else if (rb_loc == .inline_const and rb_loc.inline_const >= -128 and rb_loc.inline_const <= 127) {
                        // 4-byte `cmp ra, imm8`: REX.W + 83 /7 ib
                        const rex: u8 = if (ra.needsRexPrefix()) 0x49 else 0x48;
                        const imm8: u8 = @bitCast(@as(i8, @intCast(rb_loc.inline_const)));
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x83, 0xF8 | ra.encodeModRM(), imm8 });
                    } else if (rb_loc == .inline_const and fitsI32(rb_loc.inline_const)) {
                        // Direct 7-byte `cmp ra, imm32` (REX.W + 81 /7 id) instead of loading imm into r10 + cmp!
                        const rex: u8 = if (ra.needsRexPrefix()) 0x49 else 0x48;
                        var imm_bytes: [4]u8 = undefined;
                        std.mem.writeInt(i32, &imm_bytes, @intCast(rb_loc.inline_const), .little);
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x81, 0xF8 | ra.encodeModRM(), imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                    } else {
                        const rb = try self.loadValToReg(plan, inst.b, .r10);
                        try self.asm_buf.cmpRegReg(ra, rb);
                    }
                }
                if (plan.fused_cmp[inst.id] or plan.locs[inst.id] == .none) return;
                try self.asm_buf.xorRegReg(.rax, .rax);
                if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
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
            .select => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.a != ir.NONE_VAL and plan.fused_cmp[inst.a]) {
                    // Fused `cmp` + `select` -> direct `cmovCC rax, r10` without clobbering EFLAGS!
                    const rc = try self.loadValToRegPreserveFlags(plan, inst.c, .rax);
                    if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                    const rb = try self.loadValToRegPreserveFlags(plan, inst.b, .r10);
                    if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                    const cmov_op: u8 = switch (f.insts.items[inst.a].op) {
                        .cmp_eq => 0x44, // cmove
                        .cmp_ne => 0x45, // cmovne
                        .cmp_lt => 0x4C, // cmovl
                        .cmp_le => 0x4E, // cmovle
                        .cmp_gt => 0x4F, // cmovg
                        .cmp_ge => 0x4D, // cmovge
                        else => 0x45,
                    };
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x0F, cmov_op, 0xC2 });
                    try self.storeRegToVal(plan, inst.id, .rax);
                    return;
                }
                const rc = try self.loadValToReg(plan, inst.c, .rax);
                if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                const rcond = try self.loadValToReg(plan, inst.a, .rcx);
                try self.asm_buf.testRegReg(rcond, rcond);
                // cmovne rax, r10 -> 49 0F 45 C2
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x0F, 0x45, 0xC2 });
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
                try self.asm_buf.movRegImm64(self.argReg(1), inst.shape_id);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
                const rel_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
                try self.pending_calls.append(self.allocator, .{
                    .rel32_pos = rel_pos,
                    .next_ip = self.asm_buf.code.items.len,
                    .symbol = try self.allocator.dupe(u8, "__home_rt_obj_alloc_shaped"),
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
            .math_sqrt, .math_floor, .math_ceil, .math_trunc => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x6E, 0xC0 }); // movq xmm0, rax
                if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id]) return;
        switch (inst.op) {
                    .math_sqrt => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x0F, 0x51, 0xC0 }),
                    .math_floor => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x3A, 0x0B, 0xC0, 0x01 }),
                    .math_ceil => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x3A, 0x0B, 0xC0, 0x02 }),
                    .math_trunc => try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x3A, 0x0B, 0xC0, 0x03 }),
                    else => unreachable,
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 }); // movq rax, xmm0
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_abs => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                if (inst.ty == .f64_t) {
                    try self.asm_buf.movRegImm64(.r10, @bitCast(@as(u64, 0x7FFF_FFFF_FFFF_FFFF)));
                    try self.asm_buf.andRegReg(.rax, .r10);
                } else {
                    // Branchless i64 abs: cqo; xor rax, rdx; sub rax, rdx
                    try self.asm_buf.cqo();
                    try self.asm_buf.xorRegReg(.rax, .rdx);
                    try self.asm_buf.subRegReg(.rax, .rdx);
                }
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_min, .math_max => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                if (inst.ty == .f64_t) {
                    // ECMA-262 Math.min/max: propagate NaN from EITHER operand and preserve -0.0 vs +0.0!
                    //   ucomisd xmm0, xmm1
                    //   jp nan_case (+14)
                    //   je eq_case (+6)
                    //   minsd/maxsd xmm0, xmm1 (4B)
                    //   jmp done (+10)
                    // eq_case:
                    //   orpd/andpd xmm0, xmm1 (4B)
                    //   jmp done (+4)
                    // nan_case:
                    //   addsd xmm0, xmm1 (4B)
                    // done:
                    const mm_opc: u8 = if (inst.op == .math_min) 0x5D else 0x5F; // minsd / maxsd
                    const eq_opc: u8 = if (inst.op == .math_min) 0x56 else 0x54; // orpd / andpd
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                        0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
                        0x66, 0x49, 0x0F, 0x6E, 0xCA, // movq xmm1, r10
                        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
                        0x7A, 14, // jp nan_case
                        0x74, 6, // je eq_case
                        0xF2, 0x0F, mm_opc, 0xC1, // minsd/maxsd xmm0, xmm1
                        0xEB, 10, // jmp done
                        0x66, 0x0F, eq_opc, 0xC1, // orpd/andpd xmm0, xmm1
                        0xEB, 4, // jmp done
                        0xF2, 0x0F, 0x58, 0xC1, // addsd xmm0, xmm1 (propagates NaN)
                        0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
                    });
                } else {
                    try self.asm_buf.cmpRegReg(.rax, .r10);
                    // min: cmovg rax, r10 (49 0F 4F C2); max: cmovl rax, r10 (49 0F 4C C2)
                    const opc: u8 = if (inst.op == .math_min) 0x4F else 0x4C;
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x0F, opc, 0xC2 });
                }
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_imul => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                // imul eax, r10d (41 0F AF C2); movsxd rax, eax (48 63 C0)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0x0F, 0xAF, 0xC2, 0x48, 0x63, 0xC0 });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_clz32 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                // test eax, eax; jz +8 (return 32); bsr eax, eax; xor eax, 31; jmp +5; mov eax, 32
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x85, 0xC0, // test eax, eax
                    0x74, 0x08, // jz +8
                    0x0F, 0xBD, 0xC0, // bsr eax, eax
                    0x83, 0xF0, 0x1F, // xor eax, 31
                    0xEB, 0x05, // jmp +5
                    0xB8, 0x20, 0x00, 0x00, 0x00, // mov eax, 32
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_fround => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
                    0xF2, 0x0F, 0x5A, 0xC0, // cvtsd2ss xmm0, xmm0
                    0xF3, 0x0F, 0x5A, 0xC0, // cvtss2sd xmm0, xmm0
                    0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
                });
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_round, .math_sin, .math_cos, .math_tan, .math_exp, .math_log, .math_log2, .math_log10, .math_cbrt, .math_expm1, .math_log1p => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.emitMovqXmmFromRax(0);
                const sym = switch (inst.op) {
                    .math_round => "__home_rt_math_round",
                    .math_sin => "__home_rt_math_sin",
                    .math_cos => "__home_rt_math_cos",
                    .math_tan => "__home_rt_math_tan",
                    .math_exp => "__home_rt_math_exp",
                    .math_log => "__home_rt_math_log",
                    .math_log2 => "__home_rt_math_log2",
                    .math_log10 => "__home_rt_math_log10",
                    .math_cbrt => "__home_rt_math_cbrt",
                    .math_expm1 => "__home_rt_math_expm1",
                    .math_log1p => "__home_rt_math_log1p",
                    else => unreachable,
                };
                _ = try self.emitCallSymbol(sym);
                try self.emitMovqRaxFromXmm(0);
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .math_pow => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
                    0x66, 0x49, 0x0F, 0x6E, 0xCA, // movq xmm1, r10
                });
                _ = try self.emitCallSymbol("__home_rt_math_pow");
                try self.emitMovqRaxFromXmm(0);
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
                _ = try self.emitCallSymbol("__home_rt_packed_arr_new");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .alloc_packed_array_sized => {
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_new_sized");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_fill => {
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_fill");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_index_of, .packed_array_join => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const a2 = self.argReg(2);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                try self.asm_buf.movRegImm64(a2, inst.imm_i64);
                _ = try self.emitCallSymbol(if (inst.op == .packed_array_index_of) "__home_rt_packed_arr_index_of" else "__home_rt_packed_arr_join");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_reverse => {
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_reverse");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_slice => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const a2 = self.argReg(2);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                const rc = try self.loadValToReg(plan, inst.c, a2);
                if (rc != a2) try self.asm_buf.movRegReg(a2, rc);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_slice");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_pop => {
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_pop");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .packed_array_sum_i64, .packed_array_sum_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const is_fp = (inst.op == .packed_array_sum_f64);
                const arr_r = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(.r10, arr_r, 0); // r10 = data
                try self.asm_buf.movRegMem(.rcx, arr_r, 8); // rcx = len
                // pxor xmm0, xmm0 (66 0F EF C0); pxor xmm1, xmm1 (66 0F EF C9)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xEF, 0xC0, 0x66, 0x0F, 0xEF, 0xC9 });
                // 4-element (32-byte/iter) SSE2 SIMD loop: while rcx >= 4
                const simd_head = self.asm_buf.code.items.len;
                // cmp rcx, 4 (REX.W + 83 /7 04)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xF9, 0x04 });
                const br_to_reduce = try self.emitJcc(.lt);
                const br_to_reduce_next = self.asm_buf.code.items.len;
                // movdqu xmm2, [r10] (F3 41 0F 6F 12); movdqu xmm3, [r10+16] (F3 41 0F 6F 5A 10)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0xF3, 0x41, 0x0F, 0x6F, 0x12,
                    0xF3, 0x41, 0x0F, 0x6F, 0x5A, 0x10,
                });
                if (is_fp) {
                    // addpd xmm0, xmm2; addpd xmm1, xmm3
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC2, 0x66, 0x0F, 0x58, 0xCB });
                } else {
                    // paddq xmm0, xmm2; paddq xmm1, xmm3
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC2, 0x66, 0x0F, 0xD4, 0xCB });
                }
                try self.asm_buf.addRegImm32(.r10, 32);
                try self.asm_buf.subRegImm32(.rcx, 4);
                const back_pos = self.asm_buf.code.items.len;
                try self.asm_buf.jmpRel32(@intCast(@as(i64, @intCast(simd_head)) - @as(i64, @intCast(back_pos + 5))));

                // Horizontal reduce xmm0 + xmm1
                const reduce_pos = self.asm_buf.code.items.len;
                std.mem.writeInt(i32, self.asm_buf.code.items[br_to_reduce..][0..4], @intCast(@as(i64, @intCast(reduce_pos)) - @as(i64, @intCast(br_to_reduce_next))), .little);
                if (is_fp) {
                    // addpd xmm0, xmm1; movhlps xmm1, xmm0 (0F 12 C8); addsd xmm0, xmm1
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC1, 0x0F, 0x12, 0xC8, 0xF2, 0x0F, 0x58, 0xC1 });
                } else {
                    // paddq xmm0, xmm1; pshufd xmm1, xmm0, 0xEE (66 0F 70 C8 EE); paddq xmm0, xmm1; movq rax, xmm0
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC1, 0x66, 0x0F, 0x70, 0xC8, 0xEE, 0x66, 0x0F, 0xD4, 0xC1, 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                }

                // Scalar tail while rcx > 0
                const sc_head = self.asm_buf.code.items.len;
                try self.asm_buf.testRegReg(.rcx, .rcx);
                const br_done = try self.emitJcc(.eq);
                const br_done_next = self.asm_buf.code.items.len;
                if (is_fp) {
                    // addsd xmm0, [r10] (F2 41 0F 58 02)
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x41, 0x0F, 0x58, 0x02 });
                } else {
                    // add rax, [r10] (49 03 02)
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x03, 0x02 });
                }
                try self.asm_buf.addRegImm32(.r10, 8);
                try self.asm_buf.subRegImm32(.rcx, 1);
                const sc_back = self.asm_buf.code.items.len;
                try self.asm_buf.jmpRel32(@intCast(@as(i64, @intCast(sc_head)) - @as(i64, @intCast(sc_back + 5))));

                const done_pos = self.asm_buf.code.items.len;
                std.mem.writeInt(i32, self.asm_buf.code.items[br_done..][0..4], @intCast(@as(i64, @intCast(done_pos)) - @as(i64, @intCast(br_done_next))), .little);
                if (is_fp) try self.emitMovqRaxFromXmm(0);
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .str_concat => {
                const aty = f.insts.items[inst.a].ty;
                const bty = f.insts.items[inst.b].ty;
                if (aty == .js_string_t and bty == .js_string_t) {
                    // Direct fast path: both operands are already strings (0 temp stack frame needed!).
                    const a0 = self.argReg(0);
                    const a1 = self.argReg(1);
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                    const rb = try self.loadValToReg(plan, inst.b, a1);
                    if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                    if (a0 != .rax) try self.asm_buf.movRegReg(a0, .rax);
                    _ = try self.emitCallSymbol("__home_rt_str_concat_simple");
                    try self.storeRegToVal(plan, inst.id, .rax);
                    return;
                }
                // Load raw a -> rax, raw b -> r10, save across conversion calls ABOVE Win64 32B shadow space!
                const scratch_frame: i32 = if (self.abi == .win64) 48 else 16;
                const off_b: i32 = if (self.abi == .win64) 32 else 0;
                const off_a: i32 = off_b + 8;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                try self.asm_buf.subRegImm32(.rsp, scratch_frame);
                try self.asm_buf.movMemReg(.rsp, off_b, .r10);
                if (aty != .js_string_t) {
                    if (aty == .f64_t) {
                        try self.emitMovqXmmFromRax(0);
                        _ = try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else {
                        const a0 = self.argReg(0);
                        if (a0 != .rax) try self.asm_buf.movRegReg(a0, .rax);
                        _ = try self.emitCallSymbol(if (aty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                    }
                }
                // Now rax = str(a); save str(a) at [rsp+off_a], load raw b from [rsp+off_b]
                try self.asm_buf.movMemReg(.rsp, off_a, .rax);
                try self.asm_buf.movRegMem(.rax, .rsp, off_b);
                if (bty != .js_string_t) {
                    if (bty == .f64_t) {
                        try self.emitMovqXmmFromRax(0);
                        _ = try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else {
                        const a0 = self.argReg(0);
                        if (a0 != .rax) try self.asm_buf.movRegReg(a0, .rax);
                        _ = try self.emitCallSymbol(if (bty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                    }
                }
                // arg1 = str(b) (in rax), arg0 = str(a) (at [rsp+off_a]), restore rsp
                const a1 = self.argReg(1);
                if (a1 != .rax) try self.asm_buf.movRegReg(a1, .rax);
                try self.asm_buf.movRegMem(self.argReg(0), .rsp, off_a);
                try self.asm_buf.addRegImm32(.rsp, scratch_frame);
                _ = try self.emitCallSymbol("__home_rt_str_concat_simple");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .str_eq, .str_char_code_at, .str_index_of, .str_ends_with, .str_repeat => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                const sym = switch (inst.op) {
                    .str_eq => "__home_rt_str_eq",
                    .str_char_code_at => "__home_rt_str_char_code_at",
                    .str_index_of => "__home_rt_str_index_of",
                    .str_ends_with => "__home_rt_str_ends_with",
                    else => "__home_rt_str_repeat",
                };
                _ = try self.emitCallSymbol(sym);
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .str_trim, .str_to_upper, .str_to_lower => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const sym = switch (inst.op) {
                    .str_trim => "__home_rt_str_trim",
                    .str_to_upper => "__home_rt_str_to_upper",
                    else => "__home_rt_str_to_lower",
                };
                _ = try self.emitCallSymbol(sym);
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .str_slice, .str_substring => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const a2 = self.argReg(2);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                const rb = try self.loadValToReg(plan, inst.b, a1);
                if (rb != a1) try self.asm_buf.movRegReg(a1, rb);
                const rc = try self.loadValToReg(plan, inst.c, a2);
                if (rc != a2) try self.asm_buf.movRegReg(a2, rc);
                _ = try self.emitCallSymbol(if (inst.op == .str_substring) "__home_rt_str_substring" else "__home_rt_str_slice");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .str_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_str_to_f64");
                try self.emitMovqRaxFromXmm(0);
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .i64_to_str, .bool_to_str => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol(if (inst.op == .bool_to_str) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .f64_to_str => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                try self.emitMovqXmmFromRax(0);
                _ = try self.emitCallSymbol("__home_rt_f64_to_str");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .typeof_val => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.imm_i64 == 0 and inst.a != ir.NONE_VAL) {
                    const a0 = self.argReg(0);
                    const ra = try self.loadValToReg(plan, inst.a, a0);
                    if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                    _ = try self.emitCallSymbol("__home_rt_typeof_nanbox");
                } else {
                    try self.asm_buf.movRegImm64(self.argReg(0), inst.imm_i64);
                    _ = try self.emitCallSymbol("__home_rt_typeof_simple");
                }
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .alloc_closure => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.symbol) |sym| {
                    try self.emitLeaRip(self.argReg(0), .{
                        .rel32_pos = 0,
                        .next_ip = 0,
                        .kind = .local_fn,
                        .symbol = try self.allocator.dupe(u8, sym),
                    });
                } else {
                    try self.asm_buf.xorRegReg(self.argReg(0), self.argReg(0));
                }
                if (inst.a != ir.NONE_VAL) {
                    const a1 = self.argReg(1);
                    const env_r = try self.loadValToReg(plan, inst.a, a1);
                    if (env_r != a1) try self.asm_buf.movRegReg(a1, env_r);
                } else {
                    try self.asm_buf.xorRegReg(self.argReg(1), self.argReg(1));
                }
                _ = try self.emitCallSymbol("__home_rt_closure_new_simple");
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .call_closure => {
                try self.emitCallArgsX64(f, plan, f.argSlice(inst));
                const clo_r = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(.r10, clo_r, 0); // SimpleClosure.fn_ptr
                try self.asm_buf.movRegMem(.r11, clo_r, 8); // SimpleClosure.env_ptr (hidden reg r11)
                // call r10 -> 41 FF D2
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0xFF, 0xD2 });
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(self.asm_buf.code.items.len),
                    .frame_size = plan.total_frame_bytes,
                    .reg_bitmap = plan.gc_reg_bitmap,
                    .stack_slot_bitmap = plan.gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    if (inst.ty == .f64_t) try self.emitMovqRaxFromXmm(0);
                    try self.storeRegToVal(plan, inst.id, .rax);
                }
                if (inst.catch_block) |cb| {
                    _ = try self.emitCallSymbol("__home_rt_has_exc_simple");
                    try self.asm_buf.testRegReg(.rax, .rax);
                    const rel_pos = try self.emitJcc(.ne);
                    try branches.append(self.allocator, .{
                        .rel32_pos = rel_pos,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = cb,
                    });
                }
            },
            .load_closure_env => {
                if (plan.locs[inst.id] == .none) return;
                try self.storeRegToVal(plan, inst.id, .r11);
            },
            .throw_exc => {
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_throw_simple");
                if (inst.catch_block) |cb| {
                    const pos = self.asm_buf.code.items.len;
                    try self.asm_buf.jmpRel32(0);
                    try branches.append(self.allocator, .{
                        .rel32_pos = pos + 1,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = cb,
                    });
                } else {
                    try self.asm_buf.xorRegReg(.rax, .rax);
                    try self.emitEpilogue(plan);
                }
            },
            .catch_exc => {
                _ = try self.emitCallSymbol("__home_rt_take_exc_simple");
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
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const rb = try self.loadValToReg(plan, inst.b, .rcx);
                if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                if (inst.shape_id == 1) {
                    // Counted-loop BCE (`0 <= rcx < arr.len` proven): 2-insn unchecked load, 0 branches, 0 calls!
                    try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                    // mov rax, [r10 + rcx*8] (49 8B 04 CA)
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x8B, 0x04, 0xCA });
                    try self.storeRegToVal(plan, inst.id, .rax);
                    return;
                }
                // Inline bounds-checked fast path (zero C call overhead on x86-64 too!):
                try self.asm_buf.movRegMem(.r10, ra, 8); // r10 = len
                try self.asm_buf.cmpRegReg(.rcx, .r10);
                // jae +10 (73 0A) -> oob (xor eax, eax)
                const br_oob = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x73, 0x00 });
                const body_start = self.asm_buf.code.items.len;
                try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x8B, 0x04, 0xCA }); // mov rax, [r10 + rcx*8]
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp short done
                const oob_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_oob + 1] = @intCast(oob_pos - body_start);
                try self.asm_buf.xorRegReg(.rax, .rax);
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .set_packed_elem => {
                if (inst.shape_id == 1) {
                    // Counted-loop BCE (`0 <= rcx < arr.len` proven): 2-insn unchecked store, 0 branches, 0 calls!
                    const ra = try self.loadValToReg(plan, inst.a, .r10);
                    try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                    const rb = try self.loadValToReg(plan, inst.b, .rcx);
                    if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                    const rc = try self.loadValToReg(plan, inst.c, .rax);
                    if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                    // mov [r10 + rcx*8], rax (49 89 04 CA)
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x89, 0x04, 0xCA });
                    return;
                }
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
            .print_i64, .print_f64, .print_str, .print_val, .print_i64_raw, .print_f64_raw, .print_str_raw, .print_val_raw => {
                if (inst.op == .print_f64 or inst.op == .print_f64_raw) {
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                    try self.emitMovqXmmFromRax(0);
                } else {
                    const a0 = self.argReg(0);
                    const ra = try self.loadValToReg(plan, inst.a, a0);
                    if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                }
                const sym = switch (inst.op) {
                    .print_i64 => "__home_rt_console_log_i64",
                    .print_f64 => "__home_rt_console_log_f64",
                    .print_str => "__home_rt_console_log_str",
                    .print_val => "__home_rt_console_log_val",
                    .print_i64_raw => "__home_rt_console_write_i64",
                    .print_f64_raw => "__home_rt_console_write_f64",
                    .print_str_raw => "__home_rt_console_write_str",
                    else => "__home_rt_console_write_val",
                };
                _ = try self.emitCallSymbol(sym);
            },
            .print_space => _ = try self.emitCallSymbol("__home_rt_console_write_space"),
            .print_nl => _ = try self.emitCallSymbol("__home_rt_console_write_nl"),
            .call_static => {
                try self.emitCallArgsX64(f, plan, f.argSlice(inst));
                const next_ip = try self.emitCallSymbol(inst.symbol orelse "__home_rt_noop");
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(next_ip),
                    .frame_size = plan.total_frame_bytes,
                    .reg_bitmap = plan.gc_reg_bitmap,
                    .stack_slot_bitmap = plan.gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    if (inst.ty == .f64_t) try self.emitMovqRaxFromXmm(0);
                    try self.storeRegToVal(plan, inst.id, .rax);
                }
                if (inst.catch_block) |cb| {
                    _ = try self.emitCallSymbol("__home_rt_has_exc_simple");
                    try self.asm_buf.testRegReg(.rax, .rax);
                    const rel_pos = try self.emitJcc(.ne);
                    try branches.append(self.allocator, .{
                        .rel32_pos = rel_pos,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = cb,
                    });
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
                    if (f.insts.items[inst.a].ty == .f64_t) {
                        try self.emitMovqXmmFromRax(0);
                    }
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

    // Also exercise full feature-parity opcodes (strings, f64 cmp/mod/math, select, SIMD sum, closures, try/catch)
    var f2 = try ir.FunctionIr.init(testing.allocator, "fullParity", .f64_t);
    try f2.param_types.appendSlice(testing.allocator, &.{ .f64_t, .f64_t, .js_array_t });
    const b0 = try f2.addBlock();
    const fp0 = try f2.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 0 });
    const fp1 = try f2.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
    const arrp = try f2.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 2 });
    const sid = try mod.addString("hello-x64");
    const s0 = try f2.emit(b0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = sid });
    const scat = try f2.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = s0, .b = fp0 });
    _ = try f2.emit(b0, .{ .id = 0, .op = .print_str_raw, .ty = .void_t, .a = scat });
    _ = try f2.emit(b0, .{ .id = 0, .op = .print_space, .ty = .void_t });
    _ = try f2.emit(b0, .{ .id = 0, .op = .print_nl, .ty = .void_t });
    const rem = try f2.emit(b0, .{ .id = 0, .op = .mod_f64, .ty = .f64_t, .a = fp0, .b = fp1 });
    const neg = try f2.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = rem });
    const abs_v = try f2.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = neg });
    const flr = try f2.emit(b0, .{ .id = 0, .op = .math_floor, .ty = .f64_t, .a = abs_v });
    const mn = try f2.emit(b0, .{ .id = 0, .op = .math_min, .ty = .f64_t, .a = flr, .b = fp1 });
    const pw = try f2.emit(b0, .{ .id = 0, .op = .math_pow, .ty = .f64_t, .a = mn, .b = fp1 });
    const vsum = try f2.emit(b0, .{ .id = 0, .op = .packed_array_sum_f64, .ty = .f64_t, .a = arrp });
    const cmp = try f2.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = pw, .b = vsum });
    const sel = try f2.emit(b0, .{ .id = 0, .op = .select, .ty = .f64_t, .a = cmp, .b = pw, .c = vsum });
    _ = try f2.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sel });
    try mod.functions.append(testing.allocator, f2);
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
        try testing.expectEqual(@as(usize, 2), res.func_count);
        try testing.expect(res.code_bytes > 100);
        if (case.fmt == .elf) {
            const elf_bytes = try Io.Dir.cwd().readFileAlloc(io, case.path, testing.allocator, std.Io.Limit.limited(256 * 1024));
            defer testing.allocator.free(elf_bytes);
            // ELF64 ET_REL with external calls MUST have 10 sections (including `.rela.text`) and undefined runtime symbols!
            try testing.expectEqual(@as(u16, 10), std.mem.readInt(u16, elf_bytes[60..62], .little));
            try testing.expect(std.mem.indexOf(u8, elf_bytes, ".rela.text") != null);
            try testing.expect(std.mem.indexOf(u8, elf_bytes, "__home_rt_str_from_lit") != null);
        }
    }
}

test "X64SsaBackend sign-extends negative imm32 and preserves Win64 shadow space & XMM6/7" {
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // Test 1: return -1 must emit REX.W C7 C0 FF FF FF FF (sign-extending mov rax, -1), NOT B8 FF FF FF FF!
    var f_neg = try ir.FunctionIr.init(testing.allocator, "retNegOne", .i64_t);
    const b0 = try f_neg.addBlock();
    const c_neg = try f_neg.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
    _ = try f_neg.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = c_neg });
    try mod.functions.append(testing.allocator, f_neg);

    // Test 2: Win64 8-f64-arg call must NOT write xmm4..xmm7 (66 48 0F 6E E0..F8) and must spill args 4..7!
    var f_call = try ir.FunctionIr.init(testing.allocator, "callEightFp", .f64_t);
    for (0..8) |_| try f_call.param_types.append(testing.allocator, .f64_t);
    const b1 = try f_call.addBlock();
    var pvals: [8]ir.ValueId = undefined;
    for (0..8) |i| {
        pvals[i] = try f_call.emit(b1, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = @intCast(i) });
    }
    const span = try f_call.emitCallArgs(&pvals);
    const call_res = try f_call.emit(b1, .{
        .id = 0,
        .op = .call_static,
        .ty = .f64_t,
        .symbol = try f_call.internSymbol("extEight"),
        .args_start = span.start,
        .args_len = span.len,
    });
    _ = try f_call.emit(b1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = call_res });
    try mod.functions.append(testing.allocator, f_call);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .win64, .coff);
    defer be.deinit();
    const out_path = "/tmp/home_aot_x64_p0_test.obj";
    defer Io.Dir.cwd().deleteFile(io, out_path) catch {};
    var res = try be.emitModuleObject(io, &mod, out_path, "p0.ts");
    defer res.deinit(testing.allocator);

    const code = be.asm_buf.code.items;
    const f0_off = be.fn_offsets.get("retNegOne").?;
    const f1_off = be.fn_offsets.get("callEightFp").?;
    const f0_code = code[f0_off..f1_off];
    // Verify sign-extending `mov rax, -1` (`48 C7 C0 FF FF FF FF`), not zero-extending `B8 FF FF FF FF`.
    try testing.expect(std.mem.indexOf(u8, f0_code, &.{ 0x48, 0xC7, 0xC0, 0xFF, 0xFF, 0xFF, 0xFF }) != null);
    try testing.expect(std.mem.indexOf(u8, f0_code, &.{ 0xB8, 0xFF, 0xFF, 0xFF, 0xFF }) == null);

    // Verify Win64 callEightFp never emits `movq xmm4..xmm7, rax` (`66 48 0F 6E E0/E8/F0/F8`).
    const f1_code = code[f1_off..];
    for ([_]u8{ 0xE0, 0xE8, 0xF0, 0xF8 }) |modrm| {
        try testing.expect(std.mem.indexOf(u8, f1_code, &.{ 0x66, 0x48, 0x0F, 0x6E, modrm }) == null);
    }
}

test "X64SsaBackend emits fused cmp+select CMOVcc, 3-operand IMUL imm8, and TEST r,r for signed zero cmp" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "cmovImul", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const mul7 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k7 }); // 3-operand imul imm8 (0x6B)
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const lt0 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = mul7, .b = k0 }); // test r, r
    const sel = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt0, .b = y, .c = k0 }); // cmovl rax, r10 (49 0F 4C C2)
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sel });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Verify 3-operand `imul r64, r64, 7` (opcode 0x6B) and fused `cmovl rax, r10` (`49 0F 4C C2`)!
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x6B) != null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x0F, 0x4C, 0xC2 }) != null);
}

test "X64SsaBackend emits scaled LEA, INC/DEC, and fused TEST r64, imm32" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "leaTestInc", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const sh3 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = b, .b = k3 });
    const lea_v = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a, .b = sh3 }); // scaled LEA [ra + rb*8]!
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const slot = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = lea_v });
    const cur = try f.emit(b0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slot });
    const inc_v = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = cur, .b = k1 }); // 3-byte INC!
    _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slot, .b = inc_v });
    const mask = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x100 });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const masked = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = mask });
    const nz = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = masked, .b = k0 }); // TEST r64, 0x100 (0xF7)!
    const cur2 = try f.emit(b0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slot });
    const sel = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = nz, .b = cur2, .c = k0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sel });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Verify LEA opcode (0x8D), 3-byte INC (0xFF), and fused TEST r64, imm32 (0xF7)!
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x8D) != null);
    try testing.expect(std.mem.indexOfScalar(u8, code, 0xFF) != null);
    try testing.expect(std.mem.indexOfScalar(u8, code, 0xF7) != null);
}
