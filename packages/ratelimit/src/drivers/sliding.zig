const std = @import("std");
const ratelimit = @import("../ratelimit.zig");

/// Helper to get monotonic timestamp in seconds
fn getTimestamp(io: std.Io) i64 {
    return ratelimit.getMonotonicSeconds(io);
}

/// Sliding window rate limit store
/// More accurate than fixed window, prevents burst at window boundaries
pub const SlidingWindowStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMap(WindowEntry),
    mutex: std.Io.Mutex,

    const Self = @This();

    const WindowEntry = struct {
        current_count: u32,
        previous_count: u32,
        limit: u32,
        current_window_start: i64,
        expires_at: i64,
        last_seen: i64,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .entries = std.StringHashMap(WindowEntry).init(allocator),
            .mutex = .init,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.entries.deinit();
        self.allocator.destroy(self);
    }

    pub fn store(self: *Self) ratelimit.RateLimitStore {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const max_entries: usize = 100_000;
    const evict_batch_size: usize = 64;

    fn calculateWeight(now: i64, window_start: i64, window_seconds: i64) f64 {
        if (window_seconds <= 0) return 0.0;
        const elapsed = @max(@as(i64, 0), now -| window_start);
        const progress = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(window_seconds));
        return @max(0.0, 1.0 - progress);
    }

    fn evictExpiredLocked(self: *Self, now: i64) void {
        var expired: [evict_batch_size][]const u8 = undefined;
        var expired_count: usize = 0;
        var lru_key: ?[]const u8 = null;
        var lru_last_seen: i64 = std.math.maxInt(i64);

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            const val = entry.value_ptr.*;
            if (val.expires_at <= now) {
                expired[expired_count] = entry.key_ptr.*;
                expired_count += 1;
                if (expired_count == expired.len) break;
            } else if (val.current_count < val.limit and val.last_seen < lru_last_seen) {
                lru_last_seen = val.last_seen;
                lru_key = entry.key_ptr.*;
            }
        }

        if (expired_count > 0) {
            for (expired[0..expired_count]) |k| {
                if (self.entries.fetchRemove(k)) |removed| {
                    self.allocator.free(removed.key);
                }
            }
        } else if (self.entries.count() >= max_entries) {
            if (lru_key) |k| {
                if (self.entries.fetchRemove(k)) |removed| {
                    self.allocator.free(removed.key);
                }
            }
        }
    }

    fn hit(ptr: *anyopaque, key: []const u8, config: ratelimit.RateLimitConfig) anyerror!ratelimit.RateLimitResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const window_seconds = config.window_seconds;
        if (window_seconds <= 0) return error.InvalidWindow;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = getTimestamp(self.io);
        const current_window_start = now -| @mod(now, window_seconds);
        const mono_reset_at = current_window_start +| window_seconds;
        const entry_expires_at = current_window_start +| (window_seconds *| 2);
        const retry_after = @max(@as(i64, 0), mono_reset_at -| now);
        const wall_reset_at = ratelimit.getWallSeconds(self.io) +| retry_after;
        const effective_limit = config.effectiveLimit();

        if (effective_limit == 0) {
            return ratelimit.RateLimitResult.deny(0, wall_reset_at, retry_after);
        }

        const existing_ptr = self.entries.getPtr(key);
        var entry: WindowEntry = undefined;

        if (existing_ptr) |e| {
            entry = e.*;
            const prev_window_start = current_window_start -| window_seconds;
            if (entry.expires_at <= now or entry.current_window_start < prev_window_start) {
                entry = WindowEntry{
                    .current_count = 0,
                    .previous_count = 0,
                    .limit = effective_limit,
                    .current_window_start = current_window_start,
                    .expires_at = entry_expires_at,
                    .last_seen = now,
                };
            } else if (entry.current_window_start < current_window_start) {
                entry = WindowEntry{
                    .current_count = 0,
                    .previous_count = entry.current_count,
                    .limit = effective_limit,
                    .current_window_start = current_window_start,
                    .expires_at = entry_expires_at,
                    .last_seen = now,
                };
            } else {
                entry.limit = effective_limit;
                entry.expires_at = entry_expires_at;
                entry.last_seen = now;
            }
        } else {
            if (self.entries.count() >= max_entries) {
                self.evictExpiredLocked(now);
                if (self.entries.count() >= max_entries) {
                    return ratelimit.RateLimitResult.deny(effective_limit, wall_reset_at, retry_after);
                }
            }
            entry = WindowEntry{
                .current_count = 0,
                .previous_count = 0,
                .limit = effective_limit,
                .current_window_start = current_window_start,
                .expires_at = entry_expires_at,
                .last_seen = now,
            };
        }

        // Calculate weighted count using sliding window
        const weight = calculateWeight(now, current_window_start, window_seconds);
        const weighted_previous = @as(f64, @floatFromInt(entry.previous_count)) * weight;
        const estimated_count = weighted_previous + @as(f64, @floatFromInt(entry.current_count));

        // Check if limit exceeded
        if (estimated_count >= @as(f64, @floatFromInt(effective_limit))) {
            if (existing_ptr) |e| {
                e.* = entry;
            }
            return ratelimit.RateLimitResult.deny(effective_limit, wall_reset_at, retry_after);
        }

        // Increment and allow
        entry.current_count += 1;
        if (existing_ptr) |e| {
            e.* = entry;
        } else {
            const new_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(new_key);
            try self.entries.put(new_key, entry);
        }

        const new_estimated = weighted_previous + @as(f64, @floatFromInt(entry.current_count));
        const remaining_float = @as(f64, @floatFromInt(effective_limit)) - new_estimated;
        const remaining: u32 = if (remaining_float > 0) @intFromFloat(remaining_float) else 0;

        return ratelimit.RateLimitResult.allow(remaining, effective_limit, wall_reset_at);
    }

    fn reset(ptr: *anyopaque, key: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.entries.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
        }
    }

    fn getRemaining(ptr: *anyopaque, key: []const u8, config: ratelimit.RateLimitConfig) anyerror!u32 {
        const self: *Self = @ptrCast(@alignCast(ptr));

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = getTimestamp(self.io);
        const window_seconds = config.window_seconds;
        if (window_seconds <= 0) return error.InvalidWindow;
        const current_window_start = now -| @mod(now, window_seconds);
        const prev_window_start = current_window_start -| window_seconds;
        const effective_limit = config.effectiveLimit();

        if (self.entries.get(key)) |entry| {
            var current = entry.current_count;
            var previous = entry.previous_count;

            if (entry.expires_at <= now or entry.current_window_start < prev_window_start) {
                return effective_limit;
            } else if (entry.current_window_start < current_window_start) {
                previous = current;
                current = 0;
            }

            const weight = calculateWeight(now, current_window_start, window_seconds);
            const weighted_previous = @as(f64, @floatFromInt(previous)) * weight;
            const estimated_count = weighted_previous + @as(f64, @floatFromInt(current));

            const remaining_float = @as(f64, @floatFromInt(effective_limit)) - estimated_count;
            return if (remaining_float > 0) @intFromFloat(remaining_float) else 0;
        }

        return effective_limit;
    }

    fn clear(ptr: *anyopaque) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.entries.clearRetainingCapacity();
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = ratelimit.RateLimitStore.VTable{
        .hit = hit,
        .reset = reset,
        .getRemaining = getRemaining,
        .clear = clear,
        .deinit = deinitFn,
    };
};

