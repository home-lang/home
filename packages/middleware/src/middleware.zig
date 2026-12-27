const std = @import("std");

/// HTTP Request context
pub const Request = struct {
    method: Method,
    path: []const u8,
    query: ?[]const u8 = null,
    headers: std.StringHashMapUnmanaged([]const u8),
    body: ?[]const u8 = null,
    params: std.StringHashMapUnmanaged([]const u8),
    allocator: std.mem.Allocator,

    // Request metadata
    id: ?[]const u8 = null,
    start_time: i64 = 0,

    pub const Method = enum {
        GET,
        POST,
        PUT,
        DELETE,
        PATCH,
        HEAD,
        OPTIONS,

        pub fn fromString(s: []const u8) ?Method {
            const methods = std.StaticStringMap(Method).initComptime(.{
                .{ "GET", .GET },
                .{ "POST", .POST },
                .{ "PUT", .PUT },
                .{ "DELETE", .DELETE },
                .{ "PATCH", .PATCH },
                .{ "HEAD", .HEAD },
                .{ "OPTIONS", .OPTIONS },
            });
            return methods.get(s);
        }

        pub fn toString(self: Method) []const u8 {
            return switch (self) {
                .GET => "GET",
                .POST => "POST",
                .PUT => "PUT",
                .DELETE => "DELETE",
                .PATCH => "PATCH",
                .HEAD => "HEAD",
                .OPTIONS => "OPTIONS",
            };
        }
    };

    pub fn init(allocator: std.mem.Allocator) Request {
        return .{
            .method = .GET,
            .path = "/",
            .headers = .empty,
            .params = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Request) void {
        self.headers.deinit(self.allocator);
        self.params.deinit(self.allocator);
    }

    pub fn getHeader(self: *const Request, name: []const u8) ?[]const u8 {
        if (self.headers.get(name)) |v| return v;
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) return entry.value_ptr.*;
        }
        return null;
    }

    pub fn getParam(self: *const Request, name: []const u8) ?[]const u8 {
        return self.params.get(name);
    }

    pub fn isJson(self: *const Request) bool {
        const content_type = self.getHeader("Content-Type") orelse return false;
        const semi = std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len;
        const media_type = std.mem.trim(u8, content_type[0..semi], " \t");
        return std.ascii.eqlIgnoreCase(media_type, "application/json");
    }
};

