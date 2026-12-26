const std = @import("std");
const Status = @import("method.zig").Status;
const Version = @import("method.zig").Version;
const Headers = @import("headers.zig").Headers;
const MimeType = @import("headers.zig").MimeType;

/// HTTP Response
pub const Response = struct {
    status: Status,
    version: Version,
    headers: Headers,
    set_cookies: std.ArrayListUnmanaged([]u8),
    body: std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !*Response {
        const res = try allocator.create(Response);
        res.* = .{
            .status = .OK,
            .version = .HTTP_1_1,
            .headers = Headers.init(allocator),
            .set_cookies = .empty,
            .body = .empty,
            .allocator = allocator,
        };
        return res;
    }

    pub fn deinit(self: *Response) void {
        self.headers.deinit();
        for (self.set_cookies.items) |c| self.allocator.free(c);
        self.set_cookies.deinit(self.allocator);
        self.body.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Set the HTTP status code
    pub fn setStatus(self: *Response, status: Status) *Response {
        self.status = status;
        return self;
    }

    /// Set a header
    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !*Response {
        try self.headers.set(name, value);
        return self;
    }

    /// Send plain text response
    pub fn send(self: *Response, text: []const u8) !void {
        _ = try self.setHeader("Content-Type", MimeType.TextPlain);
        try self.body.appendSlice(self.allocator, text);
    }

    /// Send JSON response
    /// Uses std.json for proper serialization
    pub fn json(self: *Response, value: anytype) !void {
        _ = try self.setHeader("Content-Type", MimeType.ApplicationJSON);
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, value, .{});
        defer self.allocator.free(encoded);
        try self.body.appendSlice(self.allocator, encoded);
    }

    /// Send HTML response
    pub fn html(self: *Response, content: []const u8) !void {
        _ = try self.setHeader("Content-Type", MimeType.TextHTML);
        try self.body.appendSlice(self.allocator, content);
    }

    /// Redirect to another URL
    pub fn redirect(self: *Response, location: []const u8, status: ?Status) !void {
        self.status = status orelse .Found;
        _ = try self.setHeader("Location", location);
        _ = try self.setHeader("Content-Type", "text/html");
        self.body.items.len = 0; // clear existing body
        try self.body.appendSlice(self.allocator, "<html><body>Redirecting...</body></html>");
    }

    /// Set cookie
    pub fn setCookie(self: *Response, name: []const u8, value: []const u8, options: CookieOptions) !void {
        var cookie_value = std.ArrayList(u8).empty;
        defer cookie_value.deinit(self.allocator);

        for (name) |ch| {
            if (ch <= 0x20 or ch == 0x7F or ch == ';' or ch == '=' or ch == ',') {
                return error.InvalidCookieName;
            }
        }
        for (value) |ch| {
            if (ch < 0x20 or ch == 0x7F or ch == ';' or ch == '\r' or ch == '\n') {
                return error.InvalidCookieValue;
            }
        }
        try cookie_value.print(self.allocator, "{s}={s}", .{ name, value });

        if (options.max_age) |max_age| {
            try cookie_value.print(self.allocator, "; Max-Age={d}", .{max_age});
        }

        if (options.path) |path| {
            for (path) |ch| {
                if (ch < 0x20 or ch == 0x7F or ch == ';' or ch == '\r' or ch == '\n') {
                    return error.InvalidCookieAttribute;
                }
            }
            try cookie_value.print(self.allocator, "; Path={s}", .{path});
        }

        if (options.domain) |domain| {
            for (domain) |ch| {
                if (ch <= 0x20 or ch == 0x7F or ch == ';' or ch == '\r' or ch == '\n') {
                    return error.InvalidCookieAttribute;
                }
            }
            try cookie_value.print(self.allocator, "; Domain={s}", .{domain});
        }

        if (options.secure) {
            try cookie_value.appendSlice(self.allocator, "; Secure");
        }

        if (options.http_only) {
            try cookie_value.appendSlice(self.allocator, "; HttpOnly");
        }

        if (options.same_site) |same_site| {
            try cookie_value.print(self.allocator, "; SameSite={s}", .{@tagName(same_site)});
        }

        // Preserve multiple Set-Cookie headers in insertion order instead of overwriting.
        const owned_cookie = try cookie_value.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_cookie);
        try self.set_cookies.append(self.allocator, owned_cookie);
    }

    /// Append the serialized HTTP/1.x response directly into `out` (zero intermediate copies).
    pub fn writeInto(self: *const Response, allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
        try out.ensureUnusedCapacity(allocator, 128 + self.body.items.len);

        // Status line into stack buffer
        var line_buf: [128]u8 = undefined;
        const status_line = std.fmt.bufPrint(&line_buf, "{s} {d} {s}\r\n", .{
            self.version.toString(),
            @intFromEnum(self.status),
            self.status.reasonPhrase(),
        }) catch unreachable;
        try out.appendSlice(allocator, status_line);

        // Emit Content-Length directly if not already present (no HashMap insert or heap format)
        if (!self.headers.has("content-length")) {
            var cl_buf: [48]u8 = undefined;
            const cl_line = std.fmt.bufPrint(&cl_buf, "content-length: {d}\r\n", .{self.body.items.len}) catch unreachable;
            try out.appendSlice(allocator, cl_line);
        }

        // Iterate headers directly without allocating names() or repeating toLower()
        var it = self.headers.map.iterator();
        while (it.next()) |entry| {
            try out.appendSlice(allocator, entry.key_ptr.*);
            try out.appendSlice(allocator, ": ");
            try out.appendSlice(allocator, entry.value_ptr.*);
            try out.appendSlice(allocator, "\r\n");
        }
        for (self.set_cookies.items) |cookie_hdr| {
            try out.appendSlice(allocator, "set-cookie: ");
            try out.appendSlice(allocator, cookie_hdr);
            try out.appendSlice(allocator, "\r\n");
        }

        try out.appendSlice(allocator, "\r\n");
        try out.appendSlice(allocator, self.body.items);
    }

    /// Build the complete HTTP response as bytes
    pub fn build(self: *Response) ![]u8 {
        var result: std.ArrayListUnmanaged(u8) = .empty;
        errdefer result.deinit(self.allocator);
        try self.writeInto(self.allocator, &result);
        return result.toOwnedSlice(self.allocator);
    }
};

