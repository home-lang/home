const std = @import("std");
const builtin = @import("builtin");
const storage = @import("storage.zig");

const Mutex = struct {
    inner: if (builtin.link_libc and builtin.os.tag != .windows)
        std.c.pthread_mutex_t
    else
        std.atomic.Value(u32) = if (builtin.link_libc and builtin.os.tag != .windows)
        std.c.PTHREAD_MUTEX_INITIALIZER
    else
        std.atomic.Value(u32).init(0),

    pub const init: Mutex = .{};

    pub fn lock(self: *Mutex) void {
        if (builtin.link_libc and builtin.os.tag != .windows) {
            _ = std.c.pthread_mutex_lock(&self.inner);
        } else {
            var spins: usize = 0;
            while (self.inner.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
                if (spins < 64) {
                    std.atomic.spinLoopHint();
                    spins += 1;
                } else {
                    std.Thread.yield() catch std.atomic.spinLoopHint();
                }
            }
        }
    }

    pub fn unlock(self: *Mutex) void {
        if (builtin.link_libc and builtin.os.tag != .windows) {
            _ = std.c.pthread_mutex_unlock(&self.inner);
        } else {
            self.inner.store(0, .release);
        }
    }
};

/// Unix timestamp used by the in-memory file metadata.
fn getTimestamp() i64 {
    return std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toSeconds();
}