/// HTTP Response context
pub const Response = struct {
    status_code: u16 = 200,
    headers: std.StringHashMapUnmanaged([]const u8),
    owned_header_values: std.ArrayListUnmanaged([]u8) = .empty,
    body: std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,
    sent: bool = false,

    pub fn init(allocator: std.mem.Allocator) Response {
        return .{
            .headers = .empty,
            .owned_header_values = .empty,
            .body = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Response) void {
        self.headers.deinit(self.allocator);
        for (self.owned_header_values.items) |v| self.allocator.free(v);
        self.owned_header_values.deinit(self.allocator);
        self.body.deinit(self.allocator);
    }

    pub fn setStatus(self: *Response, code: u16) *Response {
        self.status_code = code;
        return self;
    }

    fn isRfc9110TokenChar(c: u8) bool {
        return (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            switch (c) {
            '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
            else => false,
        };
    }

    fn isValidHeaderName(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| {
            if (!isRfc9110TokenChar(c)) return false;
        }
        return true;
    }

    fn isValidHeaderValue(value: []const u8) bool {
        for (value) |c| {
            // Reject CTLs (0x00..0x1F except HTAB 0x09, and DEL 0x7F)
            if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
        }
        return true;
    }

    pub fn getHeader(self: *const Response, name: []const u8) ?[]const u8 {
        if (self.headers.get(name)) |v| return v;
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) return entry.value_ptr.*;
        }
        return null;
    }

    pub fn removeHeader(self: *Response, name: []const u8) void {
        if (self.headers.remove(name)) return;
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) {
                _ = self.headers.remove(entry.key_ptr.*);
                return;
            }
        }
    }

    fn findExistingHeaderKey(self: *const Response, name: []const u8) ?[]const u8 {
        if (self.headers.contains(name)) return name;
        var it = self.headers.iterator();
        while (it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, name)) return entry.key_ptr.*;
        }
        return null;
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !*Response {
        if (!isValidHeaderName(name) or !isValidHeaderValue(value)) {
            return error.InvalidHeader;
        }
        if (self.findExistingHeaderKey(name)) |existing_key| {
            if (std.mem.eql(u8, existing_key, name)) {
                self.headers.getPtr(existing_key).?.* = value;
                return self;
            }
            try self.headers.ensureUnusedCapacity(self.allocator, 1);
            _ = self.headers.remove(existing_key);
            self.headers.putAssumeCapacity(name, value);
            return self;
        }
        try self.headers.put(self.allocator, name, value);
        return self;
    }

    /// Store a heap-owned copy of `value` tied to the `Response` lifetime so
    /// formatted stack buffers (e.g. ETag, RequestId, joined CORS headers)
    /// never become dangling stack pointers. Pre-reserves capacity in both
    /// containers before mutating to prevent double-free on OOM.
    pub fn setHeaderDuped(self: *Response, name: []const u8, value: []const u8) !*Response {
        if (!isValidHeaderName(name) or !isValidHeaderValue(value)) {
            return error.InvalidHeader;
        }
        try self.owned_header_values.ensureUnusedCapacity(self.allocator, 1);
        try self.headers.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, value);
        self.owned_header_values.appendAssumeCapacity(owned);
        if (self.findExistingHeaderKey(name)) |existing_key| {
            if (!std.mem.eql(u8, existing_key, name)) {
                _ = self.headers.remove(existing_key);
            }
        }
        self.headers.putAssumeCapacity(name, owned);
        return self;
    }

    pub fn setContentType(self: *Response, content_type: []const u8) !*Response {
        return self.setHeader("Content-Type", content_type);
    }

    pub fn write(self: *Response, data: []const u8) !*Response {
        try self.body.appendSlice(self.allocator, data);
        return self;
    }

    pub fn json(self: *Response, data: []const u8) !*Response {
        _ = try self.setContentType("application/json");
        return self.write(data);
    }

    pub fn html(self: *Response, data: []const u8) !*Response {
        _ = try self.setContentType("text/html; charset=utf-8");
        return self.write(data);
    }

    pub fn text(self: *Response, data: []const u8) !*Response {
        _ = try self.setContentType("text/plain; charset=utf-8");
        return self.write(data);
    }

    pub fn redirect(self: *Response, location: []const u8, permanent: bool) !*Response {
        _ = self.setStatus(if (permanent) 301 else 302);
        _ = try self.setHeader("Location", location);
        return self;
    }

    pub fn notFound(self: *Response) !*Response {
        _ = self.setStatus(404);
        return self.text("Not Found");
    }

    pub fn badRequest(self: *Response, message: []const u8) !*Response {
        _ = self.setStatus(400);
        return self.text(message);
    }

    pub fn unauthorized(self: *Response) !*Response {
        _ = self.setStatus(401);
        return self.text("Unauthorized");
    }

    pub fn forbidden(self: *Response) !*Response {
        _ = self.setStatus(403);
        return self.text("Forbidden");
    }

    pub fn internalError(self: *Response) !*Response {
        _ = self.setStatus(500);
        return self.text("Internal Server Error");
    }
};

/// Context passed through middleware chain
pub const Context = struct {
    request: *Request,
    response: *Response,
    allocator: std.mem.Allocator,
    state: std.StringHashMapUnmanaged(*anyopaque),
    aborted: bool = false,
    active_chain: ?*anyopaque = null,
    active_chain_next: ?*const fn (*anyopaque, *Context) anyerror!void = null,

    pub fn init(allocator: std.mem.Allocator, request: *Request, response: *Response) Context {
        return .{
            .request = request,
            .response = response,
            .allocator = allocator,
            .state = .empty,
        };
    }

    pub fn deinit(self: *Context) void {
        self.state.deinit(self.allocator);
    }

    pub fn set(self: *Context, key: []const u8, value: *anyopaque) !void {
        try self.state.put(self.allocator, key, value);
    }

    pub fn get(self: *Context, comptime T: type, key: []const u8) ?*T {
        const ptr = self.state.get(key) orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    pub fn abort(self: *Context) void {
        self.aborted = true;
    }

    pub fn isAborted(self: *Context) bool {
        return self.aborted;
    }
};

/// Middleware function type
pub const MiddlewareFn = *const fn (*Context, NextFn) anyerror!void;
pub const NextFn = *const fn (*Context) anyerror!void;

/// Middleware handler interface
pub const Handler = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        handle: *const fn (ptr: *anyopaque, ctx: *Context, next: NextFn) anyerror!void,
    };

    pub fn handle(self: Handler, ctx: *Context, next: NextFn) !void {
        return self.vtable.handle(self.ptr, ctx, next);
    }
};

