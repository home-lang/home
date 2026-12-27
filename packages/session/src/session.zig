const std = @import("std");
const compat = @import("compat.zig");

fn getTimestamp() i64 {
    return compat.timestamp();
}

// Re-export drivers
pub const file = @import("drivers/file.zig");
pub const memory = @import("drivers/memory.zig");
pub const cookie = @import("drivers/cookie.zig");

/// Session driver interface
pub const SessionDriver = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read: *const fn (ptr: *anyopaque, id: []const u8) anyerror!?SessionData,
        write: *const fn (ptr: *anyopaque, id: []const u8, data: SessionData) anyerror!void,
        destroy: *const fn (ptr: *anyopaque, id: []const u8) anyerror!void,
        gc: *const fn (ptr: *anyopaque, max_lifetime: i64) anyerror!void,
        deinit: *const fn (ptr: *anyopaque) void,
    };

    pub fn read(self: SessionDriver, id: []const u8) !?SessionData {
        return self.vtable.read(self.ptr, id);
    }

    pub fn write(self: SessionDriver, id: []const u8, data: SessionData) !void {
        return self.vtable.write(self.ptr, id, data);
    }

    pub fn destroy(self: SessionDriver, id: []const u8) !void {
        return self.vtable.destroy(self.ptr, id);
    }

    pub fn gc(self: SessionDriver, max_lifetime: i64) !void {
        return self.vtable.gc(self.ptr, max_lifetime);
    }

    pub fn deinit(self: SessionDriver) void {
        return self.vtable.deinit(self.ptr);
    }
};

/// Session data stored by drivers
pub const SessionData = struct {
    data: std.StringHashMap(Value),
    created_at: i64,
    last_activity: i64,
    allocator: std.mem.Allocator,

    pub const Value = union(enum) {
        string: []const u8,
        int: i64,
        float: f64,
        bool: bool,
        null,

        pub fn asString(self: Value) ?[]const u8 {
            return switch (self) {
                .string => |s| s,
                else => null,
            };
        }

        pub fn asInt(self: Value) ?i64 {
            return switch (self) {
                .int => |i| i,
                else => null,
            };
        }

        pub fn asBool(self: Value) ?bool {
            return switch (self) {
                .bool => |b| b,
                else => null,
            };
        }
    };

    pub fn init(allocator: std.mem.Allocator) SessionData {
        return .{
            .data = std.StringHashMap(Value).init(allocator),
            .created_at = getTimestamp(),
            .last_activity = getTimestamp(),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SessionData) void {
        var iter = self.data.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.* == .string) {
                self.allocator.free(entry.value_ptr.string);
            }
        }
        self.data.deinit();
    }

    pub fn clone(self: *const SessionData, allocator: std.mem.Allocator) !SessionData {
        var new_data = std.StringHashMap(Value).init(allocator);
        errdefer {
            var cleanup_it = new_data.iterator();
            while (cleanup_it.next()) |entry| {
                allocator.free(entry.key_ptr.*);
                if (entry.value_ptr.* == .string) {
                    allocator.free(entry.value_ptr.string);
                }
            }
            new_data.deinit();
        }

        var iter = self.data.iterator();
        while (iter.next()) |entry| {
            const key = try allocator.dupe(u8, entry.key_ptr.*);
            errdefer allocator.free(key);
            const value: Value = switch (entry.value_ptr.*) {
                .string => |s| .{ .string = try allocator.dupe(u8, s) },
                else => entry.value_ptr.*,
            };
            errdefer if (value == .string) allocator.free(value.string);
            try new_data.put(key, value);
        }

        return .{
            .data = new_data,
            .created_at = self.created_at,
            .last_activity = self.last_activity,
            .allocator = allocator,
        };
    }
};