/// In-memory storage driver (useful for testing, mutex-protected)
pub const MemoryDriver = struct {
    allocator: std.mem.Allocator,
    files: std.StringHashMap(FileEntry),
    directories: std.StringHashMap(void),
    visibility_map: std.StringHashMap(storage.Visibility),
    mutex: Mutex,

    const Self = @This();

    const FileEntry = struct {
        contents: []const u8,
        created_at: i64,
        modified_at: i64,
    };

    pub fn init(allocator: std.mem.Allocator) !*Self {
        const self = try allocator.create(Self);
        self.* = .{
            .allocator = allocator,
            .files = std.StringHashMap(FileEntry).init(allocator),
            .directories = std.StringHashMap(void).init(allocator),
            .visibility_map = std.StringHashMap(storage.Visibility).init(allocator),
            .mutex = .init,
        };
        return self;
    }

    pub fn deinit(self: *Self) void {
        // Free all stored content
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.contents);
        }
        self.files.deinit();

        // Free directory paths
        var dir_it = self.directories.keyIterator();
        while (dir_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.directories.deinit();

        // Free visibility map keys
        var vis_it = self.visibility_map.keyIterator();
        while (vis_it.next()) |key| {
            self.allocator.free(key.*);
        }
        self.visibility_map.deinit();

        self.allocator.destroy(self);
    }

    /// Get the StorageDriver interface
    pub fn driver(self: *Self) storage.StorageDriver {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    // VTable implementations

    fn putLocked(self: *Self, path: []const u8, contents: []const u8) !void {
        const now = getTimestamp();

        // Allocate & reserve BEFORE removing any existing entry so OOM never loses data
        // and self-referential slices (e.g. copy) never UAF.
        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);

        const contents_copy = try self.allocator.dupe(u8, contents);
        errdefer self.allocator.free(contents_copy);

        try self.files.ensureUnusedCapacity(1);

        if (self.files.fetchRemove(path)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.contents);
        }

        self.files.putAssumeCapacity(path_copy, .{
            .contents = contents_copy,
            .created_at = now,
            .modified_at = now,
        });

        // Ensure parent directories exist
        var dir_path = storage.Path.dirname(path);
        while (dir_path.len > 0) {
            if (!self.directories.contains(dir_path)) {
                const dir_copy = try self.allocator.dupe(u8, dir_path);
                errdefer self.allocator.free(dir_copy);
                try self.directories.put(dir_copy, {});
            }
            dir_path = storage.Path.dirname(dir_path);
        }
    }

    fn deleteLocked(self: *Self, path: []const u8) bool {
        if (self.visibility_map.fetchRemove(path)) |vis_removed| {
            self.allocator.free(vis_removed.key);
        }
        if (self.files.fetchRemove(path)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.contents);
            return true;
        }
        return false;
    }

    fn copyLocked(self: *Self, source: []const u8, dest: []const u8) !void {
        const entry = self.files.get(source) orelse return error.FileNotFound;
        if (std.mem.eql(u8, source, dest)) return;

        try self.putLocked(dest, entry.contents);

        // Copy visibility if set (allocate & reserve before removing old key)
        if (self.visibility_map.get(source)) |vis| {
            const dest_copy = try self.allocator.dupe(u8, dest);
            errdefer self.allocator.free(dest_copy);
            try self.visibility_map.ensureUnusedCapacity(1);
            if (self.visibility_map.fetchRemove(dest)) |old| {
                self.allocator.free(old.key);
            }
            self.visibility_map.putAssumeCapacity(dest_copy, vis);
        }
    }

    fn put(ptr: *anyopaque, path: []const u8, contents: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.putLocked(path, contents);
    }

    fn get(ptr: *anyopaque, path: []const u8) anyerror!?[]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.files.get(path) orelse return null;
        return try self.allocator.dupe(u8, entry.contents);
    }

    fn exists(ptr: *anyopaque, path: []const u8) bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.files.contains(path);
    }

    fn deleteFn(ptr: *anyopaque, path: []const u8) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.deleteLocked(path);
    }

    fn copy(ptr: *anyopaque, source: []const u8, dest: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.copyLocked(source, dest);
    }

    fn move(ptr: *anyopaque, source: []const u8, dest: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.files.contains(source)) return error.FileNotFound;
        if (std.mem.eql(u8, source, dest)) return;
        try self.copyLocked(source, dest);
        _ = self.deleteLocked(source);
    }

    fn size(ptr: *anyopaque, path: []const u8) anyerror!u64 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.files.get(path) orelse return error.FileNotFound;
        return entry.contents.len;
    }

    fn lastModified(ptr: *anyopaque, path: []const u8) anyerror!i64 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.files.get(path) orelse return error.FileNotFound;
        return entry.modified_at;
    }

    fn metadata(ptr: *anyopaque, path: []const u8) anyerror!storage.FileMetadata {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.files.get(path) orelse return error.FileNotFound;

        const mime = if (storage.Path.extension(path)) |ext|
            storage.MimeType.fromExtension(ext)
        else
            "application/octet-stream";

        const visibility = self.visibility_map.get(path) orelse .private;

        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        const mime_copy = try self.allocator.dupe(u8, mime);

        return storage.FileMetadata{
            .path = path_copy,
            .size = entry.contents.len,
            .last_modified = entry.modified_at,
            .mime_type = mime_copy,
            .visibility = visibility,
            .allocator = self.allocator,
        };
    }

    fn url(ptr: *anyopaque, path: []const u8) anyerror![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));

        const prefix = "memory://";
        const result = try self.allocator.alloc(u8, prefix.len + path.len);
        @memcpy(result[0..prefix.len], prefix);
        @memcpy(result[prefix.len..], path);

        return result;
    }

    fn temporaryUrl(ptr: *anyopaque, path: []const u8, expiration: i64) anyerror![]const u8 {
        const self: *Self = @ptrCast(@alignCast(ptr));
        _ = expiration;

        const prefix = "memory://";
        const suffix = "?temp=true";
        const result = try self.allocator.alloc(u8, prefix.len + path.len + suffix.len);
        @memcpy(result[0..prefix.len], prefix);
        @memcpy(result[prefix.len .. prefix.len + path.len], path);
        @memcpy(result[prefix.len + path.len ..], suffix);

        return result;
    }

    fn setVisibility(ptr: *anyopaque, path: []const u8, visibility: storage.Visibility) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.files.contains(path)) {
            return error.FileNotFound;
        }

        const path_copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(path_copy);
        try self.visibility_map.ensureUnusedCapacity(1);

        if (self.visibility_map.fetchRemove(path)) |removed| {
            self.allocator.free(removed.key);
        }

        self.visibility_map.putAssumeCapacity(path_copy, visibility);
    }

    fn getVisibility(ptr: *anyopaque, path: []const u8) anyerror!storage.Visibility {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.files.contains(path)) {
            return error.FileNotFound;
        }

        return self.visibility_map.get(path) orelse .private;
    }

    fn makeDirectory(ptr: *anyopaque, path: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.directories.contains(path)) {
            const path_copy = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(path_copy);
            try self.directories.put(path_copy, {});
        }
    }

    fn deleteDirectory(ptr: *anyopaque, path: []const u8) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        const trimmed = std.mem.trimEnd(u8, path, "/");

        // Collect file keys under this directory
        var keys_to_delete: std.ArrayList([]const u8) = .empty;
        defer keys_to_delete.deinit(self.allocator);

        var it = self.files.keyIterator();
        while (it.next()) |key| {
            const is_child = std.mem.startsWith(u8, key.*, trimmed) and
                (trimmed.len == 0 or (key.*.len > trimmed.len and key.*[trimmed.len] == '/'));
            if (is_child) {
                try keys_to_delete.append(self.allocator, key.*);
            }
        }

        for (keys_to_delete.items) |key| {
            _ = self.deleteLocked(key);
        }

        // Remove the directory itself AND all nested subdirectories under it
        var dirs_to_delete: std.ArrayList([]const u8) = .empty;
        defer dirs_to_delete.deinit(self.allocator);
        var dir_it = self.directories.keyIterator();
        while (dir_it.next()) |dkey| {
            const is_self_or_sub = std.mem.eql(u8, dkey.*, path) or
                std.mem.eql(u8, dkey.*, trimmed) or
                (std.mem.startsWith(u8, dkey.*, trimmed) and
                (trimmed.len == 0 or (dkey.*.len > trimmed.len and dkey.*[trimmed.len] == '/')));
            if (is_self_or_sub) {
                try dirs_to_delete.append(self.allocator, dkey.*);
            }
        }
        for (dirs_to_delete.items) |dkey| {
            if (self.directories.fetchRemove(dkey)) |removed| {
                self.allocator.free(removed.key);
            }
        }
    }

    fn listContents(ptr: *anyopaque, path: []const u8, recursive: bool) anyerror![]storage.DirectoryEntry {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.mutex.lock();
        defer self.mutex.unlock();

        var entries: std.ArrayList(storage.DirectoryEntry) = .empty;
        errdefer {
            for (entries.items) |e| self.allocator.free(e.path);
            entries.deinit(self.allocator);
        }

        const prefix = if (path.len > 0 and !std.mem.endsWith(u8, path, "/"))
            try std.fmt.allocPrint(self.allocator, "{s}/", .{path})
        else
            try self.allocator.dupe(u8, path);
        defer self.allocator.free(prefix);

        // Add files (no 1024-entry truncation)
        var file_it = self.files.iterator();
        while (file_it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (!std.mem.startsWith(u8, key, prefix)) continue;

            const relative = key[prefix.len..];
            if (!recursive and std.mem.indexOf(u8, relative, "/") != null) continue;

            const path_copy = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(path_copy);
            try entries.append(self.allocator, .{
                .path = path_copy,
                .is_directory = false,
                .size = entry.value_ptr.contents.len,
                .last_modified = entry.value_ptr.modified_at,
            });
        }

        // Add directories
        var dir_it = self.directories.keyIterator();
        while (dir_it.next()) |key| {
            if (!std.mem.startsWith(u8, key.*, prefix)) continue;

            const relative = key.*[prefix.len..];
            if (!recursive and std.mem.indexOf(u8, relative, "/") != null) continue;

            const path_copy = try self.allocator.dupe(u8, key.*);
            errdefer self.allocator.free(path_copy);
            try entries.append(self.allocator, .{
                .path = path_copy,
                .is_directory = true,
                .size = 0,
                .last_modified = 0,
            });
        }

        return entries.toOwnedSlice(self.allocator);
    }

    fn deinitFn(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    const vtable = storage.StorageDriver.VTable{
        .put = put,
        .get = get,
        .exists = exists,
        .delete = deleteFn,
        .copy = copy,
        .move = move,
        .size = size,
        .lastModified = lastModified,
        .metadata = metadata,
        .url = url,
        .temporaryUrl = temporaryUrl,
        .setVisibility = setVisibility,
        .getVisibility = getVisibility,
        .makeDirectory = makeDirectory,
        .deleteDirectory = deleteDirectory,
        .listContents = listContents,
        .deinit = deinitFn,
    };
};

