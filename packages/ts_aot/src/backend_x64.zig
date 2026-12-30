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
const gc_slots = @import("gc_slots.zig");

pub const X64Abi = enum { sysv, win64 };
pub const X64ObjFormat = enum { elf, macho, coff };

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
    rel32_pos: usize,
    next_ip: usize,
    symbol: []u8,
    is_tail: bool = false,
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

const SignedDivMagic = struct {
    multiplier: i64,
    shift: u6,
};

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

const CALLEE_REGS = [_]x64.Register{ .rbx, .r12, .r13, .r14, .r15 };
const LEAF_GPR_REGS = [_]x64.Register{ .r8, .r9, .r11, .rsi, .rdi };
const SCRATCH_REGS = [_]x64.Register{ .r11, .r8, .r9 };
// Caller-saved XMM pool:
// - SysV reserves `xmm8` as dedicated `fp_scratch` for parallel-move cycle breaks (pool: xmm4..7, xmm9..15).
// - Win64 reserves `xmm4` as dedicated `fp_scratch` (never clobbering xmm6..xmm15!) (pool: xmm5).
const XMM_POOL_SYSV = [_]u4{ 4, 5, 6, 7, 9, 10, 11, 12, 13, 14, 15 };
const XMM_POOL_WIN64 = [_]u4{ 5 };

const ValLoc = union(enum) {
    none,
    reg: x64.Register,
    xmm_reg: u4,
    spill: i32, // negative rbp (or rsp in red-zone) offset
    inline_const: i64,
};

/// A spilled value before its slot is chosen, once every value has a location.
const SPILL_PENDING: ValLoc = .{ .spill = 0 };

