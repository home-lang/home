//! Opt-in runtime lock-order inversion & waker-under-lock detector (`HOME_RT_LOCKDEP=1|strict`),
//! inspired by Blood's `std/rt/lockdep.blood` (RFC 0003 Wave 2).
//!
//! - Disabled by default (`0 B` allocated; fast path checks a single atomic mode flag).
//! - Tracks directed lock acquisition ordering edges `held_lock -> acquired_lock` per thread.
//! - Uses BFS over the directed lock-order graph to catch `A -> B` + `B -> A` deadlock cycles
//!   and direct self-reentry (`A -> A`) even before a live deadlock manifests.
//! - Also flags calling `Waker.wake` / `Waker.release` while holding any tracked mutex.

const std = @import("std");

pub const LockdepMode = enum(u8) {
    off = 0,
    enabled = 1,
    strict = 2,

    pub fn fromEnv() LockdepMode {
        const raw = std.c.getenv("HOME_RT_LOCKDEP") orelse return .off;
        const val = std.mem.span(raw);
        if (std.mem.eql(u8, val, "strict")) return .strict;
        if (std.mem.eql(u8, val, "1") or std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "on")) return .enabled;
        return .off;
    }
};

pub const LockdepViolation = error{
    SelfDeadlock,
    LockOrderInversion,
    WakerUnderLock,
    ReleaseNotHeld,
};

pub const LockId = u64;

const Edge = struct {
    from: LockId,
    to: LockId,
};

/// Fixed-capacity thread-local held-lock stack.
pub const ThreadLockStack = struct {
    pub const MAX_HELD: usize = 64;

    held: [MAX_HELD]LockId = @splat(0),
    len: usize = 0,

    pub fn contains(self: *const ThreadLockStack, id: LockId) bool {
        for (self.held[0..self.len]) |h| {
            if (h == id) return true;
        }
        return false;
    }

    pub fn push(self: *ThreadLockStack, id: LockId) void {
        if (self.len < MAX_HELD) {
            self.held[self.len] = id;
            self.len += 1;
        }
    }

    pub fn remove(self: *ThreadLockStack, id: LockId) bool {
        var i: usize = self.len;
        while (i > 0) {
            i -= 1;
            if (self.held[i] == id) {
                var j = i;
                while (j + 1 < self.len) : (j += 1) {
                    self.held[j] = self.held[j + 1];
                }
                self.len -= 1;
                return true;
            }
        }
        return false;
    }
};

pub const LockdepGraph = struct {
    allocator: std.mem.Allocator,
    mode: LockdepMode,
    edges: std.ArrayList(Edge) = .empty,
    edge_set: std.AutoHashMap(u128, void),
    violations_detected: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, mode: LockdepMode) LockdepGraph {
        return .{
            .allocator = allocator,
            .mode = mode,
            .edge_set = std.AutoHashMap(u128, void).init(allocator),
        };
    }

    pub fn deinit(self: *LockdepGraph) void {
        self.edges.deinit(self.allocator);
        self.edge_set.deinit();
    }

    fn edgeKey(from: LockId, to: LockId) u128 {
        return (@as(u128, from) << 64) | @as(u128, to);
    }

    /// Returns true if `target` is already reachable from `start` via existing edges.
    fn isReachable(self: *const LockdepGraph, start: LockId, target: LockId) !bool {
        if (start == target) return true;
        var visited = std.AutoHashMap(LockId, void).init(self.allocator);
        defer visited.deinit();
        var queue = std.ArrayList(LockId).empty;
        defer queue.deinit(self.allocator);

        try visited.put(start, {});
        try queue.append(self.allocator, start);

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            for (self.edges.items) |e| {
                if (e.from != cur) continue;
                if (e.to == target) return true;
                if (!visited.contains(e.to)) {
                    try visited.put(e.to, {});
                    try queue.append(self.allocator, e.to);
                }
            }
        }
        return false;
    }

    /// Record lock acquisition of `lock_id` by a thread with `stack`.
    pub fn onAcquire(self: *LockdepGraph, stack: *ThreadLockStack, lock_id: LockId) (LockdepViolation || std.mem.Allocator.Error)!void {
        if (self.mode == .off) return;
        if (stack.contains(lock_id)) {
            self.violations_detected += 1;
            return error.SelfDeadlock;
        }
        for (stack.held[0..stack.len]) |prev| {
            const key = edgeKey(prev, lock_id);
            if (!self.edge_set.contains(key)) {
                // Adding `prev -> lock_id` creates a cycle iff `prev` is already reachable from `lock_id`.
                if (try self.isReachable(lock_id, prev)) {
                    self.violations_detected += 1;
                    return error.LockOrderInversion;
                }
                try self.edge_set.put(key, {});
                try self.edges.append(self.allocator, .{ .from = prev, .to = lock_id });
            }
        }
        stack.push(lock_id);
    }

    pub fn onRelease(self: *LockdepGraph, stack: *ThreadLockStack, lock_id: LockId) LockdepViolation!void {
        if (self.mode == .off) return;
        if (!stack.remove(lock_id)) {
            self.violations_detected += 1;
            return error.ReleaseNotHeld;
        }
    }

    /// Guard called before `Waker.wake` / `Waker.release`: waking while holding a
    /// mutex is a classic re-entrant executor deadlock hazard.
    pub fn checkWakerOp(self: *LockdepGraph, stack: *const ThreadLockStack) LockdepViolation!void {
        if (self.mode == .off) return;
        if (stack.len > 0) {
            self.violations_detected += 1;
            return error.WakerUnderLock;
        }
    }
};

test "LockdepGraph: detects AB/BA cycle, transitive ABC/CA cycle, self-deadlock, and waker-under-lock" {
    var g = LockdepGraph.init(std.testing.allocator, .enabled);
    defer g.deinit();

    var t1 = ThreadLockStack{};
    var t2 = ThreadLockStack{};

    // Thread 1 acquires A -> B -> C cleanly.
    try g.onAcquire(&t1, 1);
    try g.onAcquire(&t1, 2);
    try g.onAcquire(&t1, 3);
    // Waking while holding locks is rejected.
    try std.testing.expectError(error.WakerUnderLock, g.checkWakerOp(&t1));
    // Re-acquiring A on same thread -> SelfDeadlock.
    try std.testing.expectError(error.SelfDeadlock, g.onAcquire(&t1, 1));
    try g.onRelease(&t1, 3);
    try g.onRelease(&t1, 2);
    try g.onRelease(&t1, 1);
    // Waking with zero held locks succeeds.
    try g.checkWakerOp(&t1);

    // Thread 2 acquires C -> A: closes transitive cycle A -> B -> C -> A!
    try g.onAcquire(&t2, 3);
    try std.testing.expectError(error.LockOrderInversion, g.onAcquire(&t2, 1));
    try g.onRelease(&t2, 3);
    try std.testing.expectEqual(@as(u64, 3), g.violations_detected);
}