/// Middleware pipeline
pub const Pipeline = struct {
    allocator: std.mem.Allocator,
    middlewares: std.ArrayListUnmanaged(Entry),

    const Self = @This();

    const Entry = union(enum) {
        func: MiddlewareFn,
        handler: Handler,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .middlewares = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        self.middlewares.deinit(self.allocator);
    }

    pub fn use(self: *Self, middleware: MiddlewareFn) !*Self {
        try self.middlewares.append(self.allocator, .{ .func = middleware });
        return self;
    }

    pub fn useHandler(self: *Self, handler: Handler) !*Self {
        try self.middlewares.append(self.allocator, .{ .handler = handler });
        return self;
    }

    pub fn execute(self: *Self, ctx: *Context) !void {
        var chain = Chain{
            .middlewares = self.middlewares.items,
            .index = 0,
        };
        const prev_chain = ctx.active_chain;
        const prev_next = ctx.active_chain_next;
        ctx.active_chain = &chain;
        ctx.active_chain_next = Chain.step;
        defer {
            ctx.active_chain = prev_chain;
            ctx.active_chain_next = prev_next;
        }
        try chain.next(ctx);
    }

    const Chain = struct {
        middlewares: []const Entry,
        index: usize,

        fn step(ptr: *anyopaque, ctx: *Context) anyerror!void {
            const self: *Chain = @ptrCast(@alignCast(ptr));
            try self.next(ctx);
        }

        fn next(self: *Chain, ctx: *Context) anyerror!void {
            if (ctx.isAborted()) return;
            if (self.index >= self.middlewares.len) return;

            const entry = self.middlewares[self.index];
            self.index += 1;

            const next_fn = struct {
                fn call(c: *Context) anyerror!void {
                    if (c.isAborted()) return;
                    if (c.active_chain) |chain_ptr| {
                        if (c.active_chain_next) |step_fn| {
                            try step_fn(chain_ptr, c);
                        }
                    }
                }
            }.call;

            // Only advance downstream when the middleware explicitly invokes `next(ctx)`
            // so auth guards, preflight handlers, and `Recovery` wrappers actually work.
            switch (entry) {
                .func => |middleware| try middleware(ctx, next_fn),
                .handler => |h| try h.handle(ctx, next_fn),
            }
        }
    };
};

// ============================================================================
// Built-in Middlewares
// ============================================================================

/// CORS middleware configuration
pub const CorsConfig = struct {
    allowed_origins: []const []const u8 = &.{"*"},
    allowed_methods: []const []const u8 = &.{ "GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS" },
    allowed_headers: []const []const u8 = &.{ "Content-Type", "Authorization", "X-Requested-With" },
    exposed_headers: []const []const u8 = &.{},
    allow_credentials: bool = false,
    max_age: u32 = 86400, // 24 hours

    pub fn allowAll() CorsConfig {
        return .{
            .allowed_origins = &.{"*"},
            .allow_credentials = false,
        };
    }
};

