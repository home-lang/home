//! Emitted modules kept between runs.
//!
//! Turning a module's source into what the loader evaluates reads the whole
//! file, and gives the same text each time. For an app that starts from a few
//! megabytes of bundled code that was the largest part of its start. This is
//! the emit's half of what the engine's script cache does for parsing, under
//! the same rules: an entry is found by a digest of everything the emit
//! depends on, including the running executable, and is checked against a
//! checksum, so anything torn or changed is a miss and the module is emitted
//! as if there were no cache.
//!
//! The directory must be private to the user, as for any code cache.

const std = @import("std");
const builtin = @import("builtin");

/// Raise when an entry's encoding, or what an emit depends on, changes.
const format_version: u32 = 1;
const magic = "HOMEEMIT".*;
const extension = ".homejs";

/// Modules shorter than this are emitted faster than a file is opened.
pub const min_source_len: usize = 8 * 1024;
const max_entry_bytes: usize = 64 * 1024 * 1024;

/// What a directory may hold before the oldest entries go.
pub const Limits = struct {
    entries: usize = 1024,
    bytes: u64 = 128 * 1024 * 1024,
    /// A file being written belongs to another process until it is this old.
    abandoned_after_ns: i96 = 10 * std.time.ns_per_min,
};

/// What an emit gives. The optional names are null for a module without them.
pub const Module = struct {
    emitted: []const u8,
    texts: [text_count]?[]const u8,
    is_esm: bool,
    top_await: bool,

    pub const Text = enum(usize) { meta, module, import, dynamic, eval_deps, static_imports, source_map };
    const text_count = std.enums.values(Text).len;

    pub fn text(self: Module, which: Text) ?[]const u8 {
        return self.texts[@backingInt(which)];
    }

    pub fn deinit(self: Module, allocator: std.mem.Allocator) void {
        allocator.free(self.emitted);
        for (self.texts) |maybe| if (maybe) |bytes| allocator.free(bytes);
    }
};

const absent = std.math.maxInt(u32);
const Header = extern struct {
    magic: [8]u8,
    checksum: u64,
    emitted_len: u32,
    text_lens: [Module.text_count]u32,
    is_esm: u8,
    top_await: u8,
    reserved: [6]u8 = @splat(0),
};

pub const Key = [32]u8;

/// Where a code cache of this name is kept, or null when there is to be none.
pub fn directory(buffer: *[std.fs.max_path_bytes]u8, name: []const u8) ?[:0]const u8 {
    if (comptime builtin.os.tag == .windows) return null;
    if (variable("HOME_DISABLE_SCRIPT_CACHE")) |off| if (!std.mem.eql(u8, off, "0")) return null;
    if (variable("XDG_CACHE_HOME")) |root| if (std.fmt.bufPrintSentinel(buffer, "{s}/{s}", .{ root, name }, 0)) |path| return path else |_| {};
    if (variable("HOME")) |root| if (std.fmt.bufPrintSentinel(buffer, "{s}/.cache/{s}", .{ root, name }, 0)) |path| return path else |_| {};
    return null;
}

fn variable(name: [:0]const u8) ?[]const u8 {
    const value = std.mem.span(std.c.getenv(name) orelse return null);
    return if (value.len > 0) value else null;
}

/// Null when the executable cannot be told from another build of it.
pub fn keyOf(io: std.Io, source: []const u8, path: []const u8) ?Key {
    const executable = executableIdentity(io);
    if (executable == 0) return null;
    var hasher = std.crypto.hash.Blake3.init(.{});
    hasher.update(std.mem.asBytes(&format_version));
    hasher.update(std.mem.asBytes(&executable));
    const path_len: u64 = path.len;
    hasher.update(std.mem.asBytes(&path_len));
    hasher.update(path);
    hasher.update(source);
    var key: Key = undefined;
    hasher.final(&key);
    return key;
}

var executable_identity: std.atomic.Value(u64) = .init(0);

fn executableIdentity(io: std.Io) u64 {
    const known = executable_identity.load(.acquire);
    if (known != 0) return known;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = buffer[0 .. std.process.executablePath(io, &buffer) catch return 0];
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(path);
    const facts = [_]i128{ @intCast(stat.size), stat.mtime.nanoseconds, @intCast(stat.inode) };
    hasher.update(std.mem.asBytes(&facts));
    const identity = hasher.final() | 1;
    executable_identity.store(identity, .release);
    return identity;
}

fn entryPath(buffer: *[std.fs.max_path_bytes]u8, dir: []const u8, key: *const Key) ?[]const u8 {
    return std.fmt.bufPrint(buffer, "{s}/{s}" ++ extension, .{ dir, &std.fmt.bytesToHex(key.*, .lower) }) catch null;
}

/// The module under this key, or null. Every part belongs to `allocator`.
pub fn load(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, key: *const Key) ?Module {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&buffer, dir, key) orelse return null;
    const cwd = std.Io.Dir.cwd();
    const entry = cwd.readFileAlloc(io, path, allocator, .limited(max_entry_bytes)) catch return null;
    defer allocator.free(entry);
    return decode(allocator, entry) catch null orelse {
        cwd.deleteFile(io, path) catch {};
        return null;
    };
}