const JmpCond = enum { eq, ne, lt, le, gt, ge };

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
    fused_shift: []bool,
    fused_tst: []bool,
    fused_ror: []bool,
    fused_sext: []bool,
    tail_call: []bool,
    tail_ret: []bool,
    use_count: []u32,
    used_callee_count: usize,
    has_calls: bool,
    has_stack_params: bool,
    use_red_zone: bool,
    sub_rsp_bytes: u32,
    total_frame_bytes: u32,
    gc_reg_bitmap: u32,
    gc_slot_bitmap: u64,
    gc_init_slot_bitmap: u64,
    str_concat_a_off: i32,
    str_concat_a_slot_idx: u6,
    str_concat_b_gc_off: i32,
    str_concat_b_gc_slot_idx: u6,
    str_concat_b_raw_off: i32,
    stack_obj_offsets: []i32,
    emit_order: []ir.BlockId,

    fn deinit(self: *RegPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.locs);
        allocator.free(self.def_pos);
        allocator.free(self.gc_intervals);
        allocator.free(self.fused_cmp);
        allocator.free(self.fused_shift);
        allocator.free(self.fused_tst);
        allocator.free(self.fused_ror);
        allocator.free(self.fused_sext);
        allocator.free(self.tail_call);
        allocator.free(self.tail_ret);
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
    active_plan: ?*const RegPlan = null,
    cur_inst_pos: u32 = 0,
    extra_gc_slot_bitmap: u64 = 0,
    has_sse41: bool = false,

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
                .local_fn => self.fn_offsets.get(pl.symbol) orelse return error.UndefinedClosureSymbol,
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

    fn isInstCallLike(self: *const X64SsaBackend, inst: ir.Inst) bool {
        if (inst.op == .set_packed_elem and inst.shape_id == 1) return false;
        if (!self.has_sse41 and (inst.op == .math_floor or inst.op == .math_ceil or inst.op == .math_trunc)) return true;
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
            .mod_f64,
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

    /// Emits `mov qword ptr [base + disp], sign_ext(imm32)` (`REX.W C7 /0`).
    fn emitMovMemImm32(self: *X64SsaBackend, base: x64.Register, disp: i32, imm: i32) !void {
        const rex: u8 = 0x48 | (if (base.needsRexPrefix()) @as(u8, 0x01) else 0);
        const rm: u8 = @as(u8, @intFromEnum(base)) & 0x7;
        try self.asm_buf.code.append(self.asm_buf.allocator, rex);
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xC7);
        if (disp == 0 and base != .rsp and base != .r12 and base != .rbp and base != .r13) {
            try self.asm_buf.code.append(self.asm_buf.allocator, rm);
        } else if (disp >= -128 and disp <= 127) {
            try self.asm_buf.code.append(self.asm_buf.allocator, 0x40 | rm);
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            try self.asm_buf.code.append(self.asm_buf.allocator, @bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.asm_buf.code.append(self.asm_buf.allocator, 0x80 | rm);
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            var db: [4]u8 = undefined;
            std.mem.writeInt(i32, &db, disp, .little);
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &db);
        }
        var ib: [4]u8 = undefined;
        std.mem.writeInt(i32, &ib, imm, .little);
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &ib);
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

        const fused_ror = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_ror);
        @memset(fused_ror, false);

        const fused_sext = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(fused_sext);
        @memset(fused_sext, false);

        const tail_call = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(tail_call);
        @memset(tail_call, false);

        const tail_ret = try self.allocator.alloc(bool, n);
        errdefer self.allocator.free(tail_ret);
        @memset(tail_ret, false);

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
        // strictly preserving SSA dominance order (`def_pos[v] < use_pos[v]`)!
        const emit_order = try buildColdAwareRpo(self.allocator, f);
        errdefer self.allocator.free(emit_order);

        const stack_obj_offsets = try self.allocator.alloc(i32, n);
        errdefer self.allocator.free(stack_obj_offsets);
        @memset(stack_obj_offsets, 0);

        var call_positions: std.ArrayListUnmanaged(u32) = .empty;
        defer call_positions.deinit(self.allocator);
        var has_calls = false;
        var has_closure_env = false;
        var pos: u32 = 1;

        // Detect eligible tail calls (`call_static` immediately followed by matching `ret`, no catch/stack args).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var prev_live: ?ir.ValueId = null;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                if (inst.op == .load_closure_env) has_closure_env = true;
                if (inst.op == .ret and prev_live != null) {
                    const cid = prev_live.?;
                    const ci = f.insts.items[cid];
                    if (ci.op == .call_static and ci.catch_block == null and ci.symbol != null and
                        self.countOutgoingStackArgs(f, f.argSlice(ci)) == 0 and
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
                if (self.isInstCallLike(inst) and !tail_call[iid]) {
                    has_calls = true;
                    try call_positions.append(self.allocator, pos);
                }
                pos += 1;
            }
            block_end_pos[bid] = pos;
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
                // Fuse 64-bit rotate-right `(x >>> k) | (x << (64 - k))` -> single `ROR r64, imm8`!
                if (inst.op == .bit_or and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and inst.b < n and
                    inst.a != inst.b and use_count[inst.a] == 1 and use_count[inst.b] == 1 and
                    !crosses_block[inst.a] and !crosses_block[inst.b] and def_block[inst.a] == bid and def_block[inst.b] == bid)
                {
                    const sa = f.insts.items[inst.a];
                    const sb = f.insts.items[inst.b];
                    if (((sa.op == .ushr and sb.op == .shl) or (sa.op == .shl and sb.op == .ushr)) and
                        sa.a != ir.NONE_VAL and sa.a < n and sa.a == sb.a and
                        sa.b != ir.NONE_VAL and sb.b != ir.NONE_VAL and
                        f.insts.items[sa.b].op == .const_i64 and f.insts.items[sb.b].op == .const_i64)
                    {
                        const ka = f.insts.items[sa.b].imm_i64;
                        const kb = f.insts.items[sb.b].imm_i64;
                        if (ka >= 1 and ka <= 63 and kb >= 1 and kb <= 63 and ka + kb == 64) {
                            var clean_r = true;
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
                                if (!mi.dead and (mi.op == .store_local or mi.op == .call_static or mi.op == .call_rt or mi.op == .call_closure)) {
                                    clean_r = false;
                                    break;
                                }
                            }
                            if (clean_r and seen == 2) {
                                fused_ror[inst.a] = true;
                                fused_ror[inst.b] = true;
                                if (def_pos[iid] > last_use_pos[sa.a]) last_use_pos[sa.a] = def_pos[iid];
                            }
                        }
                    }
                }
                // Fuse sign-extension `(x << 32|48|56) >> 32|48|56` -> single `MOVSXD`/`MOVSX`!
                if (inst.op == .shr and inst.a != ir.NONE_VAL and inst.a < n and inst.b != ir.NONE_VAL and
                    f.insts.items[inst.b].op == .const_i64 and use_count[inst.a] == 1 and
                    !crosses_block[inst.a] and def_block[inst.a] == bid)
                {
                    const amt = f.insts.items[inst.b].imm_i64;
                    const shl_i = f.insts.items[inst.a];
                    if ((amt == 32 or amt == 48 or amt == 56) and shl_i.op == .shl and
                        shl_i.a != ir.NONE_VAL and shl_i.a < n and shl_i.b != ir.NONE_VAL and
                        f.insts.items[shl_i.b].op == .const_i64 and f.insts.items[shl_i.b].imm_i64 == amt)
                    {
                        var clean_sx = true;
                        var ksx = bi;
                        while (ksx > 0) {
                            ksx -= 1;
                            const mid = blk.insts.items[ksx];
                            if (mid == inst.a) break;
                            const mi = f.insts.items[mid];
                            if (!mi.dead and (mi.op == .store_local or mi.op == .call_static or mi.op == .call_rt or mi.op == .call_closure)) {
                                clean_sx = false;
                                break;
                            }
                        }
                        if (clean_sx) {
                            fused_sext[inst.a] = true;
                            if (def_pos[iid] > last_use_pos[shl_i.a]) last_use_pos[shl_i.a] = def_pos[iid];
                        }
                    }
                }
                if (inst.op == .add_i64) {
                    var fused_s = false;
                    inline for (.{ inst.b, inst.a }) |cand_id| {
                        if (!fused_s and cand_id != ir.NONE_VAL and cand_id < n and use_count[cand_id] == 1 and !crosses_block[cand_id] and def_block[cand_id] == bid) {
                            const cand = f.insts.items[cand_id];
                            const is_lea_scale = (cand.op == .shl and cand.a != ir.NONE_VAL and cand.a < n and cand.b != ir.NONE_VAL and
                                f.insts.items[cand.b].op == .const_i64 and f.insts.items[cand.b].imm_i64 >= 1 and f.insts.items[cand.b].imm_i64 <= 3) or
                                (cand.op == .mul_i64 and cand.a != ir.NONE_VAL and cand.a < n and cand.b != ir.NONE_VAL and
                                    f.insts.items[cand.b].op == .const_i64 and (f.insts.items[cand.b].imm_i64 == 2 or f.insts.items[cand.b].imm_i64 == 4 or f.insts.items[cand.b].imm_i64 == 8));
                            if (is_lea_scale) {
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
                        (f.insts.items[and_i.b].op != .const_i64 or fitsI32(f.insts.items[and_i.b].imm_i64)))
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
                            if (def_pos[iid] > last_use_pos[and_i.b]) last_use_pos[and_i.b] = def_pos[iid];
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

        // Extend each `alloc_local` slot's live range across coalesced `load_local`/`store_local` uses
        // and fixed-point loop backedges before linear-scan allocation!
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
        const first_local_access = try self.allocator.alloc(u32, n);
        defer self.allocator.free(first_local_access);
        @memset(first_local_access, std.math.maxInt(u32));
        for (emit_order) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const ins = f.insts.items[iid];
                if (ins.dead) continue;
                if (ins.op == .alloc_local) {
                    if (ins.imm_i64 != 1) first_local_access[iid] = def_pos[iid];
                } else if ((ins.op == .store_local or ins.op == .load_local) and ins.a != ir.NONE_VAL and ins.a < n) {
                    if (def_pos[iid] < first_local_access[ins.a]) first_local_access[ins.a] = def_pos[iid];
                }
            }
        }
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

        // Build safe leaf GPR pool (never colliding with incoming param ABI registers or closure env `r11`!).
        var gpr_param_cnt: usize = 0;
        var has_simd_sum = false;
        for (f.param_types.items) |pt| {
            if (self.abi == .win64 or pt != .f64_t) gpr_param_cnt += 1;
        }
        for (f.insts.items) |ins| {
            if (!ins.dead and (ins.op == .packed_array_sum_i64 or ins.op == .packed_array_sum_f64)) has_simd_sum = true;
        }
        var leaf_pool_buf: [LEAF_GPR_REGS.len]x64.Register = undefined;
        var leaf_pool_len: usize = 0;
        if (!has_calls) {
            if (!has_closure_env) {
                leaf_pool_buf[leaf_pool_len] = .r11;
                leaf_pool_len += 1;
            }
            if ((self.abi == .sysv and gpr_param_cnt <= 4) or (self.abi == .win64 and gpr_param_cnt <= 2)) {
                leaf_pool_buf[leaf_pool_len] = .r8;
                leaf_pool_len += 1;
            }
            if ((self.abi == .sysv and gpr_param_cnt <= 5) or (self.abi == .win64 and gpr_param_cnt <= 3)) {
                leaf_pool_buf[leaf_pool_len] = .r9;
                leaf_pool_len += 1;
            }
            if (self.abi == .sysv and gpr_param_cnt == 0) {
                leaf_pool_buf[leaf_pool_len] = .rdi;
                leaf_pool_len += 1;
                leaf_pool_buf[leaf_pool_len] = .rsi;
                leaf_pool_len += 1;
            }
        }
        const leaf_pool = leaf_pool_buf[0..leaf_pool_len];

        // Caller-saved XMM pool (skip xmm4/xmm5 if `packed_array_sum` uses 4-accumulator xmm0/1/4/5!).
        const xmm_pool_all: []const u4 = if (self.abi == .sysv) &XMM_POOL_SYSV else &XMM_POOL_WIN64;
        const xmm_pool: []const u4 = if (has_simd_sum)
            (if (xmm_pool_all.len > 2) xmm_pool_all[2..] else &.{})
        else
            xmm_pool_all;

        var leaf_gpr_free: [LEAF_GPR_REGS.len]u32 = @splat(0);
        var callee_gpr_free: [CALLEE_REGS.len]u32 = @splat(0);
        var xmm_free: [XMM_POOL_SYSV.len]u32 = @splat(0);
        var next_leaf_gpr: usize = 0;
        var next_leaf_xmm: usize = 0;
        var next_callee: usize = 0;

        // Priority 1: `alloc_local` mutable variables with `lstart`-sorted linear-scan reuse!
        var local_ids: std.ArrayListUnmanaged(ir.ValueId) = .empty;
        defer local_ids.deinit(self.allocator);
        for (emit_order) |bid| {
            for (f.blocks.items[bid].insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (!inst.dead and inst.op == .alloc_local) try local_ids.append(self.allocator, iid);
            }
        }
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
            var placed = false;
            if (inst.ty == .f64_t and !has_calls) {
                for (0..xmm_pool.len) |xi| {
                    if (xmm_free[xi] < lstart) {
                        locs[iid] = .{ .xmm_reg = xmm_pool[xi] };
                        xmm_free[xi] = lend;
                        if (xi + 1 > next_leaf_xmm) next_leaf_xmm = xi + 1;
                        placed = true;
                        break;
                    }
                }
            }
            if (!placed and inst.ty != .f64_t and !has_calls) {
                for (0..leaf_pool.len) |li| {
                    if (leaf_gpr_free[li] < lstart) {
                        locs[iid] = .{ .reg = leaf_pool[li] };
                        leaf_gpr_free[li] = lend;
                        if (li + 1 > next_leaf_gpr) next_leaf_gpr = li + 1;
                        placed = true;
                        break;
                    }
                }
            }
            if (!placed) {
                for (0..CALLEE_REGS.len) |ci| {
                    if (callee_gpr_free[ci] < lstart) {
                        locs[iid] = .{ .reg = CALLEE_REGS[ci] };
                        callee_gpr_free[ci] = lend;
                        if (ci + 1 > next_callee) next_callee = ci + 1;
                        placed = true;
                        break;
                    }
                }
            }
            if (!placed) {
                locs[iid] = SPILL_PENDING;
            }
        }

        // Priority 2: `param` values (leaf functions keep incoming `rdi`/`rsi` directly when possible!).
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .param or use_count[inst.id] == 0) continue;
            const pstart = def_pos[inst.id];
            const pend = @max(pstart, last_use_pos[inst.id]);
            var placed = false;
            if (inst.ty == .f64_t and !has_calls) {
                for (0..xmm_pool.len) |xi| {
                    if (xmm_free[xi] < pstart) {
                        locs[inst.id] = .{ .xmm_reg = xmm_pool[xi] };
                        xmm_free[xi] = pend;
                        if (xi + 1 > next_leaf_xmm) next_leaf_xmm = xi + 1;
                        placed = true;
                        break;
                    }
                }
            }
            if (!placed and inst.ty != .f64_t and !has_calls) {
                const pidx: usize = @intCast(inst.imm_i64);
                const gpr_i = self.abiIndexForParam(f, pidx, false);
                // Keep SysV params 0/1 in-place in `rdi`/`rsi` (zero prologue, zero moves!)
                if (self.abi == .sysv and (gpr_i == 0 or gpr_i == 1)) {
                    locs[inst.id] = .{ .reg = self.argReg(gpr_i) };
                    placed = true;
                } else {
                    for (0..leaf_pool.len) |li| {
                        if (leaf_gpr_free[li] < pstart) {
                            locs[inst.id] = .{ .reg = leaf_pool[li] };
                            leaf_gpr_free[li] = pend;
                            if (li + 1 > next_leaf_gpr) next_leaf_gpr = li + 1;
                            placed = true;
                            break;
                        }
                    }
                }
            }
            if (!placed) {
                for (0..CALLEE_REGS.len) |ci| {
                    if (callee_gpr_free[ci] < pstart) {
                        locs[inst.id] = .{ .reg = CALLEE_REGS[ci] };
                        callee_gpr_free[ci] = pend;
                        if (ci + 1 > next_callee) next_callee = ci + 1;
                        placed = true;
                        break;
                    }
                }
            }
            if (!placed) {
                locs[inst.id] = SPILL_PENDING;
            }
        }

        // O(B) precomputed `next_store_after` for `load_local` & multi-use `store_local` coalescing (ported from ARM64!).
        const next_store_after = try self.allocator.alloc(u32, n);
        defer self.allocator.free(next_store_after);
        @memset(next_store_after, std.math.maxInt(u32));
        const slot_next_store = try self.allocator.alloc(u32, n);
        defer self.allocator.free(slot_next_store);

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
                const sloc = locs[slot];
                if (sloc != .reg and sloc != .xmm_reg) continue;
                if (next_store_after[iid] > last_use_pos[iid]) {
                    locs[iid] = sloc;
                }
            }
        }

        // Priority 3: Adjacent destination coalescing (including multi-use `op + store_local` and `op + ret`!).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var idx: usize = 0;
            while (idx < blk.insts.items.len) : (idx += 1) {
                const iid = blk.insts.items[idx];
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_shift[iid] or fused_tst[iid] or fused_ror[iid] or fused_sext[iid]) continue;
                if (locs[iid] != .none or crosses_block[iid]) continue;

                var next_live: ?ir.ValueId = null;
                var j = idx + 1;
                while (j < blk.insts.items.len) : (j += 1) {
                    const cand_id = blk.insts.items[j];
                    const cand = f.insts.items[cand_id];
                    if (cand.dead or cand.op == .const_i64 or cand.op == .const_bool) continue;
                    if (cand.op == .load_local and cand.a != ir.NONE_VAL and std.meta.eql(locs[cand_id], locs[cand.a])) continue;
                    next_live = cand_id;
                    break;
                }
                const nid = next_live orelse continue;
                const next = f.insts.items[nid];

                if (next.op == .store_local and next.b == iid and next.a != ir.NONE_VAL and next.a < n and
                    (locs[next.a] == .reg or locs[next.a] == .xmm_reg))
                {
                    if ((inst.ty == .f64_t) == (locs[next.a] == .xmm_reg) or (inst.ty == .f64_t and locs[next.a] == .reg)) {
                        if (next_store_after[nid] > last_use_pos[iid]) {
                            locs[iid] = locs[next.a];
                            continue;
                        }
                    }
                }
                if (use_count[iid] != 1) continue;
                if (next.op == .ret and next.a == iid) {
                    locs[iid] = if (inst.ty == .f64_t) .{ .xmm_reg = 0 } else .{ .reg = .rax };
                }
            }
        }

        // Priority 4a: Persistent cross-block / cross-call SSA values (linear-scan reuse!).
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_shift[iid] or fused_tst[iid] or fused_ror[iid] or fused_sext[iid]) continue;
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
                var placed = false;
                if (inst.ty == .f64_t and !has_calls) {
                    for (0..xmm_pool.len) |xi| {
                        if (xmm_free[xi] < vstart) {
                            locs[iid] = .{ .xmm_reg = xmm_pool[xi] };
                            xmm_free[xi] = vend;
                            if (xi + 1 > next_leaf_xmm) next_leaf_xmm = xi + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed and inst.ty != .f64_t and !has_calls) {
                    for (0..leaf_pool.len) |li| {
                        if (leaf_gpr_free[li] < vstart) {
                            locs[iid] = .{ .reg = leaf_pool[li] };
                            leaf_gpr_free[li] = vend;
                            if (li + 1 > next_leaf_gpr) next_leaf_gpr = li + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    for (0..CALLEE_REGS.len) |ci| {
                        if (callee_gpr_free[ci] < vstart) {
                            locs[iid] = .{ .reg = CALLEE_REGS[ci] };
                            callee_gpr_free[ci] = vend;
                            if (ci + 1 > next_callee) next_callee = ci + 1;
                            placed = true;
                            break;
                        }
                    }
                }
                if (!placed) {
                    locs[iid] = SPILL_PENDING;
                }
            }
        }

        // Priority 4b: Intra-block non-call-crossing temps (XMM pool for f64, scratch GPR pool for int!).
        const scratch_limit: usize = if (has_calls) 1 else leaf_pool.len;
        for (emit_order) |bid| {
            const blk = &f.blocks.items[bid];
            var scratch_free_at: [LEAF_GPR_REGS.len]u32 = @splat(0);
            var xmm_tmp_free: [XMM_POOL_SYSV.len]u32 = @splat(0);
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead or inst.ty == .void_t or fused_cmp[iid] or fused_shift[iid] or fused_tst[iid] or fused_ror[iid] or fused_sext[iid]) continue;
                if (locs[iid] != .none or use_count[iid] == 0) continue;

                if (inst.ty == .f64_t) {
                    var assigned = false;
                    // On SysV AMD64 with calls, xmm4..xmm7 overlap FP argument registers xmm0..xmm7!
                    // Start intra-block temp allocation at xmm8 (index 4 in XMM_POOL_SYSV) to prevent clobbering.
                    const start_xi: usize = if (has_calls)
                        (if (self.abi == .sysv) 4 else 0)
                    else
                        next_leaf_xmm;
                    if (start_xi < xmm_pool.len) {
                        for (start_xi..xmm_pool.len) |xi| {
                            if (xmm_tmp_free[xi] <= def_pos[iid]) {
                                locs[iid] = .{ .xmm_reg = xmm_pool[xi] };
                                xmm_tmp_free[xi] = last_use_pos[iid];
                                assigned = true;
                                break;
                            }
                        }
                    }
                    if (assigned) continue;
                } else {
                    var assigned = false;
                    if (has_calls) {
                        if (!has_closure_env and scratch_free_at[0] <= def_pos[iid]) {
                            locs[iid] = .{ .reg = .r11 };
                            scratch_free_at[0] = last_use_pos[iid];
                            assigned = true;
                        }
                    } else {
                        for (next_leaf_gpr..scratch_limit) |si| {
                            if (scratch_free_at[si] <= def_pos[iid]) {
                                locs[iid] = .{ .reg = leaf_pool[si] };
                                scratch_free_at[si] = last_use_pos[iid];
                                assigned = true;
                                break;
                            }
                        }
                    }
                    if (assigned) continue;
                }

                if (next_callee < CALLEE_REGS.len) {
                    locs[iid] = .{ .reg = CALLEE_REGS[next_callee] };
                    next_callee += 1;
                } else {
                    locs[iid] = SPILL_PENDING;
                }
            }
        }

        // Lay out the final spill slots: GC-traced spills, fixed GC-rooted `.str_concat` slots, other spills.
        // Stack maps can only name the 64 lowest slots, so GC-traced spills go first and share slots.
        var needs_str_concat_a = false;
        var needs_str_concat_b_gc = false;
        var needs_str_concat_b_raw = false;
        for (f.insts.items) |inst| {
            if (inst.dead or inst.op != .str_concat) continue;
            const aty = f.insts.items[inst.a].ty;
            const bty = f.insts.items[inst.b].ty;
            if (aty == .js_string_t and bty == .js_string_t) continue;
            needs_str_concat_a = true;
            if (bty.isGcTraced()) needs_str_concat_b_gc = true else needs_str_concat_b_raw = true;
        }
        const needs_slot = try self.allocator.alloc(bool, n);
        defer self.allocator.free(needs_slot);
        for (f.insts.items, needs_slot) |inst, *needed| needed.* = !inst.dead and inst.ty.isGcTraced() and locs[inst.id] == .spill;
        var spill_slots = try gc_slots.assign(self.allocator, f, .{
            .emit_order = emit_order,
            .block_start_pos = block_start_pos,
            .block_end_pos = block_end_pos,
            .def_pos = def_pos,
            .last_use_pos = last_use_pos,
            .first_local_access = first_local_access,
        }, needs_slot);
        defer spill_slots.deinit(self.allocator);
        var spill_count = spill_slots.count;
        const idx_a = spill_count;
        if (needs_str_concat_a) spill_count += 1;
        const idx_bg = spill_count;
        if (needs_str_concat_b_gc) spill_count += 1;
        for (f.insts.items) |inst| {
            if (inst.dead or locs[inst.id] != .spill) continue;
            if (spill_slots.slot_of[inst.id] != gc_slots.NO_SLOT) {
                locs[inst.id] = .{ .spill = @intCast(spill_slots.slot_of[inst.id]) };
            } else {
                locs[inst.id] = .{ .spill = @intCast(spill_count) };
                spill_count += 1;
            }
        }
        const idx_br = spill_count;
        if (needs_str_concat_b_raw) spill_count += 1;

        // Convert spill slot indices into negative rbp (or rsp in SysV red-zone!) offsets
        // and record per-safepoint live GC root intervals (failing closed past 64 GC spill slots).
        var gc_reg_bitmap: u32 = 0;
        var gc_slot_bitmap: u64 = 0;
        var gc_init_slot_bitmap: u64 = 0;
        var gc_intervals_list: std.ArrayListUnmanaged(GcRootInterval) = .empty;
        errdefer gc_intervals_list.deinit(self.allocator);
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            const iv_start: u32 = if (inst.op == .alloc_local and first_local_access[inst.id] < std.math.maxInt(u32))
                first_local_access[inst.id]
            else
                def_pos[inst.id];
            const iv_end: u32 = @max(iv_start, last_use_pos[inst.id]);
            if (inst.ty.isGcTraced() and locs[inst.id] == .reg) {
                for (CALLEE_REGS, 0..) |cr, ci| {
                    if (cr == locs[inst.id].reg) {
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
            }
            if (locs[inst.id] == .spill) {
                const idx_u: usize = @intCast(locs[inst.id].spill);
                if (inst.ty.isGcTraced()) {
                    if (idx_u >= 64) return error.TooManyGcSpillSlots;
                    gc_slot_bitmap |= (@as(u64, 1) << @intCast(idx_u));
                    gc_init_slot_bitmap |= (@as(u64, 1) << @intCast(idx_u));
                    try gc_intervals_list.append(self.allocator, .{
                        .start = iv_start,
                        .end = iv_end,
                        .is_reg = false,
                        .bit_idx = @intCast(idx_u),
                    });
                }
                locs[inst.id] = .{ .spill = -@as(i32, @intCast((next_callee + idx_u + 1) * 8)) };
            }
        }

        // `.str_concat` slots are fixed for the whole function so `rsp` never shifts mid-function.
        var str_concat_a_off: i32 = 0;
        var str_concat_a_slot_idx: u6 = 0;
        var str_concat_b_gc_off: i32 = 0;
        var str_concat_b_gc_slot_idx: u6 = 0;
        var str_concat_b_raw_off: i32 = 0;
        if (needs_str_concat_a) {
            if (idx_a >= 64) return error.TooManyGcSpillSlots;
            str_concat_a_slot_idx = @intCast(idx_a);
            str_concat_a_off = -@as(i32, @intCast((next_callee + idx_a + 1) * 8));
            gc_init_slot_bitmap |= (@as(u64, 1) << str_concat_a_slot_idx);
        }
        if (needs_str_concat_b_gc) {
            if (idx_bg >= 64) return error.TooManyGcSpillSlots;
            str_concat_b_gc_slot_idx = @intCast(idx_bg);
            str_concat_b_gc_off = -@as(i32, @intCast((next_callee + idx_bg + 1) * 8));
            gc_init_slot_bitmap |= (@as(u64, 1) << str_concat_b_gc_slot_idx);
        }
        if (needs_str_concat_b_raw) {
            str_concat_b_raw_off = -@as(i32, @intCast((next_callee + idx_br + 1) * 8));
        }

        const gc_intervals = try gc_intervals_list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(gc_intervals);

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
        // SysV 128-byte Red-Zone leaf frame: zero `push rbp; sub rsp; ...; pop rbp` overhead!
        const use_red_zone = (self.abi == .sysv and !has_calls and !has_stack_params and next_callee == 0 and spill_bytes > 0 and spill_bytes <= 128);
        const total_below_rbp: u32 = if (use_red_zone) 0 else std.mem.alignForward(u32, callee_bytes + spill_bytes + shadow + outgoing_bytes, 16);
        const sub_rsp_bytes: u32 = if (total_below_rbp > callee_bytes) total_below_rbp - callee_bytes else 0;
        const has_frame = !use_red_zone and (has_calls or has_stack_params or next_callee > 0 or sub_rsp_bytes > 0);
        const total_frame_bytes: u32 = if (has_frame) 8 + callee_bytes + sub_rsp_bytes else 0;

        return .{
            .locs = locs,
            .def_pos = def_pos,
            .gc_intervals = gc_intervals,
            .fused_cmp = fused_cmp,
            .fused_shift = fused_shift,
            .fused_tst = fused_tst,
            .fused_ror = fused_ror,
            .fused_sext = fused_sext,
            .tail_call = tail_call,
            .tail_ret = tail_ret,
            .use_count = use_count,
            .used_callee_count = next_callee,
            .has_calls = has_calls,
            .has_stack_params = has_stack_params,
            .use_red_zone = use_red_zone,
            .sub_rsp_bytes = sub_rsp_bytes,
            .total_frame_bytes = total_frame_bytes,
            .gc_reg_bitmap = gc_reg_bitmap,
            .gc_slot_bitmap = gc_slot_bitmap,
            .gc_init_slot_bitmap = gc_init_slot_bitmap,
            .str_concat_a_off = str_concat_a_off,
            .str_concat_a_slot_idx = str_concat_a_slot_idx,
            .str_concat_b_gc_off = str_concat_b_gc_off,
            .str_concat_b_gc_slot_idx = str_concat_b_gc_slot_idx,
            .str_concat_b_raw_off = str_concat_b_raw_off,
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

    fn spillBase(plan: *const RegPlan) x64.Register {
        return if (plan.use_red_zone) .rsp else .rbp;
    }

    fn emitRexXmm(self: *X64SsaBackend, w: bool, reg_hi: bool, rm_hi: bool) !void {
        const rex: u8 = 0x40 | (if (w) @as(u8, 0x08) else 0) | (if (reg_hi) @as(u8, 0x04) else 0) | (if (rm_hi) @as(u8, 0x01) else 0);
        if (rex != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex);
    }

    /// The low 3 bits of an XMM number, for a ModRM field. The 4th bit goes in the REX prefix:
    /// left in, it changes the neighbouring ModRM field, so `movapd xmm0, xmm9` writes xmm1.
    fn xmmLow3(x: u4) u8 {
        return x & 7;
    }

    fn emitMovapdXmmXmm(self: *X64SsaBackend, dst: u4, src: u4) !void {
        if (dst == src) return;
        try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
        try self.emitRexXmm(false, dst >= 8, src >= 8);
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x28, 0xC0 | (xmmLow3(dst) << 3) | xmmLow3(src) });
    }

    fn emitXorpdXmm(self: *X64SsaBackend, dst: u4) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
        try self.emitRexXmm(false, dst >= 8, dst >= 8);
        const r3 = xmmLow3(dst);
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x57, 0xC0 | (r3 << 3) | r3 });
    }

    fn emitMovqGprToXmm(self: *X64SsaBackend, dst: u4, src: x64.Register) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
        try self.emitRexXmm(true, dst >= 8, src.needsRexPrefix());
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x6E, 0xC0 | (xmmLow3(dst) << 3) | src.encodeModRM() });
    }

    fn emitMovqXmmToGpr(self: *X64SsaBackend, dst: x64.Register, src: u4) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
        try self.emitRexXmm(true, src >= 8, dst.needsRexPrefix());
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x7E, 0xC0 | (xmmLow3(src) << 3) | dst.encodeModRM() });
    }

    fn emitSse2SdOp(self: *X64SsaBackend, opc: u8, dst: u4, src: u4) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
        try self.emitRexXmm(false, dst >= 8, src >= 8);
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, opc, 0xC0 | (xmmLow3(dst) << 3) | xmmLow3(src) });
    }

    fn emitRoundsd(self: *X64SsaBackend, dst: u4, src: u4, mode: u8) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
        try self.emitRexXmm(false, dst >= 8, src >= 8);
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x3A, 0x0B, 0xC0 | (xmmLow3(dst) << 3) | xmmLow3(src), mode });
    }

    /// Direct `movsd xmm, [rbp/rsp + disp]` (avoids bouncing spilled floats through `.rax`).
    fn emitMovsdXmmMem(self: *X64SsaBackend, dst: u4, base: x64.Register, disp: i32) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
        try self.emitRexXmm(false, dst >= 8, base.needsRexPrefix());
        const reg_bits: u8 = xmmLow3(dst) << 3;
        const rm_bits: u8 = base.encodeModRM();
        if (disp >= -128 and disp <= 127) {
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x10, 0x40 | reg_bits | rm_bits });
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            try self.asm_buf.code.append(self.asm_buf.allocator, @bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x10, 0x80 | reg_bits | rm_bits });
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            var buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &buf, disp, .little);
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &buf);
        }
    }

    /// Direct `movsd [rbp/rsp + disp], xmm` (avoids bouncing spilled floats through `.rax`).
    fn emitMovsdMemXmm(self: *X64SsaBackend, base: x64.Register, disp: i32, src: u4) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
        try self.emitRexXmm(false, src >= 8, base.needsRexPrefix());
        const reg_bits: u8 = xmmLow3(src) << 3;
        const rm_bits: u8 = base.encodeModRM();
        if (disp >= -128 and disp <= 127) {
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x11, 0x40 | reg_bits | rm_bits });
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            try self.asm_buf.code.append(self.asm_buf.allocator, @bitCast(@as(i8, @intCast(disp))));
        } else {
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x11, 0x80 | reg_bits | rm_bits });
            if (base == .rsp or base == .r12) try self.asm_buf.code.append(self.asm_buf.allocator, 0x24);
            var buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &buf, disp, .little);
            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &buf);
        }
    }

    fn loadValToXmm(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, tmp: u4) !u4 {
        if (id == ir.NONE_VAL or id >= plan.locs.len) {
            try self.emitXorpdXmm(tmp);
            return tmp;
        }
        switch (plan.locs[id]) {
            .xmm_reg => |x| return x,
            .reg => |r| {
                try self.emitMovqGprToXmm(tmp, r);
                return tmp;
            },
            .spill => |off| {
                try self.emitMovsdXmmMem(tmp, spillBase(plan), off);
                return tmp;
            },
            .inline_const => |imm| {
                if (imm == 0) {
                    try self.emitXorpdXmm(tmp);
                } else {
                    try self.emitLoadImm64(.rax, imm, false);
                    try self.emitMovqGprToXmm(tmp, .rax);
                }
                return tmp;
            },
            .none => {
                try self.emitXorpdXmm(tmp);
                return tmp;
            },
        }
    }

    fn storeXmmToVal(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, src: u4) !void {
        if (id == ir.NONE_VAL or id >= plan.locs.len) return;
        switch (plan.locs[id]) {
            .xmm_reg => |x| try self.emitMovapdXmmXmm(x, src),
            .reg => |r| try self.emitMovqXmmToGpr(r, src),
            .spill => |off| {
                try self.emitMovsdMemXmm(spillBase(plan), off, src);
            },
            .inline_const, .none => {},
        }
    }

    fn loadValToReg(self: *X64SsaBackend, plan: *const RegPlan, id: ir.ValueId, tmp: x64.Register) !x64.Register {
        if (id == ir.NONE_VAL or id >= plan.locs.len) {
            try self.asm_buf.xorReg32Reg32(tmp, tmp);
            return tmp;
        }
        switch (plan.locs[id]) {
            .reg => |r| return r,
            .xmm_reg => |x| {
                try self.emitMovqXmmToGpr(tmp, x);
                return tmp;
            },
            .spill => |off| {
                try self.asm_buf.movRegMem(tmp, spillBase(plan), off);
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
            .xmm_reg => |x| {
                try self.emitMovqXmmToGpr(tmp, x);
                return tmp;
            },
            .spill => |off| {
                try self.asm_buf.movRegMem(tmp, spillBase(plan), off);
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
            .xmm_reg => |x| try self.emitMovqGprToXmm(x, src),
            .spill => |off| try self.asm_buf.movMemReg(spillBase(plan), off, src),
            .inline_const, .none => {},
        }
    }

    fn jccShortOpcode(cond: JmpCond) u8 {
        return switch (cond) {
            .eq => 0x74,
            .ne => 0x75,
            .lt => 0x7C,
            .le => 0x7E,
            .gt => 0x7F,
            .ge => 0x7D,
        };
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
        if (plan.use_red_zone or (!plan.has_calls and !plan.has_stack_params and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0)) return;
        try self.asm_buf.pushReg(.rbp);
        try self.asm_buf.movRegReg(.rbp, .rsp);
        for (0..plan.used_callee_count) |i| {
            try self.asm_buf.pushReg(CALLEE_REGS[i]);
        }
        if (plan.sub_rsp_bytes > 0) {
            if (self.format == .coff and plan.sub_rsp_bytes > 4096) {
                // Windows x64 requires touching each 4 KB stack guard page downward (inline `__chkstk`).
                var rem = plan.sub_rsp_bytes;
                while (rem > 4096) : (rem -= 4096) {
                    try self.asm_buf.subRegImm32(.rsp, 4096);
                    // test dword ptr [rsp], eax -> 85 04 24
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x85, 0x04, 0x24 });
                }
                if (rem <= 127) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xEC, @intCast(rem) });
                } else {
                    try self.asm_buf.subRegImm32(.rsp, @intCast(rem));
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x85, 0x04, 0x24 });
            } else if (plan.sub_rsp_bytes <= 127) {
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xEC, @intCast(plan.sub_rsp_bytes) });
            } else {
                try self.asm_buf.subRegImm32(.rsp, @intCast(plan.sub_rsp_bytes));
            }
        }
        // Zero-initialize all GC-traced spill slots in the prologue so safepoints never observe stack garbage.
        if (plan.gc_init_slot_bitmap != 0) {
            try self.asm_buf.xorReg32Reg32(.rax, .rax);
            var mask = plan.gc_init_slot_bitmap;
            while (mask != 0) {
                const bit: usize = @ctz(mask);
                mask &= mask - 1;
                const off: i32 = -@as(i32, @intCast((plan.used_callee_count + bit + 1) * 8));
                try self.asm_buf.movMemReg(.rbp, off, .rax);
            }
        }
    }

    fn emitEpilogueNoRet(self: *X64SsaBackend, plan: *const RegPlan) !void {
        if (plan.use_red_zone or (!plan.has_calls and !plan.has_stack_params and plan.used_callee_count == 0 and plan.sub_rsp_bytes == 0)) return;
        if (plan.sub_rsp_bytes > 0) {
            if (plan.sub_rsp_bytes <= 127) {
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xC4, @intCast(plan.sub_rsp_bytes) });
            } else {
                try self.asm_buf.addRegImm32(.rsp, @intCast(plan.sub_rsp_bytes));
            }
        }
        var i: usize = plan.used_callee_count;
        while (i > 0) {
            i -= 1;
            try self.asm_buf.popReg(CALLEE_REGS[i]);
        }
        try self.asm_buf.popReg(.rbp);
    }

    fn emitEpilogue(self: *X64SsaBackend, plan: *const RegPlan) !void {
        try self.emitEpilogueNoRet(plan);
        try self.asm_buf.ret();
    }

    fn emitCallSymbol(self: *X64SsaBackend, sym: []const u8) !usize {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xE8);
        const rel_pos = self.asm_buf.code.items.len;
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
        const next_ip = self.asm_buf.code.items.len;
        const sym_dup = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(sym_dup);
        try self.pending_calls.append(self.allocator, .{
            .rel32_pos = rel_pos,
            .next_ip = next_ip,
            .symbol = sym_dup,
            .is_tail = false,
        });
        try self.recordStackMap();
        return next_ip;
    }

    /// Record a `.home_stackmaps` entry for the call just emitted, naming only the GC values live
    /// across it (at `cur_inst_pos`). A dead value's register or slot may hold a stale pointer.
    fn recordStackMap(self: *X64SsaBackend) !void {
        const plan = self.active_plan orelse return;
        var live_regs: u32 = 0;
        var live_slots: u64 = self.extra_gc_slot_bitmap;
        const call_pos = self.cur_inst_pos;
        for (plan.gc_intervals) |iv| {
            if (iv.start < call_pos and iv.end >= call_pos) {
                if (iv.is_reg) {
                    live_regs |= (@as(u32, 1) << @intCast(iv.bit_idx));
                } else {
                    live_slots |= (@as(u64, 1) << @intCast(iv.bit_idx));
                }
            }
        }
        try self.stackmaps.append(self.allocator, .{
            .return_pc = @intCast(self.asm_buf.code.items.len),
            .frame_size = plan.total_frame_bytes,
            .reg_bitmap = live_regs,
            .stack_slot_bitmap = live_slots,
        });
    }

    fn emitTailCallSymbol(self: *X64SsaBackend, sym: []const u8) !void {
        try self.asm_buf.code.append(self.asm_buf.allocator, 0xE9); // jmp rel32
        const rel_pos = self.asm_buf.code.items.len;
        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0, 0, 0, 0 });
        const next_ip = self.asm_buf.code.items.len;
        const sym_dup = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(sym_dup);
        try self.pending_calls.append(self.allocator, .{
            .rel32_pos = rel_pos,
            .next_ip = next_ip,
            .symbol = sym_dup,
            .is_tail = true,
        });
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
        self.extra_gc_slot_bitmap = 0;
        defer {
            self.active_plan = null;
            self.cur_inst_pos = 0;
            self.extra_gc_slot_bitmap = 0;
        }

        try self.emitPrologue(&plan);

        var block_offsets = try self.allocator.alloc(usize, f.blocks.items.len);
        defer self.allocator.free(block_offsets);
        @memset(block_offsets, 0);
        var block_emitted = try self.allocator.alloc(bool, f.blocks.items.len);
        defer self.allocator.free(block_emitted);
        @memset(block_emitted, false);

        var branches: std.ArrayListUnmanaged(PendingBranch) = .empty;
        defer branches.deinit(self.allocator);

        for (plan.emit_order, 0..) |bid, order_idx| {
            const blk = &f.blocks.items[bid];
            block_offsets[bid] = self.asm_buf.code.items.len;
            block_emitted[bid] = true;
            const next_bid: ?ir.BlockId = if (order_idx + 1 < plan.emit_order.len) plan.emit_order[order_idx + 1] else null;
            for (blk.insts.items) |iid| {
                const inst = f.insts.items[iid];
                if (inst.dead) continue;
                self.cur_inst_pos = plan.def_pos[iid];
                try self.emitInst(f, mod, &plan, inst, next_bid, block_offsets, block_emitted, &branches);
            }
        }

        for (branches.items) |br| {
            const target_off = block_offsets[br.target_bb];
            const delta: i32 = @intCast(@as(i64, @intCast(target_off)) - @as(i64, @intCast(br.next_ip)));
            std.mem.writeInt(i32, self.asm_buf.code.items[br.rel32_pos..][0..4], delta, .little);
        }

        const end_pos = self.asm_buf.code.items.len;
        const sym_name = try self.allocator.dupe(u8, f.name);
        errdefer self.allocator.free(sym_name);
        try self.symbols.append(self.allocator, .{
            .name = sym_name,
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
        // Pass 2: populate register arguments using parallel-move resolution so live ABI
        // registers (e.g., `swap(a, b) => target(b, a)` tail calls) are never clobbered.
        const GprMove = struct { dst: x64.Register, src: x64.Register, done: bool };
        const XmmMove = struct { dst: u4, src: u4, done: bool };
        const DeferredLoad = struct { av: ir.ValueId, is_fp: bool, dst_gpr: x64.Register, dst_xmm: u4 };

        var gpr_moves: [10]GprMove = undefined;
        var n_gpr_moves: usize = 0;
        var xmm_moves: [8]XmmMove = undefined;
        var n_xmm_moves: usize = 0;
        var deferred: [14]DeferredLoad = undefined;
        var n_deferred: usize = 0;

        // First move any `.f64_t` args currently held in a GPR into their target XMM register
        // if that target XMM is not needed by another XMM-resident arg; otherwise defer.
        gpr_idx = 0;
        fp_idx = 0;
        for (args, 0..) |av, ai| {
            if (f.insts.items[av].ty == .f64_t) {
                const slot_fp = if (self.abi == .win64) ai else fp_idx;
                if (slot_fp < max_fp) {
                    const dst_x: u4 = @intCast(slot_fp);
                    switch (plan.locs[av]) {
                        .xmm_reg => |src_x| {
                            if (src_x != dst_x) {
                                xmm_moves[n_xmm_moves] = .{ .dst = dst_x, .src = src_x, .done = false };
                                n_xmm_moves += 1;
                            }
                        },
                        else => {
                            deferred[n_deferred] = .{ .av = av, .is_fp = true, .dst_gpr = .rax, .dst_xmm = dst_x };
                            n_deferred += 1;
                        },
                    }
                    fp_idx += 1;
                }
            } else {
                const slot_g = if (self.abi == .win64) ai else gpr_idx;
                if (slot_g < max_gpr) {
                    const target_r = self.argReg(slot_g);
                    switch (plan.locs[av]) {
                        .reg => |src_r| {
                            if (src_r != target_r) {
                                gpr_moves[n_gpr_moves] = .{ .dst = target_r, .src = src_r, .done = false };
                                n_gpr_moves += 1;
                            }
                        },
                        else => {
                            deferred[n_deferred] = .{ .av = av, .is_fp = false, .dst_gpr = target_r, .dst_xmm = 0 };
                            n_deferred += 1;
                        },
                    }
                    gpr_idx += 1;
                }
            }
        }

        // Stage non-FP arguments currently residing in `.xmm_reg` before `xmm_moves`
        // overwrites `xmm0..xmm7`. Exclude `.rax` from staging so the GPR parallel-move
        // cycle breaker (`.rax`) never clobbers a staged argument.
        var live_gpr_mask: u16 = 0;
        for (gpr_moves[0..n_gpr_moves]) |m| live_gpr_mask |= (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(m.src))));
        for (deferred[0..n_deferred]) |d| {
            if (d.av != ir.NONE_VAL and plan.locs[d.av] == .reg) {
                live_gpr_mask |= (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(plan.locs[d.av].reg))));
            }
        }
        const sysv_stage_gprs = [_]x64.Register{ .r10, .r11, .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
        const win64_stage_gprs = [_]x64.Register{ .r10, .r11, .rcx, .rdx, .r8, .r9 };
        const stage_gprs: []const x64.Register = if (self.abi == .win64) &win64_stage_gprs else &sysv_stage_gprs;
        var next_fallback_xmm: u4 = if (self.abi == .win64) 5 else 9;
        var fallback_xmm_map: [14]?u4 = @splat(null);
        for (deferred[0..n_deferred], 0..) |*d, di| {
            if (d.av != ir.NONE_VAL and !d.is_fp and plan.locs[d.av] == .xmm_reg) {
                var stage_r: ?x64.Register = null;
                if (d.dst_gpr != .rax and (live_gpr_mask & (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(d.dst_gpr))))) == 0) {
                    stage_r = d.dst_gpr;
                } else {
                    for (stage_gprs) |cand| {
                        if ((live_gpr_mask & (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(cand))))) == 0) {
                            stage_r = cand;
                            break;
                        }
                    }
                }
                if (stage_r) |target_r| {
                    const loaded = try self.loadValToReg(plan, d.av, target_r);
                    if (loaded != target_r) try self.asm_buf.movRegReg(target_r, loaded);
                    live_gpr_mask |= (@as(u16, 1) << @as(u4, @intCast(@intFromEnum(target_r))));
                    if (target_r != d.dst_gpr) {
                        gpr_moves[n_gpr_moves] = .{ .dst = d.dst_gpr, .src = target_r, .done = false };
                        n_gpr_moves += 1;
                    }
                    d.av = ir.NONE_VAL;
                } else {
                    // All caller-saved non-rax GPRs are live sources: stage into an untouched caller-saved XMM (xmm9..15 on SysV).
                    const saved_x = next_fallback_xmm;
                    next_fallback_xmm += 1;
                    try self.emitMovapdXmmXmm(saved_x, plan.locs[d.av].xmm_reg);
                    fallback_xmm_map[di] = saved_x;
                }
            }
        }

        // Resolve XMM register-to-register parallel moves using a caller-saved non-arg scratch XMM.
        const fp_scratch: u4 = if (self.abi == .win64) 4 else 8;
        var rem_xmm = n_xmm_moves;
        while (rem_xmm > 0) {
            var progressed = false;
            for (xmm_moves[0..n_xmm_moves]) |*m| {
                if (m.done) continue;
                var dst_needed = false;
                for (xmm_moves[0..n_xmm_moves]) |other| {
                    if (!other.done and other.src == m.dst) {
                        dst_needed = true;
                        break;
                    }
                }
                if (!dst_needed) {
                    try self.emitMovapdXmmXmm(m.dst, m.src);
                    m.done = true;
                    rem_xmm -= 1;
                    progressed = true;
                }
            }
            if (!progressed) {
                for (xmm_moves[0..n_xmm_moves]) |*m| {
                    if (!m.done) {
                        const saved = m.src;
                        try self.emitMovapdXmmXmm(fp_scratch, saved);
                        for (xmm_moves[0..n_xmm_moves]) |*other| {
                            if (!other.done and other.src == saved) other.src = fp_scratch;
                        }
                        break;
                    }
                }
            }
        }

        // Load any FP args residing in GPRs before GPR parallel moves might overwrite those GPRs.
        for (deferred[0..n_deferred]) |*d| {
            if (d.is_fp and plan.locs[d.av] == .reg) {
                const xa = try self.loadValToXmm(plan, d.av, d.dst_xmm);
                if (xa != d.dst_xmm) try self.emitMovapdXmmXmm(d.dst_xmm, xa);
                d.av = ir.NONE_VAL;
            }
        }

        // Resolve GPR register-to-register parallel moves using `.rax` (never an ABI arg register).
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
                        try self.asm_buf.movRegReg(.rax, saved);
                        for (gpr_moves[0..n_gpr_moves]) |*other| {
                            if (!other.done and other.src == saved) other.src = .rax;
                        }
                        break;
                    }
                }
            }
        }

        // Finally load remaining spilled / inline-const arguments directly into their ABI registers.
        for (deferred[0..n_deferred], 0..) |d, di| {
            if (d.av == ir.NONE_VAL) continue;
            if (d.is_fp) {
                const xa = try self.loadValToXmm(plan, d.av, d.dst_xmm);
                if (xa != d.dst_xmm) try self.emitMovapdXmmXmm(d.dst_xmm, xa);
            } else if (fallback_xmm_map[di]) |saved_x| {
                try self.emitMovqXmmToGpr(d.dst_gpr, saved_x);
            } else {
                const ar = try self.loadValToReg(plan, d.av, d.dst_gpr);
                if (ar != d.dst_gpr) try self.asm_buf.movRegReg(d.dst_gpr, ar);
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
        block_offsets: []const usize,
        block_emitted: []const bool,
        branches: *std.ArrayListUnmanaged(PendingBranch),
    ) !void {
        if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id] or plan.fused_ror[inst.id] or plan.fused_sext[inst.id]) return;
        switch (inst.op) {
            .param => {
                if (plan.locs[inst.id] == .none) return;
                const pidx: usize = @intCast(inst.imm_i64);
                const max_fp: usize = if (self.abi == .win64) 4 else 8;
                const max_gpr: usize = if (self.abi == .win64) 4 else 6;
                if (inst.ty == .f64_t) {
                    const fp_i = self.abiIndexForParam(f, pidx, true);
                    if (fp_i < max_fp) {
                        try self.storeXmmToVal(plan, inst.id, @intCast(fp_i));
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
                const bits: u64 = @bitCast(inst.imm_f64);
                if (plan.locs[inst.id] == .xmm_reg) {
                    const dst_x = plan.locs[inst.id].xmm_reg;
                    if (bits == 0) {
                        try self.emitXorpdXmm(dst_x); // 4-byte `xorpd xmm, xmm`!
                    } else {
                        try self.asm_buf.movRegImm64(.rax, @bitCast(bits));
                        try self.emitMovqGprToXmm(dst_x, .rax);
                    }
                    return;
                }
                if (bits == 0 and plan.locs[inst.id] == .spill) {
                    // Single-instruction direct immediate zero store to spill slot!
                    try self.emitMovMemImm32(spillBase(plan), plan.locs[inst.id].spill, 0);
                    return;
                }
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                if (bits == 0) {
                    try self.asm_buf.xorReg32Reg32(dst, dst);
                } else {
                    try self.asm_buf.movRegImm64(dst, @bitCast(bits));
                }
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
                if (plan.locs[inst.id] == .xmm_reg) {
                    try self.emitXorpdXmm(plan.locs[inst.id].xmm_reg);
                    return;
                }
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.xorReg32Reg32(dst, dst);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .load_local => {
                if (plan.locs[inst.id] == .none) return;
                if (std.meta.eql(plan.locs[inst.id], plan.locs[inst.a])) return;
                if (plan.locs[inst.id] == .xmm_reg or plan.locs[inst.a] == .xmm_reg) {
                    const xa = try self.loadValToXmm(plan, inst.a, 0);
                    try self.storeXmmToVal(plan, inst.id, xa);
                    return;
                }
                const src = try self.loadValToReg(plan, inst.a, .rax);
                try self.storeRegToVal(plan, inst.id, src);
            },
            .store_local => {
                if (plan.locs[inst.a] == .xmm_reg or (inst.b < plan.locs.len and plan.locs[inst.b] == .xmm_reg)) {
                    const xb = try self.loadValToXmm(plan, inst.b, 0);
                    try self.storeXmmToVal(plan, inst.a, xb);
                    return;
                }
                if (plan.locs[inst.b] == .inline_const) {
                    const imm = plan.locs[inst.b].inline_const;
                    if (plan.locs[inst.a] == .spill and fitsI32(imm)) {
                        // Single-instruction direct `mov qword ptr [spillBase + off], imm32`!
                        try self.emitMovMemImm32(spillBase(plan), plan.locs[inst.a].spill, @intCast(imm));
                        return;
                    }
                    const dst: x64.Register = if (plan.locs[inst.a] == .reg) plan.locs[inst.a].reg else .rax;
                    try self.emitLoadImm64(dst, imm, false);
                    try self.storeRegToVal(plan, inst.a, dst);
                } else {
                    const src = try self.loadValToReg(plan, inst.b, .rax);
                    try self.storeRegToVal(plan, inst.a, src);
                }
            },
            .add_i64, .sub_i64, .mul_i64, .bit_and, .bit_or, .bit_xor, .shl, .shr => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                // Fused 64-bit rotate-right `(x >>> k) | (x << (64 - k))` -> single `ROR r64, imm8`!
                if (inst.op == .bit_or and inst.a != ir.NONE_VAL and inst.b != ir.NONE_VAL and plan.fused_ror[inst.a] and plan.fused_ror[inst.b]) {
                    const sa = f.insts.items[inst.a];
                    const sb = f.insts.items[inst.b];
                    const ushr_i = if (sa.op == .ushr) sa else sb;
                    const k: u8 = @intCast(f.insts.items[ushr_i.b].imm_i64);
                    const rx = try self.loadValToReg(plan, ushr_i.a, dst);
                    if (rx != dst) try self.asm_buf.movRegReg(dst, rx);
                    const rex: u8 = if (dst.needsRexPrefix()) 0x49 else 0x48;
                    if (k == 1) {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xC8 | dst.encodeModRM() });
                    } else {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xC1, 0xC8 | dst.encodeModRM(), k });
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                // Fused sign-extension `(x << 32|48|56) >> 32|48|56` -> single `MOVSXD`/`MOVSX`!
                if (inst.op == .shr and inst.a != ir.NONE_VAL and plan.fused_sext[inst.a]) {
                    const shl_i = f.insts.items[inst.a];
                    const amt = f.insts.items[inst.b].imm_i64;
                    const rx = try self.loadValToReg(plan, shl_i.a, .rax);
                    const rex: u8 = 0x48 | (if (dst.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (rx.needsRexPrefix()) @as(u8, 0x01) else 0);
                    const modrm: u8 = 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | rx.encodeModRM();
                    if (amt == 32) {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x63, modrm }); // movsxd dst, rx32
                    } else if (amt == 48) {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, 0xBF, modrm }); // movsx dst, rx16
                    } else {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, 0xBE, modrm }); // movsx dst, rx8
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                // Fused 3-operand scaled `LEA dst, [ra + rb*scale]` for `add_i64(a, shl(b, 1|2|3))` or `add_i64(a, mul_i64(b, 2|4|8))`!
                if (inst.op == .add_i64 and ((inst.b != ir.NONE_VAL and plan.fused_shift[inst.b]) or (inst.a != ir.NONE_VAL and plan.fused_shift[inst.a]))) {
                    const b_is_s = (inst.b != ir.NONE_VAL and plan.fused_shift[inst.b]);
                    const sh_i = f.insts.items[if (b_is_s) inst.b else inst.a];
                    const base_id = if (b_is_s) inst.a else inst.b;
                    const s_val = f.insts.items[sh_i.b].imm_i64;
                    const scale: x64.Assembler.SibScale = if (sh_i.op == .mul_i64)
                        (if (s_val == 2) .two else if (s_val == 4) .four else .eight)
                    else
                        (if (s_val == 1) .two else if (s_val == 2) .four else .eight);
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
                    if ((inst.op == .mul_i64 and imm == 2 or inst.op == .shl and imm == 1) and ra != work and ra != .rsp) {
                        try self.asm_buf.leaRegMemSib(work, ra, ra, .one, 0);
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    // Non-destructive zero-extension masks:
                    //   `x & 0xFF` -> `movzbq work, ra8`, `x & 0xFFFF` -> `movzwq work, ra16`,
                    //   `x & 0xFFFF_FFFF` -> 32-bit `mov work32, ra32` (implicit zero-extend to 64-bit!).
                    if (inst.op == .bit_and and (imm == 0xFF or imm == 0xFFFF or imm == 0xFFFF_FFFF)) {
                        if (imm == 0xFFFF_FFFF) {
                            const rex: u8 = 0x40 | (if (ra.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (work.needsRexPrefix()) @as(u8, 0x01) else 0);
                            const modrm: u8 = 0xC0 | (@as(u8, ra.encodeModRM()) << 3) | work.encodeModRM();
                            if (rex != 0x40) {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x89, modrm });
                            } else {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x89, modrm });
                            }
                        } else {
                            const rex: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (ra.needsRexPrefix()) @as(u8, 0x01) else 0);
                            const modrm: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | ra.encodeModRM();
                            const op2: u8 = if (imm == 0xFF) 0xB6 else 0xB7;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, op2, modrm });
                        }
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (inst.op == .mul_i64 and ra != .rsp and (imm == 3 or imm == 5 or imm == 9)) {
                        const scale: x64.Assembler.SibScale = if (imm == 3) .two else if (imm == 5) .four else .eight;
                        try self.asm_buf.leaRegMemSib(work, ra, ra, scale, 0);
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    // Non-destructive 3-operand `IMUL work, ra, imm8/imm32` (zero `mov work, ra`, compact 4-byte `imm8`!).
                    if (inst.op == .mul_i64 and fitsI32(imm) and imm != 0 and imm != 1 and imm != -1) {
                        // Skip power-of-2 & shifted-LEA constants handled by faster 1-cycle shift/LEA paths below.
                        const is_pos_p2 = (imm > 0 and ((@as(u64, @intCast(imm)) & (@as(u64, @intCast(imm)) - 1)) == 0));
                        const is_neg_p2 = (imm < 0 and ((@as(u64, @bitCast(-%imm)) & (@as(u64, @bitCast(-%imm)) - 1)) == 0));
                        const is_sh_lea = (imm > 0 and blk_sl: {
                            const u: u64 = @intCast(imm);
                            const tz: u6 = @intCast(@ctz(u));
                            const odd = u >> tz;
                            break :blk_sl (tz >= 1 and (odd == 3 or odd == 5 or odd == 9));
                        });
                        if (!is_pos_p2 and !is_neg_p2 and !is_sh_lea) {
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
                    }
                    // 2-instruction `LEA + SHL` for `(3|5|9) * 2^b` (`6, 10, 12, 18, 20, 24, 36, 40, 48, 72, ...`, 2 cycles vs 3-cycle `imul`!)
                    if (inst.op == .mul_i64 and ra != .rsp and imm >= 6) {
                        const u_m: u64 = @intCast(imm);
                        const tz_m: u6 = @intCast(@ctz(u_m));
                        if (tz_m >= 1) {
                            const odd_m = u_m >> tz_m;
                            if (odd_m == 3 or odd_m == 5 or odd_m == 9) {
                                const scale: x64.Assembler.SibScale = if (odd_m == 3) .two else if (odd_m == 5) .four else .eight;
                                try self.asm_buf.leaRegMemSib(work, ra, ra, scale, 0);
                                if (tz_m == 1) {
                                    const rex_s: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_s, 0xD1, 0xE0 | work.encodeModRM() });
                                } else {
                                    try self.asm_buf.shlRegImm8(work, tz_m);
                                }
                                try self.storeRegToVal(plan, inst.id, work);
                                return;
                            }
                        }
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
                    if (inst.op == .mul_i64 and imm < -1 and ((@as(u64, @bitCast(-%imm)) & (@as(u64, @bitCast(-%imm)) - 1)) == 0)) {
                        const k: u8 = @intCast(@ctz(@as(u64, @bitCast(-%imm))));
                        if (k >= 1 and k <= 63) {
                            if (k == 1) {
                                const rex: u8 = if (work.needsRexPrefix()) 0x49 else 0x48;
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xE0 | work.encodeModRM() });
                            } else {
                                try self.asm_buf.shlRegImm8(work, k);
                            }
                            try self.asm_buf.negReg(work);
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
                if (plan.fused_shift[inst.id] or plan.fused_tst[inst.id] or plan.fused_ror[inst.id] or plan.fused_sext[inst.id]) return;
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
                // Signed power-of-2 & Granlund-Montgomery magic-multiplier div/mod for ALL `|imm| >= 2` (zero `#DE` branches, zero `idiv`!)
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    if (imm != std.math.minInt(i64) and (imm >= 2 or imm <= -2)) {
                        const neg_div = (imm < 0 and inst.op == .div_i64);
                        const pos_d: i64 = if (imm < 0) -imm else imm;
                        const u: u64 = @intCast(pos_d);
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
                                    if (neg_div) try self.asm_buf.negReg(.rax);
                                } else {
                                    // mod = ((x + bias) & (2^k - 1)) - bias (compact imm8/imm32 AND!)
                                    const mask_u: u64 = u - 1;
                                    if (mask_u <= 127) {
                                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xE0, @intCast(mask_u) });
                                    } else if (mask_u <= 0x7FFF_FFFF) {
                                        var mb: [4]u8 = undefined;
                                        std.mem.writeInt(i32, &mb, @intCast(mask_u), .little);
                                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x25, mb[0], mb[1], mb[2], mb[3] });
                                    } else {
                                        try self.asm_buf.movRegImm64(.r10, @bitCast(mask_u));
                                        try self.asm_buf.andRegReg(.rax, .r10);
                                    }
                                    try self.asm_buf.subRegReg(.rax, .rdx);
                                }
                                try self.storeRegToVal(plan, inst.id, .rax);
                                return;
                            }
                        } else if (pos_d >= 3) {
                            // Granlund-Montgomery magic-multiplier signed 64-bit div/mod (~4-5 cycles, zero `#DE` branches, zero `idiv`!)
                            const magic = computeSignedDivMagic64(pos_d);
                            if (magic.multiplier < 0 or inst.op == .mod_i64) {
                                try self.asm_buf.movRegReg(.rcx, .rax); // preserve dividend `x`
                            }
                            try self.asm_buf.movRegImm64(.r10, magic.multiplier);
                            // 1-operand signed 128-bit multiply `imul r10` (`rdx:rax = rax * r10`)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0xF7, 0xEA });
                            if (magic.multiplier < 0) {
                                try self.asm_buf.addRegReg(.rdx, .rcx);
                            }
                            if (magic.shift == 1) {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0xD1, 0xFA }); // sar rdx, 1
                            } else if (magic.shift > 1) {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0xC1, 0xFA, magic.shift }); // sar rdx, shift
                            }
                            // q = rdx + (rdx >>> 63)
                            try self.asm_buf.movRegReg(.rax, .rdx);
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0xC1, 0xE8, 0x3F }); // shr rax, 63
                            try self.asm_buf.addRegReg(.rax, .rdx);
                            if (inst.op == .mod_i64) {
                                if (pos_d >= -128 and pos_d <= 127) {
                                    // imul r10, rax, imm8 (4C 6B D0 imm8)
                                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x4C, 0x6B, 0xD0, @bitCast(@as(i8, @intCast(pos_d))) });
                                } else if (fitsI32(pos_d)) {
                                    var ib: [4]u8 = undefined;
                                    std.mem.writeInt(i32, &ib, @intCast(pos_d), .little);
                                    // imul r10, rax, imm32 (4C 69 D0 imm32)
                                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x4C, 0x69, 0xD0, ib[0], ib[1], ib[2], ib[3] });
                                } else {
                                    try self.asm_buf.movRegImm64(.r10, pos_d);
                                    try self.asm_buf.imulRegReg(.r10, .rax);
                                }
                                try self.asm_buf.subRegReg(.rcx, .r10);
                                try self.asm_buf.movRegReg(.rax, .rcx);
                            } else if (neg_div) {
                                try self.asm_buf.negReg(.rax);
                            }
                            try self.storeRegToVal(plan, inst.id, .rax);
                            return;
                        }
                    }
                }
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                // Guard x86-64 hardware `#DE` (`SIGFPE`) on `rb == 0` and `INT64_MIN / -1`!
                //   test rb, rb; jz .zero_case
                //   cmp rb, -1; jne .do_idiv
                //   (div: neg rax; jmp .done | mod: xor edx, edx; jmp .done)
                //   .zero_case: xor eax, eax; xor edx, edx; jmp .done
                //   .do_idiv: cqo; idiv rb
                //   .done:
                try self.asm_buf.testRegReg(rb, rb);
                const jz_zero_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x74, 0x00 }); // jz rel8
                // cmp rb, -1 -> REX.W (0x48 | rb.hi) 83 /7 FF
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    if (rb.needsRexPrefix()) 0x49 else 0x48,
                    0x83,
                    0xF8 | rb.encodeModRM(),
                    0xFF,
                });
                const jne_idiv_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x75, 0x00 }); // jne rel8
                // rb == -1 fast path (safe even when rax == INT64_MIN!):
                if (inst.op == .div_i64) {
                    try self.asm_buf.negReg(.rax);
                } else {
                    try self.asm_buf.xorReg32Reg32(.rdx, .rdx);
                }
                const jmp_done1_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp rel8

                const zero_target = self.asm_buf.code.items.len;
                self.asm_buf.code.items[jz_zero_pos + 1] = @intCast(zero_target - (jz_zero_pos + 2));
                try self.asm_buf.xorReg32Reg32(.rax, .rax);
                try self.asm_buf.xorReg32Reg32(.rdx, .rdx);
                const jmp_done2_pos = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp rel8

                const idiv_target = self.asm_buf.code.items.len;
                self.asm_buf.code.items[jne_idiv_pos + 1] = @intCast(idiv_target - (jne_idiv_pos + 2));
                try self.asm_buf.cqo();
                try self.asm_buf.idivReg(rb);

                const done_target = self.asm_buf.code.items.len;
                self.asm_buf.code.items[jmp_done1_pos + 1] = @intCast(done_target - (jmp_done1_pos + 2));
                self.asm_buf.code.items[jmp_done2_pos + 1] = @intCast(done_target - (jmp_done2_pos + 2));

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
                const opc: u8 = switch (inst.op) {
                    .add_f64 => 0x58,
                    .sub_f64 => 0x5C,
                    .mul_f64 => 0x59,
                    .div_f64 => 0x5E,
                    else => unreachable,
                };
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                const xb = try self.loadValToXmm(plan, inst.b, 1);
                const work_x: u4 = if (dst_x == xb) 0 else dst_x;
                const xa = try self.loadValToXmm(plan, inst.a, work_x);
                if (xa != work_x) try self.emitMovapdXmmXmm(work_x, xa);
                try self.emitSse2SdOp(opc, work_x, xb);
                try self.storeXmmToVal(plan, inst.id, work_x);
            },
            .mod_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Call IEEE-754 `fmod` (exact on `5 % Infinity == 5`, large `x/y`, and baseline SSE2 without SSE4.1 `roundsd`).
                const xb = try self.loadValToXmm(plan, inst.b, 1);
                if (xb != 1) try self.emitMovapdXmmXmm(1, xb);
                const xa = try self.loadValToXmm(plan, inst.a, 0);
                if (xa != 0) try self.emitMovapdXmmXmm(0, xa);
                _ = try self.emitCallSymbol("fmod");
                try self.storeXmmToVal(plan, inst.id, 0);
            },
            .neg_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Zero-GPR-bounce pure-XMM sign-bit flip: `pcmpeqd xmm1, xmm1; psllq xmm1, 63; xorpd dst_x, xmm1`!
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                const xa = try self.loadValToXmm(plan, inst.a, dst_x);
                if (xa != dst_x) try self.emitMovapdXmmXmm(dst_x, xa);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x66, 0x0F, 0x76, 0xC9, // pcmpeqd xmm1, xmm1
                    0x66, 0x0F, 0x73, 0xF1, 0x3F, // psllq xmm1, 63 (0x8000000000000000)
                    0x66,
                });
                try self.emitRexXmm(false, dst_x >= 8, false);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x57, 0xC1 | (xmmLow3(dst_x) << 3) }); // xorpd dst_x, xmm1
                try self.storeXmmToVal(plan, inst.id, dst_x);
            },
            .i64_to_f64 => {
                if (plan.locs[inst.id] == .none) return;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                // cvtsi2sd xmm(dst_x), ra: F2 REX.W 0F 2A /r
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                try self.emitRexXmm(true, dst_x >= 8, ra.needsRexPrefix());
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2A, 0xC0 | (xmmLow3(dst_x) << 3) | ra.encodeModRM() });
                try self.storeXmmToVal(plan, inst.id, dst_x);
            },
            .f64_to_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const xa = try self.loadValToXmm(plan, inst.a, 0);
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                // cvttsd2si dst, xmm(xa): F2 REX.W 0F 2C /r
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                try self.emitRexXmm(true, dst.needsRexPrefix(), xa >= 8);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2C, 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | xmmLow3(xa) });
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .cmp_eq, .cmp_ne, .cmp_lt, .cmp_le, .cmp_gt, .cmp_ge => {
                const is_fp = (inst.a != ir.NONE_VAL and f.insts.items[inst.a].ty == .f64_t) or
                    (inst.b != ir.NONE_VAL and f.insts.items[inst.b].ty == .f64_t);
                if (is_fp) {
                    // Zero-GPR-bounce pure-XMM `ucomisd` directly into `dst`!
                    const xa = try self.loadValToXmm(plan, inst.a, 0);
                    const xb = try self.loadValToXmm(plan, inst.b, 1);
                    const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                    const swap_ops = (inst.op == .cmp_lt or inst.op == .cmp_le);
                    const u_lhs: u4 = if (swap_ops) xb else xa;
                    const u_rhs: u4 = if (swap_ops) xa else xb;
                    try self.asm_buf.xorReg32Reg32(dst, dst);
                    try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                    try self.emitRexXmm(false, u_lhs >= 8, u_rhs >= 8);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2E, 0xC0 | (xmmLow3(u_lhs) << 3) | xmmLow3(u_rhs) }); // ucomisd
                    const set_op: u8 = switch (inst.op) {
                        .cmp_gt, .cmp_lt => 0x97, // seta (CF=0 && ZF=0 -> false on NaN!)
                        .cmp_ge, .cmp_le => 0x93, // setae (CF=0 -> false on NaN!)
                        .cmp_eq => 0x94, // sete
                        .cmp_ne => 0x95, // setne
                        else => unreachable,
                    };
                    if (dst.needsRexPrefix() or dst.encodeModRM() >= 4) {
                        try self.asm_buf.code.append(self.asm_buf.allocator, if (dst.needsRexPrefix()) 0x41 else 0x40);
                    }
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, set_op, 0xC0 | dst.encodeModRM() });
                    if (inst.op == .cmp_eq or inst.op == .cmp_ne) {
                        // Mask parity flag (PF=1 on NaN): `setnp r10b; and dst8, r10b` (eq) / `setp r10b; or dst8, r10b` (ne).
                        const p_set: u8 = if (inst.op == .cmp_eq) 0x9B else 0x9A;
                        const combine_op: u8 = if (inst.op == .cmp_eq) 0x20 else 0x08;
                        const rex_c: u8 = 0x44 | (if (dst.needsRexPrefix()) @as(u8, 0x01) else 0);
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                            0x41, 0x0F, p_set, 0xC2,
                            rex_c, combine_op, 0xD0 | dst.encodeModRM(),
                        });
                    }
                    try self.storeRegToVal(plan, inst.id, dst);
                    return;
                }
                if ((inst.op == .cmp_eq or inst.op == .cmp_ne) and inst.a != ir.NONE_VAL and plan.fused_tst[inst.a]) {
                    // Compact `TEST al/r8, imm8` (`0..255`), 32-bit `TEST r32, imm32` (`0..0xFFFFFFFF`),
                    // signed `TEST r64, imm32`, or 3-byte `TEST r64, r64`!
                    const and_i = f.insts.items[inst.a];
                    const rx = try self.loadValToReg(plan, and_i.a, .rax);
                    if (and_i.b != ir.NONE_VAL and plan.locs[and_i.b] == .inline_const) {
                        const mask = plan.locs[and_i.b].inline_const;
                        if (mask >= 0 and mask <= 255) {
                            const b8: u8 = @intCast(mask);
                            if (rx == .rax) {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xA8, b8 }); // 2-byte `test al, imm8`!
                            } else {
                                if (rx.needsRexPrefix() or rx.encodeModRM() >= 4) {
                                    try self.asm_buf.code.append(self.asm_buf.allocator, if (rx.needsRexPrefix()) 0x41 else 0x40);
                                }
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF6, 0xC0 | rx.encodeModRM(), b8 }); // 3-4 byte `test r8, imm8`!
                            }
                        } else if (mask >= 0 and mask <= 0xFFFF_FFFF) {
                            var imm_bytes: [4]u8 = undefined;
                            std.mem.writeInt(u32, &imm_bytes, @intCast(mask), .little);
                            if (rx == .rax) {
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xA9, imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] }); // 5-byte `test eax, imm32`!
                            } else {
                                if (rx.needsRexPrefix()) try self.asm_buf.code.append(self.asm_buf.allocator, 0x41);
                                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF7, 0xC0 | rx.encodeModRM(), imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                            }
                        } else if (fitsI32(mask)) {
                            const rex: u8 = if (rx.needsRexPrefix()) 0x49 else 0x48;
                            var imm_bytes: [4]u8 = undefined;
                            std.mem.writeInt(i32, &imm_bytes, @intCast(mask), .little);
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xF7, 0xC0 | rx.encodeModRM(), imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                        } else {
                            const ry = try self.loadValToReg(plan, and_i.b, .r10);
                            try self.asm_buf.testRegReg(rx, ry);
                        }
                    } else {
                        const ry = try self.loadValToReg(plan, and_i.b, .r10);
                        try self.asm_buf.testRegReg(rx, ry);
                    }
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
                // Direct-`dst` `setCC dst8; movzx dst32, dst8` — preserves EFLAGS from `cmp`/`test` (never clobbers with `xor`!)
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const setcc_op: u8 = switch (inst.op) {
                    .cmp_eq => 0x94,
                    .cmp_ne => 0x95,
                    .cmp_lt => 0x9C,
                    .cmp_le => 0x9E,
                    .cmp_gt => 0x9F,
                    .cmp_ge => 0x9D,
                    else => unreachable,
                };
                if (dst.needsRexPrefix() or dst.encodeModRM() >= 4) {
                    try self.asm_buf.code.append(self.asm_buf.allocator, if (dst.needsRexPrefix()) 0x41 else 0x40);
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, setcc_op, 0xC0 | dst.encodeModRM() });
                if (dst.needsRexPrefix() or dst.encodeModRM() >= 4) {
                    try self.asm_buf.code.append(self.asm_buf.allocator, if (dst.needsRexPrefix()) 0x45 else 0x40);
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0xB6, 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | dst.encodeModRM() });
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .select => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                if (inst.a != ir.NONE_VAL and plan.fused_cmp[inst.a]) {
                    const b_imm: ?i64 = if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) plan.locs[inst.b].inline_const else null;
                    const c_imm: ?i64 = if (inst.c != ir.NONE_VAL and plan.locs[inst.c] == .inline_const) plan.locs[inst.c].inline_const else null;
                    // Compact direct-`dst` `setCC dst8; movzx dst32, dst8[; neg dst64]` for `(1,0)/(0,1)/(-1,0)/(0,-1)`!
                    if (b_imm != null and c_imm != null and
                        ((b_imm.? == 1 and c_imm.? == 0) or (b_imm.? == 0 and c_imm.? == 1) or
                            (b_imm.? == -1 and c_imm.? == 0) or (b_imm.? == 0 and c_imm.? == -1)))
                    {
                        const inv = (b_imm.? == 0);
                        const neg_mask = (b_imm.? == -1 or c_imm.? == -1);
                        const cmp_op = f.insts.items[inst.a].op;
                        const setcc_op: u8 = switch (cmp_op) {
                            .cmp_eq => if (inv) 0x95 else 0x94,
                            .cmp_ne => if (inv) 0x94 else 0x95,
                            .cmp_lt => if (inv) 0x9D else 0x9C,
                            .cmp_le => if (inv) 0x9F else 0x9E,
                            .cmp_gt => if (inv) 0x9E else 0x9F,
                            .cmp_ge => if (inv) 0x9C else 0x9D,
                            else => if (inv) 0x94 else 0x95,
                        };
                        if (dst.needsRexPrefix() or dst.encodeModRM() >= 4) {
                            try self.asm_buf.code.append(self.asm_buf.allocator, if (dst.needsRexPrefix()) 0x41 else 0x40);
                        }
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, setcc_op, 0xC0 | dst.encodeModRM() });
                        if (dst.needsRexPrefix() or dst.encodeModRM() >= 4) {
                            try self.asm_buf.code.append(self.asm_buf.allocator, if (dst.needsRexPrefix()) 0x45 else 0x40);
                        }
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0xB6, 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | dst.encodeModRM() });
                        if (neg_mask) try self.asm_buf.negReg(dst);
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                    // Direct-`dst` fused `cmp` + `select` -> `cmovCC work, rb` without clobbering EFLAGS!
                    const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                    const work: x64.Register = if (rb_loc == .reg and rb_loc.reg == dst) .rax else dst;
                    const rc = try self.loadValToRegPreserveFlags(plan, inst.c, work);
                    if (rc != work) try self.asm_buf.movRegReg(work, rc);
                    const rb = try self.loadValToRegPreserveFlags(plan, inst.b, .r10);
                    const cmov_op: u8 = switch (f.insts.items[inst.a].op) {
                        .cmp_eq => 0x44, // cmove
                        .cmp_ne => 0x45, // cmovne
                        .cmp_lt => 0x4C, // cmovl
                        .cmp_le => 0x4E, // cmovle
                        .cmp_gt => 0x4F, // cmovg
                        .cmp_ge => 0x4D, // cmovge
                        else => 0x45,
                    };
                    const rex: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (rb.needsRexPrefix()) @as(u8, 0x01) else 0);
                    const modrm: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | rb.encodeModRM();
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, cmov_op, modrm });
                    try self.storeRegToVal(plan, inst.id, work);
                    return;
                }
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                const ra_loc = if (inst.a != ir.NONE_VAL and inst.a < plan.locs.len) plan.locs[inst.a] else ValLoc.none;
                const work: x64.Register = if ((rb_loc == .reg and rb_loc.reg == dst) or (ra_loc == .reg and ra_loc.reg == dst)) .rax else dst;
                const rc = try self.loadValToReg(plan, inst.c, work);
                if (rc != work) try self.asm_buf.movRegReg(work, rc);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                const rcond = try self.loadValToReg(plan, inst.a, .rcx);
                try self.asm_buf.testRegReg(rcond, rcond);
                const rex: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (rb.needsRexPrefix()) @as(u8, 0x01) else 0);
                const modrm: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | rb.encodeModRM();
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, 0x45, modrm }); // cmovne work, rb
                try self.storeRegToVal(plan, inst.id, work);
            },
            .alloc_stack_obj => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                try self.asm_buf.leaRegMem(dst, spillBase(plan), plan.stack_obj_offsets[inst.id]);
                // Initialize `AotObjectHeader.gc` (including `shape_id`) and zero-fill header + slots
                // so `shape_guard` and unread fields never read uninitialized stack memory.
                const slots: usize = if (inst.imm_i64 > 0) @intCast(inst.imm_i64) else 4;
                const total_bytes: usize = aot_rt.AotObjectHeader.SLOTS_OFFSET + slots * 8;
                const hdr_word: u64 = aot_rt.nanbox.GcHeader.init(.aot_object, @intCast(total_bytes), false).word |
                    (@as(u64, inst.shape_id) << 32);
                try self.emitLoadImm64(.r10, @bitCast(hdr_word), true);
                try self.asm_buf.movMemReg(dst, 0, .r10);
                try self.asm_buf.xorReg32Reg32(.r10, .r10);
                var zoff: usize = 8;
                while (zoff < total_bytes) : (zoff += 8) {
                    try self.asm_buf.movMemReg(dst, @intCast(zoff), .r10);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .alloc_aot_obj => {
                const slots: i64 = if (inst.imm_i64 > 0) inst.imm_i64 else 4;
                try self.asm_buf.movRegImm64(self.argReg(0), slots);
                try self.asm_buf.movRegImm64(self.argReg(1), inst.shape_id);
                _ = try self.emitCallSymbol("__home_rt_obj_alloc_shaped");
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
                    const amt = plan.locs[inst.b].inline_const;
                    if (amt == 1) {
                        const rex: u8 = if (dst.needsRexPrefix()) 0x49 else 0x48;
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0xD1, 0xE8 | dst.encodeModRM() });
                    } else {
                        try self.asm_buf.shrRegImm8(dst, @intCast(amt));
                    }
                } else {
                    const rb = try self.loadValToReg(plan, inst.b, .rcx);
                    if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                    try self.asm_buf.shrRegCl(dst);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .math_sqrt => {
                if (plan.locs[inst.id] == .none) return;
                const xa = try self.loadValToXmm(plan, inst.a, 0);
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                try self.emitSse2SdOp(0x51, dst_x, xa);
                try self.storeXmmToVal(plan, inst.id, dst_x);
            },
            .math_floor, .math_ceil, .math_trunc => {
                if (plan.locs[inst.id] == .none) return;
                if (self.has_sse41) {
                    const xa = try self.loadValToXmm(plan, inst.a, 0);
                    const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                    const mode: u8 = switch (inst.op) {
                        .math_floor => 0x01,
                        .math_ceil => 0x02,
                        .math_trunc => 0x03,
                        else => unreachable,
                    };
                    try self.emitRoundsd(dst_x, xa, mode);
                    try self.storeXmmToVal(plan, inst.id, dst_x);
                } else {
                    const xa = try self.loadValToXmm(plan, inst.a, 0);
                    if (xa != 0) try self.emitMovapdXmmXmm(0, xa);
                    const sym = switch (inst.op) {
                        .math_floor => "__home_rt_math_floor",
                        .math_ceil => "__home_rt_math_ceil",
                        .math_trunc => "__home_rt_math_trunc",
                        else => unreachable,
                    };
                    _ = try self.emitCallSymbol(sym);
                    try self.storeXmmToVal(plan, inst.id, 0);
                }
            },
            .math_abs => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.ty == .f64_t) {
                    // Zero-GPR-bounce pure-XMM sign-bit clear: `pcmpeqd xmm1, xmm1; psrlq xmm1, 1; andpd dst_x, xmm1`!
                    const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                    const xa = try self.loadValToXmm(plan, inst.a, dst_x);
                    if (xa != dst_x) try self.emitMovapdXmmXmm(dst_x, xa);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                        0x66, 0x0F, 0x76, 0xC9, // pcmpeqd xmm1, xmm1
                        0x66, 0x0F, 0x73, 0xD1, 0x01, // psrlq xmm1, 1 (0x7FFFFFFFFFFFFFFF)
                        0x66,
                    });
                    try self.emitRexXmm(false, dst_x >= 8, false);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x54, 0xC1 | (xmmLow3(dst_x) << 3) }); // andpd dst_x, xmm1
                    try self.storeXmmToVal(plan, inst.id, dst_x);
                } else {
                    // Branchless i64 abs directly into `dst` without clobbering `rdx`:
                    //   orig = ra; dst = -orig; if (SF != OF, i.e. orig > 0) dst = orig!
                    const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    const orig: x64.Register = if (ra == dst) .r10 else ra;
                    if (ra == dst) try self.asm_buf.movRegReg(.r10, ra) else try self.asm_buf.movRegReg(dst, ra);
                    try self.asm_buf.negReg(dst);
                    const rex: u8 = 0x48 | (if (dst.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (orig.needsRexPrefix()) @as(u8, 0x01) else 0);
                    const modrm: u8 = 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | orig.encodeModRM();
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, 0x4C, modrm }); // cmovl dst, orig
                    try self.storeRegToVal(plan, inst.id, dst);
                }
            },
            .math_min, .math_max => {
                if (plan.locs[inst.id] == .none) return;
                if (inst.ty == .f64_t) {
                    // Zero-GPR-bounce pure-XMM ECMA-262 Math.min/max (propagates NaN, preserves -0.0 vs +0.0)!
                    const xa = try self.loadValToXmm(plan, inst.a, 0);
                    if (xa != 0) try self.emitMovapdXmmXmm(0, xa);
                    const xb = try self.loadValToXmm(plan, inst.b, 1);
                    if (xb != 1) try self.emitMovapdXmmXmm(1, xb);
                    const mm_opc: u8 = if (inst.op == .math_min) 0x5D else 0x5F; // minsd / maxsd
                    const eq_opc: u8 = if (inst.op == .math_min) 0x56 else 0x54; // orpd / andpd
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
                        0x7A, 14, // jp nan_case
                        0x74, 6, // je eq_case
                        0xF2, 0x0F, mm_opc, 0xC1, // minsd/maxsd xmm0, xmm1
                        0xEB, 10, // jmp done
                        0x66, 0x0F, eq_opc, 0xC1, // orpd/andpd xmm0, xmm1
                        0xEB, 4, // jmp done
                        0xF2, 0x0F, 0x58, 0xC1, // addsd xmm0, xmm1 (propagates NaN)
                    });
                    try self.storeXmmToVal(plan, inst.id, 0);
                } else {
                    // Direct `dst`-targeted integer `min`/`max`: `cmp work, rb; cmovg/cmovl work, rb` (zero forced rax/r10 moves!)
                    const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                    const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                    const work: x64.Register = if (rb_loc == .reg and rb_loc.reg == dst) .rax else dst;
                    const ra = try self.loadValToReg(plan, inst.a, work);
                    if (ra != work) try self.asm_buf.movRegReg(work, ra);
                    const opc: u8 = if (inst.op == .math_min) 0x4F else 0x4C; // cmovg / cmovl
                    if (rb_loc == .inline_const and rb_loc.inline_const == 0) {
                        // Zero-imm `min(x, 0)` / `max(x, 0)`: `xor r10d, r10d; test work, work; cmovg/cmovl work, r10`!
                        try self.asm_buf.xorReg32Reg32(.r10, .r10);
                        try self.asm_buf.testRegReg(work, work);
                        const rex: u8 = 0x49 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0);
                        const modrm: u8 = 0xC2 | (@as(u8, work.encodeModRM()) << 3);
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, opc, modrm });
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    const rb = try self.loadValToReg(plan, inst.b, .r10);
                    try self.asm_buf.cmpRegReg(work, rb);
                    const rex: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (rb.needsRexPrefix()) @as(u8, 0x01) else 0);
                    const modrm: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | rb.encodeModRM();
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex, 0x0F, opc, modrm });
                    try self.storeRegToVal(plan, inst.id, work);
                }
            },
            .math_imul => {
                if (plan.locs[inst.id] == .none) return;
                // Direct `dst`-targeted 32-bit wrapped multiply + sign-extend!
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const rb_loc = if (inst.b != ir.NONE_VAL and inst.b < plan.locs.len) plan.locs[inst.b] else ValLoc.none;
                const work: x64.Register = if (rb_loc == .reg and rb_loc.reg == dst) .rax else dst;
                if (rb_loc == .inline_const) {
                    const imm = rb_loc.inline_const;
                    const ra = try self.loadValToReg(plan, inst.a, work);
                    const rex_sx: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x05) else 0);
                    const modrm_sx: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | work.encodeModRM();
                    if (imm == 1) {
                        const rex_sx_ra: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (ra.needsRexPrefix()) @as(u8, 0x01) else 0);
                        const modrm_sx_ra: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | ra.encodeModRM();
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_sx_ra, 0x63, modrm_sx_ra }); // movsxd work64, ra32
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (imm > 0 and imm <= 0x8000_0000 and ((@as(u64, @intCast(imm)) & (@as(u64, @intCast(imm)) - 1)) == 0)) {
                        const k: u8 = @intCast(@ctz(@as(u64, @intCast(imm))));
                        if (ra != work) try self.asm_buf.movRegReg(work, ra);
                        if (work.needsRexPrefix()) try self.asm_buf.code.append(self.asm_buf.allocator, 0x41);
                        if (k == 1) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xD1, 0xE0 | work.encodeModRM() }); // shl work32, 1
                        } else {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xC1, 0xE0 | work.encodeModRM(), k }); // shl work32, k
                        }
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_sx, 0x63, modrm_sx }); // movsxd work64, work32
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                    if (fitsI32(imm)) {
                        // Non-destructive 3-operand 32-bit `imul work32, ra32, imm8/imm32` + `movsxd work64, work32`!
                        const rex32: u8 = 0x40 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (ra.needsRexPrefix()) @as(u8, 0x01) else 0);
                        const modrm32: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | ra.encodeModRM();
                        if (rex32 != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex32);
                        if (imm >= -128 and imm <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x6B, modrm32, @bitCast(@as(i8, @intCast(imm))) });
                        } else {
                            var imm_bytes: [4]u8 = undefined;
                            std.mem.writeInt(i32, &imm_bytes, @intCast(imm), .little);
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x69, modrm32, imm_bytes[0], imm_bytes[1], imm_bytes[2], imm_bytes[3] });
                        }
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_sx, 0x63, modrm_sx });
                        try self.storeRegToVal(plan, inst.id, work);
                        return;
                    }
                }
                const ra = try self.loadValToReg(plan, inst.a, work);
                if (ra != work) try self.asm_buf.movRegReg(work, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                const rex32: u8 = 0x40 | (if (work.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (rb.needsRexPrefix()) @as(u8, 0x01) else 0);
                const modrm32: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | rb.encodeModRM();
                if (rex32 != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex32);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0xAF, modrm32 }); // imul work32, rb32
                const rex_sx: u8 = 0x48 | (if (work.needsRexPrefix()) @as(u8, 0x05) else 0);
                const modrm_sx: u8 = 0xC0 | (@as(u8, work.encodeModRM()) << 3) | work.encodeModRM();
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_sx, 0x63, modrm_sx }); // movsxd work64, work32
                try self.storeRegToVal(plan, inst.id, work);
            },
            .math_clz32 => {
                if (plan.locs[inst.id] == .none) return;
                // Direct `dst`-targeted branchless 4-instruction CLZ32 (zero forced rax moves!):
                //   mov r10d, 63; bsr dst32, ra32; cmovz dst32, r10d; xor dst32, 31
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0xBA, 0x3F, 0x00, 0x00, 0x00 }); // mov r10d, 63
                const rex_bsr: u8 = 0x40 | (if (dst.needsRexPrefix()) @as(u8, 0x04) else 0) | (if (ra.needsRexPrefix()) @as(u8, 0x01) else 0);
                if (rex_bsr != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex_bsr);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0xBD, 0xC0 | (@as(u8, dst.encodeModRM()) << 3) | ra.encodeModRM() }); // bsr dst32, ra32
                const rex_cm: u8 = 0x41 | (if (dst.needsRexPrefix()) @as(u8, 0x04) else 0);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_cm, 0x0F, 0x44, 0xC2 | (@as(u8, dst.encodeModRM()) << 3) }); // cmovz dst32, r10d
                if (dst.needsRexPrefix()) try self.asm_buf.code.append(self.asm_buf.allocator, 0x41);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x83, 0xF0 | dst.encodeModRM(), 0x1F }); // xor dst32, 31
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .math_fround => {
                if (plan.locs[inst.id] == .none) return;
                // Zero-GPR-bounce XMM fround: `cvtsd2ss xmm_d, xmm_a; cvtss2sd xmm_d, xmm_d`!
                const xa = try self.loadValToXmm(plan, inst.a, 0);
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                const rex1: u8 = 0x40 | (if (dst_x >= 8) @as(u8, 0x04) else 0) | (if (xa >= 8) @as(u8, 0x01) else 0);
                const modrm1: u8 = 0xC0 | (@as(u8, dst_x & 7) << 3) | @as(u8, xa & 7);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                if (rex1 != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex1);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x5A, modrm1 });
                const rex2: u8 = 0x40 | (if (dst_x >= 8) @as(u8, 0x05) else 0);
                const modrm2: u8 = 0xC0 | (@as(u8, dst_x & 7) << 3) | @as(u8, dst_x & 7);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xF3);
                if (rex2 != 0x40) try self.asm_buf.code.append(self.asm_buf.allocator, rex2);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x5A, modrm2 });
                try self.storeXmmToVal(plan, inst.id, dst_x);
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
            .array_len => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(dst, ra, 8);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .str_len => {
                if (plan.locs[inst.id] == .none) return;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_str_len");
                try self.storeRegToVal(plan, inst.id, .rax);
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
                // 4-accumulator (8-element, 64-byte/iter) SSE2 SIMD reduction (`xmm0, xmm1, xmm4, xmm5`)!
                // pxor xmm0, xmm0; pxor xmm1, xmm1; pxor xmm4, xmm4; pxor xmm5, xmm5
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0x66, 0x0F, 0xEF, 0xC0,
                    0x66, 0x0F, 0xEF, 0xC9,
                    0x66, 0x0F, 0xEF, 0xE4,
                    0x66, 0x0F, 0xEF, 0xED,
                });
                // Main 8-wide loop while rcx >= 8:
                const simd8_head = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xF9, 0x08 }); // cmp rcx, 8
                const br_to_simd4 = try self.emitJcc(.lt);
                const br_to_simd4_next = self.asm_buf.code.items.len;
                // Load 4x128-bit vectors from [r10 + 0/16/32/48]
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0xF3, 0x41, 0x0F, 0x6F, 0x12, // movdqu xmm2, [r10]
                    0xF3, 0x41, 0x0F, 0x6F, 0x5A, 0x10, // movdqu xmm3, [r10+16]
                });
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC2, 0x66, 0x0F, 0x58, 0xCB }); // addpd xmm0, xmm2; addpd xmm1, xmm3
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC2, 0x66, 0x0F, 0xD4, 0xCB }); // paddq xmm0, xmm2; paddq xmm1, xmm3
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0xF3, 0x41, 0x0F, 0x6F, 0x52, 0x20, // movdqu xmm2, [r10+32]
                    0xF3, 0x41, 0x0F, 0x6F, 0x5A, 0x30, // movdqu xmm3, [r10+48]
                });
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xE2, 0x66, 0x0F, 0x58, 0xEB }); // addpd xmm4, xmm2; addpd xmm5, xmm3
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xE2, 0x66, 0x0F, 0xD4, 0xEB }); // paddq xmm4, xmm2; paddq xmm5, xmm3
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xC2, 0x40, 0x48, 0x83, 0xE9, 0x08 }); // add r10, 64; sub rcx, 8
                const back8_d: i64 = @as(i64, @intCast(simd8_head)) - @as(i64, @intCast(self.asm_buf.code.items.len + 2));
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, @bitCast(@as(i8, @intCast(back8_d))) });

                // Merge xmm4 -> xmm0, xmm5 -> xmm1, then 4-wide cleanup if rcx >= 4:
                const simd4_pos = self.asm_buf.code.items.len;
                std.mem.writeInt(i32, self.asm_buf.code.items[br_to_simd4..][0..4], @intCast(@as(i64, @intCast(simd4_pos)) - @as(i64, @intCast(br_to_simd4_next))), .little);
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC4, 0x66, 0x0F, 0x58, 0xCD });
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC4, 0x66, 0x0F, 0xD4, 0xCD });
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0x83, 0xF9, 0x04 }); // cmp rcx, 4
                const br_to_reduce = try self.emitJcc(.lt);
                const br_to_reduce_next = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{
                    0xF3, 0x41, 0x0F, 0x6F, 0x12,
                    0xF3, 0x41, 0x0F, 0x6F, 0x5A, 0x10,
                });
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC2, 0x66, 0x0F, 0x58, 0xCB });
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC2, 0x66, 0x0F, 0xD4, 0xCB });
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xC2, 0x20, 0x48, 0x83, 0xE9, 0x04 }); // add r10, 32; sub rcx, 4

                // Horizontal reduce xmm0 + xmm1
                const reduce_pos = self.asm_buf.code.items.len;
                std.mem.writeInt(i32, self.asm_buf.code.items[br_to_reduce..][0..4], @intCast(@as(i64, @intCast(reduce_pos)) - @as(i64, @intCast(br_to_reduce_next))), .little);
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0x58, 0xC1, 0x0F, 0x12, 0xC8, 0xF2, 0x0F, 0x58, 0xC1 });
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x66, 0x0F, 0xD4, 0xC1, 0x66, 0x0F, 0x70, 0xC8, 0xEE, 0x66, 0x0F, 0xD4, 0xC1, 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                }

                // Scalar tail while rcx > 0 (compact `rel8` loop!)
                const sc_head = self.asm_buf.code.items.len;
                try self.asm_buf.testRegReg(.rcx, .rcx);
                const br_done = try self.emitJcc(.eq);
                const br_done_next = self.asm_buf.code.items.len;
                if (is_fp) {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xF2, 0x41, 0x0F, 0x58, 0x02 });
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x03, 0x02 });
                }
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xC2, 0x08, 0x48, 0xFF, 0xC9 }); // add r10, 8; dec rcx
                const sc_back_d: i64 = @as(i64, @intCast(sc_head)) - @as(i64, @intCast(self.asm_buf.code.items.len + 2));
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, @bitCast(@as(i8, @intCast(sc_back_d))) });

                const done_pos = self.asm_buf.code.items.len;
                std.mem.writeInt(i32, self.asm_buf.code.items[br_done..][0..4], @intCast(@as(i64, @intCast(done_pos)) - @as(i64, @intCast(br_done_next))), .little);
                if (is_fp) {
                    try self.storeXmmToVal(plan, inst.id, 0);
                } else {
                    try self.storeRegToVal(plan, inst.id, .rax);
                }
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
                // Use fixed GC-rooted spill slots in `RegPlan` (no dynamic `sub rsp` / `add rsp`)
                // so stackmap `frame_size` stays exact and `str(a)` / GC-traced `b` stay rooted across calls.
                const b_is_gc = bty.isGcTraced();
                const off_b: i32 = if (b_is_gc) plan.str_concat_b_gc_off else plan.str_concat_b_raw_off;
                const off_a: i32 = plan.str_concat_a_off;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                if (rb != .r10) try self.asm_buf.movRegReg(.r10, rb);
                try self.asm_buf.movMemReg(.rbp, off_b, .r10);
                if (aty != .js_string_t) {
                    const prev_extra = self.extra_gc_slot_bitmap;
                    if (b_is_gc) self.extra_gc_slot_bitmap |= (@as(u64, 1) << plan.str_concat_b_gc_slot_idx);
                    defer self.extra_gc_slot_bitmap = prev_extra;
                    if (aty == .f64_t) {
                        try self.emitMovqXmmFromRax(0);
                        _ = try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else {
                        const a0 = self.argReg(0);
                        if (a0 != .rax) try self.asm_buf.movRegReg(a0, .rax);
                        _ = try self.emitCallSymbol(if (aty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                    }
                }
                // Now rax = str(a); save str(a) at [rbp+off_a] (GC-rooted!), load raw b from [rbp+off_b]
                try self.asm_buf.movMemReg(.rbp, off_a, .rax);
                try self.asm_buf.movRegMem(.rax, .rbp, off_b);
                if (b_is_gc) {
                    try self.asm_buf.xorReg32Reg32(.r10, .r10);
                    try self.asm_buf.movMemReg(.rbp, off_b, .r10);
                }
                if (bty != .js_string_t) {
                    const prev_extra = self.extra_gc_slot_bitmap;
                    self.extra_gc_slot_bitmap |= (@as(u64, 1) << plan.str_concat_a_slot_idx);
                    defer self.extra_gc_slot_bitmap = prev_extra;
                    if (bty == .f64_t) {
                        try self.emitMovqXmmFromRax(0);
                        _ = try self.emitCallSymbol("__home_rt_f64_to_str");
                    } else {
                        const a0 = self.argReg(0);
                        if (a0 != .rax) try self.asm_buf.movRegReg(a0, .rax);
                        _ = try self.emitCallSymbol(if (bty == .bool_t) "__home_rt_bool_to_str" else "__home_rt_i64_to_str");
                    }
                }
                // arg1 = str(b) (in rax), arg0 = str(a) (at [rbp+off_a]); clear [rbp+off_a] before call
                const a1 = self.argReg(1);
                if (a1 != .rax) try self.asm_buf.movRegReg(a1, .rax);
                try self.asm_buf.movRegMem(self.argReg(0), .rbp, off_a);
                try self.asm_buf.xorReg32Reg32(.r10, .r10);
                try self.asm_buf.movMemReg(.rbp, off_a, .r10);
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
                    const sym_dup = try self.allocator.dupe(u8, sym);
                    errdefer self.allocator.free(sym_dup);
                    try self.emitLeaRip(self.argReg(0), .{
                        .rel32_pos = 0,
                        .next_ip = 0,
                        .kind = .local_fn,
                        .symbol = sym_dup,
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
                try self.recordStackMap();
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
            .load_closure_fn => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(dst, ra, 0); // SimpleClosure.fn_ptr at +0
                try self.storeRegToVal(plan, inst.id, dst);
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
                // Inline fast path when `len < cap` (zero C call overhead on 99.999% of pushes!)
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const imm_val: ?i32 = if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const and fitsI32(plan.locs[inst.b].inline_const))
                    @intCast(plan.locs[inst.b].inline_const)
                else
                    null;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const rb: x64.Register = if (imm_val != null) .rdx else try self.loadValToReg(plan, inst.b, .rdx);
                try self.asm_buf.movRegMem(.rcx, ra, 8); // rcx = len
                try self.asm_buf.movRegMem(.r10, ra, 16); // r10 = cap
                try self.asm_buf.cmpRegReg(.rcx, .r10);
                // jae slow_path (0x73 rel8)
                const br_slow = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x73, 0x00 });
                const fast_start = self.asm_buf.code.items.len;
                try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                if (imm_val) |iv| {
                    // Single-instruction direct `mov qword ptr [r10 + rcx*8], imm32` (49 C7 04 CA imm32)!
                    var bytes: [8]u8 = .{ 0x49, 0xC7, 0x04, 0xCA, 0, 0, 0, 0 };
                    std.mem.writeInt(i32, bytes[4..8], iv, .little);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
                } else {
                    if (rb != .rdx) try self.asm_buf.movRegReg(.rdx, rb);
                    // mov [r10 + rcx*8], rdx (49 89 14 CA)
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x89, 0x14, 0xCA });
                }
                // inc rcx (48 FF C1)
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x48, 0xFF, 0xC1 });
                try self.asm_buf.movMemReg(ra, 8, .rcx);
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 });
                const slow_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                if (imm_val) |iv| {
                    try self.asm_buf.movRegImm64(a1, iv);
                } else if (rb != a1) {
                    try self.asm_buf.movRegReg(a1, rb);
                }
                _ = try self.emitCallSymbol("__home_rt_packed_arr_push");
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
            },
            .get_packed_elem => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                // Constant-index fast path (`0 <= idx <= 268435455`): immediate displacement `[r10 + idx*8]` + `cmp r10, imm32`!
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) {
                    const idx_i = plan.locs[inst.b].inline_const;
                    if (idx_i >= 0 and idx_i <= 268_435_455) {
                        const byte_off: i32 = @intCast(idx_i * 8);
                        if (inst.shape_id == 1) {
                            try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                            try self.asm_buf.movRegMem(dst, .r10, byte_off);
                            try self.storeRegToVal(plan, inst.id, dst);
                            return;
                        }
                        try self.asm_buf.movRegMem(.r10, ra, 8); // r10 = len
                        const br_oob = if (idx_i == 0) blk_z: {
                            // 3-byte `test r10, r10` + 2-byte `jz oob` (5B vs 9B!)
                            try self.asm_buf.testRegReg(.r10, .r10);
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x74, 0x00 });
                            break :blk_z p;
                        } else if (idx_i <= 127) blk_i8: {
                            // 4-byte `cmp r10, imm8` + 2-byte `jbe oob` (6B vs 9B!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xFA, @intCast(idx_i) });
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x76, 0x00 });
                            break :blk_i8 p;
                        } else blk_i32: {
                            try self.asm_buf.cmpRegImm(.r10, @intCast(idx_i));
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x76, 0x00 });
                            break :blk_i32 p;
                        };
                        const body_start = self.asm_buf.code.items.len;
                        try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                        try self.asm_buf.movRegMem(dst, .r10, byte_off);
                        const br_done = self.asm_buf.code.items.len;
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp short done
                        const oob_pos = self.asm_buf.code.items.len;
                        self.asm_buf.code.items[br_oob + 1] = @intCast(oob_pos - body_start);
                        try self.asm_buf.xorReg32Reg32(dst, dst);
                        const done_pos = self.asm_buf.code.items.len;
                        self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                        try self.storeRegToVal(plan, inst.id, dst);
                        return;
                    }
                }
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
                try self.asm_buf.xorReg32Reg32(.rax, .rax);
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                try self.storeRegToVal(plan, inst.id, .rax);
            },
            .set_packed_elem => {
                const imm_val: ?i32 = if (inst.c != ir.NONE_VAL and plan.locs[inst.c] == .inline_const and fitsI32(plan.locs[inst.c].inline_const))
                    @intCast(plan.locs[inst.c].inline_const)
                else
                    null;
                // Constant-index fast path (`0 <= idx <= 268435455`): immediate displacement `[r10 + idx*8]` + `cmp r10, imm32`!
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const) {
                    const idx_i = plan.locs[inst.b].inline_const;
                    if (idx_i >= 0 and idx_i <= 268_435_455) {
                        const byte_off: i32 = @intCast(idx_i * 8);
                        if (inst.shape_id == 1) {
                            const ra = try self.loadValToReg(plan, inst.a, .r10);
                            try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                            if (imm_val) |iv| {
                                try self.emitMovMemImm32(.r10, byte_off, iv);
                            } else {
                                const rc = try self.loadValToReg(plan, inst.c, .rax);
                                try self.asm_buf.movMemReg(.r10, byte_off, rc);
                            }
                            return;
                        }
                        const ra = try self.loadValToReg(plan, inst.a, .rdx);
                        const rc: x64.Register = if (imm_val != null) .rax else try self.loadValToReg(plan, inst.c, .rax);
                        try self.asm_buf.movRegMem(.r10, ra, 8); // r10 = len
                        const br_slow = if (idx_i == 0) blk_z: {
                            // 3-byte `test r10, r10` + 2-byte `jz slow` (5B vs 9B!)
                            try self.asm_buf.testRegReg(.r10, .r10);
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x74, 0x00 });
                            break :blk_z p;
                        } else if (idx_i <= 127) blk_i8: {
                            // 4-byte `cmp r10, imm8` + 2-byte `jbe slow` (6B vs 9B!)
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xFA, @intCast(idx_i) });
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x76, 0x00 });
                            break :blk_i8 p;
                        } else blk_i32: {
                            try self.asm_buf.cmpRegImm(.r10, @intCast(idx_i));
                            const p = self.asm_buf.code.items.len;
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x76, 0x00 });
                            break :blk_i32 p;
                        };
                        const fast_start = self.asm_buf.code.items.len;
                        try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                        if (imm_val) |iv| {
                            try self.emitMovMemImm32(.r10, byte_off, iv);
                        } else {
                            try self.asm_buf.movMemReg(.r10, byte_off, rc);
                        }
                        const br_done = self.asm_buf.code.items.len;
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp done
                        const slow_pos = self.asm_buf.code.items.len;
                        self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                        const a0 = self.argReg(0);
                        const a1 = self.argReg(1);
                        const a2 = self.argReg(2);
                        if (ra != .r10) try self.asm_buf.movRegReg(.r10, ra);
                        if (imm_val) |iv| {
                            try self.asm_buf.movRegImm64(a2, iv);
                        } else {
                            if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                            try self.asm_buf.movRegReg(a2, .rax);
                        }
                        try self.asm_buf.movRegImm64(a1, idx_i);
                        try self.asm_buf.movRegReg(a0, .r10);
                        _ = try self.emitCallSymbol("__home_rt_packed_arr_set");
                        const done_pos = self.asm_buf.code.items.len;
                        self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                        return;
                    }
                }
                if (inst.shape_id == 1) {
                    // Counted-loop BCE (`0 <= rcx < arr.len` proven): 2-insn unchecked store, 0 branches, 0 calls!
                    const ra = try self.loadValToReg(plan, inst.a, .r10);
                    try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                    const rb = try self.loadValToReg(plan, inst.b, .rcx);
                    if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                    if (imm_val) |iv| {
                        // mov qword ptr [r10 + rcx*8], imm32 (49 C7 04 CA imm32)
                        var bytes: [8]u8 = .{ 0x49, 0xC7, 0x04, 0xCA, 0, 0, 0, 0 };
                        std.mem.writeInt(i32, bytes[4..8], iv, .little);
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
                    } else {
                        const rc = try self.loadValToReg(plan, inst.c, .rax);
                        if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                        // mov [r10 + rcx*8], rax (49 89 04 CA)
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x89, 0x04, 0xCA });
                    }
                    return;
                }
                // Inline fast path when `idx < len` (zero C call overhead on in-bounds writes!)
                const ra = try self.loadValToReg(plan, inst.a, .rdx);
                const rb = try self.loadValToReg(plan, inst.b, .rcx);
                if (rb != .rcx) try self.asm_buf.movRegReg(.rcx, rb);
                if (imm_val == null) {
                    const rc = try self.loadValToReg(plan, inst.c, .rax);
                    if (rc != .rax) try self.asm_buf.movRegReg(.rax, rc);
                }
                try self.asm_buf.movRegMem(.r10, ra, 8); // r10 = len
                try self.asm_buf.cmpRegReg(.rcx, .r10);
                const br_slow = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x73, 0x00 }); // jae slow
                const fast_start = self.asm_buf.code.items.len;
                try self.asm_buf.movRegMem(.r10, ra, 0); // r10 = data
                if (imm_val) |iv| {
                    var bytes: [8]u8 = .{ 0x49, 0xC7, 0x04, 0xCA, 0, 0, 0, 0 };
                    std.mem.writeInt(i32, bytes[4..8], iv, .little);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &bytes);
                } else {
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x89, 0x04, 0xCA }); // mov [r10 + rcx*8], rax
                }
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp done
                const slow_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const a2 = self.argReg(2);
                // Move (ra, rcx, val) -> (a0, a1, a2) cleanly without clobbering (Win64 a0=rcx, a1=rdx, a2=r8; SysV a0=rdi, a1=rsi, a2=rdx).
                if (self.abi == .win64) {
                    if (ra != .r10) try self.asm_buf.movRegReg(.r10, ra);
                    if (imm_val) |iv| {
                        try self.asm_buf.movRegImm64(.r8, iv);
                    } else {
                        try self.asm_buf.movRegReg(.r8, .rax); // a2 = val
                    }
                    try self.asm_buf.movRegReg(.rdx, .rcx); // a1 = idx
                    try self.asm_buf.movRegReg(.rcx, .r10); // a0 = arr
                } else {
                    if (ra != .r10) try self.asm_buf.movRegReg(.r10, ra);
                    if (imm_val) |iv| {
                        try self.asm_buf.movRegImm64(a2, iv);
                    } else {
                        try self.asm_buf.movRegReg(a2, .rax); // rdx = val
                    }
                    try self.asm_buf.movRegReg(a1, .rcx); // rsi = idx
                    try self.asm_buf.movRegReg(a0, .r10); // rdi = arr
                }
                _ = try self.emitCallSymbol("__home_rt_packed_arr_set");
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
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
                const off: i32 = @intCast(aot_rt.AotObjectHeader.SLOTS_OFFSET + @as(usize, inst.slot_index) * 8);
                if (inst.b != ir.NONE_VAL and plan.locs[inst.b] == .inline_const and fitsI32(plan.locs[inst.b].inline_const)) {
                    // Single-instruction direct immediate store: `mov qword ptr [ra + off], imm32`!
                    try self.emitMovMemImm32(ra, off, @intCast(plan.locs[inst.b].inline_const));
                } else {
                    const rb = try self.loadValToReg(plan, inst.b, .r10);
                    try self.asm_buf.movMemReg(ra, off, rb);
                }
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
                // Tail-Call Optimization: tear down frame and `jmp rel32` directly (0 stack growth)!
                if (plan.tail_call[inst.id]) {
                    try self.emitEpilogueNoRet(plan);
                    try self.emitTailCallSymbol(inst.symbol orelse "__home_rt_noop");
                    return;
                }
                _ = try self.emitCallSymbol(inst.symbol orelse "__home_rt_noop");
                if (inst.ty != .void_t) {
                    if (inst.ty == .f64_t) {
                        try self.storeXmmToVal(plan, inst.id, 0);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .rax);
                    }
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
                // Short 2-byte `EB cb` for backward jumps within `-128..127` bytes!
                if (block_emitted[inst.target_block]) {
                    const delta: i64 = @as(i64, @intCast(block_offsets[inst.target_block])) - @as(i64, @intCast(self.asm_buf.code.items.len + 2));
                    if (delta >= -128 and delta <= 127) {
                        try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, @bitCast(@as(i8, @intCast(delta))) });
                        return;
                    }
                }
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
                    const inv = invertCond(cond);
                    if (block_emitted[inst.else_block]) {
                        const delta: i64 = @as(i64, @intCast(block_offsets[inst.else_block])) - @as(i64, @intCast(self.asm_buf.code.items.len + 2));
                        if (delta >= -128 and delta <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ jccShortOpcode(inv), @bitCast(@as(i8, @intCast(delta))) });
                            return;
                        }
                    }
                    const rel_pos = try self.emitJcc(inv);
                    try branches.append(self.allocator, .{
                        .rel32_pos = rel_pos,
                        .next_ip = self.asm_buf.code.items.len,
                        .target_bb = inst.else_block,
                    });
                } else if (next_bid != null and next_bid.? == inst.else_block) {
                    if (block_emitted[inst.target_block]) {
                        const delta: i64 = @as(i64, @intCast(block_offsets[inst.target_block])) - @as(i64, @intCast(self.asm_buf.code.items.len + 2));
                        if (delta >= -128 and delta <= 127) {
                            try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ jccShortOpcode(cond), @bitCast(@as(i8, @intCast(delta))) });
                            return;
                        }
                    }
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
            .get_prop_ic => {
                const sidx: usize = if (inst.imm_i64 >= 0) @intCast(inst.imm_i64) else 0;
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                const ro = try self.loadValToReg(plan, inst.a, .rax);
                if (ro != self.argReg(0)) try self.asm_buf.movRegReg(self.argReg(0), ro);
                try self.emitLeaRip(self.argReg(1), .{
                    .rel32_pos = 0,
                    .next_ip = 0,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.asm_buf.movRegImm64(self.argReg(2), slen);
                _ = try self.emitCallSymbol("__home_rt_get_prop_dyn");
                if (inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    try self.storeRegToVal(plan, inst.id, .rax);
                }
            },
            .set_prop_ic => {
                const sidx: usize = if (inst.imm_i64 >= 0) @intCast(inst.imm_i64) else 0;
                const slen: i64 = if (sidx < mod.strings.items.len) @intCast(mod.strings.items[sidx].len) else 0;
                const ro = try self.loadValToReg(plan, inst.a, .rax);
                if (ro != .rax) try self.asm_buf.movRegReg(.rax, ro);
                const rv = try self.loadValToReg(plan, inst.b, .r10);
                if (rv != .r10) try self.asm_buf.movRegReg(.r10, rv);
                try self.asm_buf.movRegReg(self.argReg(0), .rax);
                try self.asm_buf.movRegReg(self.argReg(3), .r10);
                try self.emitLeaRip(self.argReg(1), .{
                    .rel32_pos = 0,
                    .next_ip = 0,
                    .kind = .string_lit,
                    .str_idx = sidx,
                });
                try self.asm_buf.movRegImm64(self.argReg(2), slen);
                _ = try self.emitCallSymbol("__home_rt_set_prop_dyn");
            },
            .call_rt => {
                try self.emitCallArgsX64(f, plan, f.argSlice(inst));
                _ = try self.emitCallSymbol(inst.symbol orelse "__home_rt_noop");
                if (inst.ty != .void_t and plan.locs[inst.id] != .none) {
                    if (inst.ty == .f64_t) {
                        try self.storeXmmToVal(plan, inst.id, 0);
                    } else {
                        try self.storeRegToVal(plan, inst.id, .rax);
                    }
                }
            },
            .coro_suspend => return error.UnloweredCoroutineSuspend,
            .ret => {
                if (plan.tail_ret[inst.id]) return;
                if (inst.a != ir.NONE_VAL) {
                    if (f.insts.items[inst.a].ty == .f64_t) {
                        const xa = try self.loadValToXmm(plan, inst.a, 0);
                        try self.emitMovapdXmmXmm(0, xa);
                    } else {
                        const ra = try self.loadValToReg(plan, inst.a, .rax);
                        if (ra != .rax) try self.asm_buf.movRegReg(.rax, ra);
                    }
                } else {
                    try self.asm_buf.xorReg32Reg32(.rax, .rax);
                }
                try self.emitEpilogue(plan);
            },
            .box_i64 => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                if (inst.a != ir.NONE_VAL and plan.locs[inst.a] == .inline_const) {
                    const bits: u64 = @bitCast(@as(f64, @floatFromInt(plan.locs[inst.a].inline_const)));
                    try self.emitLoadImm64(dst, @bitCast(bits), false);
                } else {
                    // Inline 2-instruction `cvtsi2sd xmm0, ra; movq dst, xmm0` (i64 -> f64 is never NaN, zero C call!)
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                    try self.emitRexXmm(true, false, ra.needsRexPrefix());
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2A, 0xC0 | ra.encodeModRM() });
                    // movq dst, xmm0: 66 REX.W 0F 7E /r (reg=xmm0=0, rm=dst)
                    try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                    try self.emitRexXmm(true, false, dst.needsRexPrefix());
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x7E, 0xC0 | dst.encodeModRM() });
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .box_bool => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                if (inst.a != ir.NONE_VAL and plan.locs[inst.a] == .inline_const) {
                    const bits = aot_rt.Value.fromBool(plan.locs[inst.a].inline_const != 0).bits();
                    try self.asm_buf.movRegImm64(dst, @bitCast(bits));
                } else {
                    // Branchless zero-call NaN-box bool: `xor r10d, r10d; test ra, ra; setne r10b; mov dst, FALSE_BITS; or dst, r10`!
                    const ra = try self.loadValToReg(plan, inst.a, .rax);
                    try self.asm_buf.xorReg32Reg32(.r10, .r10);
                    try self.asm_buf.testRegReg(ra, ra);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0x0F, 0x95, 0xC2 }); // setne r10b
                    try self.asm_buf.movRegImm64(dst, @bitCast(aot_rt.Value.fromBool(false).bits()));
                    try self.asm_buf.orRegReg(dst, .r10);
                }
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .box_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Branchless 4-instruction IEEE-754 NaN-canonicalizing box:
                //   ucomisd xa, xa; movq dst, xa; mov r10, CANON_NAN; cmovp dst, r10
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const xa = try self.loadValToXmm(plan, inst.a, 0);
                try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                try self.emitRexXmm(false, xa >= 8, xa >= 8);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2E, 0xC0 | (xmmLow3(xa) << 3) | xmmLow3(xa) }); // ucomisd xa, xa
                try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                try self.emitRexXmm(true, xa >= 8, dst.needsRexPrefix());
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x7E, 0xC0 | (xmmLow3(xa) << 3) | dst.encodeModRM() }); // movq dst, xa
                try self.asm_buf.movRegImm64(.r10, @bitCast(aot_rt.nanbox.CANON_NAN));
                const rex_cm: u8 = 0x49 | (if (dst.needsRexPrefix()) @as(u8, 0x04) else 0);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ rex_cm, 0x0F, 0x4A, 0xC2 | (@as(u8, dst.encodeModRM()) << 3) }); // cmovp dst, r10
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_i64 => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for finite numbers with |num| < 2^63 (`(ra >> 52) & 0x7FF < 0x43E`), zero C call!
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                try self.asm_buf.movRegReg(.r10, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0xC1, 0xEA, 52 }); // shr r10, 52
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0x81, 0xE2, 0xFF, 0x07, 0x00, 0x00 }); // and r10d, 0x7FF
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x41, 0x81, 0xFA, 0x3E, 0x04, 0x00, 0x00 }); // cmp r10d, 0x43E
                const br_slow = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x73, 0x00 }); // jae slow
                const fast_start = self.asm_buf.code.items.len;
                // movq xmm0, ra: 66 REX.W(+B) 0F 6E C0|ra
                try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                try self.emitRexXmm(true, false, ra.needsRexPrefix());
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x6E, 0xC0 | ra.encodeModRM() });
                // cvttsd2si dst, xmm0: F2 REX.W(+R) 0F 2C C0|(dst<<3)
                try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                try self.emitRexXmm(true, dst.needsRexPrefix(), false);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x2C, 0xC0 | (@as(u8, dst.encodeModRM()) << 3) });
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp done
                const slow_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_i64");
                if (dst != .rax) try self.asm_buf.movRegReg(dst, .rax);
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_bool => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for boxed booleans (`(ra ^ FALSE_BITS) <= 1` yields 0/1 directly, zero C call!)
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                try self.asm_buf.movRegImm64(.r10, @bitCast(aot_rt.Value.fromBool(false).bits()));
                try self.asm_buf.xorRegReg(.r10, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xFA, 0x01 }); // cmp r10, 1
                const br_slow = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x77, 0x00 }); // ja slow
                const fast_start = self.asm_buf.code.items.len;
                if (dst != .r10) try self.asm_buf.movRegReg(dst, .r10);
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp done
                const slow_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_bool");
                if (dst != .rax) try self.asm_buf.movRegReg(dst, .rax);
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .unbox_f64 => {
                if (plan.locs[inst.id] == .none) return;
                // Inline fast path for raw IEEE-754 numbers (`(ra >>s 51) != -1`), zero C call!
                const dst_x: u4 = if (plan.locs[inst.id] == .xmm_reg) plan.locs[inst.id].xmm_reg else 0;
                const a0 = self.argReg(0);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                try self.asm_buf.movRegReg(.r10, ra);
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0xC1, 0xFA, 51 }); // sar r10, 51
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x49, 0x83, 0xFA, 0xFF }); // cmp r10, -1
                const br_slow = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x74, 0x00 }); // je slow
                const fast_start = self.asm_buf.code.items.len;
                // movq xmm(dst_x), ra: 66 REX.W(+R if dst_x>=8)(+B if ra) 0F 6E C0|((dst_x&7)<<3)|ra
                try self.asm_buf.code.append(self.asm_buf.allocator, 0x66);
                try self.emitRexXmm(true, dst_x >= 8, ra.needsRexPrefix());
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x6E, 0xC0 | (xmmLow3(dst_x) << 3) | ra.encodeModRM() });
                const br_done = self.asm_buf.code.items.len;
                try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0xEB, 0x00 }); // jmp done
                const slow_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_slow + 1] = @intCast(slow_pos - fast_start);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                _ = try self.emitCallSymbol("__home_rt_unbox_f64");
                if (dst_x != 0) {
                    try self.asm_buf.code.append(self.asm_buf.allocator, 0xF2);
                    if (dst_x >= 8) try self.asm_buf.code.append(self.asm_buf.allocator, 0x44);
                    try self.asm_buf.code.appendSlice(self.asm_buf.allocator, &.{ 0x0F, 0x10, 0xC0 | (xmmLow3(dst_x) << 3) });
                }
                const done_pos = self.asm_buf.code.items.len;
                self.asm_buf.code.items[br_done + 1] = @intCast(done_pos - (br_done + 2));
                try self.storeXmmToVal(plan, inst.id, dst_x);
            },
            .shape_guard => {
                const a0 = self.argReg(0);
                const a1 = self.argReg(1);
                const ra = try self.loadValToReg(plan, inst.a, a0);
                if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                try self.asm_buf.movRegImm64(a1, inst.shape_id);
                _ = try self.emitCallSymbol("__home_rt_shape_guard");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .alloc_array => {
                try self.asm_buf.movRegImm64(self.argReg(0), if (inst.imm_i64 > 0) inst.imm_i64 else 8);
                _ = try self.emitCallSymbol("__home_rt_packed_arr_new");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .array_push => {
                try self.emitCallArgsX64(f, plan, &.{ inst.a, inst.b });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_push");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .get_elem => {
                try self.emitCallArgsX64(f, plan, &.{ inst.a, inst.b });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_get");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .set_elem => {
                try self.emitCallArgsX64(f, plan, &.{ inst.a, inst.b, inst.c });
                _ = try self.emitCallSymbol("__home_rt_packed_arr_set");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .alloc_cell => {
                const a0 = self.argReg(0);
                if (inst.a != ir.NONE_VAL) {
                    const ra = try self.loadValToReg(plan, inst.a, a0);
                    if (ra != a0) try self.asm_buf.movRegReg(a0, ra);
                } else {
                    try self.asm_buf.xorReg32Reg32(a0, a0);
                }
                _ = try self.emitCallSymbol("__home_rt_cell_new_simple");
                if (plan.locs[inst.id] != .none) try self.storeRegToVal(plan, inst.id, .rax);
            },
            .load_cell => {
                if (plan.locs[inst.id] == .none) return;
                const dst: x64.Register = if (plan.locs[inst.id] == .reg) plan.locs[inst.id].reg else .rax;
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                try self.asm_buf.movRegMem(dst, ra, 0);
                try self.storeRegToVal(plan, inst.id, dst);
            },
            .store_cell => {
                const ra = try self.loadValToReg(plan, inst.a, .rax);
                const rb = try self.loadValToReg(plan, inst.b, .r10);
                try self.asm_buf.movMemReg(ra, 0, rb);
            },
            .gc_safepoint => {
                _ = try self.emitCallSymbol("__home_rt_gc_safepoint");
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
            // ELF64 ET_REL with external calls MUST have 11 sections (including `.note.GNU-stack` and `.rela.text`) and undefined runtime symbols!
            try testing.expectEqual(@as(u16, 11), std.mem.readInt(u16, elf_bytes[60..62], .little));
            try testing.expect(std.mem.indexOf(u8, elf_bytes, ".note.GNU-stack") != null);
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

test "X64SsaBackend encodes xmm8 to xmm15 as the source and with 32-bit displacements" {
    const testing = std.testing;
    var be = X64SsaBackend.init(testing.allocator, .sysv, .macho);
    defer be.deinit();
    const code = &be.asm_buf.code;

    try be.emitMovapdXmmXmm(0, 9); // must not write xmm1
    try testing.expectEqualSlices(u8, &.{ 0x66, 0x41, 0x0F, 0x28, 0xC1 }, code.items);
    code.clearRetainingCapacity();
    try be.emitMovapdXmmXmm(10, 15);
    try testing.expectEqualSlices(u8, &.{ 0x66, 0x45, 0x0F, 0x28, 0xD7 }, code.items);
    code.clearRetainingCapacity();
    try be.emitSse2SdOp(0x5E, 0, 9); // divsd xmm0, xmm9
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x41, 0x0F, 0x5E, 0xC1 }, code.items);
    code.clearRetainingCapacity();
    try be.emitRoundsd(2, 11, 1);
    try testing.expectEqualSlices(u8, &.{ 0x66, 0x41, 0x0F, 0x3A, 0x0B, 0xD3, 0x01 }, code.items);
    code.clearRetainingCapacity();
    try be.emitMovsdXmmMem(9, .rbp, -512); // must stay a memory operand
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x44, 0x0F, 0x10, 0x8D, 0x00, 0xFE, 0xFF, 0xFF }, code.items);
    code.clearRetainingCapacity();
    try be.emitMovsdMemXmm(.rbp, -512, 9);
    try testing.expectEqualSlices(u8, &.{ 0xF2, 0x44, 0x0F, 0x11, 0x8D, 0x00, 0xFE, 0xFF, 0xFF }, code.items);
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
    // Verify 3-operand `imul r64, r64, 7` (opcode 0x6B) and direct-dst fused `cmovl` (`0F 4C`)!
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x6B) != null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0x4C }) != null);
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

