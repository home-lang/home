const std = @import("std");

/// HTTP methods
pub const Method = enum {
    GET,
    POST,
    PUT,
    DELETE,
    PATCH,
    HEAD,
    OPTIONS,
    ANY,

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
            .ANY => "*",
        };
    }
};

/// Route parameters extracted from URL
pub const Params = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMapUnmanaged([]const u8),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .map = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        var iter = self.map.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.deinit(self.allocator);
    }

    pub fn set(self: *Self, key: []const u8, value: []const u8) !void {
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        if (self.map.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
        try self.map.put(self.allocator, key_copy, value_copy);
    }

    pub fn get(self: *const Self, key: []const u8) ?[]const u8 {
        return self.map.get(key);
    }

    pub fn getInt(self: *const Self, key: []const u8) ?i64 {
        const value = self.get(key) orelse return null;
        return std.fmt.parseInt(i64, value, 10) catch null;
    }
};

/// Handler context
pub const Context = struct {
    method: Method,
    path: []const u8,
    params: Params,
    query: ?[]const u8 = null,
    // Internal middleware dispatch chain state (per-request, thread-safe)
    _global_middlewares: []const MiddlewareFn = &.{},
    _route_middlewares: []const MiddlewareFn = &.{},
    _middleware_idx: usize = 0,
    _final_handler: ?HandlerFn = null,

    pub fn init(allocator: std.mem.Allocator, method: Method, path: []const u8) Context {
        return .{
            .method = method,
            .path = path,
            .params = Params.init(allocator),
        };
    }

    pub fn deinit(self: *Context) void {
        self.params.deinit();
    }
};

/// Route handler function type
pub const HandlerFn = *const fn (*Context) anyerror!void;

/// Middleware function type
pub const MiddlewareFn = *const fn (*Context, HandlerFn) anyerror!void;

/// Route definition
pub const Route = struct {
    method: Method,
    pattern: []const u8,
    handler: HandlerFn,
    name: ?[]const u8 = null,
    middlewares: []const MiddlewareFn = &.{},
};

/// Pattern segment for matching
const Segment = union(enum) {
    static: []const u8,
    param: []const u8,
    wildcard: void,
};

/// Compiled route pattern
const CompiledPattern = struct {
    segments: []Segment,
    param_names: []const []const u8,
};

