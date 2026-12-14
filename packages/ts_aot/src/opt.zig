//! SSA Optimization Pipeline for Whole-Program AOT (#1086, D017).
//!
//! Runs level-configurable (`-O0`..`-O3`, `-Os`, `-Oz`) SSA passes over `ir.ModuleIr`:
//! 1. Box/Unbox Elimination (`unbox(box(x)) -> x`)
//! 2. Constant Folding (integer, float, boolean arithmetic & comparisons)
//! 3. Escape-Driven SROA & Stack Promotion (`alloc_aot_obj` -> `alloc_stack_obj` + store-to-load forwarding)
//! 4. Redundant `shape_guard` Elimination
//! 5. Dead Code Elimination (DCE) & Hot/Cold Block Marking
//! Every pass preserves `ir.verifyFunction` invariants.

const std = @import("std");
const ir = @import("ir.zig");

pub const OptLevel = enum { O0, O1, O2, O3, Os, Oz };

pub const OptStats = struct {
    boxes_eliminated: usize = 0,
    constants_folded: usize = 0,
    allocs_stack_promoted: usize = 0,
    loads_forwarded: usize = 0,
    guards_eliminated: usize = 0,
    dead_insts_removed: usize = 0,
};

pub fn optimizeModule(allocator: std.mem.Allocator, mod: *ir.ModuleIr, level: OptLevel) !OptStats {
    var stats = OptStats{};
    if (level == .O0) return stats;

    for (mod.functions.items) |*f| {
        try optimizeFunction(allocator, f, level, &stats);
    }
    return stats;
}

pub fn optimizeFunction(allocator: std.mem.Allocator, f: *ir.FunctionIr, level: OptLevel, stats: *OptStats) !void {
    if (level == .O0) return;

    try eliminateBoxUnbox(f, stats);
    try foldConstants(f, stats);
    if (level == .O2 or level == .O3 or level == .Os or level == .Oz) {
        try promoteNonEscapingObjectsAndSroa(allocator, f, stats);
        try eliminateRedundantShapeGuards(f, stats);
    }
    try deadCodeElimination(allocator, f, stats);
    markColdBlocks(f);
    try ir.verifyFunction(f);
}

fn replaceAllUses(f: *ir.FunctionIr, old_v: ir.ValueId, new_v: ir.ValueId) void {
    for (f.insts.items) |*inst| {
        if (inst.a == old_v) inst.a = new_v;
        if (inst.b == old_v) inst.b = new_v;
        if (inst.c == old_v) inst.c = new_v;
    }
    for (f.call_args.items) |*arg| {
        if (arg.* == old_v) arg.* = new_v;
    }
}

/// Pass 1: Fuse `unbox_i64(box_i64(x)) -> x`, `unbox_f64(box_f64(x)) -> x`, `unbox_bool(box_bool(x)) -> x`.
fn eliminateBoxUnbox(f: *ir.FunctionIr, stats: *OptStats) !void {
    for (f.insts.items) |*inst| {
        if (inst.dead or inst.a == ir.NONE_VAL) continue;
        const src = f.insts.items[inst.a];
        const match = (inst.op == .unbox_i64 and src.op == .box_i64) or
            (inst.op == .unbox_f64 and src.op == .box_f64) or
            (inst.op == .unbox_bool and src.op == .box_bool);
        if (match and src.a != ir.NONE_VAL) {
            replaceAllUses(f, inst.id, src.a);
            inst.dead = true;
            stats.boxes_eliminated += 1;
        }
    }
}

