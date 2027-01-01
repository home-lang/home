//! Real filesystem operations for the repository-tool Node adapter.
const std = @import("std");
const builtin = @import("builtin");
const bun = @import("bun");
const callback = @import("callback.zig");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
extern "c" fn futimens(fd: c_int, times: *const [2]std.c.timespec) c_int;
const io = std.Io.Threaded.global_single_threaded.io();
const tool_file_max = 128 * 1024 * 1024;

fn readToolFile(dir: std.Io.Dir, path: []const u8, allocator: std.mem.Allocator) ![]u8 {
    // Dir.readFileAlloc uses an exclusive limit, unlike Reader.allocRemaining.
    // Reserve the EOF probe so an exactly `tool_file_max` file remains valid.
    return dir.readFileAlloc(io, path, allocator, .limited(tool_file_max + 1));
}

fn decodeToolText(allocator: std.mem.Allocator, bytes: []const u8) ![]u16 {
    const valid = std.unicode.utf8ValidateSlice(bytes);
    // The stdlib formatter implements WHATWG maximal-subpart replacement.
    // Keep BOM handling in the file facade, alongside its Blob text contract.
    const normalized = if (valid) bytes else try std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf8(bytes)});
    defer if (!valid) allocator.free(normalized);
    const chars = try std.unicode.utf8ToUtf16LeAlloc(allocator, normalized);
    for (chars) |*char| char.* = std.mem.littleToNative(u16, char.*);
    return chars;
}

pub fn string(ctx: *types.JSContextRef, value: ?*types.JSValue, allocator: std.mem.Allocator) ?[]u8 {
    const js_string = api.JSValueToStringCopy(ctx, value, null) orelse return null;
    defer api.JSStringRelease(js_string);
    const length = api.JSStringGetLength(js_string);
    if (length == 0) return allocator.dupe(u8, "") catch null;
    const chars = allocator.dupe(u16, api.JSStringGetCharactersPtr(js_string)[0..length]) catch return null;
    defer allocator.free(chars);
    for (chars) |*char| char.* = std.mem.nativeToLittle(u16, char.*);
    // Preserve NUL and replace lone UTF-16 surrogates without truncating suffixes.
    return std.fmt.allocPrint(allocator, "{f}", .{std.unicode.fmtUtf16Le(chars)}) catch null;
}

pub fn text(ctx: *types.JSContextRef, value: []const u8) ?*types.JSValue {
    const allocator = std.heap.smp_allocator;
    const terminated = bun.dupeZ(allocator, u8, value) catch return null;
    defer allocator.free(terminated);
    const result = api.JSStringCreateWithUTF8CString(terminated.ptr) orelse return null;
    defer api.JSStringRelease(result);
    return api.JSValueMakeString(ctx, result);
}

pub fn set(ctx: *types.JSContextRef, object: *types.JSObject, name: [:0]const u8, value: ?*types.JSValue) void {
    const key = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, object, key, value, 0, null);
}

fn constant(ctx: *types.JSContextRef, object: *types.JSObject, name: [:0]const u8, value: anytype) void {
    set(ctx, object, name, api.JSValueMakeNumber(ctx, @floatFromInt(value)));
}

fn installConstants(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return;
    const object = api.JSObjectMake(ctx, null, null) orelse return;
    constant(ctx, object, "COPYFILE_EXCL", @as(u32, 1));
    constant(ctx, object, "COPYFILE_FICLONE", @as(u32, 2));
    constant(ctx, object, "COPYFILE_FICLONE_FORCE", @as(u32, 4));
    constant(ctx, object, "F_OK", std.c.F_OK);
    constant(ctx, object, "R_OK", std.c.R_OK);
    constant(ctx, object, "W_OK", std.c.W_OK);
    constant(ctx, object, "X_OK", std.c.X_OK);
    inline for (.{ "RDONLY", "WRONLY", "RDWR" }) |name| {
        const flags: std.c.O = .{ .ACCMODE = @field(std.posix.ACCMODE, name) };
        constant(ctx, object, "O_" ++ name, @as(u32, @bitCast(flags)));
    }
    inline for (.{ "APPEND", "CREAT", "EXCL", "NOCTTY", "TRUNC", "DIRECTORY", "NOFOLLOW", "SYNC", "DSYNC", "SYMLINK", "NONBLOCK", "DIRECT" }) |name| {
        if (@hasField(std.c.O, name)) {
            var flags: std.c.O = .{};
            @field(flags, name) = true;
            // Linux O_SYNC includes the O_DSYNC bit, not just __O_SYNC.
            if (builtin.os.tag == .linux and comptime std.mem.eql(u8, name, "SYNC")) flags.DSYNC = true;
            constant(ctx, object, "O_" ++ name, @as(u32, @bitCast(flags)));
        }
    }
    inline for (.{ "IFMT", "IFREG", "IFDIR", "IFCHR", "IFBLK", "IFIFO", "IFLNK", "IFSOCK", "IRWXU", "IRUSR", "IWUSR", "IXUSR", "IRWXG", "IRGRP", "IWGRP", "IXGRP", "IRWXO", "IROTH", "IWOTH", "IXOTH" }) |name| {
        constant(ctx, object, "S_" ++ name, @field(std.c.S, name));
    }
    set(ctx, @ptrCast(global), "__home_tool_fs_constants", @ptrCast(object));
}

pub fn failure(ctx: *types.JSContextRef, object: *types.JSObject, err: anyerror) ?*types.JSValue {
    const code: []const u8 = switch (err) {
        error.FileNotFound => "ENOENT",
        error.AccessDenied => "EACCES",
        error.PermissionDenied => "EPERM",
        error.NotDir => "ENOTDIR",
        error.IsDir => "EISDIR",
        error.PathAlreadyExists => "EEXIST",
        error.DirNotEmpty => "ENOTEMPTY",
        error.NameTooLong => "ENAMETOOLONG",
        error.SymLinkLoop => "ELOOP",
        error.NoSpaceLeft => "ENOSPC",
        error.ReadOnlyFileSystem => "EROFS",
        error.FileBusy => "EBUSY",
        error.InputOutput => "EIO",
        error.SystemResources => "ENOMEM",
        error.StreamTooLong => "ERR_BUFFER_TOO_LARGE",
        error.Unsupported => "ERR_HOME_UNSUPPORTED",
        else => "ERR_HOME_FS",
    };
    set(ctx, object, "error", text(ctx, code));
    set(ctx, object, "detail", text(ctx, @errorName(err)));
    return @ptrCast(object);
}

// Return the first created ancestor, as Node's recursive mkdir does. The
// stdlib's createDirPath intentionally discards that path, so walk parents
// only after a genuine missing-parent error. Preserve .. and symlink behavior.
fn mkdir(path: []const u8, recursive: bool, depth: usize, permissions: std.Io.File.Permissions) anyerror!?[]const u8 {
    if (depth > 256) return error.Unsupported;
    std.Io.Dir.cwd().createDir(io, path, permissions) catch |err| switch (err) {
        error.FileNotFound => {
            if (!recursive) return err;
            const parent = std.fs.path.dirname(path) orelse return err;
            if (std.mem.eql(u8, parent, path)) return err;
            const first = try mkdir(parent, true, depth + 1, permissions);
            _ = try mkdir(path, true, depth + 1, permissions);
            return first orelse path;
        },
        error.PathAlreadyExists => {
            if (!recursive) return err;
            const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
            if (stat.kind != .directory) return err;
            return null;
        },
        else => return err,
    };
    return path;
}

fn temporaryDirectory(allocator: std.mem.Allocator, prefix: []const u8) ![]u8 {
    const path = try allocator.alloc(u8, try std.math.add(usize, prefix.len, 6));
    errdefer allocator.free(path);
    @memcpy(path[0..prefix.len], prefix);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
    for (0..128) |_| {
        var length: usize = 0;
        while (length < 6) {
            var random: [32]u8 = undefined;
            try io.randomSecure(&random);
            for (random) |byte| {
                // Rejection sampling avoids bias when mapping 256 to 62.
                if (byte >= 248) continue;
                path[prefix.len + length] = alphabet[byte % 62];
                length += 1;
                if (length == 6) break;
            }
        }
        // Atomic exclusive creation, never reuse a colliding path or create
        // missing parents. A temporary directory belongs to its owner only.
        std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return path;
    }
    return error.PathAlreadyExists;
}

const DirectoryEntry = struct { name: []const u8, kind: std.Io.File.Kind };

fn accessPath(path: [:0]const u8, mode: u3) !void {
    const native_mode: c_uint =
        @as(c_uint, if (mode & 4 != 0) std.c.R_OK else 0) |
        @as(c_uint, if (mode & 2 != 0) std.c.W_OK else 0) |
        @as(c_uint, if (mode & 1 != 0) std.c.X_OK else 0);
    // Use access rather than stat/open: real-UID permissions, executable bits,
    // symlink resolution and read-only mounts belong to the kernel. Dir.access
    // currently folds ENOTDIR into ENOENT, losing Node's observable errno.
    while (true) switch (std.posix.errno(std.c.access(path.ptr, native_mode))) {
        .SUCCESS => return,
        .INTR => continue,
        .ACCES => return error.AccessDenied,
        .PERM => return error.PermissionDenied,
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .LOOP => return error.SymLinkLoop,
        .NAMETOOLONG => return error.NameTooLong,
        .ROFS => return error.ReadOnlyFileSystem,
        .TXTBSY => return error.FileBusy,
        .IO => return error.InputOutput,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    };
}