/// Cookie options for setting cookies
pub const CookieOptions = struct {
    max_age: ?i64 = null, // Cookie lifetime in seconds
    path: ?[]const u8 = null,
    domain: ?[]const u8 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: ?SameSite = null,
};

pub const SameSite = enum {
    Strict,
    Lax,
    None,
};

test "Response basic usage" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var res = try Response.init(allocator);
    defer res.deinit();

    _ = res.setStatus(.NotFound);
    try res.send("Page not found");

    try testing.expectEqual(Status.NotFound, res.status);
    try testing.expectEqualStrings("Page not found", res.body.items);
}

test "Response JSON" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var res = try Response.init(allocator);
    defer res.deinit();

    const Data = struct { name: []const u8, age: i32 };
    const data = Data{ .name = "John", .age = 30 };
    try res.json(data);

    // Check that the response has content and proper content type
    const body_str = res.body.items;
    try testing.expect(body_str.len > 0);
    try testing.expectEqualStrings(MimeType.ApplicationJSON, res.headers.get("Content-Type").?);

    // Verify it contains the expected data
    try testing.expect(std.mem.indexOf(u8, body_str, "John") != null);
    try testing.expect(std.mem.indexOf(u8, body_str, "30") != null);
}

test "Response redirect" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var res = try Response.init(allocator);
    defer res.deinit();

    try res.redirect("/login", null);

    try testing.expectEqual(Status.Found, res.status);
    try testing.expectEqualStrings("/login", res.headers.get("Location").?);
}
