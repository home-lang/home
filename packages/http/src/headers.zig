const std = @import("std");

/// HTTP headers collection
pub const Headers = struct {
    map: std.StringHashMap([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Headers {
        return .{
            .map = std.StringHashMap([]const u8).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Headers) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.map.deinit();
    }

    /// Set a header value (case-insensitive name).
    /// Rejects names/values containing CR or LF to prevent header injection.
    pub fn set(self: *Headers, name: []const u8, value: []const u8) !void {
        // Validate: reject CRLF injection in header names and values.
        if (std.mem.indexOfAny(u8, name, "\r\n") != null) return error.InvalidHeaderName;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidHeaderValue;

        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);

        var stack_buf: [128]u8 = undefined;
        if (name.len <= stack_buf.len) {
            for (name, 0..) |c, i| stack_buf[i] = std.ascii.toLower(c);
            const lower_slice = stack_buf[0..name.len];
            if (self.map.getPtr(lower_slice)) |existing_val| {
                self.allocator.free(existing_val.*);
                existing_val.* = owned_value;
                return;
            }
            const lower_name = try self.allocator.dupe(u8, lower_slice);
            errdefer self.allocator.free(lower_name);
            try self.map.put(lower_name, owned_value);
            return;
        }

        const lower_name = try self.toLower(name);
        errdefer self.allocator.free(lower_name);

        if (self.map.fetchRemove(lower_name)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }

        try self.map.put(lower_name, owned_value);
    }

    /// Get a header value (case-insensitive name) with stack-buffered lowercasing (0 heap allocs).
    pub fn get(self: *const Headers, name: []const u8) ?[]const u8 {
        var stack_buf: [128]u8 = undefined;
        if (name.len <= stack_buf.len) {
            for (name, 0..) |c, i| stack_buf[i] = std.ascii.toLower(c);
            return self.map.get(stack_buf[0..name.len]);
        }
        const lower_name = self.toLower(name) catch return null;
        defer self.allocator.free(lower_name);
        return self.map.get(lower_name);
    }

    /// Append a value to a header, joining with ", " if it already exists.
    /// Use for multi-value headers (Set-Cookie uses separate set() calls).
    pub fn append(self: *Headers, name: []const u8, value: []const u8) !void {
        if (std.mem.indexOfAny(u8, name, "\r\n") != null) return error.InvalidHeaderName;
        if (std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidHeaderValue;

        const lower_name = try self.toLower(name);
        // If we fail anywhere below, free the just-allocated key.
        errdefer self.allocator.free(lower_name);
        if (self.map.getPtr(lower_name)) |existing_ptr| {
            const combined = try std.mem.concat(self.allocator, u8, &.{ existing_ptr.*, ", ", value });
            errdefer self.allocator.free(combined);
            const old_val = existing_ptr.*;
            existing_ptr.* = combined;
            self.allocator.free(old_val);
            self.allocator.free(lower_name);
        } else {
            const owned_value = try self.allocator.dupe(u8, value);
            errdefer self.allocator.free(owned_value);
            try self.map.put(lower_name, owned_value);
        }
    }

    /// Check if header exists (case-insensitive name)
    pub fn has(self: *const Headers, name: []const u8) bool {
        return self.get(name) != null;
    }

    /// Remove a header (case-insensitive name)
    pub fn remove(self: *Headers, name: []const u8) void {
        var stack_buf: [128]u8 = undefined;
        if (name.len <= stack_buf.len) {
            for (name, 0..) |c, i| stack_buf[i] = std.ascii.toLower(c);
            if (self.map.fetchRemove(stack_buf[0..name.len])) |old| {
                self.allocator.free(old.key);
                self.allocator.free(old.value);
            }
            return;
        }
        const lower_name = self.toLower(name) catch return;
        defer self.allocator.free(lower_name);

        if (self.map.fetchRemove(lower_name)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }
    }

    /// Get all header names
    pub fn names(self: *const Headers, allocator: std.mem.Allocator) ![][]const u8 {
        var list = std.ArrayList([]const u8).empty;
        errdefer list.deinit(allocator);

        var it = self.map.keyIterator();
        while (it.next()) |key| {
            try list.append(allocator, key.*);
        }

        return list.toOwnedSlice(allocator);
    }

    /// Convert string to lowercase for case-insensitive comparison
    fn toLower(self: *const Headers, str: []const u8) ![]u8 {
        const result = try self.allocator.alloc(u8, str.len);
        for (str, 0..) |c, i| {
            result[i] = std.ascii.toLower(c);
        }
        return result;
    }

    /// Common header name constants
    pub const ContentType = "Content-Type";
    pub const ContentLength = "Content-Length";
    pub const Accept = "Accept";
    pub const AcceptEncoding = "Accept-Encoding";
    pub const AcceptLanguage = "Accept-Language";
    pub const Authorization = "Authorization";
    pub const CacheControl = "Cache-Control";
    pub const Connection = "Connection";
    pub const Cookie = "Cookie";
    pub const Host = "Host";
    pub const Origin = "Origin";
    pub const Referer = "Referer";
    pub const UserAgent = "User-Agent";
    pub const SetCookie = "Set-Cookie";
    pub const Location = "Location";
    pub const Server = "Server";
    pub const WWWAuthenticate = "WWW-Authenticate";
    pub const AccessControlAllowOrigin = "Access-Control-Allow-Origin";
    pub const AccessControlAllowMethods = "Access-Control-Allow-Methods";
    pub const AccessControlAllowHeaders = "Access-Control-Allow-Headers";
    pub const AccessControlAllowCredentials = "Access-Control-Allow-Credentials";
};

/// Common MIME types
pub const MimeType = struct {
    pub const TextPlain = "text/plain";
    pub const TextHTML = "text/html";
    pub const TextCSS = "text/css";
    pub const TextJavaScript = "text/javascript";
    pub const ApplicationJSON = "application/json";
    pub const ApplicationXML = "application/xml";
    pub const ApplicationFormUrlEncoded = "application/x-www-form-urlencoded";
    pub const MultipartFormData = "multipart/form-data";
    pub const ApplicationOctetStream = "application/octet-stream";
    pub const ImagePNG = "image/png";
    pub const ImageJPEG = "image/jpeg";
    pub const ImageGIF = "image/gif";
    pub const ImageSVG = "image/svg+xml";
    pub const ImageWebP = "image/webp";
};

test "Headers set and get" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var headers = Headers.init(allocator);
    defer headers.deinit();

    try headers.set("Content-Type", "application/json");
    try testing.expectEqualStrings("application/json", headers.get("Content-Type").?);

    // Case insensitive
    try testing.expectEqualStrings("application/json", headers.get("content-type").?);
    try testing.expectEqualStrings("application/json", headers.get("CONTENT-TYPE").?);
}

test "Headers has and remove" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var headers = Headers.init(allocator);
    defer headers.deinit();

    try headers.set("Accept", "application/json");
    try testing.expect(headers.has("Accept"));
    try testing.expect(headers.has("accept"));

    headers.remove("Accept");
    try testing.expect(!headers.has("Accept"));
}
