const std = @import("std");
const builtin = @import("builtin");
const threading = @import("threading");
const StaticMutex = threading.StaticMutex;

/// Cron-like expression for scheduling
pub const CronExpr = struct {
    minute: FieldSpec = .{ .any = {} },
    hour: FieldSpec = .{ .any = {} },
    day_of_month: FieldSpec = .{ .any = {} },
    month: FieldSpec = .{ .any = {} },
    day_of_week: FieldSpec = .{ .any = {} },

    pub const FieldSpec = union(enum) {
        any: void,
        value: u8,
        range: struct { start: u8, end: u8 },
        step: struct { base: u8, end: ?u8 = null, step: u8 },
        list: []const u8,
    };

    /// Parse a cron expression string
    /// Format: "minute hour day-of-month month day-of-week"
    /// Supports: * (any), specific values, ranges (1-5), steps (*/5)
    pub fn parse(expr: []const u8) !CronExpr {
        var result = CronExpr{};
        var field_idx: usize = 0;
        var iter = std.mem.splitScalar(u8, expr, ' ');

        while (iter.next()) |field| {
            if (field.len == 0) continue;
            const spec = try parseField(field);

            switch (field_idx) {
                0 => result.minute = spec,
                1 => result.hour = spec,
                2 => result.day_of_month = spec,
                3 => result.month = spec,
                4 => result.day_of_week = spec,
                else => return error.TooManyFields,
            }
            field_idx += 1;
        }

        if (field_idx < 5) return error.NotEnoughFields;
        return result;
    }

    fn parseField(field: []const u8) !FieldSpec {
        if (std.mem.eql(u8, field, "*")) {
            return .{ .any = {} };
        }

        // Check for step (*/5 or 0-59/5)
        if (std.mem.indexOfScalar(u8, field, '/')) |slash_pos| {
            const base_part = field[0..slash_pos];
            const step_part = field[slash_pos + 1 ..];
            const step_val = try std.fmt.parseInt(u8, step_part, 10);
            if (step_val == 0) return error.InvalidCronExpression;

            if (std.mem.eql(u8, base_part, "*")) {
                return .{ .step = .{ .base = 0, .end = null, .step = step_val } };
            } else if (std.mem.indexOfScalar(u8, base_part, '-')) |dash_pos| {
                const start = try std.fmt.parseInt(u8, base_part[0..dash_pos], 10);
                const end = try std.fmt.parseInt(u8, base_part[dash_pos + 1 ..], 10);
                return .{ .step = .{ .base = start, .end = end, .step = step_val } };
            } else {
                const base = try std.fmt.parseInt(u8, base_part, 10);
                return .{ .step = .{ .base = base, .end = null, .step = step_val } };
            }
        }

        // Check for range (1-5)
        if (std.mem.indexOfScalar(u8, field, '-')) |dash_pos| {
            const start = try std.fmt.parseInt(u8, field[0..dash_pos], 10);
            const end = try std.fmt.parseInt(u8, field[dash_pos + 1 ..], 10);
            return .{ .range = .{ .start = start, .end = end } };
        }

        // Single value
        const val = try std.fmt.parseInt(u8, field, 10);
        return .{ .value = val };
    }

    /// Check if a given time matches this cron expression
    pub fn matches(self: CronExpr, time: DateTime) bool {
        return matchesField(self.minute, time.minute) and
            matchesField(self.hour, time.hour) and
            matchesField(self.day_of_month, time.day) and
            matchesField(self.month, time.month) and
            matchesField(self.day_of_week, time.weekday);
    }

    fn matchesField(spec: FieldSpec, value: u8) bool {
        return switch (spec) {
            .any => true,
            .value => |v| v == value,
            .range => |r| value >= r.start and value <= r.end,
            .step => |s| (value >= s.base) and
                (s.end == null or value <= s.end.?) and
                (@mod(value - s.base, s.step) == 0),
            .list => |l| std.mem.indexOfScalar(u8, l, value) != null,
        };
    }

    // Preset schedules
    pub fn everyMinute() CronExpr {
        return .{};
    }

    pub fn hourly() CronExpr {
        return .{ .minute = .{ .value = 0 } };
    }

    pub fn daily(hour: u8, minute: u8) CronExpr {
        return .{
            .minute = .{ .value = minute },
            .hour = .{ .value = hour },
        };
    }

    pub fn weekly(day: u8, hour: u8, minute: u8) CronExpr {
        return .{
            .minute = .{ .value = minute },
            .hour = .{ .value = hour },
            .day_of_week = .{ .value = day },
        };
    }

    pub fn monthly(day: u8, hour: u8, minute: u8) CronExpr {
        return .{
            .minute = .{ .value = minute },
            .hour = .{ .value = hour },
            .day_of_month = .{ .value = day },
        };
    }
};

