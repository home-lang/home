//! Stack slot assignment for spilled GC-traced values, shared by the ARM64 and x64 backends.
//!
//! A stack map can only name the 64 lowest slots of a frame, so each backend puts these spills
//! first, and two of them share a slot when their live intervals are disjoint and
//! `gcSlotIsShareable` allows it.

const std = @import("std");
const ir = @import("ir.zig");

/// Marks a value without a slot in `GcSlots.slot_of`.
pub const NO_SLOT: u32 = std.math.maxInt(u32);

/// Where each block and value sits in emit order. The order must place a definition before its uses,
/// as both backends' cold-aware reverse post-order does.
pub const Layout = struct {
    emit_order: []const ir.BlockId,
    /// Position of each block's first instruction, and just past its last, by block id.
    block_start_pos: []const u32,
    block_end_pos: []const u32,
    /// Position of each instruction, and of the last use of the value it defines, by value id.
    def_pos: []const u32,
    last_use_pos: []const u32,
    /// Position of each local's first access, by the id of its `alloc_local`.
    first_local_access: []const u32,
};

pub const GcSlots = struct {
    /// Slot index of each value, or `NO_SLOT`.
    slot_of: []u32,
    count: u32,

    pub fn deinit(self: *GcSlots, allocator: std.mem.Allocator) void {
        allocator.free(self.slot_of);
    }
};

/// Give every value marked in `needs_slot` a slot index, counting up from 0.
pub fn assign(allocator: std.mem.Allocator, f: *const ir.FunctionIr, layout: Layout, needs_slot: []const bool) !GcSlots {
    const n = f.insts.items.len;
    const slot_of = try allocator.alloc(u32, n);
    errdefer allocator.free(slot_of);
    @memset(slot_of, NO_SLOT);
    if (std.mem.indexOfScalar(bool, needs_slot, true) == null) return .{ .slot_of = slot_of, .count = 0 };

    const entries = try blockEntries(allocator, f, layout);
    defer allocator.free(entries);

    // Position from which each slot is free again. Values are visited in order of `start`, so this
    // is all that is needed to keep intervals apart.
    var free_from: std.ArrayListUnmanaged(u32) = .empty;
    defer free_from.deinit(allocator);
    for (layout.emit_order, 0..) |bid, bi| {
        for (f.blocks.items[bid].insts.items) |iid| {
            const inst = f.insts.items[iid];
            if (inst.dead) continue;
            // A slot is first written at a local's zero-init or first store, and at the definition
            // of everything else.
            const vid = if (inst.op == .store_local) inst.a else iid;
            if (vid == ir.NONE_VAL or vid >= n or !needs_slot[vid]) continue;
            const start = layout.def_pos[iid];
            if (f.insts.items[vid].op == .alloc_local and layout.first_local_access[vid] != start) continue;
            const end = @max(start, layout.last_use_pos[vid]);
            const shareable = inst.op != .param and gcSlotIsShareable(entries, layout.block_start_pos, layout.emit_order, bi, start, end);

            var slot = free_from.items.len;
            if (shareable) {
                for (free_from.items, 0..) |free_at, si| {
                    if (free_at < start) {
                        slot = si;
                        break;
                    }
                }
            }
            if (slot == free_from.items.len) try free_from.append(allocator, 0);
            free_from.items[slot] = if (shareable) end else std.math.maxInt(u32);
            slot_of[vid] = @intCast(slot);
        }
    }
    // Locals whose first access is not a write (or was widened to a loop start) get their own slot.
    var count: u32 = @intCast(free_from.items.len);
    for (needs_slot, slot_of) |needed, *slot| {
        if (!needed or slot.* != NO_SLOT) continue;
        slot.* = count;
        count += 1;
    }
    return .{ .slot_of = slot_of, .count = count };
}

/// How control can enter a block.
const BlockEntry = struct {
    /// Position of the earliest instruction that can jump here (`maxInt` if there is none).
    first_jump: u32 = std.math.maxInt(u32),
    /// Position just past the end of the latest predecessor that jumps backwards to this block.
    backedge_end: u32 = 0,
};

/// One entry per block, in emit order.
fn blockEntries(allocator: std.mem.Allocator, f: *const ir.FunctionIr, layout: Layout) ![]BlockEntry {
    const block_index = try allocator.alloc(u32, f.blocks.items.len);
    defer allocator.free(block_index);
    @memset(block_index, 0);
    for (layout.emit_order, 0..) |bid, bi| block_index[bid] = @intCast(bi);

    const entries = try allocator.alloc(BlockEntry, layout.emit_order.len);
    @memset(entries, .{});
    for (layout.emit_order, 0..) |bid, bi| {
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
                e.first_jump = @min(e.first_jump, layout.def_pos[iid]);
                if (bi >= block_index[t]) e.backedge_end = @max(e.backedge_end, layout.block_end_pos[bid]);
            }
        }
    }
    return entries;
}

/// A value written at `start`, in the block at emit index `def_bi`, and last used at `end` may share
/// its slot only if the slot is certain to hold that value at every safepoint in between. Otherwise a
/// stack map would report the previous owner's stale pointer as a live root. That holds when no
/// later block of the interval can be entered from before `start` (a throwing call earlier in the
/// defining block counts), or by a backward jump from beyond the interval, where the slot may
/// already have a new owner.
fn gcSlotIsShareable(entries: []const BlockEntry, block_start_pos: []const u32, emit_order: []const ir.BlockId, def_bi: usize, start: u32, end: u32) bool {
    for (entries[def_bi + 1 ..], emit_order[def_bi + 1 ..]) |entry, bid| {
        if (block_start_pos[bid] > end) return true;
        if (entry.first_jump < start) return false;
        if (entry.backedge_end > end + 1) return false;
    }
    return true;
}