/// Router
pub const Router = struct {
    allocator: std.mem.Allocator,
    routes: std.ArrayListUnmanaged(StoredRoute),
    groups: std.ArrayListUnmanaged(Group),
    not_found_handler: ?HandlerFn = null,
    global_middlewares: std.ArrayListUnmanaged(MiddlewareFn),
    active_dispatches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    const Self = @This();

    const StoredRoute = struct {
        method: Method,
        pattern: []const u8,
        segments: []Segment,
        handler: HandlerFn,
        name: ?[]const u8,
        middlewares: []const MiddlewareFn,
    };

    const Group = struct {
        prefix: []const u8,
        middlewares: []const MiddlewareFn,
    };

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .routes = .empty,
            .groups = .empty,
            .global_middlewares = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.routes.items) |route| {
            self.allocator.free(route.pattern);
            self.allocator.free(route.segments);
            if (route.name) |n| self.allocator.free(n);
            if (route.middlewares.len > 0) self.allocator.free(route.middlewares);
        }
        self.routes.deinit(self.allocator);

        for (self.groups.items) |grp| {
            self.allocator.free(grp.prefix);
        }
        self.groups.deinit(self.allocator);
        self.global_middlewares.deinit(self.allocator);
    }

    /// Add global middleware
    pub fn use(self: *Self, middleware: MiddlewareFn) !void {
        if (self.active_dispatches.load(.acquire) > 0) return error.RouterBusy;
        try self.global_middlewares.append(self.allocator, middleware);
    }

    /// Register a route with optional route-specific middlewares
    pub fn addWithMiddlewares(
        self: *Self,
        method: Method,
        pattern: []const u8,
        handler: HandlerFn,
        middlewares: []const MiddlewareFn,
    ) !void {
        if (self.active_dispatches.load(.acquire) > 0) return error.RouterBusy;
        const pattern_copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(pattern_copy);
        const segments = try self.compilePattern(pattern_copy);
        errdefer self.allocator.free(segments);
        const mw_copy: []const MiddlewareFn = if (middlewares.len > 0)
            try self.allocator.dupe(MiddlewareFn, middlewares)
        else
            &.{};
        errdefer if (mw_copy.len > 0) self.allocator.free(mw_copy);

        try self.routes.append(self.allocator, .{
            .method = method,
            .pattern = pattern_copy,
            .segments = segments,
            .handler = handler,
            .name = null,
            .middlewares = mw_copy,
        });
    }

    /// Register a route
    pub fn add(self: *Self, method: Method, pattern: []const u8, handler: HandlerFn) !void {
        try self.addWithMiddlewares(method, pattern, handler, &.{});
    }

    /// Register a named route
    pub fn addNamed(self: *Self, method: Method, pattern: []const u8, handler: HandlerFn, name: []const u8) !void {
        if (self.active_dispatches.load(.acquire) > 0) return error.RouterBusy;
        const pattern_copy = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(pattern_copy);
        const segments = try self.compilePattern(pattern_copy);
        errdefer self.allocator.free(segments);
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        try self.routes.append(self.allocator, .{
            .method = method,
            .pattern = pattern_copy,
            .segments = segments,
            .handler = handler,
            .name = name_copy,
            .middlewares = &.{},
        });
    }

    // Convenience methods
    pub fn get(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.GET, pattern, handler);
    }

    pub fn post(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.POST, pattern, handler);
    }

    pub fn put(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.PUT, pattern, handler);
    }

    pub fn delete(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.DELETE, pattern, handler);
    }

    pub fn patch(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.PATCH, pattern, handler);
    }

    pub fn head(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.HEAD, pattern, handler);
    }

    pub fn options(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.OPTIONS, pattern, handler);
    }

    pub fn any(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.ANY, pattern, handler);
    }

    /// Set 404 handler
    pub fn notFound(self: *Self, handler: HandlerFn) void {
        self.not_found_handler = handler;
    }

    /// Create a route group with prefix
    pub fn group(self: *Self, prefix: []const u8) !RouteGroup {
        return RouteGroup.init(self, prefix);
    }

    /// Match a request to a route
    pub fn match(self: *Self, method: Method, path: []const u8) ?MatchResult {
        for (self.routes.items) |route| {
            if (route.method != .ANY and route.method != method) continue;

            if (self.matchPattern(route.segments, path)) |params| {
                return .{
                    .route = route,
                    .params = params,
                };
            }
        }
        return null;
    }

    fn runMiddlewareChain(ctx: *Context) anyerror!void {
        const global_len = ctx._global_middlewares.len;
        const route_len = ctx._route_middlewares.len;
        const idx = ctx._middleware_idx;

        if (idx < global_len) {
            ctx._middleware_idx = idx + 1;
            return ctx._global_middlewares[idx](ctx, runMiddlewareChain);
        }
        if (idx < global_len + route_len) {
            ctx._middleware_idx = idx + 1;
            return ctx._route_middlewares[idx - global_len](ctx, runMiddlewareChain);
        }
        if (ctx._final_handler) |handler| {
            return handler(ctx);
        }
    }

    /// Dispatch a request
    pub fn dispatch(self: *Self, ctx: *Context) !void {
        // Prevent router middleware/route slice reallocation while dispatch is active (no UAF)
        _ = self.active_dispatches.fetchAdd(1, .acquire);
        defer _ = self.active_dispatches.fetchSub(1, .release);

        // Populate ctx.query if the path includes a query string
        if (ctx.query == null) {
            if (std.mem.indexOfScalar(u8, ctx.path, '?')) |q_idx| {
                const after_q = ctx.path[q_idx + 1 ..];
                ctx.query = if (std.mem.indexOfScalar(u8, after_q, '#')) |h_idx|
                    after_q[0..h_idx]
                else
                    after_q;
            }
        }

        if (self.match(ctx.method, ctx.path)) |matched| {
            var result = matched;
            defer result.params.deinit(self.allocator);

            // Copy params to context
            for (result.params.items) |param| {
                try ctx.params.set(param.name, param.value);
            }

            // Execute global middlewares -> route/group middlewares -> handler
            ctx._global_middlewares = self.global_middlewares.items;
            ctx._route_middlewares = result.route.middlewares;
            ctx._middleware_idx = 0;
            ctx._final_handler = result.route.handler;
            defer {
                ctx._global_middlewares = &.{};
                ctx._route_middlewares = &.{};
                ctx._middleware_idx = 0;
                ctx._final_handler = null;
            }
            try runMiddlewareChain(ctx);
        } else if (self.not_found_handler) |handler| {
            ctx._global_middlewares = self.global_middlewares.items;
            ctx._route_middlewares = &.{};
            ctx._middleware_idx = 0;
            ctx._final_handler = handler;
            defer {
                ctx._global_middlewares = &.{};
                ctx._route_middlewares = &.{};
                ctx._middleware_idx = 0;
                ctx._final_handler = null;
            }
            try runMiddlewareChain(ctx);
        } else {
            return error.RouteNotFound;
        }
    }

    /// Get route by name
    pub fn getByName(self: *Self, name: []const u8) ?StoredRoute {
        for (self.routes.items) |route| {
            if (route.name) |n| {
                if (std.mem.eql(u8, n, name)) {
                    return route;
                }
            }
        }
        return null;
    }

    fn appendPercentEncodedSegment(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
        // Reject dot-segment traversal
        if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) {
            return error.InvalidParam;
        }
        const hex = "0123456789ABCDEF";
        for (value) |c| {
            const unreserved = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~';
            if (unreserved) {
                try out.append(allocator, c);
            } else {
                try out.append(allocator, '%');
                try out.append(allocator, hex[c >> 4]);
                try out.append(allocator, hex[c & 0x0F]);
            }
        }
    }

    /// Generate URL for named route
    pub fn urlFor(self: *Self, name: []const u8, params: std.StringHashMap([]const u8)) !?[]const u8 {
        const route = self.getByName(name) orelse return null;

        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);

        for (route.segments) |segment| {
            try result.append(self.allocator, '/');
            switch (segment) {
                .static => |s| try result.appendSlice(self.allocator, s),
                .param => |p| {
                    const value = params.get(p) orelse return error.MissingParam;
                    try appendPercentEncodedSegment(self.allocator, &result, value);
                },
                .wildcard => try result.append(self.allocator, '*'),
            }
        }

        if (result.items.len == 0) {
            try result.append(self.allocator, '/');
        }

        return try result.toOwnedSlice(self.allocator);
    }

    fn compilePattern(self: *Self, pattern: []const u8) ![]Segment {
        var segments: std.ArrayListUnmanaged(Segment) = .empty;
        errdefer segments.deinit(self.allocator);

        var iter = std.mem.splitScalar(u8, pattern, '/');
        while (iter.next()) |part| {
            if (part.len == 0) continue;

            if (part[0] == ':') {
                // Parameter segment
                try segments.append(self.allocator, .{ .param = part[1..] });
            } else if (std.mem.eql(u8, part, "*")) {
                // Wildcard segment
                try segments.append(self.allocator, .{ .wildcard = {} });
            } else {
                // Static segment
                try segments.append(self.allocator, .{ .static = part });
            }
        }

        return segments.toOwnedSlice(self.allocator);
    }

    const MatchParam = struct {
        name: []const u8,
        value: []const u8,
    };

    const MatchResult = struct {
        route: StoredRoute,
        params: std.ArrayListUnmanaged(MatchParam),
    };

    fn hexDigitVal(c: u8) ?u8 {
        if (c >= '0' and c <= '9') return c - '0';
        if (c >= 'a' and c <= 'f') return c - 'a' + 10;
        if (c >= 'A' and c <= 'F') return c - 'A' + 10;
        return null;
    }

    /// Reject path-traversal segments: `.`, `..`, NUL (`\0` / `%00`), encoded slashes
    /// (`%2f` / `%5c`), raw backslashes, and percent-encoded dot-segments (`%2e`, `%2e%2e`).
    fn isUnsafePathSegment(part: []const u8) bool {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return true;

        var dot_count: usize = 0;
        var decoded_len: usize = 0;
        var i: usize = 0;
        while (i < part.len) {
            const c = part[i];
            if (c == 0 or c == '\\') return true;
            if (c == '%') {
                if (i + 2 >= part.len) return true;
                const hi = hexDigitVal(part[i + 1]) orelse return true;
                const lo = hexDigitVal(part[i + 2]) orelse return true;
                const decoded: u8 = (hi << 4) | lo;
                if (decoded == 0 or decoded == '/' or decoded == '\\') return true;
                if (decoded == '.') dot_count += 1;
                decoded_len += 1;
                i += 3;
                continue;
            }
            if (c == '.') dot_count += 1;
            decoded_len += 1;
            i += 1;
        }
        // Reject if decoded segment is "." or ".."
        if (decoded_len == dot_count and (dot_count == 1 or dot_count == 2)) return true;
        return false;
    }

    fn matchSegments(
        self: *Self,
        segments: []const Segment,
        seg_idx: usize,
        parts: []const []const u8,
        part_idx: usize,
        params: *std.ArrayListUnmanaged(MatchParam),
    ) bool {
        if (seg_idx == segments.len) {
            return part_idx == parts.len;
        }

        switch (segments[seg_idx]) {
            .static => |s| {
                if (part_idx >= parts.len or !std.mem.eql(u8, s, parts[part_idx])) return false;
                return self.matchSegments(segments, seg_idx + 1, parts, part_idx + 1, params);
            },
            .param => |name| {
                if (part_idx >= parts.len) return false;
                const saved_len = params.items.len;
                params.append(self.allocator, .{ .name = name, .value = parts[part_idx] }) catch return false;
                if (self.matchSegments(segments, seg_idx + 1, parts, part_idx + 1, params)) {
                    return true;
                }
                params.items.len = saved_len;
                return false;
            },
            .wildcard => {
                // Terminal wildcard matches 0 or more remaining safe path segments
                if (seg_idx + 1 == segments.len) return true;
                // Non-terminal wildcard: try matching 0..remaining segments while matching trailing segments
                var consume: usize = part_idx;
                while (consume <= parts.len) : (consume += 1) {
                    const saved_len = params.items.len;
                    if (self.matchSegments(segments, seg_idx + 1, parts, consume, params)) {
                        return true;
                    }
                    params.items.len = saved_len;
                }
                return false;
            },
        }
    }

    fn matchPattern(self: *Self, segments: []const Segment, raw_path: []const u8) ?std.ArrayListUnmanaged(MatchParam) {
        // Strip query string and fragment before matching path segments
        var path = raw_path;
        if (std.mem.indexOfAny(u8, path, "?#")) |cut| {
            path = path[0..cut];
        }

        // Validate every path segment upfront (no NUL, backslash, dot-segments, or encoded traversal)
        var parts: std.ArrayListUnmanaged([]const u8) = .empty;
        defer parts.deinit(self.allocator);

        var path_iter = std.mem.splitScalar(u8, path, '/');
        while (path_iter.next()) |part| {
            if (part.len == 0) continue;
            if (isUnsafePathSegment(part)) return null;
            parts.append(self.allocator, part) catch return null;
        }

        var params: std.ArrayListUnmanaged(MatchParam) = .empty;
        if (self.matchSegments(segments, 0, parts.items, 0, &params)) {
            return params;
        }

        params.deinit(self.allocator);
        return null;
    }
};

