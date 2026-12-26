const std = @import("std");
const future_mod = @import("future.zig");
const Future = future_mod.Future;
const PollResult = future_mod.PollResult;
const Context = future_mod.Context;
const Waker = future_mod.Waker;

/// Monotonic nanosecond clock helper (never fails, never returns boolean 0/1).
fn monotonicNowNs() u64 {
    const ts = std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io());
    if (ts.nanoseconds <= 0) return 0;
    return @intCast(ts.nanoseconds);
}

/// A timer entry in the timer wheel (owns its cloned Waker value).
const TimerEntry = struct {
    deadline: u64, // Absolute monotonic nanosecond timestamp
    waker: Waker,
    next: ?*TimerEntry,
};

/// Hierarchical timing wheel for efficient timer scheduling
///
/// Uses 4 wheels with different granularities:
/// - Wheel 0: 256 slots × 1ms   = 0-256ms
/// - Wheel 1: 256 slots × 256ms = 256ms-65s
/// - Wheel 2: 256 slots × 65s   = 65s-4.6h
/// - Wheel 3: 256 slots × 4.6h  = 4.6h-49 days
pub const TimerWheel = struct {
    const SLOTS_PER_WHEEL = 256;
    const NUM_WHEELS = 4;

    const WHEEL_DURATIONS = [NUM_WHEELS]u64{
        std.time.ns_per_ms, // 1ms
        std.time.ns_per_ms * 256, // 256ms
        std.time.ns_per_ms * 256 * 256, // 65.536s
        std.time.ns_per_ms * 256 * 256 * 256, // 4.66h
    };

    allocator: std.mem.Allocator,
    /// 4 wheels, each with 256 slots
    wheels: [NUM_WHEELS][SLOTS_PER_WHEEL]?*TimerEntry,
    /// Current tick count for each wheel
    current_ticks: [NUM_WHEELS]u64,
    /// Start time (monotonic nanoseconds)
    start_time: u64,
    /// Mutex for thread safety
    mutex: std.Thread.Mutex,

    pub fn init(allocator: std.mem.Allocator) TimerWheel {
        var wheel = TimerWheel{
            .allocator = allocator,
            .wheels = undefined,
            .current_ticks = @splat(0),
            .start_time = monotonicNowNs(),
            .mutex = .{},
        };

        for (&wheel.wheels) |*w| {
            for (w) |*slot| {
                slot.* = null;
            }
        }

        return wheel;
    }

    pub fn deinit(self: *TimerWheel) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (&self.wheels) |*wheel| {
            for (wheel) |*slot| {
                var current = slot.*;
                while (current) |entry| {
                    const next = entry.next;
                    entry.waker.drop();
                    self.allocator.destroy(entry);
                    current = next;
                }
                slot.* = null;
            }
        }
    }

    /// Schedule a timer. Clones `waker` so the caller need not keep it alive.
    ///
    /// delay_ns: relative delay in nanoseconds from now.
    pub fn schedule(self: *TimerWheel, delay_ns: u64, waker: *const Waker) !void {
        const cloned_waker = waker.clone();
        errdefer cloned_waker.drop();

        const entry = try self.allocator.create(TimerEntry);
        errdefer self.allocator.destroy(entry);

        self.mutex.lock();
        defer self.mutex.unlock();

        const now = monotonicNowNs();
        const deadline = now +| delay_ns;

        const ticks_from_now = delay_ns / WHEEL_DURATIONS[0];
        const wheel_idx = self.selectWheel(ticks_from_now);
        const slot_idx = self.calculateSlot(wheel_idx, ticks_from_now);

        entry.* = .{
            .deadline = deadline,
            .waker = cloned_waker,
            .next = self.wheels[wheel_idx][slot_idx],
        };

        self.wheels[wheel_idx][slot_idx] = entry;
    }

    /// Advance the timer wheels and trigger expired timers.
    /// Detaches expired wakers under `self.mutex`, then wakes them after
    /// unlocking so re-entrant wakers never deadlock on `self.mutex`.
    pub fn advance(self: *TimerWheel) void {
        var expired_head: ?*TimerEntry = null;

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            const now = monotonicNowNs();

            // Process wheel 0 (finest granularity)
            self.advanceWheel(0, now, &expired_head);
            self.current_ticks[0] += 1;

            // Increment higher wheel tick BEFORE cascading so timers placed in slot
            // `(current_ticks[w] + 1) % SLOTS_PER_WHEEL` cascade on time instead of 256ms late.
            if (self.current_ticks[0] % SLOTS_PER_WHEEL == 0) {
                self.current_ticks[1] += 1;
                self.advanceWheel(1, now, &expired_head);

                if (self.current_ticks[1] % SLOTS_PER_WHEEL == 0) {
                    self.current_ticks[2] += 1;
                    self.advanceWheel(2, now, &expired_head);

                    if (self.current_ticks[2] % SLOTS_PER_WHEEL == 0) {
                        self.current_ticks[3] += 1;
                        self.advanceWheel(3, now, &expired_head);
                    }
                }
            }
        }

        // Wake expired entries outside the mutex lock.
        var current = expired_head;
        while (current) |entry| {
            const next = entry.next;
            entry.waker.wake();
            self.allocator.destroy(entry);
            current = next;
        }
    }

    fn advanceWheel(self: *TimerWheel, wheel_idx: usize, now: u64, expired_head: *?*TimerEntry) void {
        const slot = self.current_ticks[wheel_idx] % SLOTS_PER_WHEEL;

        var current = self.wheels[wheel_idx][slot];
        self.wheels[wheel_idx][slot] = null;

        while (current) |entry| {
            const next = entry.next;

            if (entry.deadline <= now) {
                // Push to detached expired list
                entry.next = expired_head.*;
                expired_head.* = entry;
            } else if (wheel_idx > 0) {
                // Timer not yet expired, cascade to lower wheel
                const remaining = entry.deadline - now;
                const lower_wheel = wheel_idx - 1;
                const ticks = remaining / WHEEL_DURATIONS[0];
                const lower_slot = self.calculateSlot(lower_wheel, ticks);

                entry.next = self.wheels[lower_wheel][lower_slot];
                self.wheels[lower_wheel][lower_slot] = entry;
            } else {
                // Wheel 0 entry whose deadline is still slightly in the future: move to next slot
                // so advancing current_ticks[0] does not delay it by a full 256-tick rotation.
                const next_slot = (slot + 1) % SLOTS_PER_WHEEL;
                entry.next = self.wheels[0][next_slot];
                self.wheels[0][next_slot] = entry;
            }

            current = next;
        }
    }

    fn selectWheel(self: *TimerWheel, ticks: u64) usize {
        _ = self;

        if (ticks < SLOTS_PER_WHEEL) return 0;
        if (ticks < SLOTS_PER_WHEEL * SLOTS_PER_WHEEL) return 1;
        if (ticks < SLOTS_PER_WHEEL * SLOTS_PER_WHEEL * SLOTS_PER_WHEEL) return 2;
        return 3;
    }

    fn calculateSlot(self: *TimerWheel, wheel_idx: usize, ticks: u64) usize {
        const offset = self.current_ticks[wheel_idx];
        const divisor: u64 = switch (wheel_idx) {
            0 => 1,
            1 => SLOTS_PER_WHEEL,
            2 => SLOTS_PER_WHEEL * SLOTS_PER_WHEEL,
            3 => SLOTS_PER_WHEEL * SLOTS_PER_WHEEL * SLOTS_PER_WHEEL,
            else => unreachable,
        };

        return @intCast((offset + ticks / divisor) % SLOTS_PER_WHEEL);
    }
};