fn readDirectory(allocator: std.mem.Allocator, root: std.Io.Dir, path: []const u8, with_types: bool) ![]DirectoryEntry {
    var directory = try root.openDir(io, path, .{ .iterate = true });
    defer directory.close(io);
    var entries: std.ArrayList(DirectoryEntry) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }
    var bytes: usize = 0;
    var iterator = directory.iterate();
    while (try iterator.next(io)) |entry| {
        // This bounded UTF-8 profile never returns an invented replacement
        // filename or a silently truncated listing.
        if (!std.unicode.utf8ValidateSlice(entry.name)) return error.Unsupported;
        bytes += entry.name.len;
        if (entries.items.len >= 100_000 or bytes > tool_file_max) return error.StreamTooLong;
        var kind = entry.kind;
        // Some filesystems return DT_UNKNOWN. Resolve that entry relative to
        // the open directory, without following even broken symbolic links.
        if (with_types and kind == .unknown) kind = (try directory.statFile(io, entry.name, .{ .follow_symlinks = false })).kind;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try entries.append(allocator, .{ .name = name, .kind = kind });
    }
    return entries.toOwnedSlice(allocator);
}

const OwnedDescriptors = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(c_int, void) = .empty,

    fn adopt(self: *OwnedDescriptors, fd: c_int) !void {
        errdefer _ = std.c.close(fd);
        try self.entries.put(self.allocator, fd, {});
    }

    fn close(self: *OwnedDescriptors, fd: c_int) ?std.posix.E {
        _ = self.entries.remove(fd);
        // Never retry close after EINTR: the descriptor may already have been
        // released and reused. Report that syscall's failure to the caller.
        const result = std.c.close(fd);
        return if (result == 0) null else std.posix.errno(result);
    }

    fn deinit(self: *OwnedDescriptors) void {
        var iterator = self.entries.keyIterator();
        while (iterator.next()) |fd| _ = std.c.close(fd.*);
        self.entries.deinit(self.allocator);
    }
};

const OwnedDirs = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u32, *std.c.DIR) = .empty,
    next_id: u32 = 1,

    fn adopt(self: *OwnedDirs, dir: *std.c.DIR) !u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        errdefer _ = std.c.closedir(dir);
        try self.entries.put(self.allocator, id, dir);
        return id;
    }

    fn get(self: *OwnedDirs, id: u32) ?*std.c.DIR {
        return self.entries.get(id);
    }

    fn close(self: *OwnedDirs, id: u32) bool {
        if (self.entries.fetchRemove(id)) |kv| {
            _ = std.c.closedir(kv.value);
            return true;
        }
        return false;
    }

    fn deinit(self: *OwnedDirs) void {
        var it = self.entries.valueIterator();
        while (it.next()) |dir| _ = std.c.closedir(dir.*);
        self.entries.deinit(self.allocator);
    }
};

const WatchHandle = struct {
    kq: c_int,
    fd: c_int,
};

const OwnedWatches = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMapUnmanaged(u32, WatchHandle) = .empty,
    next_id: u32 = 1,

    fn closeHandle(h: WatchHandle) void {
        if (comptime builtin.os.tag == .linux) {
            if (h.kq >= 0 and h.fd >= 0) {
                _ = std.os.linux.inotify_rm_watch(h.kq, h.fd);
            }
            if (h.kq >= 0) _ = std.c.close(h.kq);
        } else {
            if (h.fd >= 0) _ = std.c.close(h.fd);
            if (h.kq >= 0) _ = std.c.close(h.kq);
        }
    }

    fn adopt(self: *OwnedWatches, h: WatchHandle) !u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        errdefer closeHandle(h);
        try self.entries.put(self.allocator, id, h);
        return id;
    }

    fn get(self: *OwnedWatches, id: u32) ?WatchHandle {
        return self.entries.get(id);
    }

    fn close(self: *OwnedWatches, id: u32) bool {
        if (self.entries.fetchRemove(id)) |kv| {
            closeHandle(kv.value);
            return true;
        }
        return false;
    }

    fn deinit(self: *OwnedWatches) void {
        var it = self.entries.valueIterator();
        while (it.next()) |h| {
            closeHandle(h.*);
        }
        self.entries.deinit(self.allocator);
    }
};

var g_synthetic_alloc_limit: usize = 0;

fn fsSetAllocLimit(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count >= 1 and args[0] != null and api.JSValueIsNumber(c, args[0])) {
        const v = api.JSValueToNumber(c, args[0], null);
        if (std.math.isFinite(v) and v > 0 and v <= @as(f64, @floatFromInt(std.math.maxInt(usize)))) {
            g_synthetic_alloc_limit = @intFromFloat(v);
            return api.JSValueMakeUndefined(c);
        }
    }
    g_synthetic_alloc_limit = 0;
    return api.JSValueMakeUndefined(c);
}

fn fsMemfdCreate(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .linux) return api.JSValueMakeUndefined(c);
    const host = active orelse return api.JSValueMakeUndefined(c);
    const raw_rc = std.os.linux.syscall2(.memfd_create, @intFromPtr(@as([*:0]const u8, "home-memfd")), 0);
    if (std.os.linux.errno(raw_rc) != .SUCCESS) return api.JSValueMakeNumber(c, -1);
    const fd: c_int = @intCast(raw_rc);
    if (count >= 1 and args[0] != null and api.JSValueIsNumber(c, args[0])) {
        const sz_f = api.JSValueToNumber(c, args[0], null);
        if (std.math.isFinite(sz_f) and sz_f > 0) {
            const PosixFtrunc = struct {
                extern "c" fn ftruncate(fd_arg: c_int, length: std.c.off_t) c_int;
            };
            _ = PosixFtrunc.ftruncate(fd, @intFromFloat(sz_f));
        }
    }
    host.owned.adopt(fd) catch return api.JSValueMakeNumber(c, -1);
    return api.JSValueMakeNumber(c, @floatFromInt(fd));
}

// Per owner thread and scoped to runSource, like the timer queue. Callbacks
// verify their context before accessing descriptor ownership; no shared state.
threadlocal var active: ?*Host = null;

pub const Host = struct {
    ctx: *types.JSContextRef,
    owned: OwnedDescriptors,
    owned_dirs: OwnedDirs,
    owned_watches: OwnedWatches,
    previous: ?*Host = null,

    pub fn init(allocator: std.mem.Allocator, ctx: *types.JSContextRef) Host {
        return .{
            .ctx = ctx,
            .owned = .{ .allocator = allocator },
            .owned_dirs = .{ .allocator = allocator },
            .owned_watches = .{ .allocator = allocator },
        };
    }

    pub fn install(self: *Host, global: *types.JSGlobalObject) void {
        self.previous = active;
        active = self;
        installConstants(self.ctx, global);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_operation", operation);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_stat", statFields);
        callback.registerCallback(self.ctx, global, "__home_tool_fd_operation", descriptorOperation);
        callback.registerCallback(self.ctx, global, "__home_tool_dir_open", dirOpen);
        callback.registerCallback(self.ctx, global, "__home_tool_dir_read", dirRead);
        callback.registerCallback(self.ctx, global, "__home_tool_dir_close", dirClose);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_readdir_raw", readdirRaw);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_fd_count", fsFdCount);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_fd_valid", fsFdValid);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_set_alloc_limit", fsSetAllocLimit);
        callback.registerCallback(self.ctx, global, "__home_tool_fs_memfd_create", fsMemfdCreate);
        callback.registerCallback(self.ctx, global, "__home_tool_watch_open", watchOpen);
        callback.registerCallback(self.ctx, global, "__home_tool_watch_poll", watchPoll);
        callback.registerCallback(self.ctx, global, "__home_tool_watch_close", watchClose);
        callback.registerCallback(self.ctx, global, "__home_tool_watch_count", watchCount);
    }

    pub fn deinit(self: *Host) void {
        if (active == self) active = self.previous;
        self.owned_watches.deinit();
        self.owned_dirs.deinit();
        self.owned.deinit();
    }
};

fn nativeFailure(ctx: *types.JSContextRef, object: *types.JSObject, err: std.posix.E, syscall: []const u8) ?*types.JSValue {
    const allocator = std.heap.smp_allocator;
    const code = std.fmt.allocPrint(allocator, "E{s}", .{if (err == .OPNOTSUPP) "NOTSUP" else @tagName(err)}) catch return failure(ctx, object, error.OutOfMemory);
    defer allocator.free(code);
    set(ctx, object, "error", text(ctx, code));
    set(ctx, object, "syscall", text(ctx, syscall));
    set(ctx, object, "errno", api.JSValueMakeNumber(ctx, -@as(f64, @floatFromInt(@backingInt(err)))));
    return @ptrCast(object);
}

