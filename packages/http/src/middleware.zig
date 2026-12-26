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

/// Built-in middleware: Authentication check
pub const authMiddleware: MiddlewareHandler = struct {
    fn handle(req: *Request, res: *Response) !bool {
        // Check for Authorization header
        if (req.header("Authorization")) |_| {
            // Token exists, proceed
            return true;
        } else {
            // No token, return 401 and stop
            _ = res.setStatus(.Unauthorized);
            try res.send("Unauthorized");
            return false; // Stop execution
        }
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

    pub fn init(max_requests: u32, window_seconds: u32) RateLimiter {
        return .{
            .max_requests = max_requests,
            .window_seconds = window_seconds,
            .trust_proxy = false,
        };
    }

    /// Create a middleware handler for this rate limiter
    pub fn createMiddleware(self: RateLimiter) MiddlewareHandler {
        const RateLimitState = struct {
            var mutex: std.Thread.Mutex = .{};
            var config: RateLimiter = undefined;
            var request_counts: std.StringHashMap(RequestCount) = undefined;
            var allocator: std.mem.Allocator = std.heap.smp_allocator;
            var initialized: bool = false;
            const max_tracked_clients: usize = 10_000;

            const RequestCount = struct {
                count: u32,
                window_start: i64,
            };

            fn init(cfg: RateLimiter, alloc: std.mem.Allocator) void {
                mutex.lock();
                defer mutex.unlock();
                config = cfg;
                if (!initialized) {
                    allocator = alloc;
                    request_counts = std.StringHashMap(RequestCount).init(alloc);
                    initialized = true;
                }
            }

            fn evictExpiredLocked(now: i64) void {
                var to_remove: std.ArrayList([]const u8) = .empty;
                defer to_remove.deinit(allocator);
                var it = request_counts.iterator();
                while (it.next()) |entry| {
                    if (now - entry.value_ptr.window_start >= config.window_seconds) {
                        to_remove.append(allocator, entry.key_ptr.*) catch break;
                    }
                }
                for (to_remove.items) |k| {
                    if (request_counts.fetchRemove(k)) |kv| {
                        allocator.free(kv.key);
                    }
                }
            }
        };

        RateLimitState.init(self, std.heap.smp_allocator);

        return struct {
            fn handle(req: *Request, res: *Response) !bool {
                // Only trust forwarding headers if explicitly configured behind a proxy;
                // otherwise bucket on a fixed direct key so callers cannot spoof arbitrary IPs.
                const raw_key = if (RateLimitState.config.trust_proxy)
                    (req.header("X-Real-IP") orelse req.header("X-Forwarded-For") orelse "direct")
                else
                    "direct";

                const current_time = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();

                var limit: u32 = 0;
                var remaining: u32 = 0;
                var limited = false;
                var retry_after: u32 = 60;

                {
                    RateLimitState.mutex.lock();
                    defer RateLimitState.mutex.unlock();

                    limit = RateLimitState.config.max_requests;
                    retry_after = RateLimitState.config.window_seconds;

                    if (RateLimitState.request_counts.getPtr(raw_key)) |entry| {
                        const window_elapsed = current_time - entry.window_start;

                        if (window_elapsed >= RateLimitState.config.window_seconds) {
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
                        if (RateLimitState.request_counts.count() >= RateLimitState.max_tracked_clients) {
                            RateLimitState.evictExpiredLocked(current_time);
                        }
                        // Dupe key into allocator-owned memory so per-request arena resets never UAF.
                        if (RateLimitState.request_counts.count() < RateLimitState.max_tracked_clients) {
                            const owned_key = RateLimitState.allocator.dupe(u8, raw_key) catch null;
                            if (owned_key) |k| {
                                RateLimitState.request_counts.put(k, .{
                                    .count = 1,
                                    .window_start = current_time,
                                }) catch {
                                    RateLimitState.allocator.free(k);
                                };
                            }
                        }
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

    var req = try Request.init(allocator, .GET, "/protected");
    defer req.deinit();

    try req.headers.set("Authorization", "Bearer token123");

    var res = try Response.init(allocator);
    defer res.deinit();

    const should_continue = try authMiddleware(req, res);

    try testing.expect(should_continue); // Should continue
}
