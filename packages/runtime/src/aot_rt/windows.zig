//! The file system and `os` calls of the AOT runtime on Windows.
//!
//! `abi.zig` uses the POSIX calls of libc elsewhere. The C runtime of Windows
//! has no `stat`, `readdir`, `realpath`, `uname` or `sysconf`, and its narrow
//! calls read paths in the ANSI code page, so everything here goes through the
//! wide Win32 API. Results follow what Node (libuv) reports on Windows.
//!
//! Text is WTF-8 on this side and WTF-16 on the other. Calls that fail return
//! null or false; the callers decide what the program sees.

const std = @import("std");

const HANDLE = std.os.windows.HANDLE;
const INVALID_HANDLE_VALUE = std.os.windows.INVALID_HANDLE_VALUE;

const FileTime = extern struct {
    low: u32,
    high: u32,

    fn ticks(self: FileTime) i64 {
        return @bitCast((@as(u64, self.high) << 32) | self.low);
    }

    fn fromUnixSeconds(seconds: f64) FileTime {
        const whole = @floor(seconds);
        const since_1970 = std.math.lossyCast(i64, whole) *| ticks_per_s +|
            std.math.lossyCast(i64, (seconds - whole) * ticks_per_s);
        const bits: u64 = @intCast(@max(since_1970 +| ticks_to_1970, 0));
        return .{ .low = @truncate(bits), .high = @truncate(bits >> 32) };
    }
};

/// File times count 100 ns ticks since 1601.
const ticks_per_s = 10_000_000;
const ticks_to_1970: i64 = 11_644_473_600 * ticks_per_s;

const FileInformation = extern struct {
    attributes: u32,
    created: FileTime,
    accessed: FileTime,
    written: FileTime,
    volume_serial: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};

const FindData = extern struct {
    attributes: u32,
    created: FileTime,
    accessed: FileTime,
    written: FileTime,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    name: [260]u16,
    short_name: [14]u16,
};

const MemoryStatus = extern struct {
    length: u32 = @sizeOf(MemoryStatus),
    load: u32 = 0,
    total_phys: u64 = 0,
    avail_phys: u64 = 0,
    total_page_file: u64 = 0,
    avail_page_file: u64 = 0,
    total_virtual: u64 = 0,
    avail_virtual: u64 = 0,
    avail_extended_virtual: u64 = 0,
};

const SystemInfo = extern struct {
    processor_architecture: u16,
    reserved: u16,
    page_size: u32,
    min_address: ?*anyopaque,
    max_address: ?*anyopaque,
    active_processor_mask: usize,
    number_of_processors: u32,
    processor_type: u32,
    allocation_granularity: u32,
    processor_level: u16,
    processor_revision: u16,
};

const VersionInfo = extern struct {
    size: u32 = @sizeOf(VersionInfo),
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 0,
    service_pack: [128]u16 = @splat(0),
};

const ProcessBasicInformation = extern struct {
    exit_status: usize,
    peb: usize,
    affinity_mask: usize,
    base_priority: usize,
    pid: usize,
    parent_pid: usize,
};

const FILE_READ_ATTRIBUTES: u32 = 0x80;
const FILE_WRITE_ATTRIBUTES: u32 = 0x100;
const FILE_APPEND_DATA: u32 = 0x4;
const SYNCHRONIZE: u32 = 0x0010_0000;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;
const SHARE_ALL: u32 = 0x7;
const CREATE_ALWAYS: u32 = 2;
const OPEN_EXISTING: u32 = 3;
const OPEN_ALWAYS: u32 = 4;
const FILE_ATTRIBUTE_READONLY: u32 = 0x1;
const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x0020_0000;
const INVALID_FILE_ATTRIBUTES: u32 = 0xffff_ffff;
const LCMAP_LOWERCASE: u32 = 0x100;
const FILE_TYPE_CHAR: u32 = 2;
const FSCTL_GET_REPARSE_POINT: u32 = 0x0009_00a8;
const IO_REPARSE_TAG_SYMLINK: u32 = 0xa000_000c;
const IO_REPARSE_TAG_MOUNT_POINT: u32 = 0xa000_0003;
const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_SHARING_VIOLATION: u32 = 32;
const ERROR_HANDLE_EOF: u32 = 38;
const ERROR_BROKEN_PIPE: u32 = 109;
const ERROR_ALREADY_EXISTS: u32 = 183;

extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn SetLastError(code: u32) callconv(.winapi) void;
extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn ReadFile(file: HANDLE, buf: [*]u8, len: u32, read: *u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn WriteFile(file: HANDLE, buf: [*]const u8, len: u32, written: *u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn SetFilePointerEx(file: HANDLE, distance: i64, new_pos: ?*i64, method: u32) callconv(.winapi) c_int;
extern "kernel32" fn SetEndOfFile(file: HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn SetFileTime(file: HANDLE, created: ?*const FileTime, accessed: ?*const FileTime, written: ?*const FileTime) callconv(.winapi) c_int;
extern "kernel32" fn GetFileType(file: HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandle(file: HANDLE, info: *FileInformation) callconv(.winapi) c_int;
extern "kernel32" fn GetFinalPathNameByHandleW(file: HANDLE, buf: [*]u16, len: u32, flags: u32) callconv(.winapi) u32;
extern "kernel32" fn DeviceIoControl(device: HANDLE, code: u32, in: ?*const anyopaque, in_len: u32, out: ?*anyopaque, out_len: u32, returned: *u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn SetFileAttributesW(name: [*:0]const u16, attributes: u32) callconv(.winapi) c_int;
extern "kernel32" fn GetFullPathNameW(name: [*:0]const u16, len: u32, buf: [*]u16, file_part: ?*?[*:0]u16) callconv(.winapi) u32;
extern "kernel32" fn CreateDirectoryW(name: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn RemoveDirectoryW(name: [*:0]const u16) callconv(.winapi) c_int;
extern "kernel32" fn DeleteFileW(name: [*:0]const u16) callconv(.winapi) c_int;
extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) c_int;
extern "kernel32" fn CreateSymbolicLinkW(link: [*:0]const u16, target: [*:0]const u16, flags: u32) callconv(.winapi) u8;
extern "kernel32" fn FindFirstFileW(name: [*:0]const u16, data: *FindData) callconv(.winapi) HANDLE;
extern "kernel32" fn FindNextFileW(find: HANDLE, data: *FindData) callconv(.winapi) c_int;
extern "kernel32" fn FindClose(find: HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentDirectoryW(len: u32, buf: [*]u16) callconv(.winapi) u32;
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: ?[*]u16, len: u32) callconv(.winapi) u32;
extern "kernel32" fn GetComputerNameExW(kind: c_int, buf: [*]u16, len: *u32) callconv(.winapi) c_int;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn GetProcessAffinityMask(process: HANDLE, process_mask: *usize, system_mask: *usize) callconv(.winapi) c_int;
extern "kernel32" fn GetActiveProcessorCount(group: u16) callconv(.winapi) u32;
extern "kernel32" fn GetSystemInfo(info: *SystemInfo) callconv(.winapi) void;
extern "kernel32" fn GlobalMemoryStatusEx(status: *MemoryStatus) callconv(.winapi) c_int;
extern "kernel32" fn LCMapStringEx(locale: [*:0]const u16, flags: u32, src: [*]const u16, src_len: c_int, dst: [*]u16, dst_len: c_int, version: ?*anyopaque, reserved: ?*anyopaque, sort_handle: usize) callconv(.winapi) c_int;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "ntdll" fn RtlGetVersion(info: *VersionInfo) callconv(.winapi) i32;
extern "ntdll" fn NtQueryInformationProcess(process: HANDLE, class: u32, info: *anyopaque, len: u32, returned: ?*u32) callconv(.winapi) i32;
extern "advapi32" fn OpenProcessToken(process: HANDLE, access: u32, token: *HANDLE) callconv(.winapi) c_int;
extern "advapi32" fn RegGetValueW(key: usize, sub_key: [*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, len: *u32) callconv(.winapi) i32;
extern "userenv" fn GetUserProfileDirectoryW(token: HANDLE, buf: [*]u16, len: *u32) callconv(.winapi) c_int;

// ---- Paths ----

pub fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

const WidePath = [8192]u16;

/// A path as the Win32 API takes it. Calls accept `/` and `\` alike.
fn toWide(path: []const u8, buf: *WidePath) ?[*:0]const u16 {
    // One byte never becomes more than one unit.
    if (path.len == 0 or path.len >= buf.len) return null;
    const len = std.unicode.wtf8ToWtf16Le(buf, path) catch return null;
    buf[len] = 0;
    // Directories stop at 248 units and files at 260 without the `\\?\` form,
    // which has to be a full path and gets no clean-up from the system.
    if (len < 248 or std.mem.startsWith(u8, path, "\\\\?\\") or std.mem.startsWith(u8, path, "\\\\.\\")) return @ptrCast(buf);
    var full: WidePath = undefined;
    const full_len = GetFullPathNameW(@ptrCast(buf), full.len, &full, null);
    if (full_len == 0 or full_len >= full.len) return null;
    const is_unc = full[0] == '\\' and full[1] == '\\';
    const prefix = if (is_unc) std.unicode.wtf8ToWtf16LeStringLiteral("\\\\?\\UNC\\") else std.unicode.wtf8ToWtf16LeStringLiteral("\\\\?\\");
    const rest = full[if (is_unc) 2 else 0..full_len];
    if (prefix.len + rest.len >= buf.len) return null;
    @memcpy(buf[0..prefix.len], prefix);
    @memcpy(buf[prefix.len..][0..rest.len], rest);
    buf[prefix.len + rest.len] = 0;
    return @ptrCast(buf);
}

/// Null when the text does not fit.
fn toNarrow(wide: []const u16, out: []u8) ?[]u8 {
    if (std.unicode.calcWtf8Len(wide) > out.len) return null;
    return out[0..std.unicode.wtf16LeToWtf8(out, wide)];
}

/// Lowercases in place, one unit for each unit and the same in every locale.
pub fn lowercase(units: []u16) void {
    // The call takes no empty text.
    if (units.len == 0) return;
    const invariant_locale = std.unicode.wtf8ToWtf16LeStringLiteral("");
    const len: c_int = @intCast(units.len);
    _ = LCMapStringEx(invariant_locale, LCMAP_LOWERCASE, units.ptr, len, units.ptr, len, null, null, 0);
}

/// Takes the `\\?\` form of a full path back to the one people write.
fn withoutPrefix(path: []u16) []u16 {
    const unc = std.unicode.wtf8ToWtf16LeStringLiteral("\\\\?\\UNC\\");
    if (std.mem.startsWith(u16, path, unc)) {
        path[6] = '\\';
        return path[6..];
    }
    if (std.mem.startsWith(u16, path, std.unicode.wtf8ToWtf16LeStringLiteral("\\\\?\\"))) return path[4..];
    return path;
}

// ---- File system ----

pub const File = struct {
    handle: HANDLE,

    fn open(path: []const u8, rights: u32, disposition: u32, flags: u32) ?File {
        var buf: WidePath = undefined;
        const name = toWide(path, &buf) orelse return null;
        const handle = CreateFileW(name, rights, SHARE_ALL, null, disposition, flags, null);
        return if (handle == INVALID_HANDLE_VALUE) null else .{ .handle = handle };
    }

    /// A directory opens as well, and then fails to read, as with POSIX `open`.
    pub fn openRead(path: []const u8) ?File {
        return open(path, GENERIC_READ, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS);
    }

    pub fn openWrite(path: []const u8, append: bool) ?File {
        return if (append)
            open(path, FILE_APPEND_DATA | FILE_WRITE_ATTRIBUTES | SYNCHRONIZE, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL)
        else
            open(path, GENERIC_WRITE, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL);
    }

    /// Zero at the end of the file, null on an error.
    pub fn read(self: File, buf: []u8) ?usize {
        var n: u32 = 0;
        if (ReadFile(self.handle, buf.ptr, @intCast(@min(buf.len, 1 << 30)), &n, null) != 0) return n;
        return switch (GetLastError()) {
            ERROR_HANDLE_EOF, ERROR_BROKEN_PIPE => 0,
            else => null,
        };
    }

    pub fn writeAll(self: File, bytes: []const u8) bool {
        var off: usize = 0;
        while (off < bytes.len) {
            var n: u32 = 0;
            if (WriteFile(self.handle, bytes.ptr + off, @intCast(@min(bytes.len - off, 1 << 30)), &n, null) == 0 or n == 0) return false;
            off += n;
        }
        return true;
    }

    pub fn close(self: File) void {
        _ = CloseHandle(self.handle);
    }
};

/// The entries of a directory without `.` and `..`.
pub const Dir = struct {
    find: HANDLE,
    data: FindData,
    has_entry: bool = true,
    name_buf: [260 * 3]u8 = undefined,

    // Not inline: `fsRmTreeZ` recurses, and the path buffers are large.
    pub noinline fn open(dir: []const u8) ?Dir {
        var pattern: [4096 + 2]u8 = undefined;
        if (dir.len == 0 or dir.len + 2 > pattern.len) return null;
        @memcpy(pattern[0..dir.len], dir);
        var len = dir.len;
        // `C:` is the current directory of that drive, and `C:\` its root.
        if (!isSep(dir[dir.len - 1]) and dir[dir.len - 1] != ':') {
            pattern[len] = '\\';
            len += 1;
        }
        pattern[len] = '*';
        var buf: WidePath = undefined;
        const name = toWide(pattern[0 .. len + 1], &buf) orelse return null;
        var self: Dir = .{ .find = undefined, .data = undefined };
        self.find = FindFirstFileW(name, &self.data);
        return if (self.find == INVALID_HANDLE_VALUE) null else self;
    }

    /// The name stays valid until the next call.
    pub fn next(self: *Dir) ?[]const u8 {
        while (self.has_entry) {
            const len = std.unicode.wtf16LeToWtf8(&self.name_buf, std.mem.sliceTo(&self.data.name, 0));
            self.has_entry = FindNextFileW(self.find, &self.data) != 0;
            const name = self.name_buf[0..len];
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return name;
        }
        return null;
    }

    pub fn close(self: *Dir) void {
        _ = FindClose(self.find);
    }
};

pub const Stat = struct {
    kind: enum { file, directory, symlink, character_device },
    size: i64,
    mtime_sec: i64,
    mtime_nsec: i64,

    fn init(attributes: u32, size_high: u32, size_low: u32, written: FileTime) Stat {
        const since_1970 = written.ticks() - ticks_to_1970;
        const is_dir = attributes & FILE_ATTRIBUTE_DIRECTORY != 0;
        return .{
            .kind = if (is_dir) .directory else .file,
            .size = if (is_dir) 0 else @bitCast((@as(u64, size_high) << 32) | size_low),
            .mtime_sec = @divFloor(since_1970, ticks_per_s),
            .mtime_nsec = @mod(since_1970, ticks_per_s) * 100,
        };
    }
};

/// What is at a path, or at the end of its links when `follow` is set.
pub noinline fn stat(path: []const u8, follow: bool) ?Stat {
    const flags = FILE_FLAG_BACKUP_SEMANTICS | if (follow) 0 else FILE_FLAG_OPEN_REPARSE_POINT;
    const file = File.open(path, FILE_READ_ATTRIBUTES, OPEN_EXISTING, flags) orelse return switch (GetLastError()) {
        // Another program holds the file (`C:\pagefile.sys`), but its directory still lists it.
        ERROR_ACCESS_DENIED, ERROR_SHARING_VIOLATION => statFromDirectory(path),
        else => null,
    };
    defer file.close();
    if (GetFileType(file.handle) == FILE_TYPE_CHAR) return .{ .kind = .character_device, .size = 0, .mtime_sec = 0, .mtime_nsec = 0 };
    var info: FileInformation = undefined;
    if (GetFileInformationByHandle(file.handle, &info) == 0) return null;
    var result: Stat = .init(info.attributes, info.size_high, info.size_low, info.written);
    if (!follow and info.attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0) {
        var target: [reparse_max * 3 / 2]u8 = undefined;
        if (linkTarget(file, &target)) |t| {
            result.kind = .symlink;
            result.size = @intCast(t.len);
        } else {
            // A cloud file or a deduplicated one: the system resolves it, and it is no link.
            return stat(path, true) orelse result;
        }
    }
    return result;
}

fn statFromDirectory(path: []const u8) ?Stat {
    var buf: WidePath = undefined;
    const name = toWide(path, &buf) orelse return null;
    var data: FindData = undefined;
    const find = FindFirstFileW(name, &data);
    if (find == INVALID_HANDLE_VALUE) return null;
    _ = FindClose(find);
    if (data.attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0) return null;
    return .init(data.attributes, data.size_high, data.size_low, data.written);
}

/// A dangling link does not exist, although it has attributes.
pub fn exists(path: []const u8) bool {
    const attributes = getAttributes(path) orelse return false;
    return attributes & FILE_ATTRIBUTE_REPARSE_POINT == 0 or stat(path, true) != null;
}

/// Windows has no read or execute bits here, and a read-only directory still takes new files.
pub fn access(path: []const u8, want_write: bool) bool {
    const attributes = getAttributes(path) orelse return false;
    return !want_write or attributes & FILE_ATTRIBUTE_READONLY == 0 or attributes & FILE_ATTRIBUTE_DIRECTORY != 0;
}

fn getAttributes(path: []const u8) ?u32 {
    var buf: WidePath = undefined;
    const attributes = GetFileAttributesW(toWide(path, &buf) orelse return null);
    return if (attributes == INVALID_FILE_ATTRIBUTES) null else attributes;
}

/// The owner's write bit is the only one Windows keeps, as the read-only attribute.
pub fn chmod(path: []const u8, mode: u32) bool {
    var buf: WidePath = undefined;
    const name = toWide(path, &buf) orelse return false;
    const attributes = GetFileAttributesW(name);
    if (attributes == INVALID_FILE_ATTRIBUTES) return false;
    const wanted = if (mode & 0o200 != 0) attributes & ~FILE_ATTRIBUTE_READONLY else attributes | FILE_ATTRIBUTE_READONLY;
    return SetFileAttributesW(name, wanted) != 0;
}

pub fn mkdir(path: []const u8) bool {
    var buf: WidePath = undefined;
    return CreateDirectoryW(toWide(path, &buf) orelse return false, null) != 0;
}

/// Removes an empty directory.
pub fn rmdir(path: []const u8) bool {
    return remove(path, true);
}

/// Removes a file or a link, and of a link to a directory only the link.
pub fn unlink(path: []const u8) bool {
    return remove(path, false);
}

noinline fn remove(path: []const u8, want_dir: bool) bool {
    var buf: WidePath = undefined;
    const name = toWide(path, &buf) orelse return false;
    const attributes = GetFileAttributesW(name);
    if (attributes == INVALID_FILE_ATTRIBUTES) return false;
    const is_dir = attributes & FILE_ATTRIBUTE_DIRECTORY != 0;
    const is_reparse = attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
    if (want_dir and !is_dir) return false;
    if (!want_dir and is_dir and !is_reparse) return false;
    // Windows refuses to delete what is read-only, and Node deletes it all the same.
    const read_only = attributes & FILE_ATTRIBUTE_READONLY != 0;
    if (read_only) _ = SetFileAttributesW(name, attributes & ~FILE_ATTRIBUTE_READONLY);
    const removed = (if (is_dir) RemoveDirectoryW(name) else DeleteFileW(name)) != 0;
    if (!removed and read_only) _ = SetFileAttributesW(name, attributes);
    return removed;
}

pub fn rename(from: []const u8, to: []const u8) bool {
    const MOVEFILE_REPLACE_EXISTING: u32 = 1;
    var from_buf: WidePath = undefined;
    var to_buf: WidePath = undefined;
    const from_name = toWide(from, &from_buf) orelse return false;
    const to_name = toWide(to, &to_buf) orelse return false;
    return MoveFileExW(from_name, to_name, MOVEFILE_REPLACE_EXISTING) != 0;
}

pub fn truncate(path: []const u8, len: i64) bool {
    const file = File.open(path, GENERIC_WRITE, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL) orelse return false;
    defer file.close();
    return SetFilePointerEx(file.handle, len, null, 0) != 0 and SetEndOfFile(file.handle) != 0;
}

pub fn utimes(path: []const u8, atime_s: f64, mtime_s: f64) bool {
    const file = File.open(path, FILE_WRITE_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS) orelse return false;
    defer file.close();
    return SetFileTime(file.handle, null, &.fromUnixSeconds(atime_s), &.fromUnixSeconds(mtime_s)) != 0;
}

pub fn realpath(path: []const u8, out: []u8) ?[]u8 {
    const file = File.open(path, 0, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS) orelse return null;
    defer file.close();
    var buf: WidePath = undefined;
    const len = GetFinalPathNameByHandleW(file.handle, &buf, buf.len, 0);
    if (len == 0 or len >= buf.len) return null;
    return toNarrow(withoutPrefix(buf[0..len]), out);
}

/// Creates a directory named `prefix` and six random characters.
pub fn mkdtemp(prefix: []const u8, out: *[4096]u8, comptime fillRandom: fn ([]u8) void) ?[]u8 {
    const chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    if (prefix.len + 6 > out.len) return null;
    @memcpy(out[0..prefix.len], prefix);
    const path = out[0 .. prefix.len + 6];
    for (0..1000) |_| {
        var random: [6]u8 = undefined;
        fillRandom(&random);
        for (path[prefix.len..], random) |*c, r| c.* = chars[r % chars.len];
        if (mkdir(path)) return path;
        if (GetLastError() != ERROR_ALREADY_EXISTS) return null;
    }
    return null;
}

/// Windows tells links to files from links to directories. Like Node, looks at
/// the target to pick one, and takes a target that is not there for a file.
pub fn symlink(target: []const u8, link: []const u8) bool {
    const SYMBOLIC_LINK_FLAG_DIRECTORY: u32 = 1;
    const SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE: u32 = 2;
    // The target is stored as it is, so it needs `\`, and no full path.
    var target_buf: [4096:0]u16 = undefined;
    if (target.len == 0 or target.len > target_buf.len) return false;
    const target_len = std.unicode.wtf8ToWtf16Le(&target_buf, target) catch return false;
    for (target_buf[0..target_len]) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    target_buf[target_len] = 0;

    // A relative target starts from the directory of the link.
    var from_link: [8192]u8 = undefined;
    const is_relative = !isSep(target[0]) and !(target.len > 1 and target[1] == ':');
    const dir_len = if (!is_relative) 0 else if (std.mem.lastIndexOfAny(u8, link, "/\\")) |i| i + 1 else 0;
    if (dir_len + target.len > from_link.len) return false;
    @memcpy(from_link[0..dir_len], link[0..dir_len]);
    @memcpy(from_link[dir_len..][0..target.len], target);
    const target_stat = stat(from_link[0 .. dir_len + target.len], true);
    const is_dir = if (target_stat) |st| st.kind == .directory else false;

    var link_buf: WidePath = undefined;
    const link_name = toWide(link, &link_buf) orelse return false;
    const flags = SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE | if (is_dir) SYMBOLIC_LINK_FLAG_DIRECTORY else 0;
    return CreateSymbolicLinkW(link_name, &target_buf, flags) != 0;
}

pub fn readlink(path: []const u8, out: []u8) ?[]u8 {
    const file = File.open(path, FILE_READ_ATTRIBUTES, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT) orelse return null;
    defer file.close();
    return linkTarget(file, out);
}

const reparse_max = 16 * 1024;

/// Where a symbolic link or a junction points, null for anything else.
fn linkTarget(link: File, out: []u8) ?[]u8 {
    var buf: [reparse_max]u8 align(8) = undefined;
    var len: u32 = 0;
    if (DeviceIoControl(link.handle, FSCTL_GET_REPARSE_POINT, null, 0, &buf, buf.len, &len, null) == 0) return null;
    // Tag, length of the data, reserved; then offset and length of the target and
    // of its display name, for a symbolic link flags, and the text they point into.
    if (len < 16) return null;
    const tag = std.mem.readInt(u32, buf[0..4], .little);
    const text_start: usize = switch (tag) {
        IO_REPARSE_TAG_SYMLINK => 20,
        IO_REPARSE_TAG_MOUNT_POINT => 16,
        else => return null,
    };
    const start = text_start + std.mem.readInt(u16, buf[8..10], .little);
    const size = std.mem.readInt(u16, buf[10..12], .little);
    if (start + size > len or start % 2 != 0) return null;
    const bytes: []align(2) u8 = @alignCast(buf[start..][0..size]);
    var target = std.mem.bytesAsSlice(u16, bytes[0 .. size & ~@as(usize, 1)]);

    // `\??\` starts a path of the kernel: `\??\C:\dir` or `\??\UNC\server\share`.
    const has_drive = target.len >= 6 and target[5] == ':';
    if (std.mem.startsWith(u16, target, std.unicode.wtf8ToWtf16LeStringLiteral("\\??\\UNC\\"))) {
        target[6] = '\\';
        target = target[6..];
    } else if (std.mem.startsWith(u16, target, std.unicode.wtf8ToWtf16LeStringLiteral("\\??\\")) and has_drive) {
        target = target[4..];
    } else if (tag == IO_REPARSE_TAG_MOUNT_POINT) {
        // A volume mounted on a directory, which is no link.
        return null;
    }
    return toNarrow(target, out);
}

// ---- Process and system ----

pub fn currentDir(out: []u8) ?[]u8 {
    var buf: WidePath = undefined;
    const len = GetCurrentDirectoryW(buf.len, &buf);
    if (len == 0 or len >= buf.len) return null;
    return toNarrow(buf[0..len], out);
}

/// Null when the variable is not set. The caller frees the value.
pub fn getenvAlloc(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    var name_buf: [512:0]u16 = undefined;
    if (name.len == 0 or name.len > name_buf.len) return null;
    const name_len = std.unicode.wtf8ToWtf16Le(&name_buf, name) catch return null;
    name_buf[name_len] = 0;
    // The longest value Windows allows.
    const buf = allocator.alloc(u16, 32768) catch return null;
    defer allocator.free(buf);
    SetLastError(0);
    const len = GetEnvironmentVariableW(&name_buf, buf.ptr, @intCast(buf.len));
    // A variable can be set and empty.
    if (len >= buf.len or (len == 0 and GetLastError() != 0)) return null;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, buf[0..len]) catch null;
}

pub fn pid() i64 {
    return GetCurrentProcessId();
}

pub fn parentPid() i64 {
    var info: ProcessBasicInformation = undefined;
    if (NtQueryInformationProcess(GetCurrentProcess(), 0, &info, @sizeOf(ProcessBasicInformation), null) < 0) return -1;
    return @intCast(info.parent_pid);
}

/// The directory of the user's profile, for when `USERPROFILE` is not set.
pub fn profileDir(out: []u8) ?[]u8 {
    const TOKEN_QUERY: u32 = 8;
    var token: HANDLE = undefined;
    if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) return null;
    defer _ = CloseHandle(token);
    var buf: WidePath = undefined;
    var len: u32 = buf.len;
    if (GetUserProfileDirectoryW(token, &buf, &len) == 0) return null;
    return toNarrow(std.mem.sliceTo(&buf, 0), out);
}

pub fn hostname(out: []u8) ?[]u8 {
    const ComputerNameDnsHostname = 1;
    var buf: [256]u16 = undefined;
    var len: u32 = buf.len;
    if (GetComputerNameExW(ComputerNameDnsHostname, &buf, &len) == 0) return null;
    return toNarrow(buf[0..len], out);
}

pub fn parallelism() i64 {
    var process_mask: usize = 0;
    var system_mask: usize = 0;
    // The mask is zero for a process that runs in more than one processor group.
    if (GetProcessAffinityMask(GetCurrentProcess(), &process_mask, &system_mask) != 0 and process_mask != 0) return @popCount(process_mask);
    const ALL_PROCESSOR_GROUPS: u16 = 0xffff;
    return @max(GetActiveProcessorCount(ALL_PROCESSOR_GROUPS), 1);
}

pub fn totalMemory() i64 {
    var status: MemoryStatus = .{};
    if (GlobalMemoryStatusEx(&status) == 0) return 0;
    return std.math.cast(i64, status.total_phys) orelse std.math.maxInt(i64);
}

pub fn freeMemory() i64 {
    var status: MemoryStatus = .{};
    if (GlobalMemoryStatusEx(&status) == 0) return 0;
    return std.math.cast(i64, status.avail_phys) orelse std.math.maxInt(i64);
}

pub fn uptimeSeconds() i64 {
    return @intCast(GetTickCount64() / 1000);
}

/// Unlike `GetVersionEx`, `RtlGetVersion` gives the real version to a program without a manifest.
fn systemVersion() VersionInfo {
    var info: VersionInfo = .{};
    _ = RtlGetVersion(&info);
    return info;
}

/// For example `10.0.26100`.
pub fn release(out: []u8) []const u8 {
    const v = systemVersion();
    return std.fmt.bufPrint(out, "{d}.{d}.{d}", .{ v.major, v.minor, v.build }) catch "";
}

pub fn machine() []const u8 {
    var info: SystemInfo = undefined;
    GetSystemInfo(&info);
    return switch (info.processor_architecture) {
        0 => "i686",
        5 => "arm",
        6 => "ia64",
        9 => "x86_64",
        12 => "arm64",
        else => "unknown",
    };
}

/// The name of the product, for example `Windows 11 Pro`.
pub fn version(out: []u8) []const u8 {
    const HKEY_LOCAL_MACHINE: usize = @bitCast(@as(isize, @as(i32, @bitCast(@as(u32, 0x8000_0002)))));
    const RRF_RT_REG_SZ: u32 = 0x2;
    const RRF_SUBKEY_WOW6464KEY: u32 = 0x0001_0000;
    var name: [256]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(name));
    if (RegGetValueW(
        HKEY_LOCAL_MACHINE,
        std.unicode.wtf8ToWtf16LeStringLiteral("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion"),
        std.unicode.wtf8ToWtf16LeStringLiteral("ProductName"),
        RRF_RT_REG_SZ | RRF_SUBKEY_WOW6464KEY,
        null,
        &name,
        &size,
    ) != 0) return "";
    const product = std.mem.sliceTo(name[0 .. size / 2], 0);
    const v = systemVersion();
    // Windows 11 still calls itself Windows 10 here.
    if (v.major == 10 and v.build >= 22000 and std.mem.startsWith(u16, product, std.unicode.wtf8ToWtf16LeStringLiteral("Windows 10"))) product[9] = '1';
    const text = toNarrow(product, out) orelse return "";
    const pack = std.mem.sliceTo(&v.service_pack, 0);
    if (pack.len == 0 or text.len == out.len) return text;
    out[text.len] = ' ';
    const pack_text = toNarrow(pack, out[text.len + 1 ..]) orelse return text;
    return out[0 .. text.len + 1 + pack_text.len];
}