fn openFlags(flag: []const u8) !std.c.O {
    var flags: std.c.O = .{ .CLOEXEC = true };
    if (std.mem.eql(u8, flag, "r") or std.mem.eql(u8, flag, "r+")) {
        flags.ACCMODE = if (flag.len == 2) .RDWR else .RDONLY;
    } else if (flag.len >= 1 and (flag[0] == 'w' or flag[0] == 'a')) {
        const exclusive = std.mem.indexOfScalar(u8, flag, 'x') != null;
        const plus = std.mem.indexOfScalar(u8, flag, '+') != null;
        const valid = if (exclusive) (std.mem.eql(u8, flag[1..], "x") or std.mem.eql(u8, flag[1..], "x+")) else (flag.len == 1 or std.mem.eql(u8, flag[1..], "+"));
        if (!valid) return error.Unsupported;
        flags.ACCMODE = if (plus) .RDWR else .WRONLY;
        flags.CREAT = true;
        flags.EXCL = exclusive;
        flags.APPEND = flag[0] == 'a';
        flags.TRUNC = flag[0] == 'w';
    } else return error.Unsupported;
    return flags;
}

fn openNative(path: [:0]const u8, flags: std.c.O, mode: std.posix.mode_t) union(enum) { fd: c_int, err: std.posix.E } {
    while (true) {
        const fd = std.c.open(path.ptr, flags, @as(c_uint, mode));
        if (fd >= 0) return .{ .fd = fd };
        const err = std.posix.errno(fd);
        if (err != .INTR) return .{ .err = err };
    }
}

fn writeNative(fd: c_int, bytes: []const u8) ?std.posix.E {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const count = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (count < 0) {
            const err = std.posix.errno(count);
            if (err == .INTR) continue;
            return err;
        }
        if (count == 0) return .IO;
        offset += @intCast(count);
    }
    return null;
}

fn dataBytes(ctx: *types.JSContextRef, value: ?*types.JSValue, allocator: std.mem.Allocator, exception: api.ExceptionRef) ![]u8 {
    if (api.JSValueIsString(ctx, value)) return string(ctx, value, allocator) orelse error.OutOfMemory;
    const kind = api.JSValueGetTypedArrayType(ctx, value, exception);
    if (kind == .kJSTypedArrayTypeNone or kind == .kJSTypedArrayTypeArrayBuffer) return error.Unsupported;
    const view = api.JSValueToObject(ctx, value, exception) orelse return error.JavaScriptException;
    const length = api.JSObjectGetTypedArrayByteLength(ctx, view, exception);
    if (exception) |out| if (out.* != null) return error.JavaScriptException;
    if (length == 0) return allocator.dupe(u8, "");
    const offset = api.JSObjectGetTypedArrayByteOffset(ctx, view, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(ctx, view, exception) orelse return error.JavaScriptException;
    const bytes: [*]const u8 = @ptrCast(raw);
    return allocator.dupe(u8, bytes[offset..][0..length]);
}

const CopyResult = union(enum) { ok, err: std.posix.E, unsupported };

const DescriptorStat = if (builtin.os.tag == .linux) std.os.linux.Statx else std.c.Stat;

fn descriptorStat(fd: c_int, result: *DescriptorStat) CopyResult {
    const native_linux = builtin.os.tag == .linux;
    var fields = std.os.linux.STATX.BASIC_STATS;
    fields.BTIME = true;
    while (true) {
        // Zig 0.18 deliberately omits the libc-specific Linux stat ABI.
        // AT_EMPTY_PATH queries this open handle, including unlinked files;
        // resolving its original filename would race replacement/symlinks.
        const status = if (native_linux)
            std.c.statx(fd, "", std.c.AT.EMPTY_PATH, fields, result)
        else
            std.c.fstat(fd, result);
        const err = std.posix.errno(status);
        if (err == .SUCCESS) break;
        if (err != .INTR) return .{ .err = err };
    }
    if (native_linux) {
        const available: u32 = @bitCast(result.mask);
        const required: u32 = @bitCast(std.os.linux.STATX.BASIC_STATS);
        if (available & required != required) return .unsupported;
    }
    return .ok;
}

// Node copyFile truncates the opened destination inode. Atomic replacement
// (used by cp) would break existing hard links and destination symlinks.
fn copyFileBytes(source: [:0]const u8, destination: [:0]const u8, exclusive: bool) CopyResult {
    const input = switch (openNative(source, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0)) {
        .fd => |fd| fd,
        .err => |err| return .{ .err = err },
    };
    defer _ = std.c.close(input);
    var source_info: DescriptorStat = undefined;
    const source_status = descriptorStat(input, &source_info);
    if (source_status != .ok) return source_status;
    const source_kind = source_info.mode & std.c.S.IFMT;
    if (source_kind == std.c.S.IFDIR) return .{ .err = if (builtin.os.tag == .macos) .OPNOTSUPP else .ISDIR };
    if (source_kind != std.c.S.IFREG) return .unsupported;
    const output = switch (openNative(destination, .{ .ACCMODE = .WRONLY, .CLOEXEC = true, .CREAT = true, .EXCL = exclusive, .NONBLOCK = true }, @intCast(source_info.mode & 0o7777))) {
        .fd => |fd| fd,
        .err => |err| return .{ .err = err },
    };
    defer _ = std.c.close(output);
    var destination_info: DescriptorStat = undefined;
    const destination_status = descriptorStat(output, &destination_info);
    if (destination_status != .ok) return destination_status;
    if (destination_info.mode & std.c.S.IFMT != std.c.S.IFREG) return .unsupported;
    // Compare the actual open handles before truncation, including devices:
    // source and destination may be different names for the same inode.
    const same_device = if (builtin.os.tag == .linux)
        source_info.dev_major == destination_info.dev_major and source_info.dev_minor == destination_info.dev_minor
    else
        source_info.dev == destination_info.dev;
    if (same_device and source_info.ino == destination_info.ino) return .ok;
    var complete = false;
    defer if (!complete) {
        _ = std.c.unlink(destination.ptr);
    };
    if (std.c.ftruncate(output, 0) != 0) return .{ .err = std.posix.errno(-1) };
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const count = std.c.read(input, &buffer, buffer.len);
        if (count < 0) {
            const err = std.posix.errno(count);
            if (err == .INTR) continue;
            return .{ .err = err };
        }
        if (count == 0) break;
        if (writeNative(output, buffer[0..@intCast(count)])) |err| return .{ .err = err };
    }
    if (std.c.fchmod(output, @intCast(source_info.mode & 0o7777)) != 0) return .{ .err = std.posix.errno(-1) };
    complete = true;
    return .ok;
}

fn descriptorOperation(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    const host = active orelse return failure(c, object, error.Unsupported);
    if (host.ctx != c or count < 2 or !api.JSValueIsNumber(c, args[1])) return failure(c, object, error.Unsupported);
    const number = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(number) or number < 0 or number > std.math.maxInt(c_int) or @trunc(number) != number) return failure(c, object, error.Unsupported);
    const fd: c_int = @intFromFloat(number);
    const allocator = std.heap.smp_allocator;
    const op = string(c, args[0], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(op);
    if (std.mem.eql(u8, op, "write")) {
        if (count < 3) return failure(c, object, error.Unsupported);
        const bytes = dataBytes(c, args[2], allocator, exception) catch |err| {
            if (err == error.JavaScriptException) return null;
            return failure(c, object, err);
        };
        defer allocator.free(bytes);
        if (writeNative(fd, bytes)) |err| return nativeFailure(c, object, err, "write");
    } else if (std.mem.eql(u8, op, "fsync")) {
        while (true) {
            const result = std.c.fsync(fd);
            if (result == 0) break;
            const err = std.posix.errno(result);
            if (err != .INTR) return nativeFailure(c, object, err, "fsync");
        }
    } else if (std.mem.eql(u8, op, "fstat")) {
        var stat: DescriptorStat = undefined;
        switch (descriptorStat(fd, &stat)) {
            .ok => populateStatObject(c, object, stat),
            .err => |err| return nativeFailure(c, object, err, "fstat"),
            .unsupported => return failure(c, object, error.Unsupported),
        }
    } else if (std.mem.eql(u8, op, "futimes")) {
        if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return failure(c, object, error.Unsupported);
        if (count < 6) return failure(c, object, error.Unsupported);
        const atime_sec_f = api.JSValueToNumber(c, args[2], exception);
        const atime_nsec_f = api.JSValueToNumber(c, args[3], exception);
        const mtime_sec_f = api.JSValueToNumber(c, args[4], exception);
        const mtime_nsec_f = api.JSValueToNumber(c, args[5], exception);
        if (!std.math.isFinite(atime_sec_f) or !std.math.isFinite(atime_nsec_f) or
            !std.math.isFinite(mtime_sec_f) or !std.math.isFinite(mtime_nsec_f))
        {
            return failure(c, object, error.Unsupported);
        }
        const times = [2]std.c.timespec{
            .{ .sec = @intFromFloat(@trunc(atime_sec_f)), .nsec = @intFromFloat(@trunc(atime_nsec_f)) },
            .{ .sec = @intFromFloat(@trunc(mtime_sec_f)), .nsec = @intFromFloat(@trunc(mtime_nsec_f)) },
        };
        while (true) {
            const res = futimens(fd, &times);
            const err = std.posix.errno(res);
            if (err == .SUCCESS) break;
            if (err != .INTR) return nativeFailure(c, object, err, "futimes");
        }
    } else if (std.mem.eql(u8, op, "close")) {
        if (host.owned.close(fd)) |err| return nativeFailure(c, object, err, "close");
    } else return failure(c, object, error.Unsupported);
    return @ptrCast(object);
}