// Tests
test "memory driver basic operations" {
    const allocator = std.testing.allocator;

    const drv = try MemoryDriver.init(allocator);
    defer drv.deinit();

    var d = drv.driver();

    // Put a file
    try d.put("test.txt", "Hello, Memory!");

    // Check exists
    try std.testing.expect(d.exists("test.txt"));
    try std.testing.expect(!d.exists("nonexistent.txt"));

    // Get the file
    const contents = try d.get("test.txt") orelse unreachable;
    defer allocator.free(contents);

    try std.testing.expectEqualStrings("Hello, Memory!", contents);

    // Get size
    const file_size = try d.size("test.txt");
    try std.testing.expectEqual(@as(u64, 14), file_size);

    // Delete
    const deleted = try d.delete("test.txt");
    try std.testing.expect(deleted);
    try std.testing.expect(!d.exists("test.txt"));
}

test "memory driver copy and move" {
    const allocator = std.testing.allocator;

    const drv = try MemoryDriver.init(allocator);
    defer drv.deinit();

    var d = drv.driver();

    // Put original
    try d.put("original.txt", "Original content");

    // Copy
    try d.copy("original.txt", "copy.txt");
    try std.testing.expect(d.exists("original.txt"));
    try std.testing.expect(d.exists("copy.txt"));

    // Move
    try d.move("original.txt", "moved.txt");
    try std.testing.expect(!d.exists("original.txt"));
    try std.testing.expect(d.exists("moved.txt"));

    // Clean up
    _ = try d.delete("copy.txt");
    _ = try d.delete("moved.txt");
}