/// Simple DateTime representation
pub const DateTime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    weekday: u8, // 0 = Sunday, 6 = Saturday

    pub fn now() DateTime {
        return fromTimestamp(getTimestamp());
    }

    pub fn fromTimestamp(timestamp: i64) DateTime {
        // Howard Hinnant's O(1) civil_from_days: exact for all Gregorian dates (including pre-1970).
        const second: u8 = @intCast(@mod(timestamp, 60));
        const total_minutes = @divFloor(timestamp, 60);
        const minute: u8 = @intCast(@mod(total_minutes, 60));
        const total_hours = @divFloor(total_minutes, 60);
        const hour: u8 = @intCast(@mod(total_hours, 24));
        const z: i64 = @divFloor(total_hours, 24) + 719468;

        const weekday: u8 = @intCast(@mod(@divFloor(total_hours, 24) + 4, 7));

        const era: i64 = @divFloor(z, 146097);
        const doe: u64 = @intCast(z - era * 146097); // [0, 146096]
        const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
        const y_raw: i64 = @as(i64, @intCast(yoe)) + era * 400;
        const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
        const mp: u64 = (5 * doy + 2) / 153; // [0, 11]
        const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1); // [1, 31]
        const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9); // [1, 12]
        const year_i64: i64 = y_raw + @as(i64, if (m <= 2) 1 else 0);
        const year: u16 = if (year_i64 < 0) 0 else @intCast(@min(year_i64, std.math.maxInt(u16)));

        return .{
            .year = year,
            .month = m,
            .day = d,
            .hour = hour,
            .minute = minute,
            .second = second,
            .weekday = weekday,
        };
    }

    pub fn toTimestamp(self: DateTime) i64 {
        // Howard Hinnant's O(1) days_from_civil: handles pre-1970 and guards out-of-range fields.
        const m_clamped: i64 = std.math.clamp(@as(i64, self.month), 1, 12);
        const d_clamped: i64 = std.math.clamp(@as(i64, self.day), 1, 31);
        const y: i64 = @as(i64, self.year) - @as(i64, if (m_clamped <= 2) 1 else 0);
        const era: i64 = @divFloor(y, 400);
        const yoe: u64 = @intCast(y - era * 400); // [0, 399]
        const mp: u64 = @intCast(if (m_clamped > 2) m_clamped - 3 else m_clamped + 9); // [0, 11]
        const doy: u64 = (153 * mp + 2) / 5 + @as(u64, @intCast(d_clamped)) - 1; // [0, 365]
        const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy; // [0, 146096]
        const days: i64 = era * 146097 + @as(i64, @intCast(doe)) - 719468;

        return days * 86400 + @as(i64, self.hour) * 3600 + @as(i64, self.minute) * 60 + self.second;
    }

    fn isLeapYear(year: u16) bool {
        return (@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0;
    }
};