/// Route group for prefixed routes
pub const RouteGroup = struct {
    router: *Router,
    prefix: []const u8,
    middlewares: std.ArrayListUnmanaged(MiddlewareFn),
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(router: *Router, prefix: []const u8) Self {
        return .{
            .router = router,
            .prefix = prefix,
            .middlewares = .empty,
            .allocator = router.allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.middlewares.deinit(self.allocator);
    }

    pub fn use(self: *Self, middleware: MiddlewareFn) !*Self {
        try self.middlewares.append(self.allocator, middleware);
        return self;
    }

    fn fullPath(self: *Self, pattern: []const u8) ![]const u8 {
        if (self.prefix.len == 0) {
            return self.allocator.dupe(u8, pattern);
        }
        const trimmed_prefix = std.mem.trimEnd(u8, self.prefix, "/");
        if (pattern.len == 0 or std.mem.eql(u8, pattern, "/")) {
            return if (trimmed_prefix.len == 0)
                self.allocator.dupe(u8, "/")
            else
                self.allocator.dupe(u8, trimmed_prefix);
        }
        const trimmed_pattern = std.mem.trimStart(u8, pattern, "/");
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ trimmed_prefix, trimmed_pattern });
    }

    pub fn add(self: *Self, method: Method, pattern: []const u8, handler: HandlerFn) !void {
        const full = try self.fullPath(pattern);
        defer self.allocator.free(full);
        try self.router.addWithMiddlewares(method, full, handler, self.middlewares.items);
    }

    pub fn get(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.GET, pattern, handler);
    }

    pub fn post(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.POST, pattern, handler);
    }

    pub fn put(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.PUT, pattern, handler);
    }

    pub fn delete(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.DELETE, pattern, handler);
    }

    pub fn patch(self: *Self, pattern: []const u8, handler: HandlerFn) !void {
        try self.add(.PATCH, pattern, handler);
    }
};

