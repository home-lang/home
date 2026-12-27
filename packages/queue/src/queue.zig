const std = @import("std");
const builtin = @import("builtin");
const native_os = builtin.os.tag;
const Io = std.Io;
const posix = std.posix;
const c = std.c;

/// Winsock shims. Zig 0.17 dropped most WSA* and berkeley-socket externs
/// from `std.os.windows.ws2_32`; declare the subset we use here.
const winsock = if (native_os == .windows) struct {
    const ws = std.os.windows.ws2_32;
    const SOCKET = *anyopaque;

    const WSADATA = extern struct {
        wVersion: u16,
        wHighVersion: u16,
        iMaxSockets: u16,
        iMaxUdpDg: u16,
        lpVendorInfo: ?[*:0]u8,
        szDescription: [257]u8,
        szSystemStatus: [129]u8,
    };

    extern "ws2_32" fn WSAStartup(wVersionRequested: u16, lpWSAData: *WSADATA) callconv(.winapi) c_int;
    extern "ws2_32" fn socket(af: c_int, typ: c_int, protocol: c_int) callconv(.winapi) SOCKET;
    extern "ws2_32" fn connect(s: SOCKET, name: *const ws.sockaddr, namelen: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) c_int;
    extern "ws2_32" fn send(s: SOCKET, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(s: SOCKET, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;

    const INVALID_SOCKET: SOCKET = @ptrFromInt(std.math.maxInt(usize));
} else void;

/// Thread-safe mutex (Zig 0.16 compatible - uses atomic spinlock)
const Mutex = struct {
    state: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *Mutex) void {
        while (!self.state.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Mutex) void {
        self.state.unlock();
    }
};

/// Get current unix timestamp in seconds (cross-platform)
fn getTimestamp() i64 {
    if (comptime native_os == .windows) {
        return windowsTimestamp();
    } else if (comptime native_os == .linux) {
        const linux = std.os.linux;
        var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
        if (linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
        return @as(i64, @intCast(ts.sec));
    } else {
        var ts: c.timespec = undefined;
        if (c.clock_gettime(c.CLOCK.REALTIME, &ts) != 0) return 0;
        return ts.sec;
    }
}

/// Windows timestamp: seconds since Unix epoch using RtlGetSystemTimePrecise
/// Returns 100-nanosecond intervals since FILETIME epoch (Jan 1, 1601)
fn windowsTimestamp() i64 {
    const ticks = std.os.windows.ntdll.RtlGetSystemTimePrecise();
    // Convert 100ns ticks to seconds and adjust from FILETIME epoch to Unix epoch
    return @divFloor(ticks, 10_000_000) - 11_644_473_600;
}

/// Get nanosecond timestamp for jitter (cross-platform)
fn getNanoTimestamp() i128 {
    if (comptime native_os == .windows) {
        return @as(i128, windowsTimestamp()) * std.time.ns_per_s;
    } else if (comptime native_os == .linux) {
        const linux = std.os.linux;
        var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
        if (linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
        return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
    } else {
        var ts: c.timespec = undefined;
        if (c.clock_gettime(c.CLOCK.REALTIME, &ts) != 0) return 0;
        return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
    }
}

/// Queue connection/driver types
pub const ConnectionType = enum {
    sync, // Execute immediately
    database, // Database-backed queue
    redis, // Redis queue
    memory, // In-memory queue
    sqs, // AWS SQS
};

/// Job status
pub const JobStatus = enum {
    pending,
    processing,
    completed,
    failed,
    retrying,
    cancelled,
};

/// Backoff strategy types
pub const BackoffStrategy = enum {
    none, // No backoff
    fixed, // Fixed delay between retries
    linear, // delay = base + (attempt * factor)
    exponential, // delay = base * (factor ^ attempt)
    custom, // Use custom backoff array
};

/// Backoff configuration
pub const BackoffConfig = struct {
    strategy: BackoffStrategy = .exponential,
    base_delay_ms: u64 = 1000,
    factor: f64 = 2.0,
    max_delay_ms: u64 = 60000,
    jitter: bool = false,
    custom_delays: ?[]const u64 = null,

    pub fn none() BackoffConfig {
        return .{ .strategy = .none };
    }

    pub fn fixed(delay_ms: u64) BackoffConfig {
        return .{
            .strategy = .fixed,
            .base_delay_ms = delay_ms,
        };
    }

    pub fn linear(base_ms: u64, increment_ms: u64) BackoffConfig {
        return .{
            .strategy = .linear,
            .base_delay_ms = base_ms,
            .factor = @floatFromInt(increment_ms),
        };
    }

    pub fn exponential(base_ms: u64, factor: f64) BackoffConfig {
        return .{
            .strategy = .exponential,
            .base_delay_ms = base_ms,
            .factor = factor,
        };
    }

    pub fn custom(delays: []const u64) BackoffConfig {
        return .{
            .strategy = .custom,
            .custom_delays = delays,
        };
    }

    pub fn withJitter(self: BackoffConfig) BackoffConfig {
        var config = self;
        config.jitter = true;
        return config;
    }

    pub fn withMaxDelay(self: BackoffConfig, max_ms: u64) BackoffConfig {
        var config = self;
        config.max_delay_ms = max_ms;
        return config;
    }

    pub fn calculateDelay(self: *const BackoffConfig, attempt: u32) u64 {
        var delay: u64 = switch (self.strategy) {
            .none => 0,
            .fixed => self.base_delay_ms,
            .linear => blk: {
                if (!std.math.isFinite(self.factor) or self.factor <= 0) {
                    break :blk self.base_delay_ms;
                }
                const max_f: f64 = @floatFromInt(self.max_delay_ms);
                const inc_f = @min(self.factor, max_f);
                const increment: u64 = @intFromFloat(inc_f);
                const extra = @as(u64, attempt) *| increment;
                break :blk self.base_delay_ms +| extra;
            },
            .exponential => blk: {
                if (!std.math.isFinite(self.factor) or self.factor < 0) {
                    break :blk self.base_delay_ms;
                }
                const multiplier = std.math.pow(f64, self.factor, @floatFromInt(attempt));
                if (!std.math.isFinite(multiplier) or multiplier < 0) {
                    break :blk self.max_delay_ms;
                }
                const result = @as(f64, @floatFromInt(self.base_delay_ms)) * multiplier;
                const max_f: f64 = @floatFromInt(self.max_delay_ms);
                if (!std.math.isFinite(result) or result >= max_f) {
                    break :blk self.max_delay_ms;
                }
                break :blk @intFromFloat(@max(0.0, result));
            },
            .custom => blk: {
                if (self.custom_delays) |delays| {
                    if (delays.len == 0) break :blk self.base_delay_ms;
                    const idx = @min(@as(usize, attempt), delays.len - 1);
                    break :blk delays[idx];
                }
                break :blk self.base_delay_ms;
            },
        };

        delay = @min(delay, self.max_delay_ms);

        if (self.jitter and delay > 0) {
            const jitter_amount = delay / 4;
            const time_ns: u64 = @intCast(@mod(getNanoTimestamp(), @as(i128, @intCast(jitter_amount + 1))));
            delay = delay +| time_ns;
        }

        return delay;
    }
};

/// Job context for passing additional data
pub const JobContext = struct {
    data: std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) JobContext {
        return .{
            .data = std.StringHashMap([]const u8).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *JobContext) void {
        var it = self.data.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.data.deinit();
    }

    pub fn set(self: *JobContext, key: []const u8, value: []const u8) !void {
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        if (self.data.getPtr(key)) |existing_val| {
            self.allocator.free(existing_val.*);
            existing_val.* = owned_value;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.data.put(owned_key, owned_value);
    }

    pub fn get(self: *const JobContext, key: []const u8) ?[]const u8 {
        return self.data.get(key);
    }
};

/// Enhanced Job structure with fluent API support
pub const Job = struct {
    id: []const u8,
    name: []const u8,
    queue_name: []const u8,
    payload: []const u8,
    attempts: u32,
    max_attempts: u32,
    delay_until: ?i64,
    timeout_ms: u64,
    status: JobStatus,
    created_at: i64,
    started_at: ?i64,
    completed_at: ?i64,
    failed_at: ?i64,
    error_message: ?[]const u8,
    backoff: BackoffConfig,
    tags: ?[]const []const u8,
    priority: u8,
    unique_key: ?[]const u8,
    context: ?*JobContext,
    allocator: std.mem.Allocator,

    on_success: ?*const fn (*Job) void,
    on_failure: ?*const fn (*Job, anyerror) void,
    on_finally: ?*const fn (*Job) void,

    const Self = @This();

    pub fn create(allocator: std.mem.Allocator, name: []const u8, queue_name: []const u8, payload: []const u8) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        var buf: [32]u8 = undefined;
        const job_id = @intFromPtr(self);
        const id = try std.fmt.bufPrint(&buf, "job_{x}", .{job_id});

        const owned_id = try allocator.dupe(u8, id);
        errdefer allocator.free(owned_id);
        const owned_name = try allocator.dupe(u8, name);
        errdefer allocator.free(owned_name);
        const owned_queue = try allocator.dupe(u8, queue_name);
        errdefer allocator.free(owned_queue);
        const owned_payload = try allocator.dupe(u8, payload);
        errdefer allocator.free(owned_payload);

        self.* = Self{
            .id = owned_id,
            .name = owned_name,
            .queue_name = owned_queue,
            .payload = owned_payload,
            .attempts = 0,
            .max_attempts = 3,
            .delay_until = null,
            .timeout_ms = 60000,
            .status = .pending,
            .created_at = getTimestamp(),
            .started_at = null,
            .completed_at = null,
            .failed_at = null,
            .error_message = null,
            .backoff = BackoffConfig.exponential(1000, 2.0),
            .tags = null,
            .priority = 128,
            .unique_key = null,
            .context = null,
            .allocator = allocator,
            .on_success = null,
            .on_failure = null,
            .on_finally = null,
        };

        return self;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.id);
        self.allocator.free(self.name);
        self.allocator.free(self.queue_name);
        self.allocator.free(self.payload);
        if (self.error_message) |msg| {
            self.allocator.free(msg);
        }
        if (self.unique_key) |key| {
            self.allocator.free(key);
        }
        if (self.context) |ctx| {
            ctx.deinit();
            self.allocator.destroy(ctx);
        }
        self.allocator.destroy(self);
    }

    pub fn tries(self: *Self, count: u32) *Self {
        self.max_attempts = count;
        return self;
    }

    pub fn timeout(self: *Self, ms: u64) *Self {
        self.timeout_ms = ms;
        return self;
    }

    pub fn timeoutSeconds(self: *Self, seconds: u64) *Self {
        self.timeout_ms = seconds * 1000;
        return self;
    }

    pub fn delay(self: *Self, seconds: i64) *Self {
        self.delay_until = getTimestamp() + seconds;
        return self;
    }

    pub fn delayUntil(self: *Self, timestamp: i64) *Self {
        self.delay_until = timestamp;
        return self;
    }

    pub fn withBackoff(self: *Self, config: BackoffConfig) *Self {
        self.backoff = config;
        return self;
    }

    pub fn backoffArray(self: *Self, delays: []const u64) *Self {
        self.backoff = BackoffConfig.custom(delays);
        return self;
    }

    pub fn withPriority(self: *Self, prio: u8) *Self {
        self.priority = prio;
        return self;
    }

    pub fn highPriority(self: *Self) *Self {
        self.priority = 32;
        return self;
    }

    pub fn lowPriority(self: *Self) *Self {
        self.priority = 224;
        return self;
    }

    pub fn unique(self: *Self, key: []const u8) !*Self {
        const new_key = try self.allocator.dupe(u8, key);
        if (self.unique_key) |old| {
            self.allocator.free(old);
        }
        self.unique_key = new_key;
        return self;
    }

    pub fn withContext(self: *Self, ctx: *JobContext) *Self {
        self.context = ctx;
        return self;
    }

    pub fn onSuccess(self: *Self, callback: *const fn (*Job) void) *Self {
        self.on_success = callback;
        return self;
    }

    pub fn onFailure(self: *Self, callback: *const fn (*Job, anyerror) void) *Self {
        self.on_failure = callback;
        return self;
    }

    pub fn onFinally(self: *Self, callback: *const fn (*Job) void) *Self {
        self.on_finally = callback;
        return self;
    }

    pub fn incrementAttempts(self: *Self) void {
        self.attempts += 1;
        if (self.attempts < self.max_attempts) {
            self.status = .retrying;
        } else {
            self.status = .failed;
            self.failed_at = getTimestamp();
        }
    }

    pub fn markAsProcessing(self: *Self) void {
        self.status = .processing;
        self.started_at = getTimestamp();
    }

    pub fn markAsCompleted(self: *Self) void {
        self.status = .completed;
        self.completed_at = getTimestamp();
        if (self.on_success) |callback| {
            callback(self);
        }
        if (self.on_finally) |callback| {
            callback(self);
        }
    }

    pub fn markAsFailed(self: *Self, err: anyerror) void {
        self.status = .failed;
        self.failed_at = getTimestamp();
        if (self.on_failure) |callback| {
            callback(self, err);
        }
        if (self.on_finally) |callback| {
            callback(self);
        }
    }

    pub fn markAsCancelled(self: *Self) void {
        self.status = .cancelled;
    }

    pub fn canRetry(self: *Self) bool {
        return self.attempts < self.max_attempts and self.status != .cancelled;
    }

    pub fn isReady(self: *Self) bool {
        if (self.delay_until) |until| {
            return getTimestamp() >= until;
        }
        return true;
    }

    pub fn getRetryDelay(self: *Self) u64 {
        return self.backoff.calculateDelay(self.attempts);
    }

    pub fn setError(self: *Self, message: []const u8) !void {
        const new_msg = try self.allocator.dupe(u8, message);
        if (self.error_message) |old| {
            self.allocator.free(old);
        }
        self.error_message = new_msg;
    }
};

/// Job builder for creating jobs with fluent API
pub const JobBuilder = struct {
    built_job: *Job,
    queue_ref: *Queue,

    const Self = @This();

    pub fn init(q: *Queue, name: []const u8, payload: []const u8) !Self {
        const j = try Job.create(q.allocator, name, q.config.default_queue, payload);
        return .{
            .built_job = j,
            .queue_ref = q,
        };
    }

    pub fn onQueue(self: *Self, queue_name: []const u8) !*Self {
        const new_queue = try self.queue_ref.allocator.dupe(u8, queue_name);
        self.queue_ref.allocator.free(self.built_job.queue_name);
        self.built_job.queue_name = new_queue;
        return self;
    }

    pub fn tries(self: *Self, count: u32) *Self {
        _ = self.built_job.tries(count);
        return self;
    }

    pub fn timeout(self: *Self, ms: u64) *Self {
        _ = self.built_job.timeout(ms);
        return self;
    }

    pub fn timeoutSeconds(self: *Self, seconds: u64) *Self {
        _ = self.built_job.timeoutSeconds(seconds);
        return self;
    }

    pub fn delay(self: *Self, seconds: i64) *Self {
        _ = self.built_job.delay(seconds);
        return self;
    }

    pub fn delayUntil(self: *Self, timestamp: i64) *Self {
        _ = self.built_job.delayUntil(timestamp);
        return self;
    }

    pub fn withBackoff(self: *Self, config: BackoffConfig) *Self {
        _ = self.built_job.withBackoff(config);
        return self;
    }

    pub fn backoffArray(self: *Self, delays: []const u64) *Self {
        _ = self.built_job.backoffArray(delays);
        return self;
    }

    pub fn withPriority(self: *Self, prio: u8) *Self {
        _ = self.built_job.withPriority(prio);
        return self;
    }

    pub fn highPriority(self: *Self) *Self {
        _ = self.built_job.highPriority();
        return self;
    }

    pub fn lowPriority(self: *Self) *Self {
        _ = self.built_job.lowPriority();
        return self;
    }

    pub fn unique(self: *Self, key: []const u8) !*Self {
        _ = try self.built_job.unique(key);
        return self;
    }

    pub fn onSuccess(self: *Self, callback: *const fn (*Job) void) *Self {
        _ = self.built_job.onSuccess(callback);
        return self;
    }

    pub fn onFailure(self: *Self, callback: *const fn (*Job, anyerror) void) *Self {
        _ = self.built_job.onFailure(callback);
        return self;
    }

    pub fn onFinally(self: *Self, callback: *const fn (*Job) void) *Self {
        _ = self.built_job.onFinally(callback);
        return self;
    }

    pub fn dispatch(self: *Self) !*Job {
        return try self.queue_ref.addJob(self.built_job);
    }

    pub fn dispatchNow(self: *Self, handler: *const fn (*Job) anyerror!void) !void {
        defer self.built_job.deinit();
        self.built_job.markAsProcessing();
        handler(self.built_job) catch |err| {
            self.built_job.markAsFailed(err);
            return err;
        };
        self.built_job.markAsCompleted();
    }
};

/// Queue configuration
pub const QueueConfig = struct {
    connection: ConnectionType,
    default_queue: []const u8,
    retry_after: i64,
    max_jobs: usize,
    poll_interval_ms: u64,

    redis_url: ?[]const u8,
    database_table: ?[]const u8,
    database_path: ?[]const u8,
    sqs_queue_url: ?[]const u8,
    sqs_region: ?[]const u8,

    pub fn default() QueueConfig {
        return .{
            .connection = .memory,
            .default_queue = "default",
            .retry_after = 90,
            .max_jobs = 1000,
            .poll_interval_ms = 100,
            .redis_url = null,
            .database_table = null,
            .database_path = null,
            .sqs_queue_url = null,
            .sqs_region = null,
        };
    }

    pub fn memory() QueueConfig {
        return default();
    }

    pub fn redis(url: []const u8) QueueConfig {
        var config = default();
        config.connection = .redis;
        config.redis_url = url;
        return config;
    }

    pub fn database(path: []const u8) QueueConfig {
        var config = default();
        config.connection = .database;
        config.database_path = path;
        return config;
    }

    pub fn sqs(queue_url: []const u8, region: []const u8) QueueConfig {
        var config = default();
        config.connection = .sqs;
        config.sqs_queue_url = queue_url;
        config.sqs_region = region;
        return config;
    }

    pub fn sync() QueueConfig {
        var config = default();
        config.connection = .sync;
        return config;
    }
};

/// Queue driver interface
pub const QueueDriver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        push: *const fn (ptr: *anyopaque, j: *Job) anyerror!void,
        pop: *const fn (ptr: *anyopaque, queue_name: []const u8) ?*Job,
        size: *const fn (ptr: *anyopaque, queue_name: []const u8) usize,
        clear: *const fn (ptr: *anyopaque, queue_name: []const u8) void,
        deinitFn: *const fn (ptr: *anyopaque) void,
    };

    pub fn push(self: *QueueDriver, j: *Job) !void {
        return self.vtable.push(self.ptr, j);
    }

    pub fn pop(self: *QueueDriver, queue_name: []const u8) ?*Job {
        return self.vtable.pop(self.ptr, queue_name);
    }

    pub fn size(self: *QueueDriver, queue_name: []const u8) usize {
        return self.vtable.size(self.ptr, queue_name);
    }

    pub fn clear(self: *QueueDriver, queue_name: []const u8) void {
        self.vtable.clear(self.ptr, queue_name);
    }

    pub fn deinitDriver(self: *QueueDriver) void {
        self.vtable.deinitFn(self.ptr);
    }
};

/// In-memory queue driver (default)
pub const MemoryQueueDriver = struct {
    allocator: std.mem.Allocator,
    queues: std.StringHashMap(std.ArrayList(*Job)),
    mutex: Mutex,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .queues = std.StringHashMap(std.ArrayList(*Job)).init(allocator),
            .mutex = .{},
        };
        return self;
    }

    pub fn driver(self: *Self) QueueDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .push = pushFn,
                .pop = popFn,
                .size = sizeFn,
                .clear = clearFn,
                .deinitFn = deinitFn,
            },
        };
    }

    fn pushFn(ptr: *anyopaque, j: *Job) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        const owned_queue_name = try self.allocator.dupe(u8, j.queue_name);
        errdefer self.allocator.free(owned_queue_name);

        const result = try self.queues.getOrPut(owned_queue_name);
        if (!result.found_existing) {
            result.value_ptr.* = .empty;
        } else {
            self.allocator.free(owned_queue_name);
        }

        // Insert by priority (lower priority number = higher priority)
        var insert_idx: usize = result.value_ptr.items.len;
        for (result.value_ptr.items, 0..) |existing_job, i| {
            if (j.priority < existing_job.priority) {
                insert_idx = i;
                break;
            }
        }

        try result.value_ptr.insert(self.allocator, insert_idx, j);
    }

    fn popFn(ptr: *anyopaque, queue_name: []const u8) ?*Job {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.queues.getPtr(queue_name)) |queue_jobs| {
            for (queue_jobs.items, 0..) |j, i| {
                if (j.isReady()) {
                    return queue_jobs.orderedRemove(i);
                }
            }
        }

        return null;
    }

    fn sizeFn(ptr: *anyopaque, queue_name: []const u8) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.queues.get(queue_name)) |queue_jobs| {
            return queue_jobs.items.len;
        }
        return 0;
    }

    fn clearFn(ptr: *anyopaque, queue_name: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        // Queue names are owned independently of jobs, so processing and
        // freeing the first job cannot invalidate the map's lookup key.
        if (self.queues.fetchRemove(queue_name)) |entry| {
            self.allocator.free(entry.key);
            // Copy items and ArrayList since fetchRemove returns const values.
            const jobs = entry.value.items;
            var list = entry.value;
            for (jobs) |j| {
                j.deinit();
            }
            list.deinit(self.allocator);
        }
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        var it = self.queues.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.items) |j| {
                j.deinit();
            }
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.queues.deinit();
        self.allocator.destroy(self);
    }
};