/// Keep a module, and the directory within `limits` when given. A cache that
/// cannot be written to is only slower.
pub fn store(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, key: *const Key, module: Module, limits: ?Limits) void {
    const entry = (encode(allocator, module) catch return) orelse return;
    defer allocator.free(entry);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = entryPath(&buffer, dir, key) orelse return;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var temporary_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const temporary = std.fmt.bufPrint(&temporary_buffer, "{s}.{s}.tmp", .{ path, &std.fmt.bytesToHex(nonce, .lower) }) catch return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch {};
    // Written aside and moved, so a reader never sees half an entry.
    cwd.writeFile(io, .{ .sub_path = temporary, .data = entry }) catch {
        cwd.deleteFile(io, temporary) catch {};
        return;
    };
    cwd.rename(temporary, cwd, path, io) catch {
        cwd.deleteFile(io, temporary) catch {};
        return;
    };
    if (limits) |given| prune(allocator, io, dir, given) catch {};
}

fn encode(allocator: std.mem.Allocator, module: Module) error{OutOfMemory}!?[]u8 {
    var header: Header = .{
        .magic = magic,
        .checksum = 0,
        .emitted_len = std.math.cast(u32, module.emitted.len) orelse return null,
        .text_lens = @splat(absent),
        .is_esm = @intFromBool(module.is_esm),
        .top_await = @intFromBool(module.top_await),
    };
    var size: usize = @sizeOf(Header) + module.emitted.len;
    for (module.texts, &header.text_lens) |maybe, *len| {
        const bytes = maybe orelse continue;
        len.* = std.math.cast(u32, bytes.len) orelse return null;
        size += bytes.len;
    }
    if (size > max_entry_bytes) return null;
    const entry = try allocator.alloc(u8, size);
    var at: usize = @sizeOf(Header);
    @memcpy(entry[at..][0..module.emitted.len], module.emitted);
    at += module.emitted.len;
    for (module.texts) |maybe| {
        const bytes = maybe orelse continue;
        @memcpy(entry[at..][0..bytes.len], bytes);
        at += bytes.len;
    }
    @memcpy(entry[0..@sizeOf(Header)], std.mem.asBytes(&header));
    header.checksum = checksumOf(entry);
    @memcpy(entry[0..@sizeOf(Header)], std.mem.asBytes(&header));
    return entry;
}

/// Of the whole entry, with the checksum's own place read as zero.
fn checksumOf(entry: []const u8) u64 {
    const at = @offsetOf(Header, "checksum");
    var hasher = std.hash.Wyhash.init(format_version);
    hasher.update(entry[0..at]);
    hasher.update(&@as([8]u8, @splat(0)));
    hasher.update(entry[at + 8 ..]);
    return hasher.final();
}

fn decode(allocator: std.mem.Allocator, entry: []const u8) error{OutOfMemory}!?Module {
    if (entry.len < @sizeOf(Header)) return null;
    var header: Header = undefined;
    @memcpy(std.mem.asBytes(&header), entry[0..@sizeOf(Header)]);
    if (!std.mem.eql(u8, &header.magic, &magic) or header.checksum != checksumOf(entry)) return null;
    var size: usize = @sizeOf(Header) + @as(usize, header.emitted_len);
    for (header.text_lens) |len| size += if (len == absent) 0 else len;
    if (size != entry.len) return null;

    var at: usize = @sizeOf(Header);
    var module: Module = .{
        .emitted = try allocator.dupe(u8, entry[at..][0..header.emitted_len]),
        .texts = @splat(null),
        .is_esm = header.is_esm != 0,
        .top_await = header.top_await != 0,
    };
    errdefer module.deinit(allocator);
    at += header.emitted_len;
    for (header.text_lens, &module.texts) |len, *bytes| {
        if (len == absent) continue;
        bytes.* = try allocator.dupe(u8, entry[at..][0..len]);
        at += len;
    }
    return module;
}