/// Pass 2: Fold constant integer, float, and comparison expressions.
fn foldConstants(f: *ir.FunctionIr, stats: *OptStats) !void {
    for (f.insts.items) |*inst| {
        if (inst.dead or inst.a == ir.NONE_VAL or inst.b == ir.NONE_VAL) continue;
        const lhs = f.insts.items[inst.a];
        const rhs = f.insts.items[inst.b];
        if (lhs.op == .const_i64 and rhs.op == .const_i64) {
            const folded: ?i64 = switch (inst.op) {
                .add_i64 => lhs.imm_i64 +% rhs.imm_i64,
                .sub_i64 => lhs.imm_i64 -% rhs.imm_i64,
                .mul_i64 => lhs.imm_i64 *% rhs.imm_i64,
                .div_i64 => if (rhs.imm_i64 != 0) @divTrunc(lhs.imm_i64, rhs.imm_i64) else null,
                .mod_i64 => if (rhs.imm_i64 != 0) @rem(lhs.imm_i64, rhs.imm_i64) else null,
                .bit_and => lhs.imm_i64 & rhs.imm_i64,
                .bit_or => lhs.imm_i64 | rhs.imm_i64,
                .bit_xor => lhs.imm_i64 ^ rhs.imm_i64,
                else => null,
            };
            if (folded) |v| {
                inst.op = .const_i64;
                inst.ty = .i64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_i64 = v;
                stats.constants_folded += 1;
            }
        } else if (lhs.op == .const_f64 and rhs.op == .const_f64) {
            const folded: ?f64 = switch (inst.op) {
                .add_f64 => lhs.imm_f64 + rhs.imm_f64,
                .sub_f64 => lhs.imm_f64 - rhs.imm_f64,
                .mul_f64 => lhs.imm_f64 * rhs.imm_f64,
                .div_f64 => lhs.imm_f64 / rhs.imm_f64,
                else => null,
            };
            if (folded) |v| {
                inst.op = .const_f64;
                inst.ty = .f64_t;
                inst.a = ir.NONE_VAL;
                inst.b = ir.NONE_VAL;
                inst.imm_f64 = v;
                stats.constants_folded += 1;
            }
        }
    }
}

/// Pass 3: Stack-promote non-escaping `alloc_aot_obj` -> `alloc_stack_obj` + intra-block SROA load forwarding.
fn promoteNonEscapingObjectsAndSroa(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    const escapes = try allocator.alloc(bool, n);
    defer allocator.free(escapes);
    @memset(escapes, false);

    // Mark any object returned, passed to a call, stored as a field value, or thrown as escaping.
    for (f.insts.items) |inst| {
        if (inst.dead) continue;
        switch (inst.op) {
            .ret, .throw_exc, .coro_suspend => {
                if (inst.a != ir.NONE_VAL) escapes[inst.a] = true;
            },
            .store_field, .set_prop_ic, .array_push, .set_elem, .store_cell => {
                if (inst.b != ir.NONE_VAL) escapes[inst.b] = true;
            },
            .call_static, .call_rt => {
                for (f.argSlice(inst)) |arg| escapes[arg] = true;
            },
            else => {},
        }
    }

    for (f.insts.items) |*inst| {
        if (!inst.dead and inst.op == .alloc_aot_obj and !escapes[inst.id]) {
            inst.op = .alloc_stack_obj;
            stats.allocs_stack_promoted += 1;
        }
    }

    // Intra-block SROA store-to-load forwarding for stack-promoted objects.
    const SlotKey = struct { obj: ir.ValueId, slot: u16 };
    var known = std.AutoHashMap(SlotKey, ir.ValueId).init(allocator);
    defer known.deinit();

    for (f.blocks.items) |blk| {
        known.clearRetainingCapacity();
        for (blk.insts.items) |iid| {
            const inst = &f.insts.items[iid];
            if (inst.dead) continue;
            if (inst.op == .store_field and inst.a != ir.NONE_VAL and f.insts.items[inst.a].op == .alloc_stack_obj) {
                try known.put(.{ .obj = inst.a, .slot = inst.slot_index }, inst.b);
            } else if (inst.op == .load_field and inst.a != ir.NONE_VAL and f.insts.items[inst.a].op == .alloc_stack_obj) {
                if (known.get(.{ .obj = inst.a, .slot = inst.slot_index })) |val| {
                    replaceAllUses(f, inst.id, val);
                    inst.dead = true;
                    stats.loads_forwarded += 1;
                }
            }
        }
    }
}

