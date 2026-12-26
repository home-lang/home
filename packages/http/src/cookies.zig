const std = @import("std");

/// HTTP Cookie handling for client and server
pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    expires: ?i64 = null,
    max_age: ?i64 = null,
    secure: bool = false,
    http_only: bool = false,
    same_site: SameSite = .None,

    pub const SameSite = enum {
        None,
        Lax,
        Strict,

        pub fn toString(self: SameSite) []const u8 {
            return switch (self) {
                .None => "None",
                .Lax => "Lax",
                .Strict => "Strict",
            };
        }
    };

    /// Parse cookie from Set-Cookie header
    pub fn parse(allocator: std.mem.Allocator, header: []const u8) !Cookie {
        var cookie = Cookie{
            .name = "",
            .value = "",
        };
        // On any error partway through parsing, free whatever we've already
        // duped so the caller doesn't have to track partial-init cleanup.
        errdefer {
            if (cookie.name.len > 0) allocator.free(cookie.name);
            if (cookie.value.len > 0) allocator.free(cookie.value);
            if (cookie.domain) |d| allocator.free(d);
            if (cookie.path) |p| allocator.free(p);
        }

        var iter = std.mem.splitScalar(u8, header, ';');

        // First part is name=value
        if (iter.next()) |first| {
            const trimmed = std.mem.trim(u8, first, " ");
            if (std.mem.indexOf(u8, trimmed, "=")) |eq_pos| {
                cookie.name = try allocator.dupe(u8, trimmed[0..eq_pos]);
                cookie.value = try allocator.dupe(u8, trimmed[eq_pos + 1 ..]);
            }
        }

        // Parse attributes
        while (iter.next()) |attr| {
            const trimmed = std.mem.trim(u8, attr, " ");

            if (std.mem.indexOf(u8, trimmed, "=")) |eq_pos| {
                const key = trimmed[0..eq_pos];
                const value = trimmed[eq_pos + 1 ..];

                if (std.ascii.eqlIgnoreCase(key, "Domain")) {
                    const duped = try allocator.dupe(u8, value);
                    if (cookie.domain) |old| allocator.free(old);
                    cookie.domain = duped;
                } else if (std.ascii.eqlIgnoreCase(key, "Path")) {
                    const duped = try allocator.dupe(u8, value);
                    if (cookie.path) |old| allocator.free(old);
                    cookie.path = duped;
                } else if (std.ascii.eqlIgnoreCase(key, "Max-Age")) {
                    cookie.max_age = std.fmt.parseInt(i64, value, 10) catch null;
                } else if (std.ascii.eqlIgnoreCase(key, "SameSite")) {
                    if (std.ascii.eqlIgnoreCase(value, "Lax")) {
                        cookie.same_site = .Lax;
                    } else if (std.ascii.eqlIgnoreCase(value, "Strict")) {
                        cookie.same_site = .Strict;
                    } else if (std.ascii.eqlIgnoreCase(value, "None")) {
                        cookie.same_site = .None;
                    }
                }
            } else {
                if (std.ascii.eqlIgnoreCase(trimmed, "Secure")) {
                    cookie.secure = true;
                } else if (std.ascii.eqlIgnoreCase(trimmed, "HttpOnly")) {
                    cookie.http_only = true;
                }
            }
        }

        return cookie;
    }

    fn hasInvalidCookieChars(s: []const u8, allow_semicolon: bool) bool {
        for (s) |c| {
            if (c == '\r' or c == '\n' or c == 0) return true;
            if (!allow_semicolon and c == ';') return true;
        }
        return false;
    }

    /// Serialize cookie to Set-Cookie header (rejects CR/LF/NUL/semicolon injection)
    pub fn toString(self: *const Cookie, allocator: std.mem.Allocator) ![]u8 {
        if (self.name.len == 0 or hasInvalidCookieChars(self.name, false) or std.mem.indexOfScalar(u8, self.name, '=') != null) {
            return error.InvalidCookieHeader;
        }
        if (hasInvalidCookieChars(self.value, false)) return error.InvalidCookieHeader;
        if (self.domain) |d| {
            if (hasInvalidCookieChars(d, false)) return error.InvalidCookieHeader;
        }
        if (self.path) |p| {
            if (hasInvalidCookieChars(p, false)) return error.InvalidCookieHeader;
        }

        var parts = std.ArrayList(u8).init(allocator);
        errdefer parts.deinit();
        const writer = parts.writer();

        try writer.print("{s}={s}", .{ self.name, self.value });

        if (self.domain) |domain| {
            try writer.print("; Domain={s}", .{domain});
        }

        if (self.path) |path| {
            try writer.print("; Path={s}", .{path});
        }

        if (self.max_age) |max_age| {
            try writer.print("; Max-Age={d}", .{max_age});
        }

        if (self.expires) |expires| {
            try writer.print("; Expires={d}", .{expires});
        }

        if (self.secure) {
            try writer.writeAll("; Secure");
        }

        if (self.http_only) {
            try writer.writeAll("; HttpOnly");
        }

        try writer.print("; SameSite={s}", .{self.same_site.toString()});

        return parts.toOwnedSlice();
    }

    pub fn deinit(self: *Cookie, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.value);
        if (self.domain) |domain| allocator.free(domain);
        if (self.path) |path| allocator.free(path);
    }
};

