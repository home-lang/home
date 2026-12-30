//! AArch64 (ARM64) SSA AOT Backend — macOS Mach-O, Linux ELF64, Windows ARM64 COFF (#1087, D017).
//!
//! Lowers verified `ir.ModuleIr` into optimized native ARM64 relocatable object files:
//! - Leaf-first caller-saved allocation (`x9..x15` GPR, `d16..d23` FP) -> zero prologue/epilogue in leaf functions.
//! - Callee-saved persistent pool (`x19..x28` GPR, `d8..d15` FP) with single-SP-update frames.
//! - Entry-block shrink-wrapping (3-instruction zero-prologue fast return for recursive base cases).
//! - Native FP register allocation (`d8..d15` / `d16..d23`) + `fmadd` + 1-instruction hardware `Math.*`.
//! - True stack-frame allocation for `alloc_stack_obj` (zero heap calls).
//! - Shifted-operand ALU fusion (`add`/`sub`/`and`/`orr`/`eor` + `lsl`/`asr`/`lsr`), `madd`/`msub`,
//!   `cbz`/`cbnz`, branchless `select` (`csel`/`fcsel`), logical bitmask `AND`, `MUL` strength reduction,
//!   fused `cmp + br_if`, and fallthrough branch elimination.
//! - Inline bounds-checked packed arrays + 4-way unrolled 128-bit NEON SIMD reductions (`add.2d` / `fadd.2d`).
//! - PIC `.text`-embedded string pool (`adr`), closures, `try`/`catch`/`throw`, and precise `.home_stackmaps`.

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

    /// Encode recorded safepoint entries into the `.home_stackmaps` (`HOMESM01`) binary section format.
    pub fn encodeStackMaps(self: *const EmitResult, allocator: std.mem.Allocator) ![]u8 {
        return aot_rt.stackmap.StackMapTable.encode(allocator, self.stackmaps);
    }
};

const PendingCall = struct {
    pos: usize,
    symbol: []u8,
    is_tail: bool = false,
};

const PendingAdr = struct {
    pos: usize,
    reg: arm64.Assembler.Register,
    kind: enum { string_lit, local_fn },
    str_idx: usize = 0,
    symbol: []u8 = &.{},
};

const PendingBranch = struct {
    pos: usize,
    target_bb: ir.BlockId,
    kind: enum { uncond, cond, cbz, cbnz, tbz, tbnz },
    cond: arm64.Assembler.Cond = .eq,
    reg: arm64.Assembler.Register = .x0,
    bit_pos: u6 = 0,
};

const SignedDivMagic = struct {
    multiplier: i64,
    shift: u6,
};

/// Granlund-Montgomery / Hacker's Delight Ch. 10 64-bit signed division magic constants
/// for any positive non-power-of-two divisor `d >= 3`.
fn computeSignedDivMagic64(d: i64) SignedDivMagic {
    const ad: u64 = @intCast(d);
    const two63: u64 = @as(u64, 1) << 63;
    const anc: u64 = two63 - 1 - (two63 % ad);
    var p: u32 = 63;
    var q1: u64 = two63 / anc;
    var r1: u64 = two63 - q1 * anc;
    var q2: u64 = two63 / ad;
    var r2: u64 = two63 - q2 * ad;
    while (true) {
        p += 1;
        q1 <<= 1;
        r1 <<= 1;
        if (r1 >= anc) {
            q1 += 1;
            r1 -= anc;
        }
        q2 <<= 1;
        r2 <<= 1;
        if (r2 >= ad) {
            q2 += 1;
            r2 -= ad;
        }
        const delta = ad - r2;
        if (!(q1 < delta or (q1 == delta and r1 == 0))) break;
    }
    return .{
        .multiplier = @bitCast(q2 + 1),
        .shift = @intCast(p - 64),
    };
}