fn operation(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    if (count < 2 or args[0] == null or args[1] == null) return failure(c, object, error.Unsupported);
    const allocator = std.heap.smp_allocator;
    const op = string(c, args[0], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(op);
    const path = string(c, args[1], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(path);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return failure(c, object, error.Unsupported);
    const recursive = count > 2 and api.JSValueToBoolean(c, args[2]);
    const force = count > 3 and api.JSValueToBoolean(c, args[3]);
    const creates_file = std.mem.eql(u8, op, "writeFile") or std.mem.eql(u8, op, "open");
    const creates_directory = std.mem.eql(u8, op, "mkdir");
    var permissions: std.Io.File.Permissions = if (creates_directory) .default_dir else .default_file;
    if ((creates_file or creates_directory) and count > 4 and !api.JSValueIsUndefined(c, args[4])) {
        if (!api.JSValueIsNumber(c, args[4])) return failure(c, object, error.Unsupported);
        const mode = api.JSValueToNumber(c, args[4], exception);
        if (!std.math.isFinite(mode) or mode < 0 or mode > 0o7777 or @trunc(mode) != mode) return failure(c, object, error.Unsupported);
        permissions = .fromMode(@intFromFloat(mode));
    }
    if (std.mem.eql(u8, op, "chdir")) {
        if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return failure(c, object, error.Unsupported);
        const host = active orelse return failure(c, object, error.Unsupported);
        if (host.ctx != c) return failure(c, object, error.Unsupported);
        // The repository-tool owner thread changes the real process directory.
        // Kernel path walking preserves symlinks/.. and child inheritance;
        // no JS cwd cache or lexical path normalization can replace it.
        const terminated = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        const result = std.c.chdir(terminated.ptr);
        const err = if (result == 0) null else std.posix.errno(result);
        allocator.free(terminated);
        if (err) |code| {
            set(c, object, "errno", api.JSValueMakeNumber(c, -@as(f64, @floatFromInt(@backingInt(code)))));
            return nativeFailure(c, object, code, "chdir");
        }
    } else if (std.mem.eql(u8, op, "realpath")) {
        const canonical = std.Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch |err| return failure(c, object, err);
        defer allocator.free(canonical);
        if (!std.unicode.utf8ValidateSlice(canonical)) return failure(c, object, error.Unsupported);
        set(c, object, "path", text(c, canonical));
    } else if (std.mem.eql(u8, op, "access")) {
        if (count < 3 or !api.JSValueIsNumber(c, args[2])) return failure(c, object, error.Unsupported);
        const mode = api.JSValueToNumber(c, args[2], exception);
        if (!std.math.isFinite(mode) or mode < 0 or mode > 7 or @trunc(mode) != mode) return failure(c, object, error.Unsupported);
        const terminated = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(terminated);
        accessPath(terminated, @intFromFloat(mode)) catch |err| return failure(c, object, err);
    } else if (std.mem.eql(u8, op, "writeFile") or std.mem.eql(u8, op, "open")) {
        const host = active orelse return failure(c, object, error.Unsupported);
        if (host.ctx != c or count < 3) return failure(c, object, error.Unsupported);
        const opening = std.mem.eql(u8, op, "open");
        const flags: std.c.O = if (opening and api.JSValueIsNumber(c, args[2])) blk: {
            const num = api.JSValueToNumber(c, args[2], exception);
            if (!std.math.isFinite(num) or num < 0 or num > @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
                return failure(c, object, error.Unsupported);
            }
            const raw_u32: u32 = @intFromFloat(@trunc(num));
            var parsed: std.c.O = @bitCast(raw_u32);
            parsed.CLOEXEC = true;
            break :blk parsed;
        } else blk: {
            const flag = string(c, if (opening) args[2] else if (count > 3) args[3] else null, allocator) orelse return failure(c, object, error.OutOfMemory);
            defer allocator.free(flag);
            break :blk openFlags(flag) catch |err| return failure(c, object, err);
        };
        const terminated = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(terminated);
        // Copy data before opening/truncating: invalid views must not cause a
        // filesystem side effect. Array views retain their exact byte offset.
        const contents = if (opening) null else dataBytes(c, args[2], allocator, exception) catch |err| {
            if (err == error.JavaScriptException) return null;
            return failure(c, object, err);
        };
        defer if (contents) |bytes| allocator.free(bytes);
        const fd = switch (openNative(terminated, flags, permissions.toMode())) {
            .fd => |descriptor| descriptor,
            .err => |err| return nativeFailure(c, object, err, "open"),
        };
        if (opening) {
            host.owned.adopt(fd) catch |err| return failure(c, object, err);
            set(c, object, "fd", api.JSValueMakeNumber(c, @floatFromInt(fd)));
        } else {
            const write_error = writeNative(fd, contents.?);
            const close_result = std.c.close(fd);
            const close_error = if (close_result == 0) null else std.posix.errno(close_result);
            if (write_error) |err| return nativeFailure(c, object, err, "write");
            if (close_error) |err| return nativeFailure(c, object, err, "close");
            set(c, object, "bytesWritten", api.JSValueMakeNumber(c, @floatFromInt(contents.?.len)));
        }
    } else if (std.mem.eql(u8, op, "unlink")) {
        const terminated = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(terminated);
        while (true) {
            const result = std.c.unlink(terminated.ptr);
            if (result == 0) break;
            const err = std.posix.errno(result);
            if (err != .INTR) return nativeFailure(c, object, err, "unlink");
        }
    } else if (std.mem.eql(u8, op, "copyFile")) {
        if (count < 3 or args[2] == null) return failure(c, object, error.Unsupported);
        const destination = string(c, args[2], allocator) orelse return failure(c, object, error.OutOfMemory);
        defer allocator.free(destination);
        if (std.mem.indexOfScalar(u8, destination, 0) != null) return failure(c, object, error.Unsupported);
        const source_z = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(source_z);
        const destination_z = bun.dupeZ(allocator, u8, destination) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(destination_z);
        switch (copyFileBytes(source_z, destination_z, force)) {
            .ok => {},
            .err => |err| return nativeFailure(c, object, err, "copyfile"),
            .unsupported => return failure(c, object, error.Unsupported),
        }
    } else if (std.mem.eql(u8, op, "copyFileAtomic")) {
        if (count < 3 or args[2] == null) return failure(c, object, error.Unsupported);
        const destination = string(c, args[2], allocator) orelse return failure(c, object, error.OutOfMemory);
        defer allocator.free(destination);
        if (std.mem.indexOfScalar(u8, destination, 0) != null) return failure(c, object, error.Unsupported);
        // Stream actual bytes through the OS; do not materialize file contents
        // as JavaScript strings or follow an existing destination symlink.
        std.Io.Dir.copyFile(.cwd(), path, .cwd(), destination, io, .{ .replace = force }) catch |err| return failure(c, object, err);
    } else if (std.mem.eql(u8, op, "chmod")) {
        if (count < 3 or !api.JSValueIsNumber(c, args[2])) return failure(c, object, error.Unsupported);
        const mode = api.JSValueToNumber(c, args[2], exception);
        if (!std.math.isFinite(mode) or mode < 0 or mode > 0o7777 or @trunc(mode) != mode) return failure(c, object, error.Unsupported);
        const terminated = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(terminated);
        const result = std.c.chmod(terminated.ptr, @intFromFloat(mode));
        if (result != 0) return nativeFailure(c, object, std.posix.errno(result), "chmod");
    } else if (std.mem.eql(u8, op, "symlink")) {
        if (count < 3 or args[2] == null) return failure(c, object, error.Unsupported);
        const link_path = string(c, args[2], allocator) orelse return failure(c, object, error.OutOfMemory);
        defer allocator.free(link_path);
        if (std.mem.indexOfScalar(u8, link_path, 0) != null) return failure(c, object, error.Unsupported);
        const target_z = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(target_z);
        const link_z = bun.dupeZ(allocator, u8, link_path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(link_z);
        const result = std.c.symlink(target_z.ptr, link_z.ptr);
        if (result != 0) return nativeFailure(c, object, std.posix.errno(result), "symlink");
    } else if (std.mem.eql(u8, op, "readlink")) {
        const path_z = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(path_z);
        var buf: [4096]u8 = undefined;
        const n = std.c.readlink(path_z.ptr, &buf, buf.len);
        if (n < 0) return nativeFailure(c, object, std.posix.errno(n), "readlink");
        const target_str = buf[0..@intCast(n)];
        const target_z = bun.dupeZ(allocator, u8, target_str) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(target_z);
        const js_str = api.JSStringCreateWithUTF8CString(target_z.ptr);
        defer api.JSStringRelease(js_str);
        set(c, object, "value", api.JSValueMakeString(c, js_str));
    } else if (std.mem.eql(u8, op, "truncate")) {
        const len_num: f64 = if (count >= 3 and api.JSValueIsNumber(c, args[2])) api.JSValueToNumber(c, args[2], exception) else 0;
        if (!std.math.isFinite(len_num) or len_num < 0) return failure(c, object, error.Unsupported);
        const path_z = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(path_z);
        const PosixTrunc = struct {
            extern "c" fn truncate([*:0]const u8, std.c.off_t) c_int;
        };
        const result = PosixTrunc.truncate(path_z.ptr, @intFromFloat(len_num));
        if (result != 0) return nativeFailure(c, object, std.posix.errno(result), "truncate");
    } else if (std.mem.eql(u8, op, "rename")) {
        if (count < 3 or args[2] == null) return failure(c, object, error.Unsupported);
        const destination = string(c, args[2], allocator) orelse return failure(c, object, error.OutOfMemory);
        defer allocator.free(destination);
        if (std.mem.indexOfScalar(u8, destination, 0) != null) return failure(c, object, error.Unsupported);
        const source_z = bun.dupeZ(allocator, u8, path) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(source_z);
        const destination_z = bun.dupeZ(allocator, u8, destination) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(destination_z);
        // Move the filesystem entry itself: copying would lose atomicity,
        // inode identity and directory/symlink rename semantics.
        const result = std.c.rename(source_z.ptr, destination_z.ptr);
        if (result != 0) return nativeFailure(c, object, std.posix.errno(result), "rename");
    } else if (std.mem.eql(u8, op, "readFile") or std.mem.eql(u8, op, "readToolFile") or std.mem.eql(u8, op, "readToolTextFile")) {
        const bounded = !std.mem.eql(u8, op, "readFile");
        const read_limit: usize = if (g_synthetic_alloc_limit > 0) g_synthetic_alloc_limit else 512 * 1024 * 1024;
        const contents = (if (bounded) readToolFile(.cwd(), path, allocator) else std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(read_limit))) catch |err| {
            if (!bounded and (err == error.StreamTooLong or err == error.OutOfMemory)) {
                return nativeFailure(c, object, .NOMEM, "read");
            }
            return failure(c, object, err);
        };
        defer allocator.free(contents);
        set(c, object, "byteLength", api.JSValueMakeNumber(c, @floatFromInt(contents.len)));
        if (std.mem.eql(u8, op, "readToolTextFile")) {
            const chars = decodeToolText(allocator, contents) catch |err| return failure(c, object, err);
            defer allocator.free(chars);
            const js_string = api.JSStringCreateWithCharacters(chars.ptr, chars.len) orelse return failure(c, object, error.OutOfMemory);
            defer api.JSStringRelease(js_string);
            const value = api.JSValueMakeString(c, js_string) orelse return failure(c, object, error.OutOfMemory);
            set(c, object, "text", value);
            return @ptrCast(object);
        }
        const encoded = allocator.alloc(u8, contents.len * 2) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(encoded);
        const digits = "0123456789abcdef";
        for (contents, 0..) |byte, index| {
            encoded[index * 2] = digits[byte >> 4];
            encoded[index * 2 + 1] = digits[byte & 0xf];
        }
        set(c, object, "hex", text(c, encoded));
    } else if (std.mem.eql(u8, op, "readdir")) {
        const entries = readDirectory(allocator, .cwd(), path, recursive) catch |err| return failure(c, object, err);
        defer {
            for (entries) |entry| allocator.free(entry.name);
            allocator.free(entries);
        }
        const encoded = std.json.Stringify.valueAlloc(allocator, entries, .{}) catch |err| return failure(c, object, err);
        defer allocator.free(encoded);
        const result = text(c, encoded) orelse return failure(c, object, error.OutOfMemory);
        set(c, object, "entriesJSON", result);
    } else if (std.mem.eql(u8, op, "mkdtemp")) {
        const created = temporaryDirectory(allocator, path) catch |err| return failure(c, object, err);
        defer allocator.free(created);
        const value = text(c, created) orelse {
            std.Io.Dir.cwd().deleteDir(io, created) catch {};
            return failure(c, object, error.OutOfMemory);
        };
        set(c, object, "path", value);
    } else if (std.mem.eql(u8, op, "mkdir")) {
        const first = mkdir(path, recursive, 0, permissions) catch |err| return failure(c, object, err);
        if (recursive) if (first) |created| set(c, object, "created", text(c, created));
    } else if (std.mem.eql(u8, op, "rmdir")) {
        // Unlike rm, this must never unlink a file or delete a directory tree.
        std.Io.Dir.cwd().deleteDir(io, path) catch |err| return failure(c, object, err);
    } else if (std.mem.eql(u8, op, "rm")) {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| {
            if (force and err == error.FileNotFound) return @ptrCast(object);
            return failure(c, object, err);
        };
        if (stat.kind == .directory and !recursive) {
            set(c, object, "error", text(c, "ERR_FS_EISDIR"));
            return @ptrCast(object);
        }
        if (recursive) {
            std.Io.Dir.cwd().deleteTree(io, path) catch |err| return failure(c, object, err);
        } else {
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| {
                if (force and err == error.FileNotFound) return @ptrCast(object);
                return failure(c, object, err);
            };
        }
    } else if (std.mem.eql(u8, op, "utimes") or std.mem.eql(u8, op, "lutimes")) {
        if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return failure(c, object, error.Unsupported);
        if (count < 6) return failure(c, object, error.Unsupported);
        const atime_sec_f = api.JSValueToNumber(c, args[2], exception);
        const atime_nsec_f = api.JSValueToNumber(c, args[3], exception);
        const mtime_sec_f = api.JSValueToNumber(c, args[4], exception);
        const mtime_nsec_f = api.JSValueToNumber(c, args[5], exception);
        if (!std.math.isFinite(atime_sec_f) or !std.math.isFinite(atime_nsec_f) or
            !std.math.isFinite(mtime_sec_f) or !std.math.isFinite(mtime_nsec_f))
        {
            return failure(c, object, error.Unsupported);
        }
        const path_z = allocator.dupeSentinel(u8, path, 0) catch |err| return failure(c, object, err);
        defer allocator.free(path_z);
        const times = [2]std.c.timespec{
            .{ .sec = @intFromFloat(@trunc(atime_sec_f)), .nsec = @intFromFloat(@trunc(atime_nsec_f)) },
            .{ .sec = @intFromFloat(@trunc(mtime_sec_f)), .nsec = @intFromFloat(@trunc(mtime_nsec_f)) },
        };
        const flags: u32 = if (std.mem.eql(u8, op, "lutimes")) std.c.AT.SYMLINK_NOFOLLOW else 0;
        while (true) {
            const res = std.c.utimensat(std.c.AT.FDCWD, path_z.ptr, &times, flags);
            const err = std.posix.errno(res);
            if (err == .SUCCESS) break;
            if (err != .INTR) return nativeFailure(c, object, err, op);
        }
    } else if (std.mem.eql(u8, op, "stat") or std.mem.eql(u8, op, "lstat")) {
        const path_z = allocator.dupeSentinel(u8, path, 0) catch |err| return failure(c, object, err);
        defer allocator.free(path_z);
        var stat: DescriptorStat = undefined;
        switch (pathStat(path_z, std.mem.eql(u8, op, "lstat"), &stat)) {
            .ok => {},
            .err => |err| return nativeFailure(c, object, err, op),
            .unsupported => return failure(c, object, error.Unsupported),
        }
        populateStatObject(c, object, stat);
    } else return failure(c, object, error.Unsupported);
    return @ptrCast(object);
}

/// Dir.statFile folds ENOTDIR into ENOENT. Preserve the kernel errno
/// before applying Node's distinct stat/lstat throwIfNoEntry policies.
fn pathStat(path: [:0]const u8, no_follow: bool, result: *DescriptorStat) CopyResult {
    const native_linux = builtin.os.tag == .linux;
    const flags: u32 = if (no_follow) std.c.AT.SYMLINK_NOFOLLOW else 0;
    while (true) {
        const status = if (native_linux) blk: {
            var fields = std.os.linux.STATX.BASIC_STATS;
            fields.BTIME = true;
            break :blk std.c.statx(std.c.AT.FDCWD, path, flags, fields, result);
        } else std.c.fstatat(std.c.AT.FDCWD, path, result, flags);
        const err = std.posix.errno(status);
        if (err == .SUCCESS) break;
        if (err != .INTR) return .{ .err = err };
    }
    if (native_linux) {
        const available: u32 = @bitCast(result.mask);
        const required: u32 = @bitCast(std.os.linux.STATX.BASIC_STATS);
        if (available & required != required) return .unsupported;
    }
    return .ok;
}

const stat_fields = 17;

/// Write a path's status to the Float64Array given, and return undefined, or
/// what went wrong as `operation` does. Building an object here would take a
/// call into the engine for every one of its properties.
fn statFields(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 3 or args[0] == null or args[2] == null) return statFailure(c, .unsupported, "stat");
    const no_follow = api.JSValueToBoolean(c, args[1]);
    const name: []const u8 = if (no_follow) "lstat" else "stat";
    const allocator = std.heap.smp_allocator;
    const path = string(c, args[0], allocator) orelse return statFailure(c, .unsupported, name);
    defer allocator.free(path);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return statFailure(c, .unsupported, name);
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return statFailure(c, .unsupported, name);
    defer allocator.free(path_z);
    var stat: DescriptorStat = undefined;
    const outcome = pathStat(path_z, no_follow, &stat);
    if (outcome != .ok) return statFailure(c, outcome, name);

    const target: *types.JSObject = @ptrCast(args[2].?);
    if (api.JSObjectGetTypedArrayLength(c, target, null) < stat_fields) return statFailure(c, .unsupported, name);
    const bytes = api.JSObjectGetTypedArrayBytesPtr(c, target, null) orelse return statFailure(c, .unsupported, name);
    const fields: *[stat_fields]f64 = @ptrCast(@alignCast(bytes));
    const times = statTimes(stat);
    fields.* = .{
        statDevice(stat),
        @floatFromInt(stat.mode),
        @floatFromInt(stat.nlink),
        @floatFromInt(stat.uid),
        @floatFromInt(stat.gid),
        @floatFromInt(stat.blksize),
        @floatFromInt(stat.ino),
        @floatFromInt(stat.size),
        @floatFromInt(stat.blocks),
        @floatFromInt(times.access.sec),
        @floatFromInt(times.access.nsec),
        @floatFromInt(times.modify.sec),
        @floatFromInt(times.modify.nsec),
        @floatFromInt(times.change.sec),
        @floatFromInt(times.change.nsec),
        @floatFromInt(times.birth.sec),
        @floatFromInt(times.birth.nsec),
    };
    return api.JSValueMakeUndefined(c);
}

fn statFailure(c: *types.JSContextRef, outcome: CopyResult, name: []const u8) ?*types.JSValue {
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    return switch (outcome) {
        .err => |err| nativeFailure(c, object, err, name),
        else => failure(c, object, error.Unsupported),
    };
}

fn statDevice(stat: DescriptorStat) f64 {
    return if (builtin.os.tag == .linux)
        @floatFromInt((@as(u64, stat.dev_major) << 20) | @as(u64, stat.dev_minor))
    else
        @floatFromInt(stat.dev);
}

fn statTimes(stat: DescriptorStat) StatTimes {
    if (builtin.os.tag == .linux) return .{
        .access = stat.atime,
        .modify = stat.mtime,
        .change = stat.ctime,
        .birth = if (stat.mask.BTIME) stat.btime else stat.ctime,
    };
    return .{
        .access = stat.atime(),
        .modify = stat.mtime(),
        .change = stat.ctime(),
        .birth = if (builtin.os.tag == .macos) stat.birthtime() else stat.ctime(),
    };
}

const StatTime = if (builtin.os.tag == .linux) @FieldType(DescriptorStat, "atime") else std.c.timespec;
const StatTimes = struct { access: StatTime, modify: StatTime, change: StatTime, birth: StatTime };

fn populateStatObject(c: *types.JSContextRef, object: *types.JSObject, stat: DescriptorStat) void {
    const native_linux = builtin.os.tag == .linux;
    const kind: std.Io.File.Kind = switch (stat.mode & std.c.S.IFMT) {
        std.c.S.IFREG => .file,
        std.c.S.IFDIR => .directory,
        std.c.S.IFLNK => .sym_link,
        std.c.S.IFBLK => .block_device,
        std.c.S.IFCHR => .character_device,
        std.c.S.IFIFO => .named_pipe,
        std.c.S.IFSOCK => .unix_domain_socket,
        else => .unknown,
    };
    var identity_buffer: [96]u8 = undefined;
    const identity = if (native_linux)
        std.fmt.bufPrint(&identity_buffer, "{d}:{d}:{d}", .{ stat.dev_major, stat.dev_minor, stat.ino }) catch unreachable
    else
        std.fmt.bufPrint(&identity_buffer, "{d}:{d}", .{ stat.dev, stat.ino }) catch unreachable;
    const times = statTimes(stat);
    var ns_buf: [48]u8 = undefined;
    set(c, object, "identity", text(c, identity));
    set(c, object, "kind", text(c, @tagName(kind)));
    set(c, object, "dev", api.JSValueMakeNumber(c, statDevice(stat)));
    set(c, object, "mode", api.JSValueMakeNumber(c, @floatFromInt(stat.mode)));
    set(c, object, "size", api.JSValueMakeNumber(c, @floatFromInt(stat.size)));
    set(c, object, "ino", api.JSValueMakeNumber(c, @floatFromInt(stat.ino)));
    set(c, object, "nlink", api.JSValueMakeNumber(c, @floatFromInt(stat.nlink)));
    set(c, object, "uid", api.JSValueMakeNumber(c, @floatFromInt(stat.uid)));
    set(c, object, "gid", api.JSValueMakeNumber(c, @floatFromInt(stat.gid)));
    set(c, object, "blksize", api.JSValueMakeNumber(c, @floatFromInt(stat.blksize)));
    set(c, object, "blocks", api.JSValueMakeNumber(c, @floatFromInt(stat.blocks)));
    set(c, object, "mtimeMs", api.JSValueMakeNumber(c, statTimeMillis(times.modify)));
    set(c, object, "ctimeMs", api.JSValueMakeNumber(c, statTimeMillis(times.change)));
    set(c, object, "atimeMs", api.JSValueMakeNumber(c, statTimeMillis(times.access)));
    set(c, object, "birthtimeMs", api.JSValueMakeNumber(c, statTimeMillis(times.birth)));
    set(c, object, "_mtimeNs", text(c, statTimeNanosString(&ns_buf, times.modify)));
    set(c, object, "_ctimeNs", text(c, statTimeNanosString(&ns_buf, times.change)));
    set(c, object, "_atimeNs", text(c, statTimeNanosString(&ns_buf, times.access)));
    set(c, object, "_birthtimeNs", text(c, statTimeNanosString(&ns_buf, times.birth)));
}

fn statTimeNanosString(buf: *[48]u8, time: anytype) []const u8 {
    const ns: i128 = @as(i128, @intCast(time.sec)) * 1_000_000_000 + @as(i128, @intCast(time.nsec));
    return std.fmt.bufPrint(buf, "{d}", .{ns}) catch "0";
}

fn statTimeMillis(time: anytype) f64 {
    return @as(f64, @floatFromInt(time.sec)) * 1000 + @as(f64, @floatFromInt(time.nsec)) / 1_000_000;
}

fn dirOpen(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    const host = active orelse return failure(c, object, error.Unsupported);
    if (host.ctx != c or count < 1 or args[0] == null) return failure(c, object, error.Unsupported);
    const allocator = std.heap.smp_allocator;
    const path = string(c, args[0], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(path);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return failure(c, object, error.Unsupported);
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return failure(c, object, error.OutOfMemory);
    defer allocator.free(path_z);
    const dir = std.c.opendir(path_z.ptr) orelse {
        return nativeFailure(c, object, @enumFromInt(std.c._errno().*), "opendir");
    };
    const handle = host.owned_dirs.adopt(dir) catch return failure(c, object, error.OutOfMemory);
    set(c, object, "handle", api.JSValueMakeNumber(c, @floatFromInt(handle)));
    return @ptrCast(object);
}

fn dirRead(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    const host = active orelse return failure(c, object, error.Unsupported);
    if (host.ctx != c or count < 1 or !api.JSValueIsNumber(c, args[0])) return failure(c, object, error.Unsupported);
    const num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(num) or num < 1 or num > std.math.maxInt(u32)) return failure(c, object, error.Unsupported);
    const handle: u32 = @intFromFloat(num);
    const dir = host.owned_dirs.get(handle) orelse {
        set(c, object, "error", text(c, "ERR_DIR_CLOSED"));
        return @ptrCast(object);
    };
    while (true) {
        std.c._errno().* = 0;
        const ent = std.c.readdir(dir) orelse {
            const errno_val = std.c._errno().*;
            if (errno_val != 0) return nativeFailure(c, object, @enumFromInt(errno_val), "readdir");
            set(c, object, "eof", api.JSValueMakeBoolean(c, true));
            return @ptrCast(object);
        };
        const name_slice = std.mem.sliceTo(&ent.name, 0);
        if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
        const kind_str: []const u8 = switch (ent.type) {
            std.c.DT.REG => "file",
            std.c.DT.DIR => "dir",
            std.c.DT.LNK => "symlink",
            std.c.DT.BLK => "block",
            std.c.DT.CHR => "char",
            std.c.DT.FIFO => "fifo",
            std.c.DT.SOCK => "socket",
            else => "unknown",
        };
        const allocator = std.heap.smp_allocator;
        const encoded = allocator.alloc(u8, name_slice.len * 2) catch return failure(c, object, error.OutOfMemory);
        defer allocator.free(encoded);
        const digits = "0123456789abcdef";
        for (name_slice, 0..) |b, i| {
            encoded[i * 2] = digits[b >> 4];
            encoded[i * 2 + 1] = digits[b & 0xf];
        }
        set(c, object, "nameHex", text(c, encoded));
        set(c, object, "kind", text(c, kind_str));
        return @ptrCast(object);
    }
}

fn dirClose(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeBoolean(c, false);
    if (host.ctx != c or count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(num) or num < 1 or num > std.math.maxInt(u32)) return api.JSValueMakeBoolean(c, false);
    return api.JSValueMakeBoolean(c, host.owned_dirs.close(@intFromFloat(num)));
}

fn appendHex(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    const digits = "0123456789abcdef";
    try buf.ensureUnusedCapacity(allocator, bytes.len * 2);
    for (bytes) |b| {
        buf.appendAssumeCapacity(digits[b >> 4]);
        buf.appendAssumeCapacity(digits[b & 0x0f]);
    }
}

fn kindCodeFromDirent(dtype: u8, full_path_z: ?[:0]const u8) u8 {
    return switch (dtype) {
        std.c.DT.REG => 'f',
        std.c.DT.DIR => 'd',
        std.c.DT.LNK => 'l',
        std.c.DT.BLK => 'b',
        std.c.DT.CHR => 'c',
        std.c.DT.FIFO => 'p',
        std.c.DT.SOCK => 's',
        else => blk: {
            if (full_path_z) |pz| {
                // Zig omits the libc-specific Linux stat ABI; see descriptorStat.
                const native_linux = builtin.os.tag == .linux;
                var st: DescriptorStat = undefined;
                const status = if (native_linux)
                    std.c.statx(std.c.AT.FDCWD, pz.ptr, std.c.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &st)
                else
                    std.c.fstatat(std.c.AT.FDCWD, pz.ptr, &st, std.c.AT.SYMLINK_NOFOLLOW);
                if (status == 0) {
                    const fmt = st.mode & std.c.S.IFMT;
                    if (fmt == std.c.S.IFREG) break :blk 'f';
                    if (fmt == std.c.S.IFDIR) break :blk 'd';
                    if (fmt == std.c.S.IFLNK) break :blk 'l';
                    if (fmt == std.c.S.IFBLK) break :blk 'b';
                    if (fmt == std.c.S.IFCHR) break :blk 'c';
                    if (fmt == std.c.S.IFIFO) break :blk 'p';
                    if (fmt == std.c.S.IFSOCK) break :blk 's';
                }
            }
            break :blk 'u';
        },
    };
}

/// Native POSIX raw-byte readdir (supports recursive traversal with at most 1
/// open DIR* descriptor at a time — closes parent DIR* before descending — and
/// preserves raw POSIX filename bytes for encoding: 'buffer' / latin1 / hex).
fn readdirRaw(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    const host = active orelse return failure(c, object, error.Unsupported);
    if (host.ctx != c or count < 3 or args[0] == null) return failure(c, object, error.Unsupported);

    const allocator = std.heap.smp_allocator;
    const root_path = string(c, args[0], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(root_path);
    if (std.mem.indexOfScalar(u8, root_path, 0) != null) return failure(c, object, error.Unsupported);
    const with_types = api.JSValueToBoolean(c, args[1]);
    const recursive = api.JSValueToBoolean(c, args[2]);

    // Output format: one record per line: "<kind_char><parent_rel_hex>\t<name_hex>\n"
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    var queue: std.ArrayList([]u8) = .empty;
    defer {
        for (queue.items) |item| allocator.free(item);
        queue.deinit(allocator);
    }
    const initial = allocator.dupe(u8, "") catch return failure(c, object, error.OutOfMemory);
    queue.append(allocator, initial) catch {
        allocator.free(initial);
        return failure(c, object, error.OutOfMemory);
    };

    var total_entries: usize = 0;
    var q_idx: usize = 0;
    while (q_idx < queue.items.len) : (q_idx += 1) {
        const rel = queue.items[q_idx];
        const dir_path_z = if (rel.len == 0)
            allocator.dupeSentinel(u8, root_path, 0) catch return failure(c, object, error.OutOfMemory)
        else blk: {
            const need_sep = root_path.len > 0 and root_path[root_path.len - 1] != '/';
            const joined = allocator.allocSentinel(u8, root_path.len + (if (need_sep) @as(usize, 1) else 0) + rel.len, 0) catch
                return failure(c, object, error.OutOfMemory);
            @memcpy(joined[0..root_path.len], root_path);
            var pos = root_path.len;
            if (need_sep) {
                joined[pos] = '/';
                pos += 1;
            }
            @memcpy(joined[pos .. pos + rel.len], rel);
            break :blk joined;
        };
        defer allocator.free(dir_path_z);

        const dir = std.c.opendir(dir_path_z.ptr) orelse {
            const err_e: std.posix.E = @enumFromInt(std.c._errno().*);
            if (q_idx == 0) return nativeFailure(c, object, err_e, "scandir");
            // In recursive mode, skip unreadable or vanished subdirectories rather than leaking FDs
            if (err_e == .NOENT or err_e == .NOTDIR) continue;
            return nativeFailure(c, object, err_e, "scandir");
        };

        var subdirs: std.ArrayList([]u8) = .empty;
        defer {
            for (subdirs.items) |sd| allocator.free(sd);
            subdirs.deinit(allocator);
        }

        {
            defer _ = std.c.closedir(dir);
            while (true) {
                std.c._errno().* = 0;
                const ent = std.c.readdir(dir) orelse {
                    const errno_val = std.c._errno().*;
                    if (errno_val != 0) return nativeFailure(c, object, @enumFromInt(errno_val), "readdir");
                    break;
                };
                const name_slice = std.mem.sliceTo(&ent.name, 0);
                if (std.mem.eql(u8, name_slice, ".") or std.mem.eql(u8, name_slice, "..")) continue;
                total_entries += 1;
                if (total_entries > 250_000) return failure(c, object, error.StreamTooLong);

                var kind_ch: u8 = 'u';
                if (with_types or recursive) {
                    if (ent.type == std.c.DT.UNKNOWN) {
                        const need_sep = dir_path_z.len > 0 and dir_path_z[dir_path_z.len - 1] != '/';
                        const full_z = allocator.allocSentinel(u8, dir_path_z.len + (if (need_sep) @as(usize, 1) else 0) + name_slice.len, 0) catch
                            return failure(c, object, error.OutOfMemory);
                        defer allocator.free(full_z);
                        @memcpy(full_z[0..dir_path_z.len], dir_path_z);
                        var pos = dir_path_z.len;
                        if (need_sep) {
                            full_z[pos] = '/';
                            pos += 1;
                        }
                        @memcpy(full_z[pos .. pos + name_slice.len], name_slice);
                        kind_ch = kindCodeFromDirent(ent.type, full_z);
                    } else {
                        kind_ch = kindCodeFromDirent(ent.type, null);
                    }
                }

                out.append(allocator, kind_ch) catch return failure(c, object, error.OutOfMemory);
                appendHex(&out, allocator, rel) catch return failure(c, object, error.OutOfMemory);
                out.append(allocator, '\t') catch return failure(c, object, error.OutOfMemory);
                appendHex(&out, allocator, name_slice) catch return failure(c, object, error.OutOfMemory);
                out.append(allocator, '\n') catch return failure(c, object, error.OutOfMemory);

                if (recursive and kind_ch == 'd') {
                    const next_rel = if (rel.len == 0)
                        allocator.dupe(u8, name_slice) catch return failure(c, object, error.OutOfMemory)
                    else blk: {
                        const buf = allocator.alloc(u8, rel.len + 1 + name_slice.len) catch return failure(c, object, error.OutOfMemory);
                        @memcpy(buf[0..rel.len], rel);
                        buf[rel.len] = '/';
                        @memcpy(buf[rel.len + 1 ..], name_slice);
                        break :blk buf;
                    };
                    subdirs.append(allocator, next_rel) catch {
                        allocator.free(next_rel);
                        return failure(c, object, error.OutOfMemory);
                    };
                }
            }
        }
        // DIR* is now closed! Append discovered subdirs to worklist.
        for (subdirs.items) |sd| {
            queue.append(allocator, sd) catch return failure(c, object, error.OutOfMemory);
        }
        subdirs.items.len = 0;
    }

    const packed_str = text(c, out.items) orelse return failure(c, object, error.OutOfMemory);
    set(c, object, "packed", packed_str);
    return @ptrCast(object);
}

fn fsFdCount(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNumber(c, 0);
    if (host.ctx != c) return api.JSValueMakeNumber(c, 0);
    return api.JSValueMakeNumber(c, @floatFromInt(host.owned.entries.count() + host.owned_dirs.entries.count()));
}

fn fsFdValid(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(num) or num < 0 or num > std.math.maxInt(c_int)) return api.JSValueMakeBoolean(c, false);
    const fd: c_int = @intFromFloat(num);
    return api.JSValueMakeBoolean(c, std.c.fcntl(fd, std.c.F.GETFD) >= 0);
}

fn watchOpen(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(object));
    defer api.JSValueUnprotect(c, @ptrCast(object));
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return failure(c, object, error.Unsupported);
    const host = active orelse return failure(c, object, error.Unsupported);
    if (host.ctx != c or count < 1 or args[0] == null) return failure(c, object, error.Unsupported);
    const allocator = std.heap.smp_allocator;
    const path = string(c, args[0], allocator) orelse return failure(c, object, error.OutOfMemory);
    defer allocator.free(path);
    if (std.mem.indexOfScalar(u8, path, 0) != null) return failure(c, object, error.Unsupported);
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return failure(c, object, error.OutOfMemory);
    defer allocator.free(path_z);

    if (comptime builtin.os.tag == .linux) {
        const IN = std.os.linux.IN;
        const ifd_rc = std.os.linux.inotify_init1(IN.NONBLOCK | IN.CLOEXEC);
        const ifd_err = std.os.linux.errno(ifd_rc);
        if (ifd_err != .SUCCESS) return nativeFailure(c, object, ifd_err, "inotify_init1");
        const ifd: c_int = @intCast(ifd_rc);
        const watch_mask: u32 = IN.MODIFY | IN.ATTRIB | IN.MOVED_FROM | IN.MOVED_TO | IN.CREATE | IN.DELETE | IN.DELETE_SELF | IN.MOVE_SELF;
        const wd_rc = std.os.linux.inotify_add_watch(ifd, path_z.ptr, watch_mask);
        const wd_err = std.os.linux.errno(wd_rc);
        if (wd_err != .SUCCESS) {
            _ = std.c.close(ifd);
            return nativeFailure(c, object, wd_err, "watch");
        }
        const wd: c_int = @intCast(wd_rc);
        const handle = host.owned_watches.adopt(.{ .kq = ifd, .fd = wd }) catch return failure(c, object, error.OutOfMemory);
        set(c, object, "handle", api.JSValueMakeNumber(c, @floatFromInt(handle)));
        return @ptrCast(object);
    }

    const fd = std.c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .EVTONLY = true }, @as(c_uint, 0));
    if (fd < 0) return nativeFailure(c, object, std.posix.errno(fd), "watch");
    const kq = std.c.kqueue();
    if (kq < 0) {
        _ = std.c.close(fd);
        return nativeFailure(c, object, std.posix.errno(kq), "kqueue");
    }
    _ = std.c.fcntl(kq, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    const vnode_flags: u32 = std.c.NOTE.DELETE | std.c.NOTE.WRITE | std.c.NOTE.EXTEND | std.c.NOTE.ATTRIB | std.c.NOTE.LINK | std.c.NOTE.RENAME | std.c.NOTE.REVOKE;
    const change = [_]std.c.Kevent{.{
        .ident = @intCast(fd),
        .filter = std.c.EVFILT.VNODE,
        .flags = std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.CLEAR,
        .fflags = vnode_flags,
        .data = 0,
        .udata = 0,
    }};
    var zero_ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    const reg = std.c.kevent(kq, &change, change.len, &.{}, 0, &zero_ts);
    if (reg < 0) {
        _ = std.c.close(fd);
        _ = std.c.close(kq);
        return nativeFailure(c, object, std.posix.errno(reg), "kevent");
    }
    const handle = host.owned_watches.adopt(.{ .kq = kq, .fd = fd }) catch return failure(c, object, error.OutOfMemory);
    set(c, object, "handle", api.JSValueMakeNumber(c, @floatFromInt(handle)));
    return @ptrCast(object);
}