/// CORS middleware (per-pipeline instance via `handler()` or comptime `middleware(cfg)` — no global mutable state)
pub const Cors = struct {
    config: CorsConfig,

    const Self = @This();

    pub fn init(config: CorsConfig) Self {
        return .{ .config = config };
    }

    pub fn apply(self: *const Self, ctx: *Context, next: NextFn) anyerror!void {
        try applyConfig(self.config, ctx, next);
    }

    /// Returns a stateful per-pipeline `Handler` bound to this `Cors` instance.
    pub fn handler(self: *const Self) Handler {
        return .{
            .ptr = @constCast(@ptrCast(self)),
            .vtable = &handler_vtable,
        };
    }

    const handler_vtable = Handler.VTable{
        .handle = handleFn,
    };

    fn handleFn(ptr: *anyopaque, ctx: *Context, next: NextFn) anyerror!void {
        const self: *const Self = @ptrCast(@alignCast(ptr));
        try applyConfig(self.config, ctx, next);
    }

    /// Comptime-specialized `MiddlewareFn` bound to `cfg` without any shared global state.
    pub fn middleware(comptime cfg: CorsConfig) MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                try applyConfig(cfg, ctx, next);
            }
        }.handle;
    }

    fn applyConfig(cfg: CorsConfig, ctx: *Context, next: NextFn) anyerror!void {
        const req_origin = ctx.request.getHeader("Origin");
        var matched_origin: ?[]const u8 = null;
        var allow_wildcard = false;

        // Never reflect arbitrary `Origin` when `allowed_origins` contains `"*"` with
        // `allow_credentials == true` (Fetch spec forbids wildcard + credentials).
        for (cfg.allowed_origins) |allowed| {
            if (std.mem.eql(u8, allowed, "*")) {
                allow_wildcard = true;
            } else if (req_origin) |orig| {
                if (std.mem.eql(u8, allowed, orig)) {
                    matched_origin = orig;
                    break;
                }
            }
        }

        const is_pure_wildcard = allow_wildcard and !cfg.allow_credentials and cfg.allowed_origins.len == 1;
        if (!is_pure_wildcard) {
            _ = try ctx.response.setHeader("Vary", "Origin");
        }

        const origin_allowed = (matched_origin != null) or (allow_wildcard and !cfg.allow_credentials);
        const is_cors_preflight = ctx.request.method == .OPTIONS and
            req_origin != null and
            ctx.request.getHeader("Access-Control-Request-Method") != null;

        if (origin_allowed) {
            if (matched_origin) |orig| {
                _ = try ctx.response.setHeaderDuped("Access-Control-Allow-Origin", orig);
                if (cfg.allow_credentials) {
                    _ = try ctx.response.setHeader("Access-Control-Allow-Credentials", "true");
                }
            } else if (allow_wildcard and !cfg.allow_credentials) {
                _ = try ctx.response.setHeader("Access-Control-Allow-Origin", "*");
            }

            if (is_cors_preflight) {
                if (cfg.allowed_methods.len > 0) {
                    const joined = try std.mem.join(ctx.response.allocator, ", ", cfg.allowed_methods);
                    defer ctx.response.allocator.free(joined);
                    _ = try ctx.response.setHeaderDuped("Access-Control-Allow-Methods", joined);
                }
                if (cfg.allowed_headers.len > 0) {
                    const joined = try std.mem.join(ctx.response.allocator, ", ", cfg.allowed_headers);
                    defer ctx.response.allocator.free(joined);
                    _ = try ctx.response.setHeaderDuped("Access-Control-Allow-Headers", joined);
                }
                var age_buf: [24]u8 = undefined;
                const age_str = std.fmt.bufPrint(&age_buf, "{d}", .{cfg.max_age}) catch "86400";
                _ = try ctx.response.setHeaderDuped("Access-Control-Max-Age", age_str);
            } else if (cfg.exposed_headers.len > 0) {
                const joined = try std.mem.join(ctx.response.allocator, ", ", cfg.exposed_headers);
                defer ctx.response.allocator.free(joined);
                _ = try ctx.response.setHeaderDuped("Access-Control-Expose-Headers", joined);
            }
        }

        // Only intercept genuine CORS preflight requests (OPTIONS + Origin + Access-Control-Request-Method).
        if (is_cors_preflight) {
            _ = ctx.response.setStatus(if (origin_allowed) 204 else 403);
            ctx.abort();
            return;
        }

        try next(ctx);
    }
};

/// Logger middleware
pub const Logger = struct {
    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                // In real implementation, would log request details
                // For now just pass through
                try next(ctx);
            }
        }.handle;
    }
};

/// Request ID middleware
pub const RequestId = struct {
    var counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                const seq = counter.fetchAdd(1, .monotonic) + 1;
                var buf: [32]u8 = undefined;
                const id = std.fmt.bufPrint(&buf, "req-{d}", .{seq}) catch "req-unknown";

                _ = try ctx.response.setHeaderDuped("X-Request-ID", id);
                ctx.request.id = ctx.response.headers.get("X-Request-ID");

                try next(ctx);
            }
        }.handle;
    }
};