pub const Arm64SsaBackend = struct {
    allocator: std.mem.Allocator,
    format: ObjFormat,
    asm_buf: arm64.Assembler,
    fn_offsets: std.StringHashMap(usize),
    symbols: std.ArrayListUnmanaged(dwarf.FuncSymbol) = .empty,
    pending_calls: std.ArrayListUnmanaged(PendingCall) = .empty,
    pending_adrs: std.ArrayListUnmanaged(PendingAdr) = .empty,
    stackmaps: std.ArrayListUnmanaged(aot_rt.stackmap.StackMapEntry) = .empty,
    active_plan: ?*const RegPlan = null,
    cur_inst_pos: u32 = 0,

    const CALLEE_REGS = [_]arm64.Assembler.Register{
        .x19, .x20, .x21, .x22, .x23, .x24, .x25, .x26, .x27, .x28,
    };
    const SCRATCH_REGS = [_]arm64.Assembler.Register{
        .x9, .x10, .x11, .x12, .x13, .x14, .x15,
    };
    const CALLEE_FP_REGS = [_]u5{ 8, 9, 10, 11, 12, 13, 14, 15 };
    const SCRATCH_FP_REGS = [_]u5{ 16, 17, 18, 19, 20, 21, 22, 23 };
    const FP_TMP_A: u5 = 30;
    const FP_TMP_B: u5 = 31;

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
        for (self.pending_adrs.items) |pa| {
            if (pa.symbol.len > 0) self.allocator.free(pa.symbol);
        }
        self.pending_adrs.deinit(self.allocator);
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
            try self.emitFunction(f, mod);
        }

        // Emit 8-byte-aligned PIC string pool after all function code for zero-reloc `adr` loads.
        var str_offsets = try self.allocator.alloc(usize, mod.strings.items.len);
        defer self.allocator.free(str_offsets);
        if (mod.strings.items.len > 0) {
            while (self.asm_buf.getPosition() % 8 != 0) try self.asm_buf.code.append(self.asm_buf.allocator, 0);
            for (mod.strings.items, 0..) |s, si| {
                str_offsets[si] = self.asm_buf.getPosition();
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, s);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0);
            }
            while (self.asm_buf.getPosition() % 4 != 0) try self.asm_buf.code.append(self.asm_buf.allocator, 0);
        }

        // Patch `adr` references to string literals and local closure functions.
        for (self.pending_adrs.items) |pa| {
            const target_pos: usize = switch (pa.kind) {
                .string_lit => if (pa.str_idx < str_offsets.len) str_offsets[pa.str_idx] else pa.pos,
                .local_fn => self.fn_offsets.get(pa.symbol) orelse return error.UndefinedClosureSymbol,
            };
            const delta: i64 = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(pa.pos));
            if (delta < -(1 << 20) or delta >= (1 << 20)) return error.AdrOffsetOutOfRange;
            const u_delta: u32 = @bitCast(@as(i32, @intCast(delta)));
            const immlo: u32 = (u_delta & 0x3) << 29;
            const immhi: u32 = ((u_delta >> 2) & 0x7FFFF) << 5;
            const enc: u32 = 0x10000000 | immlo | immhi | @as(u32, @intFromEnum(pa.reg));
            std.mem.writeInt(u32, self.asm_buf.code.items[pa.pos..][0..4], enc, .little);
        }

        // Resolve intra-module BL calls; collect external relocations for Mach-O / ELF / COFF.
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
            if (self.fn_offsets.get(pc.symbol)) |target_pos| {
                if (pc.is_tail) {
                    try self.asm_buf.patchB(pc.pos, target_pos);
                } else {
                    try self.asm_buf.patchBl(pc.pos, target_pos);
                }
            } else {
                const m_sym = try std.fmt.allocPrint(self.allocator, "_{s}", .{pc.symbol});
                try macho_sym_bufs.append(self.allocator, m_sym);
                try macho_relocs.append(self.allocator, .{
                    .code_offset = @intCast(pc.pos),
                    .symbol = m_sym,
                });
                try elf_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.pos),
                    .symbol = pc.symbol,
                    .r_type = if (pc.is_tail) 282 else 283, // R_AARCH64_JUMP26 : R_AARCH64_CALL26
                    .addend = 0,
                });
                try coff_relocs.append(self.allocator, .{
                    .offset = @intCast(pc.pos),
                    .symbol_name = pc.symbol,
                    .reloc_type = 0x0003, // IMAGE_REL_ARM64_BRANCH26
                });
            }
        }

        const code = self.asm_buf.code.items;
        const base_name = std.fs.path.basename(source_file);

        switch (self.format) {
            .macho => {
                var writer = macho.MachOWriter.init(self.allocator, code, &.{});
                writer.target_arch = .aarch64;
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObject(out_path, macho_relocs.items);
            },
            .elf => {
                var writer = elf.ElfWriter.init(self.allocator, code, &.{});
                writer.target_arch = .aarch64;
                writer.io = io;
                writer.symbols = self.symbols.items;
                writer.source_file = base_name;
                writer.comp_dir = ".";
                try writer.writeObjectWithRelocs(out_path, elf_relocs.items);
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

    const ValLoc = union(enum) {
        none,
        reg: arm64.Assembler.Register,
        fp_reg: u5,
        spill: i32,
        inline_const: i64,
    };

    const GcRootInterval = struct {
        start: u32,
        end: u32,
        is_reg: bool,
        bit_idx: u8,
    };

    const RegPlan = struct {
        locs: []ValLoc,
        def_pos: []u32,
        gc_intervals: []GcRootInterval,
        fused_cmp: []bool,
        fused_cbz: []bool,
        fused_tbz: []bool,
        fused_tst: []bool,
        fused_bitnot: []bool,
        fused_shift: []bool,
        fused_mul: []bool,
        fused_ubfiz: []bool,
        fused_ubfx: []bool,
        fused_sbfx: []bool,
        fused_ror: []bool,
        fused_csel_op: []bool,
        fused_cmn: []bool,
        tail_call: []bool,
        tail_ret: []bool,
        stack_obj_offsets: []i32,
        use_count: []u32,
        used_callee_count: usize,
        used_callee_fp_count: usize,
        has_calls: bool,
        spill_bytes: u32,
        total_frame_bytes: u32,
        gc_reg_bitmap: u32,
        gc_slot_bitmap: u64,
        gc_init_slot_bitmap: u64,
        emit_order: []ir.BlockId,

        fn deinit(self: *RegPlan, allocator: std.mem.Allocator) void {
            allocator.free(self.locs);
            allocator.free(self.def_pos);
            allocator.free(self.gc_intervals);
            allocator.free(self.fused_cmp);
            allocator.free(self.fused_cbz);
            allocator.free(self.fused_tbz);
            allocator.free(self.fused_tst);
            allocator.free(self.fused_bitnot);
            allocator.free(self.fused_shift);
            allocator.free(self.fused_mul);
            allocator.free(self.fused_ubfiz);
            allocator.free(self.fused_ubfx);
            allocator.free(self.fused_sbfx);
            allocator.free(self.fused_ror);
            allocator.free(self.fused_csel_op);
            allocator.free(self.fused_cmn);
            allocator.free(self.tail_call);
            allocator.free(self.tail_ret);
            allocator.free(self.stack_obj_offsets);
            allocator.free(self.use_count);
            allocator.free(self.emit_order);
        }
    };

    fn isInstCallLike(inst: ir.Inst) bool {
        if (inst.op == .set_packed_elem and inst.shape_id == 1) return false;
        if (inst.op == .packed_array_fill) return false;
        return isCallLike(inst.op);
    }

    fn isCallLike(op: ir.Opcode) bool {
        return switch (op) {
            .call_static,
            .call_closure,
            .call_rt,
            .get_prop_ic,
            .set_prop_ic,
            .unbox_i64,
            .unbox_f64,
            .unbox_bool,
            .shape_guard,
            .alloc_array,
            .array_push,
            .get_elem,
            .set_elem,
            .alloc_cell,
            .gc_safepoint,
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
            .str_len,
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

    fn isFpCmp(f: *const ir.FunctionIr, inst: ir.Inst) bool {
        return (inst.a != ir.NONE_VAL and f.insts.items[inst.a].ty == .f64_t) or
            (inst.b != ir.NONE_VAL and f.insts.items[inst.b].ty == .f64_t);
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

    /// IEEE-754 ordered floating-point condition codes after ARM64 `fcmp`:
    /// `.mi` (N==1) for `<` and `.ls` (C==0 || Z==1) for `<=` evaluate to FALSE on NaN (V==1),
    /// whereas signed `.lt`/`.le` would wrongly evaluate to TRUE on NaN!
    fn cmpCondFor(f: *const ir.FunctionIr, inst: ir.Inst) arm64.Assembler.Cond {
        if (!isFpCmp(f, inst)) return cmpCond(inst.op);
        return switch (inst.op) {
            .cmp_eq => .eq,
            .cmp_ne => .ne,
            .cmp_lt => .mi,
            .cmp_le => .ls,
            .cmp_gt => .gt,
            .cmp_ge => .ge,
            else => .ne,
        };
    }

    fn invertCond(cond: arm64.Assembler.Cond) arm64.Assembler.Cond {
        return switch (cond) {
            .eq => .ne,
            .ne => .eq,
            .hs => .lo,
            .lo => .hs,
            .mi => .pl,
            .pl => .mi,
            .vs => .vc,
            .vc => .vs,
            .hi => .ls,
            .ls => .hi,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
            else => .ne,
        };
    }

    fn condBits(cond: arm64.Assembler.Cond) u32 {
        return @intFromEnum(cond);
    }

    fn buildColdAwareRpo(allocator: std.mem.Allocator, f: *const ir.FunctionIr) ![]ir.BlockId {
        const nb = f.blocks.items.len;
        if (nb == 0) return allocator.alloc(ir.BlockId, 0);
        const state = try allocator.alloc(u8, nb); // 0=unvisited, 1=expanded, 2=done
        defer allocator.free(state);
        @memset(state, 0);

        var postorder: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer postorder.deinit(allocator);
        var stack: std.ArrayListUnmanaged(ir.BlockId) = .empty;
        defer stack.deinit(allocator);

        if (!f.blocks.items[0].is_dead) {
            try stack.append(allocator, 0);
        }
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
                    if (cb < nb and !f.blocks.items[cb].is_dead and state[cb] == 0) {
                        try cold_succs.append(allocator, cb);
                    }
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
            if (!blk.is_dead and state[blk.id] != 2) {
                try emit_order.append(allocator, blk.id);
            }
        }
        return emit_order.toOwnedSlice(allocator);
    }

    fn buildRegPlan(self: *Arm64SsaBackend, f: *const ir.FunctionIr) !RegPlan {
        const n = f.insts.items.len;
        const locs = try self.allocator.alloc(ValLoc, n);
        errdefer self.allocator.free(locs);
        @memset(locs, .none);

        const fused_cmp = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_cmp);
        @memset(fused_cmp, false);

        const fused_cbz = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_cbz);
        @memset(fused_cbz, false);

        const fused_tbz = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_tbz);
        @memset(fused_tbz, false);

        const fused_tst = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_tst);
        @memset(fused_tst, false);

        const fused_bitnot = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_bitnot);
        @memset(fused_bitnot, false);

        const fused_shift = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_shift);
        @memset(fused_shift, false);

        const fused_mul = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_mul);
        @memset(fused_mul, false);

        const fused_ubfiz = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_ubfiz);
        @memset(fused_ubfiz, false);

        const fused_ubfx = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_ubfx);
        @memset(fused_ubfx, false);

        const fused_sbfx = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_sbfx);
        @memset(fused_sbfx, false);

        const fused_ror = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_ror);
        @memset(fused_ror, false);

        const fused_csel_op = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_csel_op);
        @memset(fused_csel_op, false);

        const fused_cmn = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_cmn);
        @memset(fused_cmn, false);

        const tail_call = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(tail_call);
        @memset(tail_call, false);

        const tail_ret = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(tail_ret);
        @memset(tail_ret, false);

        const stack_obj_offsets = try self.allocator.alloc(i32, n);
        errdefer self.allocator.free(stack_obj_offsets);
        @memset(stack_obj_offsets, -1);

        const use_count = try self.allocator.alloc(u32, n);
        errdefer self.allocator.free(use_count);
        @memset(use_count, 0);

        const def_block = try self.allocator.alloc(ir.BlockId, n);
        defer self.allocator.free(def_block);
        @memset(def_block, 0);

        const def_pos = try self.allocator.alloc(u32, n);
        errdefer self.allocator.free(def_pos);
        @memset(def_pos, 0);

        const last_use_pos = try self.allocator.alloc(u32, n);
        defer self.allocator.free(last_use_pos);
        @memset(last_use_pos, 0);

        const crosses_block = try self.allocator.alloc(bool, n);
        defer self.allocator.free(crosses_block);
        @memset(crosses_block, false);

        // Cold-aware Reverse Post-Order (RPO): places cold blocks after hot blocks while
        // STRICTLY preserving SSA dominance order (`def_pos[v] < use_pos[v]` for every SSA value)!
        const emit_order = try buildColdAwareRpo(self.allocator, f);
        errdefer self.allocator.free(emit_order);

        var call_positions: std.ArrayListUnmanaged(u32) = .empty;
        defer call_positions.deinit(self.allocator);
        var has_calls = false;
        var pos: u32 = 1;

        // First detect eligible tail calls (`call_static` immediately followed by matching `ret`, no stack args/catch/guard)
        // so tail-call-only functions can skip saving `x29/x30` completely!
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var prev_live: ?ir.ValueId = null;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (inst.op == .ret and prev_live != null) {
                    const cid = prev_live.?;
                    const ci = f.insts.items[cid];
                    if (ci.op == .call_static and ci.catch_block == null and ci.shape_id == 0 and ci.symbol != null and
                        countOutgoingStackArgs(f, f.argSlice(ci)) == 0 and
                        ((ci.ty != .void_t and inst.a == cid and ci.ty == f.return_type) or (ci.ty == .void_t and inst.a == ir.NONE_VAL and f.return_type == .void_t)))
                    {
                        tail_call[cid] = true;
                        tail_ret[iid] = true;
                    }
                }
                prev_live = iid;
            }
        }

        const block_start_pos = try self.allocator.alloc(u32, f.blocks.items.len);
        defer self.allocator.free(block_start_pos);
        @memset(block_start_pos, 0);
        const block_end_pos = try self.allocator.alloc(u32, f.blocks.items.len);
        defer self.allocator.free(block_end_pos);
        @memset(block_end_pos, 0);

        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            block_start_pos[bid] = pos;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                def_block[iid] = bid;
                def_pos[iid] = pos;
                last_use_pos[iid] = pos;
                if (isInstCallLike(inst) and !tail_call[iid]) {
                    has_calls = true;
                    try call_positions.append(self.allocator, pos);
                }
                pos += 1;
            }
            block_end_pos[bid] = pos;
        }

        // Count uses, cross-block uses, and extend last_use_pos.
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

        // Extend each `alloc_local` slot's `last_use_pos` to cover the full live range of any
        // `load_local(slot)` or `store_local(slot, v)` value that may coalesce into the slot's register!
        for (emit_order) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (inst.op == .load_local and inst.a != ir.NONE_VAL and inst.a < n) {
                    if (last_use_pos[iid] > last_use_pos[inst.a]) last_use_pos[inst.a] = last_use_pos[iid];
                } else if (inst.op == .store_local and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n) {
                    if (last_use_pos[inst.b] > last_use_pos[inst.a]) last_use_pos[inst.a] = last_use_pos[inst.b];
                }
            }
        }

        // Compute `first_local_access` for each `alloc_local` BEFORE loop-backedge extension so any
        // loop-carried local has its live interval extended to `[loop_start, loop_end]` across nested loops!
        const first_local_access = try self.allocator.alloc(u32, n);
        defer self.allocator.free(first_local_access);
        @memset(first_local_access, std.math.maxInt(u32));
        for (emit_order) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .alloc_local) {
                    if (ins.imm_i64 != 1) {
                        first_local_access[iid] = def_pos[iid];
                    }
                } else if ((ins.op == .store_local or ins.op == .load_local) and ins.a != ir.NONE_VAL and ins.a < n) {
                    if (def_pos[iid] < first_local_access[ins.a]) first_local_access[ins.a] = def_pos[iid];
                }
            }
        }

        // Extend live intervals across loop backedges (fixed-point for nested loops) so linear-scan
        // register reuse NEVER clobbers a loop-carried variable or outer SSA value!
        var ext_changed = true;
        while (ext_changed) {
            ext_changed = false;
            for (emit_order) |bid| {
                const blk = &f.blocks.items[bid];
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    var targets: [2]ir.BlockId = undefined;
                    var tlen: usize = 0;
                    if (inst.op == .br) {
                        targets[0] = inst.target_block;
                        tlen = 1;
                    } else if (inst.op == .br_if) {
                        targets[0] = inst.target_block;
                        targets[1] = inst.else_block;
                        tlen = 2;
                    }
                    for (targets[0..tlen]) |tgt| {
                        if (tgt < block_start_pos.len and block_start_pos[tgt] > 0 and block_start_pos[tgt] <= def_pos[iid]) {
                            const loop_start = block_start_pos[tgt];
                            const loop_end = block_end_pos[bid];
                            for (0..n) |vid| {
                                if (def_pos[vid] > 0 and def_pos[vid] <= loop_start and last_use_pos[vid] >= loop_start) {
                                    if (last_use_pos[vid] < loop_end) {
                                        last_use_pos[vid] = loop_end;
                                        ext_changed = true;
                                    }
                                    if (first_local_access[vid] < std.math.maxInt(u32) and first_local_access[vid] <= loop_end and first_local_access[vid] > loop_start) {
                                        first_local_access[vid] = loop_start;
                                        ext_changed = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        // Detect intra-block fusions:
        // 1. Adjacent `cmp_*` immediately before `br_if` or `select`
        // 2. Single-use `shl`/`shr`/`ushr` (const 0..63) before `add`/`sub`/`bit_and`/`bit_or`/`bit_xor`
        // 3. Single-use `mul_i64` (reg*reg OR x*(2^s +/- 1)) before `add_i64`/`sub_i64`, or `mul_f64` before `add_f64`
        //    (widened across same block when no intervening `store_local`/call occurs -> enables dual-`madd`!)
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var prev_live: ?ir.ValueId = null;
            for (blk.insts.items, 0..) |iid, bi| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (prev_live) |pid| {
                    const prev = f.insts.items[pid];
                    if (use_count[pid] == 1 and !crosses_block[pid] and (inst.op == .br_if or inst.op == .select) and inst.a == pid and isCmpOp(prev.op)) {
                        fused_cmp[pid] = true;
                        // Fuse integer `cmp_eq(x, 0)` / `cmp_ne(x, 0)` -> `cbz`/`cbnz`, and signed `cmp_lt(x, 0)` / `cmp_ge(x, 0)` -> `tbnz`/`tbz #63`!
                        if (inst.op == .br_if and !isFpCmp(f, prev) and
                            prev.a != ir.NONE_VAL and prev.b != ir.NONE_VAL and
                            (f.insts.items[prev.b].op == .const_i64 or f.insts.items[prev.b].op == .const_bool) and
                            f.insts.items[prev.b].imm_i64 == 0 and
                            (prev.op == .cmp_eq or prev.op == .cmp_ne or
                                (n <= 512 and (prev.op == .cmp_lt or prev.op == .cmp_ge) and f.insts.items[prev.a].ty == .i64_t)))
                        {
                            fused_cbz[pid] = true;
                            if (prev.a < n and def_pos[iid] > last_use_pos[prev.a]) last_use_pos[prev.a] = def_pos[iid];
                            // Further fuse single-use `bit_and(x, 1 << k)` + `cmp_eq/ne(..., 0)` + `br_if` -> single `tbz`/`tbnz`!
                            // 512-inst cap keeps expanded code well within TBZ's ±32 KB (±8,192 insns) range.
                            if (n <= 512 and (prev.op == .cmp_eq or prev.op == .cmp_ne) and prev.a < n and use_count[prev.a] == 1 and !crosses_block[prev.a] and def_block[prev.a] == bid) {
                                const cand = f.insts.items[prev.a];
                                if (cand.op == .bit_and and cand.a != ir.NONE_VAL and cand.a < n and !fused_shift[cand.a] and cand.b != ir.NONE_VAL and
                                    f.insts.items[cand.b].op == .const_i64 and f.insts.items[cand.b].imm_i64 != 0)
                                {
                                    const mask_u: u64 = @bitCast(f.insts.items[cand.b].imm_i64);
                                    if ((mask_u & (mask_u - 1)) == 0) {
                                        var clean_tbz = true;
                                        var k = bi;
                                        while (k > 0) {
                                            k -= 1;
                                            const mid = blk.insts.items[k];
                                            if (mid == prev.a) break;
                                            if (mid == pid) continue;
                                            const mi = f.insts.items[mid];
                                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                                clean_tbz = false;
                                                break;
                                            }
                                        }
                                        if (clean_tbz) {
                                            fused_tbz[prev.a] = true;
                                            if (def_pos[iid] > last_use_pos[cand.a]) last_use_pos[cand.a] = def_pos[iid];
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // Check operands `inst.a` and `inst.b` for fusable same-block shift, mul, UBFIZ, or ROR!
                // CRITICAL: an instruction can fuse AT MOST ONE operand (`fused_one`), except ROR which fuses both shifts of the same base!
                var fused_one = false;
                // 2a. Fuse 64-bit rotate-right `(x >>> k) | (x << (64 - k))` AND 2-register funnel shift `(a << (64 - k)) | (b >>> k)`
                //     -> single-cycle `EXTR Xd, Xn, Xm, #k`!
                if (inst.op == .bit_or and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n and
                    inst.a != inst.b and use_count[inst.a] == 1 and use_count[inst.b] == 1 and
                    !crosses_block[inst.a] and !crosses_block[inst.b] and def_block[inst.a] == bid and def_block[inst.b] == bid)
                {
                    const sa = f.insts.items[inst.a];
                    const sb = f.insts.items[inst.b];
                    const is_ror_pair = ((sa.op == .ushr and sb.op == .shl) or (sa.op == .shl and sb.op == .ushr)) and
                        sa.a != ir.NONE_VAL and sa.a < n and sb.a != ir.NONE_VAL and sb.a < n and
                        !fused_shift[sa.a] and !fused_shift[sb.a] and !fused_ubfiz[sa.a] and !fused_ubfiz[sb.a] and
                        !fused_ubfx[sa.a] and !fused_ubfx[sb.a] and !fused_sbfx[sa.a] and !fused_sbfx[sb.a] and
                        sa.b != ir.NONE_VAL and sb.b != ir.NONE_VAL and
                        f.insts.items[sa.b].op == .const_i64 and f.insts.items[sb.b].op == .const_i64;
                    if (is_ror_pair) {
                        const ka = f.insts.items[sa.b].imm_i64;
                        const kb = f.insts.items[sb.b].imm_i64;
                        if (ka >= 1 and ka <= 63 and kb >= 1 and kb <= 63 and ka + kb == 64) {
                            var clean_ror = true;
                            var seen: u8 = 0;
                            var kr = bi;
                            while (kr > 0) {
                                kr -= 1;
                                const mid = blk.insts.items[kr];
                                if (mid == inst.a or mid == inst.b) {
                                    seen += 1;
                                    if (seen == 2) break;
                                    continue;
                                }
                                const mi = f.insts.items[mid];
                                if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                    clean_ror = false;
                                    break;
                                }
                            }
                            if (clean_ror and seen == 2) {
                                fused_ror[inst.a] = true;
                                fused_ror[inst.b] = true;
                                fused_one = true;
                                if (def_pos[iid] > last_use_pos[sa.a]) last_use_pos[sa.a] = def_pos[iid];
                                if (def_pos[iid] > last_use_pos[sb.a]) last_use_pos[sb.a] = def_pos[iid];
                            }
                        }
                    }
                }
                // 2b. Fuse `(x & ((1 << w) - 1)) << s` (s in 1..63, w in 1..63, s+w <= 64) -> single-cycle `UBFIZ`!
                if (!fused_one and inst.op == .shl and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and
                    f.insts.items[inst.b].op == .const_i64 and f.insts.items[inst.b].imm_i64 >= 1 and f.insts.items[inst.b].imm_i64 <= 63 and
                    use_count[inst.a] == 1 and !crosses_block[inst.a] and def_block[inst.a] == bid)
                {
                    const and_i = f.insts.items[inst.a];
                    if (and_i.op == .bit_and and and_i.a != ir.NONE_VAL and and_i.a < n and and_i.b != ir.NONE_VAL and and_i.b < n) {
                        const s_amt: u32 = @intCast(f.insts.items[inst.b].imm_i64);
                        const b_const = f.insts.items[and_i.b].op == .const_i64;
                        const a_const = f.insts.items[and_i.a].op == .const_i64;
                        if (b_const != a_const) {
                            const mask_i = if (b_const) f.insts.items[and_i.b].imm_i64 else f.insts.items[and_i.a].imm_i64;
                            const base_v = if (b_const) and_i.a else and_i.b;
                            if (mask_i > 0 and !fused_shift[base_v] and !fused_bitnot[base_v] and !fused_ubfx[base_v] and !fused_ubfiz[base_v] and !fused_sbfx[base_v]) {
                                const mask_u: u64 = @intCast(mask_i);
                                if (mask_u < std.math.maxInt(u64) and ((mask_u + 1) & mask_u) == 0) {
                                    const w: u32 = @ctz(mask_u + 1);
                                    if (w >= 1 and s_amt + w <= 64) {
                                        var clean_u = true;
                                        var ku = bi;
                                        while (ku > 0) {
                                            ku -= 1;
                                            const mid = blk.insts.items[ku];
                                            if (mid == inst.a) break;
                                            const mi = f.insts.items[mid];
                                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                                clean_u = false;
                                                break;
                                            }
                                        }
                                        if (clean_u) {
                                            fused_ubfiz[inst.a] = true;
                                            fused_one = true;
                                            if (def_pos[iid] > last_use_pos[base_v]) last_use_pos[base_v] = def_pos[iid];
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // 2b2. Fuse `(x >>> lsb) & ((1 << w) - 1)` or `(x >> lsb) & ((1 << w) - 1)` (lsb in 1..63, lsb+w <= 64) -> single-cycle `UBFX`!
                if (!fused_one and inst.op == .bit_and and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n) {
                    const b_const = f.insts.items[inst.b].op == .const_i64;
                    const a_const = f.insts.items[inst.a].op == .const_i64;
                    if (b_const != a_const) {
                        const mask_i = if (b_const) f.insts.items[inst.b].imm_i64 else f.insts.items[inst.a].imm_i64;
                        const sh_id = if (b_const) inst.a else inst.b;
                        if (mask_i > 0 and use_count[sh_id] == 1 and !crosses_block[sh_id] and def_block[sh_id] == bid) {
                            const mask_u: u64 = @intCast(mask_i);
                            if (mask_u < std.math.maxInt(u64) and ((mask_u + 1) & mask_u) == 0) {
                                const w: u32 = @ctz(mask_u + 1);
                                const sh_i = f.insts.items[sh_id];
                                if ((sh_i.op == .ushr or sh_i.op == .shr) and sh_i.a != ir.NONE_VAL and sh_i.a < n and sh_i.b != ir.NONE_VAL and
                                    !fused_ubfiz[sh_i.a] and !fused_ubfx[sh_i.a] and !fused_sbfx[sh_i.a] and !fused_shift[sh_i.a] and !fused_bitnot[sh_i.a] and
                                    f.insts.items[sh_i.b].op == .const_i64 and f.insts.items[sh_i.b].imm_i64 >= 1 and f.insts.items[sh_i.b].imm_i64 <= 63)
                                {
                                    const lsb: u32 = @intCast(f.insts.items[sh_i.b].imm_i64);
                                    if (w >= 1 and lsb + w <= 64) {
                                        var clean_ux = true;
                                        var kux = bi;
                                        while (kux > 0) {
                                            kux -= 1;
                                            const mid = blk.insts.items[kux];
                                            if (mid == sh_id) break;
                                            const mi = f.insts.items[mid];
                                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                                clean_ux = false;
                                                break;
                                            }
                                        }
                                        if (clean_ux) {
                                            fused_ubfx[sh_id] = true;
                                            fused_one = true;
                                            if (def_pos[iid] > last_use_pos[sh_i.a]) last_use_pos[sh_i.a] = def_pos[iid];
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // 2c. Fuse `(x << l) >> r` (l in 1..63, r in 1..63, l <= r) -> single-cycle `SBFX` / `SXTB` / `SXTH` / `SXTW`!
                if (!fused_one and inst.op == .shr and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and
                    f.insts.items[inst.b].op == .const_i64 and f.insts.items[inst.b].imm_i64 >= 1 and f.insts.items[inst.b].imm_i64 <= 63 and
                    use_count[inst.a] == 1 and !crosses_block[inst.a] and def_block[inst.a] == bid)
                {
                    const shl_i = f.insts.items[inst.a];
                    if (shl_i.op == .shl and shl_i.a != ir.NONE_VAL and shl_i.a < n and shl_i.b != ir.NONE_VAL and
                        !fused_ubfiz[shl_i.a] and !fused_shift[shl_i.a] and !fused_bitnot[shl_i.a] and
                        f.insts.items[shl_i.b].op == .const_i64 and f.insts.items[shl_i.b].imm_i64 >= 1 and
                        f.insts.items[shl_i.b].imm_i64 <= f.insts.items[inst.b].imm_i64)
                    {
                        var clean_sb = true;
                        var ksb = bi;
                        while (ksb > 0) {
                            ksb -= 1;
                            const mid = blk.insts.items[ksb];
                            if (mid == inst.a) break;
                            const mi = f.insts.items[mid];
                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                clean_sb = false;
                                break;
                            }
                        }
                        if (clean_sb) {
                            fused_sbfx[inst.a] = true;
                            fused_one = true;
                            if (def_pos[iid] > last_use_pos[shl_i.a]) last_use_pos[shl_i.a] = def_pos[iid];
                        }
                    }
                }
                // 2d. Fuse `select(cmp, op(rm), rn)` or `select(cmp, rn, op(rm))` where `op(rm)` is `rm + 1` (`CSINC`),
                //     `-rm` (`CSNEG`), or `~rm` (`CSINV`) -> 1 single conditional-select ALU instruction (even when `rn != rm`)!
                if (!fused_one and inst.op == .select and inst.ty != .f64_t and
                    inst.b != ir.NONE_VAL and inst.b < n and inst.c != ir.NONE_VAL and inst.c < n)
                {
                    inline for (.{ .{ inst.b, inst.c }, .{ inst.c, inst.b } }) |pair| {
                        const op_id = pair[0];
                        const other_id = pair[1];
                        if (!fused_one and use_count[op_id] == 1 and !crosses_block[op_id] and def_block[op_id] == bid and
                            !fused_shift[op_id] and !fused_mul[op_id] and !fused_bitnot[op_id] and !fused_ubfiz[op_id] and !fused_sbfx[op_id] and !fused_ror[op_id] and !fused_csel_op[op_id])
                        {
                            const op_i = f.insts.items[op_id];
                            const src_id = op_i.a;
                            const has_valid_src = (src_id != ir.NONE_VAL and src_id < n and
                                !fused_shift[src_id] and !fused_mul[src_id] and !fused_bitnot[src_id] and !fused_ubfiz[src_id] and !fused_sbfx[src_id] and !fused_ror[src_id] and !fused_csel_op[src_id]);
                            const other_clean = !fused_shift[other_id] and !fused_mul[other_id] and !fused_bitnot[other_id] and !fused_ubfiz[other_id] and !fused_sbfx[other_id] and !fused_ror[other_id] and !fused_csel_op[other_id];
                            const is_cinc = has_valid_src and op_i.op == .add_i64 and op_i.b != ir.NONE_VAL and
                                f.insts.items[op_i.b].op == .const_i64 and f.insts.items[op_i.b].imm_i64 == 1;
                            const is_cneg = has_valid_src and op_i.op == .neg_i64;
                            const is_cinv = has_valid_src and op_i.op == .bit_not;
                            if (other_clean and (is_cinc or is_cneg or is_cinv)) {
                                var clean_cs = true;
                                var kcs = bi;
                                while (kcs > 0) {
                                    kcs -= 1;
                                    const mid = blk.insts.items[kcs];
                                    if (mid == op_id) break;
                                    const mi = f.insts.items[mid];
                                    if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                        clean_cs = false;
                                        break;
                                    }
                                }
                                if (clean_cs) {
                                    fused_csel_op[op_id] = true;
                                    fused_one = true;
                                    if (def_pos[iid] > last_use_pos[src_id]) last_use_pos[src_id] = def_pos[iid];
                                    if (def_pos[iid] > last_use_pos[other_id]) last_use_pos[other_id] = def_pos[iid];
                                }
                            }
                        }
                    }
                }
                inline for (.{ inst.a, inst.b }) |cand_id| {
                    if (!fused_one and cand_id != ir.NONE_VAL and cand_id < n and use_count[cand_id] == 1 and !crosses_block[cand_id] and def_block[cand_id] == bid) {
                        const cand = f.insts.items[cand_id];
                        // Ensure no `store_local` or call sits strictly between `cand_id` and `iid`.
                        var clean = true;
                        var k = bi;
                        while (k > 0) {
                            k -= 1;
                            const mid = blk.insts.items[k];
                            if (mid == cand_id) break;
                            const mi = f.insts.items[mid];
                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                clean = false;
                                break;
                            }
                        }
                        if (clean) {
                            const is_pow2_mul = (cand.op == .mul_i64 and cand.a != ir.NONE_VAL and cand.a < n and
                                !fused_ubfiz[cand.a] and !fused_ubfx[cand.a] and !fused_sbfx[cand.a] and
                                cand.b != ir.NONE_VAL and f.insts.items[cand.b].op == .const_i64 and
                                f.insts.items[cand.b].imm_i64 >= 2 and
                                ((@as(u64, @intCast(f.insts.items[cand.b].imm_i64)) & (@as(u64, @intCast(f.insts.items[cand.b].imm_i64)) - 1)) == 0));
                            if (is_pow2_mul or ((cand.op == .shl or cand.op == .shr or cand.op == .ushr) and
                                cand.a != ir.NONE_VAL and cand.a < n and !fused_ubfiz[cand.a] and !fused_ubfx[cand.a] and !fused_sbfx[cand.a] and
                                cand.b != ir.NONE_VAL and f.insts.items[cand.b].op == .const_i64 and
                                f.insts.items[cand.b].imm_i64 >= 0 and f.insts.items[cand.b].imm_i64 <= 63))
                            {
                                const can_fuse_shift = switch (inst.op) {
                                    .add_i64, .bit_and, .bit_or, .bit_xor => true,
                                    .sub_i64 => (cand_id == inst.b),
                                    .neg_i64, .bit_not => (cand_id == inst.a),
                                    .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => (cand_id == inst.b and !isFpCmp(f, inst)),
                                    else => false,
                                };
                                if (can_fuse_shift) {
                                    fused_shift[cand_id] = true;
                                    fused_one = true;
                                    if (cand.a != ir.NONE_VAL and cand.a < n and def_pos[iid] > last_use_pos[cand.a]) {
                                        last_use_pos[cand.a] = def_pos[iid];
                                    }
                                }
                            } else if (cand.op == .mul_i64 and cand.b != ir.NONE_VAL) {
                                const rhs_c = f.insts.items[cand.b];
                                const is_pm1 = (rhs_c.op == .const_i64 and rhs_c.imm_i64 >= 3 and
                                    ((@as(u64, @intCast(rhs_c.imm_i64)) < std.math.maxInt(u64) and ((@as(u64, @intCast(rhs_c.imm_i64)) + 1) & @as(u64, @intCast(rhs_c.imm_i64))) == 0) or
                                        (rhs_c.imm_i64 >= 5 and ((@as(u64, @intCast(rhs_c.imm_i64)) - 1) & (@as(u64, @intCast(rhs_c.imm_i64)) - 2)) == 0)));
                                if (rhs_c.op != .const_i64) {
                                    if (inst.op == .add_i64 or (inst.op == .sub_i64 and cand_id == inst.b) or (inst.op == .neg_i64 and cand_id == inst.a)) {
                                        fused_mul[cand_id] = true;
                                        fused_one = true;
                                        if (cand.a != ir.NONE_VAL and cand.a < n and def_pos[iid] > last_use_pos[cand.a]) last_use_pos[cand.a] = def_pos[iid];
                                        if (cand.b != ir.NONE_VAL and cand.b < n and def_pos[iid] > last_use_pos[cand.b]) last_use_pos[cand.b] = def_pos[iid];
                                    }
                                } else if (is_pm1 and inst.op == .add_i64) {
                                    fused_mul[cand_id] = true;
                                    fused_one = true;
                                    if (cand.a != ir.NONE_VAL and cand.a < n and def_pos[iid] > last_use_pos[cand.a]) last_use_pos[cand.a] = def_pos[iid];
                                }
                            } else if (cand.op == .mul_f64 and (inst.op == .add_f64 or inst.op == .sub_f64 or (inst.op == .neg_f64 and cand_id == inst.a))) {
                                fused_mul[cand_id] = true;
                                fused_one = true;
                                if (cand.a != ir.NONE_VAL and cand.a < n and def_pos[iid] > last_use_pos[cand.a]) last_use_pos[cand.a] = def_pos[iid];
                                if (cand.b != ir.NONE_VAL and cand.b < n and def_pos[iid] > last_use_pos[cand.b]) last_use_pos[cand.b] = def_pos[iid];
                            } else if (cand.op == .bit_not and cand.a != ir.NONE_VAL and cand.a < n and
                                !fused_ubfiz[cand.a] and !fused_ubfx[cand.a] and !fused_sbfx[cand.a] and !fused_bitnot[cand.a] and !fused_mul[cand.a] and !fused_ror[cand.a] and
                                (inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor))
                            {
                                // Fuse `a & ~b` -> `bic`, `a | ~b` -> `orn`, `a ^ ~b` -> `eon`
                                // AND 2-level `a & ~(b << k)` -> single-cycle `bic/orn/eon dst, rn, rm, shift #k`!
                                fused_bitnot[cand_id] = true;
                                fused_one = true;
                                if (fused_shift[cand.a]) {
                                    const sh_i = f.insts.items[cand.a];
                                    if (sh_i.a != ir.NONE_VAL and sh_i.a < n and def_pos[iid] > last_use_pos[sh_i.a]) {
                                        last_use_pos[sh_i.a] = def_pos[iid];
                                    }
                                } else if (def_pos[iid] > last_use_pos[cand.a]) {
                                    last_use_pos[cand.a] = def_pos[iid];
                                }
                            }
                        }
                    }
                }
                // Fuse `(a & b) == 0` / `(a & b) != 0` AND `(a & (b << k)) == 0` into single-instruction `tst rn, rm[, shift #k]`!
                if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and !isFpCmp(f, inst) and
                    inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n and
                    (f.insts.items[inst.b].op == .const_i64 or f.insts.items[inst.b].op == .const_bool) and
                    f.insts.items[inst.b].imm_i64 == 0 and
                    use_count[inst.a] == 1 and !crosses_block[inst.a] and def_block[inst.a] == bid)
                {
                    const and_c = f.insts.items[inst.a];
                    if (and_c.op == .bit_and and and_c.a != ir.NONE_VAL and and_c.a < n and and_c.b != ir.NONE_VAL and and_c.b < n and
                        !(fused_shift[and_c.a] and fused_shift[and_c.b]) and !fused_bitnot[and_c.a] and !fused_bitnot[and_c.b] and !fused_ubfx[and_c.a] and !fused_ubfx[and_c.b])
                    {
                        var clean_tst = true;
                        var kt = bi;
                        while (kt > 0) {
                            kt -= 1;
                            const mid = blk.insts.items[kt];
                            if (mid == inst.a) break;
                            const mi = f.insts.items[mid];
                            if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                clean_tst = false;
                                break;
                            }
                        }
                        if (clean_tst) {
                            fused_tst[inst.a] = true;
                            if (fused_shift[and_c.a]) {
                                const sh_a = f.insts.items[and_c.a];
                                if (sh_a.a != ir.NONE_VAL and sh_a.a < n and def_pos[iid] > last_use_pos[sh_a.a]) last_use_pos[sh_a.a] = def_pos[iid];
                            } else if (def_pos[iid] > last_use_pos[and_c.a]) {
                                last_use_pos[and_c.a] = def_pos[iid];
                            }
                            if (fused_shift[and_c.b]) {
                                const sh_b = f.insts.items[and_c.b];
                                if (sh_b.a != ir.NONE_VAL and sh_b.a < n and def_pos[iid] > last_use_pos[sh_b.a]) last_use_pos[sh_b.a] = def_pos[iid];
                            } else if (def_pos[iid] > last_use_pos[and_c.b]) {
                                last_use_pos[and_c.b] = def_pos[iid];
                            }
                        }
                    }
                }
                // Fuse `a == -b` / `a != -b` AND `a == -(b << k)` into single-instruction `CMN ra, rb[, shift #k]`!
                // Exact for ALL 64-bit integers (including INT64_MIN) because Z-flag tests `(a +% b) == 0`.
                if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and !isFpCmp(f, inst) and
                    inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n and
                    !fused_tst[inst.a] and !fused_shift[inst.b])
                {
                    const cmn_cands = [_]ir.ValueId{ inst.b, inst.a };
                    for (cmn_cands) |neg_id| {
                        if (use_count[neg_id] == 1 and !crosses_block[neg_id] and def_block[neg_id] == bid) {
                            const neg_i = f.insts.items[neg_id];
                            if (neg_i.op == .neg_i64 and neg_i.a != ir.NONE_VAL and neg_i.a < n and
                                !fused_mul[neg_i.a])
                            {
                                var clean_cmn = true;
                                var kc = bi;
                                while (kc > 0) {
                                    kc -= 1;
                                    const mid = blk.insts.items[kc];
                                    if (mid == neg_id) break;
                                    const mi = f.insts.items[mid];
                                    if (!mi.dead and (mi.op == .store_local or isInstCallLike(mi))) {
                                        clean_cmn = false;
                                        break;
                                    }
                                }
                                if (clean_cmn) {
                                    fused_cmn[neg_id] = true;
                                    if (fused_shift[neg_i.a]) {
                                        const sh_n = f.insts.items[neg_i.a];
                                        if (sh_n.a != ir.NONE_VAL and sh_n.a < n and def_pos[iid] > last_use_pos[sh_n.a]) last_use_pos[sh_n.a] = def_pos[iid];
                                    } else if (def_pos[iid] > last_use_pos[neg_i.a]) {
                                        last_use_pos[neg_i.a] = def_pos[iid];
                                    }
                                    break;
                                }
                            }
                        }
                    }
                }
                prev_live = iid;
            }
        }
        // If `cmp` ended up fused into `cbz`/`cbnz`/`tbz`/`tbnz`, cancel `fused_tst` on its `bit_and` operand
        // (unless `fused_tbz` already took over) so `br_if` still has a materialized register for `cbz`!
        for (f.insts.items) |inst| {
            if (inst.dead or !fused_cbz[inst.id]) continue;
            if (inst.a != ir.NONE_VAL and inst.a < n and fused_tst[inst.a]) {
                fused_tst[inst.a] = false;
            }
            if (inst.a != ir.NONE_VAL and inst.a < n and fused_cmn[inst.a]) {
                fused_cmn[inst.a] = false;
            }
            if (inst.b != ir.NONE_VAL and inst.b < n and fused_cmn[inst.b]) {
                fused_cmn[inst.b] = false;
            }
        }

        // Inline integer/bool constants (0 registers, 0 stack!).
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.op == .const_i64 or inst.op == .const_bool) {
                locs[inst.id] = .{ .inline_const = inst.imm_i64 };
            }
        }

        // Reserve `x15` (hidden closure env register) out of SCRATCH_REGS whenever this function reads it!
        var has_closure_env = false;
        var max_outgoing_stack_slots: usize = 0;
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.op == .load_closure_env) has_closure_env = true;
            if (inst.op == .call_static or inst.op == .call_closure) {
                const ov = countOutgoingStackArgs(f, f.argSlice(inst));
                if (ov > max_outgoing_stack_slots) max_outgoing_stack_slots = ov;
            }
        }
        const scratch_limit: usize = if (has_closure_env) SCRATCH_REGS.len - 1 else SCRATCH_REGS.len;

        var next_leaf_scratch: usize = 0;
        var next_callee: usize = 0;
        var next_leaf_fp: usize = 0;
        var next_callee_fp: usize = 0;
        // Reserve outgoing stack-argument area `[sp + 0 .. outgoing_bytes)` at the bottom of the frame.
        const outgoing_bytes: i32 = @intCast(std.mem.alignForward(usize, max_outgoing_stack_slots * 8, 16));
        var next_spill: i32 = outgoing_bytes;

        // Reserve frame space for non-eliminated `alloc_stack_obj` instances!
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .alloc_stack_obj) continue;
            const slots: usize = if (inst.imm_i64 > 0) @intCast(inst.imm_i64) else 4;
            const sz: i32 = @intCast(std.mem.alignForward(usize, aot_rt.AotObjectHeader.SLOTS_OFFSET + slots * 8, 16));
            next_spill = std.mem.alignForward(i32, next_spill, 16);
            stack_obj_offsets[inst.id] = next_spill;
            next_spill += sz;
        }
        const stack_obj_end = next_spill;

        // Priority 1: `alloc_local` mutable variables with whole-function linear-scan register reuse!
        var leaf_gpr_free: [SCRATCH_REGS.len]u32 = @splat(0);
        var callee_gpr_free: [CALLEE_REGS.len]u32 = @splat(0);
        var leaf_fp_free: [SCRATCH_FP_REGS.len]u32 = @splat(0);
        var callee_fp_free: [CALLEE_FP_REGS.len]u32 = @splat(0);

        var local_ids: std.ArrayListUnmanaged(ir.ValueId) = .empty;
        defer local_ids.deinit(self.allocator);
        for (emit_order) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (!inst.dead and inst.op == .alloc_local) {
                    try local_ids.append(self.allocator, iid);
                }
            }
        }
        // Sort `alloc_local` intervals by `lstart` ascending for optimal linear-scan register reuse!
        {
            var si: usize = 1;
            while (si < local_ids.items.len) : (si += 1) {
                const key = local_ids.items[si];
                const key_start = if (first_local_access[key] < std.math.maxInt(u32)) first_local_access[key] else def_pos[key];
                var sj = si;
                while (sj > 0) : (sj -= 1) {
                    const prev = local_ids.items[sj - 1];
                    const prev_start = if (first_local_access[prev] < std.math.maxInt(u32)) first_local_access[prev] else def_pos[prev];
                    if (prev_start <= key_start) break;
                    local_ids.items[sj] = prev;
                }
                local_ids.items[sj] = key;
            }
        }
        for (local_ids.items) |iid| {
            const inst = f.insts.items[iid];
            const lstart = if (first_local_access[iid] < std.math.maxInt(u32)) first_local_access[iid] else def_pos[iid];
            const lend = @max(lstart, last_use_pos[iid]);
            if (inst.ty == .f64_t) {
                var placed = false;
                if (!has_calls) {
                    for (0..SCRATCH_FP_REGS.len) |ri| {
                        if (leaf_fp_free[ri] < lstart) {
                            locs[iid] = .{ .fp_reg = SCRATCH_FP_REGS[ri] };
                            leaf_fp_free[ri] = lend;
                            if (ri + 1 > next_leaf_fp) next_leaf_fp = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    for (0..CALLEE_FP_REGS.len) |ri| {
                        if (callee_fp_free[ri] < lstart) {
                            locs[iid] = .{ .fp_reg = CALLEE_FP_REGS[ri] };
                            callee_fp_free[ri] = lend;
                            if (ri + 1 > next_callee_fp) next_callee_fp = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    locs[iid] = .{ .spill = next_spill };
                    next_spill += 8;
                }
            } else {
                var placed = false;
                if (!has_calls) {
                    for (0..scratch_limit) |ri| {
                        if (leaf_gpr_free[ri] < lstart) {
                            locs[iid] = .{ .reg = SCRATCH_REGS[ri] };
                            leaf_gpr_free[ri] = lend;
                            if (ri + 1 > next_leaf_scratch) next_leaf_scratch = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    for (0..CALLEE_REGS.len) |ri| {
                        if (callee_gpr_free[ri] < lstart) {
                            locs[iid] = .{ .reg = CALLEE_REGS[ri] };
                            callee_gpr_free[ri] = lend;
                            if (ri + 1 > next_callee) next_callee = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    locs[iid] = .{ .spill = next_spill };
                    next_spill += 8;
                }
            }
        }

        // Coalesce `param` directly into its `alloc_local` slot when all of its non-fused-cmp uses
        // are a single `store_local(slot, param)` before any call (eliminates extra `x21`/`x22` in `_fib`!).
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .param) continue;
            var store_target: ?ir.ValueId = null;
            var ok = true;
            for (f.insts.items) |other| {
                if (other.dead) continue;
                var uses_p = (other.a == inst.id or other.b == inst.id or other.c == inst.id);
                if (!uses_p) {
                    for (f.argSlice(other)) |av| {
                        if (av == inst.id) {
                            uses_p = true;
                            break;
                        }
                    }
                }
                if (!uses_p) continue;
                if (other.op == .store_local and other.b == inst.id and store_target == null) {
                    // Ensure no call precedes this store_local.
                    var after_call = false;
                    for (call_positions.items) |cp| {
                        if (cp < def_pos[other.id]) {
                            after_call = true;
                            break;
                        }
                    }
                    if (after_call) {
                        ok = false;
                        break;
                    }
                    store_target = other.a;
                } else if (isCmpOp(other.op) and fused_cmp[other.id] and def_block[other.id] == 0) {
                    // Used in entry block fused cmp (shrink-wrapped before prologue on raw x0..x7!).
                } else {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                if (store_target) |slot| {
                    if (slot != ir.NONE_VAL and slot < n and f.insts.items[slot].imm_i64 == 1 and (locs[slot] == .reg or locs[slot] == .fp_reg)) {
                        // Ensure no other `alloc_local` shares `locs[slot]` (linear-scan reuse safety).
                        var shared = false;
                        for (local_ids.items) |oid| {
                            if (oid != slot and std.meta.eql(locs[oid], locs[slot])) {
                                shared = true;
                                break;
                            }
                        }
                        if (!shared and (inst.ty == .f64_t) == (locs[slot] == .fp_reg)) {
                            locs[inst.id] = locs[slot];
                        }
                    }
                }
            }
        }

        // Priority 2: `param` values (linear-scan over free persistent regs, respecting `scratch_limit`!).
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .param or use_count[inst.id] == 0 or locs[inst.id] != .none) continue;
            const pstart = def_pos[inst.id];
            const pend = @max(pstart, last_use_pos[inst.id]);
            if (inst.ty == .f64_t) {
                var placed = false;
                if (!has_calls) {
                    for (0..SCRATCH_FP_REGS.len) |ri| {
                        if (leaf_fp_free[ri] < pstart) {
                            locs[inst.id] = .{ .fp_reg = SCRATCH_FP_REGS[ri] };
                            leaf_fp_free[ri] = pend;
                            if (ri + 1 > next_leaf_fp) next_leaf_fp = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    for (0..CALLEE_FP_REGS.len) |ri| {
                        if (callee_fp_free[ri] < pstart) {
                            locs[inst.id] = .{ .fp_reg = CALLEE_FP_REGS[ri] };
                            callee_fp_free[ri] = pend;
                            if (ri + 1 > next_callee_fp) next_callee_fp = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    locs[inst.id] = .{ .spill = next_spill };
                    next_spill += 8;
                }
            } else {
                var placed = false;
                if (!has_calls) {
                    for (0..scratch_limit) |ri| {
                        if (leaf_gpr_free[ri] < pstart) {
                            locs[inst.id] = .{ .reg = SCRATCH_REGS[ri] };
                            leaf_gpr_free[ri] = pend;
                            if (ri + 1 > next_leaf_scratch) next_leaf_scratch = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    for (0..CALLEE_REGS.len) |ri| {
                        if (callee_gpr_free[ri] < pstart) {
                            locs[inst.id] = .{ .reg = CALLEE_REGS[ri] };
                            callee_gpr_free[ri] = pend;
                            if (ri + 1 > next_callee) next_callee = ri + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    locs[inst.id] = .{ .spill = next_spill };
                    next_spill += 8;
                }
            }
        }

        // Precompute next `store_local` position per local slot inside each block in O(B)
        // (eliminates O(B^2) inner scans during load_local and store_local coalescing!).
        const next_store_after = try self.allocator.alloc(u32, n);
        defer self.allocator.free(next_store_after);
        @memset(next_store_after, std.math.maxInt(u32));

        const slot_next_store = try self.allocator.alloc(u32, n);
        defer self.allocator.free(slot_next_store);

        // Coalesce `load_local` when its slot lives in a register and isn't clobbered before last use.
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            @memset(slot_next_store, std.math.maxInt(u32));
            var bi: usize = blk.insts.items.len;
            while (bi > 0) {
                bi -= 1;
                const iid = blk.insts.items[bi];
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (inst.op == .load_local and inst.a != ir.NONE_VAL and inst.a < n) {
                    next_store_after[iid] = slot_next_store[inst.a];
                } else if (inst.op == .store_local and inst.a != ir.NONE_VAL and inst.a < n) {
                    next_store_after[iid] = slot_next_store[inst.a];
                    slot_next_store[inst.a] = def_pos[iid];
                }
            }
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.op != .load_local or crosses_block[iid]) continue;
                const slot = inst.a;
                if (slot == ir.NONE_VAL or slot >= n) continue;
                const slot_loc = locs[slot];
                if (slot_loc != .reg and slot_loc != .fp_reg) continue;
                if (next_store_after[iid] > last_use_pos[iid]) {
                    locs[iid] = slot_loc;
                }
            }
        }

        // Priority 3: Adjacent destination coalescing (including `i = i + 1; cmp i, n`!).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var idx: usize = 0;
            while (idx < blk.insts.items.len) : (idx += 1) {
                const iid = blk.insts.items[idx];
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_tbz[iid] or fused_tst[iid] or fused_bitnot[iid] or fused_shift[iid] or fused_mul[iid] or fused_ubfiz[iid] or fused_ubfx[iid] or fused_sbfx[iid] or fused_ror[iid] or fused_csel_op[iid] or fused_cmn[iid]) continue;
                if (locs[iid] != .none or crosses_block[iid]) continue;

                // Skip zero-instruction coalesced `load_local`s when finding next real emitted instruction!
                var next_live: ?ir.ValueId = null;
                var j = idx + 1;
                while (j < blk.insts.items.len) : (j += 1) {
                    const cand_id = blk.insts.items[j];
                    const cand = f.insts.items[cand_id];
                    if (cand.dead or cand.op == .const_i64 or cand.op == .const_bool) continue;
                    if (cand.op == .load_local and cand.a != ir.NONE_VAL and
                        ((locs[cand_id] == .reg and locs[cand.a] == .reg and locs[cand_id].reg == locs[cand.a].reg) or
                            (locs[cand_id] == .fp_reg and locs[cand.a] == .fp_reg and locs[cand_id].fp_reg == locs[cand.a].fp_reg)))
                    {
                        continue;
                    }
                    next_live = cand_id;
                    break;
                }
                const nid = next_live orelse continue;
                const next = f.insts.items[nid];

                // Allow `op + store_local(slot, op)` even when `op` is ALSO read after `store_local`
                // (e.g. `ni = i + 1; store i, ni; cmp ni, n`) as long as `slot` isn't overwritten before `last_use_pos[iid]`!
                if (next.op == .store_local and next.b == iid and next.a != ir.NONE_VAL and next.a < n and
                    (locs[next.a] == .reg or locs[next.a] == .fp_reg))
                {
                    if ((inst.ty == .f64_t) == (locs[next.a] == .fp_reg)) {
                        if (next_store_after[nid] > last_use_pos[iid]) {
                            locs[iid] = locs[next.a];
                            continue;
                        }
                    }
                }
                if (use_count[iid] != 1) continue;
                if (next.op == .ret and next.a == iid) {
                    locs[iid] = if (inst.ty == .f64_t) .{ .fp_reg = 0 } else .{ .reg = .x0 };
                } else if (inst.ty != .f64_t and next.op == .call_static and f.argSlice(next).len == 1 and f.argSlice(next)[0] == iid) {
                    locs[iid] = .{ .reg = .x0 };
                } else if (inst.ty != .f64_t and inst.op == .call_static and !isCallLike(next.op) and (next.a == iid or next.b == iid or next.c == iid)) {
                    locs[iid] = .{ .reg = .x0 };
                }
            }
        }

        // Priority 4a: First allocate ALL cross-block / cross-call persistent values across the
        // entire function so `next_leaf_scratch` / `next_leaf_fp` are finalized BEFORE intra-block
        // scratch allocation (prevents any collision regardless of block emit order!).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_tbz[iid] or fused_tst[iid] or fused_bitnot[iid] or fused_shift[iid] or fused_mul[iid] or fused_ubfiz[iid] or fused_ubfx[iid] or fused_sbfx[iid] or fused_ror[iid] or fused_csel_op[iid] or fused_cmn[iid]) continue;
                if (locs[iid] != .none or use_count[iid] == 0) continue;

                var crosses_call = false;
                for (call_positions.items) |cp| {
                    if (cp > def_pos[iid] and cp < last_use_pos[iid]) {
                        crosses_call = true;
                        break;
                    }
                }
                if (!crosses_block[iid] and !crosses_call) continue;

                const vstart = def_pos[iid];
                const vend = @max(vstart, last_use_pos[iid]);
                if (inst.ty == .f64_t) {
                    var placed = false;
                    if (!has_calls) {
                        for (0..SCRATCH_FP_REGS.len) |ri| {
                            if (leaf_fp_free[ri] <= vstart) {
                                locs[iid] = .{ .fp_reg = SCRATCH_FP_REGS[ri] };
                                leaf_fp_free[ri] = vend;
                                if (ri + 1 > next_leaf_fp) next_leaf_fp = ri + 1;
                                placed = true;
                                break;
                            }
                        }
                    }
                    if (!placed) {
                        for (0..CALLEE_FP_REGS.len) |ri| {
                            if (callee_fp_free[ri] <= vstart) {
                                locs[iid] = .{ .fp_reg = CALLEE_FP_REGS[ri] };
                                callee_fp_free[ri] = vend;
                                if (ri + 1 > next_callee_fp) next_callee_fp = ri + 1;
                                placed = true;
                                break;
                            }
                        }
                    }
                    if (!placed) {
                        locs[iid] = .{ .spill = next_spill };
                        next_spill += 8;
                    }
                } else {
                    var placed = false;
                    if (!has_calls) {
                        for (0..scratch_limit) |ri| {
                            if (leaf_gpr_free[ri] <= vstart) {
                                locs[iid] = .{ .reg = SCRATCH_REGS[ri] };
                                leaf_gpr_free[ri] = vend;
                                if (ri + 1 > next_leaf_scratch) next_leaf_scratch = ri + 1;
                                placed = true;
                                break;
                            }
                        }
                    }
                    if (!placed) {
                        for (0..CALLEE_REGS.len) |ri| {
                            if (callee_gpr_free[ri] <= vstart) {
                                locs[iid] = .{ .reg = CALLEE_REGS[ri] };
                                callee_gpr_free[ri] = vend;
                                if (ri + 1 > next_callee) next_callee = ri + 1;
                                placed = true;
                                break;
                            }
                        }
                    }
                    if (!placed) {
                        locs[iid] = .{ .spill = next_spill };
                        next_spill += 8;
                    }
                }
            }
        }

        // Priority 4b: Intra-block linear-scan allocation over strictly remaining scratch registers!
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var scratch_free_at: [SCRATCH_REGS.len]u32 = @splat(0);
            var fp_free_at: [SCRATCH_FP_REGS.len]u32 = @splat(0);

            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_tbz[iid] or fused_tst[iid] or fused_bitnot[iid] or fused_shift[iid] or fused_mul[iid] or fused_ubfiz[iid] or fused_ubfx[iid] or fused_sbfx[iid] or fused_ror[iid] or fused_csel_op[iid] or fused_cmn[iid]) continue;
                if (locs[iid] != .none or use_count[iid] == 0) continue;

                if (inst.ty == .f64_t) {
                    var assigned = false;
                    for (next_leaf_fp..SCRATCH_FP_REGS.len) |si| {
                        if (fp_free_at[si] <= def_pos[iid]) {
                            locs[iid] = .{ .fp_reg = SCRATCH_FP_REGS[si] };
                            fp_free_at[si] = last_use_pos[iid];
                            assigned = true;
                            break;
                        }
                    }
                    if (assigned) continue;
                    // Reuse any free callee-saved FP reg before allocating a fresh one.
                    for (0..CALLEE_FP_REGS.len) |ci| {
                        if (callee_fp_free[ci] < def_pos[iid]) {
                            locs[iid] = .{ .fp_reg = CALLEE_FP_REGS[ci] };
                            callee_fp_free[ci] = last_use_pos[iid];
                            if (ci + 1 > next_callee_fp) next_callee_fp = ci + 1;
                            assigned = true;
                            break;
                        }
                    }
                    if (!assigned) {
                        locs[iid] = .{ .spill = next_spill };
                        next_spill += 8;
                    }
                } else {
                    var assigned = false;
                    for (next_leaf_scratch..scratch_limit) |si| {
                        if (scratch_free_at[si] <= def_pos[iid]) {
                            locs[iid] = .{ .reg = SCRATCH_REGS[si] };
                            scratch_free_at[si] = last_use_pos[iid];
                            assigned = true;
                            break;
                        }
                    }
                    if (assigned) continue;
                    // Reuse any free callee-saved GPR before allocating a fresh one.
                    for (0..CALLEE_REGS.len) |ci| {
                        if (callee_gpr_free[ci] < def_pos[iid]) {
                            locs[iid] = .{ .reg = CALLEE_REGS[ci] };
                            callee_gpr_free[ci] = last_use_pos[iid];
                            if (ci + 1 > next_callee) next_callee = ci + 1;
                            assigned = true;
                            break;
                        }
                    }
                    if (!assigned) {
                        locs[iid] = .{ .spill = next_spill };
                        next_spill += 8;
                    }
                }
            }
        }

        // Lay out the final frame: outgoing args, GC-traced spills, stack objects, other spills.
        // Stack maps can only name the 64 lowest slots, so GC-traced spills go first and share slots
        // when their live intervals are disjoint and `gcSlotIsShareable` allows it.
        if (next_spill > stack_obj_end) {
            var spills: std.ArrayListUnmanaged(GcSpill) = .empty;
            defer spills.deinit(self.allocator);
            const block_index = try self.allocator.alloc(u32, f.blocks.items.len);
            defer self.allocator.free(block_index);
            @memset(block_index, 0);
            for (emit_order, 0..) |bid, bi| block_index[bid] = @intCast(bi);
            const entries = try self.blockEntries(f, emit_order, block_index, block_end_pos);
            defer self.allocator.free(entries);

            for (emit_order, 0..) |bid, bi| {
                for (f.blocks.items[bid].insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (inst.dead) continue;
                    // Each spill is recorded where its slot is first written: a local at its zero-init
                    // or first store, everything else at its definition.
                    const vid = if (inst.op == .store_local) inst.a else iid;
                    if (vid == ir.NONE_VAL or vid >= n) continue;
                    if (!f.insts.items[vid].ty.isGcTraced() or locs[vid] != .spill) continue;
                    const is_local = f.insts.items[vid].op == .alloc_local;
                    if (is_local and first_local_access[vid] != def_pos[iid]) continue;
                    const start = def_pos[iid];
                    const end = @max(start, last_use_pos[vid]);
                    try spills.append(self.allocator, .{
                        .id = vid,
                        .start = start,
                        .end = end,
                        .shareable = inst.op != .param and gcSlotIsShareable(entries, block_start_pos, emit_order, bi, end),
                    });
                }
            }

            const assigned = try self.allocator.alloc(bool, n);
            defer self.allocator.free(assigned);
            @memset(assigned, false);
            var gc_slot_free: std.ArrayListUnmanaged(u32) = .empty;
            defer gc_slot_free.deinit(self.allocator);
            // `spills` is ordered by `start`, so tracking when each slot frees up is enough.
            for (spills.items) |sp| {
                var slot = gc_slot_free.items.len;
                if (sp.shareable) {
                    for (gc_slot_free.items, 0..) |free_at, si| {
                        if (free_at < sp.start) {
                            slot = si;
                            break;
                        }
                    }
                }
                if (slot == gc_slot_free.items.len) try gc_slot_free.append(self.allocator, 0);
                gc_slot_free.items[slot] = if (sp.shareable) sp.end else std.math.maxInt(u32);
                locs[sp.id] = .{ .spill = outgoing_bytes + @as(i32, @intCast(slot * 8)) };
                assigned[sp.id] = true;
            }
            // Locals whose first access is not a write (or was widened to a loop start) get their own slot.
            for (f.insts.items) |inst| {
                if (inst.dead or !inst.ty.isGcTraced() or locs[inst.id] != .spill or assigned[inst.id]) continue;
                locs[inst.id] = .{ .spill = outgoing_bytes + @as(i32, @intCast(gc_slot_free.items.len * 8)) };
                try gc_slot_free.append(self.allocator, std.math.maxInt(u32));
            }

            const gc_bytes: i32 = @intCast(std.mem.alignForward(usize, gc_slot_free.items.len * 8, 16));
            for (stack_obj_offsets) |*off| {
                if (off.* >= 0) off.* += gc_bytes;
            }
            next_spill = stack_obj_end + gc_bytes;
            for (f.insts.items) |inst| {
                if (inst.dead or inst.ty.isGcTraced() or locs[inst.id] != .spill) continue;
                locs[inst.id] = .{ .spill = next_spill };
                next_spill += 8;
            }
        }

        // Compute per-safepoint live GC root intervals (and fail closed if GC spill slot index >= 64).
        var gc_reg_bitmap: u32 = 0;
        var gc_slot_bitmap: u64 = 0;
        var gc_init_slot_bitmap: u64 = 0;
        var gc_intervals_list: std.ArrayListUnmanaged(GcRootInterval) = .empty;
        errdefer gc_intervals_list.deinit(self.allocator);
        for (f.insts.items) |inst| {
            if (inst.dead or !inst.ty.isGcTraced()) continue;
            const iv_start: u32 = if (inst.op == .alloc_local and first_local_access[inst.id] < std.math.maxInt(u32))
                first_local_access[inst.id]
            else
                def_pos[inst.id];
            const iv_end: u32 = @max(iv_start, last_use_pos[inst.id]);
            switch (locs[inst.id]) {
                .reg => |r| {
                    for (CALLEE_REGS, 0..) |cr, ci| {
                        if (cr == r) {
                            gc_reg_bitmap |= (@as(u32, 1) << @intCast(ci));
                            try gc_intervals_list.append(self.allocator, .{
                                .start = iv_start,
                                .end = iv_end,
                                .is_reg = true,
                                .bit_idx = @intCast(ci),
                            });
                            break;
                        }
                    }
                },
                .spill => |off| {
                    const slot_idx: usize = @intCast(@divExact(off, 8));
                    if (slot_idx >= 64) return error.TooManyGcSpillSlots;
                    gc_slot_bitmap |= (@as(u64, 1) << @intCast(slot_idx));
                    gc_init_slot_bitmap |= (@as(u64, 1) << @intCast(slot_idx));
                    try gc_intervals_list.append(self.allocator, .{
                        .start = iv_start,
                        .end = iv_end,
                        .is_reg = false,
                        .bit_idx = @intCast(slot_idx),
                    });
                },
                else => {},
            }
        }
        const gc_intervals = try gc_intervals_list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(gc_intervals);

        const spill_bytes: u32 = if (next_spill > 0)
            std.mem.alignForward(u32, @intCast(next_spill), 16)
        else
            0;
        const callee_pairs: u32 = @intCast((next_callee + 1) / 2);
        const fp_pairs: u32 = @intCast((next_callee_fp + 1) / 2);
        const total_frame_bytes: u32 = (if (has_calls) @as(u32, 16) else 0) + callee_pairs * 16 + fp_pairs * 16 + spill_bytes;

        return .{
            .locs = locs,
            .def_pos = def_pos,
            .gc_intervals = gc_intervals,
            .fused_cmp = fused_cmp,
            .fused_cbz = fused_cbz,
            .fused_tbz = fused_tbz,
            .fused_tst = fused_tst,
            .fused_bitnot = fused_bitnot,
            .fused_shift = fused_shift,
            .fused_mul = fused_mul,
            .fused_ubfiz = fused_ubfiz,
            .fused_ubfx = fused_ubfx,
            .fused_sbfx = fused_sbfx,
            .fused_ror = fused_ror,
            .fused_csel_op = fused_csel_op,
            .fused_cmn = fused_cmn,
            .tail_call = tail_call,
            .tail_ret = tail_ret,
            .stack_obj_offsets = stack_obj_offsets,
            .use_count = use_count,
            .used_callee_count = next_callee,
            .used_callee_fp_count = next_callee_fp,
            .has_calls = has_calls,
            .spill_bytes = spill_bytes,
            .total_frame_bytes = total_frame_bytes,
            .gc_reg_bitmap = gc_reg_bitmap,
            .gc_slot_bitmap = gc_slot_bitmap,
            .gc_init_slot_bitmap = gc_init_slot_bitmap,
            .emit_order = emit_order,
        };
    }

    const GcSpill = struct {
        id: ir.ValueId,
        start: u32,
        end: u32,
        shareable: bool,
    };

    /// How control can enter a block, in terms of emit order.
    const BlockEntry = struct {
        /// Emit index of the earliest predecessor (`maxInt` if there is none).
        first_pred: u32 = std.math.maxInt(u32),
        /// Position just past the end of the latest predecessor that jumps backwards to this block.
        backedge_end: u32 = 0,
    };

    fn blockEntries(self: *Arm64SsaBackend, f: *const ir.FunctionIr, emit_order: []const ir.BlockId, block_index: []const u32, block_end_pos: []const u32) ![]BlockEntry {
        const entries = try self.allocator.alloc(BlockEntry, emit_order.len);
        @memset(entries, .{});
        for (emit_order, 0..) |bid, bi| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                const targets = [_]?ir.BlockId{
                    inst.catch_block,
                    if (inst.op == .br or inst.op == .br_if) inst.target_block else null,
                    if (inst.op == .br_if) inst.else_block else null,
                };
                for (targets) |target| {
                    const t = target orelse continue;
                    if (t >= f.blocks.items.len or f.blocks.items[t].is_dead) continue;
                    const e = &entries[block_index[t]];
                    e.first_pred = @min(e.first_pred, @as(u32, @intCast(bi)));
                    if (bi >= block_index[t]) e.backedge_end = @max(e.backedge_end, block_end_pos[bid]);
                }
            }
        }
        return entries;
    }

    /// A value written in the block at emit index `def_bi` and last used at `end` may share its slot
    /// only if the slot is certain to hold that value at every safepoint in between. Otherwise a
    /// stack map would report the previous owner's stale pointer as a live root. That holds when no
    /// later block of the interval can be entered from before the defining block, or by a backward
    /// jump from beyond the interval, where the slot may already have a new owner.
    fn gcSlotIsShareable(entries: []const BlockEntry, block_start_pos: []const u32, emit_order: []const ir.BlockId, def_bi: usize, end: u32) bool {
        for (entries[def_bi + 1 ..], emit_order[def_bi + 1 ..]) |entry, bid| {
            if (block_start_pos[bid] > end) return true;
            if (entry.first_pred < def_bi) return false;
            if (entry.backedge_end > end + 1) return false;
        }
        return true;
    }

    fn countOutgoingStackArgs(f: *const ir.FunctionIr, args: []const ir.ValueId) usize {
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_cnt: usize = 0;
        for (args) |av| {
            if (f.insts.items[av].ty == .f64_t) {
                if (fp_idx < 8) fp_idx += 1 else stack_cnt += 1;
            } else {
                if (gpr_idx < 8) gpr_idx += 1 else stack_cnt += 1;
            }
        }
        return stack_cnt;
    }

    fn stackParamSlotIndex(f: *const ir.FunctionIr, param_idx: usize) usize {
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_idx: usize = 0;
        const limit = @min(param_idx, f.param_types.items.len);
        for (f.param_types.items[0..limit]) |pt| {
            if (pt == .f64_t) {
                if (fp_idx < 8) fp_idx += 1 else stack_idx += 1;
            } else {
                if (gpr_idx < 8) gpr_idx += 1 else stack_idx += 1;
            }
        }
        return stack_idx;
    }

    fn encodeArm64FmovImm8(bits_u: u64) ?u8 {
        if ((bits_u & 0x0000_FFFF_FFFF_FFFF) != 0) return null;
        const exp11: u64 = (bits_u >> 52) & 0x7FF;
        if (exp11 < 0x3FC or exp11 > 0x403) return null;
        const sign: u8 = @intCast((bits_u >> 63) & 1);
        const b: u8 = if (exp11 < 0x400) 1 else 0;
        const cd: u8 = @intCast(exp11 & 0x3);
        const efgh: u8 = @intCast((bits_u >> 48) & 0xF);
        return (sign << 7) | (b << 6) | (cd << 4) | efgh;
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

    fn emitRaw32(self: *Arm64SsaBackend, insn: u32) !void {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, insn));
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
    }

    fn emitStpOffset(self: *Arm64SsaBackend, r1: arm64.Assembler.Register, r2: arm64.Assembler.Register, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        try self.emitRaw32(0xA9000000 | (imm7 << 15) | (@as(u32, @intFromEnum(r2)) << 10) | (@as(u32, 31) << 5) | @as(u32, @intFromEnum(r1)));
    }

    fn emitLdpOffset(self: *Arm64SsaBackend, r1: arm64.Assembler.Register, r2: arm64.Assembler.Register, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        try self.emitRaw32(0xA9400000 | (imm7 << 15) | (@as(u32, @intFromEnum(r2)) << 10) | (@as(u32, 31) << 5) | @as(u32, @intFromEnum(r1)));
    }

    fn emitFpStpOffset(self: *Arm64SsaBackend, d1: u5, d2: u5, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        try self.emitRaw32(0x6D0003E0 | (imm7 << 15) | (@as(u32, d2) << 10) | @as(u32, d1));
    }

    fn emitFpLdpOffset(self: *Arm64SsaBackend, d1: u5, d2: u5, byte_off: u32) !void {
        const imm7: u32 = byte_off / 8;
        try self.emitRaw32(0x6D4003E0 | (imm7 << 15) | (@as(u32, d2) << 10) | @as(u32, d1));
    }

    fn emitFpStpPre(self: *Arm64SsaBackend, d1: u5, d2: u5) !void {
        // stp d1, d2, [sp, #-16]! -> 0x6DBF03E0 | (d2<<10) | d1
        try self.emitRaw32(0x6DBF03E0 | (@as(u32, d2) << 10) | @as(u32, d1));
    }

    fn emitFpLdpPost(self: *Arm64SsaBackend, d1: u5, d2: u5) !void {
        // ldp d1, d2, [sp], #16 -> 0x6CC103E0 | (d2<<10) | d1
        try self.emitRaw32(0x6CC103E0 | (@as(u32, d2) << 10) | @as(u32, d1));
    }

    fn emitAddBaseOffset(self: *Arm64SsaBackend, dst: arm64.Assembler.Register, base: arm64.Assembler.Register, off_reg: arm64.Assembler.Register) !void {
        if (base == .sp) {
            // ADD (extended register) Xd, SP, Xm, UXTX #0: decodes Rn=31 as SP (whereas ADD shifted-reg decodes Rn=31 as XZR!).
            const enc: u32 = 0x8B206000 |
                (@as(u32, @intFromEnum(off_reg)) << 16) |
                (@as(u32, 31) << 5) |
                @as(u32, @intFromEnum(dst));
            try self.emitRaw32(enc);
        } else {
            try self.asm_buf.addRegReg(dst, base, off_reg);
        }
    }

    fn emitFpLdrBase(self: *Arm64SsaBackend, d: u5, base: arm64.Assembler.Register, off: i32) !void {
        if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
            const imm12: u32 = @intCast(@divExact(off, 8));
            try self.emitRaw32(0xFD400000 | (imm12 << 10) | (@as(u32, @intFromEnum(base)) << 5) | @as(u32, d));
        } else {
            const addr_tmp: arm64.Assembler.Register = if (base == .x17) .x16 else .x17;
            try self.asm_buf.movRegImm64(addr_tmp, off);
            try self.emitAddBaseOffset(addr_tmp, base, addr_tmp);
            try self.emitRaw32(0xFD400000 | (@as(u32, @intFromEnum(addr_tmp)) << 5) | @as(u32, d));
        }
    }

    fn emitFpStrBase(self: *Arm64SsaBackend, d: u5, base: arm64.Assembler.Register, off: i32) !void {
        if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
            const imm12: u32 = @intCast(@divExact(off, 8));
            try self.emitRaw32(0xFD000000 | (imm12 << 10) | (@as(u32, @intFromEnum(base)) << 5) | @as(u32, d));
        } else {
            const addr_tmp: arm64.Assembler.Register = if (base == .x17) .x16 else .x17;
            try self.asm_buf.movRegImm64(addr_tmp, off);
            try self.emitAddBaseOffset(addr_tmp, base, addr_tmp);
            try self.emitRaw32(0xFD000000 | (@as(u32, @intFromEnum(addr_tmp)) << 5) | @as(u32, d));
        }
    }

    fn emitGprLdrBase(self: *Arm64SsaBackend, dst: arm64.Assembler.Register, base: arm64.Assembler.Register, off: i32) !void {
        if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
            try self.asm_buf.ldrRegMem(dst, base, off);
        } else {
            const addr_tmp: arm64.Assembler.Register = if (base == .x17) .x16 else .x17;
            try self.asm_buf.movRegImm64(addr_tmp, off);
            try self.emitAddBaseOffset(addr_tmp, base, addr_tmp);
            try self.asm_buf.ldrRegMem(dst, addr_tmp, 0);
        }
    }

    fn emitGprStrBase(self: *Arm64SsaBackend, src: arm64.Assembler.Register, base: arm64.Assembler.Register, off: i32) !void {
        if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
            try self.asm_buf.strRegMem(src, base, off);
        } else if (src != .x17 and base != .x17) {
            try self.asm_buf.movRegImm64(.x17, off);
            try self.emitAddBaseOffset(.x17, base, .x17);
            try self.asm_buf.strRegMem(src, .x17, 0);
        } else if (src != .x16 and base != .x16) {
            try self.asm_buf.movRegImm64(.x16, off);
            try self.emitAddBaseOffset(.x16, base, .x16);
            try self.asm_buf.strRegMem(src, .x16, 0);
        } else {
            // Both x16 and x17 are occupied by (src, base) and neither is SP: spill x15 across the store.
            // STR X15, [SP, #-16]! -> 0xF81F0FEF; LDR X15, [SP], #16 -> 0xF84107EF
            try self.emitRaw32(0xF81F0FEF);
            try self.asm_buf.movRegImm64(.x15, off);
            try self.emitAddBaseOffset(.x15, base, .x15);
            try self.asm_buf.strRegMem(src, .x15, 0);
            try self.emitRaw32(0xF84107EF);
        }
    }

    fn emitFpLdrSp(self: *Arm64SsaBackend, d: u5, off: i32) !void {
        try self.emitFpLdrBase(d, .sp, off);
    }

    fn emitFpStrSp(self: *Arm64SsaBackend, d: u5, off: i32) !void {
        try self.emitFpStrBase(d, .sp, off);
    }

    fn emitFmovFpToFp(self: *Arm64SsaBackend, dst: u5, src: u5) !void {
        if (dst == src) return;
        try self.emitRaw32(0x1E604000 | (@as(u32, src) << 5) | @as(u32, dst));
    }

    fn emitFmovGprToFp(self: *Arm64SsaBackend, dst_d: u5, src_x: arm64.Assembler.Register) !void {
        try self.emitRaw32(0x9E670000 | (@as(u32, @intFromEnum(src_x)) << 5) | @as(u32, dst_d));
    }

    fn emitFmovFpToGpr(self: *Arm64SsaBackend, dst_x: arm64.Assembler.Register, src_d: u5) !void {
        try self.emitRaw32(0x9E660000 | (@as(u32, src_d) << 5) | @as(u32, @intFromEnum(dst_x)));
    }

    fn emitPrologue(self: *Arm64SsaBackend, plan: *const RegPlan) !void {
        const callee_pairs = (plan.used_callee_count + 1) / 2;
        const fp_pairs = (plan.used_callee_fp_count + 1) / 2;
        const total = plan.total_frame_bytes;
        if (total == 0) return;

        // Single-SP-update unified frame (even with `spill_bytes > 0` and/or `fp_pairs > 0`!)
        // Layout: `[sp + 0 .. spill_bytes)` = outgoing args + stack objs + spills,
        //         `[sp + spill_bytes .. +callee_pairs*16)` = saved GPR pairs,
        //         `[sp + spill_bytes + callee_pairs*16 .. +fp_pairs*16)` = saved FP pairs,
        //         `[sp + total - 16 .. total)` = saved x29/x30 (when `has_calls`).
        if (total <= 504) {
            if (plan.has_calls and plan.spill_bytes == 0 and fp_pairs == 0 and callee_pairs > 0) {
                try self.asm_buf.stpPreIndex(.x29, .x30, .sp, -@as(i16, @intCast(total)));
                try self.asm_buf.addRegImm(.x29, .sp, 0);
                for (0..callee_pairs) |pi| {
                    const r1 = CALLEE_REGS[pi * 2];
                    const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                    try self.emitStpOffset(r1, r2, @intCast(16 + pi * 16));
                }
                return;
            }
            try self.asm_buf.subRegImm(.sp, .sp, @intCast(total));
            var off: u32 = plan.spill_bytes;
            for (0..callee_pairs) |pi| {
                const r1 = CALLEE_REGS[pi * 2];
                const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                try self.emitStpOffset(r1, r2, off);
                off += 16;
            }
            for (0..fp_pairs) |fi| {
                const d1 = CALLEE_FP_REGS[fi * 2];
                const d2 = if (fi * 2 + 1 < CALLEE_FP_REGS.len) CALLEE_FP_REGS[fi * 2 + 1] else d1;
                try self.emitFpStpOffset(d1, d2, off);
                off += 16;
            }
            if (plan.has_calls) {
                try self.emitStpOffset(.x29, .x30, off);
                try self.asm_buf.addRegImm(.x29, .sp, @intCast(off));
            }
        } else {
            if (plan.has_calls) {
                try self.asm_buf.functionPrologue();
            }
            for (0..callee_pairs) |pi| {
                const r1 = CALLEE_REGS[pi * 2];
                const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                try self.asm_buf.stpPreIndex(r1, r2, .sp, -16);
            }
            for (0..fp_pairs) |fi| {
                const d1 = CALLEE_FP_REGS[fi * 2];
                const d2 = if (fi * 2 + 1 < CALLEE_FP_REGS.len) CALLEE_FP_REGS[fi * 2 + 1] else d1;
                try self.emitFpStpPre(d1, d2);
            }
            if (plan.spill_bytes > 0) {
                if (plan.spill_bytes <= 4095) {
                    try self.asm_buf.subRegImm(.sp, .sp, @intCast(plan.spill_bytes));
                } else {
                    var rem = plan.spill_bytes;
                    while (rem > 0) {
                        const chunk: u12 = @intCast(@min(rem, 4080));
                        try self.asm_buf.subRegImm(.sp, .sp, chunk);
                        // Windows ARM64 requires touching each 4 KB guard page as SP grows downward.
                        if (self.format == .coff) {
                            try self.emitRaw32(0xF94003FF); // ldr xzr, [sp]
                        }
                        rem -= chunk;
                    }
                }
            }
        }
        // Zero-initialize all GC-traced spill slots so safepoints never observe stack garbage.
        if (plan.gc_init_slot_bitmap != 0) {
            try self.asm_buf.movRegImm64(.x16, 0);
            var mask = plan.gc_init_slot_bitmap;
            while (mask != 0) {
                const bit: usize = @ctz(mask);
                mask &= mask - 1;
                try self.emitGprStrBase(.x16, .sp, @intCast(bit * 8));
            }
        }
    }

    fn emitEpilogueNoRet(self: *Arm64SsaBackend, plan: *const RegPlan) !void {
        const callee_pairs = (plan.used_callee_count + 1) / 2;
        const fp_pairs = (plan.used_callee_fp_count + 1) / 2;
        const total = plan.total_frame_bytes;
        if (total == 0) return;

        if (total <= 504) {
            if (plan.has_calls and plan.spill_bytes == 0 and fp_pairs == 0 and callee_pairs > 0) {
                var pi: usize = callee_pairs;
                while (pi > 0) {
                    pi -= 1;
                    const r1 = CALLEE_REGS[pi * 2];
                    const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                    try self.emitLdpOffset(r1, r2, @intCast(16 + pi * 16));
                }
                try self.asm_buf.ldpPostIndex(.x29, .x30, .sp, @intCast(total));
                return;
            }
            var off: u32 = plan.spill_bytes;
            for (0..callee_pairs) |pi| {
                const r1 = CALLEE_REGS[pi * 2];
                const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
                try self.emitLdpOffset(r1, r2, off);
                off += 16;
            }
            for (0..fp_pairs) |fi| {
                const d1 = CALLEE_FP_REGS[fi * 2];
                const d2 = if (fi * 2 + 1 < CALLEE_FP_REGS.len) CALLEE_FP_REGS[fi * 2 + 1] else d1;
                try self.emitFpLdpOffset(d1, d2, off);
                off += 16;
            }
            if (plan.has_calls) {
                try self.emitLdpOffset(.x29, .x30, off);
            }
            try self.asm_buf.addRegImm(.sp, .sp, @intCast(total));
            return;
        }
        if (plan.spill_bytes > 0) {
            if (plan.spill_bytes <= 4095) {
                try self.asm_buf.addRegImm(.sp, .sp, @intCast(plan.spill_bytes));
            } else {
                var rem = plan.spill_bytes;
                while (rem > 0) {
                    const chunk: u12 = @intCast(@min(rem, 4080));
                    try self.asm_buf.addRegImm(.sp, .sp, chunk);
                    rem -= chunk;
                }
            }
        }
        var fi: usize = fp_pairs;
        while (fi > 0) {
            fi -= 1;
            const d1 = CALLEE_FP_REGS[fi * 2];
            const d2 = if (fi * 2 + 1 < CALLEE_FP_REGS.len) CALLEE_FP_REGS[fi * 2 + 1] else d1;
            try self.emitFpLdpPost(d1, d2);
        }
        var pi: usize = callee_pairs;
        while (pi > 0) {
            pi -= 1;
            const r1 = CALLEE_REGS[pi * 2];
            const r2 = if (pi * 2 + 1 < CALLEE_REGS.len) CALLEE_REGS[pi * 2 + 1] else r1;
            try self.asm_buf.ldpPostIndex(r1, r2, .sp, 16);
        }
        if (plan.has_calls) {
            try self.asm_buf.ldpPostIndex(.x29, .x30, .sp, 16);
        }
    }

    fn emitEpilogue(self: *Arm64SsaBackend, plan: *const RegPlan) !void {
        try self.emitEpilogueNoRet(plan);
        try self.asm_buf.ret();
    }

    const ShrinkWrapInfo = struct {
        entry_bid: ir.BlockId,
        fast_ret_bid: ir.BlockId,
        slow_bid: ir.BlockId,
        cmp_inst: ir.Inst,
        cond_to_slow: arm64.Assembler.Cond,
        ret_inst: ir.Inst,
    };

    fn detectShrinkWrap(f: *const ir.FunctionIr, plan: *const RegPlan) ?ShrinkWrapInfo {
        if (!plan.has_calls and plan.used_callee_count == 0 and plan.used_callee_fp_count == 0 and plan.spill_bytes == 0) return null;
        if (plan.emit_order.len < 2) return null;

        const entry_bid = plan.emit_order[0];
        // Reject shrink-wrapping if `entry_bid` has any CFG predecessor (e.g. a loop
        // back-edge to entry); otherwise branches targeting `entry_bid` would jump to offset 0.
        for (f.blocks.items) |b| {
            if (b.is_dead) continue;
            for (b.insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .br and ins.target_block == entry_bid) return null;
                if (ins.op == .br_if and (ins.target_block == entry_bid or ins.else_block == entry_bid)) return null;
            }
        }
        const entry_blk = &f.blocks.items[entry_bid];
        var cmp_opt: ?ir.Inst = null;
        var br_opt: ?ir.Inst = null;

        for (entry_blk.insts.items) |iid| {
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            switch (inst.op) {
                .param => {
                    if (inst.ty == .f64_t or inst.imm_i64 < 0) return null;
                    if (abiIndexForParam(f, @intCast(inst.imm_i64), false) >= 8) return null;
                },
                .const_i64, .const_bool => {},
                .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                    if (cmp_opt != null or !plan.fused_cmp[iid]) return null;
                    if (inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) return null;
                    const ia = f.insts.items[inst.a];
                    const ib = f.insts.items[inst.b];
                    if (ia.ty == .f64_t or ib.ty == .f64_t or ia.op != .param) return null;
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

        const candidates = [_]struct { fast: ir.BlockId, slow: ir.BlockId, cond_to_slow: arm64.Assembler.Cond }{
            .{ .fast = br_i.target_block, .slow = br_i.else_block, .cond_to_slow = invertCond(cmpCond(cmp_i.op)) },
            .{ .fast = br_i.else_block, .slow = br_i.target_block, .cond_to_slow = cmpCond(cmp_i.op) },
        };
        for (candidates) |cand| {
            if (cand.fast == entry_bid or cand.fast == cand.slow or f.blocks.items[cand.fast].is_dead) continue;
            var preds: usize = 0;
            for (f.blocks.items) |b| {
                if (b.is_dead) continue;
                for (b.insts.items) |iid| {
                    const ins = f.insts.items[iid];
                    if (ins.dead) continue;
                    if (ins.op == .br and ins.target_block == cand.fast) preds += 1;
                    if (ins.op == .br_if and (ins.target_block == cand.fast or ins.else_block == cand.fast)) preds += 1;
                }
            }
            if (preds != 1) continue;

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
                            if (rv.op == .param) {
                                if (rv.ty == .f64_t or rv.imm_i64 < 0 or abiIndexForParam(f, @intCast(rv.imm_i64), false) >= 8) {
                                    pure = false;
                                    break;
                                }
                            } else if (rv.op != .const_i64 and rv.op != .const_bool) {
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

    fn emitFunction(self: *Arm64SsaBackend, f: *const ir.FunctionIr, mod: *const ir.ModuleIr) !void {
        const start_pos = self.asm_buf.getPosition();
        if (self.fn_offsets.getPtr(f.name)) |slot| {
            slot.* = start_pos;
        } else {
            const name_dup = try self.allocator.dupe(u8, f.name);
            errdefer self.allocator.free(name_dup);
            try self.fn_offsets.put(name_dup, start_pos);
        }

        var plan = try self.buildRegPlan(f);
        defer plan.deinit(self.allocator);
        self.active_plan = &plan;
        self.cur_inst_pos = 0;
        defer {
            self.active_plan = null;
            self.cur_inst_pos = 0;
        }

        var block_offsets = try self.allocator.alloc(usize, f.blocks.items.len);
        defer self.allocator.free(block_offsets);
        @memset(block_offsets, 0);

        var branches: std.ArrayListUnmanaged(PendingBranch) = .empty;
        defer branches.deinit(self.allocator);

        if (detectShrinkWrap(f, &plan)) |sw| {
            const ra = paramAbiReg(@intCast(abiIndexForParam(f, @intCast(f.insts.items[sw.cmp_inst.a].imm_i64), false)));
            const ib = f.insts.items[sw.cmp_inst.b];
            if (ib.op == .param) {
                try self.asm_buf.cmpRegReg(ra, paramAbiReg(@intCast(abiIndexForParam(f, @intCast(ib.imm_i64), false))));
            } else {
                try self.asm_buf.cmpRegImm(ra, @intCast(ib.imm_i64));
            }
            const br_to_prologue_pos = self.asm_buf.getPosition();
            try self.asm_buf.bcond(sw.cond_to_slow, 0);

            if (sw.ret_inst.a != ir.NONE_VAL) {
                const rv = f.insts.items[sw.ret_inst.a];
                if (rv.op == .param) {
                    const pr = paramAbiReg(@intCast(abiIndexForParam(f, @intCast(rv.imm_i64), false)));
                    if (pr != .x0) try self.asm_buf.movRegReg(.x0, pr);
                } else {
                    try self.asm_buf.movRegImm64(.x0, rv.imm_i64);
                }
            } else {
                try self.asm_buf.movRegImm64(.x0, 0);
            }
            try self.asm_buf.ret();

            const prologue_pos = self.asm_buf.getPosition();
            try self.asm_buf.patchBcond(br_to_prologue_pos, sw.cond_to_slow, prologue_pos);
            try self.emitPrologue(&plan);
            for (f.blocks.items[sw.entry_bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (!inst.dead and inst.op == .param and plan.locs[iid] != .none) {
                    try self.storeRegToVal(&plan, iid, paramAbiReg(@intCast(abiIndexForParam(f, @intCast(inst.imm_i64), false))));
                }
            }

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
                    self.cur_inst_pos = plan.def_pos[iid];
                    try self.emitInst(f, mod, inst, &plan, next_bid, &branches);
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
                    self.cur_inst_pos = plan.def_pos[iid];
                    try self.emitInst(f, mod, inst, &plan, next_bid, &branches);
                }
            }
        }

        // Patch all intra-function branches (b, b.cond, cbz, cbnz, tbz, tbnz) with checked range validation.
        for (branches.items) |br| {
            const target_pos = block_offsets[br.target_bb];
            const delta_words: i64 = @divExact(@as(i64, @intCast(target_pos)) - @as(i64, @intCast(br.pos)), 4);
            switch (br.kind) {
                .uncond => {
                    if (delta_words < -(1 << 25) or delta_words >= (1 << 25)) return error.BranchOffsetOutOfRange;
                    try self.asm_buf.patchB(br.pos, target_pos);
                },
                .cond => {
                    if (delta_words < -(1 << 18) or delta_words >= (1 << 18)) return error.BranchOffsetOutOfRange;
                    try self.asm_buf.patchBcond(br.pos, br.cond, target_pos);
                },
                .cbz, .cbnz => {
                    if (delta_words < -(1 << 18) or delta_words >= (1 << 18)) return error.BranchOffsetOutOfRange;
                    const dw32: i32 = @intCast(delta_words);
                    const imm19: u32 = (@as(u32, @bitCast(dw32)) & 0x7FFFF) << 5;
                    const base: u32 = if (br.kind == .cbz) 0xB4000000 else 0xB5000000;
                    const enc: u32 = base | imm19 | @as(u32, @intFromEnum(br.reg));
                    std.mem.writeInt(u32, self.asm_buf.code.items[br.pos..][0..4], enc, .little);
                },
                .tbz, .tbnz => {
                    if (delta_words < -(1 << 13) or delta_words >= (1 << 13)) return error.BranchOffsetOutOfRange;
                    const dw32: i32 = @intCast(delta_words);
                    const imm14: u32 = (@as(u32, @bitCast(dw32)) & 0x3FFF) << 5;
                    const b5: u32 = @as(u32, br.bit_pos >> 5) << 31;
                    const b40: u32 = @as(u32, br.bit_pos & 0x1F) << 19;
                    const base: u32 = if (br.kind == .tbz) 0x36000000 else 0x37000000;
                    const enc: u32 = base | b5 | b40 | imm14 | @as(u32, @intFromEnum(br.reg));
                    std.mem.writeInt(u32, self.asm_buf.code.items[br.pos..][0..4], enc, .little);
                },
            }
        }

        const end_pos = self.asm_buf.getPosition();
        const sym_name = try self.allocator.dupe(u8, f.name);
        errdefer self.allocator.free(sym_name);
        try self.symbols.append(self.allocator, .{
            .name = sym_name,
            .code_offset = start_pos,
            .code_size = end_pos - start_pos,
            .decl_line = 1,
        });
    }

    fn loadValToReg(self: *Arm64SsaBackend, plan: *const RegPlan, val: ir.ValueId, scratch: arm64.Assembler.Register) !arm64.Assembler.Register {
        if (val == ir.NONE_VAL or val >= plan.locs.len) {
            try self.asm_buf.movRegImm64(scratch, 0);
            return scratch;
        }
        return switch (plan.locs[val]) {
            .reg => |r| r,
            .fp_reg => |d| blk: {
                try self.emitFmovFpToGpr(scratch, d);
                break :blk scratch;
            },
            .spill => |off| blk: {
                try self.emitGprLdrBase(scratch, .sp, off);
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

    fn loadValToFpReg(self: *Arm64SsaBackend, plan: *const RegPlan, val: ir.ValueId, scratch_d: u5) !u5 {
        if (val == ir.NONE_VAL or val >= plan.locs.len) {
            try self.asm_buf.movRegImm64(.x16, 0);
            try self.emitFmovGprToFp(scratch_d, .x16);
            return scratch_d;
        }
        return switch (plan.locs[val]) {
            .fp_reg => |d| d,
            .reg => |r| blk: {
                try self.emitFmovGprToFp(scratch_d, r);
                break :blk scratch_d;
            },
            .spill => |off| blk: {
                try self.emitFpLdrSp(scratch_d, off);
                break :blk scratch_d;
            },
            .inline_const => |imm| blk: {
                try self.asm_buf.movRegImm64(.x16, imm);
                try self.emitFmovGprToFp(scratch_d, .x16);
                break :blk scratch_d;
            },
            .none => blk: {
                try self.asm_buf.movRegImm64(.x16, 0);
                try self.emitFmovGprToFp(scratch_d, .x16);
                break :blk scratch_d;
            },
        };
    }

    fn storeRegToVal(self: *Arm64SsaBackend, plan: *const RegPlan, val: ir.ValueId, src: arm64.Assembler.Register) !void {
        if (val == ir.NONE_VAL or val >= plan.locs.len) return;
        switch (plan.locs[val]) {
            .reg => |r| {
                if (r != src) try self.asm_buf.movRegReg(r, src);
            },
            .fp_reg => |d| try self.emitFmovGprToFp(d, src),
            .spill => |off| try self.emitGprStrBase(src, .sp, off),
            .none, .inline_const => {},
        }
    }

    fn storeFpRegToVal(self: *Arm64SsaBackend, plan: *const RegPlan, val: ir.ValueId, src_d: u5) !void {
        if (val == ir.NONE_VAL or val >= plan.locs.len) return;
        switch (plan.locs[val]) {
            .fp_reg => |d| try self.emitFmovFpToFp(d, src_d),
            .reg => |r| try self.emitFmovFpToGpr(r, src_d),
            .spill => |off| try self.emitFpStrSp(src_d, off),
            .none, .inline_const => {},
        }
    }

    fn destReg(plan: *const RegPlan, val: ir.ValueId, fallback: arm64.Assembler.Register) arm64.Assembler.Register {
        return switch (plan.locs[val]) {
            .reg => |r| r,
            else => fallback,
        };
    }

    fn destFpReg(plan: *const RegPlan, val: ir.ValueId, fallback: u5) u5 {
        return switch (plan.locs[val]) {
            .fp_reg => |d| d,
            else => fallback,
        };
    }

    fn emitCallSymbol(self: *Arm64SsaBackend, sym: []const u8) !void {
        const call_pos = self.asm_buf.getPosition();
        const sym_dup = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(sym_dup);
        try self.pending_calls.append(self.allocator, .{
            .pos = call_pos,
            .symbol = sym_dup,
            .is_tail = false,
        });
        try self.asm_buf.bl(0);
        // Record a precise per-safepoint `.home_stackmaps` entry using live GC intervals at `cur_inst_pos`.
        if (self.active_plan) |plan| {
            var live_regs: u32 = 0;
            var live_slots: u64 = 0;
            const cur_pos = self.cur_inst_pos;
            for (plan.gc_intervals) |iv| {
                if (iv.start < cur_pos and iv.end >= cur_pos) {
                    if (iv.is_reg) {
                        live_regs |= (@as(u32, 1) << @intCast(iv.bit_idx));
                    } else {
                        live_slots |= (@as(u64, 1) << @intCast(iv.bit_idx));
                    }
                }
            }
            try self.stackmaps.append(self.allocator, .{
                .return_pc = @intCast(self.asm_buf.getPosition()),
                .frame_size = plan.total_frame_bytes,
                .reg_bitmap = live_regs,
                .stack_slot_bitmap = live_slots,
            });
        }
    }

    fn emitTailCallSymbol(self: *Arm64SsaBackend, sym: []const u8) !void {
        const call_pos = self.asm_buf.getPosition();
        const sym_dup = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(sym_dup);
        try self.pending_calls.append(self.allocator, .{
            .pos = call_pos,
            .symbol = sym_dup,
            .is_tail = true,
        });
        try self.asm_buf.b(0);
    }

    fn abiIndexForParam(f: *const ir.FunctionIr, param_idx: usize, want_fp: bool) usize {
        var count: usize = 0;
        const limit = @min(param_idx, f.param_types.items.len);
        for (f.param_types.items[0..limit]) |pt| {
            if ((pt == .f64_t) == want_fp) count += 1;
        }
        return count;
    }

    fn emitCallArgsArm64(self: *Arm64SsaBackend, f: *const ir.FunctionIr, plan: *const RegPlan, args: []const ir.ValueId) !void {
        // Pass 1: store overflow args (>8 GPR / >8 FP) into pre-allocated `[sp + stack_idx*8]`.
        var gpr_idx: usize = 0;
        var fp_idx: usize = 0;
        var stack_idx: i32 = 0;
        for (args) |av| {
            if (f.insts.items[av].ty == .f64_t) {
                if (fp_idx < 8) {
                    fp_idx += 1;
                } else {
                    const da = try self.loadValToFpReg(plan, av, FP_TMP_A);
                    try self.emitFpStrSp(da, stack_idx * 8);
                    stack_idx += 1;
                }
            } else {
                if (gpr_idx < 8) {
                    gpr_idx += 1;
                } else {
                    const ar = try self.loadValToReg(plan, av, .x16);
                    try self.emitGprStrBase(ar, .sp, stack_idx * 8);
                    stack_idx += 1;
                }
            }
        }
        // Pass 2: load register args into x0..x7 / d0..d7 using parallel-move resolution so
        // live ABI registers (e.g., `swap(a, b) => target(b, a)` tail calls) are never clobbered.
        const gpr_regs = [_]arm64.Assembler.Register{ .x0, .x1, .x2, .x3, .x4, .x5, .x6, .x7 };
        const GprMove = struct { dst: arm64.Assembler.Register, src: arm64.Assembler.Register, done: bool };
        const FpMove = struct { dst: u5, src: u5, done: bool };
        const DeferredLoad = struct { av: ir.ValueId, is_fp: bool, dst_gpr: arm64.Assembler.Register, dst_fp: u5 };

        var gpr_moves: [8]GprMove = undefined;
        var n_gpr_moves: usize = 0;
        var fp_moves: [8]FpMove = undefined;
        var n_fp_moves: usize = 0;
        var deferred: [16]DeferredLoad = undefined;
        var n_deferred: usize = 0;

        gpr_idx = 0;
        fp_idx = 0;
        for (args) |av| {
            if (f.insts.items[av].ty == .f64_t) {
                if (fp_idx < 8) {
                    const dst_fp: u5 = @intCast(fp_idx);
                    switch (plan.locs[av]) {
                        .fp_reg => |src_fp| {
                            if (src_fp != dst_fp) {
                                fp_moves[n_fp_moves] = .{ .dst = dst_fp, .src = src_fp, .done = false };
                                n_fp_moves += 1;
                            }
                        },
                        else => {
                            deferred[n_deferred] = .{ .av = av, .is_fp = true, .dst_gpr = .x0, .dst_fp = dst_fp };
                            n_deferred += 1;
                        },
                    }
                    fp_idx += 1;
                }
            } else {
                if (gpr_idx < gpr_regs.len) {
                    const dst_r = gpr_regs[gpr_idx];
                    switch (plan.locs[av]) {
                        .reg => |src_r| {
                            if (src_r != dst_r) {
                                gpr_moves[n_gpr_moves] = .{ .dst = dst_r, .src = src_r, .done = false };
                                n_gpr_moves += 1;
                            }
                        },
                        else => {
                            deferred[n_deferred] = .{ .av = av, .is_fp = false, .dst_gpr = dst_r, .dst_fp = 0 };
                            n_deferred += 1;
                        },
                    }
                    gpr_idx += 1;
                }
            }
        }

        // Stage non-FP arguments currently residing in `.fp_reg` (d0..d7) into free
        // caller-saved GPRs (excluding `.x16` reserved for the GPR cycle breaker)
        // *before* `fp_moves` overwrites `d0..d7`.
        var live_gpr_mask: u32 = 0;
        for (gpr_moves[0..n_gpr_moves]) |m| live_gpr_mask |= (@as(u32, 1) << @as(u5, @intFromEnum(m.src)));
        for (deferred[0..n_deferred]) |d| {
            if (d.av != ir.NONE_VAL) {
                if (plan.locs[d.av] == .reg) {
                    live_gpr_mask |= (@as(u32, 1) << @as(u5, @intFromEnum(plan.locs[d.av].reg)));
                }
            }
        }
        const stage_gpr_pool = [_]arm64.Assembler.Register{
            .x17, .x9, .x10, .x11, .x12, .x13, .x14, .x15,
            .x0,  .x1, .x2,  .x3,  .x4,  .x5,  .x6,  .x7,
        };
        for (deferred[0..n_deferred]) |*d| {
            if (d.av != ir.NONE_VAL and !d.is_fp and plan.locs[d.av] == .fp_reg) {
                var stage_r: ?arm64.Assembler.Register = null;
                if ((live_gpr_mask & (@as(u32, 1) << @as(u5, @intFromEnum(d.dst_gpr)))) == 0) {
                    stage_r = d.dst_gpr;
                } else {
                    for (stage_gpr_pool) |cand| {
                        if ((live_gpr_mask & (@as(u32, 1) << @as(u5, @intFromEnum(cand)))) == 0) {
                            stage_r = cand;
                            break;
                        }
                    }
                }
                const target_r = stage_r orelse unreachable;
                const loaded = try self.loadValToReg(plan, d.av, target_r);
                if (loaded != target_r) try self.asm_buf.movRegReg(target_r, loaded);
                live_gpr_mask |= (@as(u32, 1) << @as(u5, @intFromEnum(target_r)));
                if (target_r != d.dst_gpr) {
                    gpr_moves[n_gpr_moves] = .{ .dst = d.dst_gpr, .src = target_r, .done = false };
                    n_gpr_moves += 1;
                }
                d.av = ir.NONE_VAL;
            }
        }

        // Resolve FP parallel moves using `FP_TMP_A` (d30, never in d0..d7).
        var rem_fp = n_fp_moves;
        while (rem_fp > 0) {
            var progressed = false;
            for (fp_moves[0..n_fp_moves]) |*m| {
                if (m.done) continue;
                var dst_needed = false;
                for (fp_moves[0..n_fp_moves]) |other| {
                    if (!other.done and other.src == m.dst) {
                        dst_needed = true;
                        break;
                    }
                }
                if (!dst_needed) {
                    try self.emitFmovFpToFp(m.dst, m.src);
                    m.done = true;
                    rem_fp -= 1;
                    progressed = true;
                }
            }
            if (!progressed) {
                for (fp_moves[0..n_fp_moves]) |*m| {
                    if (!m.done) {
                        const saved = m.src;
                        try self.emitFmovFpToFp(FP_TMP_A, saved);
                        for (fp_moves[0..n_fp_moves]) |*other| {
                            if (!other.done and other.src == saved) other.src = FP_TMP_A;
                        }
                        break;
                    }
                }
            }
        }

        // Load any FP args living in GPRs before GPR parallel moves touch those GPRs.
        for (deferred[0..n_deferred]) |*d| {
            if (d.is_fp and plan.locs[d.av] == .reg) {
                const da = try self.loadValToFpReg(plan, d.av, d.dst_fp);
                if (da != d.dst_fp) try self.emitFmovFpToFp(d.dst_fp, da);
                d.av = ir.NONE_VAL;
            }
        }

        // Resolve GPR parallel moves using `.x16` (never in x0..x7).
        var rem_gpr = n_gpr_moves;
        while (rem_gpr > 0) {
            var progressed = false;
            for (gpr_moves[0..n_gpr_moves]) |*m| {
                if (m.done) continue;
                var dst_needed = false;
                for (gpr_moves[0..n_gpr_moves]) |other| {
                    if (!other.done and other.src == m.dst) {
                        dst_needed = true;
                        break;
                    }
                }
                if (!dst_needed) {
                    try self.asm_buf.movRegReg(m.dst, m.src);
                    m.done = true;
                    rem_gpr -= 1;
                    progressed = true;
                }
            }
            if (!progressed) {
                for (gpr_moves[0..n_gpr_moves]) |*m| {
                    if (!m.done) {
                        const saved = m.src;
                        try self.asm_buf.movRegReg(.x16, saved);
                        for (gpr_moves[0..n_gpr_moves]) |*other| {
                            if (!other.done and other.src == saved) other.src = .x16;
                        }
                        break;
                    }
                }
            }
        }

        // Load remaining spilled / inline-const arguments directly into x0..x7 / d0..d7.
        for (deferred[0..n_deferred]) |d| {
            if (d.av == ir.NONE_VAL) continue;
            if (d.is_fp) {
                const da = try self.loadValToFpReg(plan, d.av, d.dst_fp);
                if (da != d.dst_fp) try self.emitFmovFpToFp(d.dst_fp, da);
            } else {
                const ar = try self.loadValToReg(plan, d.av, d.dst_gpr);
                if (ar != d.dst_gpr) try self.asm_buf.movRegReg(d.dst_gpr, ar);
            }
        }
    }

    fn emitInst(
        self: *Arm64SsaBackend,
        f: *const ir.FunctionIr,
        mod: *const ir.ModuleIr,
        inst: ir.Inst,
        plan: *const RegPlan,
        next_bid: ?ir.BlockId,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        if (plan.fused_shift[inst.id] or plan.fused_mul[inst.id] or plan.fused_tbz[inst.id] or plan.fused_tst[inst.id] or plan.fused_bitnot[inst.id] or plan.fused_ubfiz[inst.id] or plan.fused_ubfx[inst.id] or plan.fused_sbfx[inst.id] or plan.fused_ror[inst.id] or plan.fused_csel_op[inst.id] or plan.fused_cmn[inst.id]) return;

        switch (inst.op) {
            .param => {
                if (plan.locs[inst.id] == .none) return;
                const p_idx: usize = @intCast(inst.imm_i64);
                if (inst.ty == .f64_t) {
                    const fp_i = abiIndexForParam(f, p_idx, true);
                    if (fp_i < 8) {
                        try self.storeFpRegToVal(plan, inst.id, @intCast(fp_i));
                    } else {
                        const stack_off: i32 = @intCast(plan.total_frame_bytes + @as(u32, @intCast(stackParamSlotIndex(f, p_idx) * 8)));
                        try self.emitFpLdrSp(FP_TMP_A, stack_off);
                        try self.storeFpRegToVal(plan, inst.id, FP_TMP_A);
                    }
                } else {
                    const gpr_i = abiIndexForParam(f, p_idx, false);
                    if (gpr_i < 8) {
                        try self.storeRegToVal(plan, inst.id, paramAbiReg(@intCast(gpr_i)));
                    } else {
                        const stack_off: i32 = @intCast(plan.total_frame_bytes + @as(u32, @intCast(stackParamSlotIndex(f, p_idx) * 8)));
                        try self.emitGprLdrBase(.x16, .sp, stack_off);
                        try self.storeRegToVal(plan, inst.id, .x16);
                    }
                }
            },
            .const_i64, .const_bool => {}, // inlined at uses
            .const_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const bits_u: u64 = @bitCast(inst.imm_f64);
                if (bits_u == 0 and plan.locs[inst.id] == .spill) {
                    const off = plan.locs[inst.id].spill;
                    if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
                        // Single-instruction `STR XZR, [sp, #off]` for spilled `+0.0`!
                        try self.emitRaw32(0xF90003FF | (@as(u32, @intCast(@divExact(off, 8))) << 10));
                        return;
                    }
                }
                const d = destFpReg(plan, inst.id, FP_TMP_A);
                // 1-instruction ARM64 `fmov d, #imm8` / `fmov d, xzr` for common FP constants!
                if (bits_u == 0) {
                    try self.emitRaw32(0x9E6703E0 | @as(u32, d)); // fmov d, xzr
                } else if (encodeArm64FmovImm8(bits_u)) |imm8| {
                    // Full 256-value ARM64 FMOV (immediate, double) in 1 instruction!
                    try self.emitRaw32(0x1E601000 | (@as(u32, imm8) << 13) | @as(u32, d));
                } else {
                    try self.asm_buf.movRegImm64(.x16, @bitCast(bits_u));
                    try self.emitFmovGprToFp(d, .x16);
                }
                try self.storeFpRegToVal(plan, inst.id, d);
            },
            .const_str => {
                if (plan.locs[inst.id] == .none) return;
                const sidx: usize = @intCast(inst.imm_i64);
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                const adr_pos = self.asm_buf.getPosition();
                try self.pending_adrs.append(self.allocator, .{
                    .pos = adr_pos,
                    .reg = .x0,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.emitRaw32(0x10000000); // adr x0, <patched>
                try self.asm_buf.movRegImm64(.x1, slen);
                try self.emitCallSymbol("__home_rt_str_from_lit");
                try self.storeRegToVal(plan, inst.id, .x0);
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
                // Skip redundant zero-init when optimizer proved first use is an overwriting store!
                if (inst.imm_i64 == 1) return;
                if (inst.ty == .f64_t) {
                    const d = destFpReg(plan, inst.id, FP_TMP_A);
                    try self.emitRaw32(0x9E6703E0 | @as(u32, d)); // fmov d, xzr (1 insn)
                    try self.storeFpRegToVal(plan, inst.id, d);
                } else {
                    const dst = destReg(plan, inst.id, .x16);
                    try self.asm_buf.movRegImm64(dst, 0);
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .load_local => {
                if (plan.locs[inst.id] == .none) return;
                if (plan.locs[inst.id] == .reg and plan.locs[inst.a] == .reg and plan.locs[inst.id].reg == plan.locs[inst.a].reg) return;
                if (plan.locs[inst.id] == .fp_reg and plan.locs[inst.a] == .fp_reg and plan.locs[inst.id].fp_reg == plan.locs[inst.a].fp_reg) return;
                if (inst.ty == .f64_t) {
                    const d = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                    try self.storeFpRegToVal(plan, inst.id, d);
                } else {
                    const src = try self.loadValToReg(plan, inst.a, .x16);
                    try self.storeRegToVal(plan, inst.id, src);
                }
            },
            .store_local => {
                if (f.insts.items[inst.a].ty == .f64_t) {
                    const d = try self.loadValToFpReg(plan, inst.b, FP_TMP_A);
                    try self.storeFpRegToVal(plan, inst.a, d);
                } else if (plan.locs[inst.b] == .inline_const) {
                    const imm = plan.locs[inst.b].inline_const;
                    if (imm == 0 and plan.locs[inst.a] == .spill) {
                        const off = plan.locs[inst.a].spill;
                        if (off >= 0 and off <= 32760 and @rem(off, 8) == 0) {
                            // Single-instruction `STR XZR, [sp, #off]` (zero constant materialization)!
                            try self.emitRaw32(0xF90003FF | (@as(u32, @intCast(@divExact(off, 8))) << 10));
                            return;
                        }
                    }
                    const dst = destReg(plan, inst.a, .x16);
                    try self.asm_buf.movRegImm64(dst, imm);
                    try self.storeRegToVal(plan, inst.a, dst);
                } else {
                    const src = try self.loadValToReg(plan, inst.b, .x16);
                    try self.storeRegToVal(plan, inst.a, src);
                }
            },
            .add_i64, .sub_i64, .mul_i64, .div_i64, .mod_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr, .ushr => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);

                // 0a. Fused 64-bit rotate-right `(x >>> k) | (x << (64 - k))` AND 2-register funnel shift `(a << (64 - k)) | (b >>> k)`
                //     -> single-cycle `EXTR dst, rn, rm, #k`!
                if (inst.op == .bit_or and inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and plan.fused_ror[inst.a] and plan.fused_ror[inst.b]) {
                    const sa = f.insts.items[inst.a];
                    const sb = f.insts.items[inst.b];
                    const ushr_i = if (sa.op == .ushr) sa else sb;
                    const shl_i = if (sa.op == .shl) sa else sb;
                    const k: u32 = @intCast(f.insts.items[ushr_i.b].imm_i64);
                    const rn = try self.loadValToReg(plan, shl_i.a, .x16);
                    const rm = if (shl_i.a == ushr_i.a) rn else try self.loadValToReg(plan, ushr_i.a, .x17);
                    try self.emitRaw32(0x93C00000 | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 0b. Fused `(x & ((1 << w) - 1)) << s` -> single-cycle `UBFIZ dst, rn, #s, #w` (`UBFM dst, rn, #(64-s), #(w-1)`)!
                if (inst.op == .shl and inst.a != ir.NONE_VAL and plan.fused_ubfiz[inst.a]) {
                    const and_i = f.insts.items[inst.a];
                    const s_amt: u32 = @intCast(f.insts.items[inst.b].imm_i64);
                    const b_const = f.insts.items[and_i.b].op == .const_i64;
                    const mask_u: u64 = @intCast(if (b_const) f.insts.items[and_i.b].imm_i64 else f.insts.items[and_i.a].imm_i64);
                    const base_v = if (b_const) and_i.a else and_i.b;
                    const w: u32 = @ctz(mask_u + 1);
                    const rn = try self.loadValToReg(plan, base_v, .x16);
                    try self.emitRaw32(0xD3400000 | ((64 - s_amt) << 16) | ((w - 1) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 0b2. Fused `(x >>> lsb) & ((1 << w) - 1)` or `(x >> lsb) & ((1 << w) - 1)` -> single-cycle `UBFX dst, rn, #lsb, #w`!
                if (inst.op == .bit_and and ((inst.a != ir.NONE_VAL and plan.fused_ubfx[inst.a]) or (inst.b != ir.NONE_VAL and plan.fused_ubfx[inst.b]))) {
                    const a_is_sh = (inst.a != ir.NONE_VAL and plan.fused_ubfx[inst.a]);
                    const sh_i = f.insts.items[if (a_is_sh) inst.a else inst.b];
                    const mask_u: u64 = @intCast(f.insts.items[if (a_is_sh) inst.b else inst.a].imm_i64);
                    const lsb: u32 = @intCast(f.insts.items[sh_i.b].imm_i64);
                    const w: u32 = @ctz(mask_u + 1);
                    const rn = try self.loadValToReg(plan, sh_i.a, .x16);
                    try self.emitRaw32(0xD3400000 | (lsb << 16) | ((lsb + w - 1) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 0c. Fused `(x << l) >> r` (l <= r) -> single-cycle `SBFX` / `SXTB` / `SXTH` / `SXTW` (`SBFM dst, rn, #(r-l), #(63-l)`)!
                if (inst.op == .shr and inst.a != ir.NONE_VAL and plan.fused_sbfx[inst.a]) {
                    const shl_i = f.insts.items[inst.a];
                    const l_amt: u32 = @intCast(f.insts.items[shl_i.b].imm_i64);
                    const r_amt: u32 = @intCast(f.insts.items[inst.b].imm_i64);
                    const rn = try self.loadValToReg(plan, shl_i.a, .x16);
                    try self.emitRaw32(0x93400000 | ((r_amt - l_amt) << 16) | ((63 - l_amt) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 1. Fused shifted-operand ALU (`op dst, rn, rm, LSL/LSR/ASR #k` -> 1 instruction!)
                //    AND single-cycle `UBFX dst, rm, #s, #w` for `(x >>> s) & ((1 << w) - 1)` / `(x >> s) & ((1 << w) - 1)`!
                const b_is_shift = (inst.b != ir.NONE_VAL and plan.fused_shift[inst.b]);
                const a_is_shift = (inst.a != ir.NONE_VAL and plan.fused_shift[inst.a] and inst.op != .sub_i64);
                if (b_is_shift or a_is_shift) {
                    const sh_id = if (b_is_shift) inst.b else inst.a;
                    const other_id = if (b_is_shift) inst.a else inst.b;
                    const sh_i = f.insts.items[sh_id];
                    const k: u32 = if (sh_i.op == .mul_i64)
                        @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                    else
                        @intCast(f.insts.items[sh_i.b].imm_i64);
                    // Bitfield extract `UBFX`: `(x >>> k) & ((1 << w) - 1)` or `(x >> k) & ((1 << w) - 1)` when `k + w <= 64`!
                    if (inst.op == .bit_and and (sh_i.op == .ushr or sh_i.op == .shr) and k >= 1 and k <= 63 and
                        plan.locs[other_id] == .inline_const)
                    {
                        const mask_i = plan.locs[other_id].inline_const;
                        if (mask_i > 0) {
                            const mask_u: u64 = @intCast(mask_i);
                            if (mask_u < std.math.maxInt(u64) and ((mask_u + 1) & mask_u) == 0) {
                                const w: u32 = @ctz(mask_u + 1);
                                if (w >= 1 and k + w <= 64) {
                                    const rm = try self.loadValToReg(plan, sh_i.a, .x16);
                                    try self.emitRaw32(0xD3400000 | (k << 16) | ((k + w - 1) << 10) | (@as(u32, @intFromEnum(rm)) << 5) | @as(u32, @intFromEnum(dst)));
                                    try self.storeRegToVal(plan, inst.id, dst);
                                    return;
                                }
                            }
                        }
                    }
                    const rn = try self.loadValToReg(plan, other_id, .x16);
                    const rm = try self.loadValToReg(plan, sh_i.a, .x17);
                    const sh_bits: u32 = switch (sh_i.op) {
                        .shl => 0b00,
                        .ushr => 0b01,
                        .shr => 0b10,
                        else => 0b00,
                    };
                    const base_op: u32 = switch (inst.op) {
                        .add_i64 => 0x8B000000,
                        .sub_i64 => 0xCB000000,
                        .bit_and => 0x8A000000,
                        .bit_or => 0xAA000000,
                        .bit_xor => 0xCA000000,
                        else => 0,
                    };
                    if (base_op != 0) {
                        try self.emitRaw32(base_op | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                }

                // 1b. Fused bitwise-not (`a & ~b` -> `bic`, `a | ~b` -> `orn`, `a ^ ~b` -> `eon`)
                //     AND 2-level shifted bitwise-not (`a & ~(b << k)` -> single-cycle `bic/orn/eon dst, rn, rm, LSL/LSR/ASR #k`)!
                const b_is_not = (inst.b != ir.NONE_VAL and plan.fused_bitnot[inst.b]);
                const a_is_not = (inst.a != ir.NONE_VAL and plan.fused_bitnot[inst.a]);
                if (b_is_not or a_is_not) {
                    const not_id = if (b_is_not) inst.b else inst.a;
                    const other_id = if (b_is_not) inst.a else inst.b;
                    const not_i = f.insts.items[not_id];
                    const rn = try self.loadValToReg(plan, other_id, .x16);
                    const base_op: u32 = switch (inst.op) {
                        .bit_and => 0x8A200000, // bic xd, xn, xm[, shift #k]
                        .bit_or => 0xAA200000, // orn xd, xn, xm[, shift #k]
                        .bit_xor => 0xCA200000, // eon xd, xn, xm[, shift #k]
                        else => unreachable,
                    };
                    if (plan.fused_shift[not_i.a]) {
                        const sh_i = f.insts.items[not_i.a];
                        const rm = try self.loadValToReg(plan, sh_i.a, .x17);
                        const k: u32 = if (sh_i.op == .mul_i64)
                            @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                        else
                            @intCast(f.insts.items[sh_i.b].imm_i64);
                        const sh_bits: u32 = switch (sh_i.op) {
                            .shl, .mul_i64 => 0b00,
                            .ushr => 0b01,
                            .shr => 0b10,
                            else => 0b00,
                        };
                        try self.emitRaw32(base_op | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    } else {
                        const rm = try self.loadValToReg(plan, not_i.a, .x17);
                        try self.emitRaw32(base_op | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 2. Fused `madd` / `msub` AND `(x * (2^s +/- 1)) + y -> (y +/- x) + (x << s)`!
                const b_is_mul = (inst.b != ir.NONE_VAL and plan.fused_mul[inst.b]);
                const a_is_mul = (inst.a != ir.NONE_VAL and plan.fused_mul[inst.a] and inst.op == .add_i64);
                if ((inst.op == .add_i64 and (a_is_mul or b_is_mul)) or (inst.op == .sub_i64 and b_is_mul)) {
                    const mul_id = if (b_is_mul) inst.b else inst.a;
                    const acc_id = if (b_is_mul) inst.a else inst.b;
                    const mi = f.insts.items[mul_id];
                    if (inst.op == .add_i64 and mi.b != ir.NONE_VAL and f.insts.items[mi.b].op == .const_i64) {
                        const u: u64 = @intCast(f.insts.items[mi.b].imm_i64);
                        const rn = try self.loadValToReg(plan, mi.a, .x16);
                        const ra = try self.loadValToReg(plan, acc_id, .x8);
                        if (((u + 1) & u) == 0) {
                            const s: u32 = @ctz(u + 1);
                            // `(x * (2^s - 1)) + y == (y - x) + (x << s)` (2 cycles vs 3!)
                            try self.asm_buf.subRegReg(.x17, ra, rn);
                            try self.emitRaw32(0x8B000000 | (@as(u32, @intFromEnum(rn)) << 16) | (s << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | @as(u32, @intFromEnum(dst)));
                        } else {
                            const s: u32 = @ctz(u - 1);
                            // `(x * (2^s + 1)) + y == (y + x) + (x << s)` (2 cycles vs 3!)
                            try self.asm_buf.addRegReg(.x17, ra, rn);
                            try self.emitRaw32(0x8B000000 | (@as(u32, @intFromEnum(rn)) << 16) | (s << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | @as(u32, @intFromEnum(dst)));
                        }
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    const rn = try self.loadValToReg(plan, mi.a, .x16);
                    const rm = try self.loadValToReg(plan, mi.b, .x17);
                    const ra = try self.loadValToReg(plan, acc_id, .x8);
                    const base: u32 = if (inst.op == .add_i64) 0x9B000000 else 0x9B008000;
                    try self.emitRaw32(base | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(ra)) << 10) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }

                // 3. Immediate fast paths (including negative immediates via add<->sub flip)!
                if (plan.locs[inst.b] == .inline_const) {
                    const imm = plan.locs[inst.b].inline_const;
                    if (inst.op == .add_i64 and imm >= 0 and imm <= 4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.addRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .add_i64 and imm < 0 and imm >= -4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.subRegImm(dst, ra, @intCast(-imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // 1-instruction `ADD`/`SUB` shifted immediate (`LSL #12` for multiples of 4096 up to 16 MiB)!
                    if (inst.op == .add_i64 and imm >= 4096 and imm <= 16_773_120 and (imm & 4095) == 0) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        const imm12: u32 = @intCast(imm >> 12);
                        try self.emitRaw32(0x91400000 | (imm12 << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .add_i64 and imm <= -4096 and imm >= -16_773_120 and ((-imm) & 4095) == 0) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        const imm12: u32 = @intCast((-imm) >> 12);
                        try self.emitRaw32(0xD1400000 | (imm12 << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .sub_i64 and imm >= 0 and imm <= 4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.subRegImm(dst, ra, @intCast(imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .sub_i64 and imm < 0 and imm >= -4095) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.asm_buf.addRegImm(dst, ra, @intCast(-imm));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .sub_i64 and imm >= 4096 and imm <= 16_773_120 and (imm & 4095) == 0) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        const imm12: u32 = @intCast(imm >> 12);
                        try self.emitRaw32(0xD1400000 | (imm12 << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .sub_i64 and imm <= -4096 and imm >= -16_773_120 and ((-imm) & 4095) == 0) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        const imm12: u32 = @intCast((-imm) >> 12);
                        try self.emitRaw32(0x91400000 | (imm12 << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // 2-instruction 24-bit `ADD`/`SUB` (`hi<<12 + lo`) for `65536 <= |imm| <= 16_777_215` (saves `movz+movk` + scratch reg!).
                    if (inst.op == .add_i64 or inst.op == .sub_i64) {
                        const is_sub_eff = (inst.op == .sub_i64 and imm > 0) or (inst.op == .add_i64 and imm < 0);
                        const mag: i64 = if (imm < 0) -%imm else imm;
                        if (mag >= 65_536 and mag <= 16_777_215 and (mag & 4095) != 0) {
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            const hi: u32 = @intCast(mag >> 12);
                            const lo: u12 = @intCast(mag & 4095);
                            const base_hi: u32 = if (is_sub_eff) 0xD1400000 else 0x91400000;
                            try self.emitRaw32(base_hi | (hi << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                            if (is_sub_eff) {
                                try self.asm_buf.subRegImm(dst, dst, lo);
                            } else {
                                try self.asm_buf.addRegImm(dst, dst, lo);
                            }
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                    }
                    // Signed power-of-2 & Granlund-Montgomery magic-multiplier `div_i64` / `mod_i64` (for ALL `|imm| >= 2`!)
                    if ((inst.op == .div_i64 or inst.op == .mod_i64) and imm != std.math.minInt(i64) and (imm >= 2 or imm <= -2)) {
                        const neg_div = (imm < 0 and inst.op == .div_i64);
                        const pos_d: i64 = if (imm < 0) -imm else imm;
                        const u: u64 = @intCast(pos_d);
                        if ((u & (u - 1)) == 0) {
                            const k: u6 = @intCast(@ctz(u));
                            if (k >= 1 and k <= 62) {
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                if (k == 1) {
                                    // add x17, ra, ra, lsr #63
                                    try self.emitRaw32(0x8B400000 | (ra_enc << 16) | (63 << 10) | (ra_enc << 5) | 17);
                                } else {
                                    // asr x17, ra, #63; add x17, ra, x17, lsr #(64-k)
                                    try self.asm_buf.asrRegImm(.x17, ra, 63);
                                    const lsr_amt: u32 = 64 - @as(u32, k);
                                    try self.emitRaw32(0x8B400000 | (@as(u32, 17) << 16) | (lsr_amt << 10) | (ra_enc << 5) | 17);
                                }
                                if (inst.op == .div_i64) {
                                    try self.asm_buf.asrRegImm(dst, .x17, k);
                                    if (neg_div) try self.emitRaw32(0xCB0003E0 | (@as(u32, @intFromEnum(dst)) << 16) | @as(u32, @intFromEnum(dst)));
                                } else {
                                    try self.asm_buf.asrRegImm(.x17, .x17, k);
                                    // sub dst, ra, x17, lsl #k
                                    try self.emitRaw32(0xCB000000 | (@as(u32, 17) << 16) | (@as(u32, k) << 10) | (ra_enc << 5) | @as(u32, @intFromEnum(dst)));
                                }
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        } else if (pos_d >= 3) {
                            // Granlund-Montgomery magic-multiplier signed 64-bit div/mod (`SMULH`, 4-5 cycles vs 12-15 cycle `SDIV`!)
                            const magic = computeSignedDivMagic64(pos_d);
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            const ra_enc: u32 = @intFromEnum(ra);
                            try self.asm_buf.movRegImm64(.x17, magic.multiplier);
                            // smulh x17, ra, x17
                            try self.emitRaw32(0x9B407C00 | (@as(u32, 17) << 16) | (ra_enc << 5) | 17);
                            if (magic.multiplier < 0) {
                                try self.asm_buf.addRegReg(.x17, .x17, ra);
                            }
                            if (magic.shift > 0) {
                                try self.asm_buf.asrRegImm(.x17, .x17, magic.shift);
                            }
                            if (inst.op == .div_i64) {
                                // add dst, x17, x17, lsr #63
                                try self.emitRaw32(0x8B400000 | (@as(u32, 17) << 16) | (63 << 10) | (@as(u32, 17) << 5) | @as(u32, @intFromEnum(dst)));
                                if (neg_div) try self.emitRaw32(0xCB0003E0 | (@as(u32, @intFromEnum(dst)) << 16) | @as(u32, @intFromEnum(dst)));
                            } else {
                                // add x17, x17, x17, lsr #63; mov x8, #pos_d; msub dst, x17, x8, ra
                                try self.emitRaw32(0x8B400000 | (@as(u32, 17) << 16) | (63 << 10) | (@as(u32, 17) << 5) | 17);
                                try self.asm_buf.movRegImm64(.x8, pos_d);
                                try self.emitRaw32(0x9B008000 | (@as(u32, 8) << 16) | (ra_enc << 10) | (@as(u32, 17) << 5) | @as(u32, @intFromEnum(dst)));
                            }
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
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
                    if (inst.op == .ushr and imm >= 0 and imm <= 63) {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        try self.emitRaw32(0xD340FC00 | (@as(u32, @intCast(imm)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (inst.op == .bit_and or inst.op == .bit_or or inst.op == .bit_xor) {
                        if (arm64.Assembler.encodeLogicalImm64(@bitCast(imm))) |imm13| {
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            const base_bit: u32 = switch (inst.op) {
                                .bit_and => 0x92000000,
                                .bit_or => 0xB2000000,
                                .bit_xor => 0xD2000000,
                                else => unreachable,
                            };
                            try self.emitRaw32(base_bit | (@as(u32, imm13) << 10) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                    }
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
                        // `x * (2^s + 1)` (3, 5, 9, 17, 33, ...) -> 1-instruction `ADD dst, ra, ra, LSL #s`!
                        if (u >= 3 and ((u - 1) & (u - 2)) == 0) {
                            const s: u32 = @ctz(u - 1);
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            const ra_enc: u32 = @intFromEnum(ra);
                            try self.emitRaw32(0x8B000000 | (ra_enc << 16) | (s << 10) | (ra_enc << 5) | @as(u32, @intFromEnum(dst)));
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        if (u >= 7 and u < std.math.maxInt(u64) and ((u + 1) & u) == 0) {
                            const s: u6 = @intCast(@ctz(u + 1));
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            try self.asm_buf.lslRegImm(.x17, ra, s);
                            try self.asm_buf.subRegReg(dst, .x17, ra);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        // Shifted Fermat/Mersenne multiplies `(2^a ± 1) * 2^b` (`6, 10, 12, 14, 18, 20, 24, 28, 30, 36, 40, 60, ...`):
                        // 2 single-cycle ALU instructions instead of `MOVZ + MUL`!
                        const tz: u6 = @intCast(@ctz(u));
                        if (tz >= 1) {
                            const odd = u >> tz;
                            if (odd >= 3 and ((odd - 1) & (odd - 2)) == 0) {
                                const a_sh: u32 = @ctz(odd - 1);
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                // add x17, ra, ra, lsl #a; lsl dst, x17, #b
                                try self.emitRaw32(0x8B000000 | (ra_enc << 16) | (a_sh << 10) | (ra_enc << 5) | 17);
                                try self.asm_buf.lslRegImm(dst, .x17, tz);
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                            if (odd >= 7 and odd < std.math.maxInt(u64) and ((odd + 1) & odd) == 0) {
                                const a_sh: u32 = @ctz(odd + 1);
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                // sub x17, ra, ra, lsl #a; neg dst, x17, lsl #b (`sub dst, xzr, x17, lsl #b`)
                                try self.emitRaw32(0xCB000000 | (ra_enc << 16) | (a_sh << 10) | (ra_enc << 5) | 17);
                                try self.emitRaw32(0xCB0003E0 | (@as(u32, 17) << 16) | (@as(u32, tz) << 10) | @as(u32, @intFromEnum(dst)));
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        }
                    } else if (inst.op == .mul_i64 and imm < -1) {
                        // `x * (-2^s)` -> 1-instruction `NEG dst, ra, LSL #s` (`SUB dst, XZR, ra, LSL #s`)!
                        const neg_u: u64 = @bitCast(-%imm);
                        if ((neg_u & (neg_u - 1)) == 0) {
                            const s: u32 = @ctz(neg_u);
                            if (s >= 1 and s <= 63) {
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                try self.emitRaw32(0xCB0003E0 | (@as(u32, @intFromEnum(ra)) << 16) | (s << 10) | @as(u32, @intFromEnum(dst)));
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        }
                        // `x * (1 - 2^s)` (-3, -7, -15, -31, -63, ...) -> 1-instruction `SUB dst, ra, ra, LSL #s`!
                        if (neg_u >= 3 and neg_u < std.math.maxInt(u64) and ((neg_u + 1) & neg_u) == 0) {
                            const s: u32 = @ctz(neg_u + 1);
                            if (s >= 2 and s <= 63) {
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                try self.emitRaw32(0xCB000000 | (ra_enc << 16) | (s << 10) | (ra_enc << 5) | @as(u32, @intFromEnum(dst)));
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        }
                        // Shifted negative Fermat/Mersenne multiplies `-(2^a ± 1) * 2^b` (`-6, -10, -12, -14, -20, -24, ...`):
                        const ntz: u6 = @intCast(@ctz(neg_u));
                        if (ntz >= 1) {
                            const nodd = neg_u >> ntz;
                            if (nodd >= 3 and ((nodd - 1) & (nodd - 2)) == 0) {
                                const a_sh: u32 = @ctz(nodd - 1);
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                // add x17, ra, ra, lsl #a; neg dst, x17, lsl #b
                                try self.emitRaw32(0x8B000000 | (ra_enc << 16) | (a_sh << 10) | (ra_enc << 5) | 17);
                                try self.emitRaw32(0xCB0003E0 | (@as(u32, 17) << 16) | (@as(u32, ntz) << 10) | @as(u32, @intFromEnum(dst)));
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                            if (nodd >= 7 and nodd < std.math.maxInt(u64) and ((nodd + 1) & nodd) == 0) {
                                const a_sh: u32 = @ctz(nodd + 1);
                                const ra = try self.loadValToReg(plan, inst.a, .x16);
                                const ra_enc: u32 = @intFromEnum(ra);
                                // sub x17, ra, ra, lsl #a; lsl dst, x17, #b
                                try self.emitRaw32(0xCB000000 | (ra_enc << 16) | (a_sh << 10) | (ra_enc << 5) | 17);
                                try self.asm_buf.lslRegImm(dst, .x17, ntz);
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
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
                        try self.asm_buf.divRegReg(.x8, ra, rb);
                        // msub dst, x8, rb, ra -> dst = ra - x8 * rb
                        try self.emitRaw32(0x9B008000 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x8)) << 5) | @as(u32, @intFromEnum(dst)));
                        // Match x86-64 behavior on divisor 0: `cmp rb, #0; csel dst, xzr, dst, eq` -> 0.
                        try self.asm_buf.cmpRegImm(rb, 0);
                        // CSEL Xd, Xn, Xm, EQ: 0x9A800000 | (Rm << 16) | (cond << 12) | (Rn << 5) | Rd (Rn=31=XZR, cond=0=EQ)
                        try self.emitRaw32(0x9A800000 | (@as(u32, @intFromEnum(dst)) << 16) | (0 << 12) | (31 << 5) | @as(u32, @intFromEnum(dst)));
                    },
                    .bit_and => try self.asm_buf.andRegReg(dst, ra, rb),
                    .bit_or => try self.asm_buf.orrRegReg(dst, ra, rb),
                    .bit_xor => try self.asm_buf.eorRegReg(dst, ra, rb),
                    .shl => try self.emitRaw32(0x9AC02000 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))),
                    .shr => try self.emitRaw32(0x9AC02800 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))),
                    .ushr => try self.emitRaw32(0x9AC02400 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))),
                    else => unreachable,
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .neg_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                if (inst.a != ir.NONE_VAL and plan.fused_shift[inst.a]) {
                    // Single-instruction `NEG dst, rm, LSL/LSR/ASR #k` (`SUB dst, XZR, rm, sh #k`)!
                    const sh_i = f.insts.items[inst.a];
                    const rm = try self.loadValToReg(plan, sh_i.a, .x16);
                    const k: u32 = if (sh_i.op == .mul_i64)
                        @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                    else
                        @intCast(f.insts.items[sh_i.b].imm_i64);
                    const sh_bits: u32 = switch (sh_i.op) {
                        .shl, .mul_i64 => 0b00,
                        .ushr => 0b01,
                        .shr => 0b10,
                        else => 0b00,
                    };
                    try self.emitRaw32(0xCB0003E0 | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                if (inst.a != ir.NONE_VAL and plan.fused_mul[inst.a]) {
                    // Single-instruction `MNEG dst, rn, rm` (`MSUB dst, rn, rm, XZR` = `-(rn * rm)`)!
                    const mi = f.insts.items[inst.a];
                    const rn = try self.loadValToReg(plan, mi.a, .x16);
                    const rm = try self.loadValToReg(plan, mi.b, .x17);
                    try self.emitRaw32(0x9B00FC00 | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                try self.asm_buf.negReg(dst, ra);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .bit_not => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                if (inst.a != ir.NONE_VAL and plan.fused_shift[inst.a]) {
                    // Single-instruction `MVN dst, rm, LSL/LSR/ASR #k` (`ORN dst, XZR, rm, sh #k`)!
                    const sh_i = f.insts.items[inst.a];
                    const rm = try self.loadValToReg(plan, sh_i.a, .x16);
                    const k: u32 = if (sh_i.op == .mul_i64)
                        @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                    else
                        @intCast(f.insts.items[sh_i.b].imm_i64);
                    const sh_bits: u32 = switch (sh_i.op) {
                        .shl, .mul_i64 => 0b00,
                        .ushr => 0b01,
                        .shr => 0b10,
                        else => 0b00,
                    };
                    try self.emitRaw32(0xAA2003E0 | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                try self.emitRaw32(0xAA2003E0 | (@as(u32, @intFromEnum(ra)) << 16) | @as(u32, @intFromEnum(dst)));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .add_f64, .sub_f64, .mul_f64, .div_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                // Fused Multiply-Add (`fmadd dst, dn, dm, da` = da + dn * dm),
                // Fused Multiply-Sub (`fmsub dst, dn, dm, da` = da - dn * dm), and
                // Fused Negated Multiply-Sub (`fnmsub dst, dn, dm, da` = dn * dm - da) -> 1 instruction!
                if ((inst.op == .add_f64 or inst.op == .sub_f64) and
                    ((inst.a != ir.NONE_VAL and plan.fused_mul[inst.a]) or (inst.b != ir.NONE_VAL and plan.fused_mul[inst.b])))
                {
                    const b_is_m = (inst.b != ir.NONE_VAL and plan.fused_mul[inst.b]);
                    const mi = f.insts.items[if (b_is_m) inst.b else inst.a];
                    const acc_id = if (b_is_m) inst.a else inst.b;
                    const dn = try self.loadValToFpReg(plan, mi.a, FP_TMP_A);
                    const dm = try self.loadValToFpReg(plan, mi.b, FP_TMP_B);
                    const da = try self.loadValToFpReg(plan, acc_id, 29);
                    const opc: u32 = if (inst.op == .add_f64)
                        0x1F400000 // fmadd: da + dn * dm
                    else if (b_is_m)
                        0x1F408000 // fmsub: da - dn * dm
                    else
                        0x1F608000; // fnmsub: dn * dm - da
                    try self.emitRaw32(opc | (@as(u32, dm) << 16) | (@as(u32, da) << 10) | (@as(u32, dn) << 5) | @as(u32, dst_d));
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                    return;
                }
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                const base: u32 = switch (inst.op) {
                    .add_f64 => 0x1E602800,
                    .sub_f64 => 0x1E603800,
                    .mul_f64 => 0x1E600800,
                    .div_f64 => 0x1E601800,
                    else => unreachable,
                };
                try self.emitRaw32(base | (@as(u32, db) << 16) | (@as(u32, da) << 5) | @as(u32, dst_d));
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .mod_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                // Inline IEEE-754 remainder: `da - trunc(da / db) * db` in 3 hardware FP instructions!
                // fdiv d29, da, db
                try self.emitRaw32(0x1E601800 | (@as(u32, db) << 16) | (@as(u32, da) << 5) | 29);
                // frintz d29, d29
                try self.emitRaw32(0x1E65C000 | (@as(u32, 29) << 5) | 29);
                // fmsub dst_d, d29, db, da (= da - d29 * db)
                try self.emitRaw32(0x1F408000 | (@as(u32, db) << 16) | (@as(u32, da) << 10) | (@as(u32, 29) << 5) | @as(u32, dst_d));
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .neg_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                if (inst.a != ir.NONE_VAL and plan.fused_mul[inst.a]) {
                    // Single-instruction `FNMUL dst_d, dn, dm` (`-(dn * dm)`)!
                    const mi = f.insts.items[inst.a];
                    const dn = try self.loadValToFpReg(plan, mi.a, FP_TMP_A);
                    const dm = try self.loadValToFpReg(plan, mi.b, FP_TMP_B);
                    try self.emitRaw32(0x1E608800 | (@as(u32, dm) << 16) | (@as(u32, dn) << 5) | @as(u32, dst_d));
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                    return;
                }
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                try self.emitRaw32(0x1E614000 | (@as(u32, da) << 5) | @as(u32, dst_d));
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .i64_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                try self.emitRaw32(0x9E620000 | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, dst_d)); // scvtf dd, ra
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .f64_to_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x9E780000 | (@as(u32, da) << 5) | @as(u32, @intFromEnum(dst))); // fcvtzs dst, da
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .math_sqrt, .math_floor, .math_ceil, .math_trunc => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                const base: u32 = switch (inst.op) {
                    .math_sqrt => 0x1E61C000,
                    .math_floor => 0x1E654000,
                    .math_ceil => 0x1E64C000,
                    .math_trunc => 0x1E65C000,
                    else => unreachable,
                };
                try self.emitRaw32(base | (@as(u32, da) << 5) | @as(u32, dst_d));
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .math_fround => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                // fcvt s_dst, d_a; fcvt d_dst, s_dst (2 hardware cycles, 100% IEEE-754 exact!)
                try self.emitRaw32(0x1E624000 | (@as(u32, da) << 5) | @as(u32, dst_d));
                try self.emitRaw32(0x1E22C000 | (@as(u32, dst_d) << 5) | @as(u32, dst_d));
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .math_round, .math_sin, .math_cos, .math_tan, .math_exp, .math_log, .math_log2, .math_log10, .math_cbrt, .math_expm1, .math_log1p => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, 0);
                try self.emitFmovFpToFp(0, da);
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
                try self.emitCallSymbol(sym);
                try self.storeFpRegToVal(plan, inst.id, 0);
            },
            .math_pow => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                try self.emitFmovFpToFp(0, da);
                try self.emitFmovFpToFp(1, db);
                try self.emitCallSymbol("__home_rt_math_pow");
                try self.storeFpRegToVal(plan, inst.id, 0);
            },
            .math_abs => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.ty == .f64_t) {
                    const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                    const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                    try self.emitRaw32(0x1E60C000 | (@as(u32, da) << 5) | @as(u32, dst_d)); // fabs
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                } else {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    const dst = destReg(plan, inst.id, .x16);
                    try self.asm_buf.cmpRegImm(ra, 0);
                    // cneg dst, ra, lt == csneg dst, ra, ra, ge (cond=10=0xA)
                    try self.emitRaw32(0xDA800400 | (@as(u32, @intFromEnum(ra)) << 16) | (@as(u32, 0xA) << 12) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .math_min, .math_max => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.ty == .f64_t) {
                    const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                    const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                    const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                    const base: u32 = if (inst.op == .math_min) 0x1E605800 else 0x1E604800;
                    try self.emitRaw32(base | (@as(u32, db) << 16) | (@as(u32, da) << 5) | @as(u32, dst_d));
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                } else {
                    const dst = destReg(plan, inst.id, .x16);
                    const cbits: u32 = if (inst.op == .math_min) condBits(.lt) else condBits(.gt);
                    const b_imm: ?i64 = if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) plan.locs[inst.b].inline_const else null;
                    if (b_imm != null and (b_imm.? == 0 or b_imm.? == 1 or b_imm.? == -1)) {
                        // Zero-register `min`/`max` with `0`, `1`, or `-1` -> 2 insns, 0 scratch regs!
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        if (b_imm.? == 0) {
                            try self.asm_buf.cmpRegImm(ra, 0);
                            try self.emitRaw32(0x9A9F0000 | (cbits << 12) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))); // csel dst, ra, xzr, cond
                        } else if (b_imm.? == 1) {
                            try self.asm_buf.cmpRegImm(ra, 1);
                            try self.emitRaw32(0x9A9F0400 | (cbits << 12) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))); // csinc dst, ra, xzr, cond
                        } else {
                            try self.emitRaw32(0xB100041F | (@as(u32, @intFromEnum(ra)) << 5)); // cmn ra, #1
                            try self.emitRaw32(0xDA9F0000 | (cbits << 12) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))); // csinv dst, ra, xzr, cond
                        }
                    } else {
                        const ra = try self.loadValToReg(plan, inst.a, .x16);
                        const rb = try self.loadValToReg(plan, inst.b, .x17);
                        try self.asm_buf.cmpRegReg(ra, rb);
                        try self.emitRaw32(0x9A800000 | (@as(u32, @intFromEnum(rb)) << 16) | (cbits << 12) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst)));
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .math_imul => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) {
                    const imm = plan.locs[inst.b].inline_const;
                    const ra_enc: u32 = @intFromEnum(ra);
                    const dst_enc: u32 = @intFromEnum(dst);
                    if (imm > 0 and imm <= 0x8000_0000 and ((@as(u64, @intCast(imm)) & (@as(u64, @intCast(imm)) - 1)) == 0)) {
                        const k: u32 = @ctz(@as(u64, @intCast(imm)));
                        if (k == 0) {
                            try self.emitRaw32(0x93407C00 | (ra_enc << 5) | dst_enc); // sxtw xd, wa
                        } else {
                            // 1-cycle `lsl wd, wa, #k` (`ubfm wd, wa, #(32-k), #(31-k)`) + `sxtw xd, wd`!
                            try self.emitRaw32(0x53000000 | ((32 - k) << 16) | ((31 - k) << 10) | (ra_enc << 5) | dst_enc);
                            try self.emitRaw32(0x93407C00 | (dst_enc << 5) | dst_enc);
                        }
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // 1-cycle `ADD Wd, Wa, Wa, LSL #s` + `SXTW Xd, Wd` for `2^s + 1` (`3, 5, 9, 17, 33, ...`)!
                    if (imm >= 3 and imm <= 0x4000_0001) {
                        const u: u64 = @intCast(imm);
                        if (((u - 1) & (u - 2)) == 0) {
                            const s: u32 = @ctz(u - 1);
                            try self.emitRaw32(0x0B000000 | (ra_enc << 16) | (s << 10) | (ra_enc << 5) | dst_enc);
                            try self.emitRaw32(0x93407C00 | (dst_enc << 5) | dst_enc);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                    }
                    // 1-cycle `NEG Wd, Wa, LSL #s` / `SUB Wd, Wa, Wa, LSL #s` + `SXTW Xd, Wd` for `-1, -2^s, 1-2^s`!
                    if (imm == -1) {
                        try self.emitRaw32(0x4B0003E0 | (ra_enc << 16) | dst_enc); // neg wd, wa
                        try self.emitRaw32(0x93407C00 | (dst_enc << 5) | dst_enc);
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    if (imm < -1 and imm >= -0x8000_0000) {
                        const neg_u: u64 = @intCast(-imm);
                        if ((neg_u & (neg_u - 1)) == 0) {
                            const s: u32 = @ctz(neg_u);
                            try self.emitRaw32(0x4B0003E0 | (ra_enc << 16) | (s << 10) | dst_enc); // neg wd, wa, lsl #s
                            try self.emitRaw32(0x93407C00 | (dst_enc << 5) | dst_enc);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        if (neg_u >= 3 and ((neg_u + 1) & neg_u) == 0) {
                            const s: u32 = @ctz(neg_u + 1);
                            if (s <= 31) {
                                try self.emitRaw32(0x4B000000 | (ra_enc << 16) | (s << 10) | (ra_enc << 5) | dst_enc); // sub wd, wa, wa, lsl #s
                                try self.emitRaw32(0x93407C00 | (dst_enc << 5) | dst_enc);
                                try self.storeRegToVal(plan, inst.id, dst);
                                return;
                            }
                        }
                    }
                }
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                try self.emitRaw32(0x1B007C00 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))); // mul wd, wa, wb
                try self.emitRaw32(0x93407C00 | (@as(u32, @intFromEnum(dst)) << 5) | @as(u32, @intFromEnum(dst))); // sxtw xd, wd
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .math_clz32 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.emitRaw32(0x5AC01000 | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, @intFromEnum(dst))); // clz wd, wa
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .select => {
                if (plan.locs[inst.id] == .none) return;
                const cond: arm64.Assembler.Cond = if (inst.a != ir.NONE_VAL and plan.fused_cmp[inst.a])
                    cmpCondFor(f, f.insts.items[inst.a])
                else blk: {
                    const rc = try self.loadValToReg(plan, inst.a, .x8);
                    try self.asm_buf.cmpRegImm(rc, 0);
                    break :blk .ne;
                };
                if (inst.ty == .f64_t) {
                    const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_A);
                    const dc = try self.loadValToFpReg(plan, inst.c, FP_TMP_B);
                    const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                    try self.emitRaw32(0x1E600C00 | (@as(u32, dc) << 16) | (condBits(cond) << 12) | (@as(u32, db) << 5) | @as(u32, dst_d));
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                } else {
                    const dst = destReg(plan, inst.id, .x16);
                    const c_bits = condBits(cond);
                    const inv_bits = c_bits ^ 1;
                    const b_imm: ?i64 = if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) plan.locs[inst.b].inline_const else null;
                    const c_imm: ?i64 = if (inst.c != ir.NONE_VAL and plan.locs[inst.c] == .inline_const) plan.locs[inst.c].inline_const else null;

                    // Single-instruction 2-register `CSINC`/`CSNEG`/`CSINV` (`select(cond, op(rm), rn)` or swapped)!
                    if ((inst.b != ir.NONE_VAL and plan.fused_csel_op[inst.b]) or (inst.c != ir.NONE_VAL and plan.fused_csel_op[inst.c])) {
                        const b_is_op = (inst.b != ir.NONE_VAL and plan.fused_csel_op[inst.b]);
                        const op_i = f.insts.items[if (b_is_op) inst.b else inst.c];
                        const other_id = if (b_is_op) inst.c else inst.b;
                        const rn = try self.loadValToReg(plan, other_id, .x16);
                        const rm = try self.loadValToReg(plan, op_i.a, .x17);
                        // CSINC/CSNEG/CSINV dst, rn, rm, sel_c returns `rn` when `sel_c` holds and `op(rm)` otherwise!
                        const sel_c: u32 = if (b_is_op) inv_bits else c_bits;
                        const base_opc: u32 = switch (op_i.op) {
                            .add_i64 => 0x9A800400, // csinc
                            .neg_i64 => 0xDA800400, // csneg
                            .bit_not => 0xDA800000, // csinv
                            else => unreachable,
                        };
                        try self.emitRaw32(base_opc | (@as(u32, @intFromEnum(rm)) << 16) | (sel_c << 12) | (@as(u32, @intFromEnum(rn)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // Single-instruction ARM64 zero-register `CSET`/`CSETM`/`CSINC`/`CSINV`/`CSNEG`/`CSEL XZR` fast paths!
                    if (b_imm != null and c_imm != null and b_imm.? == 1 and c_imm.? == 0) {
                        try self.emitRaw32(0x9A9F07E0 | (inv_bits << 12) | @as(u32, @intFromEnum(dst))); // cset dst, cond
                    } else if (b_imm != null and c_imm != null and b_imm.? == 0 and c_imm.? == 1) {
                        try self.emitRaw32(0x9A9F07E0 | (c_bits << 12) | @as(u32, @intFromEnum(dst))); // cset dst, inv(cond)
                    } else if (b_imm != null and c_imm != null and b_imm.? == -1 and c_imm.? == 0) {
                        try self.emitRaw32(0xDA9F03E0 | (inv_bits << 12) | @as(u32, @intFromEnum(dst))); // csetm dst, cond
                    } else if (b_imm != null and c_imm != null and b_imm.? == 0 and c_imm.? == -1) {
                        try self.emitRaw32(0xDA9F03E0 | (c_bits << 12) | @as(u32, @intFromEnum(dst))); // csetm dst, inv(cond)
                    } else if (b_imm != null and c_imm != null and ((c_imm.? == b_imm.? +% 1 and b_imm.? >= -65536 and b_imm.? <= 65535) or (b_imm.? == c_imm.? +% 1 and c_imm.? >= -65536 and c_imm.? <= 65535))) {
                        // Adjacent constant pair `(k, k+1)` or `(k+1, k)` -> `mov x16, #k; csinc dst, x16, x16, cond` (2 insns instead of 3!)
                        const base_k = if (c_imm.? == b_imm.? +% 1) b_imm.? else c_imm.?;
                        const sel_c = if (c_imm.? == b_imm.? +% 1) c_bits else inv_bits;
                        try self.asm_buf.movRegImm64(.x16, base_k);
                        try self.emitRaw32(0x9A800400 | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 16) | (sel_c << 12) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, @intFromEnum(dst)));
                    } else if (b_imm != null and c_imm != null and c_imm.? == -%b_imm.? and b_imm.? >= -65536 and b_imm.? <= 65535) {
                        // Negated constant pair `(k, -k)` (including `(1, -1)`) -> `mov x16, #k; csneg dst, x16, x16, cond` (2 insns instead of 3!)
                        try self.asm_buf.movRegImm64(.x16, b_imm.?);
                        try self.emitRaw32(0xDA800400 | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 16) | (c_bits << 12) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, @intFromEnum(dst)));
                    } else if (b_imm != null and c_imm != null and c_imm.? == ~b_imm.? and b_imm.? >= -65536 and b_imm.? <= 65535) {
                        // Bitwise-inverted constant pair `(k, ~k)` -> `mov x16, #k; csinv dst, x16, x16, cond` (2 insns instead of 3!)
                        try self.asm_buf.movRegImm64(.x16, b_imm.?);
                        try self.emitRaw32(0xDA800000 | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 16) | (c_bits << 12) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, @intFromEnum(dst)));
                    } else if (c_imm != null and c_imm.? == 0) {
                        const rb = try self.loadValToReg(plan, inst.b, .x16);
                        try self.emitRaw32(0x9A9F0000 | (c_bits << 12) | (@as(u32, @intFromEnum(rb)) << 5) | @as(u32, @intFromEnum(dst))); // csel dst, rb, xzr, cond
                    } else if (b_imm != null and b_imm.? == 0) {
                        const rc = try self.loadValToReg(plan, inst.c, .x17);
                        try self.emitRaw32(0x9A8003E0 | (@as(u32, @intFromEnum(rc)) << 16) | (c_bits << 12) | @as(u32, @intFromEnum(dst))); // csel dst, xzr, rc, cond
                    } else if (c_imm != null and c_imm.? == 1) {
                        const rb = try self.loadValToReg(plan, inst.b, .x16);
                        try self.emitRaw32(0x9A9F0400 | (c_bits << 12) | (@as(u32, @intFromEnum(rb)) << 5) | @as(u32, @intFromEnum(dst))); // csinc dst, rb, xzr, cond
                    } else if (b_imm != null and b_imm.? == 1) {
                        const rc = try self.loadValToReg(plan, inst.c, .x17);
                        try self.emitRaw32(0x9A9F0400 | (inv_bits << 12) | (@as(u32, @intFromEnum(rc)) << 5) | @as(u32, @intFromEnum(dst))); // csinc dst, rc, xzr, inv(cond)
                    } else if (c_imm != null and c_imm.? == -1) {
                        const rb = try self.loadValToReg(plan, inst.b, .x16);
                        try self.emitRaw32(0xDA9F0000 | (c_bits << 12) | (@as(u32, @intFromEnum(rb)) << 5) | @as(u32, @intFromEnum(dst))); // csinv dst, rb, xzr, cond
                    } else if (b_imm != null and b_imm.? == -1) {
                        const rc = try self.loadValToReg(plan, inst.c, .x17);
                        try self.emitRaw32(0xDA9F0000 | (inv_bits << 12) | (@as(u32, @intFromEnum(rc)) << 5) | @as(u32, @intFromEnum(dst))); // csinv dst, rc, xzr, inv(cond)
                    } else {
                        const rb = try self.loadValToReg(plan, inst.b, .x16);
                        const rc = try self.loadValToReg(plan, inst.c, .x17);
                        try self.emitRaw32(0x9A800000 | (@as(u32, @intFromEnum(rc)) << 16) | (c_bits << 12) | (@as(u32, @intFromEnum(rb)) << 5) | @as(u32, @intFromEnum(dst)));
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                // Fused into single-instruction `cbz`/`cbnz` at `br_if`!
                if (plan.fused_cbz[inst.id]) return;
                const is_fp = isFpCmp(f, inst);
                if (is_fp) {
                    const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                    if (inst.b != ir.NONE_VAL and f.insts.items[inst.b].op == .const_f64 and f.insts.items[inst.b].imm_f64 == 0.0) {
                        // Zero-register `fcmp da, #0.0` (exact IEEE-754 for ±0.0 and NaN)!
                        try self.emitRaw32(0x1E602008 | (@as(u32, da) << 5));
                    } else {
                        const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                        try self.emitRaw32(0x1E602000 | (@as(u32, db) << 16) | (@as(u32, da) << 5)); // fcmp da, db
                    }
                } else if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and inst.a != ir.NONE_VAL and plan.fused_tst[inst.a]) {
                    // Single-instruction `tst rn, #imm`, `tst rn, rm`, OR `tst rn, rm, LSL/LSR/ASR #k` (`ands xzr, ...`)!
                    const and_i = f.insts.items[inst.a];
                    if (plan.fused_shift[and_i.b] or plan.fused_shift[and_i.a]) {
                        const b_is_sh = plan.fused_shift[and_i.b];
                        const sh_i = f.insts.items[if (b_is_sh) and_i.b else and_i.a];
                        const other_id = if (b_is_sh) and_i.a else and_i.b;
                        const rn = try self.loadValToReg(plan, other_id, .x16);
                        const rm = try self.loadValToReg(plan, sh_i.a, .x17);
                        const k: u32 = if (sh_i.op == .mul_i64)
                            @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                        else
                            @intCast(f.insts.items[sh_i.b].imm_i64);
                        const sh_bits: u32 = switch (sh_i.op) {
                            .shl, .mul_i64 => 0b00,
                            .ushr => 0b01,
                            .shr => 0b10,
                            else => 0b00,
                        };
                        try self.emitRaw32(0xEA00001F | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(rn)) << 5));
                    } else {
                        const rn = try self.loadValToReg(plan, and_i.a, .x16);
                        if (plan.locs[and_i.b] == .inline_const) {
                            if (arm64.Assembler.encodeLogicalImm64(@bitCast(plan.locs[and_i.b].inline_const))) |imm13| {
                                try self.emitRaw32(0xF200001F | (@as(u32, imm13) << 10) | (@as(u32, @intFromEnum(rn)) << 5));
                            } else {
                                const rm = try self.loadValToReg(plan, and_i.b, .x17);
                                try self.emitRaw32(0xEA00001F | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5));
                            }
                        } else {
                            const rm = try self.loadValToReg(plan, and_i.b, .x17);
                            try self.emitRaw32(0xEA00001F | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5));
                        }
                    }
                } else if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and
                    ((inst.b != ir.NONE_VAL and plan.fused_cmn[inst.b]) or (inst.a != ir.NONE_VAL and plan.fused_cmn[inst.a])))
                {
                    // Single-instruction `cmn rn, rm[, shift #k]` (`adds xzr, rn, rm[, shift #k]`) for `a == -(b << k)`!
                    const b_is_neg = (inst.b != ir.NONE_VAL and plan.fused_cmn[inst.b]);
                    const neg_i = f.insts.items[if (b_is_neg) inst.b else inst.a];
                    const other_id = if (b_is_neg) inst.a else inst.b;
                    const rn = try self.loadValToReg(plan, other_id, .x16);
                    if (plan.fused_shift[neg_i.a]) {
                        const sh_i = f.insts.items[neg_i.a];
                        const rm = try self.loadValToReg(plan, sh_i.a, .x17);
                        const k: u32 = if (sh_i.op == .mul_i64)
                            @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                        else
                            @intCast(f.insts.items[sh_i.b].imm_i64);
                        const sh_bits: u32 = switch (sh_i.op) {
                            .shl, .mul_i64 => 0b00,
                            .ushr => 0b01,
                            .shr => 0b10,
                            else => 0b00,
                        };
                        try self.emitRaw32(0xAB00001F | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(rn)) << 5));
                    } else {
                        const rm = try self.loadValToReg(plan, neg_i.a, .x17);
                        try self.emitRaw32(0xAB00001F | (@as(u32, @intFromEnum(rm)) << 16) | (@as(u32, @intFromEnum(rn)) << 5));
                    }
                } else {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    if (inst.b != ir.NONE_VAL) {
                        if (plan.fused_shift[inst.b]) {
                            // Single-instruction `CMP ra, rm, LSL/LSR/ASR #k` (`SUBS XZR, ra, rm, sh #k`)!
                            const sh_i = f.insts.items[inst.b];
                            const rm = try self.loadValToReg(plan, sh_i.a, .x17);
                            const k: u32 = if (sh_i.op == .mul_i64)
                                @ctz(@as(u64, @intCast(f.insts.items[sh_i.b].imm_i64)))
                            else
                                @intCast(f.insts.items[sh_i.b].imm_i64);
                            const sh_bits: u32 = switch (sh_i.op) {
                                .shl, .mul_i64 => 0b00,
                                .ushr => 0b01,
                                .shr => 0b10,
                                else => 0b00,
                            };
                            try self.emitRaw32(0xEB00001F | (sh_bits << 22) | (@as(u32, @intFromEnum(rm)) << 16) | (k << 10) | (@as(u32, @intFromEnum(ra)) << 5));
                        } else if (plan.locs[inst.b] == .inline_const) {
                            const imm = plan.locs[inst.b].inline_const;
                            if (imm >= 0 and imm <= 4095) {
                                try self.asm_buf.cmpRegImm(ra, @intCast(imm));
                            } else if (imm < 0 and imm >= -4095) {
                                // cmn ra, #(-imm) == adds xzr, ra, #(-imm) (1 insn)
                                const mag: u32 = @intCast(-imm);
                                try self.emitRaw32(0xB100001F | (mag << 10) | (@as(u32, @intFromEnum(ra)) << 5));
                            } else if (imm > 0 and (imm & 0xFFF) == 0 and (imm >> 12) <= 4095) {
                                // cmp ra, #(imm >> 12), lsl #12 (1 insn for 4096..16773120 multiples!)
                                const hi: u32 = @intCast(imm >> 12);
                                try self.emitRaw32(0xF140001F | (hi << 10) | (@as(u32, @intFromEnum(ra)) << 5));
                            } else if (imm < 0 and ((-imm) & 0xFFF) == 0 and ((-imm) >> 12) <= 4095) {
                                // cmn ra, #((-imm) >> 12), lsl #12 (1 insn)
                                const hi: u32 = @intCast((-imm) >> 12);
                                try self.emitRaw32(0xB140001F | (hi << 10) | (@as(u32, @intFromEnum(ra)) << 5));
                            } else {
                                const rb = try self.loadValToReg(plan, inst.b, .x17);
                                try self.asm_buf.cmpRegReg(ra, rb);
                            }
                        } else {
                            const rb = try self.loadValToReg(plan, inst.b, .x17);
                            try self.asm_buf.cmpRegReg(ra, rb);
                        }
                    } else {
                        try self.asm_buf.cmpRegImm(ra, 0);
                    }
                }
                if (plan.fused_cmp[inst.id] or plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.cset(dst, cmpCondFor(f, inst));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_stack_obj => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                const off = plan.stack_obj_offsets[inst.id];
                if (off >= 0 and off <= 4095) {
                    try self.asm_buf.addRegImm(dst, .sp, @intCast(off));
                } else {
                    try self.asm_buf.movRegImm64(.x17, off);
                    try self.asm_buf.addRegReg(dst, .sp, .x17);
                }
                const slots: usize = if (inst.imm_i64 > 0) @intCast(inst.imm_i64) else 4;
                const total_bytes: usize = aot_rt.AotObjectHeader.SLOTS_OFFSET + slots * 8;
                const hdr_word: u64 = aot_rt.nanbox.GcHeader.init(.aot_object, @intCast(total_bytes), false).word |
                    (@as(u64, inst.shape_id) << 32);
                try self.asm_buf.movRegImm64(.x17, @bitCast(hdr_word));
                try self.emitGprStrBase(.x17, dst, 0);
                try self.asm_buf.movRegImm64(.x17, 0);
                var zoff: usize = 8;
                while (zoff < total_bytes) : (zoff += 8) {
                    try self.emitGprStrBase(.x17, dst, @intCast(zoff));
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_aot_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(.x0, slots);
                try self.asm_buf.movRegImm64(.x1, inst.shape_id);
                try self.emitCallSymbol("__home_rt_obj_alloc_shaped");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .load_field => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                if (inst.ty == .f64_t) {
                    const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                    try self.emitFpLdrBase(dst_d, ra, off);
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                } else {
                    const dst = destReg(plan, inst.id, .x16);
                    try self.emitGprLdrBase(dst, ra, off);
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .store_field => {
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                if (f.insts.items[inst.b].ty == .f64_t) {
                    const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                    try self.emitFpStrBase(db, ra, off);
                } else if (plan.locs[inst.b] == .inline_const and plan.locs[inst.b].inline_const == 0 and off >= 0 and off <= 32760 and (off & 7) == 0) {
                    // Single-instruction `STR XZR, [ra, #off]` (saves `movz x17, #0` + scratch reg!)
                    const imm12: u32 = @intCast(@as(u32, @intCast(off)) >> 3);
                    try self.emitRaw32(0xF900001F | (imm12 << 10) | (@as(u32, @intFromEnum(ra)) << 5));
                } else {
                    const rb = try self.loadValToReg(plan, inst.b, .x17);
                    try self.emitGprStrBase(rb, ra, off);
                }
            },
            .alloc_packed_array => {
                try self.asm_buf.movRegImm64(.x0, if (inst.imm_i64 > 0) inst.imm_i64 else 8);
                try self.emitCallSymbol("__home_rt_packed_arr_new");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .alloc_packed_array_sized => {
                const rn = try self.loadValToReg(plan, inst.a, .x0);
                if (rn != .x0) try self.asm_buf.movRegReg(.x0, rn);
                try self.emitCallSymbol("__home_rt_packed_arr_new_sized");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .packed_array_fill => {
                // Inline 128-bit NEON SIMD `packed_array_fill(arr, val)` -> zero runtime call overhead!
                const arr_r = try self.loadValToReg(plan, inst.a, .x8);
                const val_r = try self.loadValToReg(plan, inst.b, .x17);
                // dup v0.2d, val_r (broadcast 64-bit fill pattern to both lanes of q0 before overwriting x17!)
                try self.emitRaw32(0x4E080C00 | (@as(u32, @intFromEnum(val_r)) << 5) | 0);
                // Guard null arr / null data / len == 0:
                const br_null_arr = self.asm_buf.getPosition();
                try self.emitRaw32(0xB4000000 | @as(u32, @intFromEnum(arr_r))); // cbz arr_r, done
                try self.asm_buf.ldrRegMem(.x16, arr_r, 0); // x16 = data
                const br_null_data = self.asm_buf.getPosition();
                try self.emitRaw32(0xB4000010); // cbz x16, done
                try self.asm_buf.ldrRegMem(.x17, arr_r, 8); // x17 = len
                // 4-element (32-byte/iter) NEON fill loop while x17 >= 4:
                const fill4_head = self.asm_buf.getPosition();
                try self.asm_buf.cmpRegImm(.x17, 4);
                const br_to_tail = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.lt, 0);
                try self.emitRaw32(0xAC810200); // stp q0, q0, [x16], #32
                try self.asm_buf.subRegImm(.x17, .x17, 4);
                const br_fill4_back = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                try self.asm_buf.patchB(br_fill4_back, fill4_head);
                // Scalar tail (0..3 elements):
                try self.asm_buf.patchBcond(br_to_tail, .lt, self.asm_buf.getPosition());
                const tail_head = self.asm_buf.getPosition();
                const br_tail_done = self.asm_buf.getPosition();
                try self.emitRaw32(0xB4000011); // cbz x17, done
                try self.emitRaw32(0xFC008600); // str d0, [x16], #8
                try self.asm_buf.subRegImm(.x17, .x17, 1);
                const br_tail_back = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                try self.asm_buf.patchB(br_tail_back, tail_head);

                const done_pos = self.asm_buf.getPosition();
                inline for (.{
                    .{ br_null_arr, @as(u32, @intFromEnum(arr_r)) },
                    .{ br_null_data, @as(u32, 16) },
                    .{ br_tail_done, @as(u32, 17) },
                }) |patch| {
                    const dw: i32 = @intCast(@divExact(@as(i64, @intCast(done_pos)) - @as(i64, @intCast(patch[0])), 4));
                    std.mem.writeInt(u32, self.asm_buf.code.items[patch[0]..][0..4], 0xB4000000 | ((@as(u32, @bitCast(dw)) & 0x7FFFF) << 5) | patch[1], .little);
                }
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, arr_r);
            },
            .packed_array_index_of, .packed_array_join => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                try self.asm_buf.movRegImm64(.x2, inst.imm_i64);
                try self.emitCallSymbol(if (inst.op == .packed_array_index_of) "__home_rt_packed_arr_index_of" else "__home_rt_packed_arr_join");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .packed_array_reverse => {
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol("__home_rt_packed_arr_reverse");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .packed_array_slice => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                const rc = try self.loadValToReg(plan, inst.c, .x8);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                if (rc != .x2) try self.asm_buf.movRegReg(.x2, rc);
                try self.emitCallSymbol("__home_rt_packed_arr_slice");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .packed_array_pop => {
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol("__home_rt_packed_arr_pop");
                if (plan.locs[inst.id] != .none) {
                    if (inst.ty == .f64_t) {
                        const d = destFpReg(plan, inst.id, FP_TMP_A);
                        try self.emitFmovGprToFp(d, .x0);
                        try self.storeFpRegToVal(plan, inst.id, d);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .x0);
                    }
                }
            },
            .packed_array_push => {
                // Inline fast path: zero function call overhead when `len < cap` (99.999% of pushes!)
                // Uses single `LDP x16, x17, [ra, #8]` for `(len, cap)` and zero-reg `STR XZR` when pushing `0`!
                const is_zero_val = inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const and plan.locs[inst.b].inline_const == 0;
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                const rb: arm64.Assembler.Register = if (is_zero_val) .x1 else try self.loadValToReg(plan, inst.b, .x1);
                try self.emitRaw32(0xA940C410 | (@as(u32, @intFromEnum(ra)) << 5)); // ldp x16, x17, [ra, #8] (len, cap)
                try self.asm_buf.cmpRegReg(.x16, .x17);
                const br_slow = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.hs, 0);
                try self.asm_buf.ldrRegMem(.x8, ra, 0); // data ptr
                if (is_zero_val) {
                    try self.emitRaw32(0xF830791F); // str xzr, [x8, x16, lsl #3]
                } else {
                    try self.emitRaw32(0xF8307900 | @as(u32, @intFromEnum(rb))); // str rb, [x8, x16, lsl #3]
                }
                try self.asm_buf.addRegImm(.x16, .x16, 1);
                try self.asm_buf.strRegMem(.x16, ra, 8);
                const br_done = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                // Slow growth path (calls C runtime only ~18 times per 2M pushes!)
                const slow_pos = self.asm_buf.getPosition();
                try self.asm_buf.patchBcond(br_slow, .hs, slow_pos);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (is_zero_val) {
                    try self.asm_buf.movRegImm64(.x1, 0);
                } else if (rb != .x1) {
                    try self.asm_buf.movRegReg(.x1, rb);
                }
                try self.emitCallSymbol("__home_rt_packed_arr_push");
                try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
            },
            .array_len => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                // `PackedArray.len` lives at byte offset +8!
                try self.asm_buf.ldrRegMem(dst, ra, 8);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .str_len => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol("__home_rt_str_len");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .get_packed_elem => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                // Constant-index fast path (`0 <= idx <= 4095`): immediate-offset `ldr` + `cmp len, #idx` (saves `mov ri, #idx` and an index register!).
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) {
                    const idx_i = plan.locs[inst.b].inline_const;
                    if (idx_i >= 0 and idx_i <= 4095) {
                        const imm12: u32 = @intCast(idx_i);
                        const byte_off: i32 = @intCast(idx_i * 8);
                        if (inst.shape_id == 1) {
                            try self.asm_buf.ldrRegMem(.x17, ra, 0);
                            if (inst.ty == .f64_t) {
                                const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                                try self.emitRaw32(0xFD400000 | (imm12 << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | @as(u32, dst_d));
                                try self.storeFpRegToVal(plan, inst.id, dst_d);
                            } else {
                                const dst = destReg(plan, inst.id, .x16);
                                try self.asm_buf.ldrRegMem(dst, .x17, byte_off);
                                try self.storeRegToVal(plan, inst.id, dst);
                            }
                            return;
                        }
                        // Load both `data` (x16) and `len` (x17) in a single `LDP x16, x17, [ra, #0]`!
                        try self.emitRaw32(0xA9404410 | (@as(u32, @intFromEnum(ra)) << 5));
                        if (idx_i == 0) {
                            // Single-instruction `cbz x17, +3` (`len == 0` -> oob zero, eliminates `cmp x17, #0`!)
                            try self.emitRaw32(0xB4000071);
                        } else {
                            try self.asm_buf.cmpRegImm(.x17, @intCast(idx_i));
                            try self.emitRaw32(0x54000069); // b.ls +3 (len <= idx -> oob zero)
                        }
                        if (inst.ty == .f64_t) {
                            const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                            try self.emitRaw32(0xFD400000 | (imm12 << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, dst_d));
                            try self.emitRaw32(0x14000002); // b +2 (skip 1-insn oob `fmov dst_d, xzr`)
                            try self.emitRaw32(0x9E6703E0 | @as(u32, dst_d)); // fmov dst_d, xzr
                            try self.storeFpRegToVal(plan, inst.id, dst_d);
                        } else {
                            const dst = destReg(plan, inst.id, .x16);
                            try self.asm_buf.ldrRegMem(dst, .x16, byte_off);
                            try self.emitRaw32(0x14000002); // b +2 (skip 1 oob insn)
                            try self.asm_buf.movRegImm64(dst, 0);
                            try self.storeRegToVal(plan, inst.id, dst);
                        }
                        return;
                    }
                }
                const ri = try self.loadValToReg(plan, inst.b, .x8);
                if (inst.shape_id == 1) {
                    // Bounds-check eliminated by counted-loop BCE (`0 <= ri < arr.len` proven): 2 insns, 0 branches!
                    try self.asm_buf.ldrRegMem(.x17, ra, 0);
                    if (inst.ty == .f64_t) {
                        const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                        try self.emitRaw32(0xFC607800 | (@as(u32, @intFromEnum(ri)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | @as(u32, dst_d));
                        try self.storeFpRegToVal(plan, inst.id, dst_d);
                    } else {
                        const dst = destReg(plan, inst.id, .x16);
                        try self.emitRaw32(0xF8607800 | (@as(u32, @intFromEnum(ri)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | @as(u32, @intFromEnum(dst)));
                        try self.storeRegToVal(plan, inst.id, dst);
                    }
                    return;
                }
                // Inline bounds-checked load (ZERO call overhead, single `LDP` for data+len!):
                //   ldp x16, x17, [ra, #0]   ; x16 = data, x17 = len
                //   cmp ri, x17
                //   b.hs +3 (oob -> 0)
                //   ldr dst, [x16, ri, lsl #3]
                //   b +2 (done)
                // oob: mov dst, #0  (or `fmov dst_d, xzr`)
                try self.emitRaw32(0xA9404410 | (@as(u32, @intFromEnum(ra)) << 5));
                try self.asm_buf.cmpRegReg(ri, .x17);
                try self.emitRaw32(0x54000062); // b.hs +3 instructions (+12 bytes -> oob zero)
                if (inst.ty == .f64_t) {
                    const dst_d = destFpReg(plan, inst.id, FP_TMP_A);
                    try self.emitRaw32(0xFC607800 | (@as(u32, @intFromEnum(ri)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, dst_d));
                    try self.emitRaw32(0x14000002); // b +2 (skip 1-insn oob `fmov dst_d, xzr`)
                    try self.emitRaw32(0x9E6703E0 | @as(u32, dst_d)); // fmov dst_d, xzr
                    try self.storeFpRegToVal(plan, inst.id, dst_d);
                } else {
                    const dst = destReg(plan, inst.id, .x16);
                    try self.emitRaw32(0xF8607800 | (@as(u32, @intFromEnum(ri)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, @intFromEnum(dst)));
                    try self.emitRaw32(0x14000002); // b +2 (skip 1 oob insn)
                    try self.asm_buf.movRegImm64(dst, 0);
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .set_packed_elem => {
                const is_zero_val = inst.c != ir.NONE_VAL and plan.locs[inst.c] == .inline_const and plan.locs[inst.c].inline_const == 0;
                // Constant-index fast path (`0 <= idx <= 4095`): immediate-offset `str` (or zero-reg `STR XZR`) + `cmp len, #idx`!
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) {
                    const idx_i = plan.locs[inst.b].inline_const;
                    if (idx_i >= 0 and idx_i <= 4095) {
                        const byte_off: i32 = @intCast(idx_i * 8);
                        if (inst.shape_id == 1) {
                            const ra = try self.loadValToReg(plan, inst.a, .x16);
                            try self.asm_buf.ldrRegMem(.x17, ra, 0);
                            if (is_zero_val) {
                                // `STR XZR, [x17, #idx*8]` — zero constant materialization!
                                try self.emitRaw32(0xF900001F | (@as(u32, @intCast(idx_i)) << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5));
                            } else {
                                const rc = try self.loadValToReg(plan, inst.c, .x8);
                                try self.asm_buf.strRegMem(rc, .x17, byte_off);
                            }
                            return;
                        }
                        const ra = try self.loadValToReg(plan, inst.a, .x0);
                        const rc: arm64.Assembler.Register = if (is_zero_val) .x2 else try self.loadValToReg(plan, inst.c, .x2);
                        try self.asm_buf.ldrRegMem(.x17, ra, 8); // len
                        const br_slow = if (idx_i == 0) blk_cbz: {
                            // Single-instruction `cbz x17, slow` (`len == 0` -> slow path, eliminates `cmp x17, #0`!)
                            const pos = self.asm_buf.getPosition();
                            try self.emitRaw32(0xB4000011);
                            break :blk_cbz pos;
                        } else blk_cmp: {
                            try self.asm_buf.cmpRegImm(.x17, @intCast(idx_i));
                            const pos = self.asm_buf.getPosition();
                            try self.asm_buf.bcond(.ls, 0);
                            break :blk_cmp pos;
                        };
                        try self.asm_buf.ldrRegMem(.x8, ra, 0); // data
                        if (is_zero_val) {
                            try self.emitRaw32(0xF900001F | (@as(u32, @intCast(idx_i)) << 10) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x8)) << 5));
                        } else {
                            try self.asm_buf.strRegMem(rc, .x8, byte_off);
                        }
                        const br_done = self.asm_buf.getPosition();
                        try self.asm_buf.b(0);
                        const slow_pos = self.asm_buf.getPosition();
                        if (idx_i == 0) {
                            const imm19: u32 = @intCast((slow_pos - br_slow) >> 2);
                            std.mem.writeInt(u32, self.asm_buf.code.items[br_slow..][0..4], 0xB4000011 | ((imm19 & 0x7FFFF) << 5), .little);
                        } else {
                            try self.asm_buf.patchBcond(br_slow, .ls, slow_pos);
                        }
                        try self.asm_buf.movRegReg(.x16, ra);
                        if (is_zero_val) {
                            try self.asm_buf.movRegImm64(.x2, 0);
                        } else if (rc != .x2) {
                            try self.asm_buf.movRegReg(.x2, rc);
                        }
                        try self.asm_buf.movRegReg(.x0, .x16);
                        try self.asm_buf.movRegImm64(.x1, idx_i);
                        try self.emitCallSymbol("__home_rt_packed_arr_set");
                        try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
                        return;
                    }
                }
                if (inst.shape_id == 1) {
                    // Bounds-check eliminated by counted-loop BCE (`0 <= rb < arr.len` proven): 2 insns, 0 branches, 0 calls!
                    // `x16`, `x17`, `x8` are scratch temps never assigned by regalloc, so `ldr x16, [ra, #0]` never clobbers `rb` or `rc`.
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    const rb = try self.loadValToReg(plan, inst.b, .x17);
                    try self.asm_buf.ldrRegMem(.x16, ra, 0);
                    if (is_zero_val) {
                        // `STR XZR, [x16, rb, LSL #3]` — zero constant materialization!
                        try self.emitRaw32(0xF820781F | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5));
                    } else {
                        const rc = try self.loadValToReg(plan, inst.c, .x8);
                        try self.emitRaw32(0xF8207800 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x16)) << 5) | @as(u32, @intFromEnum(rc)));
                    }
                    return;
                }
                // Inline fast path when `idx < len` (zero call overhead!)
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                const rb = try self.loadValToReg(plan, inst.b, .x1);
                const rc: arm64.Assembler.Register = if (is_zero_val) .x2 else try self.loadValToReg(plan, inst.c, .x2);
                try self.asm_buf.ldrRegMem(.x17, ra, 8); // len
                try self.asm_buf.cmpRegReg(rb, .x17);
                const br_slow = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.hs, 0);
                try self.asm_buf.ldrRegMem(.x8, ra, 0); // data
                if (is_zero_val) {
                    try self.emitRaw32(0xF820781F | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x8)) << 5));
                } else {
                    try self.emitRaw32(0xF8207800 | (@as(u32, @intFromEnum(rb)) << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x8)) << 5) | @as(u32, @intFromEnum(rc)));
                }
                const br_done = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                const slow_pos = self.asm_buf.getPosition();
                try self.asm_buf.patchBcond(br_slow, .hs, slow_pos);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                if (is_zero_val) {
                    try self.asm_buf.movRegImm64(.x2, 0);
                } else if (rc != .x2) {
                    try self.asm_buf.movRegReg(.x2, rc);
                }
                try self.emitCallSymbol("__home_rt_packed_arr_set");
                try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
            },
            .packed_array_sum_i64, .packed_array_sum_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const is_fp = (inst.op == .packed_array_sum_f64);
                const arr_r = try self.loadValToReg(plan, inst.a, .x8);
                // Inline 8-element (64-byte/iter) 4-accumulator 128-bit ARM64 NEON SIMD loop!
                // Saturates all 4 Apple Silicon NEON pipes (`v2, v3, v4, v5`).
                try self.emitRaw32(0xA9404410 | (@as(u32, @intFromEnum(arr_r)) << 5)); // ldp x16, x17, [arr_r, #0] (data, len)
                try self.emitRaw32(0x6E221C42); // eor v2.16b, v2, v2
                try self.emitRaw32(0x6E231C63); // eor v3.16b, v3, v3
                try self.emitRaw32(0x6E241C84); // eor v4.16b, v4, v4
                try self.emitRaw32(0x6E251CA5); // eor v5.16b, v5, v5

                // Main 8-wide (64-byte/iter) SIMD loop while x17 >= 8:
                const simd8_head = self.asm_buf.getPosition();
                try self.asm_buf.cmpRegImm(.x17, 8);
                const br_to_simd4 = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.lt, 0);
                try self.emitRaw32(0xACC10600); // ldp q0, q1, [x16], #32
                try self.emitRaw32(0xACC11E06); // ldp q6, q7, [x16], #32
                if (is_fp) {
                    try self.emitRaw32(0x4E60D442); // fadd v2.2d, v2, v0
                    try self.emitRaw32(0x4E61D463); // fadd v3.2d, v3, v1
                    try self.emitRaw32(0x4E66D484); // fadd v4.2d, v4, v6
                    try self.emitRaw32(0x4E67D4A5); // fadd v5.2d, v5, v7
                } else {
                    try self.emitRaw32(0x4EE08442); // add v2.2d, v2, v0
                    try self.emitRaw32(0x4EE18463); // add v3.2d, v3, v1
                    try self.emitRaw32(0x4EE68484); // add v4.2d, v4, v6
                    try self.emitRaw32(0x4EE784A5); // add v5.2d, v5, v7
                }
                try self.asm_buf.subRegImm(.x17, .x17, 8);
                const br_simd8_back = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                try self.asm_buf.patchB(br_simd8_back, simd8_head);

                // Combine v4 -> v2 and v5 -> v3, then handle 4-wide tail:
                try self.asm_buf.patchBcond(br_to_simd4, .lt, self.asm_buf.getPosition());
                if (is_fp) {
                    try self.emitRaw32(0x4E64D442); // fadd v2.2d, v2, v4
                    try self.emitRaw32(0x4E65D463); // fadd v3.2d, v3, v5
                } else {
                    try self.emitRaw32(0x4EE48442); // add v2.2d, v2, v4
                    try self.emitRaw32(0x4EE58463); // add v3.2d, v3, v5
                }

                // 4-wide cleanup if x17 >= 4:
                try self.asm_buf.cmpRegImm(.x17, 4);
                const br_to_tail = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.lt, 0);
                try self.emitRaw32(0xACC10600); // ldp q0, q1, [x16], #32
                if (is_fp) {
                    try self.emitRaw32(0x4E60D442);
                    try self.emitRaw32(0x4E61D463);
                } else {
                    try self.emitRaw32(0x4EE08442);
                    try self.emitRaw32(0x4EE18463);
                }
                try self.asm_buf.subRegImm(.x17, .x17, 4);

                // Horizontal reduce v2 + v3 -> scalar accumulator!
                try self.asm_buf.patchBcond(br_to_tail, .lt, self.asm_buf.getPosition());
                if (is_fp) {
                    try self.emitRaw32(0x4E63D442); // fadd v2.2d, v2, v3
                    try self.emitRaw32(0x7E70D842); // faddp d2, v2.2d
                } else {
                    try self.emitRaw32(0x4EE38442); // add v2.2d, v2, v3
                    try self.emitRaw32(0x5EF1B842); // addp d2, v2.2d
                    try self.emitFmovFpToGpr(.x8, 2);
                }

                // Scalar tail for remaining 0..3 elements:
                const sc_head = self.asm_buf.getPosition();
                const br_done = self.asm_buf.getPosition();
                try self.emitRaw32(0xB4000011); // cbz x17, done (patched below)
                if (is_fp) {
                    try self.emitRaw32(0xFC408600); // ldr d0, [x16], #8
                    try self.emitRaw32(0x1E602842); // fadd d2, d2, d0
                } else {
                    try self.emitRaw32(0xF8408600); // ldr x0, [x16], #8 (1-insn post-index!)
                    try self.asm_buf.addRegReg(.x8, .x8, .x0);
                }
                try self.asm_buf.subRegImm(.x17, .x17, 1);
                const br_sc_back = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                try self.asm_buf.patchB(br_sc_back, sc_head);

                const done_pos = self.asm_buf.getPosition();
                const cbz_delta: i32 = @intCast(@divExact(@as(i64, @intCast(done_pos)) - @as(i64, @intCast(br_done)), 4));
                const cbz_enc: u32 = 0xB4000000 | ((@as(u32, @bitCast(cbz_delta)) & 0x7FFFF) << 5) | 17;
                std.mem.writeInt(u32, self.asm_buf.code.items[br_done..][0..4], cbz_enc, .little);

                if (is_fp) {
                    try self.storeFpRegToVal(plan, inst.id, 2);
                } else {
                    try self.storeRegToVal(plan, inst.id, .x8);
                }
            },
            .str_concat => {
                const aty = f.insts.items[inst.a].ty;
                const bty = f.insts.items[inst.b].ty;
                // Zero-extra-mov fast path when both operands are already strings (parallel-move safe if `rb == .x0`)!
                if (aty == .js_string_t and bty == .js_string_t) {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    const rb = try self.loadValToReg(plan, inst.b, .x17);
                    if (rb == .x0 and ra != .x0) {
                        try self.asm_buf.movRegReg(.x1, .x0);
                        try self.asm_buf.movRegReg(.x0, ra);
                    } else if (ra == .x1 and rb == .x0) {
                        try self.asm_buf.movRegReg(.x16, .x1);
                        try self.asm_buf.movRegReg(.x1, .x0);
                        try self.asm_buf.movRegReg(.x0, .x16);
                    } else {
                        if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                        if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                    }
                    try self.emitCallSymbol("__home_rt_str_concat_simple");
                    try self.storeRegToVal(plan, inst.id, .x0);
                    return;
                }
                // Load BOTH raw operands BEFORE any call or SP adjustment so spilled operands
                // read unshifted [sp, #off] and caller-saved regs are never clobbered mid-op!
                if (aty == .f64_t) {
                    const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                    try self.emitFmovFpToGpr(.x16, da);
                } else {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    if (ra != .x16) try self.asm_buf.movRegReg(.x16, ra);
                }
                if (bty == .f64_t) {
                    const db = try self.loadValToFpReg(plan, inst.b, FP_TMP_B);
                    try self.emitFmovFpToGpr(.x17, db);
                } else {
                    const rb = try self.loadValToReg(plan, inst.b, .x17);
                    if (rb != .x17) try self.asm_buf.movRegReg(.x17, rb);
                }

                // Convert a -> x0 (preserving b in [sp] if a calls a helper)
                if (aty != .js_string_t) {
                    try self.asm_buf.stpPreIndex(.x17, .x17, .sp, -16);
                    if (aty == .f64_t) {
                        try self.emitFmovGprToFp(0, .x16);
                        try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else if (aty == .bool_t) {
                        try self.asm_buf.movRegReg(.x0, .x16);
                        try self.emitCallSymbol("__home_rt_bool_to_str");
                    } else {
                        try self.asm_buf.movRegReg(.x0, .x16);
                        try self.emitCallSymbol("__home_rt_i64_to_str");
                    }
                    try self.asm_buf.ldpPostIndex(.x17, .x16, .sp, 16);
                } else {
                    try self.asm_buf.movRegReg(.x0, .x16);
                }

                // Convert b -> x1 (preserving str(a) in [sp] if b calls a helper)
                if (bty != .js_string_t) {
                    try self.asm_buf.stpPreIndex(.x0, .x0, .sp, -16);
                    if (bty == .f64_t) {
                        try self.emitFmovGprToFp(0, .x17);
                        try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else if (bty == .bool_t) {
                        try self.asm_buf.movRegReg(.x0, .x17);
                        try self.emitCallSymbol("__home_rt_bool_to_str");
                    } else {
                        try self.asm_buf.movRegReg(.x0, .x17);
                        try self.emitCallSymbol("__home_rt_i64_to_str");
                    }
                    try self.asm_buf.movRegReg(.x1, .x0);
                    try self.asm_buf.ldpPostIndex(.x0, .x16, .sp, 16);
                } else {
                    try self.asm_buf.movRegReg(.x1, .x17);
                }

                try self.emitCallSymbol("__home_rt_str_concat_simple");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .str_eq => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                try self.emitCallSymbol("__home_rt_str_eq");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .str_char_code_at, .str_index_of, .str_ends_with, .str_repeat => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                const sym = switch (inst.op) {
                    .str_char_code_at => "__home_rt_str_char_code_at",
                    .str_index_of => "__home_rt_str_index_of",
                    .str_ends_with => "__home_rt_str_ends_with",
                    else => "__home_rt_str_repeat",
                };
                try self.emitCallSymbol(sym);
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .str_trim, .str_to_upper, .str_to_lower => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                const sym = switch (inst.op) {
                    .str_trim => "__home_rt_str_trim",
                    .str_to_upper => "__home_rt_str_to_upper",
                    else => "__home_rt_str_to_lower",
                };
                try self.emitCallSymbol(sym);
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .str_slice, .str_substring => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                const rc = try self.loadValToReg(plan, inst.c, .x8);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                if (rb != .x1) try self.asm_buf.movRegReg(.x1, rb);
                if (rc != .x2) try self.asm_buf.movRegReg(.x2, rc);
                try self.emitCallSymbol(if (inst.op == .str_substring) "__home_rt_str_substring" else "__home_rt_str_slice");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .str_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol("__home_rt_str_to_f64");
                try self.storeFpRegToVal(plan, inst.id, 0);
            },
            .i64_to_str, .bool_to_str => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol(if (inst.op == .bool_to_str) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .f64_to_str => {
                if (plan.locs[inst.id] == .none) return;
                const da = try self.loadValToFpReg(plan, inst.a, 0);
                try self.emitFmovFpToFp(0, da);
                try self.emitCallSymbol("__home_rt_f64_to_str");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .call_closure => {
                // Spill overflow args (>8 GPR / >8 FP) to `[sp + k*8]`, load register args into x0..x7/d0..d7,
                // THEN load fn_ptr -> x17 and env_ptr -> x15 from SimpleClosure { fn_ptr, env_ptr }!
                try self.emitCallArgsArm64(f, plan, f.argSlice(inst));
                const clo_r = try self.loadValToReg(plan, inst.a, .x16);
                try self.asm_buf.ldrRegMem(.x17, clo_r, 0); // SimpleClosure.fn_ptr at +0
                try self.asm_buf.ldrRegMem(.x15, clo_r, 8); // SimpleClosure.env_ptr at +8 (passed in hidden reg x15)
                try self.emitRaw32(0xD63F0220); // blr x17
                try self.stackmaps.append(self.allocator, .{
                    .return_pc = @intCast(self.asm_buf.getPosition()),
                    .frame_size = plan.total_frame_bytes,
                    .reg_bitmap = plan.gc_reg_bitmap,
                    .stack_slot_bitmap = plan.gc_slot_bitmap,
                });
                if (inst.ty != .void_t) {
                    if (inst.ty == .f64_t) {
                        try self.storeFpRegToVal(plan, inst.id, 0);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .x0);
                    }
                }
                if (inst.catch_block) |cb| {
                    try self.emitCallSymbol("__home_rt_has_exc_simple");
                    const bpos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = bpos, .target_bb = cb, .kind = .cbnz, .reg = .x0 });
                    try self.emitRaw32(0xB5000000);
                }
            },
            .load_closure_env => {
                if (plan.locs[inst.id] == .none) return;
                try self.storeRegToVal(plan, inst.id, .x15);
            },
            .load_closure_fn => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const dst = destReg(plan, inst.id, .x16);
                try self.asm_buf.ldrRegMem(dst, ra, 0); // SimpleClosure.fn_ptr at +0
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .typeof_val => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.imm_i64 == 0 and inst.a != ir.NONE_VAL) {
                    const ra = try self.loadValToReg(plan, inst.a, .x0);
                    if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                    try self.emitCallSymbol("__home_rt_typeof_nanbox");
                } else {
                    try self.asm_buf.movRegImm64(.x0, inst.imm_i64);
                    try self.emitCallSymbol("__home_rt_typeof_simple");
                }
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .alloc_closure => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.symbol) |sym| {
                    const adr_pos = self.asm_buf.getPosition();
                    const sym_dup = try self.allocator.dupe(u8, sym);
                    errdefer self.allocator.free(sym_dup);
                    try self.pending_adrs.append(self.allocator, .{
                        .pos = adr_pos,
                        .reg = .x0,
                        .kind = .local_fn,
                        .symbol = sym_dup,
                    });
                    try self.emitRaw32(0x10000000);
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                }
                if (inst.a != ir.NONE_VAL) {
                    const env_r = try self.loadValToReg(plan, inst.a, .x1);
                    if (env_r != .x1) try self.asm_buf.movRegReg(.x1, env_r);
                } else {
                    try self.asm_buf.movRegImm64(.x1, 0);
                }
                try self.emitCallSymbol("__home_rt_closure_new_simple");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .throw_exc => {
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.emitCallSymbol("__home_rt_throw_simple");
                if (inst.catch_block) |cb| {
                    const pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = pos, .target_bb = cb, .kind = .uncond });
                    try self.asm_buf.b(0);
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                    try self.emitEpilogue(plan);
                }
            },
            .catch_exc => {
                try self.emitCallSymbol("__home_rt_take_exc_simple");
                try self.storeRegToVal(plan, inst.id, .x0);
            },
            .print_i64, .print_f64, .print_str, .print_val, .print_i64_raw, .print_f64_raw, .print_str_raw, .print_val_raw => {
                if (inst.op == .print_f64 or inst.op == .print_f64_raw) {
                    const da = try self.loadValToFpReg(plan, inst.a, 0);
                    try self.emitFmovFpToFp(0, da);
                } else {
                    const ra = try self.loadValToReg(plan, inst.a, .x0);
                    if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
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
                try self.emitCallSymbol(sym);
            },
            .print_space => try self.emitCallSymbol("__home_rt_console_write_space"),
            .print_nl => try self.emitCallSymbol("__home_rt_console_write_nl"),
            .call_static => {
                try self.emitCallArgsArm64(f, plan, f.argSlice(inst));
                // Tail-Call Optimization: restore frame and jump directly with `b target` (0 stack growth)!
                if (plan.tail_call[inst.id]) {
                    try self.emitEpilogueNoRet(plan);
                    try self.emitTailCallSymbol(inst.symbol orelse "__home_rt_noop");
                    return;
                }
                // Base-case call-site guard peeling: if `x0 < K` returns `x0`, skip `bl` completely!
                if (inst.shape_id > 0) {
                    const guard_op: ir.Opcode = @enumFromInt(@as(u8, @intCast(inst.shape_id - 1)));
                    try self.asm_buf.cmpRegImm(.x0, @intCast(inst.imm_i64));
                    try self.emitRaw32(0x54000040 | condBits(cmpCond(guard_op))); // b.<cond> +2 insns (skip BL!)
                }
                try self.emitCallSymbol(inst.symbol orelse "__home_rt_noop");
                if (inst.ty != .void_t) {
                    if (inst.ty == .f64_t) {
                        try self.storeFpRegToVal(plan, inst.id, 0);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .x0);
                    }
                }
                if (inst.catch_block) |cb| {
                    try self.emitCallSymbol("__home_rt_has_exc_simple");
                    const bpos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = bpos, .target_bb = cb, .kind = .cbnz, .reg = .x0 });
                    try self.emitRaw32(0xB5000000); // cbnz x0, catch_block
                }
            },
            .br => {
                if (next_bid != null and next_bid.? == inst.target_block) return;
                const pos = self.asm_buf.getPosition();
                try branches.append(self.allocator, .{ .pos = pos, .target_bb = inst.target_block, .kind = .uncond });
                try self.asm_buf.b(0);
            },
            .br_if => {
                // Fused integer `cmp_eq/ne(x, 0)` -> `cbz`/`cbnz`, `(x & (1 << k)) == 0` -> `tbz`/`tbnz`,
                // and signed `cmp_lt/ge(x, 0)` -> single-instruction sign-bit `tbnz`/`tbz #63`!
                if (inst.a != ir.NONE_VAL and plan.fused_cbz[inst.a]) {
                    const cmp_i = f.insts.items[inst.a];
                    if (cmp_i.op == .cmp_lt or cmp_i.op == .cmp_ge) {
                        const ra = try self.loadValToReg(plan, cmp_i.a, .x16);
                        // Bit 63 == 0 means x >= 0; bit 63 == 1 means x < 0.
                        const zero_target = if (cmp_i.op == .cmp_ge) inst.target_block else inst.else_block;
                        const nonzero_target = if (cmp_i.op == .cmp_ge) inst.else_block else inst.target_block;
                        if (next_bid != null and next_bid.? == nonzero_target) {
                            const pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = pos, .target_bb = zero_target, .kind = .tbz, .reg = ra, .bit_pos = 63 });
                            try self.emitRaw32(0xB6F80000);
                        } else if (next_bid != null and next_bid.? == zero_target) {
                            const pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = pos, .target_bb = nonzero_target, .kind = .tbnz, .reg = ra, .bit_pos = 63 });
                            try self.emitRaw32(0xB7F80000);
                        } else {
                            const z_pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = z_pos, .target_bb = zero_target, .kind = .tbz, .reg = ra, .bit_pos = 63 });
                            try self.emitRaw32(0xB6F80000);
                            const nz_pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = nz_pos, .target_bb = nonzero_target, .kind = .uncond });
                            try self.asm_buf.b(0);
                        }
                        return;
                    }
                    const zero_target = if (cmp_i.op == .cmp_eq) inst.target_block else inst.else_block;
                    const nonzero_target = if (cmp_i.op == .cmp_eq) inst.else_block else inst.target_block;
                    if (plan.fused_tbz[cmp_i.a]) {
                        const and_i = f.insts.items[cmp_i.a];
                        const bit_pos: u6 = @intCast(@ctz(@as(u64, @bitCast(f.insts.items[and_i.b].imm_i64))));
                        const ra = try self.loadValToReg(plan, and_i.a, .x16);
                        if (next_bid != null and next_bid.? == nonzero_target) {
                            const pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = pos, .target_bb = zero_target, .kind = .tbz, .reg = ra, .bit_pos = bit_pos });
                            try self.emitRaw32(0x36000000);
                        } else if (next_bid != null and next_bid.? == zero_target) {
                            const pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = pos, .target_bb = nonzero_target, .kind = .tbnz, .reg = ra, .bit_pos = bit_pos });
                            try self.emitRaw32(0x37000000);
                        } else {
                            const z_pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = z_pos, .target_bb = zero_target, .kind = .tbz, .reg = ra, .bit_pos = bit_pos });
                            try self.emitRaw32(0x36000000);
                            const nz_pos = self.asm_buf.getPosition();
                            try branches.append(self.allocator, .{ .pos = nz_pos, .target_bb = nonzero_target, .kind = .uncond });
                            try self.asm_buf.b(0);
                        }
                        return;
                    }
                    const ra = try self.loadValToReg(plan, cmp_i.a, .x16);
                    if (next_bid != null and next_bid.? == nonzero_target) {
                        const pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = pos, .target_bb = zero_target, .kind = .cbz, .reg = ra });
                        try self.emitRaw32(0xB4000000 | @as(u32, @intFromEnum(ra)));
                    } else if (next_bid != null and next_bid.? == zero_target) {
                        const pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = pos, .target_bb = nonzero_target, .kind = .cbnz, .reg = ra });
                        try self.emitRaw32(0xB5000000 | @as(u32, @intFromEnum(ra)));
                    } else {
                        const z_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = z_pos, .target_bb = zero_target, .kind = .cbz, .reg = ra });
                        try self.emitRaw32(0xB4000000 | @as(u32, @intFromEnum(ra)));
                        const nz_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = nz_pos, .target_bb = nonzero_target, .kind = .uncond });
                        try self.asm_buf.b(0);
                    }
                    return;
                }

                // Non-fused boolean/int branch -> single `cbz`/`cbnz` instruction (saves `cmp #0`)!
                if (inst.a != ir.NONE_VAL and !plan.fused_cmp[inst.a]) {
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    if (next_bid != null and next_bid.? == inst.target_block) {
                        const pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = pos, .target_bb = inst.else_block, .kind = .cbz, .reg = ra });
                        try self.emitRaw32(0xB4000000 | @as(u32, @intFromEnum(ra)));
                    } else if (next_bid != null and next_bid.? == inst.else_block) {
                        const pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = pos, .target_bb = inst.target_block, .kind = .cbnz, .reg = ra });
                        try self.emitRaw32(0xB5000000 | @as(u32, @intFromEnum(ra)));
                    } else {
                        const t_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .kind = .cbnz, .reg = ra });
                        try self.emitRaw32(0xB5000000 | @as(u32, @intFromEnum(ra)));
                        const e_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .kind = .uncond });
                        try self.asm_buf.b(0);
                    }
                    return;
                }

                const cond: arm64.Assembler.Cond = cmpCondFor(f, f.insts.items[inst.a]);
                const relax_long = f.insts.items.len > 2048;
                if (next_bid != null and next_bid.? == inst.target_block) {
                    const inv = invertCond(cond);
                    if (relax_long) {
                        // Invert & skip 1 insn (+8B) over unconditional `b target` (±128 MB range).
                        try self.asm_buf.bcond(cond, 8);
                        const e_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .kind = .uncond });
                        try self.asm_buf.b(0);
                    } else {
                        const e_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .kind = .cond, .cond = inv });
                        try self.asm_buf.bcond(inv, 0);
                    }
                } else if (next_bid != null and next_bid.? == inst.else_block) {
                    if (relax_long) {
                        try self.asm_buf.bcond(invertCond(cond), 8);
                        const t_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .kind = .uncond });
                        try self.asm_buf.b(0);
                    } else {
                        const t_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .kind = .cond, .cond = cond });
                        try self.asm_buf.bcond(cond, 0);
                    }
                } else {
                    if (relax_long) {
                        try self.asm_buf.bcond(invertCond(cond), 8);
                        const t_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .kind = .uncond });
                        try self.asm_buf.b(0);
                    } else {
                        const t_pos = self.asm_buf.getPosition();
                        try branches.append(self.allocator, .{ .pos = t_pos, .target_bb = inst.target_block, .kind = .cond, .cond = cond });
                        try self.asm_buf.bcond(cond, 0);
                    }
                    const e_pos = self.asm_buf.getPosition();
                    try branches.append(self.allocator, .{ .pos = e_pos, .target_bb = inst.else_block, .kind = .uncond });
                    try self.asm_buf.b(0);
                }
            },
            .get_prop_ic => {
                const sidx: usize = if (inst.imm_i64 >= 0) @intCast(inst.imm_i64) else 0;
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                const ro = try self.loadValToReg(plan, inst.a, .x0);
                if (ro != .x0) try self.asm_buf.movRegReg(.x0, ro);
                const adr_pos = self.asm_buf.getPosition();
                try self.pending_adrs.append(self.allocator, .{
                    .pos = adr_pos,
                    .reg = .x1,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.emitRaw32(0x10000001); // adr x1, <patched>
                try self.asm_buf.movRegImm64(.x2, slen);
                try self.emitCallSymbol("__home_rt_get_prop_dyn");
                if (inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    try self.storeRegToVal(plan, inst.id, .x0);
                }
            },
            .set_prop_ic => {
                const sidx: usize = if (inst.imm_i64 >= 0) @intCast(inst.imm_i64) else 0;
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                const ro = try self.loadValToReg(plan, inst.a, .x16);
                const rv = try self.loadValToReg(plan, inst.b, .x17);
                if (ro != .x0) try self.asm_buf.movRegReg(.x0, ro);
                if (rv != .x3) try self.asm_buf.movRegReg(.x3, rv);
                const adr_pos = self.asm_buf.getPosition();
                try self.pending_adrs.append(self.allocator, .{
                    .pos = adr_pos,
                    .reg = .x1,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.emitRaw32(0x10000001); // adr x1, <patched>
                try self.asm_buf.movRegImm64(.x2, slen);
                try self.emitCallSymbol("__home_rt_set_prop_dyn");
            },
            .call_rt => {
                try self.emitCallArgsArm64(f, plan, f.argSlice(inst));
                try self.emitCallSymbol(inst.symbol orelse "__home_rt_noop");
                if (inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    if (inst.ty == .f64_t) {
                        try self.storeFpRegToVal(plan, inst.id, 0);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .x0);
                    }
                }
            },
            .coro_suspend => return error.UnloweredCoroutineSuspend,
            .ret => {
                if (plan.tail_ret[inst.id]) return;
                if (inst.a != ir.NONE_VAL) {
                    if (f.insts.items[inst.a].ty == .f64_t) {
                        const da = try self.loadValToFpReg(plan, inst.a, 0);
                        try self.emitFmovFpToFp(0, da);
                    } else {
                        const ra = try self.loadValToReg(plan, inst.a, .x0);
                        if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                    }
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                }
                try self.emitEpilogue(plan);
            },
            .box_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                if (inst.a != ir.NONE_VAL and plan.locs[inst.a] == .inline_const) {
                    const bits: u64 = @bitCast(@as(f64, @floatFromInt(plan.locs[inst.a].inline_const)));
                    try self.asm_buf.movRegImm64(dst, @bitCast(bits));
                } else {
                    // Inline 2-instruction `scvtf d, ra; fmov dst, d` (i64 -> f64 is never NaN, zero C call!)
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    try self.emitRaw32(0x9E620000 | (@as(u32, @intFromEnum(ra)) << 5) | @as(u32, FP_TMP_A));
                    try self.emitFmovFpToGpr(dst, FP_TMP_A);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .box_bool => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                if (inst.a != ir.NONE_VAL and plan.locs[inst.a] == .inline_const) {
                    const b_val = plan.locs[inst.a].inline_const != 0;
                    if (!b_val) {
                        try self.emitRaw32(0xD2FFFF60 | @as(u32, @intFromEnum(dst))); // movz dst, #0xFFFB, lsl #48
                    } else {
                        try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.fromBool(true).bits()));
                    }
                } else {
                    // Branchless 3-instruction `cmp ra, #0; movz dst, #0xFFFB, lsl #48; csinc dst, dst, dst, eq`!
                    const ra = try self.loadValToReg(plan, inst.a, .x16);
                    try self.asm_buf.cmpRegImm(ra, 0);
                    try self.emitRaw32(0xD2FFFF60 | @as(u32, @intFromEnum(dst)));
                    const d_enc = @as(u32, @intFromEnum(dst));
                    try self.emitRaw32(0x9A800400 | (d_enc << 16) | (@as(u32, condBits(.eq)) << 12) | (d_enc << 5) | d_enc);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .box_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Branchless 4-instruction IEEE-754 NaN-canonicalizing box:
                //   fcmp da, da; fmov dst, da; movz x17, #0x7FF8, lsl #48; csel dst, x17, dst, vs
                const dst = destReg(plan, inst.id, .x16);
                const da = try self.loadValToFpReg(plan, inst.a, FP_TMP_A);
                try self.emitRaw32(0x1E602000 | (@as(u32, da) << 16) | (@as(u32, da) << 5)); // fcmp da, da
                try self.emitFmovFpToGpr(dst, da);
                try self.emitRaw32(0xD2EFFF11); // movz x17, #0x7FF8, lsl #48 (CANON_NAN)
                const d_enc = @as(u32, @intFromEnum(dst));
                try self.emitRaw32(0x9A806000 | (d_enc << 16) | (@as(u32, @intFromEnum(arm64.Assembler.Register.x17)) << 5) | d_enc); // csel dst, x17, dst, vs
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_i64 => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for finite numbers with |num| < 2^63 (`exp = (ra >> 52) & 0x7FF < 0x43E`),
                // guaranteeing non-boxed, non-NaN, non-Inf, non-overflowing `fcvtzs` with zero C call!
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                const dst = destReg(plan, inst.id, .x0);
                try self.emitRaw32(0xD374F810 | (@as(u32, @intFromEnum(ra)) << 5)); // ubfx x16, ra, #52, #11
                try self.asm_buf.cmpRegImm(.x16, 0x43E);
                const br_slow = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.hs, 0);
                try self.emitFmovGprToFp(FP_TMP_A, ra);
                try self.emitRaw32(0x9E780000 | (@as(u32, FP_TMP_A) << 5) | @as(u32, @intFromEnum(dst))); // fcvtzs dst, d30
                const br_done = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                const slow_pos = self.asm_buf.getPosition();
                try self.asm_buf.patchBcond(br_slow, .hs, slow_pos);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_i64");
                if (dst != .x0) try self.asm_buf.movRegReg(dst, .x0);
                try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_bool => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for boxed booleans (`(ra ^ FALSE_BITS) <= 1` yields 0/1 directly, zero C call!)
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                const dst = destReg(plan, inst.id, .x0);
                try self.emitRaw32(0xD2FFFF70); // movz x16, #0xFFFB, lsl #48
                try self.emitRaw32(0xCA100010 | (@as(u32, @intFromEnum(ra)) << 5)); // eor x16, ra, x16
                try self.asm_buf.cmpRegImm(.x16, 1);
                const br_slow = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.hi, 0);
                if (dst != .x16) try self.asm_buf.movRegReg(dst, .x16);
                const br_done = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                const slow_pos = self.asm_buf.getPosition();
                try self.asm_buf.patchBcond(br_slow, .hi, slow_pos);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_bool");
                if (dst != .x0) try self.asm_buf.movRegReg(dst, .x0);
                try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for raw IEEE-754 numbers (`(ra >>s 51) != -1`), zero C call!
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                const dst_d = destFpReg(plan, inst.id, 0);
                try self.emitRaw32(0x9373FC10 | (@as(u32, @intFromEnum(ra)) << 5)); // asr x16, ra, #51
                try self.emitRaw32(0xB100061F); // cmn x16, #1
                const br_slow = self.asm_buf.getPosition();
                try self.asm_buf.bcond(.eq, 0);
                try self.emitFmovGprToFp(dst_d, ra);
                const br_done = self.asm_buf.getPosition();
                try self.asm_buf.b(0);
                const slow_pos = self.asm_buf.getPosition();
                try self.asm_buf.patchBcond(br_slow, .eq, slow_pos);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_f64");
                if (dst_d != 0) try self.emitRaw32(0x1E604000 | @as(u32, dst_d)); // fmov dst_d, d0
                try self.asm_buf.patchB(br_done, self.asm_buf.getPosition());
                try self.storeFpRegToVal(plan, inst.id, dst_d);
            },
            .shape_guard => {
                const ra = try self.loadValToReg(plan, inst.a, .x0);
                if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                try self.asm_buf.movRegImm64(.x1, @intCast(inst.shape_id));
                _ = try self.emitCallSymbol("__home_rt_shape_guard");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .alloc_array => {
                try self.asm_buf.movRegImm64(.x0, if (inst.imm_i64 > 0) inst.imm_i64 else 8);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_new");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .array_push => {
                try self.emitCallArgsArm64(f, plan, &.{ inst.a, inst.b });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_push");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .get_elem => {
                try self.emitCallArgsArm64(f, plan, &.{ inst.a, inst.b });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_get");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .set_elem => {
                try self.emitCallArgsArm64(f, plan, &.{ inst.a, inst.b, inst.c });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_set");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .alloc_cell => {
                if (inst.a != ir.NONE_VAL) {
                    const ra = try self.loadValToReg(plan, inst.a, .x0);
                    if (ra != .x0) try self.asm_buf.movRegReg(.x0, ra);
                } else {
                    try self.asm_buf.movRegImm64(.x0, 0);
                }
                _ = try self.emitCallSymbol("__home_rt_cell_new_simple");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .x0);
            },
            .load_cell => {
                if (plan.locs[inst.id] == .none) return;
                const dst = destReg(plan, inst.id, .x16);
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                try self.emitGprLdrBase(dst, ra, 0);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .store_cell => {
                const ra = try self.loadValToReg(plan, inst.a, .x16);
                const rb = try self.loadValToReg(plan, inst.b, .x17);
                try self.emitGprStrBase(rb, ra, 0);
            },
            .gc_safepoint => {
                _ = try self.emitCallSymbol("__home_rt_gc_safepoint");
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

    var f = try ir.FunctionIr.init(testing.allocator, "compute", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = p0, .b = p1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    for ([_]struct { fmt: ObjFormat, path: []const u8 }{
        .{ .fmt = .macho, .path = "/tmp/home_aot_arm64_test.o" },
        .{ .fmt = .elf, .path = "/tmp/home_aot_arm64_test.elf.o" },
        .{ .fmt = .coff, .path = "/tmp/home_aot_arm64_test.obj" },
    }) |case| {
        defer Io.Dir.cwd().deleteFile(io, case.path) catch {};
        var be = Arm64SsaBackend.init(testing.allocator, case.fmt);
        defer be.deinit();
        var res = try be.emitModuleObject(io, &mod, case.path, "compute.ts");
        defer res.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), res.func_count);
        try testing.expect(res.code_bytes >= 16);
    }
}