/// Get current timestamp
fn getTimestamp() i64 {
    if (comptime builtin.os.tag == .windows) {
        const ticks = std.os.windows.ntdll.RtlGetSystemTimePrecise();
        return @divFloor(ticks, 10_000_000) - 11_644_473_600;
    } else if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.REALTIME, &ts);
        return @intCast(ts.sec);
    } else {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        return @intCast(ts.sec);
    }
}

/// Scheduled task definition
pub const Task = struct {
    name: []const u8,
    schedule: CronExpr,
    callback: *const fn (*TaskContext) void,
    timezone_offset: i16 = 0, // Offset from UTC in minutes
    enabled: bool = true,
    last_run: ?i64 = null,
    next_run: ?i64 = null,
    run_count: u64 = 0,
    error_count: u64 = 0,
    max_retries: u8 = 3,
    retry_delay_seconds: u32 = 60,
};

/// Context passed to task callbacks
pub const TaskContext = struct {
    task_name: []const u8,
    scheduled_time: i64,
    actual_time: i64,
    run_count: u64,
    allocator: std.mem.Allocator,
    user_data: ?*anyopaque = null,
};

/// Task Scheduler
pub const Scheduler = struct {
    allocator: std.mem.Allocator,
    tasks: std.StringHashMap(Task),
    running: std.atomic.Value(bool),
    mutex: StaticMutex,
    check_interval_ms: u64 = 1000, // Check every second by default

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .tasks = std.StringHashMap(Task).init(allocator),
            .running = .init(false),
            .mutex = .{},
        };
    }

    pub fn deinit(self: *Self) void {
        self.stop();
        var iter = self.tasks.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.tasks.deinit();
        self.mutex.deinit();
    }

    /// Register a new scheduled task
    pub fn register(self: *Self, name: []const u8, schedule: CronExpr, callback: *const fn (*TaskContext) void) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);

        if (self.tasks.fetchRemove(name)) |old| {
            self.allocator.free(old.key);
        }

        try self.tasks.put(key, Task{
            .name = key,
            .schedule = schedule,
            .callback = callback,
        });
    }

    /// Register task with options
    pub fn registerWithOptions(self: *Self, name: []const u8, task: Task) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);

        if (self.tasks.fetchRemove(name)) |old| {
            self.allocator.free(old.key);
        }

        var t = task;
        t.name = key;
        try self.tasks.put(key, t);
    }

    /// Unregister a task
    pub fn unregister(self: *Self, name: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.tasks.fetchRemove(name)) |removed| {
            self.allocator.free(removed.key);
        }
    }

    /// Enable a task
    pub fn enable(self: *Self, name: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.tasks.getPtr(name)) |task| {
            task.enabled = true;
        }
    }

    /// Disable a task
    pub fn disable(self: *Self, name: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.tasks.getPtr(name)) |task| {
            task.enabled = false;
        }
    }

    /// Get task info
    pub fn getTask(self: *Self, name: []const u8) ?Task {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.tasks.get(name);
    }

    /// List all registered tasks
    pub fn listTasks(self: *Self, allocator: std.mem.Allocator) ![]const Task {
        self.mutex.lock();
        defer self.mutex.unlock();

        var list: std.ArrayListUnmanaged(Task) = .empty;
        errdefer list.deinit(allocator);

        var iter = self.tasks.iterator();
        while (iter.next()) |entry| {
            try list.append(allocator, entry.value_ptr.*);
        }

        return list.toOwnedSlice(allocator);
    }

    /// Check and run due tasks (call this periodically)
    pub fn tick(self: *Self) void {
        const now = getTimestamp();

        const DueTask = struct {
            name: []u8,
            callback: *const fn (*TaskContext) void,
            run_count: u64,
        };
        var due: std.ArrayListUnmanaged(DueTask) = .empty;
        defer {
            for (due.items) |item| self.allocator.free(item.name);
            due.deinit(self.allocator);
        }

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            var iter = self.tasks.iterator();
            while (iter.next()) |entry| {
                const task = entry.value_ptr;
                if (!task.enabled) continue;

                // Apply per-task timezone_offset (in minutes) before evaluating CronExpr
                const task_now = now + @as(i64, task.timezone_offset) * 60;
                const task_dt = DateTime.fromTimestamp(task_now);

                // Check if task should run
                if (task.schedule.matches(task_dt)) {
                    // Avoid running multiple times in the exact same minute (including year & month)
                    if (task.last_run) |last| {
                        const last_dt = DateTime.fromTimestamp(last + @as(i64, task.timezone_offset) * 60);
                        if (last_dt.year == task_dt.year and
                            last_dt.month == task_dt.month and
                            last_dt.day == task_dt.day and
                            last_dt.hour == task_dt.hour and
                            last_dt.minute == task_dt.minute)
                        {
                            continue;
                        }
                    }

                    const name_copy = self.allocator.dupe(u8, task.name) catch continue;
                    due.append(self.allocator, .{
                        .name = name_copy,
                        .callback = task.callback,
                        .run_count = task.run_count,
                    }) catch {
                        self.allocator.free(name_copy);
                        continue;
                    };
                    task.last_run = now;
                    task.run_count += 1;
                }
            }
        }

        // Invoke callbacks outside the mutex so callbacks can safely interact with Scheduler
        for (due.items) |item| {
            var ctx = TaskContext{
                .task_name = item.name,
                .scheduled_time = now,
                .actual_time = now,
                .run_count = item.run_count,
                .allocator = self.allocator,
            };
            item.callback(&ctx);
        }
    }

    /// Start the scheduler loop (blocking)
    pub fn start(self: *Self) void {
        self.running.store(true, .release);
        while (self.running.load(.acquire)) {
            self.tick();
            threading.Thread.sleep(self.check_interval_ms * std.time.ns_per_ms);
        }
    }

    /// Stop the scheduler
    pub fn stop(self: *Self) void {
        self.running.store(false, .release);
    }

    /// Run a specific task immediately
    pub fn runNow(self: *Self, name: []const u8) !void {
        const now = getTimestamp();
        var task_name_copy: []u8 = undefined;
        var callback: *const fn (*TaskContext) void = undefined;
        var run_count: u64 = 0;

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            const task = self.tasks.getPtr(name) orelse return error.TaskNotFound;
            task_name_copy = try self.allocator.dupe(u8, task.name);
            callback = task.callback;
            run_count = task.run_count;
        }
        defer self.allocator.free(task_name_copy);

        var ctx = TaskContext{
            .task_name = task_name_copy,
            .scheduled_time = now,
            .actual_time = now,
            .run_count = run_count,
            .allocator = self.allocator,
        };

        callback(&ctx);

        // Re-lookup under lock so concurrent unregister/rehash cannot cause UAF
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.tasks.getPtr(name)) |task| {
            task.last_run = now;
            task.run_count += 1;
        }
    }
};