test "X64SsaBackend Wave 11B: native XMM regalloc, leaf zero-prologue, TCO jmp, branchless CLZ32, and compact pow2 mod" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    // 1. Pure leaf f64 function: MUST allocate native XMM regs (`xmm4+`), emit `xorpd` for 0.0,
    //    ZERO `push rbp` (0x55), and ZERO GPR<->XMM `movq` (`66 48 0F 6E`) bounces!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "leafFpAdd", .f64_t);
        try f.param_types.appendSlice(testing.allocator, &.{ .f64_t, .f64_t });
        const b0 = try f.addBlock();
        const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 0 });
        const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
        const z = try f.emit(b0, .{ .id = 0, .op = .const_f64, .ty = .f64_t, .imm_f64 = 0.0 });
        const s1 = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = a, .b = b });
        const s2 = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = s1, .b = z });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = s2 });
        try mod.functions.append(testing.allocator, f);
    }

    // 2. Tail-call function: MUST emit `0xE9 jmp rel32` (not `0xE8 call rel32`) and ZERO `push rbp`!
    {
        var f = try ir.FunctionIr.init(testing.allocator, "tcoBounce", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
        const xp1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = k1 });
        const args = try f.emitCallArgs(&.{xp1});
        const r = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("extTarget"), .args_start = args.start, .args_len = args.len });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = r });
        try mod.functions.append(testing.allocator, f);
    }

    // 3. Branchless CLZ32 (`bsr` + `cmovz`) + compact pow2 mod (`48 83 E0 07`)
    {
        var f = try ir.FunctionIr.init(testing.allocator, "clzAndMod8", .i64_t);
        try f.param_types.append(testing.allocator, .i64_t);
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const c = try f.emit(b0, .{ .id = 0, .op = .math_clz32, .ty = .i64_t, .a = x });
        const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
        const m = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k8 });
        const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = c, .b = m });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
        try mod.functions.append(testing.allocator, f);
    }

    try mod.verify();
    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    for (mod.functions.items) |*func| try be.emitFunction(func, &mod);

    const code = be.asm_buf.code.items;
    const off0 = be.fn_offsets.get("leafFpAdd").?;
    const off1 = be.fn_offsets.get("tcoBounce").?;
    const off2 = be.fn_offsets.get("clzAndMod8").?;

    const f0 = code[off0..off1];
    try testing.expect(f0[0] != 0x55); // zero `push rbp` prologue!
    try testing.expect(std.mem.indexOf(u8, f0, &.{ 0x66, 0x0F, 0x57 }) != null); // xorpd xmm, xmm for 0.0!
    try testing.expect(std.mem.indexOf(u8, f0, &.{ 0x66, 0x48, 0x0F, 0x6E }) == null); // zero GPR<->XMM bounces!

    const f1 = code[off1..off2];
    try testing.expect(f1[0] != 0x55); // zero prologue on tail-call-only fn!
    try testing.expect(std.mem.indexOfScalar(u8, f1, 0xE9) != null); // tail jmp rel32!
    try testing.expect(std.mem.indexOfScalar(u8, f1, 0xE8) == null); // no call rel32!

    const f2 = code[off2..];
    try testing.expect(std.mem.indexOf(u8, f2, &.{ 0x0F, 0xBD }) != null); // direct-dst bsr!
    try testing.expect(std.mem.indexOf(u8, f2, &.{ 0x0F, 0x44 }) != null); // direct-dst branchless cmovz!
    try testing.expect(std.mem.indexOf(u8, f2, &.{ 0x48, 0x83, 0xE0, 0x07 }) != null); // compact 4B `and rax, 7`!
}