/// Redis queue driver - uses Redis lists for job queuing
pub const RedisQueueDriver = struct {
    allocator: std.mem.Allocator,
    redis: Redis,
    config: QueueConfig,
    mutex: Mutex,
    // In-memory job tracking (Redis stores serialized payloads)
    job_map: std.StringHashMap(*Job),

    const Self = @This();

    // Inline Redis client for self-contained package
    const Redis = struct {
        allocator: std.mem.Allocator,
        socket: ?posix.socket_t = null,
        host: []const u8,
        port: u16,
        username: ?[]const u8 = null,
        password: ?[]const u8 = null,
        use_tls: bool = false,
        read_buffer: [8192]u8 = undefined,
        read_pos: usize = 0,
        read_len: usize = 0,

        pub fn init(allocator: std.mem.Allocator, url: ?[]const u8) Redis {
            // Parse redis://[user:pass@]host:port from URL (flag rediss:// so connect() fails closed)
            var host: []const u8 = "127.0.0.1";
            var port: u16 = 6379;
            var username: ?[]const u8 = null;
            var password: ?[]const u8 = null;
            var use_tls = false;

            if (url) |u| {
                var remaining = u;
                if (std.mem.startsWith(u8, remaining, "rediss://")) {
                    use_tls = true;
                    remaining = remaining[9..];
                } else if (std.mem.startsWith(u8, remaining, "redis://")) {
                    remaining = remaining[8..];
                }
                // Parse optional auth credentials (`[username]:password@`)
                if (std.mem.indexOf(u8, remaining, "@")) |at| {
                    const auth = remaining[0..at];
                    if (std.mem.indexOfScalar(u8, auth, ':')) |colon| {
                        if (colon > 0) username = auth[0..colon];
                        if (colon + 1 < auth.len) password = auth[colon + 1 ..];
                    } else if (auth.len > 0) {
                        password = auth;
                    }
                    remaining = remaining[at + 1 ..];
                }
                // Parse host:port
                if (std.mem.indexOf(u8, remaining, ":")) |colon| {
                    host = remaining[0..colon];
                    const port_end = std.mem.indexOf(u8, remaining[colon + 1 ..], "/") orelse (remaining.len - colon - 1);
                    port = std.fmt.parseInt(u16, remaining[colon + 1 .. colon + 1 + port_end], 10) catch 6379;
                } else if (std.mem.indexOf(u8, remaining, "/")) |slash| {
                    host = remaining[0..slash];
                } else {
                    host = remaining;
                }
            }

            return .{
                .allocator = allocator,
                .host = host,
                .port = port,
                .username = username,
                .password = password,
                .use_tls = use_tls,
            };
        }

        fn parseStrictIpv4(host: []const u8) ?u32 {
            var parts: [4]u8 = undefined;
            var iter = std.mem.splitScalar(u8, host, '.');
            var i: usize = 0;
            while (iter.next()) |part| {
                if (i >= 4 or part.len == 0) return null;
                parts[i] = std.fmt.parseInt(u8, part, 10) catch return null;
                i += 1;
            }
            if (i != 4) return null;
            return @as(u32, parts[0]) | (@as(u32, parts[1]) << 8) | (@as(u32, parts[2]) << 16) | (@as(u32, parts[3]) << 24);
        }

        fn resolveIpv4(allocator: std.mem.Allocator, host: []const u8) !u32 {
            if (host.len == 0) return error.ConnectionFailed;
            if (std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "localhost")) {
                return 0x0100007F; // 127.0.0.1 in network byte order
            }
            if (parseStrictIpv4(host)) |addr| return addr;

            // Resolve DNS hostname via libc getaddrinfo when available; fail closed otherwise.
            if (comptime native_os != .windows and @import("builtin").link_libc) {
                const host_z = try allocator.allocSentinel(u8, host.len, 0);
                defer allocator.free(host_z);
                @memcpy(host_z, host);

                var hints: std.c.addrinfo = std.mem.zeroes(std.c.addrinfo);
                hints.family = std.c.AF.INET;
                hints.socktype = std.c.SOCK.STREAM;
                var res: ?*std.c.addrinfo = null;
                if (@intFromEnum(std.c.getaddrinfo(host_z.ptr, null, &hints, &res)) != 0) {
                    return error.ConnectionFailed;
                }
                defer if (res) |r| std.c.freeaddrinfo(r);
                var cur = res;
                while (cur) |ai| : (cur = ai.next) {
                    if (ai.addr) |sa| {
                        if (ai.family == std.c.AF.INET) {
                            const sin: *const posix.sockaddr.in = @ptrCast(@alignCast(sa));
                            return sin.addr;
                        }
                    }
                }
            }
            return error.ConnectionFailed;
        }

        pub fn connect(self: *Redis) anyerror!void {
            if (self.use_tls) return error.TlsNotSupported;
            if (self.socket != null) return;

            const ip_addr = try resolveIpv4(self.allocator, self.host);

            // Create socket (cross-platform)
            const sock_fd = if (comptime native_os == .windows) blk: {
                const ws = std.os.windows.ws2_32;
                // Initialize Winsock
                var wsa_data: winsock.WSADATA = undefined;
                if (winsock.WSAStartup(0x0202, &wsa_data) != 0) return error.ConnectionFailed;
                const s = winsock.socket(ws.AF.INET, ws.SOCK.STREAM, 0);
                if (s == winsock.INVALID_SOCKET) return error.ConnectionFailed;
                break :blk s;
            } else if (comptime native_os == .linux) blk: {
                const linux = std.os.linux;
                const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
                const signed_rc = @as(isize, @bitCast(rc));
                if (signed_rc < 0) return error.ConnectionFailed;
                break :blk @as(i32, @intCast(signed_rc));
            } else blk: {
                const fd = c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
                if (fd == -1) return error.ConnectionFailed;
                break :blk fd;
            };
            self.socket = sock_fd;

            // Connect (cross-platform)
            if (comptime native_os == .windows) {
                const ws = std.os.windows.ws2_32;
                var addr: ws.sockaddr.in = .{
                    .family = ws.AF.INET,
                    .port = std.mem.nativeToBig(u16, self.port),
                    .addr = ip_addr,
                };
                if (winsock.connect(self.socket.?, @ptrCast(&addr), @sizeOf(ws.sockaddr.in)) != 0) {
                    self.disconnect();
                    return error.ConnectionFailed;
                }
            } else if (comptime native_os == .linux) {
                const linux = std.os.linux;
                var addr: posix.sockaddr.in = .{
                    .family = posix.AF.INET,
                    .port = std.mem.nativeToBig(u16, self.port),
                    .addr = ip_addr,
                };
                const rc = linux.connect(self.socket.?, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));
                const signed_rc = @as(isize, @bitCast(rc));
                if (signed_rc < 0) {
                    self.disconnect();
                    return error.ConnectionFailed;
                }
            } else {
                var addr: posix.sockaddr.in = .{
                    .family = posix.AF.INET,
                    .port = std.mem.nativeToBig(u16, self.port),
                    .addr = ip_addr,
                };
                if (c.connect(self.socket.?, @ptrCast(&addr), @sizeOf(posix.sockaddr.in)) == -1) {
                    self.disconnect();
                    return error.ConnectionFailed;
                }
            }

            // Authenticate when credentials were supplied in the Redis URL.
            if (self.password) |pwd| {
                const auth_resp = (if (self.username) |user|
                    self.command(&[_][]const u8{ "AUTH", user, pwd })
                else
                    self.command(&[_][]const u8{ "AUTH", pwd })) catch |err| {
                    self.disconnect();
                    return err;
                };
                if (auth_resp) |r| self.allocator.free(r);
            }
        }

        pub fn disconnect(self: *Redis) void {
            if (self.socket) |s| {
                if (comptime native_os == .windows) {
                    _ = winsock.closesocket(s);
                } else {
                    _ = c.close(s);
                }
                self.socket = null;
            }
        }

        /// Cross-platform socket send — loops until all bytes are transmitted.
        fn socketSend(sock: posix.socket_t, data: []const u8) bool {
            var sent: usize = 0;
            while (sent < data.len) {
                const remaining = data[sent..];
                const n: isize = if (comptime native_os == .windows) blk: {
                    const rc = winsock.send(sock, remaining.ptr, @intCast(remaining.len), 0);
                    break :blk @as(isize, rc);
                } else if (comptime native_os == .linux) blk: {
                    const linux = std.os.linux;
                    const rc = linux.sendto(sock, remaining.ptr, remaining.len, 0, null, 0);
                    break :blk @as(isize, @bitCast(rc));
                } else blk: {
                    break :blk c.send(sock, remaining.ptr, remaining.len, 0);
                };
                if (n <= 0) return false;
                sent += @intCast(n);
            }
            return true;
        }

        /// Cross-platform socket recv
        fn socketRecv(sock: posix.socket_t, buf: []u8) i32 {
            if (comptime native_os == .windows) {
                return winsock.recv(sock, buf.ptr, @intCast(buf.len), 0);
            } else if (comptime native_os == .linux) {
                const linux = std.os.linux;
                const rc = linux.recvfrom(sock, buf.ptr, buf.len, 0, null, null);
                const signed_rc = @as(isize, @bitCast(rc));
                if (signed_rc < 0) return -1;
                return @intCast(signed_rc);
            } else {
                return @intCast(c.recv(sock, buf.ptr, buf.len, 0));
            }
        }

        const max_line_bytes: usize = 64 * 1024;
        const max_bulk_bytes: usize = 64 * 1024 * 1024;
        const max_array_elements: usize = 100_000;
        const max_resp_depth: usize = 32;

        fn buildCommand(self: *Redis, args: []const []const u8) ![]u8 {
            var cmd_buf: std.ArrayList(u8) = .empty;
            errdefer cmd_buf.deinit(self.allocator);

            var header_buf: [64]u8 = undefined;
            const arr_hdr = std.fmt.bufPrint(&header_buf, "*{d}\r\n", .{args.len}) catch return error.CommandTooLarge;
            try cmd_buf.appendSlice(self.allocator, arr_hdr);

            for (args) |arg| {
                const bulk_hdr = std.fmt.bufPrint(&header_buf, "${d}\r\n", .{arg.len}) catch return error.CommandTooLarge;
                try cmd_buf.appendSlice(self.allocator, bulk_hdr);
                try cmd_buf.appendSlice(self.allocator, arg);
                try cmd_buf.appendSlice(self.allocator, "\r\n");
            }

            return cmd_buf.toOwnedSlice(self.allocator);
        }

        pub fn command(self: *Redis, args: []const []const u8) !?[]const u8 {
            if (self.socket == null) try self.connect();
            const sock = self.socket orelse return error.ConnectionClosed;

            const cmd_bytes = try self.buildCommand(args);
            defer self.allocator.free(cmd_bytes);

            if (!socketSend(sock, cmd_bytes)) return error.ConnectionClosed;
            return self.readResponseDepth(0);
        }

        pub fn commandInt(self: *Redis, args: []const []const u8) !i64 {
            if (self.socket == null) try self.connect();
            const sock = self.socket orelse return error.ConnectionClosed;

            const cmd_bytes = try self.buildCommand(args);
            defer self.allocator.free(cmd_bytes);

            if (!socketSend(sock, cmd_bytes)) return error.ConnectionClosed;
            return self.readIntResponse();
        }

        fn readResponse(self: *Redis) !?[]const u8 {
            return self.readResponseDepth(0);
        }

        fn readResponseDepth(self: *Redis, depth: usize) anyerror!?[]const u8 {
            if (depth >= max_resp_depth) return error.ResponseDepthExceeded;
            const byte = try self.readByte();
            return switch (byte) {
                '+' => try self.readLine(),
                '-' => blk: {
                    const e = try self.readLine();
                    self.allocator.free(e);
                    break :blk null;
                },
                ':' => try self.readLine(),
                '$' => try self.readBulkString(),
                '*' => blk: {
                    const len = try self.readInteger();
                    if (len <= 0) break :blk null;
                    const count = std.math.cast(usize, len) orelse return error.ResponseTooLarge;
                    if (count > max_array_elements) return error.ResponseTooLarge;
                    const first = try self.readResponseDepth(depth + 1);
                    errdefer if (first) |f| self.allocator.free(f);
                    var i: usize = 1;
                    while (i < count) : (i += 1) {
                        if (try self.readResponseDepth(depth + 1)) |v| self.allocator.free(v);
                    }
                    break :blk first;
                },
                else => null,
            };
        }

        fn readIntResponse(self: *Redis) !i64 {
            const byte = try self.readByte();
            return switch (byte) {
                ':' => try self.readInteger(),
                '+' => blk: {
                    const l = try self.readLine();
                    defer self.allocator.free(l);
                    break :blk if (std.mem.eql(u8, l, "OK")) 1 else 0;
                },
                '-' => blk: {
                    const e = try self.readLine();
                    self.allocator.free(e);
                    break :blk 0;
                },
                '$' => blk: {
                    const s = try self.readBulkString();
                    if (s) |str| {
                        defer self.allocator.free(str);
                        break :blk std.fmt.parseInt(i64, str, 10) catch 0;
                    }
                    break :blk 0;
                },
                else => 0,
            };
        }

        fn readByte(self: *Redis) !u8 {
            if (self.read_pos >= self.read_len) try self.fillBuffer();
            const b = self.read_buffer[self.read_pos];
            self.read_pos += 1;
            return b;
        }

        fn fillBuffer(self: *Redis) !void {
            const sock = self.socket orelse return error.ConnectionClosed;
            const raw_n = socketRecv(sock, &self.read_buffer);
            if (raw_n <= 0) return error.ConnectionClosed;
            self.read_len = @intCast(raw_n);
            self.read_pos = 0;
        }

        fn readLine(self: *Redis) ![]const u8 {
            var line: std.ArrayList(u8) = .empty;
            errdefer line.deinit(self.allocator);
            while (true) {
                const b = try self.readByte();
                if (b == '\r') {
                    _ = try self.readByte();
                    break;
                }
                if (line.items.len >= max_line_bytes) return error.ResponseTooLarge;
                try line.append(self.allocator, b);
            }
            return line.toOwnedSlice(self.allocator);
        }

        fn readInteger(self: *Redis) !i64 {
            const line = try self.readLine();
            defer self.allocator.free(line);
            return std.fmt.parseInt(i64, line, 10) catch 0;
        }

        fn readBulkString(self: *Redis) !?[]const u8 {
            const len = try self.readInteger();
            if (len < 0) return null;
            const size = std.math.cast(usize, len) orelse return error.ResponseTooLarge;
            if (size > max_bulk_bytes) return error.ResponseTooLarge;
            var data = try self.allocator.alloc(u8, size);
            errdefer self.allocator.free(data);
            var read: usize = 0;
            while (read < size) {
                if (self.read_pos >= self.read_len) try self.fillBuffer();
                const avail = @min(self.read_len - self.read_pos, size - read);
                @memcpy(data[read .. read + avail], self.read_buffer[self.read_pos .. self.read_pos + avail]);
                read += avail;
                self.read_pos += avail;
            }
            _ = try self.readByte();
            _ = try self.readByte();
            return data;
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: QueueConfig) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .redis = Redis.init(allocator, config.redis_url),
            .config = config,
            .mutex = .{},
            .job_map = std.StringHashMap(*Job).init(allocator),
        };
        self.redis.connect() catch {};
        return self;
    }

    pub fn driver(self: *Self) QueueDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .push = pushFn,
                .pop = popFn,
                .size = sizeFn,
                .clear = clearFn,
                .deinitFn = deinitFn,
            },
        };
    }

    fn getQueueKey(config: QueueConfig, queue_name: []const u8) [128]u8 {
        var buf: [128]u8 = @splat(0);
        _ = std.fmt.bufPrint(buf[0 .. buf.len - 1], "queue:{s}:{s}", .{ config.default_queue, queue_name }) catch {};
        return buf;
    }

    fn getDelayedQueueKey(config: QueueConfig, queue_name: []const u8) [144]u8 {
        var buf: [144]u8 = @splat(0);
        _ = std.fmt.bufPrint(buf[0 .. buf.len - 1], "queue:{s}:{s}:delayed", .{ config.default_queue, queue_name }) catch {};
        return buf;
    }

    fn pushFn(ptr: *anyopaque, j: *Job) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        // Store job in local map for retrieval; roll back if Redis command fails.
        try self.job_map.put(j.id, j);
        errdefer _ = self.job_map.remove(j.id);

        const now = getTimestamp();
        if (j.delay_until) |until| {
            if (until > now) {
                var dkey_buf = getDelayedQueueKey(self.config, j.queue_name);
                const dkey = std.mem.sliceTo(&dkey_buf, 0);
                var ts_buf: [24]u8 = undefined;
                const ts_str = std.fmt.bufPrint(&ts_buf, "{d}", .{until}) catch "0";
                _ = try self.redis.commandInt(&[_][]const u8{ "ZADD", dkey, ts_str, j.id });
                return;
            }
        }

        // Push ready job ID to Redis sorted set (lower score = higher priority)
        var key_buf = getQueueKey(self.config, j.queue_name);
        const key = std.mem.sliceTo(&key_buf, 0);

        var score_buf: [20]u8 = undefined;
        const score_str = std.fmt.bufPrint(&score_buf, "{d}", .{j.priority}) catch "128";

        _ = try self.redis.commandInt(&[_][]const u8{ "ZADD", key, score_str, j.id });
    }

    fn promoteDueDelayedLocked(self: *Self, queue_name: []const u8) void {
        const now = getTimestamp();
        var dkey_buf = getDelayedQueueKey(self.config, queue_name);
        const dkey = std.mem.sliceTo(&dkey_buf, 0);
        var key_buf = getQueueKey(self.config, queue_name);
        const key = std.mem.sliceTo(&key_buf, 0);

        var it = self.job_map.iterator();
        while (it.next()) |entry| {
            const j = entry.value_ptr.*;
            if (!std.mem.eql(u8, j.queue_name, queue_name)) continue;
            if (j.delay_until) |until| {
                if (until <= now) {
                    const removed = self.redis.commandInt(&[_][]const u8{ "ZREM", dkey, j.id }) catch 0;
                    if (removed > 0) {
                        j.delay_until = null;
                        var score_buf: [20]u8 = undefined;
                        const score_str = std.fmt.bufPrint(&score_buf, "{d}", .{j.priority}) catch "128";
                        _ = self.redis.commandInt(&[_][]const u8{ "ZADD", key, score_str, j.id }) catch {};
                    }
                }
            }
        }
    }

    fn popFn(ptr: *anyopaque, queue_name: []const u8) ?*Job {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        self.promoteDueDelayedLocked(queue_name);

        var key_buf = getQueueKey(self.config, queue_name);
        const key = std.mem.sliceTo(&key_buf, 0);

        // ZPOPMIN gets lowest score (highest priority)
        const job_id = self.redis.command(&[_][]const u8{ "ZPOPMIN", key }) catch return null;

        if (job_id) |id| {
            defer self.allocator.free(id);
            if (self.job_map.fetchRemove(id)) |kv| {
                return kv.value;
            }
        }
        return null;
    }

    fn sizeFn(ptr: *anyopaque, queue_name: []const u8) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        var key_buf = getQueueKey(self.config, queue_name);
        const key = std.mem.sliceTo(&key_buf, 0);
        var dkey_buf = getDelayedQueueKey(self.config, queue_name);
        const dkey = std.mem.sliceTo(&dkey_buf, 0);

        const ready_count = self.redis.commandInt(&[_][]const u8{ "ZCARD", key }) catch 0;
        const delayed_count = self.redis.commandInt(&[_][]const u8{ "ZCARD", dkey }) catch 0;
        return @intCast(@max(0, ready_count) + @max(0, delayed_count));
    }

    fn clearFn(ptr: *anyopaque, queue_name: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        var key_buf = getQueueKey(self.config, queue_name);
        const key = std.mem.sliceTo(&key_buf, 0);
        var dkey_buf = getDelayedQueueKey(self.config, queue_name);
        const dkey = std.mem.sliceTo(&dkey_buf, 0);

        _ = self.redis.commandInt(&[_][]const u8{ "DEL", key, dkey }) catch {};

        // Only destroy & remove jobs belonging to `queue_name` (never wipe unrelated queues)
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.job_map.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.queue_name, queue_name)) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }
        for (to_remove.items) |k| {
            if (self.job_map.fetchRemove(k)) |kv| {
                kv.value.deinit();
            }
        }
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        var it = self.job_map.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.job_map.deinit();
        self.redis.disconnect();
        self.allocator.destroy(self);
    }
};