fn watchPoll(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNumber(c, 0);
    const host = active orelse return api.JSValueMakeNumber(c, 0);
    if (host.ctx != c or count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNumber(c, 0);
    const num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(num) or num < 1 or num > std.math.maxInt(u32)) return api.JSValueMakeNumber(c, 0);
    const wh = host.owned_watches.get(@intFromFloat(num)) orelse return api.JSValueMakeNumber(c, -1);

    if (comptime builtin.os.tag == .linux) {
        const IN = std.os.linux.IN;
        var buf: [4096]u8 align(@alignOf(std.os.linux.inotify_event)) = undefined;
        const n = std.c.read(wh.kq, &buf, buf.len);
        if (n <= 0) return api.JSValueMakeNumber(c, 0);
        const total: usize = @intCast(n);
        var off: usize = 0;
        var out: u32 = 0;
        while (off + @sizeOf(std.os.linux.inotify_event) <= total) {
            const ev: *const std.os.linux.inotify_event = @ptrCast(@alignCast(&buf[off]));
            const step = @sizeOf(std.os.linux.inotify_event) + ev.len;
            if (step == 0 or off + step > total) break;
            if ((ev.mask & (IN.DELETE | IN.DELETE_SELF | IN.MOVED_FROM | IN.MOVED_TO | IN.MOVE_SELF)) != 0) out |= 1;
            if ((ev.mask & (IN.MODIFY | IN.ATTRIB | IN.CREATE)) != 0) out |= 2;
            off += step;
        }
        return api.JSValueMakeNumber(c, @floatFromInt(out));
    }

    var evs: [4]std.c.Kevent = undefined;
    var zero_ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    const n = std.c.kevent(wh.kq, &.{}, 0, &evs, evs.len, &zero_ts);
    if (n <= 0) return api.JSValueMakeNumber(c, 0);
    var mask: u32 = 0;
    for (evs[0..@intCast(n)]) |ev| mask |= ev.fflags;
    // Bit 1 = rename/delete/revoke, Bit 2 = change (write/extend/attrib/link)
    var out: u32 = 0;
    if ((mask & (std.c.NOTE.DELETE | std.c.NOTE.RENAME | std.c.NOTE.REVOKE)) != 0) out |= 1;
    if ((mask & (std.c.NOTE.WRITE | std.c.NOTE.EXTEND | std.c.NOTE.ATTRIB | std.c.NOTE.LINK)) != 0) out |= 2;
    return api.JSValueMakeNumber(c, @floatFromInt(out));
}

