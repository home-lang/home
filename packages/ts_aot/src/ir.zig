//! Target-Independent Typed Block-Argument SSA AOT IR & Verifier (#1082, D007, D017).
//!
//! All JS/TS functions (Tier-A unboxed/fixed-offset and Tier-B NaN-boxed dynamic) lower into
//! this compact SSA IR before optimization (`opt.zig`) and native backend emission
//! (`backend_arm64.zig`, `backend_x64.zig`).

const std = @import("std");

pub const ValueId = u32;
pub const BlockId = u32;
pub const InstId = u32;
pub const NONE_VAL: ValueId = std.math.maxInt(u32);

pub const ValType = enum(u8) {
    void_t,
    i32_t,
    i64_t,
    f64_t,
    bool_t,
    nanbox_t,
    aot_obj_t,
    js_string_t,
    js_array_t,
    js_closure_t,
    raw_ptr_t,

    pub fn isGcTraced(self: ValType) bool {
        return switch (self) {
            .nanbox_t, .aot_obj_t, .js_string_t, .js_array_t, .js_closure_t => true,
            else => false,
        };
    }

    pub fn isFloat(self: ValType) bool {
        return self == .f64_t;
    }

    pub fn name(self: ValType) []const u8 {
        return switch (self) {
            .void_t => "void",
            .i32_t => "i32",
            .i64_t => "i64",
            .f64_t => "f64",
            .bool_t => "bool",
            .nanbox_t => "nanbox",
            .aot_obj_t => "aot_obj",
            .js_string_t => "str",
            .js_array_t => "arr",
            .js_closure_t => "closure",
            .raw_ptr_t => "ptr",
        };
    }
};

pub const Opcode = enum(u8) {
    param,
    const_i64,
    const_f64,
    const_bool,
    const_str,
    const_undef,
    const_null,

    // Unboxed integer & float arithmetic
    add_i64,
    sub_i64,
    mul_i64,
    div_i64,
    mod_i64,
    neg_i64,
    bit_and,
    bit_or,
    bit_xor,
    bit_not,
    shl,
    shr,
    ushr,
    add_f64,
    sub_f64,
    mul_f64,
    div_f64,
    mod_f64,
    neg_f64,

    // Hardware & runtime math intrinsics
    math_sqrt,
    math_abs,
    math_floor,
    math_ceil,
    math_trunc,
    math_round,
    math_min,
    math_max,
    math_imul,
    math_clz32,
    math_pow,
    math_sin,
    math_cos,
    math_tan,
    math_exp,
    math_log,
    math_log2,
    math_log10,
    math_fround,
    math_cbrt,
    math_expm1,
    math_log1p,

    // Branchless conditional select (`a ? b : c` -> ARM64 CSEL / x64 CMOV)
    select,

    // Comparisons (produce bool_t)
    cmp_eq,
    cmp_ne,
    cmp_lt,
    cmp_le,
    cmp_gt,
    cmp_ge,

    // Representation transitions (fused/eliminated by opt.zig)
    i64_to_f64,
    f64_to_i64,
    box_i64,
    box_f64,
    box_bool,
    unbox_i64,
    unbox_f64,
    unbox_bool,

    // Mutable stack locals (mem2reg-ready loop/branch slots)
    alloc_local,
    load_local,
    store_local,

    // AotObject & CompiledShape operations
    alloc_aot_obj,
    alloc_stack_obj,
    load_field,
    store_field,
    shape_guard,
    get_prop_ic,
    set_prop_ic,

    // Dynamic arrays, packed unboxed arrays, closures, cells, strings
    alloc_array,
    array_push,
    array_len,
    get_elem,
    set_elem,
    alloc_packed_array,
    alloc_packed_array_sized,
    packed_array_push,
    packed_array_pop,
    packed_array_fill,
    packed_array_index_of,
    packed_array_reverse,
    packed_array_slice,
    packed_array_join,
    get_packed_elem,
    set_packed_elem,
    packed_array_sum_i64,
    packed_array_sum_f64,
    alloc_closure,
    call_closure,
    load_closure_env,
    alloc_cell,
    load_cell,
    store_cell,
    str_concat,
    str_len,
    str_eq,
    str_char_code_at,
    str_index_of,
    str_slice,
    str_substring,
    str_ends_with,
    str_trim,
    str_to_upper,
    str_to_lower,
    str_repeat,
    str_to_f64,
    i64_to_str,
    f64_to_str,
    bool_to_str,
    typeof_val,

    // Runtime & static calls
    call_static,
    call_rt,
    print_i64,
    print_f64,
    print_str,
    print_val,
    print_i64_raw,
    print_f64_raw,
    print_str_raw,
    print_val_raw,
    print_space,
    print_nl,
    gc_safepoint,

    // Exceptions & Coroutines
    throw_exc,
    catch_exc,
    coro_suspend,

    // Terminators
    br,
    br_if,
    ret,

    pub fn isTerminator(self: Opcode) bool {
        return self == .br or self == .br_if or self == .ret or self == .throw_exc;
    }

    pub fn mayTrap(self: Opcode) bool {
        return self == .div_i64 or self == .mod_i64 or self == .str_repeat;
    }

    pub fn hasSideEffects(self: Opcode) bool {
        return switch (self) {
            .store_local,
            .store_field,
            .get_prop_ic,
            .set_prop_ic,
            .array_push,
            .set_elem,
            .packed_array_push,
            .packed_array_pop,
            .packed_array_fill,
            .packed_array_reverse,
            .set_packed_elem,
            .store_cell,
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
            .gc_safepoint,
            .throw_exc,
            .catch_exc,
            .coro_suspend,
            .shape_guard,
            .br,
            .br_if,
            .ret,
            => true,
            else => false,
        };
    }
};