/// Pass 4: Eliminate duplicate `shape_guard(obj, shape_id)` within the same basic block.
fn eliminateRedundantShapeGuards(f: *ir.FunctionIr, stats: *OptStats) !void {
    for (f.blocks.items) |blk| {
        for (blk.insts.items, 0..) |iid, idx| {
            const inst = &f.insts.items[iid];
            if (inst.dead or inst.op != .shape_guard) continue;
            for (blk.insts.items[0..idx]) |prev_id| {
                const prev = f.insts.items[prev_id];
                if (!prev.dead and prev.op == .shape_guard and prev.a == inst.a and prev.shape_id == inst.shape_id) {
                    inst.dead = true;
                    stats.guards_eliminated += 1;
                    break;
                }
            }
        }
    }
}

/// Pass 5: Dead Code Elimination for pure instructions with zero remaining uses.
fn deadCodeElimination(allocator: std.mem.Allocator, f: *ir.FunctionIr, stats: *OptStats) !void {
    const n = f.insts.items.len;
    const uses = try allocator.alloc(u32, n);
    defer allocator.free(uses);

    var changed = true;
    while (changed) {
        changed = false;
        @memset(uses, 0);
        for (f.insts.items) |inst| {
            if (inst.dead) continue;
            if (inst.a != ir.NONE_VAL) uses[inst.a] += 1;
            if (inst.b != ir.NONE_VAL) uses[inst.b] += 1;
            if (inst.c != ir.NONE_VAL) uses[inst.c] += 1;
            for (f.argSlice(inst)) |arg| uses[arg] += 1;
        }
        for (f.insts.items) |*inst| {
            if (inst.dead or inst.op == .param or inst.op.hasSideEffects()) continue;
            if (uses[inst.id] == 0) {
                inst.dead = true;
                stats.dead_insts_removed += 1;
                changed = true;
            }
        }
    }
}

/// Pass 6: Mark catch pads and throw-terminated blocks as `.is_cold` for `.text.unlikely` splitting.
fn markColdBlocks(f: *ir.FunctionIr) void {
    for (f.blocks.items) |*blk| {
        if (blk.is_catch_pad) blk.is_cold = true;
        if (blk.insts.items.len > 0) {
            const last = f.insts.items[blk.insts.items[blk.insts.items.len - 1]];
            if (last.op == .throw_exc) blk.is_cold = true;
        }
    }
}

test "SSA optimizer eliminates box/unbox pairs, folds constants, stack-promotes & SROA-forwards non-escaping objects, and DCEs (#1086)" {
    const testing = std.testing;
    var f = try ir.FunctionIr.init(testing.allocator, "sroa_demo", .i64_t);
    defer f.deinit();

    const bb0 = try f.addBlock();
    const c10 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 10 });
    const c32 = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 32 });
    const sum = try f.emit(bb0, .{ .id = 0, .op = .add_i64, .ty = .i64_t, .a = c10, .b = c32 });
    const boxed = try f.emit(bb0, .{ .id = 0, .op = .box_i64, .ty = .nanbox_t, .a = sum });
    const unboxed = try f.emit(bb0, .{ .id = 0, .op = .unbox_i64, .ty = .i64_t, .a = boxed });
    const obj = try f.emit(bb0, .{ .id = 0, .op = .alloc_aot_obj, .ty = .aot_obj_t, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .shape_guard, .ty = .void_t, .a = obj, .shape_id = 1 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .store_field, .ty = .void_t, .a = obj, .b = unboxed, .slot_index = 0 });
    const loaded = try f.emit(bb0, .{ .id = 0, .op = .load_field, .ty = .i64_t, .a = obj, .slot_index = 0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = loaded });

    var stats = OptStats{};
    try optimizeFunction(testing.allocator, &f, .O2, &stats);

    try testing.expectEqual(@as(usize, 1), stats.boxes_eliminated);
    try testing.expectEqual(@as(usize, 1), stats.constants_folded);
    try testing.expectEqual(@as(usize, 1), stats.allocs_stack_promoted);
    try testing.expectEqual(@as(usize, 1), stats.loads_forwarded);
    try testing.expectEqual(@as(usize, 1), stats.guards_eliminated);
    try testing.expect(stats.dead_insts_removed >= 1);
    // Final return operand MUST now directly return the folded constant 42!
    const ret_inst = f.insts.items[f.blocks.items[0].insts.items[f.blocks.items[0].insts.items.len - 1]];
    try testing.expectEqual(@as(i64, 42), f.insts.items[ret_inst.a].imm_i64);
}
