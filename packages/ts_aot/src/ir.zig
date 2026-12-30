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
    load_closure_fn,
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
    symbol_index: std.StringHashMapUnmanaged([]const u8) = .empty,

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
        self.symbol_index.deinit(self.allocator);
        for (self.owned_symbols.items) |s| self.allocator.free(s);
        self.owned_symbols.deinit(self.allocator);
    }

    pub fn addBlock(self: *FunctionIr) !BlockId {
        const id: BlockId = @intCast(self.blocks.items.len);
        try self.blocks.append(self.allocator, .{ .id = id });
        return id;
    }

    pub fn internSymbol(self: *FunctionIr, sym: []const u8) ![]const u8 {
        if (self.symbol_index.get(sym)) |existing| return existing;
        const dup = try self.allocator.dupe(u8, sym);
        errdefer self.allocator.free(dup);
        try self.owned_symbols.ensureUnusedCapacity(self.allocator, 1);
        try self.symbol_index.ensureUnusedCapacity(self.allocator, 1);
        self.owned_symbols.appendAssumeCapacity(dup);
        self.symbol_index.putAssumeCapacity(dup, dup);
        return dup;
    }

    pub fn emit(self: *FunctionIr, block: BlockId, inst_in: Inst) !ValueId {
        var inst = inst_in;
        // JavaScript numbers may be f64, but these operands are read from integer registers.
        switch (inst.op) {
            .add_i64, .sub_i64 => {
                inst.a = try self.emitAsInteger(block, inst.a);
                inst.b = try self.emitAsInteger(block, inst.b);
            },
            .alloc_packed_array_sized => inst.a = try self.emitAsInteger(block, inst.a),
            .get_packed_elem, .set_packed_elem, .str_char_code_at, .str_repeat => {
                inst.b = try self.emitAsInteger(block, inst.b);
            },
            .str_slice, .str_substring => {
                inst.b = try self.emitAsInteger(block, inst.b);
                inst.c = try self.emitAsInteger(block, inst.c);
            },
            else => {},
        }
        return self.appendInst(block, inst);
    }

    fn appendInst(self: *FunctionIr, block: BlockId, inst_in: Inst) !ValueId {
        const id: ValueId = @intCast(self.insts.items.len);
        var inst = inst_in;
        inst.id = id;
        try self.insts.append(self.allocator, inst);
        try self.blocks.items[block].insts.append(self.allocator, id);
        return id;
    }

    fn emitAsInteger(self: *FunctionIr, block: BlockId, v: ValueId) !ValueId {
        if (v == NONE_VAL or v >= self.insts.items.len or self.insts.items[v].ty != .f64_t) return v;
        return self.appendInst(block, .{ .id = 0, .op = .f64_to_i64, .ty = .i64_t, .a = v });
    }

    pub const CallArgs = struct { start: u32, len: u16 };

    pub fn emitCallArgs(self: *FunctionIr, args: []const ValueId) !CallArgs {
        const start: u32 = @intCast(self.call_args.items.len);
        try self.call_args.appendSlice(self.allocator, args);
        return .{ .start = start, .len = @intCast(args.len) };
    }

    pub fn argSlice(self: *const FunctionIr, inst: Inst) []const ValueId {
        return self.call_args.items[inst.args_start .. inst.args_start + inst.args_len];
    }

    /// Compact dead instruction tombstones, dead block lists, and dead call-arg spans in O(I).
    /// Returns the number of dead instruction slots reclaimed.
    pub fn compactDeadInsts(self: *FunctionIr, allocator: std.mem.Allocator) !usize {
        const n = self.insts.items.len;
        if (n == 0) return 0;

        // Mark instructions that belong to at least one live block and are not dead.
        const keep = try allocator.alloc(bool, n);
        defer allocator.free(keep);
        @memset(keep, false);

        var live_count: usize = 0;
        for (self.blocks.items) |blk| {
            if (blk.is_dead) continue;
            for (blk.insts.items) |iid| {
                if (iid < n and !self.insts.items[iid].dead and !keep[iid]) {
                    keep[iid] = true;
                    live_count += 1;
                }
            }
        }
        if (live_count == n) return 0;

        const id_map = try allocator.alloc(ValueId, n);
        defer allocator.free(id_map);
        @memset(id_map, NONE_VAL);

        var new_insts: std.ArrayListUnmanaged(Inst) = .empty;
        errdefer new_insts.deinit(self.allocator);
        try new_insts.ensureTotalCapacity(self.allocator, live_count);

        for (self.insts.items, 0..) |inst, old_idx| {
            if (!keep[old_idx]) continue;
            const new_id: ValueId = @intCast(new_insts.items.len);
            id_map[old_idx] = new_id;
            var copy = inst;
            copy.id = new_id;
            new_insts.appendAssumeCapacity(copy);
        }

        // Rebuild compacted call_args and remap all operands.
        var new_call_args: std.ArrayListUnmanaged(ValueId) = .empty;
        errdefer new_call_args.deinit(self.allocator);

        for (new_insts.items) |*inst| {
            if (inst.a != NONE_VAL) inst.a = id_map[inst.a];
            if (inst.b != NONE_VAL) inst.b = id_map[inst.b];
            if (inst.c != NONE_VAL) inst.c = id_map[inst.c];
            if (inst.args_len > 0) {
                const old_args = self.call_args.items[inst.args_start .. inst.args_start + inst.args_len];
                const new_start: u32 = @intCast(new_call_args.items.len);
                try new_call_args.ensureUnusedCapacity(self.allocator, old_args.len);
                for (old_args) |oa| {
                    new_call_args.appendAssumeCapacity(if (oa != NONE_VAL and oa < n) id_map[oa] else oa);
                }
                inst.args_start = new_start;
            } else {
                // The old start may lie past the end of the compacted list.
                inst.args_start = 0;
            }
        }

        // Rewrite block instruction lists in-place.
        for (self.blocks.items) |*blk| {
            if (blk.is_dead) {
                blk.insts.clearRetainingCapacity();
                continue;
            }
            var w: usize = 0;
            for (blk.insts.items) |old_iid| {
                if (old_iid < n and id_map[old_iid] != NONE_VAL) {
                    blk.insts.items[w] = id_map[old_iid];
                    w += 1;
                }
            }
            blk.insts.items.len = w;
        }

        self.insts.deinit(self.allocator);
        self.insts = new_insts;
        self.call_args.deinit(self.allocator);
        self.call_args = new_call_args;
        return n - live_count;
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
            if (blk.is_dead) continue;
            const b_hdr = try std.fmt.allocPrint(allocator, "  bb{d}{s}{s}:\n", .{
                blk.id,
                if (blk.is_cold) " [cold]" else "",
                if (blk.is_catch_pad) " [catch]" else "",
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
                if (inst.c != NONE_VAL) {
                    const sc = try std.fmt.allocPrint(allocator, ", %{d}", .{inst.c});
                    defer allocator.free(sc);
                    try out.appendSlice(allocator, sc);
                }
                if (inst.op == .const_i64 or inst.op == .param) {
                    const si = try std.fmt.allocPrint(allocator, " {d}", .{inst.imm_i64});
                    defer allocator.free(si);
                    try out.appendSlice(allocator, si);
                } else if (inst.op == .const_bool) {
                    try out.appendSlice(allocator, if (inst.imm_i64 != 0) " true" else " false");
                } else if (inst.op == .const_str) {
                    const ss = try std.fmt.allocPrint(allocator, " str#{d}", .{inst.imm_i64});
                    defer allocator.free(ss);
                    try out.appendSlice(allocator, ss);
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
                if (inst.args_len > 0) {
                    try out.append(allocator, '(');
                    for (self.argSlice(inst), 0..) |av, ai| {
                        if (ai > 0) try out.appendSlice(allocator, ", ");
                        const sa = try std.fmt.allocPrint(allocator, "%{d}", .{av});
                        defer allocator.free(sa);
                        try out.appendSlice(allocator, sa);
                    }
                    try out.append(allocator, ')');
                }
                if (inst.op == .load_field or inst.op == .store_field) {
                    const sf = try std.fmt.allocPrint(allocator, " [slot={d}]", .{inst.slot_index});
                    defer allocator.free(sf);
                    try out.appendSlice(allocator, sf);
                } else if (inst.op == .shape_guard or inst.op == .alloc_aot_obj or inst.op == .alloc_stack_obj) {
                    const sh = try std.fmt.allocPrint(allocator, " [shape={d}]", .{inst.shape_id});
                    defer allocator.free(sh);
                    try out.appendSlice(allocator, sh);
                } else if ((inst.op == .get_packed_elem or inst.op == .set_packed_elem) and inst.shape_id == 1) {
                    try out.appendSlice(allocator, " [unchecked]");
                }
                if (inst.catch_block) |cb| {
                    const sc = try std.fmt.allocPrint(allocator, " unwind bb{d}", .{cb});
                    defer allocator.free(sc);
                    try out.appendSlice(allocator, sc);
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
    MidBlockTerminator,
    InvalidOperand,
    InvalidBlockTarget,
    TypeMismatch,
};

/// Structural & type verifier run before and after every SSA optimization pass (#1082).
pub fn verifyFunction(f: *const FunctionIr) VerifyError!void {
    if (f.blocks.items.len == 0) return error.EmptyFunction;
    const n_insts: u32 = @intCast(f.insts.items.len);
    const n_blocks: u32 = @intCast(f.blocks.items.len);

    // O(B) intra-block def-before-use tracking (replaces O(B^2) nested scan).
    const blk_pos = f.allocator.alloc(u32, n_insts) catch null;
    defer if (blk_pos) |bp| f.allocator.free(bp);
    if (blk_pos) |bp| @memset(bp, NONE_VAL);

    for (f.blocks.items) |blk| {
        if (blk.is_dead) continue;
        if (blk_pos) |bp| {
            for (blk.insts.items, 0..) |iid, pos| {
                if (iid < n_insts and !f.insts.items[iid].dead) bp[iid] = @intCast(pos);
            }
        }
        defer if (blk_pos) |bp| {
            for (blk.insts.items) |iid| {
                if (iid < n_insts) bp[iid] = NONE_VAL;
            }
        };
        var saw_term = false;
        for (blk.insts.items, 0..) |iid, pos| {
            if (iid >= n_insts) return error.InvalidOperand;
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            if (saw_term) return error.MidBlockTerminator;
            if (inst.a != NONE_VAL and (inst.a >= n_insts or f.insts.items[inst.a].dead)) return error.InvalidOperand;
            if (inst.b != NONE_VAL and (inst.b >= n_insts or f.insts.items[inst.b].dead)) return error.InvalidOperand;
            if (inst.c != NONE_VAL and (inst.c >= n_insts or f.insts.items[inst.c].dead)) return error.InvalidOperand;
            // Self-referential operand is never legal in SSA.
            if (inst.a == iid or inst.b == iid or inst.c == iid) return error.InvalidOperand;
            // Intra-block def-before-use check: an operand defined later in the same block violates dominance.
            if (blk_pos) |bp| {
                const p32: u32 = @intCast(pos);
                inline for (.{ inst.a, inst.b, inst.c }) |opnd| {
                    if (opnd != NONE_VAL and bp[opnd] != NONE_VAL and bp[opnd] > p32) {
                        return error.InvalidOperand;
                    }
                }
            } else if (inst.a != NONE_VAL or inst.b != NONE_VAL or inst.c != NONE_VAL) {
                for (blk.insts.items[pos + 1 ..]) |later_id| {
                    if (later_id < n_insts and !f.insts.items[later_id].dead) {
                        if (later_id == inst.a or later_id == inst.b or later_id == inst.c) {
                            return error.InvalidOperand;
                        }
                    }
                }
            }
            if (inst.op == .select and (inst.a == NONE_VAL or inst.b == NONE_VAL or inst.c == NONE_VAL)) {
                return error.InvalidOperand;
            }
            if (inst.op == .br_if and inst.a == NONE_VAL) {
                return error.InvalidOperand;
            }
            if ((inst.op == .load_local or inst.op == .store_local) and
                (inst.a == NONE_VAL or f.insts.items[inst.a].op != .alloc_local))
            {
                return error.InvalidOperand;
            }
            if (inst.op == .const_str and inst.imm_i64 < 0) return error.InvalidOperand;
            if (inst.args_len > 0) {
                const args_end = @as(usize, inst.args_start) + @as(usize, inst.args_len);
                if (args_end > f.call_args.items.len) return error.InvalidOperand;
                const p32: u32 = @intCast(pos);
                for (f.call_args.items[inst.args_start..args_end]) |av| {
                    if (av >= n_insts or f.insts.items[av].dead or av == iid) return error.InvalidOperand;
                    // Intra-block def-before-use check on call arguments too.
                    if (blk_pos) |bp| {
                        if (bp[av] != NONE_VAL and bp[av] > p32) return error.InvalidOperand;
                    } else {
                        for (blk.insts.items[pos + 1 ..]) |later_id| {
                            if (later_id == av and !f.insts.items[later_id].dead) return error.InvalidOperand;
                        }
                    }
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
            if (inst.op == .add_f64 or inst.op == .sub_f64 or inst.op == .mul_f64 or inst.op == .div_f64 or inst.op == .mod_f64 or inst.op == .const_f64) {
                if (inst.ty != .f64_t) return error.TypeMismatch;
            }
            if (inst.op == .const_bool and inst.ty != .bool_t) return error.TypeMismatch;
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
        try self.string_index.ensureUnusedCapacity(self.allocator, 1);
        try self.strings.append(self.allocator, duped);
        self.string_index.putAssumeCapacity(duped, id);
        return id;
    }

    /// Garbage-collect unreferenced entries in `strings` after constant folding / dead function
    /// stripping and remap all live `.const_str` instructions to the compacted indices.
    pub fn gcUnusedStrings(self: *ModuleIr, allocator: std.mem.Allocator) !usize {
        const n_str = self.strings.items.len;
        if (n_str == 0) return 0;

        const used = try allocator.alloc(bool, n_str);
        defer allocator.free(used);
        @memset(used, false);

        for (self.functions.items) |*f| {
            for (f.blocks.items) |blk| {
                if (blk.is_dead) continue;
                for (blk.insts.items) |iid| {
                    const inst = f.insts.items[iid];
                    if (!inst.dead and (inst.op == .const_str or inst.op == .get_prop_ic or inst.op == .set_prop_ic) and inst.imm_i64 >= 0 and @as(usize, @intCast(inst.imm_i64)) < n_str) {
                        used[@intCast(inst.imm_i64)] = true;
                    }
                }
            }
        }

        var used_count: usize = 0;
        for (used) |u| {
            if (u) used_count += 1;
        }
        if (used_count == n_str) return 0;

        const remap = try allocator.alloc(u32, n_str);
        defer allocator.free(remap);
        @memset(remap, 0);

        // Pre-reserve index capacity BEFORE mutating or freeing any strings so
        // OOM can never leave freed pointers still referenced in `strings`.
        try self.string_index.ensureTotalCapacity(self.allocator, @intCast(used_count));
        self.string_index.clearRetainingCapacity();
        var write_idx: usize = 0;
        for (self.strings.items, 0..) |s, old_idx| {
            if (used[old_idx]) {
                const new_id: u32 = @intCast(write_idx);
                remap[old_idx] = new_id;
                self.strings.items[write_idx] = s;
                self.string_index.putAssumeCapacity(s, new_id);
                write_idx += 1;
            } else {
                self.allocator.free(s);
            }
        }
        self.strings.items.len = write_idx;

        for (self.functions.items) |*f| {
            for (f.blocks.items) |blk| {
                if (blk.is_dead) continue;
                for (blk.insts.items) |iid| {
                    const inst = &f.insts.items[iid];
                    if (!inst.dead and (inst.op == .const_str or inst.op == .get_prop_ic or inst.op == .set_prop_ic) and inst.imm_i64 >= 0 and @as(usize, @intCast(inst.imm_i64)) < n_str) {
                        inst.imm_i64 = remap[@intCast(inst.imm_i64)];
                    }
                }
            }
        }
        return n_str - write_idx;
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

    // Mid-block terminator MUST fail closed!
    var mid = try FunctionIr.init(testing.allocator, "mid", .i64_t);
    defer mid.deinit();
    const m0 = try mid.addBlock();
    const mc = try mid.emit(m0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    _ = try mid.emit(m0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = mc });
    _ = try mid.emit(m0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 2 });
    try testing.expectError(error.MidBlockTerminator, verifyFunction(&mid));

    // Symbol deduplication, dead-inst compaction & unused string GC!
    var mod = ModuleIr.init(testing.allocator);
    defer mod.deinit();
    const s_dead = try mod.addString("unused_dead_string");
    const s_live = try mod.addString("kept_live_string");
    _ = s_dead;
    var cf = try FunctionIr.init(testing.allocator, "compact_demo", .js_string_t);
    const sym1 = try cf.internSymbol("helper");
    const sym2 = try cf.internSymbol("helper");
    try testing.expectEqual(sym1.ptr, sym2.ptr);
    const cb0 = try cf.addBlock();
    const dead_c = try cf.emit(cb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 999 });
    cf.insts.items[dead_c].dead = true;
    const live_s = try cf.emit(cb0, .{ .id = 0, .op = .const_str, .ty = .js_string_t, .imm_i64 = s_live });
    _ = try cf.emit(cb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = live_s });
    const compacted = try cf.compactDeadInsts(testing.allocator);
    try testing.expectEqual(@as(usize, 1), compacted);
    try testing.expectEqual(@as(usize, 2), cf.insts.items.len);
    try verifyFunction(&cf);
    try mod.functions.append(testing.allocator, cf);

    const gc_freed = try mod.gcUnusedStrings(testing.allocator);
    try testing.expectEqual(@as(usize, 1), gc_freed);
    try testing.expectEqual(@as(usize, 1), mod.strings.items.len);
    try testing.expectEqualStrings("kept_live_string", mod.strings.items[0]);
    try testing.expectEqual(@as(i64, 0), mod.functions.items[0].insts.items[0].imm_i64);
    try mod.verify();
}

test "compacting call arguments keeps calls without arguments in bounds" {
    const testing = std.testing;
    var f = try FunctionIr.init(testing.allocator, "caller", .i64_t);
    defer f.deinit();
    const b0 = try f.addBlock();
    const one = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 1 });
    const unused_args = try f.emitCallArgs(&.{ one, one });
    const unused = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("g"), .args_start = unused_args.start, .args_len = unused_args.len });
    const no_args = try f.emitCallArgs(&.{});
    const call = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .i64_t, .symbol = try f.internSymbol("h"), .args_start = no_args.start, .args_len = no_args.len });
    _ = try f.emit(b0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = call });
    f.insts.items[unused].dead = true;

    try testing.expect(try f.compactDeadInsts(testing.allocator) > 0);
    for (f.insts.items) |inst| try testing.expectEqual(@as(usize, 0), f.argSlice(inst).len);
}