test "Arm64SsaBackend dual-mul/shift fusion, IEEE-754 NaN fcmp, and msub mod execute accurately on ARM64" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // fn hypotSq(a, b) = (a * a) + (b * b) -> 3*3 + 4*4 = 25
    {
        var f = try ir.FunctionIr.init(testing.allocator, "hypotSq", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const bb0 = try f.addBlock();
        const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const m0 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p0, .b = p0 });
        const m1 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = p1, .b = p1 });
        const s = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = m0, .b = m1 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s });
        try mod.functions.append(testing.allocator, f);
    }

    // fn shiftSum(a, b) = (a << 2) + (b << 3) -> (3<<2) + (5<<3) = 12 + 40 = 52
    {
        var f = try ir.FunctionIr.init(testing.allocator, "shiftSum", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const bb0 = try f.addBlock();
        const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const k2 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
        const k3 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const s0 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = p0, .b = k2 });
        const s1 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = p1, .b = k3 });
        const s = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s0, .b = s1 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s });
        try mod.functions.append(testing.allocator, f);
    }

    // fn nanCheck(a: f64, b: f64) = (a < b ? 1 : 0) + (a <= b ? 2 : 0) -> MUST be 0 when a is NaN!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "nanCheck", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .f64_t, .f64_t });
        const bb0 = try f.addBlock();
        const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 0 });
        const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
        const z = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const c1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const c2 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
        const lt = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = p0, .b = p1 });
        const s1 = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt, .b = c1, .c = z });
        const le = try f.emit(bb0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = p0, .b = p1 });
        const s2 = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = le, .b = c2, .c = z });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = s2 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // fn main(): calls all 3 + msub mod -> returns 0 on full match, non-zero otherwise!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const k3 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const k4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const k5 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const a1 = try f.emitCallArgs(&.{ k3, k4 });
        const r1 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("hypotSq"), .args_start = a1.start, .args_len = a1.len });
        const a2 = try f.emitCallArgs(&.{ k3, k5 });
        const r2 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("shiftSum"), .args_start = a2.start, .args_len = a2.len });
        const nan_v = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = std.math.nan(f64) });
        const one_f = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 1.0 });
        const a3 = try f.emitCallArgs(&.{ nan_v, one_f });
        const r3 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("nanCheck"), .args_start = a3.start, .args_len = a3.len });
        // r1(25) + r2(52) + r3(0) = 77; 77 + (-7) = 70; 70 % 5 = 0!
        const s12 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r1, .b = r2 });
        const s123 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s12, .b = r3 });
        const km7 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
        const shifted = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s123, .b = km7 });
        const k70 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 70 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = shifted, .b = k70 });
        // Also check 23 % 5 == 3 -> (23 % 5) - 3 == 0
        const k23 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 23 });
        const rem = try f.emit(bb0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = k23, .b = k5 });
        const rem_err = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = rem, .b = k3 });
        const total_err = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = diff, .b = rem_err });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = total_err });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_exec_test.o";
    const exe_path = "/tmp/home_aot_arm64_exec_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var res = try be.emitModuleObject(io, &mod, obj_path, "fusion_nan.ts");
    defer res.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}