/// Cookie jar for managing multiple cookies
pub const CookieJar = struct {
    allocator: std.mem.Allocator,
    cookies: std.StringHashMap(Cookie),

    pub fn init(allocator: std.mem.Allocator) CookieJar {
        return .{
            .allocator = allocator,
            .cookies = std.StringHashMap(Cookie).init(allocator),
        };
    }

    pub fn deinit(self: *CookieJar) void {
        var it = self.cookies.iterator();
        while (it.next()) |entry| {
            var cookie = entry.value_ptr;
            cookie.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.cookies.deinit();
    }

    /// Add cookie to jar (frees any overwritten cookie with the same name)
    pub fn add(self: *CookieJar, cookie: Cookie) !void {
        const key = try self.allocator.dupe(u8, cookie.name);
        errdefer self.allocator.free(key);
        if (self.cookies.fetchRemove(cookie.name)) |old| {
            var old_cookie = old.value;
            old_cookie.deinit(self.allocator);
            self.allocator.free(old.key);
        }
        try self.cookies.put(key, cookie);
    }

    /// Get cookie by name
    pub fn get(self: *const CookieJar, name: []const u8) ?*const Cookie {
        return self.cookies.getPtr(name);
    }

    /// Remove cookie by name
    pub fn remove(self: *CookieJar, name: []const u8) void {
        if (self.cookies.fetchRemove(name)) |kv| {
            var cookie = kv.value;
            cookie.deinit(self.allocator);
            self.allocator.free(kv.key);
        }
    }

    /// Get all cookies for a domain and path
    pub fn getForRequest(
        self: *const CookieJar,
        domain: []const u8,
        path: []const u8,
        secure: bool,
    ) ![]Cookie {
        var result = std.ArrayList(Cookie).init(self.allocator);

        var it = self.cookies.iterator();
        while (it.next()) |entry| {
            const cookie = entry.value_ptr;

            // RFC 6265 §5.1.3 domain match: exact match or subdomain with '.' boundary
            if (cookie.domain) |raw_cookie_domain| {
                const cookie_domain = std.mem.trimStart(u8, raw_cookie_domain, ".");
                if (cookie_domain.len == 0) continue;
                const exact = std.ascii.eqlIgnoreCase(domain, cookie_domain);
                const subdomain = domain.len > cookie_domain.len and
                    domain[domain.len - cookie_domain.len - 1] == '.' and
                    std.ascii.eqlIgnoreCase(domain[domain.len - cookie_domain.len ..], cookie_domain);
                if (!exact and !subdomain) {
                    continue;
                }
            }

            // RFC 6265 §5.1.4 path match: exact match or directory boundary
            if (cookie.path) |cookie_path| {
                if (cookie_path.len > 0) {
                    if (!std.mem.startsWith(u8, path, cookie_path)) {
                        continue;
                    }
                    if (path.len > cookie_path.len and
                        cookie_path[cookie_path.len - 1] != '/' and
                        path[cookie_path.len] != '/')
                    {
                        continue;
                    }
                }
            }

            // Check secure flag
            if (cookie.secure and !secure) {
                continue;
            }

            // Check expiration
            if (cookie.max_age) |max_age| {
                if (max_age <= 0) {
                    continue;
                }
            }

            try result.append(cookie.*);
        }

        return result.toOwnedSlice();
    }

    /// Generate Cookie header value
    pub fn toCookieHeader(self: *const CookieJar, allocator: std.mem.Allocator) ![]u8 {
        var parts = std.ArrayList(u8).init(allocator);
        const writer = parts.writer();

        var first = true;
        var it = self.cookies.iterator();
        while (it.next()) |entry| {
            const cookie = entry.value_ptr;

            if (!first) {
                try writer.writeAll("; ");
            }
            first = false;

            try writer.print("{s}={s}", .{ cookie.name, cookie.value });
        }

        return parts.toOwnedSlice();
    }
};

test "Cookie parse" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const header = "session=abc123; Domain=example.com; Path=/; Secure; HttpOnly";
    var cookie = try Cookie.parse(allocator, header);
    defer cookie.deinit(allocator);

    try testing.expectEqualStrings("session", cookie.name);
    try testing.expectEqualStrings("abc123", cookie.value);
    try testing.expect(cookie.secure);
    try testing.expect(cookie.http_only);
}

test "CookieJar" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var jar = CookieJar.init(allocator);
    defer jar.deinit();

    const cookie = Cookie{
        .name = try allocator.dupe(u8, "test"),
        .value = try allocator.dupe(u8, "value"),
    };

    try jar.add(cookie);

    const retrieved = jar.get("test");
    try testing.expect(retrieved != null);
}
