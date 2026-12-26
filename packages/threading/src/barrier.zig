// Home Programming Language - Thread Barriers
// Reusable generation barrier with futex-backed blocking

const std = @import("std");
const ThreadError = @import("errors.zig").ThreadError;
const Futex = @import("threading_futex");

pub const Barrier = struct {
    threshold: u32,
    /// Packed `(gen: u32) << 32 | (arrived: u32)` so advancing the generation and
    /// resetting `arrived` to 0 happen atomically in a single CAS (preventing
    /// over-arrival deadlocks when > `threshold` threads enter concurrently).
    state: std.atomic.Value(u64),
    generation: std.atomic.Value(u32),

    pub fn init(count: u32) ThreadError!Barrier {
        if (count == 0) return ThreadError.InvalidArgument;
        return Barrier{
            .threshold = count,
            .state = std.atomic.Value(u64).init(0),
            .generation = std.atomic.Value(u32).init(0),
        };
    }

    pub fn deinit(self: *Barrier) void {
        _ = self;
    }

    pub fn wait(self: *Barrier) ThreadError!void {
        var cur = self.state.load(.acquire);
        while (true) {
            const gen: u32 = @truncate(cur >> 32);
            const arrived: u32 = @truncate(cur);
            if (arrived + 1 == self.threshold) {
                const next_state: u64 = @as(u64, gen +% 1) << 32;
                if (self.state.cmpxchgWeak(cur, next_state, .acq_rel, .acquire)) |actual| {
                    cur = actual;
                    continue;
                }
                _ = self.generation.fetchAdd(1, .release);
                Futex.wake(&self.generation, std.math.maxInt(u32));
                return;
            } else {
                const next_state: u64 = (@as(u64, gen) << 32) | @as(u64, arrived + 1);
                if (self.state.cmpxchgWeak(cur, next_state, .acq_rel, .acquire)) |actual| {
                    cur = actual;
                    continue;
                }
                while (true) {
                    const observed = self.generation.load(.acquire);
                    // Wake as soon as `observed` has advanced past `gen` (handles wraparound and multi-wave bursts).
                    if (@as(i32, @bitCast(observed -% gen)) > 0) return;
                    Futex.waitForever(&self.generation, observed);
                }
            }
        }
    }
};

test "barrier init" {
    var barrier = try Barrier.init(2);
    defer barrier.deinit();
    try std.testing.expectError(ThreadError.InvalidArgument, Barrier.init(0));
}

test "barrier releases eight threads across repeated generations" {
    const thread_count = 8;
    const rounds = 100;
    var barrier = try Barrier.init(thread_count);
    defer barrier.deinit();

    const Context = struct {
        barrier: *Barrier,
        arrivals: [rounds]std.atomic.Value(u32) = @splat(.init(0)),
        failed: std.atomic.Value(bool) = .init(false),

        fn worker(context: *@This()) void {
            for (0..rounds) |round| {
                _ = context.arrivals[round].fetchAdd(1, .release);
                context.barrier.wait() catch {
                    context.failed.store(true, .release);
                    return;
                };
                if (context.arrivals[round].load(.acquire) != thread_count) {
                    context.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var context = Context{ .barrier = &barrier };
    var threads: [thread_count]std.Thread = undefined;
    for (&threads) |*thread| {
        thread.* = try std.Thread.spawn(.{}, Context.worker, .{&context});
    }
    for (threads) |thread| thread.join();

    try std.testing.expect(!context.failed.load(.acquire));
    for (&context.arrivals) |*arrivals| {
        try std.testing.expectEqual(@as(u32, thread_count), arrivals.load(.acquire));
    }
}
