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
    body: std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !*Response {
        const res = try allocator.create(Response);
        res.* = .{
            .status = .OK,
            .version = .HTTP_1_1,
            .headers = Headers.init(allocator),
            .body = .empty,
            .allocator = allocator,
        };
        return res;
    }

    pub fn deinit(self: *Response) void {
        self.headers.deinit();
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
            if (ch == ';' or ch == '=' or ch == ' ' or ch == '\t') {
                return error.InvalidCookieName;
            }
        }
        try cookie_value.print(self.allocator, "{s}={s}", .{ name, value });

        if (options.max_age) |max_age| {
            try cookie_value.print(self.allocator, "; Max-Age={d}", .{max_age});
        }

        if (options.path) |path| {
            try cookie_value.print(self.allocator, "; Path={s}", .{path});
        }

        if (options.domain) |domain| {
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

        _ = try self.setHeader("Set-Cookie", cookie_value.items);
    }

    /// Build the complete HTTP response as bytes
    pub fn build(self: *Response) ![]u8 {
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(self.allocator);

        // Status line
        try result.print(self.allocator, "{s} {d} {s}\r\n", .{
            self.version.toString(),
            @intFromEnum(self.status),
            self.status.reasonPhrase(),
        });

        // Set Content-Length if not already set
        if (!self.headers.has("Content-Length")) {
            const cl_str = try std.fmt.allocPrint(
                self.allocator,
                "{d}",
                .{self.body.items.len},
            );
            defer self.allocator.free(cl_str);
            try self.headers.set("Content-Length", cl_str);
        }

        // Headers
        const names_list = try self.headers.names(self.allocator);
        defer self.allocator.free(names_list);

        for (names_list) |name| {
            if (self.headers.get(name)) |value| {
                try result.print(self.allocator, "{s}: {s}\r\n", .{ name, value });
            }
        }

        // Empty line between headers and body
        try result.appendSlice(self.allocator, "\r\n");

        // Body
        try result.appendSlice(self.allocator, self.body.items);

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