fn watchClose(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeBoolean(c, false);
    if (host.ctx != c or count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(num) or num < 1 or num > std.math.maxInt(u32)) return api.JSValueMakeBoolean(c, false);
    return api.JSValueMakeBoolean(c, host.owned_watches.close(@intFromFloat(num)));
}

fn watchCount(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNumber(c, 0);
    if (host.ctx != c) return api.JSValueMakeNumber(c, 0);
    return api.JSValueMakeNumber(c, @floatFromInt(host.owned_watches.entries.count()));
}

test "native directory names and kinds release partial allocations" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(io, .{ .sub_path = "actual.txt", .data = "bytes" });
    try temporary.dir.createDir(io, "nested", .default_dir);
    const Probe = struct {
        fn run(allocator: std.mem.Allocator, directory: std.Io.Dir) !void {
            const entries = try readDirectory(allocator, directory, ".", true);
            defer {
                for (entries) |entry| allocator.free(entry.name);
                allocator.free(entries);
            }
            try std.testing.expectEqual(@as(usize, 2), entries.len);
            for (entries) |entry| {
                if (std.mem.eql(u8, entry.name, "actual.txt")) try std.testing.expectEqual(.file, entry.kind) else {
                    try std.testing.expectEqualStrings("nested", entry.name);
                    try std.testing.expectEqual(.directory, entry.kind);
                }
            }
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{temporary.dir});
}