/// Resource routes (RESTful)
pub const Resource = struct {
    router: *Router,
    name: []const u8,
    prefix: []const u8,

    const Self = @This();

    pub fn init(router: *Router, name: []const u8, prefix: []const u8) Self {
        return .{
            .router = router,
            .name = name,
            .prefix = prefix,
        };
    }

    pub fn index(self: *Self, handler: HandlerFn) !void {
        const pattern = try std.fmt.allocPrint(self.router.allocator, "{s}", .{self.prefix});
        defer self.router.allocator.free(pattern);
        try self.router.get(pattern, handler);
    }

    pub fn show(self: *Self, handler: HandlerFn) !void {
        const pattern = try std.fmt.allocPrint(self.router.allocator, "{s}/:id", .{self.prefix});
        defer self.router.allocator.free(pattern);
        try self.router.get(pattern, handler);
    }

    pub fn create(self: *Self, handler: HandlerFn) !void {
        const pattern = try std.fmt.allocPrint(self.router.allocator, "{s}", .{self.prefix});
        defer self.router.allocator.free(pattern);
        try self.router.post(pattern, handler);
    }

    pub fn update(self: *Self, handler: HandlerFn) !void {
        const pattern = try std.fmt.allocPrint(self.router.allocator, "{s}/:id", .{self.prefix});
        defer self.router.allocator.free(pattern);
        try self.router.put(pattern, handler);
    }

    pub fn destroy(self: *Self, handler: HandlerFn) !void {
        const pattern = try std.fmt.allocPrint(self.router.allocator, "{s}/:id", .{self.prefix});
        defer self.router.allocator.free(pattern);
        try self.router.delete(pattern, handler);
    }
};

