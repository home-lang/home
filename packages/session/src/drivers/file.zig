const std = @import("std");
const builtin = @import("builtin");
const session = @import("../session.zig");
const compat = @import("../compat.zig");

fn getTimestamp() i64 {
    return compat.timestamp();
}

/// File-based session driver
pub const FileDriver = struct {
    allocator: std.mem.Allocator,
    path: []const u8,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        self.* = .{
            .allocator = allocator,
            .path = owned_path,
        };

        // Ensure directory exists with owner-only permissions (0700) so other
        // local users cannot list session IDs.
        const io = compat.io();
        std.Io.Dir.createDirAbsolute(io, path, if (comptime builtin.os.tag == .windows) .default_dir else .fromMode(0o700)) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        if (std.Io.Dir.openDirAbsolute(io, path, .{})) |dir| {
            defer dir.close(io);
            if (comptime builtin.os.tag != .windows) dir.setPermissions(io, .fromMode(0o700)) catch {};
        } else |_| {}

        return self;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn driver(self: *Self) session.SessionDriver {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    fn getFilePath(self: *Self, id: []const u8) ![]const u8 {
        if (id.len == 0 or id.len > 128) return error.InvalidSessionId;
        for (id) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or c == '-' or c == '_';
            if (!ok) return error.InvalidSessionId;
        }
        return std.fmt.allocPrint(self.allocator, "{s}/sess_{s}", .{ self.path, id });
    }

    fn appendEscapedField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                '\\' => try out.appendSlice(allocator, "\\\\"),
                '\n' => try out.appendSlice(allocator, "\\n"),
                '\r' => try out.appendSlice(allocator, "\\r"),
                '=' => try out.appendSlice(allocator, "\\e"),
                else => try out.append(allocator, c),
            }
        }
    }

    fn unescapeField(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 1;
                switch (s[i]) {
                    '\\' => try out.append(allocator, '\\'),
                    'n' => try out.append(allocator, '\n'),
                    'r' => try out.append(allocator, '\r'),
                    'e' => try out.append(allocator, '='),
                    else => try out.append(allocator, s[i]),
                }
            } else {
                try out.append(allocator, s[i]);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn read(ptr: *anyopaque, id: []const u8) anyerror!?session.SessionData {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const file_path = try self.getFilePath(id);
        defer self.allocator.free(file_path);

        const io = compat.io();
        const file = std.Io.Dir.openFileAbsolute(io, file_path, .{}) catch |err| {
            if (err == error.FileNotFound) return null;
            return err;
        };
        defer file.close(io);

        // Read file contents with explicit 1 MiB ceiling to prevent OOM
        const max_session_file_bytes: usize = 1024 * 1024;
        const stat = try file.stat(io);
        if (stat.size == 0) return null;
        if (stat.size > max_session_file_bytes) return error.FileTooBig;

        const size = std.math.cast(usize, stat.size) orelse return error.FileTooBig;
        const contents = try self.allocator.alloc(u8, size);
        defer self.allocator.free(contents);

        const bytes_read = try file.readPositionalAll(io, contents, 0);
        if (bytes_read != size) return error.UnexpectedEof;

        // Parse session data (simple format: key=value lines)
        var data = session.SessionData.init(self.allocator);
        errdefer data.deinit();

        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;

            // Check for metadata (`m:`) vs user data (`d:`) to prevent namespace collisions
            if (std.mem.startsWith(u8, line, "m:created_at=")) {
                data.created_at = std.fmt.parseInt(i64, line["m:created_at=".len..], 10) catch 0;
                continue;
            }
            if (std.mem.startsWith(u8, line, "m:last_activity=")) {
                data.last_activity = std.fmt.parseInt(i64, line["m:last_activity=".len..], 10) catch 0;
                continue;
            }
            if (!std.mem.startsWith(u8, line, "d:")) continue;

            // Parse key=type:value
            const payload = line[2..];
            const eq_pos = std.mem.indexOf(u8, payload, "=") orelse continue;
            const key = payload[0..eq_pos];
            const rest = payload[eq_pos + 1 ..];

            const colon_pos = std.mem.indexOf(u8, rest, ":") orelse continue;
            const type_str = rest[0..colon_pos];
            const value_str = rest[colon_pos + 1 ..];

            const key_copy = try unescapeField(self.allocator, key);
            errdefer self.allocator.free(key_copy);

            const value: session.SessionData.Value = if (std.mem.eql(u8, type_str, "s")) blk: {
                break :blk .{ .string = try unescapeField(self.allocator, value_str) };
            } else if (std.mem.eql(u8, type_str, "i")) blk: {
                break :blk .{ .int = std.fmt.parseInt(i64, value_str, 10) catch 0 };
            } else if (std.mem.eql(u8, type_str, "b")) blk: {
                break :blk .{ .bool = std.mem.eql(u8, value_str, "true") };
            } else if (std.mem.eql(u8, type_str, "f")) blk: {
                break :blk .{ .float = std.fmt.parseFloat(f64, value_str) catch 0.0 };
            } else blk: {
                break :blk .null;
            };
            errdefer if (value == .string) self.allocator.free(value.string);

            if (data.data.fetchRemove(key_copy)) |old| {
                self.allocator.free(old.key);
                if (old.value == .string) self.allocator.free(old.value.string);
            }
            try data.data.put(key_copy, value);
        }

        return data;
    }

    fn write(ptr: *anyopaque, id: []const u8, data: session.SessionData) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const file_path = try self.getFilePath(id);
        defer self.allocator.free(file_path);

        var out = std.ArrayList(u8).empty;
        defer out.deinit(self.allocator);
        try out.print(self.allocator, "m:created_at={d}\nm:last_activity={d}\n", .{ data.created_at, data.last_activity });

        var iter = data.data.iterator();
        while (iter.next()) |entry| {
            try out.appendSlice(self.allocator, "d:");
            try appendEscapedField(self.allocator, &out, entry.key_ptr.*);
            switch (entry.value_ptr.*) {
                .string => |s| {
                    try out.appendSlice(self.allocator, "=s:");
                    try appendEscapedField(self.allocator, &out, s);
                    try out.append(self.allocator, '\n');
                },
                .int => |i| try out.print(self.allocator, "=i:{d}\n", .{i}),
                .bool => |b| try out.print(self.allocator, "=b:{s}\n", .{if (b) "true" else "false"}),
                .float => |f| try out.print(self.allocator, "=f:{d}\n", .{f}),
                .null => try out.appendSlice(self.allocator, "=n:\n"),
            }
        }

        // Write atomically via a unique CSPRNG temp file with owner-only permissions (0600)
        // so concurrent writers to the same session never clobber each other's temp file.
        var rand_bytes: [8]u8 = undefined;
        compat.io().random(&rand_bytes);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.{x:0>16}.tmp", .{
            file_path,
            std.mem.readInt(u64, &rand_bytes, .big),
        });
        defer self.allocator.free(tmp_path);

        const io = compat.io();
        {
            const file = try std.Io.Dir.createFileAbsolute(io, tmp_path, .{
                .exclusive = true,
                .permissions = if (comptime builtin.os.tag == .windows) .default_file else .fromMode(0o600),
            });
            errdefer std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
            defer file.close(io);
            try file.writeStreamingAll(io, out.items);
        }
        errdefer std.Io.Dir.deleteFileAbsolute(io, tmp_path) catch {};
        try std.Io.Dir.renameAbsolute(tmp_path, file_path, io);
    }

    fn destroy(ptr: *anyopaque, id: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const file_path = try self.getFilePath(id);
        defer self.allocator.free(file_path);

        std.Io.Dir.deleteFileAbsolute(compat.io(), file_path) catch |err| {
            if (err != error.FileNotFound) return err;
        };
    }

    fn gc(ptr: *anyopaque, max_lifetime: i64) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const now = getTimestamp();
        const cutoff = now - max_lifetime;

        const io = compat.io();
        const dir = std.Io.Dir.openDirAbsolute(io, self.path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "sess_")) continue;

            const file_path = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.path, entry.name });
            defer self.allocator.free(file_path);

            const file = std.Io.Dir.openFileAbsolute(io, file_path, .{}) catch continue;
            defer file.close(io);

            const stat = file.stat(io) catch continue;
            const mtime = stat.mtime.toSeconds();

            if (mtime < cutoff) {
                std.Io.Dir.deleteFileAbsolute(io, file_path) catch {};
            }
        }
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
test "file driver init" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(compat.io(), &path_buffer);
    const path = path_buffer[0..path_len];

    const drv = try FileDriver.init(allocator, path);
    defer drv.deinit();

    try std.testing.expectEqualStrings(path, drv.path);

    var data = session.SessionData.init(allocator);
    defer data.deinit();
    const key = try allocator.dupe(u8, "user_id");
    try data.data.put(key, .{ .int = 42 });

    var driver = drv.driver();
    try driver.write("round-trip", data);
    var loaded = (try driver.read("round-trip")).?;
    defer loaded.deinit();
    try std.testing.expectEqual(@as(i64, 42), loaded.data.get("user_id").?.asInt().?);

    try driver.destroy("round-trip");
    try std.testing.expect((try driver.read("round-trip")) == null);
}