/// Database queue driver - uses SQLite for persistent job storage
pub const DatabaseQueueDriver = struct {
    allocator: std.mem.Allocator,
    config: QueueConfig,
    mutex: Mutex,
    db_path: []const u8,
    job_map: std.StringHashMap(*Job),
    // Simple file-based storage (SQLite-like persistence)
    storage: Storage,

    const Self = @This();

    // Simple key-value storage using filesystem
    const Storage = struct {
        allocator: std.mem.Allocator,
        path: []const u8,

        pub fn init(allocator: std.mem.Allocator, path: []const u8) Storage {
            return .{ .allocator = allocator, .path = path };
        }

        const max_queue_file_bytes: usize = 64 * 1024 * 1024;

        fn isSafeQueueName(queue_name: []const u8) bool {
            if (queue_name.len == 0) return false;
            if (std.mem.eql(u8, queue_name, ".") or std.mem.eql(u8, queue_name, "..")) return false;
            for (queue_name) |ch| {
                if (ch == '/' or ch == '\\' or ch == 0) return false;
            }
            return true;
        }

        fn getFilePath(self: *Storage, queue_name: []const u8, buf: *[512]u8) ![]const u8 {
            if (!isSafeQueueName(queue_name)) return error.InvalidQueueName;
            return std.fmt.bufPrint(buf, "{s}/queue_{s}.dat", .{ self.path, queue_name }) catch return error.PathTooLong;
        }

        pub fn ensureDir(self: *Storage) void {
            var threaded = Io.Threaded.init(self.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            Io.Dir.cwd().createDirPath(io, self.path) catch {};
        }

        pub fn push(self: *Storage, queue_name: []const u8, job_id: []const u8, priority: u8, delay_until: ?i64) !void {
            self.ensureDir();

            var path_buf: [512]u8 = undefined;
            const file_path = try self.getFilePath(queue_name, &path_buf);

            var threaded = Io.Threaded.init(self.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();

            const cwd = Io.Dir.cwd();
            const file = cwd.openFile(io, file_path, .{ .mode = .read_write }) catch |err| blk: {
                if (err == error.FileNotFound) {
                    break :blk try cwd.createFile(io, file_path, .{ .read = true });
                }
                return err;
            };
            defer file.close(io);

            // Append job entry: priority:delay_until:job_id\n
            const file_len = try file.length(io);
            const delay_ts: i64 = delay_until orelse 0;
            const entry = try std.fmt.allocPrint(self.allocator, "{d}:{d}:{s}\n", .{ priority, delay_ts, job_id });
            defer self.allocator.free(entry);
            try file.writePositionalAll(io, entry, file_len);
        }

        pub fn pop(self: *Storage, queue_name: []const u8) !?[]const u8 {
            var path_buf: [512]u8 = undefined;
            const file_path = try self.getFilePath(queue_name, &path_buf);

            var threaded = Io.Threaded.init(self.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();

            const file = Io.Dir.cwd().openFile(io, file_path, .{ .mode = .read_write }) catch return null;
            defer file.close(io);

            const file_len_u64 = file.length(io) catch return null;
            if (file_len_u64 == 0) return null;
            const file_len = std.math.cast(usize, file_len_u64) orelse return error.QueueFileTooLarge;
            if (file_len > max_queue_file_bytes) return error.QueueFileTooLarge;

            const content_buf = try self.allocator.alloc(u8, file_len);
            defer self.allocator.free(content_buf);
            const content_len = file.readPositionalAll(io, content_buf, 0) catch return null;
            const content = content_buf[0..content_len];

            if (content.len == 0) return null;

            // Find lowest priority among ready jobs (`delay_until <= now`); use u16 sentinel so priority 255 works
            const now = getTimestamp();
            var lines = std.mem.splitScalar(u8, content, '\n');
            var best_line_idx: ?usize = null;
            var best_priority: u16 = 256;
            var best_job_id: ?[]const u8 = null;
            var line_idx: usize = 0;

            while (lines.next()) |line| : (line_idx += 1) {
                if (line.len == 0) continue;
                const first_colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const priority = std.fmt.parseInt(u8, line[0..first_colon], 10) catch continue;
                const rest = line[first_colon + 1 ..];
                const job_id = if (std.mem.indexOfScalar(u8, rest, ':')) |second_colon| blk: {
                    const delay_ts = std.fmt.parseInt(i64, rest[0..second_colon], 10) catch 0;
                    if (delay_ts > 0 and delay_ts > now) continue;
                    break :blk rest[second_colon + 1 ..];
                } else rest;

                if (@as(u16, priority) < best_priority) {
                    best_priority = priority;
                    best_line_idx = line_idx;
                    best_job_id = job_id;
                }
            }

            if (best_job_id == null) return null;

            // Rewrite file without the popped entry
            var new_content: std.ArrayList(u8) = .empty;
            defer new_content.deinit(self.allocator);
            var new_lines = std.mem.splitScalar(u8, content, '\n');
            var cur_idx: usize = 0;
            while (new_lines.next()) |line| : (cur_idx += 1) {
                if (line.len == 0) continue;
                if (best_line_idx != null and cur_idx == best_line_idx.?) continue;

                try new_content.appendSlice(self.allocator, line);
                try new_content.append(self.allocator, '\n');
            }

            // Rewrite atomically via sibling temp file + rename so crashes never corrupt queue state
            var tmp_path_buf: [560]u8 = undefined;
            const tmp_path = std.fmt.bufPrint(&tmp_path_buf, "{s}.tmp", .{file_path}) catch return error.PathTooLong;
            {
                const tmp_file = try Io.Dir.cwd().createFile(io, tmp_path, .{ .truncate = true });
                errdefer Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
                defer tmp_file.close(io);
                try tmp_file.writeStreamingAll(io, new_content.items);
            }
            Io.Dir.rename(Io.Dir.cwd(), tmp_path, Io.Dir.cwd(), file_path, io) catch |err| {
                Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
                return err;
            };

            // Return owned copy
            return try self.allocator.dupe(u8, best_job_id.?);
        }

        pub fn size(self: *Storage, queue_name: []const u8) usize {
            var path_buf: [512]u8 = undefined;
            const file_path = self.getFilePath(queue_name, &path_buf) catch return 0;

            var threaded = Io.Threaded.init(self.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();

            const file = Io.Dir.cwd().openFile(io, file_path, .{}) catch return 0;
            defer file.close(io);

            const file_len_u64 = file.length(io) catch return 0;
            if (file_len_u64 == 0) return 0;
            const file_len = std.math.cast(usize, file_len_u64) orelse return 0;
            if (file_len > max_queue_file_bytes) return 0;

            const content_buf = self.allocator.alloc(u8, file_len) catch return 0;
            defer self.allocator.free(content_buf);
            const content_len = file.readPositionalAll(io, content_buf, 0) catch return 0;
            const content = content_buf[0..content_len];

            var count: usize = 0;
            var lines = std.mem.splitScalar(u8, content, '\n');
            while (lines.next()) |line| {
                if (line.len > 0) count += 1;
            }
            return count;
        }

        pub fn clear(self: *Storage, queue_name: []const u8) void {
            var path_buf: [512]u8 = undefined;
            const file_path = self.getFilePath(queue_name, &path_buf) catch return;
            var threaded = Io.Threaded.init(self.allocator, .{});
            defer threaded.deinit();
            const io = threaded.io();
            Io.Dir.cwd().deleteFile(io, file_path) catch {};
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: QueueConfig) !*Self {
        const self = try allocator.create(Self);
        const db_path = config.database_path orelse "/tmp/queue_db";

        self.* = .{
            .allocator = allocator,
            .config = config,
            .mutex = .{},
            .db_path = db_path,
            .job_map = std.StringHashMap(*Job).init(allocator),
            .storage = Storage.init(allocator, db_path),
        };

        self.storage.ensureDir();
        return self;
    }

    pub fn driver(self: *Self) QueueDriver {
        return .{
            .ptr = self,
            .vtable = &.{
                .push = pushFn,
                .pop = popFn,
                .size = sizeFn,
                .clear = clearFn,
                .deinitFn = deinitFn,
            },
        };
    }

    fn pushFn(ptr: *anyopaque, j: *Job) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        // Store job in local map; roll back if persistence fails so no dangling `*Job` remains.
        try self.job_map.put(j.id, j);
        errdefer _ = self.job_map.remove(j.id);

        // Persist to storage including delay_until timestamp
        try self.storage.push(j.queue_name, j.id, j.priority, j.delay_until);
    }

    fn popFn(ptr: *anyopaque, queue_name: []const u8) ?*Job {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        const job_id = self.storage.pop(queue_name) catch return null;
        if (job_id) |id| {
            defer self.allocator.free(id);
            if (self.job_map.fetchRemove(id)) |kv| {
                return kv.value;
            }
        }
        return null;
    }

    fn sizeFn(ptr: *anyopaque, queue_name: []const u8) usize {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.storage.size(queue_name);
    }

    fn clearFn(ptr: *anyopaque, queue_name: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        self.storage.clear(queue_name);

        // Only destroy & remove jobs belonging to `queue_name` (never wipe unrelated queues)
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.job_map.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.queue_name, queue_name)) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }
        for (to_remove.items) |key| {
            if (self.job_map.fetchRemove(key)) |kv| {
                kv.value.deinit();
            }
        }
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        var it = self.job_map.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.job_map.deinit();
        self.allocator.destroy(self);
    }
};

/// Queue manager
pub const Queue = struct {
    config: QueueConfig,
    driver: QueueDriver,
    failed_jobs: std.ArrayList(*Job),
    unique_keys: std.StringHashMap(void),
    allocator: std.mem.Allocator,
    mutex: Mutex,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: QueueConfig) !Self {
        const queue_driver = switch (config.connection) {
            .redis => blk: {
                const redis_driver = try RedisQueueDriver.init(allocator, config);
                break :blk redis_driver.driver();
            },
            .database => blk: {
                const db_driver = try DatabaseQueueDriver.init(allocator, config);
                break :blk db_driver.driver();
            },
            else => blk: {
                const mem_driver = try MemoryQueueDriver.init(allocator);
                break :blk mem_driver.driver();
            },
        };

        return .{
            .config = config,
            .driver = queue_driver,
            .failed_jobs = .empty,
            .unique_keys = std.StringHashMap(void).init(allocator),
            .allocator = allocator,
            .mutex = .{},
        };
    }

    fn freeUniqueKeys(self: *Self) void {
        var it = self.unique_keys.keyIterator();
        while (it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.unique_keys.clearRetainingCapacity();
    }

    fn removeUniqueKey(self: *Self, key: []const u8) void {
        if (self.unique_keys.fetchRemove(key)) |kv| {
            self.allocator.free(kv.key);
        }
    }

    pub fn deinit(self: *Self) void {
        for (self.failed_jobs.items) |j| {
            j.deinit();
        }
        self.failed_jobs.deinit(self.allocator);
        self.freeUniqueKeys();
        self.unique_keys.deinit();
        self.driver.deinitDriver();
    }

    pub fn job(self: *Self, name: []const u8, payload: []const u8) !JobBuilder {
        return JobBuilder.init(self, name, payload);
    }

    pub fn addJob(self: *Self, new_job: *Job) !*Job {
        var added_unique: ?[]const u8 = null;
        if (new_job.unique_key) |key| {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.unique_keys.contains(key)) {
                new_job.deinit();
                return error.DuplicateJob;
            }
            const owned_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_key);
            try self.unique_keys.put(owned_key, {});
            added_unique = owned_key;
        }
        errdefer if (added_unique) |k| {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.removeUniqueKey(k);
        };

        try self.driver.push(new_job);
        return new_job;
    }

    pub fn dispatch(self: *Self, queue_name: []const u8, payload: []const u8) !*Job {
        const new_job = try Job.create(self.allocator, "default", queue_name, payload);
        return try self.addJob(new_job);
    }

    pub fn dispatchSync(self: *Self, queue_name: []const u8, payload: []const u8, handler: *const fn (*Job) anyerror!void) !void {
        const new_job = try Job.create(self.allocator, "sync", queue_name, payload);
        defer new_job.deinit();

        new_job.markAsProcessing();
        handler(new_job) catch |err| {
            new_job.markAsFailed(err);
            return err;
        };
        new_job.markAsCompleted();
    }

    pub fn dispatchAfter(self: *Self, delay_seconds: i64, queue_name: []const u8, payload: []const u8) !*Job {
        const new_job = try Job.create(self.allocator, "delayed", queue_name, payload);
        _ = new_job.delay(delay_seconds);
        return try self.addJob(new_job);
    }

    pub fn getNextJob(self: *Self) ?*Job {
        return self.driver.pop(self.config.default_queue);
    }

    pub fn getNextJobFrom(self: *Self, queue_name: []const u8) ?*Job {
        return self.driver.pop(queue_name);
    }

    pub fn processJob(self: *Self, process_job: *Job, handler: *const fn (*Job) anyerror!void) !void {
        process_job.markAsProcessing();

        handler(process_job) catch |err| {
            process_job.incrementAttempts();

            if (process_job.canRetry()) {
                const delay_ms = process_job.getRetryDelay();
                process_job.delay_until = getTimestamp() +| @as(i64, @intCast(delay_ms / 1000));
                self.driver.push(process_job) catch |push_err| {
                    // Retry re-push failed: move job to failed_jobs and release unique_key
                    // so neither `*Job` nor `unique_key` is leaked.
                    process_job.markAsFailed(push_err);
                    self.mutex.lock();
                    defer self.mutex.unlock();
                    if (process_job.unique_key) |key| {
                        self.removeUniqueKey(key);
                    }
                    self.failed_jobs.append(self.allocator, process_job) catch {
                        process_job.deinit();
                    };
                    return push_err;
                };
            } else {
                process_job.markAsFailed(err);
                self.mutex.lock();
                defer self.mutex.unlock();
                if (process_job.unique_key) |key| {
                    self.removeUniqueKey(key);
                }
                self.failed_jobs.append(self.allocator, process_job) catch |append_err| {
                    process_job.deinit();
                    return append_err;
                };
            }

            return err;
        };

        process_job.markAsCompleted();
        if (process_job.unique_key) |key| {
            self.mutex.lock();
            defer self.mutex.unlock();
            self.removeUniqueKey(key);
        }
    }

    pub fn pendingCount(self: *Self) usize {
        return self.driver.size(self.config.default_queue);
    }

    pub fn pendingCountIn(self: *Self, queue_name: []const u8) usize {
        return self.driver.size(queue_name);
    }

    pub fn failedCount(self: *Self) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.failed_jobs.items.len;
    }

    /// Returns a caller-owned snapshot of failed job pointers (free with `allocator.free`).
    pub fn getFailedJobs(self: *Self, allocator: std.mem.Allocator) ![]*Job {
        self.mutex.lock();
        defer self.mutex.unlock();
        return try allocator.dupe(*Job, self.failed_jobs.items);
    }

    pub fn clearFailed(self: *Self) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.failed_jobs.items) |j| {
            j.deinit();
        }
        self.failed_jobs.clearRetainingCapacity();
    }

    fn registerUniqueKeyLocked(self: *Self, key: []const u8) !void {
        if (self.unique_keys.contains(key)) return error.DuplicateJob;
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.unique_keys.put(owned, {});
    }

    pub fn retryFailed(self: *Self) !void {
        while (true) {
            // Detach job and re-register unique_key under self.mutex, then unlock BEFORE calling driver.push.
            const next_job: ?*Job = blk: {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (self.failed_jobs.items.len == 0) break :blk null;
                const j = self.failed_jobs.items[0];
                if (j.unique_key) |key| {
                    try self.registerUniqueKeyLocked(key);
                }
                _ = self.failed_jobs.orderedRemove(0);
                break :blk j;
            };
            const j = next_job orelse break;

            j.status = .pending;
            j.attempts = 0;
            if (j.error_message) |msg| {
                j.allocator.free(msg);
                j.error_message = null;
            }
            j.delay_until = null;

            self.driver.push(j) catch |err| {
                self.mutex.lock();
                defer self.mutex.unlock();
                if (j.unique_key) |key| self.removeUniqueKey(key);
                j.status = .failed;
                self.failed_jobs.insert(self.allocator, 0, j) catch {
                    j.deinit();
                };
                return err;
            };
        }
    }

    pub fn retryFailedById(self: *Self, id: []const u8) !bool {
        const found_job: ?*Job = blk: {
            self.mutex.lock();
            defer self.mutex.unlock();
            for (self.failed_jobs.items, 0..) |j, i| {
                if (std.mem.eql(u8, j.id, id)) {
                    if (j.unique_key) |key| {
                        try self.registerUniqueKeyLocked(key);
                    }
                    _ = self.failed_jobs.swapRemove(i);
                    break :blk j;
                }
            }
            break :blk null;
        };
        const j = found_job orelse return false;

        j.status = .pending;
        j.attempts = 0;
        if (j.error_message) |msg| {
            j.allocator.free(msg);
            j.error_message = null;
        }
        j.delay_until = null;

        self.driver.push(j) catch |err| {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (j.unique_key) |key| self.removeUniqueKey(key);
            j.status = .failed;
            self.failed_jobs.append(self.allocator, j) catch {
                j.deinit();
            };
            return err;
        };
        return true;
    }

    pub fn flush(self: *Self) void {
        self.driver.clear(self.config.default_queue);
        self.clearFailed();
        self.mutex.lock();
        defer self.mutex.unlock();
        self.freeUniqueKeys();
    }
};