/// Job queue for one-off delayed tasks
pub const JobQueue = struct {
    allocator: std.mem.Allocator,
    jobs: std.ArrayListUnmanaged(Job),
    mutex: StaticMutex,

    const Self = @This();

    pub const Job = struct {
        id: u64,
        run_at: i64,
        callback: *const fn (*JobContext) void,
        data: ?*anyopaque = null,
        completed: bool = false,
    };

    pub const JobContext = struct {
        job_id: u64,
        scheduled_time: i64,
        actual_time: i64,
        data: ?*anyopaque,
        allocator: std.mem.Allocator,
    };

    var next_id: std.atomic.Value(u64) = .init(0);

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .jobs = .empty,
            .mutex = .{},
        };
    }

    pub fn deinit(self: *Self) void {
        self.jobs.deinit(self.allocator);
        self.mutex.deinit();
    }

    /// Schedule a job to run after a delay
    pub fn scheduleAfter(self: *Self, delay_seconds: i64, callback: *const fn (*JobContext) void) !u64 {
        return self.scheduleAt(getTimestamp() + delay_seconds, callback);
    }

    /// Schedule a job to run at a specific time
    pub fn scheduleAt(self: *Self, run_at: i64, callback: *const fn (*JobContext) void) !u64 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const id = next_id.fetchAdd(1, .monotonic);

        try self.jobs.append(self.allocator, .{
            .id = id,
            .run_at = run_at,
            .callback = callback,
        });

        return id;
    }

    /// Cancel a scheduled job
    pub fn cancel(self: *Self, job_id: u64) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.jobs.items, 0..) |job, i| {
            if (job.id == job_id and !job.completed) {
                _ = self.jobs.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    /// Process due jobs without holding `self.mutex` during callbacks (prevents self-deadlock).
    pub fn tick(self: *Self) void {
        const now = getTimestamp();

        const DueJob = struct {
            id: u64,
            run_at: i64,
            data: ?*anyopaque,
            callback: *const fn (*JobContext) void,
        };
        var due: std.ArrayListUnmanaged(DueJob) = .empty;
        defer due.deinit(self.allocator);

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            var i: usize = 0;
            while (i < self.jobs.items.len) {
                const job = self.jobs.items[i];
                if (!job.completed and job.run_at <= now) {
                    due.append(self.allocator, .{
                        .id = job.id,
                        .run_at = job.run_at,
                        .data = job.data,
                        .callback = job.callback,
                    }) catch {
                        i += 1;
                        continue;
                    };
                    _ = self.jobs.orderedRemove(i);
                } else if (job.completed) {
                    _ = self.jobs.orderedRemove(i);
                } else {
                    i += 1;
                }
            }
        }

        for (due.items) |job| {
            var ctx = JobContext{
                .job_id = job.id,
                .scheduled_time = job.run_at,
                .actual_time = now,
                .data = job.data,
                .allocator = self.allocator,
            };
            job.callback(&ctx);
        }
    }

    /// Get pending job count
    pub fn pendingCount(self: *Self) usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        var count: usize = 0;
        for (self.jobs.items) |job| {
            if (!job.completed) count += 1;
        }
        return count;
    }
};