pub const Inst = struct {
    id: ValueId,
    op: Opcode,
    ty: ValType,
    a: ValueId = NONE_VAL,
    b: ValueId = NONE_VAL,
    c: ValueId = NONE_VAL,
    imm_i64: i64 = 0,
    imm_f64: f64 = 0.0,
    shape_id: u32 = 0,
    slot_index: u16 = 0,
    target_block: BlockId = 0,
    else_block: BlockId = 0,
    catch_block: ?BlockId = null,
    symbol: ?[]const u8 = null,
    args_start: u32 = 0,
    args_len: u16 = 0,
    line: u32 = 0,
    dead: bool = false,
};

pub const BasicBlock = struct {
    id: BlockId,
    is_cold: bool = false,
    is_catch_pad: bool = false,
    is_dead: bool = false,
    insts: std.ArrayListUnmanaged(InstId) = .empty,

    pub fn deinit(self: *BasicBlock, allocator: std.mem.Allocator) void {
        self.insts.deinit(allocator);
    }
};

pub const FunctionIr = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    param_types: std.ArrayListUnmanaged(ValType) = .empty,
    return_type: ValType = .i64_t,
    is_async: bool = false,
    is_generator: bool = false,
    blocks: std.ArrayListUnmanaged(BasicBlock) = .empty,
    insts: std.ArrayListUnmanaged(Inst) = .empty,
    call_args: std.ArrayListUnmanaged(ValueId) = .empty,
    owned_symbols: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, ret_ty: ValType) !FunctionIr {
        return .{
            .allocator = allocator,
            .name = try allocator.dupe(u8, name),
            .return_type = ret_ty,
        };
    }

    pub fn deinit(self: *FunctionIr) void {
        self.allocator.free(self.name);
        self.param_types.deinit(self.allocator);
        for (self.blocks.items) |*b| b.deinit(self.allocator);
        self.blocks.deinit(self.allocator);
        self.insts.deinit(self.allocator);
        self.call_args.deinit(self.allocator);
        for (self.owned_symbols.items) |s| self.allocator.free(s);
        self.owned_symbols.deinit(self.allocator);
    }

    pub fn addBlock(self: *FunctionIr) !BlockId {
        const id: BlockId = @intCast(self.blocks.items.len);
        try self.blocks.append(self.allocator, .{ .id = id });
        return id;
    }

    pub fn internSymbol(self: *FunctionIr, sym: []const u8) ![]const u8 {
        const dup = try self.allocator.dupe(u8, sym);
        try self.owned_symbols.append(self.allocator, dup);
        return dup;
    }

    pub fn emit(self: *FunctionIr, block: BlockId, inst_in: Inst) !ValueId {
        const id: ValueId = @intCast(self.insts.items.len);
        var inst = inst_in;
        inst.id = id;
        try self.insts.append(self.allocator, inst);
        try self.blocks.items[block].insts.append(self.allocator, id);
        return id;
    }

    pub fn emitCallArgs(self: *FunctionIr, args: []const ValueId) !struct { start: u32, len: u16 } {
        const start: u32 = @intCast(self.call_args.items.len);
        try self.call_args.appendSlice(self.allocator, args);
        return .{ .start = start, .len = @intCast(args.len) };
    }

    pub fn argSlice(self: *const FunctionIr, inst: Inst) []const ValueId {
        return self.call_args.items[inst.args_start .. inst.args_start + inst.args_len];
    }

    /// Pretty-print SSA IR (`--dump-ir`) for debugging and snapshot testing.
    pub fn dump(self: *const FunctionIr, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        const hdr = try std.fmt.allocPrint(allocator, "fn @{s}(", .{self.name});
        defer allocator.free(hdr);
        try out.appendSlice(allocator, hdr);
        for (self.param_types.items, 0..) |pt, i| {
            if (i > 0) try out.appendSlice(allocator, ", ");
            try out.appendSlice(allocator, pt.name());
        }
        const ret_hdr = try std.fmt.allocPrint(allocator, ") -> {s} {{\n", .{self.return_type.name()});
        defer allocator.free(ret_hdr);
        try out.appendSlice(allocator, ret_hdr);

        for (self.blocks.items) |blk| {
            const b_hdr = try std.fmt.allocPrint(allocator, "  bb{d}{s}:\n", .{
                blk.id,
                if (blk.is_cold) " [cold]" else "",
            });
            defer allocator.free(b_hdr);
            try out.appendSlice(allocator, b_hdr);
            for (blk.insts.items) |iid| {
                const inst = self.insts.items[iid];
                if (inst.dead) continue;
                const line = try std.fmt.allocPrint(
                    allocator,
                    "    %{d}: {s} = {s}",
                    .{ inst.id, inst.ty.name(), @tagName(inst.op) },
                );
                defer allocator.free(line);
                try out.appendSlice(allocator, line);
                if (inst.a != NONE_VAL) {
                    const sa = try std.fmt.allocPrint(allocator, " %{d}", .{inst.a});
                    defer allocator.free(sa);
                    try out.appendSlice(allocator, sa);
                }
                if (inst.b != NONE_VAL) {
                    const sb = try std.fmt.allocPrint(allocator, ", %{d}", .{inst.b});
                    defer allocator.free(sb);
                    try out.appendSlice(allocator, sb);
                }
                if (inst.op == .const_i64) {
                    const si = try std.fmt.allocPrint(allocator, " {d}", .{inst.imm_i64});
                    defer allocator.free(si);
                    try out.appendSlice(allocator, si);
                } else if (inst.op == .const_f64) {
                    const sf = try std.fmt.allocPrint(allocator, " {d}", .{inst.imm_f64});
                    defer allocator.free(sf);
                    try out.appendSlice(allocator, sf);
                } else if (inst.op == .br) {
                    const sb = try std.fmt.allocPrint(allocator, " bb{d}", .{inst.target_block});
                    defer allocator.free(sb);
                    try out.appendSlice(allocator, sb);
                } else if (inst.op == .br_if) {
                    const sb = try std.fmt.allocPrint(allocator, " bb{d}, bb{d}", .{ inst.target_block, inst.else_block });
                    defer allocator.free(sb);
                    try out.appendSlice(allocator, sb);
                } else if (inst.symbol) |sym| {
                    const ss = try std.fmt.allocPrint(allocator, " @{s}", .{sym});
                    defer allocator.free(ss);
                    try out.appendSlice(allocator, ss);
                }
                try out.append(allocator, '\n');
            }
        }
        try out.appendSlice(allocator, "}\n");
        return out.toOwnedSlice(allocator);
    }
};