/// Job chain for running jobs in sequence
pub const JobChain = struct {
    jobs: std.ArrayList(*Job),
    allocator: std.mem.Allocator,
    current_index: usize,
    on_chain_complete: ?*const fn (*JobChain) void,
    on_chain_failure: ?*const fn (*JobChain, *Job, anyerror) void,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .jobs = .empty,
            .allocator = allocator,
            .current_index = 0,
            .on_chain_complete = null,
            .on_chain_failure = null,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.jobs.items) |j| {
            j.deinit();
        }
        self.jobs.deinit(self.allocator);
    }

    pub fn add(self: *Self, j: *Job) !*Self {
        try self.jobs.append(self.allocator, j);
        return self;
    }

    pub fn onComplete(self: *Self, callback: *const fn (*JobChain) void) *Self {
        self.on_chain_complete = callback;
        return self;
    }

    pub fn onFailure(self: *Self, callback: *const fn (*JobChain, *Job, anyerror) void) *Self {
        self.on_chain_failure = callback;
        return self;
    }

    pub fn execute(self: *Self, handler: *const fn (*Job) anyerror!void) !void {
        for (self.jobs.items) |j| {
            j.markAsProcessing();
            handler(j) catch |err| {
                j.markAsFailed(err);
                if (self.on_chain_failure) |callback| {
                    callback(self, j, err);
                }
                return err;
            };
            j.markAsCompleted();
            self.current_index += 1;
        }

        if (self.on_chain_complete) |callback| {
            callback(self);
        }
    }
};