test "X64SsaBackend emits fused ROR, MOVSXD/MOVSX sign-extension, and 3-byte SHR-by-1" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "rorAndSext", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const y = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const k56 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 56 });
    const r_hi = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = x, .b = k8 });
    const r_lo = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = x, .b = k56 });
    const ror_v = try f.emit(b0, .{ .id = 0, .op = .bit_or, .ty = .i64_t, .a = r_hi, .b = r_lo }); // ROR r64, 8!
    const k32 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 32 });
    const sh32 = try f.emit(b0, .{ .id = 0, .op = .shl, .ty = .i64_t, .a = y, .b = k32 });
    const sx32 = try f.emit(b0, .{ .id = 0, .op = .shr, .ty = .i64_t, .a = sh32, .b = k32 }); // MOVSXD (0x63)!
    const k1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const half = try f.emit(b0, .{ .id = 0, .op = .ushr, .ty = .i64_t, .a = sx32, .b = k1 }); // 3-byte SHR r64, 1 (0xD1)!
    const kff = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFF });
    const k32m = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0xFFFF_FFFF });
    const zext8 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = y, .b = kff }); // MOVZX r64, r8 (0x0F 0xB6)!
    const zext32 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k32m }); // 32-bit zero-extending MOV (0x89)!
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const mask_xy = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = y });
    const tst_xy = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = mask_xy, .b = k0 }); // reg-reg TEST (0x85)!
    const sel_01 = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = tst_xy, .b = k1, .c = k0 }); // setne al; movzx eax, al!
    const k4 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 4 });
    const y4 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = y, .b = k4 });
    const lea_m4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = x, .b = y4 }); // scaled LEA [x + y*4]!
    const abs_y = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .i64_t, .a = y }); // neg + cmovl (0x0F 0x4C)!
    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = ror_v, .b = half });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = zext8 });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = zext32 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = sel_01 });
    const s5 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = lea_m4 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s5, .b = abs_y });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    try testing.expect(std.mem.indexOfScalar(u8, code, 0xC1) != null); // ror r64, 8
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x63) != null); // movsxd
    try testing.expect(std.mem.indexOfScalar(u8, code, 0xD1) != null); // shr r64, 1
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0xB6 }) != null); // movzbq
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x89) != null); // movl zero-extend 32->64
    try testing.expect(std.mem.indexOfScalar(u8, code, 0x85) != null); // reg-reg test r64, r64
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0x95 }) != null); // direct-dst setne!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0x4C }) != null); // branchless abs cmovl
}