test "a GC spill slot is shared only when no path skips the definition" {
    const testing = std.testing;
    // Five blocks of ten positions each, emitted in id order: block i covers [1 + 10i, 11 + 10i).
    // Each block jumps to the next from its last position.
    const order = [_]ir.BlockId{ 0, 1, 2, 3, 4 };
    const starts = [_]u32{ 1, 11, 21, 31, 41 };
    const straight = [_]BlockEntry{ .{}, .{ .first_jump = 10 }, .{ .first_jump = 20 }, .{ .first_jump = 30 }, .{ .first_jump = 40 } };
    try testing.expect(gcSlotIsShareable(&straight, &starts, &order, 1, 15, 35));

    // Block 3 can also be reached from block 0, which skips a definition in block 1.
    var skipped = straight;
    skipped[3].first_jump = 10;
    try testing.expect(!gcSlotIsShareable(&skipped, &starts, &order, 1, 15, 35));
    // It does not matter once the value is dead before block 3.
    try testing.expect(gcSlotIsShareable(&skipped, &starts, &order, 1, 15, 30));

    // A call in block 1 unwinds to block 3. Only a definition after that call is skipped.
    var unwound = straight;
    unwound[3].first_jump = 13;
    try testing.expect(!gcSlotIsShareable(&unwound, &starts, &order, 1, 15, 35));
    try testing.expect(gcSlotIsShareable(&unwound, &starts, &order, 1, 12, 35));

    // Block 4 jumps back to block 2: by then the slot may belong to a value defined after 35.
    var looped = straight;
    looped[2].backedge_end = 51;
    try testing.expect(!gcSlotIsShareable(&looped, &starts, &order, 1, 15, 35));
    // A value kept alive for the whole loop is safe, and so is one defined inside it.
    try testing.expect(gcSlotIsShareable(&looped, &starts, &order, 1, 15, 51));
    try testing.expect(gcSlotIsShareable(&looped, &starts, &order, 2, 25, 35));
}

test "a local first stored after a throwing call keeps its own slot" {
    const testing = std.testing;
    const alloc = testing.allocator;
    for ([_]bool{ true, false }) |unwinds| {
        var f = try ir.FunctionIr.init(alloc, "tryValue", .void_t);
        defer f.deinit();
        const b0 = try f.addBlock();
        const handler = try f.addBlock();
        const done = try f.addBlock();
        const x = try f.emit(b0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 7 });
        const early = try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
        _ = try f.emit(b0, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = early });
        const local = try f.emit(b0, .{ .id = 0, .op = .alloc_local, .ty = .js_string_t, .imm_i64 = 1 });
        _ = try f.emit(b0, .{ .id = 0, .op = .call_static, .ty = .void_t, .catch_block = if (unwinds) handler else null });
        const v = try f.emit(b0, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
        const first_store = try f.emit(b0, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = local, .b = v });
        _ = try f.emit(b0, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done });
        const w = try f.emit(handler, .{ .id = 0, .op = .i64_to_str, .ty = .js_string_t, .a = x });
        _ = try f.emit(handler, .{ .id = 0, .op = .store_local, .ty = .void_t, .a = local, .b = w });
        _ = try f.emit(handler, .{ .id = 0, .op = .br, .ty = .void_t, .target_block = done });
        const ld = try f.emit(done, .{ .id = 0, .op = .load_local, .ty = .js_string_t, .a = local });
        _ = try f.emit(done, .{ .id = 0, .op = .print_str, .ty = .void_t, .a = ld });
        _ = try f.emit(done, .{ .id = 0, .op = .ret, .ty = .void_t });

        // Instructions were emitted in block order, so ids double as positions (counted from 1).
        const n = f.insts.items.len;
        const def_pos = try alloc.alloc(u32, n);
        defer alloc.free(def_pos);
        for (def_pos, 1..) |*pos, i| pos.* = @intCast(i);
        const last_use_pos = try alloc.dupe(u32, def_pos);
        defer alloc.free(last_use_pos);
        for (f.insts.items) |inst| {
            for ([_]ir.ValueId{ inst.a, inst.b }) |opnd| {
                if (opnd != ir.NONE_VAL) last_use_pos[opnd] = def_pos[inst.id];
            }
        }
        const first_local_access = try alloc.alloc(u32, n);
        defer alloc.free(first_local_access);
        @memset(first_local_access, std.math.maxInt(u32));
        first_local_access[local] = def_pos[first_store];
        const needs_slot = try alloc.alloc(bool, n);
        defer alloc.free(needs_slot);
        @memset(needs_slot, false);
        needs_slot[early] = true;
        needs_slot[local] = true;

        var slots = try assign(alloc, &f, .{
            .emit_order = &.{ b0, handler, done },
            .block_start_pos = &.{ def_pos[x], def_pos[w], def_pos[ld] },
            .block_end_pos = &.{ def_pos[w], def_pos[ld], @intCast(n + 1) },
            .def_pos = def_pos,
            .last_use_pos = last_use_pos,
            .first_local_access = first_local_access,
        }, needs_slot);
        defer slots.deinit(alloc);
        // The handler can run before the first store, when a shared slot would still hold `early`.
        try testing.expectEqual(@as(u32, if (unwinds) 2 else 1), slots.count);
        try testing.expectEqual(unwinds, slots.slot_of[early] != slots.slot_of[local]);
    }
}