pub const VerifyError = error{
    EmptyFunction,
    MissingTerminator,
    InvalidOperand,
    InvalidBlockTarget,
    TypeMismatch,
};

/// Structural & type verifier run before and after every SSA optimization pass (#1082).
pub fn verifyFunction(f: *const FunctionIr) VerifyError!void {
    if (f.blocks.items.len == 0) return error.EmptyFunction;
    const n_insts: u32 = @intCast(f.insts.items.len);
    const n_blocks: u32 = @intCast(f.blocks.items.len);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        var saw_term = false;
        for (blk.insts.items) |iid| {
            if (iid >= n_insts) return error.InvalidOperand;
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            if (inst.a != NONE_VAL and (inst.a >= n_insts or f.insts.items[inst.a].dead)) return error.InvalidOperand;
            if (inst.b != NONE_VAL and (inst.b >= n_insts or f.insts.items[inst.b].dead)) return error.InvalidOperand;
            if (inst.c != NONE_VAL and (inst.c >= n_insts or f.insts.items[inst.c].dead)) return error.InvalidOperand;
            if (inst.op == .select and (inst.a == NONE_VAL or inst.b == NONE_VAL or inst.c == NONE_VAL)) {
                return error.InvalidOperand;
            }
            if (inst.args_len > 0) {
                const args_end = @as(usize, inst.args_start) + @as(usize, inst.args_len);
                if (args_end > f.call_args.items.len) return error.InvalidOperand;
                for (f.call_args.items[inst.args_start..args_end]) |av| {
                    if (av >= n_insts or f.insts.items[av].dead) return error.InvalidOperand;
                }
            }

            if (inst.op == .br and (inst.target_block >= n_blocks or f.blocks.items[inst.target_block].is_dead)) return error.InvalidBlockTarget;
            if (inst.op == .br_if and (inst.target_block >= n_blocks or inst.else_block >= n_blocks or
                f.blocks.items[inst.target_block].is_dead or f.blocks.items[inst.else_block].is_dead))
            {
                return error.InvalidBlockTarget;
            }
            if (inst.catch_block) |cb| {
                if (cb >= n_blocks or f.blocks.items[cb].is_dead) return error.InvalidBlockTarget;
            }
            if (inst.op == .add_f64 or inst.op == .sub_f64 or inst.op == .mul_f64 or inst.op == .div_f64 or inst.op == .mod_f64) {
                if (inst.ty != .f64_t) return error.TypeMismatch;
            }
            if (inst.op.isTerminator()) saw_term = true;
        }
        if (!saw_term) return error.MissingTerminator;
    }
}