test "X64SsaBackend emits zero-GPR-bounce pure-XMM neg_f64, math_abs, math_min/max, and FP comparisons" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "pureXmmFp", .f64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .f64_t, .f64_t });
    const b0 = try f.addBlock();
    const a = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 0 });
    const b = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .f64_t, .imm_i64 = 1 });
    const na = try f.emit(b0, .{ .id = 0, .op = .neg_f64, .ty = .f64_t, .a = a });
    const ab = try f.emit(b0, .{ .id = 0, .op = .math_abs, .ty = .f64_t, .a = b });
    const mn = try f.emit(b0, .{ .id = 0, .op = .math_min, .ty = .f64_t, .a = na, .b = ab });
    const mx = try f.emit(b0, .{ .id = 0, .op = .math_max, .ty = .f64_t, .a = mn, .b = a });
    const lt = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = mn, .b = mx });
    const ltf = try f.emit(b0, .{ .id = 0, .op = .i64_to_f64, .ty = .f64_t, .a = lt });
    const res = try f.emit(b0, .{ .id = 0, .op = .add_f64, .ty = .f64_t, .a = mx, .b = ltf });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = res });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x66, 0x48, 0x0F, 0x6E }) == null); // zero movq xmm, gpr!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x66, 0x48, 0x0F, 0x7E }) == null); // zero movq gpr, xmm!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x66, 0x0F, 0x73, 0xF1, 0x3F }) != null); // psllq xmm1, 63 (neg_f64)
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x66, 0x0F, 0x73, 0xD1, 0x01 }) != null); // psrlq xmm1, 1 (abs_f64)
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x66, 0x0F, 0x2E }) != null); // pure-XMM ucomisd!
}