test "Arm64SsaBackend pow2 signed div/mod, LSL #12 imms, and cbz/cbnz fusion execute accurately on ARM64" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // fn pow2Ops(x: i64): (x/2) + (x%2) + (x/4) + (x%4) + ((x + 8192) - 4096)
    // For x = -5: (-2) + (-1) + (-1) + (-1) + (8187 - 4096 = 4091) = 4086
    // For x = 7:  (3)  + (1)  + (1)  + (3)  + (8199 - 4096 = 4103) = 4111
    {
        var f = try ir.FunctionIr.init(testing.allocator, "pow2Ops", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const bb0 = try f.addBlock();
        const x = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k2 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
        const k4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const k8192 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8192 });
        const k4096 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4096 });
        const d2 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k2 });
        const m2 = try f.emit(bb0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k2 });
        const d4 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k4 });
        const m4 = try f.emit(bb0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k4 });
        const a8 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k8192 });
        const s4 = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = a8, .b = k4096 });
        const t1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = d2, .b = m2 });
        const t2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = d4, .b = m4 });
        const t3 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t1, .b = t2 });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t3, .b = s4 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // fn isZeroCbz(x: i64): if (x == 0) return 11 else return 22 (tests fused cbz!)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "isZeroCbz", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const b1 = try f.addBlock();
        const b2 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const z = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const eq = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = x, .b = z });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = eq, .target_block = b1, .else_block = b2 });
        const k11 = try f.emit(b1, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 11 });
        _ = try f.emit(b1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = k11 });
        const k22 = try f.emit(b2, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 22 });
        _ = try f.emit(b2, .{ .id = 0, .op = .ret, .ty = .void_t, .a = k22 });
        try mod.functions.append(testing.allocator, f);
    }

    // fn main(): pow2Ops(-5) + pow2Ops(7) + isZeroCbz(0) + isZeroCbz(5) - (4086 + 4111 + 11 + 22 = 8230) == 0
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const km5 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -5 });
        const k7 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        const k0 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k5 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const a1 = try f.emitCallArgs(&.{km5});
        const r1 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("pow2Ops"), .args_start = a1.start, .args_len = a1.len });
        const a2 = try f.emitCallArgs(&.{k7});
        const r2 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("pow2Ops"), .args_start = a2.start, .args_len = a2.len });
        const a3 = try f.emitCallArgs(&.{k0});
        const r3 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("isZeroCbz"), .args_start = a3.start, .args_len = a3.len });
        const a4 = try f.emitCallArgs(&.{k5});
        const r4 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("isZeroCbz"), .args_start = a4.start, .args_len = a4.len });
        const s1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r1, .b = r2 });
        const s2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r3, .b = r4 });
        const s3 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = s2 });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8230 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = s3, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_pow2_test.o";
    const exe_path = "/tmp/home_aot_arm64_pow2_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var res = try be.emitModuleObject(io, &mod, obj_path, "pow2.ts");
    defer res.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}


