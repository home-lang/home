const std = @import("std");

// Re-export drivers
pub const drivers = struct {
    pub const memory = @import("drivers/memory.zig");
    pub const sliding = @import("drivers/sliding.zig");
};

/// Helper to get monotonic timestamp in milliseconds (immune to wall-clock jumps)
fn getMonotonicMs(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Helper to get monotonic timestamp in seconds
pub fn getMonotonicSeconds(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toSeconds();
}

/// Helper to get current Unix wall-clock timestamp in seconds (for public reset_at headers only)
pub fn getWallSeconds(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toSeconds();
}

/// Rate limit result
pub const RateLimitResult = struct {
    allowed: bool,
    remaining: u32,
    limit: u32,
    reset_at: i64, // Unix timestamp when the limit resets
    retry_after: ?i64, // Seconds to wait before retrying (if not allowed)

    pub fn allow(remaining: u32, limit: u32, reset_at: i64) RateLimitResult {
        return .{
            .allowed = true,
            .remaining = remaining,
            .limit = limit,
            .reset_at = reset_at,
            .retry_after = null,
        };
    }

    pub fn deny(limit: u32, reset_at: i64, retry_after: i64) RateLimitResult {
        return .{
            .allowed = false,
            .remaining = 0,
            .limit = limit,
            .reset_at = reset_at,
            .retry_after = retry_after,
        };
    }
};

/// Rate limit configuration
pub const RateLimitConfig = struct {
    max_requests: u32, // Maximum requests allowed
    window_seconds: i64, // Time window in seconds
    burst: ?u32 = null, // Optional burst allowance

    pub fn perSecond(count: u32) RateLimitConfig {
        return .{ .max_requests = count, .window_seconds = 1 };
    }

    pub fn perMinute(count: u32) RateLimitConfig {
        return .{ .max_requests = count, .window_seconds = 60 };
    }

    pub fn perHour(count: u32) RateLimitConfig {
        return .{ .max_requests = count, .window_seconds = 3600 };
    }

    pub fn perDay(count: u32) RateLimitConfig {
        return .{ .max_requests = count, .window_seconds = 86400 };
    }

    pub fn custom(max_requests: u32, window_seconds: i64) RateLimitConfig {
        return .{ .max_requests = max_requests, .window_seconds = window_seconds };
    }

    pub fn withBurst(self: RateLimitConfig, burst_count: u32) RateLimitConfig {
        var config = self;
        config.burst = burst_count;
        return config;
    }

    /// Total allowed requests in a window including any configured burst allowance.
    pub fn effectiveLimit(self: RateLimitConfig) u32 {
        return self.max_requests +| (self.burst orelse 0);
    }
};

/// Rate limiter store interface
pub const RateLimitStore = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        hit: *const fn (ptr: *anyopaque, key: []const u8, config: RateLimitConfig) anyerror!RateLimitResult,
        reset: *const fn (ptr: *anyopaque, key: []const u8) anyerror!void,
        getRemaining: *const fn (ptr: *anyopaque, key: []const u8, config: RateLimitConfig) anyerror!u32,
        clear: *const fn (ptr: *anyopaque) anyerror!void,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn hit(self: RateLimitStore, key: []const u8, config: RateLimitConfig) !RateLimitResult {
        return self.vtable.hit(self.ptr, key, config);
    }

    pub fn reset(self: RateLimitStore, key: []const u8) !void {
        return self.vtable.reset(self.ptr, key);
    }

    pub fn getRemaining(self: RateLimitStore, key: []const u8, config: RateLimitConfig) !u32 {
        return self.vtable.getRemaining(self.ptr, key, config);
    }

    pub fn clear(self: RateLimitStore) !void {
        return self.vtable.clear(self.ptr);
    }

    pub fn deinit(self: RateLimitStore) void {
        return self.vtable.deinit(self.ptr);
    }
};