test "X64SsaBackend emits Granlund-Montgomery magic-multiplier IMUL instead of IDIV for constant div/mod" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "magicDivMod", .i64_t);
    try f.param_types.append(testing.allocator, .i64_t);
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const k3 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 3 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const k10 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const d3 = try f.emit(b0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k3 });
    const m7 = try f.emit(b0, .{ .id = 0, .op = .mod_i64, .ty = .i64_t, .a = x, .b = k7 });
    const d10 = try f.emit(b0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = k10 });
    const km7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -7 });
    const dm7 = try f.emit(b0, .{ .id = 0, .op = .div_i64, .ty = .i64_t, .a = x, .b = km7 });
    const mul10 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k10 }); // LEA + SHL!
    const lt10 = try f.emit(b0, .{ .id = 0, .op = .cmp_lt, .ty = .bool_t, .a = x, .b = k10 }); // unfused direct-dst setl + movzx!
    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = d3, .b = m7 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = d10 });
    const s3 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = dm7 });
    const s4 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s3, .b = mul10 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s4, .b = lt10 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xF7, 0xEA }) != null); // imulq %r10!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x48, 0xC1, 0xE8, 0x3F }) != null); // shrq $63, %rax!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0x9C }) != null); // unfused direct-dst setl!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0xB6 }) != null); // movzx zero-extend!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xF7, 0xFA }) == null); // ZERO idivq %r10!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x48, 0x99 }) == null); // ZERO cqo!
}

