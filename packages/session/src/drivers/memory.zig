const std = @import("std");
const session = @import("../session.zig");
const compat = @import("../compat.zig");

fn getTimestamp() i64 {
    return compat.timestamp();
}

/// In-memory session driver (for development/testing)
pub const MemoryDriver = struct {
    allocator: std.mem.Allocator,
    sessions: std.StringHashMap(StoredSession),
    mutex: std.Io.Mutex = .init,
    lifetime: i64 = 7200,
    max_sessions: usize = 100_000,

    const Self = @This();

    const StoredSession = struct {
        data: session.SessionData,
        expires_at: i64,
    };

    pub fn init(allocator: std.mem.Allocator) !*Self {
        return initWithOptions(allocator, 7200, 100_000);
    }

    pub fn initWithOptions(allocator: std.mem.Allocator, lifetime: i64, max_sessions: usize) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .sessions = std.StringHashMap(StoredSession).init(allocator),
            .lifetime = @max(@as(i64, 0), lifetime),
            .max_sessions = max_sessions,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        var iter = self.sessions.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var data = entry.value_ptr.data;
            data.deinit();
        }
        self.sessions.deinit();
        self.allocator.destroy(self);
    }

    pub fn driver(self: *Self) session.SessionDriver {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn read(ptr: *anyopaque, id: []const u8) anyerror!?session.SessionData {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());

        const stored = self.sessions.get(id) orelse return null;

        // Check expiration
        if (stored.expires_at < getTimestamp()) {
            // Expired, remove it
            if (self.sessions.fetchRemove(id)) |removed| {
                self.allocator.free(removed.key);
                var data = removed.value.data;
                data.deinit();
            }
            return null;
        }

        // Return an owned clone matching FileDriver/CookieDriver ownership so
        // callers cleanly own and `deinit()` the returned `SessionData`.
        return try stored.data.clone(self.allocator);
    }

    fn write(ptr: *anyopaque, id: []const u8, data: session.SessionData) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());

        if (!self.sessions.contains(id) and self.sessions.count() >= self.max_sessions) {
            self.gcLocked(self.lifetime);
            if (self.sessions.count() >= self.max_sessions) {
                return error.TooManySessions;
            }
        }

        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        var data_copy = try data.clone(self.allocator);
        errdefer data_copy.deinit();

        try self.sessions.ensureUnusedCapacity(1);
        if (self.sessions.fetchRemove(id)) |removed| {
            self.allocator.free(removed.key);
            var old_data = removed.value.data;
            old_data.deinit();
        }

        const ttl = @max(@as(i64, 0), self.lifetime);
        self.sessions.putAssumeCapacity(id_copy, .{
            .data = data_copy,
            .expires_at = getTimestamp() +| ttl,
        });
    }

    fn destroy(ptr: *anyopaque, id: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());

        if (self.sessions.fetchRemove(id)) |removed| {
            self.allocator.free(removed.key);
            var data = removed.value.data;
            data.deinit();
        }
    }

    fn gcLocked(self: *Self, max_lifetime: i64) void {
        const now = getTimestamp();
        const cutoff = now -| @max(@as(i64, 0), max_lifetime);

        // Loop in fixed-size stack batches until all expired sessions are reaped.
        while (true) {
            var expired_keys: [256][]const u8 = undefined;
            var expired_count: usize = 0;

            var iter = self.sessions.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.expires_at < now or entry.value_ptr.data.last_activity < cutoff) {
                    expired_keys[expired_count] = entry.key_ptr.*;
                    expired_count += 1;
                    if (expired_count == expired_keys.len) break;
                }
            }

            if (expired_count == 0) break;

            for (expired_keys[0..expired_count]) |key| {
                if (self.sessions.fetchRemove(key)) |removed| {
                    self.allocator.free(removed.key);
                    var data = removed.value.data;
                    data.deinit();
                }
            }
        }
    }

    fn gc(ptr: *anyopaque, max_lifetime: i64) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        self.gcLocked(max_lifetime);
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = session.SessionDriver.VTable{
        .read = read,
        .write = write,
        .destroy = destroy,
        .gc = gc,
        .deinit = deinitFn,
    };
};

// Tests
test "memory driver basic operations" {
    const allocator = std.testing.allocator;

    const drv = try MemoryDriver.init(allocator);
    defer drv.deinit();

    var d = drv.driver();

    // Create session data
    var data = session.SessionData.init(allocator);
    const key = try allocator.dupe(u8, "user_id");
    try data.data.put(key, .{ .int = 42 });

    // Write
    try d.write("test-session-id", data);
    data.deinit();

    // Read
    var read_data = try d.read("test-session-id");
    defer if (read_data) |*rd| rd.deinit();
    try std.testing.expect(read_data != null);

    const value = read_data.?.data.get("user_id");
    try std.testing.expect(value != null);
    try std.testing.expectEqual(@as(i64, 42), value.?.asInt().?);

    // Destroy
    try d.destroy("test-session-id");
    const destroyed = try d.read("test-session-id");
    try std.testing.expect(destroyed == null);
}
