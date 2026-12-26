const std = @import("std");
const builtin = @import("builtin");
const Cookie = @import("cookies.zig").Cookie;

/// Fill `buf` with cryptographically secure random bytes from the OS CSPRNG.
fn fillSecureRandom(buf: []u8) !void {
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .freebsd or builtin.os.tag == .openbsd or builtin.os.tag == .netbsd) {
        std.c.arc4random_buf(buf.ptr, buf.len);
        return;
    }
    if (comptime builtin.os.tag == .linux) {
        var filled: usize = 0;
        while (filled < buf.len) {
            const rc = std.os.linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
            const err = std.os.linux.errno(rc);
            if (err == .INTR) continue;
            if (err != .SUCCESS) return error.EntropyUnavailable;
            filled += rc;
        }
        return;
    }
    std.Io.Threaded.global_single_threaded.io().random(buf);
}

/// HTTP Session management for stateful web applications
pub const SessionManager = struct {
    allocator: std.mem.Allocator,
    sessions: std.StringHashMap(*Session),
    mutex: std.Thread.Mutex = .{},
    config: Config,

    pub const Config = struct {
        cookie_name: []const u8 = "session_id",
        timeout: i64 = 3600, // 1 hour in seconds
        secure: bool = true,
        http_only: bool = true,
        same_site: Cookie.SameSite = .Lax,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) SessionManager {
        return .{
            .allocator = allocator,
            .sessions = std.StringHashMap(*Session).init(allocator),
            .mutex = .{},
            .config = config,
        };
    }

    pub fn deinit(self: *SessionManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.release();
            self.allocator.free(entry.key_ptr.*);
        }
        self.sessions.deinit();
    }

    /// Create new session
    pub fn create(self: *SessionManager) !*Session {
        const session_id = try generateSessionId(self.allocator);
        errdefer self.allocator.free(session_id);

        const session = try self.allocator.create(Session);
        errdefer self.allocator.destroy(session);
        session.* = Session.init(self.allocator, session_id);

        const key = try self.allocator.dupe(u8, session_id);
        errdefer self.allocator.free(key);

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.sessions.put(key, session);

        return session;
    }

fn nowSecondsThreadSafe() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) == 0) {
        return @intCast(ts.sec);
    }
    return 0;
}

    /// Get session by ID (increments reference count; caller MUST call `session.release()`
    /// or prefer `withSession()` for automatic lock-scoped safety).
    pub fn get(self: *SessionManager, session_id: []const u8) ?*Session {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.sessions.get(session_id)) |session| {
            // Check if session has expired
            const now = nowSecondsThreadSafe();
            if (now - session.last_accessed > self.config.timeout) {
                // Session expired, remove it
                if (self.sessions.fetchRemove(session_id)) |kv| {
                    kv.value.release();
                    self.allocator.free(kv.key);
                }
                return null;
            }

            // Update last accessed time and retain a reference for caller
            session.last_accessed = now;
            session.retain();
            return session;
        }

        return null;
    }

    /// Execute `callback` with the session while holding the manager lock, preventing
    /// concurrent `destroy()`/`cleanup()` use-after-free.
    pub fn withSession(
        self: *SessionManager,
        session_id: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), *Session) anyerror!void,
    ) !bool {
        const session = self.get(session_id) orelse return false;
        defer session.release();
        session.lock();
        defer session.unlock();
        try callback(ctx, session);
        return true;
    }

    /// Destroy session
    pub fn destroy(self: *SessionManager, session_id: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.sessions.fetchRemove(session_id)) |kv| {
            kv.value.release();
            self.allocator.free(kv.key);
        }
    }

    /// Generate session cookie
    pub fn generateCookie(self: *SessionManager, session_id: []const u8) !Cookie {
        return Cookie{
            .name = try self.allocator.dupe(u8, self.config.cookie_name),
            .value = try self.allocator.dupe(u8, session_id),
            .max_age = self.config.timeout,
            .secure = self.config.secure,
            .http_only = self.config.http_only,
            .same_site = self.config.same_site,
            .path = try self.allocator.dupe(u8, "/"),
        };
    }

    /// Clean up expired sessions
    pub fn cleanup(self: *SessionManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const now = nowSecondsThreadSafe();
        var to_remove: std.ArrayList([]const u8) = .empty;
        defer to_remove.deinit(self.allocator);

        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            const session = entry.value_ptr.*;
            if (now - session.last_accessed > self.config.timeout) {
                to_remove.append(self.allocator, entry.key_ptr.*) catch continue;
            }
        }

        for (to_remove.items) |session_id| {
            if (self.sessions.fetchRemove(session_id)) |kv| {
                kv.value.release();
                self.allocator.free(kv.key);
            }
        }
    }
};