test "X64SsaBackend emits immediate-offset constant-index packed array load/store without rcx SIB" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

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
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Zero `[r10 + rcx*8]` SIB loads/stores!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x8B, 0x04, 0xCA }) == null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x89, 0x04, 0xCA }) == null);
    // Uses `jbe` (`0x76`) for `len <= idx` bounds check!
    try testing.expect(std.mem.indexOf(u8, code, &.{0x76}) != null);
}

test "X64SsaBackend emits compact 3-operand IMUL imm8 and shift/imm32 math_imul without scratch r10" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "imul3Op", .i64_t);
    try f.param_types.append(testing.allocator, .i64_t);
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const k7 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
    const km8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -8 });
    const k8 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 8 });
    const k13 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 13 });
    const m7 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = k7 }); // 3-op IMUL imm8 (6B)
    const mm8 = try f.emit(b0, .{ .id = 0, .op = .mul_i64, .ty = .i64_t, .a = x, .b = km8 }); // shl 3 + neg
    const im8 = try f.emit(b0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = x, .b = k8 }); // shl32 3 + movsxd
    const im13 = try f.emit(b0, .{ .id = 0, .op = .math_imul, .ty = .i64_t, .a = x, .b = k13 }); // 3-op 32-bit IMUL imm8 (6B) + movsxd
    const s1 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = m7, .b = mm8 });
    const s2 = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s1, .b = im8 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = s2, .b = im13 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    try testing.expect(std.mem.indexOf(u8, code, &.{0x6B}) != null); // compact 3-op IMUL imm8!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x0F, 0xAF }) == null); // zero 2-op reg-reg IMUL!
}

