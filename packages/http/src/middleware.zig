const std = @import("std");
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;

/// Middleware handler function type
/// Similar to Laravel's middleware handle($request, $next) signature
pub const MiddlewareHandler = *const fn (req: *Request, res: *Response) anyerror!bool;

/// Middleware definition
pub const Middleware = struct {
    name: []const u8,
    handler: MiddlewareHandler,

    pub fn init(name: []const u8, handler: MiddlewareHandler) Middleware {
        return .{
            .name = name,
            .handler = handler,
        };
    }
};

/// Middleware stack - simpler than pipeline
pub const Stack = struct {
    middlewares: std.ArrayListUnmanaged(Middleware),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Stack {
        return .{
            .middlewares = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Stack) void {
        self.middlewares.deinit(self.allocator);
    }

    /// Add middleware to the stack
    pub fn use(self: *Stack, name: []const u8, handler: MiddlewareHandler) !void {
        try self.middlewares.append(self.allocator, Middleware.init(name, handler));
    }

    /// Execute all middleware in order
    /// Returns true if all middleware passed, false if any middleware stopped the request
    pub fn execute(self: *const Stack, req: *Request, res: *Response) !bool {
        for (self.middlewares.items) |middleware| {
            const should_continue = try middleware.handler(req, res);
            if (!should_continue) {
                return false; // Middleware stopped the request
            }
        }
        return true; // All middleware passed
    }
};

/// Built-in middleware: CORS
pub const corsMiddleware: MiddlewareHandler = struct {
    fn handle(req: *Request, res: *Response) !bool {
        _ = req;
        _ = res.setHeader("Access-Control-Allow-Origin", "*") catch {};
        _ = res.setHeader("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, PATCH") catch {};
        _ = res.setHeader("Access-Control-Allow-Headers", "Content-Type, Authorization") catch {};
        return true; // Continue to next middleware
    }
}.handle;

/// Built-in middleware: Logging (Laravel-style)
pub const loggerMiddleware: MiddlewareHandler = struct {
    fn handle(req: *Request, res: *Response) !bool {
        _ = res;
        std.log.info("[{s}] {s}", .{ @tagName(req.method), req.uri });
        return true; // Continue to next middleware
    }
}.handle;

/// Token verification callback for `BearerAuth` / `authMiddleware`.
pub const TokenVerifier = *const fn (token: []const u8) bool;

var global_auth_verifier_lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var global_auth_verifier: ?TokenVerifier = null;

/// Configure a cryptographic token verifier for `authMiddleware`.
pub fn setAuthVerifier(verifier: ?TokenVerifier) void {
    while (global_auth_verifier_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer global_auth_verifier_lock.store(false, .release);
    global_auth_verifier = verifier;
}

/// Verifier-backed Bearer authentication middleware helper.
pub const BearerAuth = struct {
    verifier: TokenVerifier,

    pub fn init(verifier: TokenVerifier) BearerAuth {
        return .{ .verifier = verifier };
    }

    pub fn handle(self: *const BearerAuth, req: *Request, res: *Response) !bool {
        if (extractBearerToken(req)) |token| {
            if (self.verifier(token)) {
                return true;
            }
        }
        _ = res.setStatus(.Unauthorized);
        _ = res.setHeader("WWW-Authenticate", "Bearer") catch {};
        try res.send("Unauthorized");
        return false;
    }
};

fn extractBearerToken(req: *Request) ?[]const u8 {
    const auth = req.header("Authorization") orelse return null;
    const prefix = "Bearer ";
    if (auth.len <= prefix.len) return null;
    if (!std.ascii.eqlIgnoreCase(auth[0..prefix.len], prefix)) return null;
    const token = std.mem.trim(u8, auth[prefix.len..], " \t");
    if (token.len == 0) return null;
    return token;
}

/// Built-in middleware: Authentication check.
/// Fails closed (`401 Unauthorized`) unless a `TokenVerifier` is configured via
/// `setAuthVerifier` AND the request supplies a verified `Bearer <token>`.
pub const authMiddleware: MiddlewareHandler = struct {
    fn handle(req: *Request, res: *Response) !bool {
        while (global_auth_verifier_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        const verifier = global_auth_verifier;
        global_auth_verifier_lock.store(false, .release);

        if (verifier) |verify_fn| {
            if (extractBearerToken(req)) |token| {
                if (verify_fn(token)) {
                    return true;
                }
            }
        }

        _ = res.setStatus(.Unauthorized);
        _ = res.setHeader("WWW-Authenticate", "Bearer") catch {};
        try res.send("Unauthorized");
        return false; // Stop execution
    }
}.handle;

/// Built-in middleware: JSON body parser
pub const jsonParserMiddleware: MiddlewareHandler = struct {
    fn handle(req: *Request, res: *Response) !bool {
        _ = res;
        // In a real implementation, we'd parse the body here
        // For now, just validate content type
        if (req.isJSON()) {
            // Body is already available in req.body
            return true;
        }
        return true; // Continue even if not JSON
    }
}.handle;

/// Built-in middleware: Rate limiting (simple version)
/// Note: This is a simple in-memory rate limiter for demonstration.
/// In production, use a distributed cache like Redis.
pub const RateLimiter = struct {
    max_requests: u32,
    window_seconds: u32,
    /// Only trust X-Forwarded-For / X-Real-IP when explicitly behind a reverse proxy.
    trust_proxy: bool = false,
    /// Per-instance rate limit state (optional — call `initWithAllocator` + `check` for isolated instances).
    allocator: ?std.mem.Allocator = null,
    instance_mutex: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    instance_counts: ?std.StringHashMap(InstanceBucket) = null,

    pub const InstanceBucket = struct {
        count: u32,
        window_start: i64,
    };

    const max_tracked_clients: usize = 10_000;

    pub fn init(max_requests: u32, window_seconds: u32) RateLimiter {
        return .{
            .max_requests = max_requests,
            .window_seconds = window_seconds,
            .trust_proxy = false,
        };
    }

    pub fn initWithAllocator(allocator: std.mem.Allocator, max_requests: u32, window_seconds: u32) RateLimiter {
        return .{
            .max_requests = max_requests,
            .window_seconds = window_seconds,
            .trust_proxy = false,
            .allocator = allocator,
            .instance_counts = std.StringHashMap(InstanceBucket).init(allocator),
        };
    }

    pub fn deinit(self: *RateLimiter) void {
        if (self.instance_counts) |*counts| {
            if (self.allocator) |alloc| {
                var it = counts.keyIterator();
                while (it.next()) |k| alloc.free(k.*);
            }
            counts.deinit();
            self.instance_counts = null;
        }
    }

    /// Extract the rightmost untrusted hop from `X-Forwarded-For` (cannot be spoofed by client prefix).
    fn extractClientKey(req: *Request, trust_proxy: bool) []const u8 {
        if (!trust_proxy) return "direct";
        if (req.header("X-Real-IP")) |ip| {
            const trimmed = std.mem.trim(u8, ip, " \t");
            if (trimmed.len > 0) return trimmed;
        }
        if (req.header("X-Forwarded-For")) |xff| {
            if (std.mem.lastIndexOfScalar(u8, xff, ',')) |comma| {
                const hop = std.mem.trim(u8, xff[comma + 1 ..], " \t");
                if (hop.len > 0) return hop;
            }
            const trimmed = std.mem.trim(u8, xff, " \t");
            if (trimmed.len > 0) return trimmed;
        }
        return "direct";
    }

    /// Check rate limit against this instance's isolated bucket map (fails closed when table is full).
    pub fn check(self: *RateLimiter, req: *Request, res: *Response) !bool {
        const alloc = self.allocator orelse std.heap.smp_allocator;
        const raw_key = extractClientKey(req, self.trust_proxy);
        var ts: std.c.timespec = undefined;
        const current_time: i64 = if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) == 0) @intCast(ts.sec) else 0;

        var remaining: u32 = 0;
        var limited = false;
        const limit = self.max_requests;
        const retry_after = self.window_seconds;

        while (self.instance_mutex.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.instance_mutex.store(false, .release);

        if (self.instance_counts == null) {
            self.allocator = alloc;
            self.instance_counts = std.StringHashMap(InstanceBucket).init(alloc);
        }
        const counts = &self.instance_counts.?;

        if (counts.getPtr(raw_key)) |entry| {
            const window_elapsed = current_time - entry.window_start;
            if (window_elapsed >= self.window_seconds) {
                entry.count = 1;
                entry.window_start = current_time;
                remaining = if (limit > 1) limit - 1 else 0;
            } else if (entry.count >= limit) {
                limited = true;
                remaining = 0;
            } else {
                entry.count += 1;
                remaining = limit - entry.count;
            }
        } else {
            if (counts.count() >= max_tracked_clients) {
                var to_remove: std.ArrayList([]const u8) = .empty;
                defer to_remove.deinit(alloc);
                var it = counts.iterator();
                while (it.next()) |entry| {
                    if (current_time - entry.value_ptr.window_start >= self.window_seconds) {
                        to_remove.append(alloc, entry.key_ptr.*) catch break;
                    }
                }
                for (to_remove.items) |k| {
                    if (counts.fetchRemove(k)) |kv| alloc.free(kv.key);
                }
            }
            // Fail closed if table is still at capacity instead of bypassing rate limiting.
            if (counts.count() >= max_tracked_clients) {
                limited = true;
                remaining = 0;
            } else {
                const owned_key = try alloc.dupe(u8, raw_key);
                errdefer alloc.free(owned_key);
                try counts.put(owned_key, .{
                    .count = 1,
                    .window_start = current_time,
                });
                remaining = if (limit > 1) limit - 1 else 0;
            }
        }

        var lim_buf: [24]u8 = undefined;
        var rem_buf: [24]u8 = undefined;
        const lim_str = std.fmt.bufPrint(&lim_buf, "{d}", .{limit}) catch "0";
        const rem_str = std.fmt.bufPrint(&rem_buf, "{d}", .{remaining}) catch "0";

        if (limited) {
            var retry_buf: [24]u8 = undefined;
            const retry_str = std.fmt.bufPrint(&retry_buf, "{d}", .{retry_after}) catch "60";
            _ = res.setStatus(.TooManyRequests);
            _ = try res.setHeader("Retry-After", retry_str);
            _ = res.setHeader("X-RateLimit-Limit", lim_str) catch {};
            _ = res.setHeader("X-RateLimit-Remaining", "0") catch {};
            try res.send("Rate limit exceeded");
            return false;
        }

        _ = res.setHeader("X-RateLimit-Limit", lim_str) catch {};
        _ = res.setHeader("X-RateLimit-Remaining", rem_str) catch {};
        return true;
    }

    /// Create a middleware handler for this rate limiter (isolated per distinct config key).
    pub fn createMiddleware(self: RateLimiter) MiddlewareHandler {
        const ConfigKey = struct { max_requests: u32, window_seconds: u32, trust_proxy: bool };
        const RateLimitRegistry = struct {
            var lock_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
            var active_key: ConfigKey = .{ .max_requests = 100, .window_seconds = 60, .trust_proxy = false };
            var instances: std.AutoHashMap(ConfigKey, *RateLimiter) = undefined;
            var initialized: bool = false;

            fn register(cfg: RateLimiter) void {
                while (lock_flag.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer lock_flag.store(false, .release);
                const key = ConfigKey{
                    .max_requests = cfg.max_requests,
                    .window_seconds = cfg.window_seconds,
                    .trust_proxy = cfg.trust_proxy,
                };
                active_key = key;
                if (!initialized) {
                    instances = std.AutoHashMap(ConfigKey, *RateLimiter).init(std.heap.smp_allocator);
                    initialized = true;
                }
                if (!instances.contains(key)) {
                    const inst = std.heap.smp_allocator.create(RateLimiter) catch return;
                    inst.* = RateLimiter.initWithAllocator(std.heap.smp_allocator, cfg.max_requests, cfg.window_seconds);
                    inst.trust_proxy = cfg.trust_proxy;
                    instances.put(key, inst) catch {
                        inst.deinit();
                        std.heap.smp_allocator.destroy(inst);
                    };
                }
            }

            fn getActive() ?*RateLimiter {
                while (lock_flag.swap(true, .acquire)) std.atomic.spinLoopHint();
                defer lock_flag.store(false, .release);
                if (!initialized) return null;
                return instances.get(active_key);
            }
        };

        RateLimitRegistry.register(self);

        return struct {
            fn handle(req: *Request, res: *Response) !bool {
                const limiter = RateLimitRegistry.getActive() orelse {
                    _ = res.setStatus(.TooManyRequests);
                    try res.send("Rate limit exceeded");
                    return false;
                };
                return limiter.check(req, res);
            }
        }.handle;
    }
};

/// Middleware group - Laravel-style grouped middleware
pub const MiddlewareGroup = struct {
    name: []const u8,
    middlewares: []const MiddlewareHandler,

    pub fn init(name: []const u8, middlewares: []const MiddlewareHandler) MiddlewareGroup {
        return .{
            .name = name,
            .middlewares = middlewares,
        };
    }
};

test "Middleware basic execution" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var stack = Stack.init(allocator);
    defer stack.deinit();

    // Simple middleware that adds a header
    const addHeaderMiddleware: MiddlewareHandler = struct {
        fn handle(req: *Request, res: *Response) !bool {
            _ = req;
            _ = try res.setHeader("X-Custom", "test");
            return true;
        }
    }.handle;

    try stack.use("addHeader", addHeaderMiddleware);

    var req = try Request.init(allocator, .GET, "/test");
    defer req.deinit();

    var res = try Response.init(allocator);
    defer res.deinit();

    const should_continue = try stack.execute(req, res);

    try testing.expect(should_continue);
    try testing.expect(res.headers.has("X-Custom"));
    try testing.expectEqualStrings("test", res.headers.get("X-Custom").?);
}

test "Middleware chain execution order" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var stack = Stack.init(allocator);
    defer stack.deinit();

    const middleware1: MiddlewareHandler = struct {
        fn handle(req: *Request, res: *Response) !bool {
            _ = req;
            _ = try res.setHeader("X-First", "1");
            return true;
        }
    }.handle;

    const middleware2: MiddlewareHandler = struct {
        fn handle(req: *Request, res: *Response) !bool {
            _ = req;
            _ = try res.setHeader("X-Second", "2");
            return true;
        }
    }.handle;

    try stack.use("first", middleware1);
    try stack.use("second", middleware2);

    var req = try Request.init(allocator, .GET, "/test");
    defer req.deinit();

    var res = try Response.init(allocator);
    defer res.deinit();

    const should_continue = try stack.execute(req, res);

    try testing.expect(should_continue);
    try testing.expectEqualStrings("1", res.headers.get("X-First").?);
    try testing.expectEqualStrings("2", res.headers.get("X-Second").?);
}

test "Auth middleware blocks unauthorized requests" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var req = try Request.init(allocator, .GET, "/protected");
    defer req.deinit();

    var res = try Response.init(allocator);
    defer res.deinit();

    const should_continue = try authMiddleware(req, res);

    try testing.expect(!should_continue); // Should stop execution
    try testing.expectEqual(@as(u16, 401), @intFromEnum(res.status));
}

