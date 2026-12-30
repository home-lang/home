//! Owner-thread timer and check-phase queues. JavaScript registers/cancels
//! tasks; the host dispatches immediate batches or waits on real kernel timers.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const rejections = @import("tool_rejections.zig");

// Per owner thread, scoped to runSource; never shared with another JS thread.
// Callbacks also verify their context before touching the active queue.
threadlocal var active: ?*Loop = null;

fn now() !u64 {
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0 or ts.sec < 0) return error.TimerClockFailed;
    return @intCast(@as(i128, ts.sec) * std.time.ns_per_s + ts.nsec);
}

const Kernel = struct {
    fd: c_int,

    fn init() !Kernel {
        if (builtin.os.tag == .macos) {
            const fd = std.c.kqueue();
            if (fd < 0) return error.TimerQueueFailed;
            if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) {
                _ = std.c.close(fd);
                return error.TimerQueueFailed;
            }
            return .{ .fd = fd };
        } else if (builtin.os.tag == .linux) {
            const flags: std.c.TFD = .{ .CLOEXEC = true, .NONBLOCK = true };
            const fd = std.c.timerfd_create(.MONOTONIC, @bitCast(flags));
            if (fd < 0) return error.TimerQueueFailed;
            return .{ .fd = fd };
        } else return error.TimerBackendUnsupported;
    }

    fn waitUntil(self: Kernel, deadline: u64) !void {
        const current = try now();
        if (current >= deadline) return;
        if (builtin.os.tag == .macos) {
            const change: std.c.Kevent = .{ .ident = 1, .filter = std.c.EVFILT.TIMER, .flags = std.c.EV.ADD | std.c.EV.ONESHOT, .fflags = std.c.NOTE.NSECONDS, .data = @intCast(deadline - current), .udata = 0 };
            var event: std.c.Kevent = undefined;
            const result = std.c.kevent(self.fd, @ptrCast(&change), 1, @ptrCast(&event), 1, null);
            if (result < 0 and std.posix.errno(result) == .INTR) return;
            if (result != 1 or event.flags & std.c.EV.ERROR != 0) return error.TimerWaitFailed;
        } else if (builtin.os.tag == .linux) {
            const specification: std.c.itimerspec = .{
                .it_interval = .{ .sec = 0, .nsec = 0 },
                .it_value = .{ .sec = @intCast(deadline / std.time.ns_per_s), .nsec = @intCast(deadline % std.time.ns_per_s) },
            };
            // timerfd uses the same monotonic clock as registration. A real
            // descriptor event wakes the host; no JS callback sleeps or spins.
            const flags: std.c.TFD.TIMER = .{ .ABSTIME = true };
            if (std.c.timerfd_settime(self.fd, @bitCast(flags), &specification, null) != 0) return error.TimerWaitFailed;
            var descriptor: std.c.pollfd = .{ .fd = self.fd, .events = std.c.POLL.IN, .revents = 0 };
            const result = std.c.poll(@ptrCast(&descriptor), 1, -1);
            if (result < 0 and std.posix.errno(result) == .INTR) return;
            if (result != 1 or descriptor.revents & std.c.POLL.IN == 0) return error.TimerWaitFailed;
            var expirations: u64 = 0;
            const count = std.c.read(self.fd, @ptrCast(&expirations), @sizeOf(u64));
            if (count < 0 and std.posix.errno(count) == .INTR) return;
            if (count != @sizeOf(u64)) return error.TimerWaitFailed;
        }
    }
};

const Task = struct {
    id: u64,
    deadline: u64,
    function: *types.JSObject,
    referenced: bool,
    interval_ns: u64,
};