/// Security headers middleware
pub const SecurityHeaders = struct {
    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                _ = try ctx.response.setHeader("X-Content-Type-Options", "nosniff");
                _ = try ctx.response.setHeader("X-Frame-Options", "DENY");
                _ = try ctx.response.setHeader("X-XSS-Protection", "1; mode=block");
                _ = try ctx.response.setHeader("Referrer-Policy", "strict-origin-when-cross-origin");

                try next(ctx);
            }
        }.handle;
    }
};

/// Content-Type validation middleware
pub const ContentType = struct {
    pub fn requireJson() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                if (ctx.request.method != .GET and ctx.request.method != .HEAD and ctx.request.method != .OPTIONS) {
                    if (!ctx.request.isJson()) {
                        _ = try ctx.response.badRequest("Content-Type must be application/json");
                        ctx.abort();
                        return;
                    }
                }
                try next(ctx);
            }
        }.handle;
    }
};

/// Recovery middleware (panic/error handler)
pub const Recovery = struct {
    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                next(ctx) catch |err| {
                    _ = err;
                    // Discard any partial response body and stale framing/caching headers.
                    ctx.response.body.clearRetainingCapacity();
                    ctx.response.removeHeader("Content-Length");
                    ctx.response.removeHeader("Transfer-Encoding");
                    ctx.response.removeHeader("Content-Encoding");
                    ctx.response.removeHeader("ETag");
                    _ = try ctx.response.internalError();
                    return;
                };
            }
        }.handle;
    }
};

/// Timeout middleware configuration
pub const TimeoutConfig = struct {
    timeout_ms: u64 = 30000,
};

/// Method override middleware (for HTML forms that can only POST).
/// Restricts overrides to unsafe write methods (PUT/PATCH/DELETE) so POST
/// cannot be downgraded to GET/HEAD to bypass CSRF or Content-Type checks.
pub const MethodOverride = struct {
    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                if (ctx.request.method == .POST) {
                    if (ctx.request.getHeader("X-HTTP-Method-Override")) |method_str| {
                        if (Request.Method.fromString(method_str)) |method| {
                            if (method == .PUT or method == .PATCH or method == .DELETE) {
                                ctx.request.method = method;
                            }
                        }
                    }
                }
                try next(ctx);
            }
        }.handle;
    }
};

/// Compression configuration
pub const CompressionConfig = struct {
    min_size: usize = 1024, // Minimum size to compress
    level: Level = .default,

    pub const Level = enum { none, fast, default, best };
};