test "ARM64 deferred MADD fusion extends operand liveness and O0 param coalescing preserves value" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return;
    const testing = std.testing;
    const io = testing.io;

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // fn maddLive(base: i64, a: i64, b: i64) -> i64:
    // Exercises:
    // 1. O0-style `alloc_local` (imm_i64=0, NOT skip-zero-init) after `param` (must not clobber `base`)
    // 2. `mul_i64(la, lb)` fused into `add_i64(lacc, prod)` across an intervening `load_local(acc)`
    //    (linear scan must keep `la` and `lb` live through `add_i64` so `lacc` never reuses their register!)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "maddLive", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .i64_t });
        const bb0 = try f.addBlock();
        const p_base = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const p_a = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const p_b = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });
        // Allocate enough spilled locals that the final 3 live in stack slots (mirrors large functions).
        var slots: [12]ir.ValueId = undefined;
        for (0..12) |si| {
            slots[si] = try f.emit(bb0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t, .imm_i64 = 0 });
        }
        _ = try f.emit(bb0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slots[9], .b = p_base });
        _ = try f.emit(bb0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slots[10], .b = p_a });
        _ = try f.emit(bb0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = slots[11], .b = p_b });
        const la = try f.emit(bb0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slots[10] });
        const lb = try f.emit(bb0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slots[11] });
        const prod = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = la, .b = lb });
        const lacc = try f.emit(bb0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = slots[9] });
        const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = lacc, .b = prod });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
        try mod.functions.append(testing.allocator, f);
    }

    // fn main(): maddLive(100, 7, 6) - 142 == 0
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const k100 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100 });
        const k7 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        const k6 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 6 });
        const args = try f.emitCallArgs(&.{ k100, k7, k6 });
        const res = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("maddLive"), .args_start = args.start, .args_len = args.len });
        const k142 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 142 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = k142 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_madd_live_test.o";
    const exe_path = "/tmp/home_aot_arm64_madd_live_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "madd_live.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}