test "X64SsaBackend emits compact TEST r8 imm8, select (-1,0) setcc+neg, and test-zero min/max" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "tstImm8AndZeroMin", .i64_t);
    try f.param_types.append(testing.allocator, .i64_t);
    const b0 = try f.addBlock();
    const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const k16 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 16 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const km1 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = -1 });
    const m16 = try f.emit(b0, .{ .id = 0, .op = .bit_and, .ty = .i64_t, .a = x, .b = k16 });
    const nz = try f.emit(b0, .{ .id = 0, .op = .cmp_ne, .ty = .bool_t, .a = m16, .b = z0 });
    const sel_m1 = try f.emit(b0, .{ .id = 0, .op = .select, .ty = .i64_t, .a = nz, .b = km1, .c = z0 });
    const mx0 = try f.emit(b0, .{ .id = 0, .op = .math_max, .ty = .i64_t, .a = x, .b = z0 });
    const tot = try f.emit(b0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = sel_m1, .b = mx0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = tot });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Compact `test r8, 16` (`F6 ... 10` or `A8 10`) instead of 7-byte `REX.W F7 /0 imm32`!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0xF6 }) != null or std.mem.indexOf(u8, code, &.{ 0xA8, 0x10 }) != null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x45, 0x31, 0xD2 }) != null); // xor r10d, r10d
}

test "X64SsaBackend emits direct imm32 memory stores for store_field and packed array writes" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "immMemStores", .void_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .aot_obj_t, .js_array_t, .i64_t });
    const b0 = try f.addBlock();
    const obj = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .aot_obj_t, .imm_i64 = 0 });
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 1 });
    const idx = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 2 });
    const k0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k2 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    const k42 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 42 });
    _ = try f.emit(b0, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = k0, .slot_index = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = k2, .c = k42, .shape_id = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = idx, .c = k0, .shape_id = 1 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Direct `mov qword ptr [r10 + 16], 42` (`49 C7 42 10 2A 00 00 00`)!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xC7, 0x42, 0x10, 0x2A, 0x00, 0x00, 0x00 }) != null);
    // Direct `mov qword ptr [r10 + rcx*8], 0` (`49 C7 04 CA 00 00 00 00`)!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xC7, 0x04, 0xCA, 0x00, 0x00, 0x00, 0x00 }) != null);
    // Zero reg-to-mem `[r10 + rcx*8]` store!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x89, 0x04, 0xCA }) == null);
}

test "X64SsaBackend emits compact TEST r10,r10 + JZ for idx-0 and CMP r10,imm8 for small-idx bounds checks" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "compactIdxBounds", .i64_t);
    try f.param_types.appendSlice(testing.allocator, &.{ .js_array_t, .i64_t });
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const val = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const z0 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    const k5 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 5 });
    _ = try f.emit(b0, .{ .id = 0, .op = .set_packed_elem, .ty = .void_t, .a = arr, .b = k5, .c = val });
    const e0 = try f.emit(b0, .{ .id = 0, .op = .get_packed_elem, .ty = .i64_t, .a = arr, .b = z0 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = e0 });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // `test r10, r10; jz` (`4D 85 D2 74`) for idx == 0!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x4D, 0x85, 0xD2, 0x74 }) != null);
    // 4-byte `cmp r10, 5; jbe` (`49 83 FA 05 76`) for idx == 5!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x83, 0xFA, 0x05, 0x76 }) != null);
    // Zero 7-byte `cmp r10, imm32` (`49 81 FA`)!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x81, 0xFA }) == null);
}

test "X64SsaBackend emits direct imm32 memory store for packed_array_push of constant" {
    const testing = std.testing;
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();

    var f = try ir.FunctionIr.init(testing.allocator, "pushConstImm", .void_t);
    try f.param_types.append(testing.allocator, .js_array_t);
    const b0 = try f.addBlock();
    const arr = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_array_t, .imm_i64 = 0 });
    const k99 = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 99 });
    _ = try f.emit(b0, .{ .id = 0, .op = .packed_array_push, .ty = .void_t, .a = arr, .b = k99 });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });
    try mod.functions.append(testing.allocator, f);
    try mod.verify();

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    // Direct `mov qword ptr [r10 + rcx*8], 99` (`49 C7 04 CA 63 00 00 00`)!
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xC7, 0x04, 0xCA, 0x63, 0x00, 0x00, 0x00 }) != null);
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x89, 0x14, 0xCA }) == null);
}

test "X64SsaBackend inlines box_i64, box_bool, and box_f64 with zero runtime calls" {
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

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    // Zero runtime calls emitted!
    try testing.expectEqual(@as(usize, 0), be.pending_calls.items.len);
    // Uses `cmovp` (`0F 4A`) for NaN canonicalization in `box_f64`!
    try testing.expect(std.mem.indexOf(u8, be.asm_buf.code.items, &.{ 0x0F, 0x4A }) != null);
}

test "X64SsaBackend emits inline fast paths for unbox_i64, unbox_bool, and unbox_f64" {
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

    var be = X64SsaBackend.init(testing.allocator, .sysv, .elf);
    defer be.deinit();
    try be.emitFunction(&mod.functions.items[0], &mod);
    const code = be.asm_buf.code.items;
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xC1, 0xEA, 52 }) != null); // shr r10, 52
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x41, 0x81, 0xFA, 0x3E, 0x04, 0x00, 0x00 }) != null); // cmp r10d, 0x43E
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x83, 0xFA, 0x01 }) != null); // cmp r10, 1
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0xC1, 0xFA, 51 }) != null); // sar r10, 51
    try testing.expect(std.mem.indexOf(u8, code, &.{ 0x49, 0x83, 0xFA, 0xFF }) != null); // cmp r10, -1
}

test "X64SsaBackend reuses GC spill slots without overlapping live values" {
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
                // Mixed operand types use the fixed `.str_concat` slots.
                const left = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = x, .b = strs.items[0] });
                const right = try f.emit(b0, .{ .id = 0, .op = .str_concat, .ty = .js_string_t, .a = strs.items[0], .b = x });
                for (strs.items) |s| _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = s });
                _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = left });
                _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = right });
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

    for ([_]X64Abi{ .sysv, .win64 }) |abi| {
        const format: X64ObjFormat = if (abi == .sysv) .elf else .coff;
        {
            // 20 * 16 strings need far more than 64 slots when none is reused.
            var mod = ir.ModuleIr.init(testing.allocator);
            defer mod.deinit();
            try build(&mod, 20, 16);
            try mod.verify();
            const f = &mod.functions.items[0];
            var be = X64SsaBackend.init(testing.allocator, abi, format);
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

            // The `.str_concat` slots are never shared, and stack maps can name both GC-traced ones.
            const slotOff = struct {
                fn of(pl: *const RegPlan, idx: usize) i32 {
                    return -@as(i32, @intCast((pl.used_callee_count + idx + 1) * 8));
                }
            }.of;
            const a_bit = @as(u64, 1) << plan.str_concat_a_slot_idx;
            const b_bit = @as(u64, 1) << plan.str_concat_b_gc_slot_idx;
            try testing.expect(a_bit != b_bit);
            try testing.expectEqual(@as(u64, 0), plan.gc_slot_bitmap & (a_bit | b_bit));
            try testing.expectEqual(plan.gc_slot_bitmap | a_bit | b_bit, plan.gc_init_slot_bitmap);
            try testing.expectEqual(slotOff(&plan, plan.str_concat_a_slot_idx), plan.str_concat_a_off);
            try testing.expectEqual(slotOff(&plan, plan.str_concat_b_gc_slot_idx), plan.str_concat_b_gc_off);

            // GC slots, other spills and stack objects must stay in separate parts of the frame.
            const gc_end = slotOff(&plan, 63 - @clz(plan.gc_init_slot_bitmap));
            const obj_bytes: i32 = @intCast(std.mem.alignForward(usize, aot_rt.AotObjectHeader.SLOTS_OFFSET + 4 * 8, 16));
            var raw_spills: usize = 0;
            try testing.expect(plan.str_concat_b_raw_off < gc_end);
            for (f.insts.items) |inst| {
                if (inst.op != .alloc_stack_obj) continue;
                const obj_end = plan.stack_obj_offsets[inst.id] + obj_bytes;
                try testing.expect(obj_end <= plan.str_concat_b_raw_off);
                for (f.insts.items) |other| {
                    if (plan.locs[other.id] != .spill or other.ty.isGcTraced()) continue;
                    raw_spills += 1;
                    try testing.expect(plan.locs[other.id].spill < gc_end);
                    try testing.expect(plan.locs[other.id].spill != plan.str_concat_b_raw_off);
                    try testing.expect(plan.locs[other.id].spill >= obj_end);
                }
            }
            try testing.expect(raw_spills > 0);
            try be.emitFunction(f, &mod);
        }
        {
            // More than 64 live at the same safepoint cannot be described, so it still fails.
            var mod = ir.ModuleIr.init(testing.allocator);
            defer mod.deinit();
            try build(&mod, 1, 90);
            try mod.verify();
            var be = X64SsaBackend.init(testing.allocator, abi, format);
            defer be.deinit();
            try testing.expectError(error.TooManyGcSpillSlots, be.buildRegPlan(&mod.functions.items[0]));
        }
    }
}

test "X64SsaBackend closure call stack maps leave out dead GC values" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var mod = ir.ModuleIr.init(alloc);
    defer mod.deinit();
    // Enough strings live at once to fill the callee-saved registers and spill the rest.
    var dead: [16]ir.ValueId = undefined;
    var live: [16]ir.ValueId = undefined;
    {
        var f = try ir.FunctionIr.init(alloc, "closureSafepoint", .void_t);
        try f.param_types.appendSlice(alloc, &.{ .i64_t, .js_closure_t });
        const b0 = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
        const callee = try f.emit(b0, .{ .id = 0, .op = .param, .ty = .js_closure_t, .imm_i64 = 1 });
        for (&dead, &live) |*d, *l| {
            d.* = try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
            l.* = try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
        }
        for (dead) |d| _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = d });
        _ = try f.emit(b0, .{ .id = 0, .op = .call_closure, .ty = .void_t, .a = callee });
        for (live) |l| _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = l });
        _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t });
        try mod.functions.append(alloc, f);
    }
    try mod.verify();
    const f = &mod.functions.items[0];

    for ([_]X64Abi{ .sysv, .win64 }) |abi| {
        var be = X64SsaBackend.init(alloc, abi, if (abi == .sysv) .elf else .coff);
        defer be.deinit();
        var plan = try be.buildRegPlan(f);
        defer plan.deinit(alloc);
        try be.emitFunction(f, &mod);

        // The closure call is the only indirect call, so its return address identifies its stack map.
        const call_r10 = [_]u8{ 0x41, 0xFF, 0xD2 };
        const return_pc = std.mem.indexOf(u8, be.asm_buf.code.items, &call_r10).? + call_r10.len;
        const map = for (be.stackmaps.items) |sm| {
            if (sm.return_pc == return_pc) break sm;
        } else return error.MissingStackMap;

        for ([_][]const ir.ValueId{ &dead, &live }, [_]bool{ false, true }) |vals, expect_live| {
            var in_regs: usize = 0;
            var in_slots: usize = 0;
            for (vals) |v| {
                const marked = switch (plan.locs[v]) {
                    .reg => |r| blk: {
                        in_regs += 1;
                        const bit = std.mem.indexOfScalar(x64.Register, &CALLEE_REGS, r).?;
                        break :blk map.reg_bitmap >> @intCast(bit) & 1 != 0;
                    },
                    .spill => |off| blk: {
                        in_slots += 1;
                        const bit = @divExact(-off, 8) - @as(i32, @intCast(plan.used_callee_count)) - 1;
                        break :blk map.stack_slot_bitmap >> @intCast(bit) & 1 != 0;
                    },
                    else => return error.UnexpectedLocation,
                };
                try testing.expectEqual(expect_live, marked);
            }
            try testing.expect(in_regs > 0 and in_slots > 0);
        }
    }
}
