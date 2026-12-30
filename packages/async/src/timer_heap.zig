//! Threadless indexed 4-ary min-heap timer (`TimerHeap`), inspired by
//! Blood's `std/sys/timer_heap.blood` (RFC 0003 Wave 2).
//!
//! - Zero kernel timer FDs and zero background threads.
//! - `O(log4 n)` arm, move, and cancel; `O(1)` lookup and earliest-deadline peek.
//! - Deterministic tie-breaking: equal deadlines fire in ascending slot order so
//!   replayed runs fire identically regardless of arming order.
//! - Overflow-free absolute `u64` deadlines (`0..u64.MAX`).

const std = @import("std");

pub const TIMER_TOKEN_TAG: u64 = 0xffff_fffe_0000_0000;
const UNARMED: u32 = std.math.maxInt(u32);

pub fn timerToken(slot: u32) u64 {
    return TIMER_TOKEN_TAG | @as(u64, slot);
}

pub fn decodeTimerSlot(token: u64) ?u32 {
    if ((token & 0xffff_ffff_0000_0000) == TIMER_TOKEN_TAG) {
        return @truncate(token);
    }
    return null;
}

pub const TimerEntry = struct {
    due: u64,
    slot: u32,
};

pub const TimerHeap = struct {
    allocator: std.mem.Allocator,
    heap: std.ArrayList(TimerEntry) = .empty,
    /// `pos[slot]` holds index inside `heap`, or `UNARMED` when not scheduled.
    pos: std.ArrayList(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator) TimerHeap {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TimerHeap) void {
        self.heap.deinit(self.allocator);
        self.pos.deinit(self.allocator);
    }

    pub fn len(self: *const TimerHeap) usize {
        return self.heap.items.len;
    }

    pub fn earliestDue(self: *const TimerHeap) ?u64 {
        if (self.heap.items.len == 0) return null;
        return self.heap.items[0].due;
    }

    fn less(a: TimerEntry, b: TimerEntry) bool {
        if (a.due != b.due) return a.due < b.due;
        // Deterministic tie-break: lower slot fires first!
        return a.slot < b.slot;
    }

    fn siftUp(self: *TimerHeap, start_idx: usize) void {
        var idx = start_idx;
        const entry = self.heap.items[idx];
        while (idx > 0) {
            const parent = (idx - 1) / 4;
            if (!less(entry, self.heap.items[parent])) break;
            self.heap.items[idx] = self.heap.items[parent];
            self.pos.items[self.heap.items[idx].slot] = @intCast(idx);
            idx = parent;
        }
        self.heap.items[idx] = entry;
        self.pos.items[entry.slot] = @intCast(idx);
    }

    fn siftDown(self: *TimerHeap, start_idx: usize) void {
        const n = self.heap.items.len;
        var idx = start_idx;
        const entry = self.heap.items[idx];
        while (true) {
            const first_child = idx * 4 + 1;
            if (first_child >= n) break;
            var best = first_child;
            const last_child = @min(first_child + 4, n);
            var c = first_child + 1;
            while (c < last_child) : (c += 1) {
                if (less(self.heap.items[c], self.heap.items[best])) best = c;
            }
            if (!less(self.heap.items[best], entry)) break;
            self.heap.items[idx] = self.heap.items[best];
            self.pos.items[self.heap.items[idx].slot] = @intCast(idx);
            idx = best;
        }
        self.heap.items[idx] = entry;
        self.pos.items[entry.slot] = @intCast(idx);
    }

    /// Arm or reschedule `slot` to fire at absolute deadline `due`.
    pub fn arm(self: *TimerHeap, slot: u32, due: u64) !void {
        if (slot >= self.pos.items.len) {
            const old_len = self.pos.items.len;
            try self.pos.resize(self.allocator, @as(usize, slot) + 1);
            @memset(self.pos.items[old_len..], UNARMED);
        }
        const cur_pos = self.pos.items[slot];
        if (cur_pos != UNARMED) {
            const prev_due = self.heap.items[cur_pos].due;
            self.heap.items[cur_pos].due = due;
            if (due < prev_due) {
                self.siftUp(cur_pos);
            } else if (due > prev_due) {
                self.siftDown(cur_pos);
            }
            return;
        }
        const idx = self.heap.items.len;
        try self.heap.append(self.allocator, .{ .due = due, .slot = slot });
        self.pos.items[slot] = @intCast(idx);
        self.siftUp(idx);
    }

    /// Cancel an armed slot in `O(log4 n)`. Returns true if it was armed.
    pub fn cancel(self: *TimerHeap, slot: u32) bool {
        if (slot >= self.pos.items.len) return false;
        const idx = self.pos.items[slot];
        if (idx == UNARMED) return false;
        self.pos.items[slot] = UNARMED;

        const last = self.heap.pop().?;
        if (idx == self.heap.items.len) return true;

        const old_due = self.heap.items[idx].due;
        self.heap.items[idx] = last;
        self.pos.items[last.slot] = idx;
        if (last.due < old_due) {
            self.siftUp(idx);
        } else {
            self.siftDown(idx);
        }
        return true;
    }

    /// Pop the next due slot whose deadline `<= now`, or `null` if none are due.
    pub fn popDue(self: *TimerHeap, now: u64) ?u32 {
        if (self.heap.items.len == 0 or self.heap.items[0].due > now) return null;
        const slot = self.heap.items[0].slot;
        _ = self.cancel(slot);
        return slot;
    }
};

test "TimerHeap: 4-ary heap fires deterministically in ascending slot order on ties" {
    var th = TimerHeap.init(std.testing.allocator);
    defer th.deinit();

    try th.arm(9, 100);
    try th.arm(2, 100);
    try th.arm(5, 50);
    try th.arm(7, 100);

    try std.testing.expectEqual(@as(?u64, 50), th.earliestDue());
    try std.testing.expectEqual(@as(?u32, 5), th.popDue(50));

    // Reschedule slot 9 earlier and cancel slot 7.
    try th.arm(9, 75);
    try std.testing.expect(th.cancel(7));
    try std.testing.expect(!th.cancel(7));

    try std.testing.expectEqual(@as(?u32, 9), th.popDue(80));
    try std.testing.expectEqual(@as(?u32, 2), th.popDue(100));
    try std.testing.expect(th.popDue(1000) == null);
    try std.testing.expectEqual(@as(?u32, 42), decodeTimerSlot(timerToken(42)));
}