test "Auth middleware allows authorized requests" {
    const testing = std.testing;
    const allocator = testing.allocator;

    setAuthVerifier(struct {
        fn verify(token: []const u8) bool {
            return std.mem.eql(u8, token, "token123");
        }
    }.verify);
    defer setAuthVerifier(null);

    var req = try Request.init(allocator, .GET, "/protected");
    defer req.deinit();

    try req.headers.set("Authorization", "Bearer token123");

    var res = try Response.init(allocator);
    defer res.deinit();

    const should_continue = try authMiddleware(req, res);

    try testing.expect(should_continue); // Should continue
}

test "Auth middleware rejects tokens nobody verified" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var req = try Request.init(allocator, .GET, "/protected");
    defer req.deinit();
    try req.headers.set("Authorization", "Bearer token123");

    {
        // Without a verifier every token is refused.
        var res = try Response.init(allocator);
        defer res.deinit();
        try testing.expect(!try authMiddleware(req, res));
        try testing.expectEqual(@as(u16, 401), @intFromEnum(res.status));
    }

    setAuthVerifier(struct {
        fn verify(token: []const u8) bool {
            return std.mem.eql(u8, token, "another");
        }
    }.verify);
    defer setAuthVerifier(null);

    var res = try Response.init(allocator);
    defer res.deinit();
    try testing.expect(!try authMiddleware(req, res));
    try testing.expectEqual(@as(u16, 401), @intFromEnum(res.status));
}
