const std = @import("std");
const ratelimit = @import("../ratelimit.zig");

/// Helper to get current timestamp
fn getTimestamp(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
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
        window_start: i64,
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

    fn evictExpiredLocked(self: *Self, window_start: i64) void {
        var expired = std.ArrayList([]const u8).empty;
        defer expired.deinit(self.allocator);
        var iter = self.entries.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.window_start < window_start) {
                expired.append(self.allocator, entry.key_ptr.*) catch break;
            }
        }
        for (expired.items) |k| {
            if (self.entries.fetchRemove(k)) |removed| {
                self.allocator.free(removed.key);
            }
        }
    }

    fn hit(ptr: *anyopaque, key: []const u8, config: ratelimit.RateLimitConfig) anyerror!ratelimit.RateLimitResult {
        const self: *Self = @ptrCast(@alignCast(ptr));
        if (config.window_seconds <= 0) return error.InvalidWindow;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = getTimestamp(self.io);
        const window_start = now - @mod(now, config.window_seconds);
        const reset_at = window_start + config.window_seconds;

        if (config.max_requests == 0) {
            return ratelimit.RateLimitResult.deny(0, reset_at, @max(@as(i64, 0), reset_at - now));
        }

        // Get or create entry. When the key already exists we must NOT
        // dupe a fresh key on every update — std.StringHashMap.put keeps
        // the existing key, so the new dupe would leak immediately.
        if (self.entries.getPtr(key)) |entry_ptr| {
            // Check if we're in a new window
            if (entry_ptr.window_start < window_start) {
                entry_ptr.* = .{ .count = 1, .window_start = window_start };
                return ratelimit.RateLimitResult.allow(config.max_requests - 1, config.max_requests, reset_at);
            }

            // Same window, check limit
            if (entry_ptr.count >= config.max_requests) {
                const retry_after = @max(@as(i64, 0), reset_at - now);
                return ratelimit.RateLimitResult.deny(config.max_requests, reset_at, retry_after);
            }

            // Increment count in place.
            entry_ptr.count += 1;

            const remaining = config.max_requests - entry_ptr.count;
            return ratelimit.RateLimitResult.allow(remaining, config.max_requests, reset_at);
        }

        // Bound map growth against key-flooding memory exhaustion DoS.
        if (self.entries.count() >= max_entries) {
            self.evictExpiredLocked(window_start);
            if (self.entries.count() >= max_entries) {
                return ratelimit.RateLimitResult.deny(config.max_requests, reset_at, @max(@as(i64, 0), reset_at - now));
            }
        }

        // First request — only now do we need to own the key.
        const new_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(new_key);
        try self.entries.put(new_key, Entry{ .count = 1, .window_start = window_start });
        return ratelimit.RateLimitResult.allow(config.max_requests - 1, config.max_requests, reset_at);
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
        const window_start = now - @mod(now, config.window_seconds);

        if (self.entries.get(key)) |entry| {
            if (entry.window_start >= window_start) {
                if (entry.count >= config.max_requests) return 0;
                return config.max_requests - entry.count;
            }
        }

        return config.max_requests;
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