test "ARM64 BIC/ORN/EON, TST, and CSET/CSETM/CSINC/CSINV/CSNEG/CSEL-XZR execute accurately" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return;
    const testing = std.testing;
    const io = testing.io;

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // fn bitAndSelect(a: i64, b: i64) -> i64:
    // Exercises BIC (a & ~b), ORN (a | ~b), EON (a ^ ~b), TST ((a & b) != 0 ? 1 : 0),
    // CSETM (a < b ? -1 : 0), CSNEG (a < b ? 1 : -1), CSINC (a < b ? 1 : a), CSINV (a < b ? a : -1), CSEL XZR (a < b ? 0 : b)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "bitAndSelect", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const bb0 = try f.addBlock();
        const a = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const b = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const k0 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const km1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });

        const nb1 = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = b });
        const bic_v = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = nb1 }); // a & ~b
        const nb2 = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = b });
        const orn_v = try f.emit(bb0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = a, .b = nb2 }); // a | ~b
        const nb3 = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = b });
        const eon_v = try f.emit(bb0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = a, .b = nb3 }); // a ^ ~b

        const mask_and = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = b });
        const tst_ne = try f.emit(bb0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = mask_and, .b = k0 });
        const s_cset = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = tst_ne, .b = k1, .c = k0 });

        const lt1 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const s_csetm = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt1, .b = km1, .c = k0 });

        const lt2 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const s_csneg = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt2, .b = k1, .c = km1 });

        const lt3 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const s_csinc = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt3, .b = k1, .c = a });

        const lt4 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const s_csinv = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt4, .b = a, .c = km1 });

        const lt5 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = a, .b = b });
        const s_xzr = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt5, .b = k0, .c = b });

        const t1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = bic_v, .b = orn_v });
        const t2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t1, .b = eon_v });
        const t3 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t2, .b = s_cset });
        const t4 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t3, .b = s_csetm });
        const t5 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t4, .b = s_csneg });
        const t6 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t5, .b = s_csinc });
        const t7 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t6, .b = s_csinv });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = t7, .b = s_xzr });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // For a=10 (0b1010), b=6 (0b0110):
    // bic = 10 & ~6 = 8; orn = 10 | ~6 = -5; eon = 10 ^ ~6 = -13; (a&b)=2 != 0 -> s_cset=1;
    // a < b is false -> s_csetm=0, s_csneg=-1, s_csinc=10, s_csinv=-1, s_xzr=6 -> sum = 8 - 5 - 13 + 1 + 0 - 1 + 10 - 1 + 6 = 5!
    // For a=4 (0b0100), b=12 (0b1100):
    // bic = 0; orn = -9; eon = -9; (a&b)=4 != 0 -> s_cset=1;
    // a < b is true -> s_csetm=-1, s_csneg=1, s_csinc=1, s_csinv=4, s_xzr=0 -> sum = 0 - 9 - 9 + 1 - 1 + 1 + 1 + 4 + 0 = -12!
    // Total = 5 + (-12) = -7!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const c10 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
        const c6 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 6 });
        const c4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const c12 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 12 });
        const a1 = try f.emitCallArgs(&.{ c10, c6 });
        const r1 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("bitAndSelect"), .args_start = a1.start, .args_len = a1.len });
        const a2 = try f.emitCallArgs(&.{ c4, c12 });
        const r2 = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("bitAndSelect"), .args_start = a2.start, .args_len = a2.len });
        const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r1, .b = r2 });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = sum, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_bic_csel_test.o";
    const exe_path = "/tmp/home_aot_arm64_bic_csel_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "bic_csel.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}