pub const ModuleIr = struct {
    allocator: std.mem.Allocator,
    functions: std.ArrayListUnmanaged(FunctionIr) = .empty,
    /// Static UTF-8 string pool indexed by `.const_str` `imm_i64` (emitted into `.rodata`).
    strings: std.ArrayListUnmanaged([]u8) = .empty,
    /// O(1) string-pool deduplication index (keys borrow slices owned by `strings`).
    string_index: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) ModuleIr {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ModuleIr) void {
        for (self.functions.items) |*f| f.deinit();
        self.functions.deinit(self.allocator);
        self.string_index.deinit(self.allocator);
        for (self.strings.items) |s| self.allocator.free(s);
        self.strings.deinit(self.allocator);
    }

    pub fn addString(self: *ModuleIr, text: []const u8) !u32 {
        if (self.string_index.get(text)) |existing_id| return existing_id;
        const id: u32 = @intCast(self.strings.items.len);
        const duped = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(duped);
        try self.strings.append(self.allocator, duped);
        try self.string_index.put(self.allocator, duped, id);
        return id;
    }

    pub fn verify(self: *const ModuleIr) VerifyError!void {
        for (self.functions.items) |*f| try verifyFunction(f);
    }
};

test "SSA AOT IR constructs, verifies, catches invalid IR fail-closed, and dumps cleanly (#1082)" {
    const testing = std.testing;
    var f = try FunctionIr.init(testing.allocator, "add2", .i64_t);
    defer f.deinit();
    try f.param_types.appendSlice(testing.allocator, &.{ .i64_t, .i64_t });

    const bb0 = try f.addBlock();
    const p0 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 0 });
    const p1 = try f.emit(bb0, .{ .id = 0, .op = .param, .ty = .i64_t, .imm_i64 = 1 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = p0, .b = p1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = sum });

    try verifyFunction(&f);
    const txt = try f.dump(testing.allocator);
    defer testing.allocator.free(txt);
    try testing.expect(std.mem.indexOf(u8, txt, "fn @add2(i64, i64) -> i64") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "add_i64 %0, %1") != null);

    // Invalid IR (missing terminator) MUST fail closed!
    var bad = try FunctionIr.init(testing.allocator, "bad", .i64_t);
    defer bad.deinit();
    const b0 = try bad.addBlock();
    _ = try bad.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    try testing.expectError(error.MissingTerminator, verifyFunction(&bad));
}