pub const Loop = struct {
    allocator: std.mem.Allocator,
    ctx: *types.JSContextRef,
    kernel: ?Kernel = null,
    noop_fn: ?*types.JSObject = null,
    flush_next_ticks_fn: ?*types.JSObject = null,
    post_microtask_dirty: bool = false,
    tasks: std.ArrayListUnmanaged(Task) = .empty,
    immediates: std.ArrayListUnmanaged(Task) = .empty,
    next_id: u64 = 1,
    previous: ?*Loop = null,

    pub fn init(allocator: std.mem.Allocator, ctx: *types.JSContextRef) !Loop {
        return .{ .allocator = allocator, .ctx = ctx };
    }

    fn ensureKernel(self: *Loop) !Kernel {
        if (self.kernel) |k| return k;
        const k = try Kernel.init();
        self.kernel = k;
        return k;
    }

    pub fn install(self: *Loop, global: *types.JSGlobalObject) void {
        self.previous = active;
        active = self;
        callback.registerCallback(self.ctx, global, "__home_tool_timer_schedule", schedule);
        callback.registerCallback(self.ctx, global, "__home_tool_timer_control", control);
        callback.registerCallback(self.ctx, global, "__home_tool_immediate_schedule", scheduleImmediate);
        callback.registerCallback(self.ctx, global, "__home_tool_mark_next_tick_dirty", markNextTickDirty);
        callback.registerCallback(self.ctx, global, "__home_tool_sleep_sync", sleepSync);
    }

    fn release(self: *Loop, task: Task) void {
        api.JSValueUnprotect(self.ctx, @ptrCast(task.function));
    }

    pub fn deinit(self: *Loop) void {
        if (active == self) active = self.previous;
        for (self.tasks.items) |task| self.release(task);
        self.tasks.deinit(self.allocator);
        for (self.immediates.items) |task| self.release(task);
        self.immediates.deinit(self.allocator);
        if (self.noop_fn) |nf| {
            api.JSValueUnprotect(self.ctx, @ptrCast(nf));
            self.noop_fn = null;
        }
        if (self.flush_next_ticks_fn) |ff| {
            api.JSValueUnprotect(self.ctx, @ptrCast(ff));
            self.flush_next_ticks_fn = null;
        }
        if (self.kernel) |k| {
            _ = std.c.close(k.fd);
            self.kernel = null;
        }
    }

    fn enqueue(self: *Loop, function: *types.JSObject, milliseconds: u64, referenced: bool, repeat: bool) !u64 {
        if (self.next_id >= 0x1fffffffffffff) return error.TimerIdExhausted;
        const deadline = std.math.add(u64, try now(), milliseconds * std.time.ns_per_ms) catch return error.TimerClockOverflow;
        const id = self.next_id;
        try self.tasks.append(self.allocator, .{ .id = id, .deadline = deadline, .function = function, .referenced = referenced, .interval_ns = if (repeat) milliseconds * std.time.ns_per_ms else 0 });
        api.JSValueProtect(self.ctx, @ptrCast(function));
        self.next_id += 1;
        return id;
    }

    fn enqueueImmediate(self: *Loop, function: *types.JSObject, referenced: bool) !u64 {
        if (self.next_id >= 0x1fffffffffffff) return error.TimerIdExhausted;
        const id = self.next_id;
        try self.immediates.append(self.allocator, .{ .id = id, .deadline = 0, .function = function, .referenced = referenced, .interval_ns = 0 });
        api.JSValueProtect(self.ctx, @ptrCast(function));
        self.next_id += 1;
        return id;
    }

    pub fn hasReferences(self: *Loop) bool {
        if (self.post_microtask_dirty) return true;
        for (self.tasks.items) |task| if (task.referenced) return true;
        for (self.immediates.items) |task| if (task.referenced) return true;
        return false;
    }

    pub const StepResult = struct {
        progressed: bool = false,
        diagnostic: ?[]u8 = null,
        /// Milliseconds until the earliest pending timer (referenced or unreferenced),
        /// or null if there are no pending timers. 0 means due immediately.
        next_wait_ms: ?i32 = null,
    };

    /// Run one non-blocking turn of due timers, queued immediates, and
    /// microtask checkpoints. Designed to integrate with an outer poll() loop
    /// (HTTP server, async pipes, background fetches, POSIX signals).
    pub fn stepOnce(self: *Loop, handler: *types.JSValue) !StepResult {
        return self.stepOnceWithCheckpoint(handler, true);
    }

    pub fn stepOnceFast(self: *Loop, handler: *types.JSValue, run_initial_checkpoint: bool) !StepResult {
        return self.stepOnceWithCheckpoint(handler, run_initial_checkpoint);
    }

    fn stepOnceWithCheckpoint(self: *Loop, handler: *types.JSValue, run_initial_checkpoint: bool) !StepResult {
        var progressed = false;
        if (run_initial_checkpoint) {
            if (try self.checkpoint(handler)) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
        }
        if (self.tasks.items.len == 0 and self.immediates.items.len == 0) {
            return .{ .progressed = false, .diagnostic = null, .next_wait_ms = null };
        }
        const timer_cutoff = self.next_id - 1;
        const phase_time = try now();
        while (self.earliestTimer(timer_cutoff, phase_time)) |index| {
            const task = self.tasks.swapRemove(index);
            defer self.release(task);
            if (task.interval_ns != 0) {
                var repeated = task;
                repeated.deadline = try std.math.add(u64, try now(), task.interval_ns);
                try self.tasks.append(self.allocator, repeated);
                api.JSValueProtect(self.ctx, @ptrCast(repeated.function));
            }
            progressed = true;
            if (try self.invoke(task.function, handler)) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
            if (try self.checkpoint(handler)) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
        }
        const immediate_cutoff = self.next_id - 1;
        var defer_immediate_checkpoint = false;
        while (self.nextImmediate(immediate_cutoff)) |index| {
            const task = self.immediates.swapRemove(index);
            defer self.release(task);
            progressed = true;
            while (true) {
                const res = try self.invokeWithStatus(task.function, handler);
                if (res.diagnostic) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
                if (res.threw) {
                    defer_immediate_checkpoint = true;
                } else if (!defer_immediate_checkpoint) {
                    if (try self.checkpoint(handler)) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
                }
                if (!res.more) break;
            }
        }
        if (defer_immediate_checkpoint) {
            if (try self.checkpoint(handler)) |diagnostic| return .{ .progressed = true, .diagnostic = diagnostic };
        }
        var next_wait_ms: ?i32 = null;
        if (self.immediates.items.len > 0) {
            next_wait_ms = 0;
        } else if (self.earliestTimer(std.math.maxInt(u64), std.math.maxInt(u64))) |index| {
            const current = try now();
            const deadline = self.tasks.items[index].deadline;
            if (deadline <= current) {
                next_wait_ms = 0;
            } else {
                const diff_ms = (deadline - current + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
                next_wait_ms = @intCast(@min(diff_ms, @as(u64, std.math.maxInt(i32))));
            }
        }
        return .{ .progressed = progressed, .diagnostic = null, .next_wait_ms = next_wait_ms };
    }

    fn earliestTimer(self: *Loop, cutoff: u64, deadline: u64) ?usize {
        var result: ?usize = null;
        for (self.tasks.items, 0..) |task, index| {
            if (task.id > cutoff or task.deadline > deadline) continue;
            if (result == null or task.deadline < self.tasks.items[result.?].deadline or
                (task.deadline == self.tasks.items[result.?].deadline and task.id < self.tasks.items[result.?].id)) result = index;
        }
        return result;
    }

    fn nextImmediate(self: *Loop, cutoff: u64) ?usize {
        var result: ?usize = null;
        for (self.immediates.items, 0..) |task, index| {
            if (task.id <= cutoff and (result == null or task.id < self.immediates.items[result.?].id)) result = index;
        }
        return result;
    }

    const InvokeStatus = struct {
        diagnostic: ?[]u8 = null,
        threw: bool = false,
        /// The function has more callbacks to run, each after a checkpoint.
        more: bool = false,
    };

    fn invokeWithStatus(self: *Loop, function: *types.JSObject, handler: *types.JSValue) !InvokeStatus {
        var exception: ?*types.JSValue = null;
        const handler_argument = [_]?*types.JSValue{handler};
        const result = api.JSObjectCallAsFunction(self.ctx, function, null, 1, &handler_argument, &exception);
        if (exception) |thrown| {
            api.JSValueProtect(self.ctx, thrown);
            defer api.JSValueUnprotect(self.ctx, thrown);
            const uncaught = api.JSValueToObject(self.ctx, handler, null) orelse return error.InvalidUncaughtHandler;
            const arguments = [_]?*types.JSValue{thrown};
            exception = null;
            const handled = api.JSObjectCallAsFunction(self.ctx, uncaught, null, 1, &arguments, &exception);
            if (exception) |failure| return .{ .diagnostic = try evaluate.valueToUtf8(self.allocator, self.ctx, failure), .threw = true };
            if (handled == null) return error.TimerDispatchFailed;
            return .{ .diagnostic = null, .threw = true };
        } else if (result == null) return error.TimerCallbackFailed;
        const status = api.JSValueToNumber(self.ctx, result.?, null);
        return .{ .diagnostic = null, .threw = status == 1 or status == 3, .more = status >= 2 };
    }

    fn invoke(self: *Loop, function: *types.JSObject, handler: *types.JSValue) !?[]u8 {
        const res = try self.invokeWithStatus(function, handler);
        return res.diagnostic;
    }

    fn ensureNoopFn(self: *Loop) ?*types.JSObject {
        if (self.noop_fn) |nf| return nf;
        var exc: ?*types.JSValue = null;
        const src = "(function(){})";
        const val = (evaluate.evaluateUtf8(self.allocator, self.ctx, src, null, 1, &exc) catch return null) orelse return null;
        const obj = api.JSValueToObject(self.ctx, val, null) orelse return null;
        api.JSValueProtect(self.ctx, @ptrCast(obj));
        self.noop_fn = obj;
        return obj;
    }

    fn ensureFlushNextTicksFn(self: *Loop) ?*types.JSObject {
        if (self.flush_next_ticks_fn) |ff| return ff;
        var exc: ?*types.JSValue = null;
        const src = "(function(){ if (typeof globalThis.__home_post_microtask_flush === 'function') globalThis.__home_post_microtask_flush(); })";
        const val = (evaluate.evaluateUtf8(self.allocator, self.ctx, src, null, 1, &exc) catch return null) orelse return null;
        const obj = api.JSValueToObject(self.ctx, val, null) orelse return null;
        api.JSValueProtect(self.ctx, @ptrCast(obj));
        self.flush_next_ticks_fn = obj;
        return obj;
    }

    pub fn flushNextTicks(self: *Loop, handler: *types.JSValue) !?[]u8 {
        if (!self.post_microtask_dirty) return null;
        while (self.post_microtask_dirty) {
            self.post_microtask_dirty = false;
            var exception: ?*types.JSValue = null;
            if (self.ensureFlushNextTicksFn()) |ff| {
                _ = api.JSObjectCallAsFunction(self.ctx, ff, null, 0, null, &exception);
            }
            if (exception) |thrown| {
                api.JSValueProtect(self.ctx, thrown);
                defer api.JSValueUnprotect(self.ctx, thrown);
                const uncaught = api.JSValueToObject(self.ctx, handler, null) orelse return error.InvalidUncaughtHandler;
                const arguments = [_]?*types.JSValue{thrown};
                exception = null;
                const handled = api.JSObjectCallAsFunction(self.ctx, uncaught, null, 1, &arguments, &exception);
                if (exception) |failure| return try evaluate.valueToUtf8(self.allocator, self.ctx, failure);
                if (handled == null) return error.TimerDispatchFailed;
            }
        }
        return null;
    }

    pub fn checkpointRejectionsOnly(self: *Loop, handler: *types.JSValue) !?[]u8 {
        if (try self.flushNextTicks(handler)) |diagnostic| return diagnostic;
        if (comptime options.use_zig_js) return rejections.checkpoint(self.allocator, self.ctx, handler);
        return null;
    }

    pub fn checkpoint(self: *Loop, handler: *types.JSValue) !?[]u8 {
        if (comptime options.use_zig_js) {
            // Fast microtask checkpoint: invoke a cached no-op JS function so zig-js
            // runs drainHostMicrotasks() without lexing, parsing, compiling, or
            // allocating AST/bytecode into the realm arena on every event-loop tick.
            var exception: ?*types.JSValue = null;
            if (self.ensureNoopFn()) |nf| {
                _ = api.JSObjectCallAsFunction(self.ctx, nf, null, 0, null, &exception);
            } else {
                _ = api.ZJSEvaluateScriptUTF8(self.ctx, "", 0, null, null, 1, &exception);
            }
            if (exception) |thrown| return try evaluate.valueToUtf8(self.allocator, self.ctx, thrown);
            if (try self.flushNextTicks(handler)) |diagnostic| return diagnostic;
            return rejections.checkpoint(self.allocator, self.ctx, handler);
        }
        const jobs = try evaluate.evaluateUtf8Detailed(self.allocator, self.ctx, "", "home:timer-checkpoint", 1);
        defer jobs.deinit(self.allocator);
        if (jobs.exception) |thrown| return try evaluate.valueToUtf8(self.allocator, self.ctx, thrown);
        return null;
    }

    pub fn drain(self: *Loop, handler: *types.JSValue) !?[]u8 {
        if (try self.checkpoint(handler)) |diagnostic| return diagnostic;
        while (self.hasReferences()) {
            var progressed = false;
            // Freeze the timer phase so tasks registered during callbacks do
            // not recursively consume the same turn, including intervals.
            const timer_cutoff = self.next_id - 1;
            const phase_time = try now();
            while (self.earliestTimer(timer_cutoff, phase_time)) |index| {
                const task = self.tasks.swapRemove(index);
                defer self.release(task);
                if (task.interval_ns != 0) {
                    var repeated = task;
                    repeated.deadline = try std.math.add(u64, try now(), task.interval_ns);
                    try self.tasks.append(self.allocator, repeated);
                    api.JSValueProtect(self.ctx, @ptrCast(repeated.function));
                }
                progressed = true;
                if (try self.invoke(task.function, handler)) |diagnostic| return diagnostic;
                if (try self.checkpoint(handler)) |diagnostic| return diagnostic;
            }
            // Immediates registered by timers enter this check phase. New
            // immediates registered by this batch (or its jobs) wait until the
            // next turn, allowing due timers to run before that next batch.
            const immediate_cutoff = self.next_id - 1;
            var defer_immediate_checkpoint = false;
            while (self.nextImmediate(immediate_cutoff)) |index| {
                const task = self.immediates.swapRemove(index);
                defer self.release(task);
                progressed = true;
                while (true) {
                    const res = try self.invokeWithStatus(task.function, handler);
                    if (res.diagnostic) |diagnostic| return diagnostic;
                    if (res.threw) {
                        defer_immediate_checkpoint = true;
                    } else if (!defer_immediate_checkpoint) {
                        if (try self.checkpoint(handler)) |diagnostic| return diagnostic;
                    }
                    if (!res.more) break;
                }
            }
            if (defer_immediate_checkpoint) {
                if (try self.checkpoint(handler)) |diagnostic| return diagnostic;
            }
            if (!progressed) {
                const index = self.earliestTimer(std.math.maxInt(u64), std.math.maxInt(u64)) orelse return null;
                const k = try self.ensureKernel();
                try k.waitUntil(self.tasks.items[index].deadline);
            }
        }
        return null;
    }
};

fn owner(ctx: *types.JSContextRef) ?*Loop {
    const loop = active orelse return null;
    return if (loop.ctx == ctx) loop else null;
}

fn markNextTickDirty(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    _ = count;
    _ = args;
    _ = exception;
    const c = ctx orelse return null;
    if (owner(c)) |loop| {
        loop.post_microtask_dirty = true;
    }
    return api.JSValueMakeUndefined(c);
}

fn sleepSync(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count >= 1) {
        if (args[0]) |v| {
            const ms = api.JSValueToNumber(c, v, exception);
            if (std.math.isFinite(ms) and ms > 0) {
                const clamped_ms = @min(ms, 2_147_483_647.0);
                if (comptime builtin.os.tag == .windows) {
                    const whole_ms: u32 = @intFromFloat(@ceil(clamped_ms));
                    std.os.windows.kernel32.Sleep(whole_ms);
                } else {
                    const total_ns: u64 = @intFromFloat(clamped_ms * @as(f64, std.time.ns_per_ms));
                    var req: std.c.timespec = .{
                        .sec = @intCast(total_ns / std.time.ns_per_s),
                        .nsec = @intCast(total_ns % std.time.ns_per_s),
                    };
                    var rem: std.c.timespec = .{ .sec = 0, .nsec = 0 };
                    while (true) {
                        const rc = std.c.nanosleep(&req, &rem);
                        if (rc == 0) break;
                        if (std.posix.errno(rc) == .INTR) {
                            req = rem;
                            continue;
                        }
                        break;
                    }
                }
            }
        }
    }
    return api.JSValueMakeUndefined(c);
}