// Tests
test "sliding window basic" {
    const allocator = std.testing.allocator;

    const sliding_store = try SlidingWindowStore.init(allocator, std.testing.io);
    defer sliding_store.deinit();

    var store = sliding_store.store();

    const config = ratelimit.RateLimitConfig.perMinute(5);

    // First request should succeed
    const r1 = try store.hit("test-key", config);
    try std.testing.expect(r1.allowed);

    // Use up remaining requests
    _ = try store.hit("test-key", config);
    _ = try store.hit("test-key", config);
    _ = try store.hit("test-key", config);
    const r5 = try store.hit("test-key", config);
    try std.testing.expect(r5.allowed);

    // Next request should be denied
    const r6 = try store.hit("test-key", config);
    try std.testing.expect(!r6.allowed);
}

test "sliding window reset" {
    const allocator = std.testing.allocator;

    const sliding_store = try SlidingWindowStore.init(allocator, std.testing.io);
    defer sliding_store.deinit();

    var store = sliding_store.store();

    const config = ratelimit.RateLimitConfig.perMinute(2);

    // Use up requests
    _ = try store.hit("test-key", config);
    _ = try store.hit("test-key", config);

    // Should be denied
    const r1 = try store.hit("test-key", config);
    try std.testing.expect(!r1.allowed);

    // Reset
    try store.reset("test-key");

    // Should be allowed again
    const r2 = try store.hit("test-key", config);
    try std.testing.expect(r2.allowed);
}

test "sliding window remaining" {
    const allocator = std.testing.allocator;

    const sliding_store = try SlidingWindowStore.init(allocator, std.testing.io);
    defer sliding_store.deinit();

    var store = sliding_store.store();

    const config = ratelimit.RateLimitConfig.perMinute(10);

    // Initially should have full limit
    const remaining1 = try store.getRemaining("test-key", config);
    try std.testing.expectEqual(@as(u32, 10), remaining1);

    // After one hit
    _ = try store.hit("test-key", config);
    const remaining2 = try store.getRemaining("test-key", config);
    try std.testing.expectEqual(@as(u32, 9), remaining2);
}
