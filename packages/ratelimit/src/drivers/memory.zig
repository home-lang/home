const std = @import("std");
const ratelimit = @import("../ratelimit.zig");

/// Helper to get monotonic timestamp in seconds
fn getTimestamp(io: std.Io) i64 {
    return ratelimit.getMonotonicSeconds(io);
}

/// In-memory rate limit store using fixed window
pub const MemoryStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    entries: std.StringHashMap(Entry),
    mutex: std.Io.Mutex,

    const Self = @This();

    const Entry = struct {
        count: u32,
        limit: u32,
        window_start: i64,
        expires_at: i64,
        last_seen: i64,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .entries = std.StringHashMap(Entry).init(allocator),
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

    /// Bounded stack-buffer sweep of entries whose per-entry `expires_at <= now`.
    /// Never evicts active long-window buckets because of a shorter-window route.
    /// If no expired entries are found and the table is full, falls back to evicting
    /// the oldest non-saturated (LRU) entry so blocked attackers cannot reset their limit.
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
            } else if (val.count < val.limit and val.last_seen < lru_last_seen) {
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
        if (config.window_seconds <= 0) return error.InvalidWindow;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = getTimestamp(self.io);
        const window_start = now -| @mod(now, config.window_seconds);
        const mono_reset_at = window_start +| config.window_seconds;
        const retry_after = @max(@as(i64, 0), mono_reset_at -| now);
        const wall_reset_at = ratelimit.getWallSeconds(self.io) +| retry_after;
        const effective_limit = config.effectiveLimit();

        if (effective_limit == 0) {
            return ratelimit.RateLimitResult.deny(0, wall_reset_at, retry_after);
        }

        if (self.entries.getPtr(key)) |entry_ptr| {
            // Check if this entry's own window has expired
            if (entry_ptr.expires_at <= now or entry_ptr.window_start < window_start) {
                entry_ptr.* = .{
                    .count = 1,
                    .limit = effective_limit,
                    .window_start = window_start,
                    .expires_at = mono_reset_at,
                    .last_seen = now,
                };
                return ratelimit.RateLimitResult.allow(effective_limit - 1, effective_limit, wall_reset_at);
            }

            entry_ptr.last_seen = now;
            entry_ptr.limit = effective_limit;

            // Same window, check limit
            if (entry_ptr.count >= effective_limit) {
                const entry_retry = @max(@as(i64, 0), entry_ptr.expires_at -| now);
                const entry_wall_reset = ratelimit.getWallSeconds(self.io) +| entry_retry;
                return ratelimit.RateLimitResult.deny(effective_limit, entry_wall_reset, entry_retry);
            }

            // Increment count in place.
            entry_ptr.count += 1;

            const remaining = effective_limit - entry_ptr.count;
            return ratelimit.RateLimitResult.allow(remaining, effective_limit, wall_reset_at);
        }

        // Bound map growth against key-flooding memory exhaustion DoS.
        if (self.entries.count() >= max_entries) {
            self.evictExpiredLocked(now);
            if (self.entries.count() >= max_entries) {
                return ratelimit.RateLimitResult.deny(effective_limit, wall_reset_at, retry_after);
            }
        }

        // First request — only now do we need to own the key.
        const new_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(new_key);
        try self.entries.put(new_key, Entry{
            .count = 1,
            .limit = effective_limit,
            .window_start = window_start,
            .expires_at = mono_reset_at,
            .last_seen = now,
        });
        return ratelimit.RateLimitResult.allow(effective_limit - 1, effective_limit, wall_reset_at);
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
        if (config.window_seconds <= 0) return error.InvalidWindow;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = getTimestamp(self.io);
        const window_start = now -| @mod(now, config.window_seconds);
        const effective_limit = config.effectiveLimit();

        if (self.entries.get(key)) |entry| {
            if (entry.expires_at > now and entry.window_start >= window_start) {
                if (entry.count >= effective_limit) return 0;
                return effective_limit - entry.count;
            }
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
test "memory store basic" {
    const allocator = std.testing.allocator;

    const mem_store = try MemoryStore.init(allocator, std.testing.io);
    defer mem_store.deinit();

    var store = mem_store.store();

    const config = ratelimit.RateLimitConfig.perMinute(5);

    // First request should succeed
    const r1 = try store.hit("test-key", config);
    try std.testing.expect(r1.allowed);
    try std.testing.expectEqual(@as(u32, 4), r1.remaining);

    // Use up remaining requests
    _ = try store.hit("test-key", config);
    _ = try store.hit("test-key", config);
    _ = try store.hit("test-key", config);
    const r5 = try store.hit("test-key", config);
    try std.testing.expect(r5.allowed);
    try std.testing.expectEqual(@as(u32, 0), r5.remaining);

    // Next request should be denied
    const r6 = try store.hit("test-key", config);
    try std.testing.expect(!r6.allowed);
    try std.testing.expect(r6.retry_after != null);
}

test "memory store reset" {
    const allocator = std.testing.allocator;

    const mem_store = try MemoryStore.init(allocator, std.testing.io);
    defer mem_store.deinit();

    var store = mem_store.store();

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

test "memory store different keys" {
    const allocator = std.testing.allocator;

    const mem_store = try MemoryStore.init(allocator, std.testing.io);
    defer mem_store.deinit();

    var store = mem_store.store();

    const config = ratelimit.RateLimitConfig.perMinute(1);

    // Key 1 uses its limit
    const r1 = try store.hit("key1", config);
    try std.testing.expect(r1.allowed);

    const r2 = try store.hit("key1", config);
    try std.testing.expect(!r2.allowed);

    // Key 2 should still have its own limit
    const r3 = try store.hit("key2", config);
    try std.testing.expect(r3.allowed);
}