/// ETag middleware for caching (RFC 9110 §8.8.3 / §13.1.2)
pub const ETag = struct {
    fn ifNoneMatchMatches(header_val: []const u8, current_etag: []const u8) bool {
        const trimmed_all = std.mem.trim(u8, header_val, " \t");
        if (std.mem.eql(u8, trimmed_all, "*")) return true;

        // Parse comma-separated entity-tag list respecting quoted strings.
        var i: usize = 0;
        while (i < trimmed_all.len) {
            while (i < trimmed_all.len and (trimmed_all[i] == ' ' or trimmed_all[i] == '\t' or trimmed_all[i] == ',')) : (i += 1) {}
            if (i >= trimmed_all.len) break;

            const start = i;
            var in_quotes = false;
            while (i < trimmed_all.len) : (i += 1) {
                const c = trimmed_all[i];
                if (c == '"' and (i == start or trimmed_all[i - 1] != '\\')) {
                    in_quotes = !in_quotes;
                } else if (c == ',' and !in_quotes) {
                    break;
                }
            }
            var tag = std.mem.trim(u8, trimmed_all[start..i], " \t");
            // RFC 9110 §13.1.2 uses weak comparison for If-None-Match: strip optional `W/` prefix.
            if (std.mem.startsWith(u8, tag, "W/")) {
                tag = tag[2..];
            }
            if (std.mem.eql(u8, tag, current_etag)) return true;
        }
        return false;
    }

    pub fn middleware() MiddlewareFn {
        return struct {
            fn handle(ctx: *Context, next: NextFn) anyerror!void {
                try next(ctx);

                // Only generate ETags and return 304 for cacheable GET/HEAD 2xx responses.
                if (ctx.request.method != .GET and ctx.request.method != .HEAD) return;
                if (ctx.response.status_code < 200 or ctx.response.status_code >= 300) return;

                if (ctx.response.body.items.len > 0) {
                    var digest: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(ctx.response.body.items, &digest, .{});
                    const hex_chars = "0123456789abcdef";
                    var etag_buf: [34]u8 = undefined;
                    etag_buf[0] = '"';
                    for (digest[0..16], 0..) |b, idx| {
                        etag_buf[1 + idx * 2] = hex_chars[b >> 4];
                        etag_buf[1 + idx * 2 + 1] = hex_chars[b & 0x0f];
                    }
                    etag_buf[33] = '"';
                    const etag = etag_buf[0..34];

                    _ = try ctx.response.setHeaderDuped("ETag", etag);

                    // Check RFC 9110 If-None-Match list
                    if (ctx.request.getHeader("If-None-Match")) |client_etag| {
                        if (ifNoneMatchMatches(client_etag, etag)) {
                            _ = ctx.response.setStatus(304);
                            ctx.response.body.clearRetainingCapacity();
                        }
                    }
                }
            }
        }.handle;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "request and response" {
    const allocator = std.testing.allocator;

    var req = Request.init(allocator);
    defer req.deinit();

    req.method = .POST;
    req.path = "/api/users";

    try std.testing.expectEqual(Request.Method.POST, req.method);
    try std.testing.expectEqualStrings("/api/users", req.path);

    var resp = Response.init(allocator);
    defer resp.deinit();

    _ = resp.setStatus(201);
    _ = try resp.json("{\"id\": 1}");

    try std.testing.expectEqual(@as(u16, 201), resp.status_code);
    try std.testing.expectEqualStrings("{\"id\": 1}", resp.body.items);
}

test "context state" {
    const allocator = std.testing.allocator;

    var req = Request.init(allocator);
    defer req.deinit();

    var resp = Response.init(allocator);
    defer resp.deinit();

    var ctx = Context.init(allocator, &req, &resp);
    defer ctx.deinit();

    var user_id: u32 = 42;
    try ctx.set("user_id", &user_id);

    const retrieved = ctx.get(u32, "user_id");
    try std.testing.expect(retrieved != null);
    try std.testing.expectEqual(@as(u32, 42), retrieved.?.*);
}

test "pipeline execution" {
    const allocator = std.testing.allocator;

    var pipeline = Pipeline.init(allocator);
    defer pipeline.deinit();

    // Add middleware that sets a header
    _ = try pipeline.use(struct {
        fn handle(ctx: *Context, next: NextFn) anyerror!void {
            _ = try ctx.response.setHeader("X-Test", "middleware1");
            try next(ctx);
        }
    }.handle);

    // Add another middleware
    _ = try pipeline.use(struct {
        fn handle(ctx: *Context, next: NextFn) anyerror!void {
            _ = try ctx.response.setHeader("X-Test-2", "middleware2");
            try next(ctx);
        }
    }.handle);

    var req = Request.init(allocator);
    defer req.deinit();

    var resp = Response.init(allocator);
    defer resp.deinit();

    var ctx = Context.init(allocator, &req, &resp);
    defer ctx.deinit();

    try pipeline.execute(&ctx);

    try std.testing.expectEqualStrings("middleware1", resp.headers.get("X-Test").?);
    try std.testing.expectEqualStrings("middleware2", resp.headers.get("X-Test-2").?);
}

test "response helpers" {
    const allocator = std.testing.allocator;

    var resp = Response.init(allocator);
    defer resp.deinit();

    _ = try resp.redirect("/login", false);
    try std.testing.expectEqual(@as(u16, 302), resp.status_code);
    try std.testing.expectEqualStrings("/login", resp.headers.get("Location").?);
}

test "method from string" {
    try std.testing.expectEqual(Request.Method.GET, Request.Method.fromString("GET").?);
    try std.testing.expectEqual(Request.Method.POST, Request.Method.fromString("POST").?);
    try std.testing.expect(Request.Method.fromString("INVALID") == null);
}