/// Queue worker
pub const Worker = struct {
    queue_ref: *Queue,
    /// `null` means "watch the queue's configured default". Keeping that state
    /// explicit avoids borrowing a temporary one-element array in `init`;
    /// `watchQueues` still permits callers to provide zero or multiple queues.
    queue_names: ?[]const []const u8 = null,
    running: std.atomic.Value(bool),
    allocator: std.mem.Allocator,
    sleep_ms: u64,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, q: *Queue) Self {
        return .{
            .queue_ref = q,
            .running = std.atomic.Value(bool).init(false),
            .allocator = allocator,
            .sleep_ms = q.config.poll_interval_ms,
        };
    }

    pub fn watchQueues(self: *Self, queues: []const []const u8) *Self {
        self.queue_names = queues;
        return self;
    }

    pub fn pollEvery(self: *Self, ms: u64) *Self {
        self.sleep_ms = ms;
        return self;
    }

    fn queueCount(self: *const Self) usize {
        return if (self.queue_names) |queue_names| queue_names.len else 1;
    }

    fn queueNameAt(self: *const Self, index: usize) []const u8 {
        return if (self.queue_names) |queue_names| queue_names[index] else self.queue_ref.config.default_queue;
    }

    pub fn work(self: *Self, handler: *const fn (*Job) anyerror!void) !void {
        self.running.store(true, .release);

        while (self.running.load(.acquire)) {
            var found_job = false;

            for (0..self.queueCount()) |queue_index| {
                const queue_name = self.queueNameAt(queue_index);
                if (self.queue_ref.getNextJobFrom(queue_name)) |j| {
                    found_job = true;
                    self.queue_ref.processJob(j, handler) catch {};
                    // Free completed jobs (failed jobs are managed by the queue)
                    if (j.status == .completed) {
                        j.deinit();
                    }
                }
            }

            if (!found_job) {
                std.time.sleep(self.sleep_ms * std.time.ns_per_ms);
            }
        }
    }

    pub fn workOnce(self: *Self, handler: *const fn (*Job) anyerror!void, max_jobs: usize) !usize {
        var processed: usize = 0;

        while (processed < max_jobs) {
            var found_job = false;

            for (0..self.queueCount()) |queue_index| {
                const queue_name = self.queueNameAt(queue_index);
                if (self.queue_ref.getNextJobFrom(queue_name)) |j| {
                    found_job = true;
                    self.queue_ref.processJob(j, handler) catch {};
                    // Free completed jobs (failed jobs are managed by the queue)
                    if (j.status == .completed) {
                        j.deinit();
                    }
                    processed += 1;
                    break;
                }
            }

            if (!found_job) break;
        }

        return processed;
    }

    pub fn stop(self: *Self) void {
        self.running.store(false, .release);
    }
};

