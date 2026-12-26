// Home Programming Language - Latch
// Single-use countdown synchronization (spin-based for Zig 0.16)

const std = @import("std");

/// Latch - single-use countdown barrier
/// Once triggered, remains triggered forever
pub const Latch = struct {
    count: std.atomic.Value(u32),

    pub fn init(count: u32) Latch {
        return .{
            .count = std.atomic.Value(u32).init(count),
        };
    }

    pub fn deinit(self: *Latch) void {
        _ = self;
    }

    /// Decrement count by 1 (saturating at 0 so extra calls never underflow)
    pub fn countDown(self: *Latch) void {
        var current = self.count.load(.acquire);
        while (current > 0) {
            if (self.count.cmpxchgWeak(current, current - 1, .acq_rel, .acquire)) |actual| {
                current = actual;
            } else {
                return;
            }
        }
    }

    /// Wait until count reaches zero
    pub fn wait(self: *Latch) void {
        var spins: u32 = 0;
        while (self.count.load(.acquire) > 0) {
            if (spins < 64) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }
    }

    /// Try to wait with real monotonic wall-clock timeout (nanoseconds)
    pub fn waitTimeout(self: *Latch, timeout_ns: u64) bool {
        if (self.count.load(.acquire) == 0) {
            return true;
        }
        if (timeout_ns == 0) return false;

        const io = std.Io.Threaded.global_single_threaded.io();
        const start = std.Io.Clock.awake.now(io);
        const timeout_i96: i96 = @intCast(timeout_ns);
        var spins: u32 = 0;

        while (self.count.load(.acquire) > 0) {
            const elapsed = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
            if (elapsed >= timeout_i96) {
                return false;
            }
            if (spins < 64) {
                spins += 1;
                std.atomic.spinLoopHint();
            } else {
                std.Thread.yield() catch std.atomic.spinLoopHint();
            }
        }

        return true;
    }

    /// Check if latch has been triggered
    pub fn isReady(self: *const Latch) bool {
        return self.count.load(.acquire) == 0;
    }
};

test "latch" {
    const testing = std.testing;

    var latch = Latch.init(3);
    defer latch.deinit();

    try testing.expect(!latch.isReady());

    latch.countDown();
    try testing.expect(!latch.isReady());

    latch.countDown();
    try testing.expect(!latch.isReady());

    latch.countDown();
    try testing.expect(latch.isReady());

    latch.wait(); // Should return immediately
}