test "tool file UTF-8 decoder matches the Node byte-pair oracle" {
    const reference = @import("tool_file_text_reference");
    const parsed = try std.json.parseFromSlice(struct { node: []const u8, pairs: usize, text: []const u8 }, std.testing.allocator, reference.expected, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 65536), parsed.value.pairs);
    const expected = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, parsed.value.text);
    defer std.testing.allocator.free(expected);
    for (expected) |*char| char.* = std.mem.littleToNative(u16, char.*);
    const actual = try decodeToolText(std.testing.allocator, reference.bytes);
    defer std.testing.allocator.free(actual);
    try std.testing.expectEqualSlices(u16, expected, actual);
}

test "tool file UTF-8 decoder releases partial allocations on failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const actual = try decodeToolText(allocator, "\xef\xbb\xbf\x00\xf0\x9f\x9f\xa2\xed\xa0\x80suffix\xf0\x9f\x92");
            defer allocator.free(actual);
            try std.testing.expect(actual.len > 4);
            try std.testing.expectEqual(@as(u16, 0xfeff), actual[0]);
            try std.testing.expectEqual(@as(u16, 0), actual[1]);
            try std.testing.expectEqual(@as(u16, 0xfffd), actual[actual.len - 1]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "tool file reads preserve exact bytes at the inclusive limit and refuse larger files" {
    const allocator = std.testing.allocator;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const contents = try allocator.alloc(u8, tool_file_max + 1);
    defer allocator.free(contents);
    @memset(contents, 0xff);
    contents[0] = 0;
    try temporary.dir.writeFile(io, .{ .sub_path = "at-limit", .data = contents[0..tool_file_max] });
    const actual = try readToolFile(temporary.dir, "at-limit", allocator);
    defer allocator.free(actual);
    try std.testing.expectEqualSlices(u8, contents[0..tool_file_max], actual);
    try temporary.dir.writeFile(io, .{ .sub_path = "over-limit", .data = contents });
    try std.testing.expectError(error.StreamTooLong, readToolFile(temporary.dir, "over-limit", allocator));
    try std.testing.expectError(error.FileNotFound, readToolFile(temporary.dir, "missing", allocator));
    try temporary.dir.createDir(io, "directory", .default_dir);
    try std.testing.expectError(error.IsDir, readToolFile(temporary.dir, "directory", allocator));
}

test "owned native descriptors close on teardown and allocation failure" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const fd = switch (openNative("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0o600)) {
                .fd => |descriptor| descriptor,
                .err => return error.OpenFailed,
            };
            var owned: OwnedDescriptors = .{ .allocator = allocator };
            owned.adopt(fd) catch |err| {
                owned.deinit();
                const result = std.c.fcntl(fd, std.c.F.GETFD);
                try std.testing.expect(result < 0 and std.posix.errno(result) == .BADF);
                return err;
            };
            const flags = std.c.fcntl(fd, std.c.F.GETFD);
            try std.testing.expect(flags >= 0 and flags & std.c.FD_CLOEXEC != 0);
            try std.testing.expect(writeNative(fd, "actual") == null);
            owned.deinit();
            const result = std.c.fcntl(fd, std.c.F.GETFD);
            try std.testing.expect(result < 0 and std.posix.errno(result) == .BADF);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
}

test "explicit close removes ownership before descriptor reuse" {
    const fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    try std.testing.expect(fd >= 0);
    var owned: OwnedDescriptors = .{ .allocator = std.testing.allocator };
    try owned.adopt(fd);
    try std.testing.expect(owned.close(fd) == null);
    const replacement = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY, .CLOEXEC = true });
    try std.testing.expect(replacement >= 0);
    defer _ = std.c.close(replacement);
    owned.deinit();
    // A borrowed/newly reused descriptor is not owned by the expired host.
    try std.testing.expect(std.c.fcntl(replacement, std.c.F.GETFD) >= 0);
    const result = std.c.write(replacement, "actual", 6);
    try std.testing.expectEqual(@as(isize, 6), result);
}