/// Batch of jobs for batch operations
pub const Batch = struct {
    id: []const u8,
    jobs: std.ArrayList(*Job),
    allocator: std.mem.Allocator,
    on_complete: ?*const fn (*Batch) void,
    on_failure: ?*const fn (*Batch) void,

    const Self = @This();

    pub fn create(allocator: std.mem.Allocator, id: []const u8) !*Self {
        const batch = try allocator.create(Self);
        batch.* = .{
            .id = try allocator.dupe(u8, id),
            .jobs = .empty,
            .allocator = allocator,
            .on_complete = null,
            .on_failure = null,
        };
        return batch;
    }

    pub fn deinit(self: *Self) void {
        for (self.jobs.items) |j| {
            j.deinit();
        }
        self.jobs.deinit(self.allocator);
        self.allocator.free(self.id);
        self.allocator.destroy(self);
    }

    pub fn add(self: *Self, j: *Job) !*Self {
        try self.jobs.append(self.allocator, j);
        return self;
    }

    pub fn onComplete(self: *Self, callback: *const fn (*Batch) void) *Self {
        self.on_complete = callback;
        return self;
    }

    pub fn onFailure(self: *Self, callback: *const fn (*Batch) void) *Self {
        self.on_failure = callback;
        return self;
    }

    pub fn dispatch(self: *Self, q: *Queue) !void {
        // Transfer ownership per job immediately upon push success so a partial failure
        // on job k > 0 never leaves jobs 0..k-1 double-owned (preventing deterministic double-free).
        while (self.jobs.items.len > 0) {
            const j = self.jobs.items[0];
            try q.driver.push(j);
            _ = self.jobs.orderedRemove(0);
        }
    }

    pub fn isComplete(self: *Self) bool {
        for (self.jobs.items) |j| {
            if (j.status != .completed) {
                return false;
            }
        }
        return true;
    }

    pub fn hasFailures(self: *Self) bool {
        for (self.jobs.items) |j| {
            if (j.status == .failed) {
                return true;
            }
        }
        return false;
    }

    pub fn completedCount(self: *Self) usize {
        var count: usize = 0;
        for (self.jobs.items) |j| {
            if (j.status == .completed) {
                count += 1;
            }
        }
        return count;
    }

    pub fn failedCountBatch(self: *Self) usize {
        var count: usize = 0;
        for (self.jobs.items) |j| {
            if (j.status == .failed) {
                count += 1;
            }
        }
        return count;
    }
};