/// Timezone utilities
pub const Timezone = struct {
    /// Common timezone offsets (in minutes from UTC)
    pub const UTC: i16 = 0;
    pub const EST: i16 = -5 * 60; // Eastern Standard
    pub const EDT: i16 = -4 * 60; // Eastern Daylight
    pub const CST: i16 = -6 * 60; // Central Standard
    pub const CDT: i16 = -5 * 60; // Central Daylight
    pub const MST: i16 = -7 * 60; // Mountain Standard
    pub const MDT: i16 = -6 * 60; // Mountain Daylight
    pub const PST: i16 = -8 * 60; // Pacific Standard
    pub const PDT: i16 = -7 * 60; // Pacific Daylight
    pub const GMT: i16 = 0;
    pub const CET: i16 = 1 * 60; // Central European
    pub const EET: i16 = 2 * 60; // Eastern European
    pub const JST: i16 = 9 * 60; // Japan Standard
    pub const AEST: i16 = 10 * 60; // Australian Eastern Standard

    /// Convert timestamp from one timezone to another
    pub fn convert(timestamp: i64, from_offset: i16, to_offset: i16) i64 {
        const diff = @as(i64, to_offset - from_offset) * 60;
        return timestamp + diff;
    }

    /// Get timestamp in specific timezone
    pub fn inTimezone(offset: i16) i64 {
        return getTimestamp() + @as(i64, offset) * 60;
    }
};