test "Arm64SsaBackend passes >8 stack args accurately and preserves leaf closure env in x15" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return;
    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // 10-GPR-arg function: sum(p0..p9) where p8, p9 are passed on the stack!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "sum10", .i64_t);
        for (0..10) |_| try f.param_types.append(testing.allocator, .i64_t);
        const bb0 = try f.addBlock();
        var acc = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        for (1..10) |i| {
            const pi = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = @intCast(i) });
            acc = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = acc, .b = pi });
        }
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = acc });
        try mod.functions.append(testing.allocator, f);
    }

    // Leaf closure with 8 locals (more than SCRATCH_REGS.len=7!) that reads `load_closure_env` after alloc_locals!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "leafManyLocals", .i64_t);
        const bb0 = try f.addBlock();
        var locals: [8]ir.ValueId = undefined;
        for (0..8) |i| {
            locals[i] = try f.emit(bb0, .{ .id = 0, .op = .alloc_local, .ty = .i64_t });
        }
        const env = try f.emit(bb0, .{ .id = 0, .op = .load_closure_env, .ty = .i64_t });
        var sum = env;
        for (0..8) |i| {
            const ld = try f.emit(bb0, .{ .id = 0, .op = .load_local, .ty = .i64_t, .a = locals[i] });
            sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sum, .b = ld });
        }
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });
        try mod.functions.append(testing.allocator, f);
    }

    // main: calls sum10(1..10) == 55 and checks result == 55!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        var args: [10]ir.ValueId = undefined;
        for (0..10) |i| {
            args[i] = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = @intCast(i + 1) });
        }
        const span = try f.emitCallArgs(&args);
        const res = try f.emit(bb0, .{
            .id = 0,
            .op = .call_static,
            .ty = .i64_t,
            .symbol = try f.internSymbol("sum10"),
            .args_start = span.start,
            .args_len = span.len,
        });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 55 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_p0_test.o";
    const exe_path = "/tmp/home_aot_arm64_p0_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "p0_arm64.ts");
    defer out.deinit(testing.allocator);

    // Also verify leafManyLocals never allocated x15 to any alloc_local!
    const leaf_plan = try be.buildRegPlan(&mod.functions.items[1]);
    var leaf_plan_mut = leaf_plan;
    defer leaf_plan_mut.deinit(testing.allocator);
    for (leaf_plan_mut.locs) |loc| {
        if (loc == .reg) try testing.expect(loc.reg != .x15);
    }

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "ARM64 UBFX, NEG-shifted, CMP-shifted, and FNMUL execute accurately on native hardware" {
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return;
    const testing = std.testing;
    const io = testing.io;

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // fn bitfieldAndFnmul(rgb: i64, x: i64, a: f64, b: f64) -> i64:
    // 1. ((rgb >>> 8) & 0xFF) -> UBFX dst, rgb, #8, #8
    // 2. -(x << 3) -> NEG dst, x, LSL #3
    // 3. (rgb > (x << 4)) ? 1 : 0 -> CMP rgb, x, LSL #4 + CSET
    // 4. trunc(-(a * b)) -> FNMUL d, a, b + FCVTZS
    {
        var f = try ir.FunctionIr.init(testing.allocator, "bitfieldAndFnmul", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .f64_t, .f64_t });
        const bb0 = try f.addBlock();
        const rgb = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const x = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const fa = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
        const fb = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 3 });
        const k8 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
        const kff = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
        const shr8 = try f.emit(bb0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = rgb, .b = k8 });
        const green = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = shr8, .b = kff }); // UBFX!

        const k3 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const sh3 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k3 });
        const neg_sh = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = sh3 }); // NEG LSL #3!

        const k4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const sh4 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k4 });
        const cmp_sh = try f.emit(bb0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = rgb, .b = sh4 }); // CMP LSL #4!
        const k1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const k0 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const flag = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = cmp_sh, .b = k1, .c = k0 });

        const prod = try f.emit(bb0, .{ .id = 0, .op = .mul_f64, .ty = .f64_t, .a = fa, .b = fb });
        const nprod = try f.emit(bb0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = prod }); // FNMUL!
        const nprod_i = try f.emit(bb0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = nprod });

        const s1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = green, .b = neg_sh });
        const s2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = flag });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = nprod_i });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // rgb = 0x12AB34 -> green = 0xAB = 171; x = 5 -> -(5<<3) = -40; rgb > (5<<4=80) -> 1; -(3.5 * 4.0) = -14
    // total = 171 - 40 + 1 - 14 = 118!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const c_rgb = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x12AB34 });
        const c_x = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const c_fa = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 3.5 });
        const c_fb = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 4.0 });
        const args = try f.emitCallArgs(&.{ c_rgb, c_x, c_fa, c_fb });
        const res = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("bitfieldAndFnmul"), .args_start = args.start, .args_len = args.len });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 118 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_ubfx_fnmul_test.o";
    const exe_path = "/tmp/home_aot_arm64_ubfx_fnmul_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "ubfx_fnmul.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "Arm64SsaBackend executes fused UBFIZ, MNEG, FNMSUB, and ROR natively" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return;
    const testing = std.testing;
    const io = testing.io;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // 1. (a & 0xF) << 4 -> UBFIZ
    // 2. -(a * b) -> MNEG
    // 3. trunc(fa * fb - fc) -> FNMSUB
    // 4. ((rot >>> 8) | (rot << 56)) & 0xFF -> ROR (EXTR)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "w10Arm64", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t, .i64_t, .f64_t, .f64_t, .f64_t });
        const bb0 = try f.addBlock();
        const a = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const b = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const rot = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });
        const fa = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 3 });
        const fb = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 4 });
        const fc = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 5 });

        const kf = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF });
        const k4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const masked = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = a, .b = kf });
        const ubfiz_v = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = masked, .b = k4 }); // UBFIZ!

        const mul_ab = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = a, .b = b });
        const mneg_v = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = mul_ab }); // MNEG!

        const fmul = try f.emit(bb0, .{ .id = 0, .op = .mul_f64, .ty = .f64_t, .a = fa, .b = fb });
        const fnmsub_v = try f.emit(bb0, .{ .id = 0, .op = .sub_f64, .ty = .f64_t, .a = fmul, .b = fc }); // FNMSUB!
        const fnmsub_i = try f.emit(bb0, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = fnmsub_v });

        const k8 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
        const k56 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 56 });
        const r_hi = try f.emit(bb0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = rot, .b = k8 });
        const r_lo = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = rot, .b = k56 });
        const ror_v = try f.emit(bb0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = r_hi, .b = r_lo }); // ROR (EXTR)!
        const kff = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
        const ror_b = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = ror_v, .b = kff });

        const s1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ubfiz_v, .b = mneg_v });
        const s2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = fnmsub_i });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = ror_b });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // a = 0x2A (42) -> (0x2A & 0xF) << 4 = 0xA0 (160)
    // b = 3 -> -(42 * 3) = -126
    // fa=3.0, fb=7.0, fc=5.0 -> 3*7 - 5 = 16
    // rot = 0x1234 -> (rot >>> 8) | (rot << 56) low byte = 0x12 (18)
    // total = 160 - 126 + 16 + 18 = 68!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const ca = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x2A });
        const cb = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const crot = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x1234 });
        const cfa = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 3.0 });
        const cfb = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 7.0 });
        const cfc = try f.emit(bb0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 5.0 });
        const args = try f.emitCallArgs(&.{ ca, cb, crot, cfa, cfb, cfc });
        const res = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("w10Arm64"), .args_start = args.start, .args_len = args.len });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 68 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_w10_test.o";
    const exe_path = "/tmp/home_aot_arm64_w10_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "w10_arm64.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "Arm64SsaBackend Wave 11B: TCO, general bitmasks, mul-by-(2^s+1)/(-2^s), single-SP FP frames, and linear-scan reuse execute accurately" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // 1. Tail-call recursion (`tcoSum(n, acc)` -> `if (n <= 0) return acc; return tcoSum(n - 1, acc + n);`)
    //    Runs 200,000 deep tail calls — would stack-overflow without true `b target` TCO!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "tcoSum", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const b0 = try f.addBlock();
        const b_base = try f.addBlock();
        const b_rec = try f.addBlock();
        const n = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const acc = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const le = try f.emit(b0, .{ .id = 0, .op = .cmp_le, .ty = .bool_t, .a = n, .b = k0 });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = le, .target_block = b_base, .else_block = b_rec });
        _ = try f.emit(b_base, .{ .id = 0, .op = .ret, .ty = .void_t, .a = acc });
        const k1 = try f.emit(b_rec, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const nm1 = try f.emit(b_rec, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = n, .b = k1 });
        const nacc = try f.emit(b_rec, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = acc, .b = n });
        const args = try f.emitCallArgs(&.{ nm1, nacc });
        const r = try f.emit(b_rec, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("tcoSum"), .args_start = args.start, .args_len = args.len });
        _ = try f.emit(b_rec, .{ .id = 0, .op = .ret, .ty = .void_t, .a = r });
        try mod.functions.append(testing.allocator, f);
    }

    // 2. General bitmasks (`x & 0xFF00`) + 1-insn `mul` by 3, 5, 9, -8!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "idioms11b", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const k9 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 9 });
        const km8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -8 });
        const kff00 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF00 });
        const m3 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k3 });
        const m5 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k5 });
        const m9 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k9 });
        const mm8 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = km8 });
        const masked = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = kff00 });
        const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = m3, .b = m5 });
        const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = m9 });
        const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = mm8 });
        const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = masked });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s4 });
        try mod.functions.append(testing.allocator, f);
    }

    // main: tcoSum(200000, 0) == 20000100000 AND idioms11b(0x123) == 9*0x123 + 0x100 = 2619 + 256 = 2875
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const b0 = try f.addBlock();
        const k200k = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 200_000 });
        const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const a1 = try f.emitCallArgs(&.{ k200k, k0 });
        const r1 = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("tcoSum"), .args_start = a1.start, .args_len = a1.len });
        const k123 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x123 });
        const a2 = try f.emitCallArgs(&.{k123});
        const r2 = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("idioms11b"), .args_start = a2.start, .args_len = a2.len });
        const exp = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 20_000_100_000 + 2875 });
        const sum = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = r1, .b = r2 });
        const diff = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = sum, .b = exp });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_w11b_test.o";
    const exe_path = "/tmp/home_aot_arm64_w11b_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "w11b_arm64.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "Arm64SsaBackend executes fused SBFX/SXTW/SXTB, MVN-shifted, and CINC/CNEG/CINV natively" {
    const builtin = @import("builtin");
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return;
    const testing = std.testing;
    const io = testing.io;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    {
        var f = try ir.FunctionIr.init(testing.allocator, "signExtAndCondAlu", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
        const bb0 = try f.addBlock();
        const x = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const y = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });

        // 1. (x << 56) >> 56 -> SXTB
        const k56 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 56 });
        const shl56 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k56 });
        const sxtb_v = try f.emit(bb0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = shl56, .b = k56 });

        // 2. ~(y << 2) -> MVN LSL #2
        const k2 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
        const shl2 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k2 });
        const mvn_s = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = shl2 });

        // 3. (y > 0) ? (y + 1) : y -> CINC
        const k0 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const yp1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = y, .b = k1 });
        const gt0 = try f.emit(bb0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = y, .b = k0 });
        const cinc_v = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = gt0, .b = yp1, .c = y });

        // 4. (y > 0) ? -y : y -> CNEG
        const ny = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y });
        const gt0b = try f.emit(bb0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = y, .b = k0 });
        const cneg_v = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = gt0b, .b = ny, .c = y });

        // 5. (y < 0) ? y : ~y -> CINV (swapped arm!)
        const not_y = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = y });
        const lt0 = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = y, .b = k0 });
        const cinv_v = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt0, .b = y, .c = not_y });

        // 6. General 2-register CSINC/CSNEG: (y > 0) ? x : (y + 1) and (y < 0) ? (-x) : y
        const yp1_2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = y, .b = k1 });
        const gt0c = try f.emit(bb0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = y, .b = k0 });
        const csinc2 = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = gt0c, .b = x, .c = yp1_2 }); // x (0x1FE = 510)
        const nx_2 = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = x });
        const lt0b = try f.emit(bb0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = y, .b = k0 });
        const csneg2 = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = lt0b, .b = nx_2, .c = y }); // y (5)

        // 7. 1-cycle negative-Mersenne mul (`y * -3`, `y * -7`), `CMN` (`x == -y`), and const-pair CSINC/CSNEG!
        const km3 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -3 });
        const km7 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
        const mul_m3 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = km3 }); // 5 * -3 = -15
        const mul_m7 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = km7 }); // 5 * -7 = -35
        const neg_y_cmn = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y });
        const cmn_eq = try f.emit(bb0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = x, .b = neg_y_cmn }); // 510 == -5 -> 0
        const k10 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
        const k11 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 11 });
        const sel_adj = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = cmn_eq, .b = k10, .c = k11 }); // 11
        const gt0d = try f.emit(bb0, .{ .id = 0, .op = .cmp_gt, .ty = .bool_t, .a = y, .b = k0 });
        const k42 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 42 });
        const km42 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -42 });
        const sel_negp = try f.emit(bb0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = gt0d, .b = k42, .c = km42 }); // 42

        // 8. 1-cycle `UBFX` (`(x >>> 4) & 0xF` = (0x1FE >>> 4) & 0xF = 15) and zero-reg `max(y, 0)` (5) + `min(y, 1)` (1) + `min(mul_m3, -1)` (-15)!
        const k4 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
        const k0f = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xF });
        const ushr4 = try f.emit(bb0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k4 });
        const ubfx_v = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = ushr4, .b = k0f }); // 15
        const max_y0 = try f.emit(bb0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = y, .b = k0 }); // 5
        const min_y1 = try f.emit(bb0, .{ .id = 0, .op = .math_min, .ty = .i64_t, .a = y, .b = k1 }); // 1
        const km1 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
        const max_ym1 = try f.emit(bb0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = mul_m3, .b = km1 }); // -1

        // 9. 1-cycle `ADD dst, x, y, LSL #3` (`x + y * 8` = 510 + 40 = 550) AND 2-reg `EXTR` (`(y << 60) | (x >>> 4)` = 0x500000000000001F, masked & 0xFF = 31)!
        const k8 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
        const y_mul8 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = k8 });
        const add_m8 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = y_mul8 }); // 550
        const k60 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 60 });
        const y_shl60 = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k60 });
        const x_ushr4 = try f.emit(bb0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k4 });
        const extr_2r = try f.emit(bb0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = y_shl60, .b = x_ushr4 }); // EXTR x, y, x, #4
        const extr_hi = try f.emit(bb0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = extr_2r, .b = k60 }); // 5
        const kff_m = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
        const extr_lo = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = extr_2r, .b = kff_m }); // 31

        // 10. 2-level shifted `BIC` (`x & ~(y << 4)` = 0x1FE & ~0x50 = 0x1AE = 430), shifted `TST` (`(x & (y << 4)) != 0` = 1),
        //     shifted `CMN` (`x == -(y << 4)` = 0), and pow2 `math_imul(y, 8)` (= 40)!
        const y_sh4_a = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k4 });
        const ny_sh4 = try f.emit(bb0, .{ .id = 0, .op = .bit_not, .ty = .i64_t, .a = y_sh4_a });
        const bic_sh = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = ny_sh4 }); // 430
        const y_sh4_b = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k4 });
        const tst_and = try f.emit(bb0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = y_sh4_b });
        const tst_sh = try f.emit(bb0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = tst_and, .b = k0 }); // 1
        const y_sh4_c = try f.emit(bb0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k4 });
        const neg_y_sh4 = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = y_sh4_c });
        const cmn_sh = try f.emit(bb0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = x, .b = neg_y_sh4 }); // 0
        const imul_p2 = try f.emit(bb0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = y, .b = k8 }); // 40

        // 11. Granlund-Montgomery magic-multiplier signed div/mod (`SMULH`):
        //     510 / 3 = 170, 510 % 7 = 6 (M < 0!), (-510) / 7 = -72, (-510) % 7 = -6, 510 / 10 = 51!
        const k3_d = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        const k7_d = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        const k10_d = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
        const d_3 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k3_d }); // 170
        const m_7 = try f.emit(bb0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k7_d }); // 6
        const nx_d = try f.emit(bb0, .{ .id = 0, .op = .neg_i64, .ty = .i64_t, .a = x }); // -510
        const nd_7 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = nx_d, .b = k7_d }); // -72
        const nm_7 = try f.emit(bb0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = nx_d, .b = k7_d }); // -6
        const d_10 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k10_d }); // 51

        // 12. Shifted Fermat/Mersenne 2-cycle mul (`y * 10 = 50`, `y * 14 = 70`) + negative-divisor div (`x / -7 = -72`, `x / -4 = -127`)!
        const k14_m = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 14 });
        const km7_d = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
        const km4_d = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -4 });
        const mul_10 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = k10_d }); // 50
        const mul_14 = try f.emit(bb0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = k14_m }); // 70
        const div_m7 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = km7_d }); // -72
        const div_m4 = try f.emit(bb0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = km4_d }); // -127

        const s1 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sxtb_v, .b = mvn_s });
        const s2 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = cinc_v });
        const s3 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = cneg_v });
        const s4 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = cinv_v });
        const s5 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = csinc2 });
        const s6 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = csneg2 });
        const s7 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s6, .b = mul_m3 });
        const s8 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s7, .b = mul_m7 });
        const s9 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s8, .b = sel_adj });
        const s10 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s9, .b = sel_negp });
        const s11 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s10, .b = ubfx_v });
        const s12 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s11, .b = max_y0 });
        const s13 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s12, .b = min_y1 });
        const s14 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s13, .b = max_ym1 });
        const s15 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s14, .b = add_m8 });
        const s16 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s15, .b = extr_hi });
        const s17 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s16, .b = extr_lo });
        const s18 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s17, .b = bic_sh });
        const s19 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s18, .b = tst_sh });
        const s20 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s19, .b = cmn_sh });
        const s21 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s20, .b = imul_p2 });
        const s22 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s21, .b = d_3 });
        const s23 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s22, .b = m_7 });
        const s24 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s23, .b = nd_7 });
        const s25 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s24, .b = nm_7 });
        const s26 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s25, .b = d_10 });
        const s27 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s26, .b = mul_10 });
        const s28 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s27, .b = mul_14 });
        const s29 = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s28, .b = div_m7 });
        const tot = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s29, .b = div_m4 });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    // Previous total = 1716; + 50 + 70 - 72 - 127 = 1637!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const bb0 = try f.addBlock();
        const cx = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0x1FE });
        const cy = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const args = try f.emitCallArgs(&.{ cx, cy });
        const res = try f.emit(bb0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("signExtAndCondAlu"), .args_start = args.start, .args_len = args.len });
        const exp = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1637 });
        const diff = try f.emit(bb0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = exp });
        _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    const obj_path = "/tmp/home_aot_arm64_sbfx_cond_test.o";
    const exe_path = "/tmp/home_aot_arm64_sbfx_cond_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "sbfx_cond.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);

    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "Arm64SsaBackend emits bit-63 TBZ and immediate-offset constant-index packed array load/store" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // Function 1: bit-63 mask branch `(x & minInt(i64)) == 0 ? 11 : 22` -> emits `TBZ/TBNZ #63`!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "signMaskBit63", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const bt = try f.addBlock();
        const bf = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const mask = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = std.math.minInt(i64) });
        const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const m = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = mask });
        const c = try f.emit(b0, .{ .id = 0, .op = .cmp_eq, .ty = .bool_t, .a = m, .b = z0 });
        _ = try f.emit(b0, .{ .id = 0, .op = .br_if, .ty = .void_t, .a = c, .target_block = bt, .else_block = bf });
        const c11 = try f.emit(bt, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 11 });
        _ = try f.emit(bt, .{ .id = 0, .op = .ret, .ty = .void_t, .a = c11 });
        const c22 = try f.emit(bf, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 22 });
        _ = try f.emit(bf, .{ .id = 0, .op = .ret, .ty = .void_t, .a = c22 });
        try mod.functions.append(testing.allocator, f);
    }

    // Function 2: constant-index packed array read/write (`arr[0]`, `arr[3]`)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "constIdxPacked", .i64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
        const b0 = try f.addBlock();
        const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
        const val = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
        const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
        const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
        _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = k3, .c = val });
        const e0 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = k0 });
        const e3 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = k3, .shape_id = 1 });
        const s = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = e0, .b = e3 });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s });
        try mod.functions.append(testing.allocator, f);
    }
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    // Verify TBZ/TBNZ bit-63 encoding (`(word & 0xFEF80000) == 0xB6F80000`).
    var saw_tbz63 = false;
    var i: usize = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFEF80000) == 0xB6F80000) saw_tbz63 = true;
    }
    try testing.expect(saw_tbz63);

    be.asm_buf.code.clearRetainingCapacity();
    try be.emitFunction(&mod.functions.items[1], &mod);
    // Verify immediate-offset `ldr xt, [x17, #24]` (`imm12 = 3`, `rn = 17` -> `(w & 0xFFFFFFE0) == 0xF9400E20`)!
    var saw_imm_ldr3 = false;
    i = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFFFFFFE0) == 0xF9400E20) saw_imm_ldr3 = true;
    }
    try testing.expect(saw_imm_ldr3);
}