// Tests
test "job creation with fluent api" {
    const allocator = std.testing.allocator;
    const j = try Job.create(allocator, "SendEmail", "emails", "{\"to\": \"test@example.com\"}");
    defer j.deinit();

    _ = j.tries(5).timeout(30000).delay(60).highPriority();

    try std.testing.expectEqual(@as(u32, 5), j.max_attempts);
    try std.testing.expectEqual(@as(u64, 30000), j.timeout_ms);
    try std.testing.expectEqual(@as(u8, 32), j.priority);
    try std.testing.expect(j.delay_until != null);
}

test "backoff strategy calculations" {
    const fixed = BackoffConfig.fixed(1000);
    try std.testing.expectEqual(@as(u64, 1000), fixed.calculateDelay(0));
    try std.testing.expectEqual(@as(u64, 1000), fixed.calculateDelay(5));

    const expo = BackoffConfig.exponential(1000, 2.0);
    try std.testing.expectEqual(@as(u64, 1000), expo.calculateDelay(0));
    try std.testing.expectEqual(@as(u64, 2000), expo.calculateDelay(1));
    try std.testing.expectEqual(@as(u64, 4000), expo.calculateDelay(2));

    const custom_delays = [_]u64{ 1000, 5000, 10000 };
    const custom = BackoffConfig.custom(&custom_delays);
    try std.testing.expectEqual(@as(u64, 1000), custom.calculateDelay(0));
    try std.testing.expectEqual(@as(u64, 5000), custom.calculateDelay(1));
    try std.testing.expectEqual(@as(u64, 10000), custom.calculateDelay(2));
    try std.testing.expectEqual(@as(u64, 10000), custom.calculateDelay(5));
}