// Tests
test "method from string" {
    try std.testing.expectEqual(Method.GET, Method.fromString("GET").?);
    try std.testing.expectEqual(Method.POST, Method.fromString("POST").?);
    try std.testing.expect(Method.fromString("INVALID") == null);
}

test "params storage" {
    const allocator = std.testing.allocator;

    var params = Params.init(allocator);
    defer params.deinit();

    try params.set("id", "123");
    try params.set("name", "john");

    try std.testing.expectEqualStrings("123", params.get("id").?);
    try std.testing.expectEqualStrings("john", params.get("name").?);
    try std.testing.expectEqual(@as(i64, 123), params.getInt("id").?);
}

test "router basic route" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    const handler = struct {
        fn handle(_: *Context) anyerror!void {}
    }.handle;

    try router.get("/users", handler);
    try router.post("/users", handler);
    try router.get("/users/:id", handler);

    // Test matching
    const match1 = router.match(.GET, "/users");
    try std.testing.expect(match1 != null);

    const match2 = router.match(.POST, "/users");
    try std.testing.expect(match2 != null);

    var match3 = router.match(.GET, "/users/123");
    try std.testing.expect(match3 != null);
    if (match3) |*m| {
        try std.testing.expectEqual(@as(usize, 1), m.params.items.len);
        try std.testing.expectEqualStrings("id", m.params.items[0].name);
        try std.testing.expectEqualStrings("123", m.params.items[0].value);
        m.params.deinit(allocator);
    }

    // Non-matching
    const match4 = router.match(.DELETE, "/users");
    try std.testing.expect(match4 == null);

    const match5 = router.match(.GET, "/posts");
    try std.testing.expect(match5 == null);
}