/// Future for sleeping
pub const SleepFuture = struct {
    duration_ns: u64,
    registered: bool,
    deadline_ns: u64,

    pub fn poll(self: *SleepFuture, ctx: *Context) PollResult(void) {
        const now = monotonicNowNs();
        if (!self.registered) {
            self.deadline_ns = now +| self.duration_ns;

            if (ctx.getTimerWheel()) |tw_opaque| {
                const tw: *TimerWheel = @ptrCast(@alignCast(tw_opaque));
                // Pass relative delay (not absolute deadline) so TimerWheel does not double-add `now`.
                tw.schedule(self.duration_ns, &ctx.waker) catch {
                    std.Io.Threaded.global_single_threaded.io().sleep(
                        std.Io.Duration.fromNanoseconds(@intCast(self.duration_ns)),
                        .awake,
                    ) catch {};
                    self.registered = true;
                    return .{ .Ready = {} };
                };

                self.registered = true;
                return .{ .Pending = {} };
            } else {
                std.Io.Threaded.global_single_threaded.io().sleep(
                    std.Io.Duration.fromNanoseconds(@intCast(self.duration_ns)),
                    .awake,
                ) catch {};
                self.registered = true;
                return .{ .Ready = {} };
            }
        }

        if (now >= self.deadline_ns) {
            return .{ .Ready = {} };
        }

        return .{ .Pending = {} };
    }
};

/// Sleep for a duration
pub fn sleep(duration_ns: u64) SleepFuture {
    return SleepFuture{
        .duration_ns = duration_ns,
        .registered = false,
        .deadline_ns = 0,
    };
}