test "queue with job builder" {
    const allocator = std.testing.allocator;
    var q = try Queue.init(allocator, QueueConfig.default());
    defer q.deinit();

    var builder = try q.job("ProcessPayment", "{\"amount\": 100}");
    _ = builder.tries(3).timeout(5000).highPriority();
    const created_job = try builder.dispatch();

    try std.testing.expectEqualStrings("ProcessPayment", created_job.name);
    try std.testing.expectEqual(@as(u32, 3), created_job.max_attempts);
    try std.testing.expectEqual(@as(usize, 1), q.pendingCount());
}

test "unique job prevention" {
    const allocator = std.testing.allocator;
    var q = try Queue.init(allocator, QueueConfig.default());
    defer q.deinit();

    var builder1 = try q.job("SendEmail", "{}");
    _ = try builder1.unique("email_user_123");
    _ = try builder1.dispatch();

    var builder2 = try q.job("SendEmail", "{}");
    _ = try builder2.unique("email_user_123");

    const result = builder2.dispatch();
    try std.testing.expectError(error.DuplicateJob, result);
}

test "worker processes jobs" {
    const allocator = std.testing.allocator;
    var q = try Queue.init(allocator, QueueConfig.default());
    defer q.deinit();

    _ = try q.dispatch("default", "job1");
    _ = try q.dispatch("default", "job2");

    var worker = Worker.init(allocator, &q);

    const Handler = struct {
        fn handle(_: *Job) anyerror!void {}
    };

    const processed = try worker.workOnce(Handler.handle, 10);
    try std.testing.expectEqual(@as(usize, 2), processed);
}