// Tests
test "cron expression parsing" {
    // Every minute
    const every_min = try CronExpr.parse("* * * * *");
    try std.testing.expect(every_min.minute == .any);

    // Specific time
    const specific = try CronExpr.parse("30 14 * * *");
    try std.testing.expectEqual(@as(u8, 30), specific.minute.value);
    try std.testing.expectEqual(@as(u8, 14), specific.hour.value);

    // Range
    const range = try CronExpr.parse("0-30 * * * *");
    try std.testing.expectEqual(@as(u8, 0), range.minute.range.start);
    try std.testing.expectEqual(@as(u8, 30), range.minute.range.end);

    // Step
    const step = try CronExpr.parse("*/15 * * * *");
    try std.testing.expectEqual(@as(u8, 0), step.minute.step.base);
    try std.testing.expectEqual(@as(u8, 15), step.minute.step.step);
}

test "cron matching" {
    const schedule = CronExpr.daily(14, 30); // 2:30 PM daily

    const match_time = DateTime{
        .year = 2024,
        .month = 6,
        .day = 15,
        .hour = 14,
        .minute = 30,
        .second = 0,
        .weekday = 6,
    };

    const no_match_time = DateTime{
        .year = 2024,
        .month = 6,
        .day = 15,
        .hour = 15,
        .minute = 30,
        .second = 0,
        .weekday = 6,
    };

    try std.testing.expect(schedule.matches(match_time));
    try std.testing.expect(!schedule.matches(no_match_time));
}

test "preset schedules" {
    const hourly = CronExpr.hourly();
    try std.testing.expectEqual(@as(u8, 0), hourly.minute.value);

    const weekly = CronExpr.weekly(1, 9, 0); // Monday 9:00 AM
    try std.testing.expectEqual(@as(u8, 0), weekly.minute.value);
    try std.testing.expectEqual(@as(u8, 9), weekly.hour.value);
    try std.testing.expectEqual(@as(u8, 1), weekly.day_of_week.value);
}

test "datetime conversion" {
    // Test a known timestamp: Jan 1, 2024 00:00:00 UTC = 1704067200
    const dt = DateTime.fromTimestamp(1704067200);
    try std.testing.expectEqual(@as(u16, 2024), dt.year);
    try std.testing.expectEqual(@as(u8, 1), dt.month);
    try std.testing.expectEqual(@as(u8, 1), dt.day);
    try std.testing.expectEqual(@as(u8, 0), dt.hour);
    try std.testing.expectEqual(@as(u8, 0), dt.minute);

    // Round-trip test
    const ts = dt.toTimestamp();
    try std.testing.expectEqual(@as(i64, 1704067200), ts);
}

test "scheduler registration" {
    const allocator = std.testing.allocator;

    var scheduler = Scheduler.init(allocator);
    defer scheduler.deinit();

    const dummy_callback = struct {
        fn callback(_: *TaskContext) void {}
    }.callback;

    try scheduler.register("test-task", CronExpr.everyMinute(), dummy_callback);

    const task = scheduler.getTask("test-task");
    try std.testing.expect(task != null);
    try std.testing.expectEqualStrings("test-task", task.?.name);
    try std.testing.expect(task.?.enabled);

    scheduler.disable("test-task");
    const disabled_task = scheduler.getTask("test-task");
    try std.testing.expect(!disabled_task.?.enabled);

    scheduler.unregister("test-task");
    try std.testing.expect(scheduler.getTask("test-task") == null);
}

test "job queue scheduling" {
    const allocator = std.testing.allocator;

    var queue = JobQueue.init(allocator);
    defer queue.deinit();

    const dummy_callback = struct {
        fn callback(_: *JobQueue.JobContext) void {}
    }.callback;

    const job_id = try queue.scheduleAfter(60, dummy_callback);
    try std.testing.expectEqual(@as(usize, 1), queue.pendingCount());

    const cancelled = queue.cancel(job_id);
    try std.testing.expect(cancelled);
    try std.testing.expectEqual(@as(usize, 0), queue.pendingCount());
}

test "timezone conversion" {
    // EST to PST (3 hours difference)
    const est_time: i64 = 1704067200;
    const pst_time = Timezone.convert(est_time, Timezone.EST, Timezone.PST);
    try std.testing.expectEqual(est_time - 3 * 3600, pst_time);
}