/// Timeout error
pub const TimeoutError = error{Timeout};

/// Timeout future - wraps another future with a timeout
pub fn TimeoutFuture(comptime T: type) type {
    return struct {
        const Self = @This();

        inner: Future(T),
        deadline_ns: u64,
        timer_registered: bool,
        start_time: ?u64,

        pub fn poll(self: *Self, ctx: *Context) PollResult(error{Timeout}!T) {
            const now = monotonicNowNs();
            if (self.start_time == null) {
                self.start_time = now;
            }

            if (now >= self.start_time.? +| self.deadline_ns) {
                return .{ .Ready = TimeoutError.Timeout };
            }

            if (!self.timer_registered) {
                if (ctx.getTimerWheel()) |tw_opaque| {
                    const tw: *TimerWheel = @ptrCast(@alignCast(tw_opaque));
                    tw.schedule(self.deadline_ns, &ctx.waker) catch {};
                    self.timer_registered = true;
                }
            }

            const result = self.inner.poll(ctx);
            return switch (result) {
                .Ready => |val| .{ .Ready = val },
                .Pending => .Pending,
            };
        }
    };
}

/// Create a timeout future
pub fn timeout(
    comptime T: type,
    allocator: std.mem.Allocator,
    duration_ns: u64,
    fut: Future(T),
) !Future(error{Timeout}!T) {
    const State = TimeoutFuture(T);

    const state = try allocator.create(State);
    state.* = .{
        .inner = fut,
        .deadline_ns = duration_ns,
        .timer_registered = false,
        .start_time = null,
    };

    const Hooks = struct {
        fn poll(ptr: *anyopaque, ctx: *Context) PollResult(error{Timeout}!T) {
            const s = @as(*State, @ptrCast(@alignCast(ptr)));
            return s.poll(ctx);
        }
        fn deinit(ptr: *anyopaque, alloc: std.mem.Allocator) void {
            const s = @as(*State, @ptrCast(@alignCast(ptr)));
            s.inner.deinit();
            alloc.destroy(s);
        }
    };

    return Future(error{Timeout}!T){
        .poll_fn = Hooks.poll,
        .deinit_fn = Hooks.deinit,
        .state = @ptrCast(state),
        .allocator = allocator,
    };
}

// =================================================================================
//                                    TESTS
// =================================================================================

test "TimerWheel - init and deinit" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var wheel = TimerWheel.init(allocator);
    defer wheel.deinit();

    try testing.expect(true);
}

test "TimerWheel - schedule and advance" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var wheel = TimerWheel.init(allocator);
    defer wheel.deinit();

    var wake_called = false;

    const wake_fn = struct {
        fn wake(ptr: *anyopaque) void {
            const called = @as(*bool, @ptrCast(@alignCast(ptr)));
            called.* = true;
        }
    }.wake;

    const waker_vtable = Waker.VTable{
        .wake = wake_fn,
        .wake_by_ref = wake_fn,
        .clone = struct {
            fn clone(ptr: *anyopaque) *anyopaque {
                return ptr;
            }
        }.clone,
        .drop = struct {
            fn drop(_: *anyopaque) void {}
        }.drop,
    };

    var waker = Waker{
        .data = @ptrCast(&wake_called),
        .vtable = &waker_vtable,
    };

    // Schedule a timer for 1ms from now
    try wheel.schedule(std.time.ns_per_ms, &waker);

    // Sleep for 2ms
    std.posix.nanosleep(0, 2 * std.time.ns_per_ms);

    // Advance the wheel
    wheel.advance();

    // Waker should have been called
    try testing.expect(wake_called);
}

test "sleep - basic" {
    const testing = std.testing;

    const start = monotonicNowNs();
    var sleep_fut = sleep(10 * std.time.ns_per_ms);

    const waker = Waker{
        .data = undefined,
        .vtable = &.{
            .wake = struct {
                fn wake(_: *anyopaque) void {}
            }.wake,
            .wake_by_ref = struct {
                fn wake(_: *anyopaque) void {}
            }.wake,
            .clone = struct {
                fn clone(ptr: *anyopaque) *anyopaque {
                    return ptr;
                }
            }.clone,
            .drop = struct {
                fn drop(_: *anyopaque) void {}
            }.drop,
        },
    };

    var ctx = Context.init(waker);
    const result = sleep_fut.poll(&ctx);

    const elapsed = monotonicNowNs() - start;

    try testing.expect(result.isReady());
    try testing.expect(elapsed >= 9 * std.time.ns_per_ms); // Allow some slack
}