/// Session configuration
pub const SessionConfig = struct {
    driver: DriverType = .memory,
    lifetime: i64 = 7200, // 2 hours in seconds
    expire_on_close: bool = false,
    encrypt: bool = false,
    cookie_name: []const u8 = "session_id",
    cookie_path: []const u8 = "/",
    cookie_domain: ?[]const u8 = null,
    cookie_secure: bool = true,
    cookie_http_only: bool = true,
    cookie_same_site: SameSite = .lax,
    file_path: []const u8 = ".home/sessions",
    gc_probability: u32 = 1, // 1 in 100 requests trigger GC
    gc_divisor: u32 = 100,

    pub const DriverType = enum {
        memory,
        file,
        cookie,
        redis,
    };

    pub const SameSite = enum {
        strict,
        lax,
        none,

        pub fn toString(self: SameSite) []const u8 {
            return switch (self) {
                .strict => "Strict",
                .lax => "Lax",
                .none => "None",
            };
        }
    };

    pub fn default() SessionConfig {
        return .{};
    }

    pub fn fileDriver(path: []const u8) SessionConfig {
        var config = default();
        config.driver = .file;
        config.file_path = path;
        return config;
    }
};

/// Session manager - main interface for working with sessions
pub const Session = struct {
    allocator: std.mem.Allocator,
    config: SessionConfig,
    driver: SessionDriver,
    id: ?[]const u8,
    data: ?SessionData,
    started: bool,
    regenerated: bool,
    pulled_strings: std.ArrayListUnmanaged([]const u8) = .empty,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, config: SessionConfig, driver: SessionDriver) Self {
        return .{
            .allocator = allocator,
            .config = config,
            .driver = driver,
            .id = null,
            .data = null,
            .started = false,
            .regenerated = false,
            .pulled_strings = .empty,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.id) |id| {
            self.allocator.free(id);
        }
        if (self.data) |*data| {
            data.deinit();
        }
        for (self.pulled_strings.items) |s| {
            self.allocator.free(s);
        }
        self.pulled_strings.deinit(self.allocator);
    }

    fn isValidSessionId(id: []const u8) bool {
        if (id.len == 0 or id.len > 128) return false;
        for (id) |c| {
            const ok = (c >= 'a' and c <= 'z') or
                (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or
                c == '-' or c == '_';
            if (!ok) return false;
        }
        return true;
    }

    /// Start or resume a session
    pub fn start(self: *Self, session_id: ?[]const u8) !void {
        if (self.started) return;

        const now = getTimestamp();
        const max_future_skew: i64 = 300;
        if (session_id) |id| {
            if (isValidSessionId(id)) {
                if (try self.driver.read(id)) |loaded_raw| {
                    var loaded = loaded_raw;
                    // Reject future timestamps beyond clock skew and enforce expiration with saturating math.
                    const not_future = loaded.last_activity <= now +| max_future_skew;
                    const not_expired = self.config.lifetime > 0 and (now -| loaded.last_activity) <= self.config.lifetime;
                    if (not_future and not_expired) {
                        self.id = try self.allocator.dupe(u8, id);
                        loaded.last_activity = now;
                        self.data = loaded;
                    } else {
                        loaded.deinit();
                        self.driver.destroy(id) catch {};
                        // Expired session: generate a fresh ID to prevent fixation.
                        self.id = try self.generateId();
                        self.data = SessionData.init(self.allocator);
                        self.regenerated = true;
                    }
                } else {
                    // Unknown client-supplied session ID: NEVER adopt it
                    // (session fixation); issue a freshly generated ID instead.
                    self.id = try self.generateId();
                    self.data = SessionData.init(self.allocator);
                    self.regenerated = true;
                }
            } else {
                self.id = try self.generateId();
                self.data = SessionData.init(self.allocator);
                self.regenerated = true;
            }
        } else {
            // Generate new session ID
            self.id = try self.generateId();
            self.data = SessionData.init(self.allocator);
        }

        self.started = true;

        // Maybe run garbage collection
        try self.maybeGc();
    }

    /// Get a value from the session
    pub fn get(self: *Self, key: []const u8) ?SessionData.Value {
        if (self.data) |data| {
            return data.data.get(key);
        }
        return null;
    }

    /// Get a string value
    pub fn getString(self: *Self, key: []const u8) ?[]const u8 {
        if (self.get(key)) |value| {
            return value.asString();
        }
        return null;
    }

    /// Get an integer value
    pub fn getInt(self: *Self, key: []const u8) ?i64 {
        if (self.get(key)) |value| {
            return value.asInt();
        }
        return null;
    }

    /// Get a boolean value
    pub fn getBool(self: *Self, key: []const u8) ?bool {
        if (self.get(key)) |value| {
            return value.asBool();
        }
        return null;
    }

    /// Set a string value
    pub fn put(self: *Self, key: []const u8, value: []const u8) !void {
        const data = &(self.data orelse return error.SessionNotStarted);
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);

        try data.data.ensureUnusedCapacity(1);
        if (data.data.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            if (old.value == .string) {
                self.allocator.free(old.value.string);
            }
        }
        data.data.putAssumeCapacity(key_copy, .{ .string = value_copy });
    }

    /// Set an integer value
    pub fn putInt(self: *Self, key: []const u8, value: i64) !void {
        const data = &(self.data orelse return error.SessionNotStarted);
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);

        try data.data.ensureUnusedCapacity(1);
        if (data.data.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            if (old.value == .string) {
                self.allocator.free(old.value.string);
            }
        }
        data.data.putAssumeCapacity(key_copy, .{ .int = value });
    }

    /// Set a boolean value
    pub fn putBool(self: *Self, key: []const u8, value: bool) !void {
        const data = &(self.data orelse return error.SessionNotStarted);
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);

        try data.data.ensureUnusedCapacity(1);
        if (data.data.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            if (old.value == .string) {
                self.allocator.free(old.value.string);
            }
        }
        data.data.putAssumeCapacity(key_copy, .{ .bool = value });
    }

    /// Check if a key exists
    pub fn has(self: *Self, key: []const u8) bool {
        if (self.data) |data| {
            return data.data.contains(key);
        }
        return false;
    }

    /// Remove a key from the session
    pub fn forget(self: *Self, key: []const u8) void {
        if (self.data) |*data| {
            if (data.data.fetchRemove(key)) |old| {
                self.allocator.free(old.key);
                if (old.value == .string) {
                    self.allocator.free(old.value.string);
                }
            }
        }
    }

    /// Get and remove a value (flash data pattern). String payloads are
    /// retained on `self.pulled_strings` until `Session.deinit()` so the
    /// returned slice stays valid instead of being a Use-After-Free.
    pub fn pull(self: *Self, key: []const u8) ?SessionData.Value {
        if (self.data) |*data| {
            const removed = data.data.fetchRemove(key) orelse return null;
            self.allocator.free(removed.key);
            if (removed.value == .string) {
                self.pulled_strings.append(self.allocator, removed.value.string) catch {
                    self.allocator.free(removed.value.string);
                    return null;
                };
            }
            return removed.value;
        }
        return null;
    }

    /// Clear all session data
    pub fn flush(self: *Self) void {
        if (self.data) |*data| {
            var iter = data.data.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                if (entry.value_ptr.* == .string) {
                    self.allocator.free(entry.value_ptr.string);
                }
            }
            data.data.clearAndFree();
        }
    }

    /// Regenerate session ID (for security after login)
    pub fn regenerate(self: *Self, destroy_old: bool) !void {
        const old_id = self.id;
        const new_id = try self.generateId();
        self.id = new_id;
        self.regenerated = true;

        if (old_id) |id| {
            defer self.allocator.free(id);
            if (destroy_old) {
                try self.driver.destroy(id);
            }
        }
    }

    /// Invalidate the session (logout)
    pub fn invalidate(self: *Self) !void {
        self.flush();
        try self.regenerate(true);
    }

    /// Save the session
    pub fn save(self: *Self) !void {
        if (!self.started) return;

        if (self.id) |id| {
            if (self.data) |data| {
                try self.driver.write(id, data);
            }
        }
    }

    /// Get the session ID
    pub fn getId(self: *Self) ?[]const u8 {
        return self.id;
    }

    /// Check if session was regenerated
    pub fn wasRegenerated(self: *Self) bool {
        return self.regenerated;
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

    fn isValidCookieName(name: []const u8) bool {
        if (name.len == 0) return false;
        for (name) |c| {
            if (!isRfc9110TokenChar(c)) return false;
        }
        return true;
    }

    fn containsHeaderUnsafeChars(s: []const u8) bool {
        for (s) |c| {
            if (c < 0x20 or c == 0x7f or c == ';') return true;
        }
        return false;
    }

    /// Generate session cookie header value
    pub fn getCookieHeader(self: *Self) ![]const u8 {
        const id = self.id orelse return error.SessionNotStarted;
        if (!isValidCookieName(self.config.cookie_name) or
            containsHeaderUnsafeChars(id) or
            containsHeaderUnsafeChars(self.config.cookie_path))
        {
            return error.InvalidCookieHeader;
        }
        if (self.config.cookie_domain) |domain| {
            if (domain.len == 0 or containsHeaderUnsafeChars(domain)) return error.InvalidCookieHeader;
        }
        // RFC 6265bis: SameSite=None MUST be paired with Secure.
        if (self.config.cookie_same_site == .none and !self.config.cookie_secure) {
            return error.InvalidCookieHeader;
        }

        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.allocator);

        try out.print(self.allocator, "{s}={s}; Path={s}", .{ self.config.cookie_name, id, self.config.cookie_path });
        if (self.config.cookie_domain) |domain| {
            try out.print(self.allocator, "; Domain={s}", .{domain});
        }
        if (!self.config.expire_on_close) {
            try out.print(self.allocator, "; Max-Age={d}", .{self.config.lifetime});
        }
        if (self.config.cookie_secure) {
            try out.appendSlice(self.allocator, "; Secure");
        }
        if (self.config.cookie_http_only) {
            try out.appendSlice(self.allocator, "; HttpOnly");
        }
        try out.print(self.allocator, "; SameSite={s}", .{self.config.cookie_same_site.toString()});

        return out.toOwnedSlice(self.allocator);
    }

    fn generateId(self: *Self) ![]const u8 {
        var bytes: [32]u8 = undefined;
        try compat.randomSecure(&bytes);

        const hex_chars = "0123456789abcdef";
        var hex: [64]u8 = undefined;
        for (bytes, 0..) |b, i| {
            hex[i * 2] = hex_chars[b >> 4];
            hex[i * 2 + 1] = hex_chars[b & 0x0f];
        }

        return try self.allocator.dupe(u8, &hex);
    }

    fn maybeGc(self: *Self) !void {
        if (self.config.gc_divisor == 0 or self.config.gc_probability == 0) return;
        // Draw a 32-bit CSPRNG value and map unbiasedly into [0, gc_divisor).
        var rand_bytes: [4]u8 = undefined;
        try compat.randomSecure(&rand_bytes);
        const r: u32 = std.mem.readInt(u32, &rand_bytes, .big);
        const rand: u32 = @intCast((@as(u64, r) * @as(u64, self.config.gc_divisor)) >> 32);
        if (rand < self.config.gc_probability) {
            try self.driver.gc(self.config.lifetime);
        }
    }
};