/// Rate limiter
pub const RateLimiter = struct {
    allocator: std.mem.Allocator,
    store: RateLimitStore,
    default_config: RateLimitConfig,
    key_prefix: []const u8,
    route_configs: std.StringHashMap(RateLimitConfig),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, store: RateLimitStore, default_config: RateLimitConfig) Self {
        return .{
            .allocator = allocator,
            .store = store,
            .default_config = default_config,
            .key_prefix = "ratelimit",
            .route_configs = std.StringHashMap(RateLimitConfig).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.route_configs.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.route_configs.deinit();
        self.store.deinit();
    }

    /// Set a custom rate limit for a specific route
    pub fn forRoute(self: *Self, route: []const u8, config: RateLimitConfig) !void {
        if (self.route_configs.getPtr(route)) |existing| {
            existing.* = config;
            return;
        }
        const key = try self.allocator.dupe(u8, route);
        errdefer self.allocator.free(key);
        try self.route_configs.put(key, config);
    }

    /// Build an unambiguous, collision-free bucket key from length-prefixed
    /// segments. Falls back to a SHA-256 digest when the key exceeds `buf.len`
    /// so oversized inputs never fail with `NoSpaceLeft`.
    fn formatBucketKey(buf: *[512]u8, parts: []const []const u8) []const u8 {
        var pos: usize = 0;
        var overflow = false;
        for (parts, 0..) |part, idx| {
            var len_buf: [24]u8 = undefined;
            const len_str = std.fmt.bufPrint(&len_buf, "{d}:", .{part.len}) catch {
                overflow = true;
                break;
            };
            const sep_len: usize = if (idx > 0) 1 else 0;
            if (pos + sep_len + len_str.len + part.len > buf.len) {
                overflow = true;
                break;
            }
            if (idx > 0) {
                buf[pos] = '|';
                pos += 1;
            }
            @memcpy(buf[pos .. pos + len_str.len], len_str);
            pos += len_str.len;
            @memcpy(buf[pos .. pos + part.len], part);
            pos += part.len;
        }
        if (!overflow) return buf[0..pos];

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        for (parts) |part| {
            var len_le: [8]u8 = undefined;
            std.mem.writeInt(u64, &len_le, part.len, .little);
            hasher.update(&len_le);
            hasher.update(part);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const hex_chars = "0123456789abcdef";
        const prefix = "sha256:";
        @memcpy(buf[0..prefix.len], prefix);
        for (digest, 0..) |b, i| {
            buf[prefix.len + i * 2] = hex_chars[b >> 4];
            buf[prefix.len + i * 2 + 1] = hex_chars[b & 0x0f];
        }
        return buf[0 .. prefix.len + 64];
    }

    /// Check rate limit for a key (e.g., IP address, user ID)
    pub fn check(self: *Self, key: []const u8) !RateLimitResult {
        return self.checkWithConfig(key, self.default_config);
    }

    /// Check rate limit with specific config
    pub fn checkWithConfig(self: *Self, key: []const u8, config: RateLimitConfig) !RateLimitResult {
        var full_key_buf: [512]u8 = undefined;
        const full_key = formatBucketKey(&full_key_buf, &.{ self.key_prefix, "k", key });

        return self.store.hit(full_key, config);
    }

    /// Check rate limit for a route + identifier combination
    pub fn checkRoute(self: *Self, route: []const u8, identifier: []const u8) !RateLimitResult {
        const config = self.route_configs.get(route) orelse self.default_config;

        var key_buf: [512]u8 = undefined;
        const key = formatBucketKey(&key_buf, &.{ self.key_prefix, "r", route, identifier });

        return self.store.hit(key, config);
    }

    /// Reset rate limit for a key
    pub fn reset(self: *Self, key: []const u8) !void {
        var full_key_buf: [512]u8 = undefined;
        const full_key = formatBucketKey(&full_key_buf, &.{ self.key_prefix, "k", key });

        return self.store.reset(full_key);
    }

    /// Get remaining requests for a key
    pub fn remaining(self: *Self, key: []const u8) !u32 {
        var full_key_buf: [512]u8 = undefined;
        const full_key = formatBucketKey(&full_key_buf, &.{ self.key_prefix, "k", key });

        return self.store.getRemaining(full_key, self.default_config);
    }

    /// Create a key from IP address
    pub fn keyFromIp(ip: []const u8) []const u8 {
        return ip;
    }

    /// Create a key from user ID
    pub fn keyFromUser(allocator: std.mem.Allocator, user_id: u64) ![]const u8 {
        return std.fmt.allocPrint(allocator, "user:{d}", .{user_id});
    }
};

/// Throttle result for middleware use
pub const ThrottleResult = struct {
    allowed: bool,
    headers: ThrottleHeaders,
};

/// HTTP headers for rate limiting
pub const ThrottleHeaders = struct {
    limit: u32,
    remaining: u32,
    reset: i64,
    retry_after: ?i64,

    /// Format the selected header's value into the caller-provided buffer.
    /// The returned slice aliases `buf`, so its lifetime is tied to `buf`.
    /// (The previous signature returned a slice into a local buffer — a
    /// classic dangling-pointer bug.)
    pub fn toHeaderValue(self: ThrottleHeaders, comptime header: []const u8, buf: []u8) []const u8 {
        if (std.mem.eql(u8, header, "X-RateLimit-Limit")) {
            return std.fmt.bufPrint(buf, "{d}", .{self.limit}) catch "0";
        } else if (std.mem.eql(u8, header, "X-RateLimit-Remaining")) {
            return std.fmt.bufPrint(buf, "{d}", .{self.remaining}) catch "0";
        } else if (std.mem.eql(u8, header, "X-RateLimit-Reset")) {
            return std.fmt.bufPrint(buf, "{d}", .{self.reset}) catch "0";
        } else if (std.mem.eql(u8, header, "Retry-After")) {
            if (self.retry_after) |ra| {
                return std.fmt.bufPrint(buf, "{d}", .{ra}) catch "0";
            }
            return "";
        }
        return "";
    }
};

/// Middleware-style throttle function
pub fn throttle(limiter: *RateLimiter, key: []const u8) !ThrottleResult {
    const result = try limiter.check(key);

    return .{
        .allowed = result.allowed,
        .headers = .{
            .limit = result.limit,
            .remaining = result.remaining,
            .reset = result.reset_at,
            .retry_after = result.retry_after,
        },
    };
}

/// Token bucket rate limiter entry
pub const TokenBucket = struct {
    io: std.Io,
    tokens: f64,
    last_update: i64,
    max_tokens: f64,
    refill_rate: f64, // tokens per second

    pub fn init(io: std.Io, max_tokens: u32, refill_rate: f64) TokenBucket {
        return .{
            .io = io,
            .tokens = @floatFromInt(max_tokens),
            .last_update = getMonotonicMs(io),
            .max_tokens = @floatFromInt(max_tokens),
            .refill_rate = refill_rate,
        };
    }

    pub fn tryConsume(self: *TokenBucket, count: u32) bool {
        self.refill();

        const needed: f64 = @floatFromInt(count);
        if (self.tokens >= needed) {
            self.tokens -= needed;
            return true;
        }
        return false;
    }

    pub fn refill(self: *TokenBucket) void {
        const now = getMonotonicMs(self.io);
        if (now <= self.last_update) {
            self.last_update = now;
            return;
        }
        const elapsed_ms = now -| self.last_update;
        const elapsed_seconds = @as(f64, @floatFromInt(elapsed_ms)) / 1000.0;
        const rate = if (std.math.isFinite(self.refill_rate) and self.refill_rate > 0.0) self.refill_rate else 0.0;

        self.tokens = @max(0.0, @min(self.max_tokens, self.tokens + (elapsed_seconds * rate)));
        self.last_update = now;
    }

    pub fn availableTokens(self: *TokenBucket) u32 {
        self.refill();
        if (!std.math.isFinite(self.tokens) or self.tokens <= 0.0) return 0;
        const clamped = @min(self.tokens, @as(f64, @floatFromInt(std.math.maxInt(u32))));
        return @intFromFloat(clamped);
    }
};

// Tests
test "rate limit config presets" {
    const per_second = RateLimitConfig.perSecond(10);
    try std.testing.expectEqual(@as(u32, 10), per_second.max_requests);
    try std.testing.expectEqual(@as(i64, 1), per_second.window_seconds);

    const per_minute = RateLimitConfig.perMinute(60);
    try std.testing.expectEqual(@as(u32, 60), per_minute.max_requests);
    try std.testing.expectEqual(@as(i64, 60), per_minute.window_seconds);

    const per_hour = RateLimitConfig.perHour(1000);
    try std.testing.expectEqual(@as(u32, 1000), per_hour.max_requests);
    try std.testing.expectEqual(@as(i64, 3600), per_hour.window_seconds);
}

test "rate limit result" {
    const allowed = RateLimitResult.allow(9, 10, 1234567890);
    try std.testing.expect(allowed.allowed);
    try std.testing.expectEqual(@as(u32, 9), allowed.remaining);
    try std.testing.expectEqual(@as(u32, 10), allowed.limit);

    const denied = RateLimitResult.deny(10, 1234567890, 30);
    try std.testing.expect(!denied.allowed);
    try std.testing.expectEqual(@as(u32, 0), denied.remaining);
    try std.testing.expectEqual(@as(?i64, 30), denied.retry_after);
}

test "token bucket" {
    var bucket = TokenBucket.init(std.testing.io, 10, 1.0);

    // Should have 10 tokens initially
    try std.testing.expect(bucket.tryConsume(5));
    try std.testing.expect(bucket.availableTokens() >= 4);

    // Consume remaining
    try std.testing.expect(bucket.tryConsume(5));

    // Should be empty now
    try std.testing.expect(!bucket.tryConsume(1));
}

test {
    _ = drivers.memory;
    _ = drivers.sliding;
}