test "memory driver visibility" {
    const allocator = std.testing.allocator;

    const drv = try MemoryDriver.init(allocator);
    defer drv.deinit();

    var d = drv.driver();

    try d.put("test.txt", "Test");

    // Default visibility is private
    const vis1 = try d.getVisibility("test.txt");
    try std.testing.expectEqual(storage.Visibility.private, vis1);

    // Set to public
    try d.setVisibility("test.txt", .public);
    const vis2 = try d.getVisibility("test.txt");
    try std.testing.expectEqual(storage.Visibility.public, vis2);

    _ = try d.delete("test.txt");
}

test "memory driver deletes every child without touching sibling prefixes" {
    const allocator = std.testing.allocator;
    const drv = try MemoryDriver.init(allocator);
    defer drv.deinit();
    const d = drv.driver();

    try d.makeDirectory("bulk");
    try d.put("bulk-sibling/keep.txt", "safe");
    for (0..1025) |i| {
        var path_buf: [40]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "bulk/{d}.txt", .{i});
        try d.put(path, "x");
    }

    try d.deleteDirectory("bulk");
    for (0..1025) |i| {
        var path_buf: [40]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "bulk/{d}.txt", .{i});
        try std.testing.expect(!d.exists(path));
    }
    try std.testing.expect(d.exists("bulk-sibling/keep.txt"));
}