/// Remove abandoned files, and the oldest entries above the limits.
fn prune(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, limits: Limits) !void {
    const Entry = struct {
        name: []const u8,
        size: u64,
        written: i96,

        fn older(_: void, a: @This(), b: @This()) bool {
            return if (a.written == b.written) std.mem.lessThan(u8, a.name, b.name) else a.written < b.written;
        }
    };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var handle = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer handle.close(io);
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    var entries: std.ArrayListUnmanaged(Entry) = .empty;
    var abandoned: std.ArrayListUnmanaged([]const u8) = .empty;
    var bytes: u64 = 0;
    var iterator = handle.iterate();
    while (try iterator.next(io)) |item| {
        if (item.kind != .file) continue;
        const temporary = std.mem.endsWith(u8, item.name, ".tmp");
        if (!temporary and !std.mem.endsWith(u8, item.name, extension)) continue;
        const stat = handle.statFile(io, item.name, .{}) catch continue;
        if (temporary) {
            if (now - stat.mtime.nanoseconds >= limits.abandoned_after_ns) try abandoned.append(arena.allocator(), try arena.allocator().dupe(u8, item.name));
            continue;
        }
        try entries.append(arena.allocator(), .{ .name = try arena.allocator().dupe(u8, item.name), .size = stat.size, .written = stat.mtime.nanoseconds });
        bytes += stat.size;
    }
    for (abandoned.items) |name| handle.deleteFile(io, name) catch {};
    if (entries.items.len <= limits.entries and bytes <= limits.bytes) return;
    std.mem.sort(Entry, entries.items, {}, Entry.older);
    var left = entries.items.len;
    for (entries.items) |entry| {
        if (left <= limits.entries and bytes <= limits.bytes) return;
        handle.deleteFile(io, entry.name) catch continue;
        left -= 1;
        bytes -= entry.size;
    }
}

const testing = std.testing;

fn testDirectory(tmp: *const testing.TmpDir, buffer: []u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, ".zig-cache/tmp/{s}/emit", .{tmp.sub_path});
}

const sample: Module = .{
    .emitted = "exports.a = 1;",
    .texts = .{ "__home_import_meta_0", null, "", null, null, "[\"./b.js\"]", "AAAA" },
    .is_esm = true,
    .top_await = false,
};

fn expectModule(expected: Module, actual: Module) !void {
    try testing.expectEqualStrings(expected.emitted, actual.emitted);
    for (expected.texts, actual.texts) |a, b| {
        try testing.expectEqual(a == null, b == null);
        if (a) |bytes| try testing.expectEqualStrings(bytes, b.?);
    }
    try testing.expectEqual(expected.is_esm, actual.is_esm);
    try testing.expectEqual(expected.top_await, actual.top_await);
}

test "a stored module comes back as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try testDirectory(&tmp, &buffer);
    const key = keyOf(testing.io, "export const a = 1", "/app/a.js").?;
    try testing.expectEqual(@as(?Module, null), load(testing.allocator, testing.io, dir, &key));
    store(testing.allocator, testing.io, dir, &key, sample, null);
    const loaded = load(testing.allocator, testing.io, dir, &key).?;
    defer loaded.deinit(testing.allocator);
    try expectModule(sample, loaded);
    try testing.expectEqualStrings("AAAA", loaded.text(.source_map).?);
}

test "another source or path has another key" {
    const key = keyOf(testing.io, "ab", "c").?;
    try testing.expectEqual(key, keyOf(testing.io, "ab", "c").?);
    try testing.expect(!std.mem.eql(u8, &key, &keyOf(testing.io, "abc", "").?));
    try testing.expect(!std.mem.eql(u8, &key, &keyOf(testing.io, "b", "ca").?));
}

test "an entry that was cut or changed is not used" {
    const entry = (try encode(testing.allocator, sample)).?;
    defer testing.allocator.free(entry);
    for (0..entry.len) |index| {
        try testing.expectEqual(@as(?Module, null), try decode(testing.allocator, entry[0..index]));
        entry[index] ^= 1;
        defer entry[index] ^= 1;
        try testing.expectEqual(@as(?Module, null), try decode(testing.allocator, entry));
    }
    const module = (try decode(testing.allocator, entry)).?;
    defer module.deinit(testing.allocator);
    try expectModule(sample, module);
}

test "running out of memory gives nothing back" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn roundTrip(allocator: std.mem.Allocator) !void {
            const entry = (try encode(allocator, sample)).?;
            defer allocator.free(entry);
            const module = (try decode(allocator, entry)).?;
            module.deinit(allocator);
        }
    }.roundTrip, .{});
}

test "a directory keeps no more than its limits, and removes abandoned files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [128]u8 = undefined;
    const dir = try testDirectory(&tmp, &buffer);
    var keys: [5]Key = undefined;
    for (&keys, 0..) |*key, index| {
        key.* = keyOf(testing.io, &.{@as(u8, @intCast(index))}, "").?;
        store(testing.allocator, testing.io, dir, key, sample, .{ .entries = 2 });
    }
    var kept: usize = 0;
    for (&keys) |*key| if (load(testing.allocator, testing.io, dir, key)) |module| {
        module.deinit(testing.allocator);
        kept += 1;
    };
    try testing.expectEqual(@as(usize, 2), kept);

    var handle = try tmp.dir.openDir(testing.io, "emit", .{});
    defer handle.close(testing.io);
    try handle.writeFile(testing.io, .{ .sub_path = "x.homejs.1.tmp", .data = "" });
    store(testing.allocator, testing.io, dir, &keys[0], sample, .{});
    _ = try handle.statFile(testing.io, "x.homejs.1.tmp", .{});
    store(testing.allocator, testing.io, dir, &keys[0], sample, .{ .abandoned_after_ns = 0 });
    try testing.expectError(error.FileNotFound, handle.statFile(testing.io, "x.homejs.1.tmp", .{}));
}