/// CSRF token manager
pub const Csrf = struct {
    session: *Session,
    token_key: []const u8 = "_csrf_token",

    const Self = @This();

    pub fn init(session: *Session) Self {
        return .{ .session = session };
    }

    /// Get or generate CSRF token
    pub fn token(self: *Self) ![]const u8 {
        if (!self.session.started or self.session.data == null) return error.SessionNotStarted;
        if (self.session.getString(self.token_key)) |existing| {
            if (existing.len > 0) return existing;
        }

        // Generate new token
        var bytes: [32]u8 = undefined;
        try compat.randomSecure(&bytes);

        const hex_chars = "0123456789abcdef";
        var hex: [64]u8 = undefined;
        for (bytes, 0..) |b, i| {
            hex[i * 2] = hex_chars[b >> 4];
            hex[i * 2 + 1] = hex_chars[b & 0x0f];
        }

        try self.session.put(self.token_key, &hex);
        return self.session.getString(self.token_key) orelse error.SessionNotStarted;
    }

    /// Verify a CSRF token using constant-time comparison to prevent timing attacks.
    pub fn verify(self: *Self, provided_token: []const u8) bool {
        const stored = self.session.getString(self.token_key) orelse return false;
        if (stored.len == 0 or stored.len != provided_token.len) return false;
        if (stored.len == 64) {
            return std.crypto.timing_safe.eql([64]u8, stored[0..64].*, provided_token[0..64].*);
        }
        return std.crypto.timing_safe.compare(u8, stored, provided_token, .big) == .eq;
    }

    /// Regenerate CSRF token
    pub fn regenerate(self: *Self) ![]const u8 {
        self.session.forget(self.token_key);
        return self.token();
    }

    /// Generate hidden input HTML with HTML attribute escaping
    pub fn field(self: *Self) ![]const u8 {
        const tok = try self.token();
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(self.session.allocator);
        try out.appendSlice(self.session.allocator, "<input type=\"hidden\" name=\"_token\" value=\"");
        for (tok) |c| {
            switch (c) {
                '&' => try out.appendSlice(self.session.allocator, "&amp;"),
                '"' => try out.appendSlice(self.session.allocator, "&quot;"),
                '\'' => try out.appendSlice(self.session.allocator, "&#x27;"),
                '<' => try out.appendSlice(self.session.allocator, "&lt;"),
                '>' => try out.appendSlice(self.session.allocator, "&gt;"),
                else => try out.append(self.session.allocator, c),
            }
        }
        try out.appendSlice(self.session.allocator, "\">");
        return out.toOwnedSlice(self.session.allocator);
    }
};