fn schedule(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const loop = owner(c) orelse return api.JSValueMakeNumber(c, -1);
    if (count != 4) return api.JSValueMakeNumber(c, -1);
    const callback_object = api.JSValueToObject(c, args[0], exception) orelse return null;
    if (!api.JSObjectIsFunction(c, callback_object)) return api.JSValueMakeNumber(c, -1);
    const milliseconds = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(milliseconds) or milliseconds < 1 or milliseconds > 2147483647 or @floor(milliseconds) != milliseconds) return api.JSValueMakeNumber(c, -1);
    const id = loop.enqueue(callback_object, @intFromFloat(milliseconds), api.JSValueToBoolean(c, args[2]), api.JSValueToBoolean(c, args[3])) catch return api.JSValueMakeNumber(c, -1);
    return api.JSValueMakeNumber(c, @floatFromInt(id));
}

fn scheduleImmediate(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const loop = owner(c) orelse return api.JSValueMakeNumber(c, -1);
    if (count != 2) return api.JSValueMakeNumber(c, -1);
    const callback_object = api.JSValueToObject(c, args[0], exception) orelse return null;
    if (!api.JSObjectIsFunction(c, callback_object)) return api.JSValueMakeNumber(c, -1);
    const id = loop.enqueueImmediate(callback_object, api.JSValueToBoolean(c, args[1])) catch return api.JSValueMakeNumber(c, -1);
    return api.JSValueMakeNumber(c, @floatFromInt(id));
}

fn control(ctx: ?*types.JSContextRef, function: ?*types.JSObject, this: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const loop = owner(c) orelse return api.JSValueMakeBoolean(c, false);
    if (count < 2) return api.JSValueMakeBoolean(c, false);
    const number = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(number) or number < 1 or number > 0x1fffffffffffff or @floor(number) != number) return api.JSValueMakeBoolean(c, false);
    const id: u64 = @intFromFloat(number);
    const queue = if (count > 3 and api.JSValueToBoolean(c, args[3])) &loop.immediates else &loop.tasks;
    for (queue.items, 0..) |*task, index| {
        if (task.id != id) continue;
        if (api.JSValueToBoolean(c, args[0])) {
            task.referenced = count > 2 and api.JSValueToBoolean(c, args[2]);
        } else {
            const removed = queue.swapRemove(index);
            loop.release(removed);
        }
        return api.JSValueMakeBoolean(c, true);
    }
    return api.JSValueMakeBoolean(c, false);
}