test "Arm64SsaBackend executes 24-bit add/sub, shifted neg-mul, and shift-based math_imul natively" {
    const testing = std.testing;
    const builtin = @import("builtin");
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return error.SkipZigTest;
    const io = testing.io;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    {
        var f = try ir.FunctionIr.init(testing.allocator, "immAluFast", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k100k = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 100_000 });
        const km10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -10 });
        const km14 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -14 });
        const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
        const km4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -4 });
        const km7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
        const a1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k100k }); // 100007
        const a2 = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = a1, .b = k100k }); // 7
        const m1 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = km10 }); // -70
        const m2 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = km14 }); // -98
        const im1 = try f.emit(b0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = x, .b = k5 }); // 35
        const im2 = try f.emit(b0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = x, .b = km4 }); // -28
        const im3 = try f.emit(b0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = x, .b = km7 }); // -49
        // 7 + (-70) + (-98) + 35 + (-28) + (-49) = -203
        const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = a2, .b = m1 });
        const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = m2 });
        const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = im1 });
        const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = im2 });
        const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = im3 });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }
    {
        var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
        const b0 = try f.addBlock();
        const c7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        const args = try f.emitCallArgs(&.{c7});
        const res = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("immAluFast"), .args_start = args.start, .args_len = args.len });
        const exp = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -203 });
        const diff = try f.emit(b0, .{ .id = 0, .op = .sub_i64, .ty = .i64_t, .a = res, .b = exp });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = diff });
        try mod.functions.append(testing.allocator, f);
    }
    try mod.verify();

    const obj_path = "/tmp/home_aot_arm64_imm_alu_test.o";
    const exe_path = "/tmp/home_aot_arm64_imm_alu_test";
    defer Io.Dir.cwd().deleteFile(io, obj_path) catch {};
    defer Io.Dir.cwd().deleteFile(io, exe_path) catch {};

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    var out = try be.emitModuleObject(io, &mod, obj_path, "imm_alu.ts");
    defer out.deinit(testing.allocator);

    const cc = try std.process.run(testing.allocator, io, .{ .argv = &.{ "cc", obj_path, "-o", exe_path } });
    defer testing.allocator.free(cc.stdout);
    defer testing.allocator.free(cc.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc.term);
    const sign = try std.process.run(testing.allocator, io, .{ .argv = &.{ "codesign", "--sign", "-", "--force", exe_path } });
    defer testing.allocator.free(sign.stdout);
    defer testing.allocator.free(sign.stderr);
    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_path} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}

test "Arm64SsaBackend emits zero-register STR XZR for store_field 0" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "clearField", .void_t);
    try f.param_types.append(testing.allocator, .aot_obj_t);
    const b0 = try f.addBlock();
    const obj = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = 0 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = z0, .slot_index = 2 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    // Verify `STR XZR, [xn, #off]` (`(word & 0xFFC0001F) == 0xF900001F`).
    var saw_str_xzr = false;
    var i: usize = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFFC0001F) == 0xF900001F) saw_str_xzr = true;
    }
    try testing.expect(saw_str_xzr);
}

test "Arm64SsaBackend emits zero-register STR XZR for packed array zero stores" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "zeroArrElems", .void_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const idx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const k2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = k2, .c = z0, .shape_id = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = idx, .c = z0, .shape_id = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    var saw_imm_xzr = false;
    var saw_reg_xzr = false;
    var i: usize = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFFC0001F) == 0xF900001F) saw_imm_xzr = true; // STR XZR, [xn, #off]
        if ((w & 0xFFE0FC1F) == 0xF820781F) saw_reg_xzr = true; // STR XZR, [xn, xm, LSL #3]
    }
    try testing.expect(saw_imm_xzr);
    try testing.expect(saw_reg_xzr);
}

test "Arm64SsaBackend emits CBZ for index-0 packed array bounds checks" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "idxZeroCbz", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const val = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = z0, .c = val });
    const e0 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = z0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = e0 });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    var cbz_count: usize = 0;
    var i: usize = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFF00001F) == 0xB4000011) cbz_count += 1; // CBZ x17, target
    }
    try testing.expectEqual(@as(usize, 2), cbz_count);
}

test "Arm64SsaBackend emits LDP header loads and STR XZR zero push for packed arrays" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "ldpAndZeroPush", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const idx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = z0 });
    const e = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = idx });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = e });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    var saw_ldp_len_cap = false;
    var saw_ldp_data_len = false;
    var saw_push_xzr = false;
    var i: usize = 0;
    while (i + 4 <= be.asm_buf.code.items.len) : (i += 4) {
        const w = std.mem.readInt(u32, be.asm_buf.code.items[i..][0..4], .little);
        if ((w & 0xFFFFFC1F) == 0xA940C410) saw_ldp_len_cap = true;
        if ((w & 0xFFFFFC1F) == 0xA9404410) saw_ldp_data_len = true;
        if (w == 0xF830791F) saw_push_xzr = true;
    }
    try testing.expect(saw_ldp_len_cap);
    try testing.expect(saw_ldp_data_len);
    try testing.expect(saw_push_xzr);
}

test "Arm64SsaBackend inlines box_i64, box_bool, and box_f64 with zero runtime calls" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "inlineBox", .nanbox_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .bool_t, .f64_t });
    const b0 = try f.addBlock();
    const p0 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .bool_t, .imm_i64 = 1 });
    const p2 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 2 });
    const bi = try f.emit(b0, .{ .id = 0, .op = .box_i64, .ty = .nanbox_t, .a = p0 });
    const bb = try f.emit(b0, .{ .id = 0, .op = .box_bool, .ty = .nanbox_t, .a = p1 });
    const bf = try f.emit(b0, .{ .id = 0, .op = .box_f64, .ty = .nanbox_t, .a = p2 });
    const x1 = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .i64_t, .a = bi, .b = bb });
    const x2 = try f.emit(b0, .{ .id = 0, .op = .bit_xor, .ty = .nanbox_t, .a = x1, .b = bf });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = x2 });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    // Zero runtime calls emitted!
    try testing.expectEqual(@as(usize, 0), be.pending_calls.items.len);
}

test "Arm64SsaBackend emits inline fast paths for unbox_i64, unbox_bool, and unbox_f64" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "inlineUnbox", .f64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .nanbox_t, .nanbox_t, .nanbox_t });
    const b0 = try f.addBlock();
    const p0 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 0 });
    const p1 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 1 });
    const p2 = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .nanbox_t, .imm_i64 = 2 });
    const ui = try f.emit(b0, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = p0 });
    const ub = try f.emit(b0, .{ .id = 0, .op = .unbox_bool, .ty = .bool_t, .a = p1 });
    const uf = try f.emit(b0, .{ .id = 0, .op = .unbox_f64, .ty = .f64_t, .a = p2 });
    const sum_i = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ui, .b = ub });
    const sum_f = try f.emit(b0, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = sum_i });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = sum_f, .b = uf });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = Arm64SsaBackend.init(testing.allocator, .macho);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const words = std.mem.bytesAsSlice(u32, be.asm_buf.code.items);
    var saw_ubfx_exp = false;
    var saw_movz_bool = false;
    var saw_asr_51 = false;
    var saw_cmn_1 = false;
    for (words) |w| {
        if ((w & 0xFFFFFC1F) == 0xD374F810) saw_ubfx_exp = true; // ubfx x16, Rn, #52, #11
        if (w == 0xD2FFFF70) saw_movz_bool = true; // movz x16, #0xFFFB, lsl #48
        if ((w & 0xFFFFFC1F) == 0x9373FC10) saw_asr_51 = true; // asr x16, Rn, #51
        if (w == 0xB100061F) saw_cmn_1 = true; // cmn x16, #1
    }
    try testing.expect(saw_ubfx_exp);
    try testing.expect(saw_movz_bool);
    try testing.expect(saw_asr_51);
    try testing.expect(saw_cmn_1);
}

test "Arm64SsaBackend reuses GC spill slots without overlapping live values" {
    const testing = std.testing;
    // Build `groups` runs of `width` strings that are all live at once, then printed.
    const build = struct {
        fn run(mod: *ir.ModuleIr, groups: usize, width: usize) !void {
            const alloc = std.testing.allocator;
            var f = try ir.FunctionIr.init(alloc, "gcSpills", .i64_t);
            try f.param_types.appendSlice(alloc, &.{ .i64_t, .js_string_t });
            const b0 = try f.addBlock();
            const b1 = try f.addBlock();
            const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
            const p = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_string_t, .imm_i64 = 1 });
            const local = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .js_string_t });
            _ = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = local, .b = p });
            const obj = try f.emit(b0, .{ .id = 0, .op = .alloc_stack_obj, .ty = .aot_obj_t, .imm_i64 = 4 });
            var strs: std.ArrayListUnmanaged(ir.ValueId) = .empty;
            defer strs.deinit(alloc);
            for (0..groups) |_| {
                strs.clearRetainingCapacity();
                for (0..width) |_| {
                    try strs.append(alloc, try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x }));
                }
                const n = try f.emit(b0, .{ .id = 0, .op = .str_len, .ty = .i64_t, .a = strs.items[0] });
                for (strs.items) |s| _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = s });
                _ = try f.emit(b0, .{ .id = 0, .op = .print_i64, .ty = .void_t, .a = n });
            }
            // Used in the next block, so it must keep a slot of its own.
            const across = try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
            _ = try f.emit(b0, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = b1 });
            const ld = try f.emit(b1, .{ .id = 0, .op = .load_local, .ty = .js_string_t, .a = local });
            _ = try f.emit(b1, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = ld });
            _ = try f.emit(b1, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = across });
            const fld = try f.emit(b1, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj });
            _ = try f.emit(b1, .{ .id = 0, .op = .ret, .ty = .void_t, .a = fld });
            try mod.functions.append(alloc, f);
        }
    }.run;

    {
        // 20 * 16 strings need far more than 64 slots when none is reused.
        var mod = ir.ModuleIr.init(testing.allocator);
        defer mod.deinit();
        try build(&mod, 20, 16);
        try mod.verify();
        const f = &mod.functions.items[0];
        var be = Arm64SsaBackend.init(testing.allocator, .macho);
        defer be.deinit();
        var plan = try be.buildRegPlan(f);
        defer plan.deinit(testing.allocator);

        var spilled: usize = 0;
        for (plan.gc_intervals, 0..) |a, i| {
            if (a.is_reg) continue;
            spilled += 1;
            for (plan.gc_intervals[i + 1 ..]) |b| {
                if (b.is_reg or a.bit_idx != b.bit_idx) continue;
                try testing.expect(a.end < b.start or b.end < a.start);
            }
        }
        try testing.expect(spilled > 64);

        // GC slots, stack objects and other spills must stay in separate parts of the frame.
        const gc_end: i32 = @intCast((64 - @clz(plan.gc_slot_bitmap)) * 8);
        for (f.insts.items) |inst| {
            if (inst.op == .alloc_stack_obj) try testing.expect(plan.stack_obj_offsets[inst.id] >= gc_end);
            if (plan.locs[inst.id] == .spill and !inst.ty.isGcTraced()) try testing.expect(plan.locs[inst.id].spill >= gc_end);
        }
        try be.emitFunction(f, &mod);
    }
    {
        // More than 64 live at the same safepoint cannot be described, so it still fails.
        var mod = ir.ModuleIr.init(testing.allocator);
        defer mod.deinit();
        try build(&mod, 1, 90);
        try mod.verify();
        var be = Arm64SsaBackend.init(testing.allocator, .macho);
        defer be.deinit();
        try testing.expectError(error.TooManyGcSpillSlots, be.buildRegPlan(&mod.functions.items[0]));
    }
}

test "Arm64SsaBackend shares a GC spill slot only when no path skips the definition" {
    const testing = std.testing;
    const Backend = Arm64SsaBackend;
    const Entry = Backend.BlockEntry;
    // Five blocks of ten positions each, emitted in id order: block i covers [1 + 10i, 11 + 10i).
    const order = [_]ir.BlockId{ 0, 1, 2, 3, 4 };
    const starts = [_]u32{ 1, 11, 21, 31, 41 };
    const straight = [_]Entry{ .{}, .{ .first_pred = 0 }, .{ .first_pred = 1 }, .{ .first_pred = 2 }, .{ .first_pred = 3 } };
    try testing.expect(Backend.gcSlotIsShareable(&straight, &starts, &order, 1, 35));

    // Block 3 can also be reached from block 0, which skips a definition in block 1.
    var skipped = straight;
    skipped[3].first_pred = 0;
    try testing.expect(!Backend.gcSlotIsShareable(&skipped, &starts, &order, 1, 35));
    // It does not matter once the value is dead before block 3.
    try testing.expect(Backend.gcSlotIsShareable(&skipped, &starts, &order, 1, 30));

    // Block 4 jumps back to block 2: by then the slot may belong to a value defined after 35.
    var looped = straight;
    looped[2].backedge_end = 51;
    try testing.expect(!Backend.gcSlotIsShareable(&looped, &starts, &order, 1, 35));
    // A value kept alive for the whole loop is safe, and so is one defined inside it.
    try testing.expect(Backend.gcSlotIsShareable(&looped, &starts, &order, 1, 51));
    try testing.expect(Backend.gcSlotIsShareable(&looped, &starts, &order, 2, 35));
}