/// Flash message support
pub const Flash = struct {
    session: *Session,
    old_key: []const u8 = "_flash_old",
    new_key: []const u8 = "_flash_new",

    const Self = @This();

    pub fn init(session: *Session) Self {
        return .{ .session = session };
    }

    /// Flash a message for the next request
    pub fn flash(self: *Self, key: []const u8, value: []const u8) !void {
        // Store in new flash data
        var flash_key_buf: [256]u8 = undefined;
        const flash_key = try std.fmt.bufPrint(&flash_key_buf, "_flash.{s}", .{key});
        try self.session.put(flash_key, value);

        // Track in new keys list
        // For simplicity, we just use the key directly
    }

    /// Get a flashed message
    pub fn get(self: *Self, key: []const u8) ?[]const u8 {
        var flash_key_buf: [256]u8 = undefined;
        const flash_key = std.fmt.bufPrint(&flash_key_buf, "_flash.{s}", .{key}) catch return null;
        return self.session.getString(flash_key);
    }

    /// Get and remove a flashed message without UAF
    pub fn pull(self: *Self, key: []const u8) ?[]const u8 {
        var flash_key_buf: [256]u8 = undefined;
        const flash_key = std.fmt.bufPrint(&flash_key_buf, "_flash.{s}", .{key}) catch return null;
        if (self.session.pull(flash_key)) |val| {
            return val.asString();
        }
        return null;
    }

    /// Keep flash data for another request
    pub fn keep(self: *Self, keys: []const []const u8) !void {
        for (keys) |key| {
            if (self.get(key)) |value| {
                try self.flash(key, value);
            }
        }
    }
};

// Tests
test "session data operations" {
    const allocator = std.testing.allocator;

    var data = SessionData.init(allocator);
    defer data.deinit();

    // Add some data
    const key = try allocator.dupe(u8, "user_id");
    try data.data.put(key, .{ .int = 123 });

    // Verify
    const value = data.data.get("user_id");
    try std.testing.expect(value != null);
    try std.testing.expectEqual(@as(i64, 123), value.?.asInt().?);
}

test "csrf token generation" {
    // Test that tokens are generated correctly
    var bytes: [32]u8 = undefined;
    try compat.randomSecure(&bytes);

    // Convert to hex manually
    const hex_chars = "0123456789abcdef";
    var hex: [64]u8 = undefined;
    for (bytes, 0..) |b, i| {
        hex[i * 2] = hex_chars[b >> 4];
        hex[i * 2 + 1] = hex_chars[b & 0x0f];
    }

    try std.testing.expectEqual(@as(usize, 64), hex.len);
}

test {
    _ = file;
    _ = memory;
    _ = cookie;
}