test "router with params" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    const handler = struct {
        fn handle(_: *Context) anyerror!void {}
    }.handle;

    try router.get("/posts/:post_id/comments/:comment_id", handler);

    var match_result = router.match(.GET, "/posts/42/comments/7");
    try std.testing.expect(match_result != null);

    if (match_result) |*m| {
        defer m.params.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 2), m.params.items.len);

        try std.testing.expectEqualStrings("post_id", m.params.items[0].name);
        try std.testing.expectEqualStrings("42", m.params.items[0].value);

        try std.testing.expectEqualStrings("comment_id", m.params.items[1].name);
        try std.testing.expectEqualStrings("7", m.params.items[1].value);
    }
}

test "router named routes" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    const handler = struct {
        fn handle(_: *Context) anyerror!void {}
    }.handle;

    try router.addNamed(.GET, "/users/:id", handler, "user.show");

    const route = router.getByName("user.show");
    try std.testing.expect(route != null);
    try std.testing.expectEqualStrings("/users/:id", route.?.pattern);
}

test "route group" {
    const allocator = std.testing.allocator;

    var router = Router.init(allocator);
    defer router.deinit();

    const handler = struct {
        fn handle(_: *Context) anyerror!void {}
    }.handle;

    var api = try router.group("/api/v1");
    defer api.deinit();

    try api.get("/users", handler);
    try api.post("/users", handler);
    try api.get("/users/:id", handler);

    // Test matching grouped routes
    const match1 = router.match(.GET, "/api/v1/users");
    try std.testing.expect(match1 != null);

    var match2 = router.match(.GET, "/api/v1/users/123");
    try std.testing.expect(match2 != null);
    if (match2) |*m| {
        m.params.deinit(allocator);
    }

    // Non-grouped path shouldn't match
    const match3 = router.match(.GET, "/users");
    try std.testing.expect(match3 == null);
}

test "context with params" {
    const allocator = std.testing.allocator;

    var ctx = Context.init(allocator, .GET, "/users/123");
    defer ctx.deinit();

    try ctx.params.set("id", "123");
    try ctx.params.set("format", "json");

    try std.testing.expectEqualStrings("123", ctx.params.get("id").?);
    try std.testing.expectEqual(@as(i64, 123), ctx.params.getInt("id").?);
    try std.testing.expectEqualStrings("json", ctx.params.get("format").?);
}

test "router executes global and group middlewares, strips query, and encodes urlFor" {
    const allocator = std.testing.allocator;
    var router = Router.init(allocator);
    defer router.deinit();

    const State = struct {
        var order: [3]u8 = .{ 0, 0, 0 };
        var idx: usize = 0;
        fn globalMw(ctx: *Context, next: HandlerFn) anyerror!void {
            order[idx] = 'G';
            idx += 1;
            try next(ctx);
        }
        fn groupMw(ctx: *Context, next: HandlerFn) anyerror!void {
            order[idx] = 'R';
            idx += 1;
            try next(ctx);
        }
        fn handle(_: *Context) anyerror!void {
            order[idx] = 'H';
            idx += 1;
        }
    };
    State.idx = 0;

    try router.use(State.globalMw);
    var grp = try router.group("/api/");
    defer grp.deinit();
    _ = try grp.use(State.groupMw);
    try grp.get("/users/:id", State.handle);

    var ctx = Context.init(allocator, .GET, "/api/users/42?tab=profile");
    defer ctx.deinit();
    try router.dispatch(&ctx);

    try std.testing.expectEqualStrings("GRH", &State.order);
    try std.testing.expectEqualStrings("42", ctx.params.get("id").?);
    try std.testing.expectEqualStrings("tab=profile", ctx.query.?);

    try router.addNamed(.GET, "/files/:name", State.handle, "file");
    var p = std.StringHashMap([]const u8).init(allocator);
    defer p.deinit();
    try p.put("name", "../etc/passwd");
    const encoded = (try router.urlFor("file", p)).?;
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("/files/..%2Fetc%2Fpasswd", encoded);
}