/// Individual session with key-value storage, reference counting, and per-session spinlock.
pub const Session = struct {
    allocator: std.mem.Allocator,
    id: []const u8,
    data: std.StringHashMap(Value),
    created_at: i64,
    last_accessed: i64,
    ref_count: std.atomic.Value(usize),
    spin_lock: std.atomic.Value(bool),

    pub const Value = union(enum) {
        String: []const u8,
        Int: i64,
        Float: f64,
        Bool: bool,
        Null: void,
    };

    pub fn init(allocator: std.mem.Allocator, id: []const u8) Session {
        const now = nowSecondsThreadSafe();
        return .{
            .allocator = allocator,
            .id = id,
            .data = std.StringHashMap(Value).init(allocator),
            .created_at = now,
            .last_accessed = now,
            .ref_count = std.atomic.Value(usize).init(1),
            .spin_lock = std.atomic.Value(bool).init(false),
        };
    }

    pub fn retain(self: *Session) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Session) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            const alloc = self.allocator;
            self.deinit();
            alloc.destroy(self);
        }
    }

    pub fn lock(self: *Session) void {
        while (self.spin_lock.swap(true, .acquire)) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn unlock(self: *Session) void {
        self.spin_lock.store(false, .release);
    }

    pub fn deinit(self: *Session) void {
        var it = self.data.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .String => |str| self.allocator.free(str),
                else => {},
            }
            self.allocator.free(entry.key_ptr.*);
        }
        self.data.deinit();
        self.allocator.free(self.id);
    }

    fn freeValue(self: *Session, val: Value) void {
        switch (val) {
            .String => |str| self.allocator.free(str),
            else => {},
        }
    }

    fn putOwned(self: *Session, key: []const u8, value: Value) !void {
        if (self.data.getPtr(key)) |existing| {
            self.freeValue(existing.*);
            existing.* = value;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.data.put(key_copy, value);
    }

    /// Set string value (frees previous value on overwrite)
    pub fn setString(self: *Session, key: []const u8, value: []const u8) !void {
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        try self.putOwned(key, .{ .String = value_copy });
    }

    /// Set int value (frees previous value on overwrite)
    pub fn setInt(self: *Session, key: []const u8, value: i64) !void {
        try self.putOwned(key, .{ .Int = value });
    }

    /// Set bool value (frees previous value on overwrite)
    pub fn setBool(self: *Session, key: []const u8, value: bool) !void {
        try self.putOwned(key, .{ .Bool = value });
    }

    /// Get value
    pub fn get(self: *const Session, key: []const u8) ?Value {
        return self.data.get(key);
    }

    /// Get string value
    pub fn getString(self: *const Session, key: []const u8) ?[]const u8 {
        if (self.data.get(key)) |value| {
            return switch (value) {
                .String => |str| str,
                else => null,
            };
        }
        return null;
    }

    /// Get int value
    pub fn getInt(self: *const Session, key: []const u8) ?i64 {
        if (self.data.get(key)) |value| {
            return switch (value) {
                .Int => |num| num,
                else => null,
            };
        }
        return null;
    }

    /// Remove value
    pub fn remove(self: *Session, key: []const u8) void {
        if (self.data.fetchRemove(key)) |kv| {
            switch (kv.value) {
                .String => |str| self.allocator.free(str),
                else => {},
            }
            self.allocator.free(kv.key);
        }
    }

    /// Clear all data
    pub fn clear(self: *Session) void {
        var it = self.data.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .String => |str| self.allocator.free(str),
                else => {},
            }
            self.allocator.free(entry.key_ptr.*);
        }
        self.data.clearAndFree();
    }
};

/// Generate cryptographically secure session ID using OS CSPRNG
fn generateSessionId(allocator: std.mem.Allocator) ![]u8 {
    var random_bytes: [32]u8 = undefined;
    try fillSecureRandom(&random_bytes);

    // Convert to hex string
    const hex_chars = "0123456789abcdef";
    const session_id = try allocator.alloc(u8, 64);
    for (random_bytes, 0..) |b, i| {
        session_id[i * 2] = hex_chars[b >> 4];
        session_id[i * 2 + 1] = hex_chars[b & 0x0F];
    }

    return session_id;
}

test "Session basic operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = SessionManager.init(allocator, .{});
    defer manager.deinit();

    // Create session
    const session = try manager.create();
    try testing.expect(session.id.len > 0);

    // Set and get values
    try session.setString("username", "alice");
    try session.setInt("user_id", 123);

    const username = session.getString("username");
    try testing.expect(username != null);
    try testing.expectEqualStrings("alice", username.?);

    const user_id = session.getInt("user_id");
    try testing.expect(user_id != null);
    try testing.expectEqual(@as(i64, 123), user_id.?);

    // Retrieve session
    const retrieved = manager.get(session.id);
    try testing.expect(retrieved != null);
    try testing.expectEqualStrings(session.id, retrieved.?.id);
}
