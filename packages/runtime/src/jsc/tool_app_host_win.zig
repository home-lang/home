//! Native Windows runtime host primitives for `home.exe`.
//!
//! Uses only the public-C JSC ABI (`extern_fns.zig` / `callback.zig`) plus
//! Win32 (`kernel32` + `ws2_32`) and Zig's cross-platform `std.Io` /
//! `std.http.Client`, so Windows desktop apps and CLIs ship as a single
//! ~5 MB native binary over slim `zig-js` (with vendored `sqlite3.c`).

const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const rejections = @import("tool_rejections.zig");

const JSValue = types.JSValue;
const JSContextRef = types.JSContextRef;
const JSObject = types.JSObject;
const JSGlobalObject = types.JSGlobalObject;

const g_io = std.Io.Threaded.global_single_threaded.io();

// ---------------------------------------------------------------------------
// Win32 / Winsock2 minimal FFI declarations (avoids Zig stdlib churn)
// ---------------------------------------------------------------------------

const HANDLE = ?*anyopaque;
const INVALID_HANDLE_VALUE: HANDLE = @ptrFromInt(std.math.maxInt(usize));
const SOCKET = usize;
const INVALID_SOCKET: SOCKET = std.math.maxInt(usize);
const BOOL = i32;
const DWORD = u32;
const WORD = u16;

const WSAData = extern struct {
    wVersion: WORD = 0,
    wHighVersion: WORD = 0,
    iMaxSockets: WORD = 0,
    iMaxUdpDg: WORD = 0,
    lpVendorInfo: ?[*]u8 = null,
    szDescription: [257]u8 = @splat(0),
    szSystemStatus: [129]u8 = @splat(0),
};

const SockAddrIn = extern struct {
    sin_family: u16,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [8]u8 = @splat(0),
};

const WSAPollFd = extern struct {
    fd: SOCKET,
    events: i16,
    revents: i16,
};

const POLLRDNORM: i16 = 0x0100;
const POLLWRNORM: i16 = 0x0010;
const POLLERR: i16 = 0x0001;
const POLLHUP: i16 = 0x0002;
const POLLNVAL: i16 = 0x0004;

const AF_INET: i32 = 2;
const SOCK_STREAM: i32 = 1;
const SOL_SOCKET: i32 = 0xffff;
const SO_REUSEADDR: i32 = 0x0004;
const FIONBIO: i32 = @bitCast(@as(u32, 0x8004667e));
const WSAEWOULDBLOCK: i32 = 10035;

const MEMORYSTATUSEX = extern struct {
    dwLength: DWORD = @sizeOf(MEMORYSTATUSEX),
    dwMemoryLoad: DWORD = 0,
    ullTotalPhys: u64 = 0,
    ullAvailPhys: u64 = 0,
    ullTotalPageFile: u64 = 0,
    ullAvailPageFile: u64 = 0,
    ullTotalVirtual: u64 = 0,
    ullAvailVirtual: u64 = 0,
    ullAvailExtendedVirtual: u64 = 0,
};

const SECURITY_ATTRIBUTES = extern struct {
    nLength: DWORD = @sizeOf(SECURITY_ATTRIBUTES),
    lpSecurityDescriptor: ?*anyopaque = null,
    bInheritHandle: BOOL = 0,
};

const STARTUPINFOW = extern struct {
    cb: DWORD = @sizeOf(STARTUPINFOW),
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: DWORD = 0,
    dwY: DWORD = 0,
    dwXSize: DWORD = 0,
    dwYSize: DWORD = 0,
    dwXCountChars: DWORD = 0,
    dwYCountChars: DWORD = 0,
    dwFillAttribute: DWORD = 0,
    dwFlags: DWORD = 0,
    wShowWindow: WORD = 0,
    cbReserved2: WORD = 0,
    lpReserved2: ?[*]u8 = null,
    hStdInput: HANDLE = null,
    hStdOutput: HANDLE = null,
    hStdError: HANDLE = null,
};

const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE = null,
    hThread: HANDLE = null,
    dwProcessId: DWORD = 0,
    dwThreadId: DWORD = 0,
};

const STARTF_USESTDHANDLES: DWORD = 0x00000100;
const CREATE_NO_WINDOW: DWORD = 0x08000000;
const CREATE_UNICODE_ENVIRONMENT: DWORD = 0x00000400;
const DETACHED_PROCESS: DWORD = 0x00000008;
const CREATE_NEW_PROCESS_GROUP: DWORD = 0x00000200;
const HANDLE_FLAG_INHERIT: DWORD = 0x00000001;
const STILL_ACTIVE: DWORD = 259;
const WAIT_OBJECT_0: DWORD = 0;
const GENERIC_READ: DWORD = 0x80000000;
const GENERIC_WRITE: DWORD = 0x40000000;
const FILE_SHARE_READ: DWORD = 1;
const FILE_SHARE_WRITE: DWORD = 2;
const FILE_SHARE_DELETE: DWORD = 4;
const OPEN_EXISTING: DWORD = 3;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x02000000;
const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x400;
const PROCESS_TERMINATE: DWORD = 0x0001;
const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;

const FILETIME = extern struct { dwLowDateTime: DWORD, dwHighDateTime: DWORD };
const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: DWORD,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: DWORD,
    nFileSizeLow: DWORD,
};

const WIN32_FIND_DATAW = extern struct {
    dwFileAttributes: DWORD,
    ftCreationTime: FILETIME,
    ftLastAccessTime: FILETIME,
    ftLastWriteTime: FILETIME,
    nFileSizeHigh: DWORD,
    nFileSizeLow: DWORD,
    dwReserved0: DWORD,
    dwReserved1: DWORD,
    cFileName: [260]u16,
    cAlternateFileName: [14]u16,
};

const MSG_PEEK: i32 = 2;
const CRED_TYPE_GENERIC: DWORD = 1;
const CRED_PERSIST_LOCAL_MACHINE: DWORD = 2;

const CREDENTIALW = extern struct {
    Flags: DWORD = 0,
    Type: DWORD = CRED_TYPE_GENERIC,
    TargetName: ?[*:0]u16 = null,
    Comment: ?[*:0]u16 = null,
    LastWritten: FILETIME = .{ .dwLowDateTime = 0, .dwHighDateTime = 0 },
    CredentialBlobSize: DWORD = 0,
    CredentialBlob: ?[*]u8 = null,
    Persist: DWORD = CRED_PERSIST_LOCAL_MACHINE,
    AttributeCount: DWORD = 0,
    Attributes: ?*anyopaque = null,
    TargetAlias: ?[*:0]u16 = null,
    UserName: ?[*:0]u16 = null,
};

const advapi32 = struct {
    extern "advapi32" fn CredReadW(TargetName: [*:0]const u16, Type: DWORD, Flags: DWORD, Credential: *?*CREDENTIALW) callconv(.winapi) BOOL;
    extern "advapi32" fn CredWriteW(Credential: *CREDENTIALW, Flags: DWORD) callconv(.winapi) BOOL;
    extern "advapi32" fn CredDeleteW(TargetName: [*:0]const u16, Type: DWORD, Flags: DWORD) callconv(.winapi) BOOL;
    extern "advapi32" fn CredFree(Buffer: ?*anyopaque) callconv(.winapi) void;
};

const wsa = struct {
    extern "ws2_32" fn WSAStartup(wVersionRequested: WORD, lpWSAData: *WSAData) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, sock_type: i32, protocol: i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn setsockopt(s: SOCKET, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn bind(s: SOCKET, name: *const SockAddrIn, namelen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: SOCKET, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: SOCKET, name: *SockAddrIn, namelen: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: SOCKET, addr: ?*SockAddrIn, addrlen: ?*i32) callconv(.winapi) SOCKET;
    extern "ws2_32" fn ioctlsocket(s: SOCKET, cmd: i32, argp: *u32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: SOCKET, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: SOCKET, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: SOCKET) callconv(.winapi) i32;
    extern "ws2_32" fn WSAPoll(fdArray: [*]WSAPollFd, fds: u32, timeout: i32) callconv(.winapi) i32;
};

const k32 = struct {
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn Sleep(dwMilliseconds: DWORD) callconv(.winapi) void;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
    extern "kernel32" fn GetLastError() callconv(.winapi) DWORD;
    extern "kernel32" fn GlobalMemoryStatusEx(lpBuffer: *MEMORYSTATUSEX) callconv(.winapi) BOOL;
    extern "kernel32" fn GetComputerNameExW(NameType: i32, lpBuffer: [*]u16, nSize: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetModuleFileNameW(hModule: HANDLE, lpFilename: [*]u16, nSize: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetEnvironmentStringsW() callconv(.winapi) ?[*]u16;
    extern "kernel32" fn FreeEnvironmentStringsW(p: [*]u16) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentDirectoryW(nBufferLength: DWORD, lpBuffer: [*]u16) callconv(.winapi) DWORD;
    extern "kernel32" fn SetCurrentDirectoryW(lpPathName: [*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn GetDiskFreeSpaceExW(lpDirectoryName: [*:0]const u16, lpFreeBytesAvailableToCaller: *u64, lpTotalNumberOfBytes: *u64, lpTotalNumberOfFreeBytes: *u64) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileAttributesExW(lpFileName: [*:0]const u16, fInfoLevelId: i32, lpFileInformation: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) BOOL;
    extern "kernel32" fn FindFirstFileW(lpFileName: [*:0]const u16, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) HANDLE;
    extern "kernel32" fn FindNextFileW(hFindFile: HANDLE, lpFindFileData: *WIN32_FIND_DATAW) callconv(.winapi) BOOL;
    extern "kernel32" fn FindClose(hFindFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateFileW(lpFileName: [*:0]const u16, dwDesiredAccess: DWORD, dwShareMode: DWORD, lpSecurityAttributes: ?*SECURITY_ATTRIBUTES, dwCreationDisposition: DWORD, dwFlagsAndAttributes: DWORD, hTemplateFile: HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetFinalPathNameByHandleW(hFile: HANDLE, lpszFilePath: [*]u16, cchFilePath: DWORD, dwFlags: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn CreatePipe(hReadPipe: *HANDLE, hWritePipe: *HANDLE, lpPipeAttributes: ?*SECURITY_ATTRIBUTES, nSize: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetHandleInformation(hObject: HANDLE, dwMask: DWORD, dwFlags: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn PeekNamedPipe(hNamedPipe: HANDLE, lpBuffer: ?[*]u8, nBufferSize: DWORD, lpBytesRead: ?*DWORD, lpTotalBytesAvail: ?*DWORD, lpBytesLeftThisMessage: ?*DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateProcessW(lpApplicationName: ?[*:0]const u16, lpCommandLine: ?[*:0]u16, lpProcessAttributes: ?*SECURITY_ATTRIBUTES, lpThreadAttributes: ?*SECURITY_ATTRIBUTES, bInheritHandles: BOOL, dwCreationFlags: DWORD, lpEnvironment: ?*anyopaque, lpCurrentDirectory: ?[*:0]const u16, lpStartupInfo: *STARTUPINFOW, lpProcessInformation: *PROCESS_INFORMATION) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn OpenProcess(dwDesiredAccess: DWORD, bInheritHandle: BOOL, dwProcessId: DWORD) callconv(.winapi) HANDLE;
    extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) HANDLE;
    extern "kernel32" fn DeleteFileW(lpFileName: [*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn RemoveDirectoryW(lpPathName: [*:0]const u16) callconv(.winapi) BOOL;
    extern "kernel32" fn CreateDirectoryW(lpPathName: [*:0]const u16, lpSecurityAttributes: ?*SECURITY_ATTRIBUTES) callconv(.winapi) BOOL;
    extern "kernel32" fn MoveFileExW(lpExistingFileName: [*:0]const u16, lpNewFileName: [*:0]const u16, dwFlags: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CopyFileW(lpExistingFileName: [*:0]const u16, lpNewFileName: [*:0]const u16, bFailIfExists: BOOL) callconv(.winapi) BOOL;
    extern "kernel32" fn SetFilePointerEx(hFile: HANDLE, liDistanceToMove: i64, lpNewFilePointer: ?*i64, dwMoveMethod: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn SetEndOfFile(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn FlushFileBuffers(hFile: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileSizeEx(hFile: HANDLE, lpFileSize: *i64) callconv(.winapi) BOOL;
};

fn nowMs() i64 {
    return @intCast(k32.GetTickCount64());
}

fn utf8ToUtf16Z(allocator: std.mem.Allocator, s: []const u8) ![:0]u16 {
    return std.unicode.utf8ToUtf16LeAllocZ(allocator, s);
}

fn utf16ToUtf8(allocator: std.mem.Allocator, w: []const u16) ![]u8 {
    return std.unicode.utf16LeToUtf8Alloc(allocator, w);
}

fn filetimeToMs(ft: FILETIME) f64 {
    const ticks: u64 = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
    const epoch_diff: u64 = 116444736000000000;
    if (ticks < epoch_diff) return 0;
    return @floatFromInt((ticks - epoch_diff) / 10000);
}

fn winErrCode(err: DWORD) []const u8 {
    return switch (err) {
        2, 3 => "ENOENT",
        5 => "EACCES",
        6 => "EBADF",
        15 => "ENOENT",
        17 => "EXDEV",
        32, 33 => "EBUSY",
        80, 183 => "EEXIST",
        87 => "EINVAL",
        112 => "ENOSPC",
        123 => "EINVAL",
        145 => "ENOTEMPTY",
        206 => "ENAMETOOLONG",
        267 => "ENOTDIR",
        else => "EIO",
    };
}

// ---------------------------------------------------------------------------
// JSC value helpers
// ---------------------------------------------------------------------------

fn valueToUtf8(allocator: std.mem.Allocator, ctx: *JSContextRef, val: ?*JSValue) ?[]u8 {
    const v = val orelse return null;
    const js_str = api.JSValueToStringCopy(ctx, v, null) orelse return null;
    defer api.JSStringRelease(js_str);
    const len = api.JSStringGetLength(js_str);
    if (len == 0) return allocator.dupe(u8, "") catch null;
    const cap = len * 4 + 1;
    const buf = allocator.alloc(u8, cap) catch return null;
    defer allocator.free(buf);
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, buf.len);
    const end = if (written > 0) written - 1 else 0;
    return allocator.dupe(u8, buf[0..end]) catch null;
}

fn makeJsString(ctx: *JSContextRef, text: []const u8) ?*JSValue {
    const allocator = std.heap.smp_allocator;
    const z = allocator.dupeSentinel(u8, text, 0) catch return api.JSValueMakeNull(ctx);
    defer allocator.free(z);
    const s = api.JSStringCreateWithUTF8CString(z.ptr) orelse return api.JSValueMakeNull(ctx);
    defer api.JSStringRelease(s);
    return api.JSValueMakeString(ctx, s);
}

fn makeJsUint8Array(ctx: *JSContextRef, bytes: []const u8) ?*JSValue {
    const arr = api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, bytes.len, null) orelse
        return api.JSValueMakeNull(ctx);
    if (bytes.len > 0) {
        if (api.JSObjectGetTypedArrayBytesPtr(ctx, arr, null)) |ptr| {
            @memcpy(@as([*]u8, @ptrCast(ptr))[0..bytes.len], bytes);
        }
    }
    return @ptrCast(arr);
}

fn getTypedArraySlice(ctx: *JSContextRef, val: ?*JSValue) ?[]u8 {
    const v = val orelse return null;
    const ty = api.JSValueGetTypedArrayType(ctx, v, null);
    if (ty == .kJSTypedArrayTypeNone) return null;
    const obj = api.JSValueToObject(ctx, v, null) orelse return null;
    const byte_len = api.JSObjectGetTypedArrayByteLength(ctx, obj, null);
    if (byte_len == 0) return &.{};
    const byte_off = api.JSObjectGetTypedArrayByteOffset(ctx, obj, null);
    const raw = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, null) orelse return null;
    return @as([*]u8, @ptrCast(raw))[byte_off..][0..byte_len];
}

fn setObjProp(ctx: *JSContextRef, obj: *JSObject, key: [:0]const u8, val: ?*JSValue) void {
    const k = api.JSStringCreateWithUTF8CString(key.ptr) orelse return;
    defer api.JSStringRelease(k);
    api.JSObjectSetProperty(ctx, obj, k, val, 0, null);
}

fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => {
                var esc: [6]u8 = undefined;
                const slice = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{ch}) catch unreachable;
                try out.appendSlice(allocator, slice);
            },
            else => try out.append(allocator, ch),
        }
    }
    try out.append(allocator, '"');
}

// ---------------------------------------------------------------------------
// Native O(N) Buffer codecs (matches POSIX tool_app_host.zig)
// ---------------------------------------------------------------------------

fn hexVal(ch: u16) i32 {
    const b = ch & 0xff;
    if (b >= '0' and b <= '9') return @intCast(b - '0');
    if (b >= 'A' and b <= 'F') return @intCast(b - 'A' + 10);
    if (b >= 'a' and b <= 'f') return @intCast(b - 'a' + 10);
    return -1;
}

fn bufIndexOfNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 4) return api.JSValueMakeNumber(cx, -1);
    const haystack = getTypedArraySlice(cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    const needle = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const pos_f = api.JSValueToNumber(cx, argv[2], null);
    const reverse = api.JSValueToBoolean(cx, argv[3]);
    if (needle.len == 0) {
        const clamped: usize = if (!std.math.isFinite(pos_f) or pos_f < 0) 0 else @min(@as(usize, @intFromFloat(pos_f)), haystack.len);
        return api.JSValueMakeNumber(cx, @floatFromInt(clamped));
    }
    if (needle.len > haystack.len) return api.JSValueMakeNumber(cx, -1);
    if (reverse) {
        const max_start = haystack.len - needle.len;
        const limit: usize = if (!std.math.isFinite(pos_f)) max_start else if (pos_f < 0) return api.JSValueMakeNumber(cx, -1) else @min(@as(usize, @intFromFloat(pos_f)), max_start);
        if (std.mem.lastIndexOf(u8, haystack[0 .. limit + needle.len], needle)) |idx| return api.JSValueMakeNumber(cx, @floatFromInt(idx));
        return api.JSValueMakeNumber(cx, -1);
    }
    const start: usize = if (!std.math.isFinite(pos_f) or pos_f <= 0) 0 else @intFromFloat(pos_f);
    if (start + needle.len > haystack.len) return api.JSValueMakeNumber(cx, -1);
    if (std.mem.indexOfPos(u8, haystack, start, needle)) |idx| return api.JSValueMakeNumber(cx, @floatFromInt(idx));
    return api.JSValueMakeNumber(cx, -1);
}

fn bufToStringNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 4) return makeJsString(cx, "");
    const raw = getTypedArraySlice(cx, argv[0]) orelse return makeJsString(cx, "");
    const start_f = api.JSValueToNumber(cx, argv[1], null);
    const end_f = api.JSValueToNumber(cx, argv[2], null);
    const enc_code: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[3], null));
    const start: usize = if (!std.math.isFinite(start_f) or start_f <= 0) 0 else @min(@as(usize, @intFromFloat(start_f)), raw.len);
    const end: usize = if (!std.math.isFinite(end_f) or end_f <= 0) 0 else @min(@as(usize, @intFromFloat(end_f)), raw.len);
    if (end <= start) return makeJsString(cx, "");
    const sub = raw[start..end];
    const allocator = std.heap.smp_allocator;
    switch (enc_code) {
        0 => {
            if (std.mem.indexOfScalar(u8, sub, 0) == null and std.unicode.utf8ValidateSlice(sub)) return makeJsString(cx, sub);
            var u16s: std.ArrayListUnmanaged(u16) = .empty;
            defer u16s.deinit(allocator);
            var i: usize = 0;
            while (i < sub.len) {
                const b0 = sub[i];
                if (b0 < 0x80) {
                    u16s.append(allocator, b0) catch return makeJsString(cx, "");
                    i += 1;
                    continue;
                }
                const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch {
                    u16s.append(allocator, 0xFFFD) catch return makeJsString(cx, "");
                    i += 1;
                    continue;
                };
                if (i + seq_len > sub.len) {
                    u16s.append(allocator, 0xFFFD) catch return makeJsString(cx, "");
                    break;
                }
                const cp = std.unicode.utf8Decode(sub[i .. i + seq_len]) catch {
                    u16s.append(allocator, 0xFFFD) catch return makeJsString(cx, "");
                    i += 1;
                    continue;
                };
                if (cp <= 0xFFFF) {
                    u16s.append(allocator, @intCast(cp)) catch return makeJsString(cx, "");
                } else {
                    const adj = cp - 0x10000;
                    u16s.append(allocator, @intCast(0xD800 + (adj >> 10))) catch return makeJsString(cx, "");
                    u16s.append(allocator, @intCast(0xDC00 + (adj & 0x3FF))) catch return makeJsString(cx, "");
                }
                i += seq_len;
            }
            const js_s = api.JSStringCreateWithCharacters(u16s.items.ptr, u16s.items.len) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        1 => {
            const digits = "0123456789abcdef";
            const out = allocator.allocSentinel(u8, sub.len * 2, 0) catch return makeJsString(cx, "");
            defer allocator.free(out);
            for (sub, 0..) |b, idx| {
                out[idx * 2] = digits[b >> 4];
                out[idx * 2 + 1] = digits[b & 0x0f];
            }
            const js_s = api.JSStringCreateWithUTF8CString(out.ptr) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        2, 3 => {
            const encoder = if (enc_code == 3) std.base64.url_safe_no_pad.Encoder else std.base64.standard.Encoder;
            const enc_len = encoder.calcSize(sub.len);
            const out = allocator.allocSentinel(u8, enc_len, 0) catch return makeJsString(cx, "");
            defer allocator.free(out);
            _ = encoder.encode(out[0..enc_len], sub);
            const js_s = api.JSStringCreateWithUTF8CString(out.ptr) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        4, 5 => {
            const mask: u16 = if (enc_code == 4) 0x7f else 0xff;
            const out = allocator.alloc(u16, sub.len) catch return makeJsString(cx, "");
            defer allocator.free(out);
            for (sub, 0..) |b, idx| out[idx] = @as(u16, b) & mask;
            const js_s = api.JSStringCreateWithCharacters(out.ptr, out.len) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        6 => {
            const n_units = sub.len / 2;
            if (n_units == 0) return makeJsString(cx, "");
            const out = allocator.alloc(u16, n_units) catch return makeJsString(cx, "");
            defer allocator.free(out);
            for (0..n_units) |idx| out[idx] = @as(u16, sub[idx * 2]) | (@as(u16, sub[idx * 2 + 1]) << 8);
            const js_s = api.JSStringCreateWithCharacters(out.ptr, out.len) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        else => return makeJsString(cx, ""),
    }
}

fn bufFromStringNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsUint8Array(cx, &.{});
    const js_str = api.JSValueToStringCopy(cx, argv[0], null) orelse return makeJsUint8Array(cx, &.{});
    defer api.JSStringRelease(js_str);
    const enc_code: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[1], null));
    const len = api.JSStringGetLength(js_str);
    if (len == 0) return makeJsUint8Array(cx, &.{});
    const chars = api.JSStringGetCharactersPtr(js_str)[0..len];
    const allocator = std.heap.smp_allocator;
    switch (enc_code) {
        0 => {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(allocator);
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var cp: u21 = chars[i];
                if (cp >= 0xD800 and cp <= 0xDBFF) {
                    if (i + 1 < len and chars[i + 1] >= 0xDC00 and chars[i + 1] <= 0xDFFF) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (chars[i + 1] - 0xDC00);
                        i += 1;
                    } else cp = 0xFFFD;
                } else if (cp >= 0xDC00 and cp <= 0xDFFF) cp = 0xFFFD;
                var enc_buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &enc_buf) catch 0;
                out.appendSlice(allocator, enc_buf[0..n]) catch return makeJsUint8Array(cx, &.{});
            }
            return makeJsUint8Array(cx, out.items);
        },
        1 => {
            var out = allocator.alloc(u8, len / 2) catch return makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            var n: usize = 0;
            var i: usize = 0;
            while (i + 1 < len) : (i += 2) {
                const hi = hexVal(chars[i]);
                const lo = hexVal(chars[i + 1]);
                if (hi < 0 or lo < 0) break;
                out[n] = @intCast((hi << 4) | lo);
                n += 1;
            }
            return makeJsUint8Array(cx, out[0..n]);
        },
        2, 3 => {
            var out = allocator.alloc(u8, (len * 3) / 4 + 4) catch return makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            var n: usize = 0;
            var pending: u32 = 0;
            var bits: u5 = 0;
            for (chars) |ch| {
                const b = ch & 0xff;
                if (b == '=') break;
                const digit: i32 = if (b >= 'A' and b <= 'Z') @intCast(b - 'A') else if (b >= 'a' and b <= 'z') @intCast(b - 'a' + 26) else if (b >= '0' and b <= '9') @intCast(b - '0' + 52) else if (b == '+' or b == '-') 62 else if (b == '/' or b == '_') 63 else -1;
                if (digit < 0) continue;
                pending = (pending << 6) | @as(u32, @intCast(digit));
                bits += 6;
                if (bits >= 8) {
                    bits -= 8;
                    out[n] = @intCast((pending >> bits) & 0xff);
                    n += 1;
                }
            }
            return makeJsUint8Array(cx, out[0..n]);
        },
        4, 5 => {
            const out = allocator.alloc(u8, len) catch return makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            for (chars, 0..) |ch, idx| out[idx] = @intCast(ch & 0xff);
            return makeJsUint8Array(cx, out);
        },
        6 => {
            const out = allocator.alloc(u8, len * 2) catch return makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            for (chars, 0..) |ch, idx| {
                out[idx * 2] = @intCast(ch & 0xff);
                out[idx * 2 + 1] = @intCast((ch >> 8) & 0xff);
            }
            return makeJsUint8Array(cx, out);
        },
        else => return makeJsUint8Array(cx, &.{}),
    }
}

// ---------------------------------------------------------------------------
// Background Native TLS 1.3 fetch() pool (cross-platform Zig std.http.Client)
// ---------------------------------------------------------------------------

const MAX_FETCH_SLOTS = 32;
const FetchSlot = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    id: u64 = 0,
    req_method: []u8 = &.{},
    req_url: []u8 = &.{},
    req_headers_json: []u8 = &.{},
    req_body: ?[]u8 = null,
    follow_redirects: bool = true,
    decompress: bool = true,
    status: u16 = 0,
    final_url: []u8 = &.{},
    resp_headers_json: []u8 = &.{},
    resp_body: ?[]u8 = null,
    err_msg: ?[]u8 = null,
};

var g_fetch_slots: [MAX_FETCH_SLOTS]FetchSlot = @splat(.{});
var g_next_fetch_id: u64 = 1;

fn fetchWorker(slot_idx: usize) void {
    const allocator = std.heap.smp_allocator;
    const slot = &g_fetch_slots[slot_idx];
    defer {
        allocator.free(slot.req_method);
        allocator.free(slot.req_url);
        allocator.free(slot.req_headers_json);
        if (slot.req_body) |b| allocator.free(b);
        slot.req_method = &.{};
        slot.req_url = &.{};
        slot.req_headers_json = &.{};
        slot.req_body = null;
        slot.state.store(2, .release);
    }
    runFetchJob(allocator, slot) catch |err| {
        slot.err_msg = std.fmt.allocPrint(allocator, "fetch failed: {s}", .{@errorName(err)}) catch null;
    };
}

fn runFetchJob(allocator: std.mem.Allocator, slot: *FetchSlot) !void {
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var std_headers: std.http.Client.Request.Headers = .{ .user_agent = .{ .override = "Home/1.0" } };
    var extra_headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    if (slot.req_headers_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, arena, slot.req_headers_json, .{})) |parsed| {
            if (parsed.value == .array) {
                for (parsed.value.array.items) |pair| {
                    if (pair != .array or pair.array.items.len < 2) continue;
                    const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                    const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                    if (std.ascii.eqlIgnoreCase(k, "content-length") or std.ascii.eqlIgnoreCase(k, "connection")) continue;
                    if (std.ascii.eqlIgnoreCase(k, "host")) { std_headers.host = .{ .override = v }; continue; }
                    if (std.ascii.eqlIgnoreCase(k, "user-agent")) { std_headers.user_agent = .{ .override = v }; continue; }
                    if (std.ascii.eqlIgnoreCase(k, "accept-encoding")) { std_headers.accept_encoding = .{ .override = v }; continue; }
                    if (std.ascii.eqlIgnoreCase(k, "content-type")) { std_headers.content_type = .{ .override = v }; continue; }
                    if (std.ascii.eqlIgnoreCase(k, "authorization")) { std_headers.authorization = .{ .override = v }; continue; }
                    try extra_headers.append(arena, .{ .name = k, .value = v });
                }
            }
        } else |_| {}
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const uri = try std.Uri.parse(slot.req_url);
    const method = std.meta.stringToEnum(std.http.Method, slot.req_method) orelse .GET;
    const redirect_behavior: std.http.Client.Request.RedirectBehavior = if (slot.follow_redirects and slot.req_body == null)
        @enumFromInt(@as(u16, 10))
    else
        .unhandled;
    var req = try client.request(method, uri, .{
        .headers = std_headers,
        .extra_headers = extra_headers.items,
        .redirect_behavior = redirect_behavior,
    });
    defer req.deinit();

    if (slot.req_body) |body| {
        try req.sendBodyComplete(body);
    } else {
        try req.sendBodiless();
    }

    var redirect_buf: [8 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    slot.status = @intFromEnum(response.head.status);
    slot.final_url = try allocator.dupe(u8, slot.req_url);

    const will_decompress = slot.decompress and response.head.content_encoding != .identity and method != .HEAD and slot.status != 204 and slot.status != 304;
    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_json.deinit(allocator);
    try hdr_json.append(allocator, '[');
    var it = response.head.iterateHeaders();
    var first = true;
    while (it.next()) |h| {
        if (will_decompress and (std.ascii.eqlIgnoreCase(h.name, "content-encoding") or std.ascii.eqlIgnoreCase(h.name, "content-length"))) {
            continue;
        }
        if (!first) try hdr_json.append(allocator, ',');
        first = false;
        try hdr_json.append(allocator, '[');
        try appendJsonString(allocator, &hdr_json, h.name);
        try hdr_json.append(allocator, ',');
        try appendJsonString(allocator, &hdr_json, h.value);
        try hdr_json.append(allocator, ']');
    }
    try hdr_json.append(allocator, ']');
    slot.resp_headers_json = try allocator.dupe(u8, hdr_json.items);

    if (method == .HEAD or slot.status == 204 or slot.status == 304) {
        slot.resp_body = try allocator.dupe(u8, "");
        return;
    }

    var transfer_buf: [8192]u8 = undefined;
    var decompress_state: std.http.Decompress = undefined;
    const reader = if (slot.decompress) blk: {
        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        break :blk response.readerDecompressing(&transfer_buf, &decompress_state, decompress_buf);
    } else response.reader(&transfer_buf);
    var body_writer = std.Io.Writer.Allocating.init(allocator);
    defer body_writer.deinit();
    _ = reader.streamRemaining(&body_writer.writer) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    slot.resp_body = try allocator.dupe(u8, body_writer.written());
}

// ---------------------------------------------------------------------------
// Concurrent HTTP/1.1 Server over Winsock2
// ---------------------------------------------------------------------------

const MAX_HTTP_CONNS = 64;
const MAX_HEADER_BYTES = 64 * 1024;
const MAX_BODY_BYTES = 32 * 1024 * 1024;
const HTTP_READ_IDLE_TIMEOUT_MS: i64 = 30_000;

const HttpConnState = enum { free, reading, waiting_js, streaming };

const HttpConn = struct {
    state: HttpConnState = .free,
    sock: SOCKET = INVALID_SOCKET,
    req_id: u64 = 0,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    header_end: ?usize = null,
    content_length: usize = 0,
    last_activity_ms: i64 = 0,
    is_head: bool = false,

    fn reset(self: *HttpConn, allocator: std.mem.Allocator) void {
        if (self.sock != INVALID_SOCKET) {
            _ = wsa.closesocket(self.sock);
            self.sock = INVALID_SOCKET;
        }
        self.read_buf.clearRetainingCapacity();
        if (self.read_buf.capacity > 64 * 1024) {
            self.read_buf.deinit(allocator);
            self.read_buf = .empty;
        }
        self.state = .free;
        self.req_id = 0;
        self.header_end = null;
        self.content_length = 0;
        self.last_activity_ms = 0;
        self.is_head = false;
    }

    fn deinit(self: *HttpConn, allocator: std.mem.Allocator) void {
        self.reset(allocator);
        self.read_buf.deinit(allocator);
    }
};

fn sendAllSock(sock: SOCKET, data: []const u8) bool {
    var off: usize = 0;
    const deadline = nowMs() + 10_000;
    while (off < data.len) {
        const chunk: i32 = @intCast(@min(data.len - off, 64 * 1024));
        const n = wsa.send(sock, data.ptr + off, chunk, 0);
        if (n < 0) {
            if (wsa.WSAGetLastError() == WSAEWOULDBLOCK) {
                const rem = deadline - nowMs();
                if (rem <= 0) return false;
                var pfd = WSAPollFd{ .fd = sock, .events = POLLWRNORM, .revents = 0 };
                const rc = wsa.WSAPoll(@ptrCast(&pfd), 1, @intCast(@min(rem, 2000)));
                if (rc <= 0 or (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) return false;
                continue;
            }
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

fn parseHostV4(host: []const u8) u32 {
    if (host.len == 0 or std.mem.eql(u8, host, "0.0.0.0")) return 0;
    const h = if (std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
    var parts: [4]u8 = .{ 0, 0, 0, 0 };
    var it = std.mem.splitScalar(u8, h, '.');
    var i: usize = 0;
    while (it.next()) |p| : (i += 1) {
        if (i >= 4) return 0;
        parts[i] = std.fmt.parseInt(u8, p, 10) catch return 0;
    }
    if (i != 4) return 0;
    return @bitCast(parts);
}

fn parseContentLength(headers: []const u8) usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " \t"), 10) catch 0;
        }
    }
    return 0;
}

fn statusReason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        503 => "Service Unavailable",
        else => "OK",
    };
}

// ---------------------------------------------------------------------------
// Handle table for open Win32 files / pipes / processes
// ---------------------------------------------------------------------------

const MAX_HANDLES = 512;

const WinHost = struct {
    allocator: std.mem.Allocator,
    ctx: *JSContextRef,
    previous: ?*WinHost = null,
    listen_sock: SOCKET = INVALID_SOCKET,
    listen_port: u16 = 0,
    http_handler: ?*JSObject = null,
    conns: [MAX_HTTP_CONNS]HttpConn = @splat(.{}),
    next_req_id: u64 = 1,
    event_tick_fn: ?*JSObject = null,
    /// Protected `(reason, origin, promise)` dispatcher from the bootstrap.
    uncaught_handler: ?*JSValue = null,
    natural_exit_fn: ?*JSObject = null,
    handles: [MAX_HANDLES]HANDLE = @splat(null),
    gc_work_ops: u32 = 0,
    gc_requested: bool = false,
    last_gc_ms: i64 = 0,
    exit_requested: bool = false,
    exit_code: u8 = 0,

    fn allocHandle(self: *WinHost, h: HANDLE) i32 {
        if (h == null or h == INVALID_HANDLE_VALUE) return -1;
        for (&self.handles, 0..) |*slot, i| {
            if (slot.* == null) {
                slot.* = h;
                return @intCast(i + 10);
            }
        }
        return -1;
    }

    fn getHandle(self: *WinHost, id: i32) HANDLE {
        if (id < 10) return null;
        const idx: usize = @intCast(id - 10);
        if (idx >= MAX_HANDLES) return null;
        return self.handles[idx];
    }

    fn closeHandleId(self: *WinHost, id: i32) void {
        if (id < 10) return;
        const idx: usize = @intCast(id - 10);
        if (idx >= MAX_HANDLES) return;
        if (self.handles[idx]) |h| {
            _ = k32.CloseHandle(h);
            self.handles[idx] = null;
        }
    }

    pub fn init(allocator: std.mem.Allocator, ctx: *JSContextRef) WinHost {
        var wd: WSAData = .{};
        _ = wsa.WSAStartup(0x0202, &wd);
        return .{
            .allocator = allocator,
            .ctx = ctx,
            .last_gc_ms = nowMs(),
        };
    }

    pub fn deinit(self: *WinHost) void {
        self.stopServer();
        for (&self.conns) |*conn| conn.deinit(self.allocator);
        for (&self.handles) |*slot| {
            if (slot.*) |h| {
                _ = k32.CloseHandle(h);
                slot.* = null;
            }
        }
        if (self.event_tick_fn) |fn_obj| {
            api.JSValueUnprotect(self.ctx, @ptrCast(fn_obj));
            self.event_tick_fn = null;
        }
        if (self.uncaught_handler) |handler| {
            api.JSValueUnprotect(self.ctx, handler);
            self.uncaught_handler = null;
        }
        if (self.natural_exit_fn) |fn_obj| {
            api.JSValueUnprotect(self.ctx, @ptrCast(fn_obj));
            self.natural_exit_fn = null;
        }
        if (active == self) active = self.previous;
    }

    pub fn stopServer(self: *WinHost) void {
        if (self.listen_sock != INVALID_SOCKET) {
            _ = wsa.closesocket(self.listen_sock);
            self.listen_sock = INVALID_SOCKET;
            self.listen_port = 0;
        }
        if (self.http_handler) |h| {
            api.JSValueUnprotect(self.ctx, @ptrCast(h));
            self.http_handler = null;
        }
        for (&self.conns) |*conn| conn.reset(self.allocator);
    }

    pub fn hasActiveServer(self: *const WinHost) bool {
        if (self.listen_sock != INVALID_SOCKET) return true;
        for (&self.conns) |*conn| if (conn.state != .free) return true;
        return false;
    }

    fn hasActiveFetches() bool {
        for (&g_fetch_slots) |*slot| if (slot.state.load(.acquire) != 0) return true;
        return false;
    }

    pub fn install(self: *WinHost, global: *JSGlobalObject, argv: []const []const u8) void {
        self.previous = active;
        active = self;

        // Pass argv & env JSON into bootstrap
        var argv_json: std.ArrayListUnmanaged(u8) = .empty;
        defer argv_json.deinit(self.allocator);
        argv_json.append(self.allocator, '[') catch {};
        for (argv, 0..) |a, i| {
            if (i > 0) argv_json.append(self.allocator, ',') catch {};
            appendJsonString(self.allocator, &argv_json, a) catch {};
        }
        argv_json.append(self.allocator, ']') catch {};
        setObjProp(self.ctx, @ptrCast(global), "__win_argv_json", makeJsString(self.ctx, argv_json.items));

        var env_json: std.ArrayListUnmanaged(u8) = .empty;
        defer env_json.deinit(self.allocator);
        env_json.append(self.allocator, '[') catch {};
        if (k32.GetEnvironmentStringsW()) |env_ptr| {
            defer _ = k32.FreeEnvironmentStringsW(env_ptr);
            var pos: usize = 0;
            var first = true;
            while (env_ptr[pos] != 0) {
                var end = pos;
                while (env_ptr[end] != 0) : (end += 1) {}
                const utf8 = utf16ToUtf8(self.allocator, env_ptr[pos..end]) catch null;
                if (utf8) |pair| {
                    defer self.allocator.free(pair);
                    if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                        if (eq > 0) {
                            if (!first) env_json.append(self.allocator, ',') catch {};
                            first = false;
                            env_json.append(self.allocator, '[') catch {};
                            appendJsonString(self.allocator, &env_json, pair[0..eq]) catch {};
                            env_json.append(self.allocator, ',') catch {};
                            appendJsonString(self.allocator, &env_json, pair[eq + 1 ..]) catch {};
                            env_json.append(self.allocator, ']') catch {};
                        }
                    }
                }
                pos = end + 1;
            }
        }
        env_json.append(self.allocator, ']') catch {};
        setObjProp(self.ctx, @ptrCast(global), "__win_env_json", makeJsString(self.ctx, env_json.items));

        callback.registerCallback(self.ctx, global, "__win_now_ms", nowMsNative);
        callback.registerCallback(self.ctx, global, "__win_write_std", writeStdNative);
        callback.registerCallback(self.ctx, global, "__win_exit", exitNative);
        callback.registerCallback(self.ctx, global, "__win_cwd", cwdNative);
        callback.registerCallback(self.ctx, global, "__win_chdir", chdirNative);
        callback.registerCallback(self.ctx, global, "__win_os_info", osInfoNative);
        callback.registerCallback(self.ctx, global, "__win_kill_pid", killPidNative);
        callback.registerCallback(self.ctx, global, "__win_http_serve", httpServeNative);
        callback.registerCallback(self.ctx, global, "__win_http_finish", httpFinishNative);
        callback.registerCallback(self.ctx, global, "__win_http_stream_start", httpStreamStartNative);
        callback.registerCallback(self.ctx, global, "__win_http_stream_chunk", httpStreamChunkNative);
        callback.registerCallback(self.ctx, global, "__win_http_stream_end", httpStreamEndNative);
        callback.registerCallback(self.ctx, global, "__win_http_stream_open", httpStreamOpenNative);
        callback.registerCallback(self.ctx, global, "__win_http_stop", httpStopNative);
        callback.registerCallback(self.ctx, global, "__win_listen_open", tcpListenOpenNative);
        callback.registerCallback(self.ctx, global, "__win_listen_close", tcpListenCloseNative);
        callback.registerCallback(self.ctx, global, "__win_secret_get", secretGetNative);
        callback.registerCallback(self.ctx, global, "__win_secret_set", secretSetNative);
        callback.registerCallback(self.ctx, global, "__win_secret_delete", secretDeleteNative);
        callback.registerCallback(self.ctx, global, "__win_fetch_start", fetchStartNative);
        callback.registerCallback(self.ctx, global, "__win_fetch_poll", fetchPollNative);
        callback.registerCallback(self.ctx, global, "__win_fs_stat", fsStatNative);
        callback.registerCallback(self.ctx, global, "__win_fs_readdir", fsReaddirNative);
        callback.registerCallback(self.ctx, global, "__win_fs_read_file", fsReadFileNative);
        callback.registerCallback(self.ctx, global, "__win_fs_write_file", fsWriteFileNative);
        callback.registerCallback(self.ctx, global, "__win_fs_mkdir", fsMkdirNative);
        callback.registerCallback(self.ctx, global, "__win_fs_unlink", fsUnlinkNative);
        callback.registerCallback(self.ctx, global, "__win_fs_rmdir", fsRmdirNative);
        callback.registerCallback(self.ctx, global, "__win_fs_rename", fsRenameNative);
        callback.registerCallback(self.ctx, global, "__win_fs_copy", fsCopyNative);
        callback.registerCallback(self.ctx, global, "__win_fs_realpath", fsRealpathNative);
        callback.registerCallback(self.ctx, global, "__win_fs_statfs", fsStatfsNative);
        callback.registerCallback(self.ctx, global, "__win_fs_open", fsOpenNative);
        callback.registerCallback(self.ctx, global, "__win_fs_pread", fsPreadNative);
        callback.registerCallback(self.ctx, global, "__win_fs_pwrite", fsPwriteNative);
        callback.registerCallback(self.ctx, global, "__win_fs_close", fsCloseNative);
        callback.registerCallback(self.ctx, global, "__win_spawn", spawnNative);
        callback.registerCallback(self.ctx, global, "__win_proc_poll", procPollNative);
        callback.registerCallback(self.ctx, global, "__win_pipe_read", pipeReadNative);
        callback.registerCallback(self.ctx, global, "__win_pipe_write", pipeWriteNative);
        callback.registerCallback(self.ctx, global, "__win_buf_index_of", bufIndexOfNative);
        callback.registerCallback(self.ctx, global, "__win_buf_to_string", bufToStringNative);
        callback.registerCallback(self.ctx, global, "__win_buf_from_string", bufFromStringNative);
        callback.registerCallback(self.ctx, global, "__win_gc", gcRequestNative);
        callback.registerCallback(self.ctx, global, "__win_set_event_tick", setEventTickNative);
        callback.registerCallback(self.ctx, global, "__win_set_exit_hooks", setExitHooksNative);

        const res = evaluate.evaluateUtf8Detailed(
            self.allocator,
            self.ctx,
            @import("minified_js").tool_app_host_win,
            "home:tool-app-host-win",
            1,
        ) catch return;
        defer res.deinit(self.allocator);
        if (res.exception != null) {
            std.debug.print("home: Windows host failed to start: {s}\n", .{res.exception_message orelse "unknown"});
        }
    }

    fn acceptConnections(self: *WinHost) bool {
        if (self.listen_sock == INVALID_SOCKET) return false;
        var accepted = false;
        while (true) {
            const s = wsa.accept(self.listen_sock, null, null);
            if (s == INVALID_SOCKET) break;
            var nb: u32 = 1;
            _ = wsa.ioctlsocket(s, FIONBIO, &nb);
            var placed = false;
            for (&self.conns) |*conn| {
                if (conn.state == .free) {
                    conn.state = .reading;
                    conn.sock = s;
                    conn.req_id = self.next_req_id;
                    self.next_req_id += 1;
                    conn.read_buf.clearRetainingCapacity();
                    conn.header_end = null;
                    conn.content_length = 0;
                    conn.last_activity_ms = nowMs();
                    conn.is_head = false;
                    placed = true;
                    accepted = true;
                    break;
                }
            }
            if (!placed) {
                _ = sendAllSock(s, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                _ = wsa.closesocket(s);
            }
        }
        return accepted;
    }

    fn readConnections(self: *WinHost) !bool {
        var progressed = false;
        const now = nowMs();
        var tmp: [16 * 1024]u8 = undefined;
        for (&self.conns) |*conn| {
            if (conn.state != .reading or conn.sock == INVALID_SOCKET) continue;
            var got_bytes = false;
            while (true) {
                const n = wsa.recv(conn.sock, &tmp, @intCast(tmp.len), 0);
                if (n > 0) {
                    got_bytes = true;
                    conn.last_activity_ms = now;
                    const count: usize = @intCast(n);
                    if (conn.read_buf.items.len + count > MAX_BODY_BYTES + MAX_HEADER_BYTES) {
                        _ = sendAllSock(conn.sock, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        conn.reset(self.allocator);
                        break;
                    }
                    try conn.read_buf.appendSlice(self.allocator, tmp[0..count]);
                    progressed = true;
                    if (conn.header_end == null) {
                        if (std.mem.indexOf(u8, conn.read_buf.items, "\r\n\r\n")) |idx| {
                            conn.header_end = idx + 4;
                            conn.content_length = parseContentLength(conn.read_buf.items[0..idx]);
                        }
                    }
                    if (conn.header_end) |hend| {
                        if (conn.read_buf.items.len >= hend + conn.content_length) {
                            try self.dispatchHttpConn(conn);
                            break;
                        }
                    }
                } else if (n == 0) {
                    if (conn.header_end) |hend| {
                        if (conn.read_buf.items.len >= hend) {
                            try self.dispatchHttpConn(conn);
                            progressed = true;
                            break;
                        }
                    }
                    conn.reset(self.allocator);
                    break;
                } else {
                    if (wsa.WSAGetLastError() == WSAEWOULDBLOCK) break;
                    conn.reset(self.allocator);
                    break;
                }
            }
            if (!got_bytes and conn.state == .reading and conn.last_activity_ms > 0 and now - conn.last_activity_ms > HTTP_READ_IDLE_TIMEOUT_MS) {
                conn.reset(self.allocator);
            }
        }
        return progressed;
    }

    fn dispatchHttpConn(self: *WinHost, conn: *HttpConn) !void {
        const handler = self.http_handler orelse {
            _ = sendAllSock(conn.sock, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            conn.reset(self.allocator);
            return;
        };
        const hend = conn.header_end orelse { conn.reset(self.allocator); return; };
        const header_block = conn.read_buf.items[0 .. hend - 4];
        const body_end = @min(conn.read_buf.items.len, hend + conn.content_length);
        const body_bytes = conn.read_buf.items[hend..body_end];

        var lines = std.mem.splitSequence(u8, header_block, "\r\n");
        const req_line = lines.next() orelse { conn.reset(self.allocator); return; };
        var parts = std.mem.splitScalar(u8, req_line, ' ');
        const method = parts.next() orelse "GET";
        const target = parts.next() orelse "/";

        var host_hdr: []const u8 = "127.0.0.1";
        var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
        defer hdr_json.deinit(self.allocator);
        try hdr_json.append(self.allocator, '[');
        var first = true;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "host") and val.len > 0) host_hdr = val;
            if (!first) try hdr_json.append(self.allocator, ',');
            first = false;
            try hdr_json.append(self.allocator, '[');
            try appendJsonString(self.allocator, &hdr_json, name);
            try hdr_json.append(self.allocator, ',');
            try appendJsonString(self.allocator, &hdr_json, val);
            try hdr_json.append(self.allocator, ']');
        }
        try hdr_json.append(self.allocator, ']');

        const full_url = if (std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://"))
            try self.allocator.dupe(u8, target)
        else
            try std.fmt.allocPrint(self.allocator, "http://{s}{s}", .{ host_hdr, target });
        defer self.allocator.free(full_url);

        conn.is_head = std.ascii.eqlIgnoreCase(method, "HEAD");
        conn.state = .waiting_js;

        const args = [_]?*JSValue{
            api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.req_id)),
            makeJsString(self.ctx, method),
            makeJsString(self.ctx, full_url),
            makeJsString(self.ctx, hdr_json.items),
            if (body_bytes.len > 0) makeJsUint8Array(self.ctx, body_bytes) else api.JSValueMakeNull(self.ctx),
        };
        var exc: ?*JSValue = null;
        _ = api.JSObjectCallAsFunction(self.ctx, handler, null, args.len, &args, &exc);
        if (exc) |thrown| {
            const msg = evaluate.valueToUtf8(self.allocator, self.ctx, thrown) catch null;
            defer if (msg) |m| self.allocator.free(m);
            std.debug.print("home: uncaught error in server handler: {s}\n", .{msg orelse "exception"});
            if (conn.state == .waiting_js and conn.sock != INVALID_SOCKET) {
                _ = sendAllSock(conn.sock, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
                conn.reset(self.allocator);
            }
        }
    }

    /// Runs until nothing keeps the process alive. Returns an owned diagnostic
    /// when an error could not be handed to the script's own handlers.
    pub fn runEventLoop(self: *WinHost) !?[]u8 {
        while (!self.exit_requested) {
            var did_work = false;
            if (self.acceptConnections()) did_work = true;
            if (try self.readConnections()) did_work = true;

            var tick_active = false;
            var next_wait_ms: i32 = 250;
            if (self.event_tick_fn) |tick_fn| {
                var exc: ?*JSValue = null;
                const ret = api.JSObjectCallAsFunction(self.ctx, tick_fn, null, 0, null, &exc);
                if (exc) |thrown| {
                    if (try self.dispatchUncaught(thrown)) |diagnostic| return diagnostic;
                    continue;
                }
                // Promise reactions have run by now, as in Node's rejection check.
                if (self.uncaught_handler) |handler| {
                    if (try rejections.checkpoint(self.allocator, self.ctx, handler)) |diagnostic| return diagnostic;
                }
                if (ret) |r| {
                    const v: i32 = @intFromFloat(api.JSValueToNumber(self.ctx, r, null));
                    if (v == -2) {
                        did_work = true;
                        tick_active = true;
                    } else if (v >= 0) {
                        tick_active = true;
                        next_wait_ms = @min(v, 250);
                    }
                }
            }

            if (self.exit_requested) return null;

            if (did_work) {
                self.gc_work_ops +|= 1;
                continue;
            }

            if (self.gc_requested or self.gc_work_ops > 0) {
                const now = nowMs();
                const elapsed = now - self.last_gc_ms;
                if (self.gc_requested or (self.gc_work_ops >= 8 and elapsed >= 500) or elapsed >= 2500) {
                    self.gc_requested = false;
                    self.gc_work_ops = 0;
                    self.last_gc_ms = now;
                    api.JSGarbageCollect(self.ctx);
                }
            }

            if (!self.hasActiveServer() and !tick_active and !hasActiveFetches()) {
                return null;
            }

            var pfds: [1 + MAX_HTTP_CONNS]WSAPollFd = undefined;
            var nfds: u32 = 0;
            if (self.listen_sock != INVALID_SOCKET) {
                pfds[nfds] = .{ .fd = self.listen_sock, .events = POLLRDNORM, .revents = 0 };
                nfds += 1;
            }
            for (&self.conns) |*conn| {
                if ((conn.state == .reading or conn.state == .streaming) and conn.sock != INVALID_SOCKET) {
                    pfds[nfds] = .{ .fd = conn.sock, .events = POLLRDNORM, .revents = 0 };
                    nfds += 1;
                }
            }

            const sleep_ms: i32 = if (hasActiveFetches()) @min(next_wait_ms, 10) else next_wait_ms;
            if (nfds > 0) {
                _ = wsa.WSAPoll(@ptrCast(&pfds), nfds, @max(1, sleep_ms));
            } else if (sleep_ms > 0) {
                k32.Sleep(@intCast(sleep_ms));
            }
        }
        return null;
    }

    /// `process.on('uncaughtException')` if there is one, otherwise the handler
    /// prints the error and exits with 1.
    fn dispatchUncaught(self: *WinHost, thrown: *JSValue) !?[]u8 {
        api.JSValueProtect(self.ctx, thrown);
        defer api.JSValueUnprotect(self.ctx, thrown);
        const handler = self.uncaught_handler orelse return try evaluate.valueToUtf8(self.allocator, self.ctx, thrown);
        const function = api.JSValueToObject(self.ctx, handler, null) orelse return error.InvalidUncaughtHandler;
        var exc: ?*JSValue = null;
        const args = [_]?*JSValue{ thrown, makeJsString(self.ctx, "uncaughtException") };
        _ = api.JSObjectCallAsFunction(self.ctx, function, null, args.len, &args, &exc);
        if (exc) |nested| return try evaluate.valueToUtf8(self.allocator, self.ctx, nested);
        return null;
    }

    /// Emits `exit` and returns `process.exitCode`.
    pub fn naturalExit(self: *WinHost) u8 {
        if (self.exit_requested) return self.exit_code;
        const function = self.natural_exit_fn orelse return self.exit_code;
        var exc: ?*JSValue = null;
        const code = api.JSObjectCallAsFunction(self.ctx, function, null, 0, null, &exc);
        if (exc != null) return 1;
        const number = api.JSValueToNumber(self.ctx, code orelse return self.exit_code, null);
        if (!std.math.isFinite(number)) return 1;
        return @intCast(@as(i64, @intFromFloat(@rem(number, 256))) & 0xff);
    }
};

threadlocal var active: ?*WinHost = null;
fn currentHost(ctx: *JSContextRef) ?*WinHost {
    const h = active orelse return null;
    return if (h.ctx == ctx) h else null;
}

// ---------------------------------------------------------------------------
// Native Callbacks
// ---------------------------------------------------------------------------

fn nowMsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return api.JSValueMakeNumber(ctx orelse return null, @floatFromInt(nowMs()));
}

fn writeStdNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNumber(cx, 0);
    const stream_id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const h = k32.GetStdHandle(if (stream_id == 2) @as(DWORD, @bitCast(@as(i32, -12))) else @as(DWORD, @bitCast(@as(i32, -11))));
    if (h == null or h == INVALID_HANDLE_VALUE) return api.JSValueMakeNumber(cx, 0);
    if (getTypedArraySlice(cx, argv[1])) |slice| {
        var written: DWORD = 0;
        _ = k32.WriteFile(h, slice.ptr, @intCast(slice.len), &written, null);
        return api.JSValueMakeNumber(cx, @floatFromInt(written));
    }
    const text = valueToUtf8(std.heap.smp_allocator, cx, argv[1]) orelse return api.JSValueMakeNumber(cx, 0);
    defer std.heap.smp_allocator.free(text);
    var written: DWORD = 0;
    _ = k32.WriteFile(h, text.ptr, @intCast(text.len), &written, null);
    return api.JSValueMakeNumber(cx, @floatFromInt(written));
}

fn exitNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const code: u8 = if (argc >= 1 and argv[0] != null) @intCast(@as(i32, @intFromFloat(api.JSValueToNumber(cx, argv[0], null))) & 0xff) else 0;
    std.process.exit(code);
}

fn cwdNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    var buf: [4096]u16 = undefined;
    const n = k32.GetCurrentDirectoryW(buf.len, &buf);
    if (n == 0 or n >= buf.len) return makeJsString(cx, ".");
    const utf8 = utf16ToUtf8(std.heap.smp_allocator, buf[0..n]) catch return makeJsString(cx, ".");
    defer std.heap.smp_allocator.free(utf8);
    return makeJsString(cx, utf8);
}

fn chdirNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const p = valueToUtf8(std.heap.smp_allocator, cx, argv[0]) orelse return api.JSValueMakeBoolean(cx, false);
    defer std.heap.smp_allocator.free(p);
    const w = utf8ToUtf16Z(std.heap.smp_allocator, p) catch return api.JSValueMakeBoolean(cx, false);
    defer std.heap.smp_allocator.free(w);
    return api.JSValueMakeBoolean(cx, k32.SetCurrentDirectoryW(w.ptr) != 0);
}

fn osInfoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);

    var mem: MEMORYSTATUSEX = .{};
    _ = k32.GlobalMemoryStatusEx(&mem);
    setObjProp(cx, obj, "totalmem", api.JSValueMakeNumber(cx, @floatFromInt(mem.ullTotalPhys)));
    setObjProp(cx, obj, "freemem", api.JSValueMakeNumber(cx, @floatFromInt(mem.ullAvailPhys)));
    setObjProp(cx, obj, "uptime", api.JSValueMakeNumber(cx, @as(f64, @floatFromInt(k32.GetTickCount64())) / 1000.0));
    setObjProp(cx, obj, "arch", makeJsString(cx, if (@import("builtin").cpu.arch == .aarch64) "arm64" else "x64"));
    setObjProp(cx, obj, "pid", api.JSValueMakeNumber(cx, @floatFromInt(k32.GetCurrentProcessId())));
    setObjProp(cx, obj, "cpus", api.JSValueMakeNumber(cx, @floatFromInt(std.Thread.getCpuCount() catch 4)));

    var hbuf: [256]u16 = undefined;
    var hlen: DWORD = hbuf.len;
    if (k32.GetComputerNameExW(5, &hbuf, &hlen) != 0 and hlen > 0) {
        if (utf16ToUtf8(allocator, hbuf[0..hlen])) |hn| {
            defer allocator.free(hn);
            setObjProp(cx, obj, "hostname", makeJsString(cx, hn));
        } else |_| setObjProp(cx, obj, "hostname", makeJsString(cx, "localhost"));
    } else setObjProp(cx, obj, "hostname", makeJsString(cx, "localhost"));

    var ebuf: [4096]u16 = undefined;
    const elen = k32.GetModuleFileNameW(null, &ebuf, ebuf.len);
    if (elen > 0 and elen < ebuf.len) {
        if (utf16ToUtf8(allocator, ebuf[0..elen])) |ep| {
            defer allocator.free(ep);
            setObjProp(cx, obj, "execPath", makeJsString(cx, ep));
        } else |_| setObjProp(cx, obj, "execPath", makeJsString(cx, "home.exe"));
    } else setObjProp(cx, obj, "execPath", makeJsString(cx, "home.exe"));

    return @ptrCast(obj);
}

fn killPidNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const pid_num = api.JSValueToNumber(cx, argv[0], null);
    const sig: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[1], null));
    const pid: DWORD = @intFromFloat(@abs(pid_num));
    const access: DWORD = if (sig == 0) PROCESS_QUERY_LIMITED_INFORMATION else PROCESS_TERMINATE;
    const h = k32.OpenProcess(access, 0, pid);
    if (h == null) return api.JSValueMakeNumber(cx, -3);
    defer _ = k32.CloseHandle(h);
    if (sig == 0) {
        var code: DWORD = 0;
        if (k32.GetExitCodeProcess(h, &code) != 0 and code == STILL_ACTIVE) return api.JSValueMakeNumber(cx, 0);
        return api.JSValueMakeNumber(cx, -3);
    }
    return api.JSValueMakeNumber(cx, if (k32.TerminateProcess(h, 1) != 0) 0 else -1);
}

fn httpServeNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 3) return api.JSValueMakeNull(cx);
    const hostname = valueToUtf8(host.allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer host.allocator.free(hostname);
    const port_num = api.JSValueToNumber(cx, argv[1], null);
    const port: u16 = if (std.math.isFinite(port_num) and port_num >= 0 and port_num <= 65535) @intFromFloat(port_num) else 0;
    const handler_obj = api.JSValueToObject(cx, argv[2], null) orelse return api.JSValueMakeNull(cx);
    if (!api.JSObjectIsFunction(cx, handler_obj)) return api.JSValueMakeNull(cx);

    host.stopServer();
    const s = wsa.socket(AF_INET, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return api.JSValueMakeNull(cx);
    const one: i32 = 1;
    _ = wsa.setsockopt(s, SOL_SOCKET, SO_REUSEADDR, std.mem.asBytes(&one).ptr, @sizeOf(i32));
    var addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, port),
        .sin_addr = parseHostV4(hostname),
    };
    if (wsa.bind(s, &addr, @sizeOf(SockAddrIn)) != 0 or wsa.listen(s, 128) != 0) {
        _ = wsa.closesocket(s);
        return api.JSValueMakeNull(cx);
    }
    var nb: u32 = 1;
    _ = wsa.ioctlsocket(s, FIONBIO, &nb);
    var bound: SockAddrIn = undefined;
    var blen: i32 = @sizeOf(SockAddrIn);
    var actual_port = port;
    if (wsa.getsockname(s, &bound, &blen) == 0) actual_port = std.mem.bigToNative(u16, bound.sin_port);

    api.JSValueProtect(cx, @ptrCast(handler_obj));
    host.listen_sock = s;
    host.listen_port = actual_port;
    host.http_handler = handler_obj;
    return api.JSValueMakeNumber(cx, @floatFromInt(actual_port));
}

fn httpFinishNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 3) return api.JSValueMakeBoolean(cx, false);
    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .waiting_js and conn.req_id == req_id) { target = conn; break; }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    defer conn.reset(host.allocator);
    if (conn.sock == INVALID_SOCKET) return api.JSValueMakeBoolean(cx, false);

    const status_f = api.JSValueToNumber(cx, argv[1], null);
    const status: u16 = if (std.math.isFinite(status_f) and status_f >= 100 and status_f <= 599) @intFromFloat(status_f) else 200;
    const headers_json = valueToUtf8(host.allocator, cx, argv[2]) orelse return api.JSValueMakeBoolean(cx, false);
    defer host.allocator.free(headers_json);

    var file_handle: HANDLE = null;
    defer if (file_handle != null and file_handle != INVALID_HANDLE_VALUE) { _ = k32.CloseHandle(file_handle); };
    var body_len: u64 = 0;
    var body_slice: []const u8 = &.{};

    if (argc >= 5 and argv[4] != null and !api.JSValueIsNull(cx, argv[4]) and !api.JSValueIsUndefined(cx, argv[4])) {
        if (valueToUtf8(host.allocator, cx, argv[4])) |fp| {
            defer host.allocator.free(fp);
            if (utf8ToUtf16Z(host.allocator, fp)) |wpath| {
                defer host.allocator.free(wpath);
                file_handle = k32.CreateFileW(wpath.ptr, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, 0, null);
                if (file_handle == INVALID_HANDLE_VALUE) {
                    file_handle = null;
                    _ = sendAllSock(conn.sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
                    return api.JSValueMakeBoolean(cx, true);
                }
                var fsize: i64 = 0;
                if (k32.GetFileSizeEx(file_handle, &fsize) != 0 and fsize >= 0) body_len = @intCast(fsize);
            } else |_| {}
        }
    } else if (argc >= 4 and argv[3] != null and !api.JSValueIsNull(cx, argv[3]) and !api.JSValueIsUndefined(cx, argv[3])) {
        if (getTypedArraySlice(cx, argv[3])) |slice| {
            body_slice = slice;
            body_len = slice.len;
        }
    }

    var hdr_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_buf.deinit(host.allocator);
    const status_line = std.fmt.allocPrint(host.allocator, "HTTP/1.1 {d} {s}\r\n", .{ status, statusReason(status) }) catch return api.JSValueMakeBoolean(cx, false);
    defer host.allocator.free(status_line);
    hdr_buf.appendSlice(host.allocator, status_line) catch return api.JSValueMakeBoolean(cx, false);

    var has_cl = false;
    var has_conn = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding")) continue;
                if (std.ascii.eqlIgnoreCase(k, "content-length")) has_cl = true;
                if (std.ascii.eqlIgnoreCase(k, "connection")) has_conn = true;
                hdr_buf.appendSlice(host.allocator, k) catch continue;
                hdr_buf.appendSlice(host.allocator, ": ") catch continue;
                hdr_buf.appendSlice(host.allocator, v) catch continue;
                hdr_buf.appendSlice(host.allocator, "\r\n") catch continue;
            }
        }
    } else |_| {}
    if (!has_cl) {
        const cl = std.fmt.allocPrint(host.allocator, "Content-Length: {d}\r\n", .{body_len}) catch return api.JSValueMakeBoolean(cx, false);
        defer host.allocator.free(cl);
        hdr_buf.appendSlice(host.allocator, cl) catch return api.JSValueMakeBoolean(cx, false);
    }
    if (!has_conn) hdr_buf.appendSlice(host.allocator, "Connection: close\r\n") catch return api.JSValueMakeBoolean(cx, false);
    hdr_buf.appendSlice(host.allocator, "\r\n") catch return api.JSValueMakeBoolean(cx, false);

    if (!sendAllSock(conn.sock, hdr_buf.items)) return api.JSValueMakeBoolean(cx, false);
    if (!conn.is_head) {
        if (file_handle != null) {
            var fbuf: [64 * 1024]u8 = undefined;
            while (true) {
                var n: DWORD = 0;
                if (k32.ReadFile(file_handle, &fbuf, @intCast(fbuf.len), &n, null) == 0 or n == 0) break;
                if (!sendAllSock(conn.sock, fbuf[0..n])) break;
            }
        } else if (body_slice.len > 0) {
            _ = sendAllSock(conn.sock, body_slice);
        }
    }
    host.gc_work_ops +|= 1;
    return api.JSValueMakeBoolean(cx, true);
}

fn httpStreamStartNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 3) return api.JSValueMakeBoolean(cx, false);
    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .waiting_js and conn.req_id == req_id) { target = conn; break; }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    if (conn.sock == INVALID_SOCKET) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    const status_f = api.JSValueToNumber(cx, argv[1], null);
    const status: u16 = if (std.math.isFinite(status_f) and status_f >= 100 and status_f <= 599) @intFromFloat(status_f) else 200;
    const headers_json = valueToUtf8(host.allocator, cx, argv[2]) orelse {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    defer host.allocator.free(headers_json);

    var hdr_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_buf.deinit(host.allocator);
    const status_line = std.fmt.allocPrint(host.allocator, "HTTP/1.1 {d} {s}\r\n", .{ status, statusReason(status) }) catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    defer host.allocator.free(status_line);
    hdr_buf.appendSlice(host.allocator, status_line) catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    var has_conn = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") or std.ascii.eqlIgnoreCase(k, "content-length")) continue;
                if (std.ascii.eqlIgnoreCase(k, "connection")) has_conn = true;
                hdr_buf.appendSlice(host.allocator, k) catch continue;
                hdr_buf.appendSlice(host.allocator, ": ") catch continue;
                hdr_buf.appendSlice(host.allocator, v) catch continue;
                hdr_buf.appendSlice(host.allocator, "\r\n") catch continue;
            }
        }
    } else |_| {}
    hdr_buf.appendSlice(host.allocator, "Transfer-Encoding: chunked\r\n") catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    if (!has_conn) hdr_buf.appendSlice(host.allocator, "Connection: close\r\n") catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    hdr_buf.appendSlice(host.allocator, "\r\n") catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    if (!sendAllSock(conn.sock, hdr_buf.items)) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    if (conn.is_head) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    conn.state = .streaming;
    conn.last_activity_ms = nowMs();
    host.gc_work_ops +|= 1;
    return api.JSValueMakeBoolean(cx, true);
}

fn httpStreamChunkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 2) return api.JSValueMakeBoolean(cx, false);
    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .streaming and conn.req_id == req_id) { target = conn; break; }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    if (conn.sock == INVALID_SOCKET) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeBoolean(cx, true);
    if (slice.len == 0) return api.JSValueMakeBoolean(cx, true);
    var len_buf: [24]u8 = undefined;
    const len_hdr = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{slice.len}) catch return api.JSValueMakeBoolean(cx, false);
    if (!sendAllSock(conn.sock, len_hdr) or !sendAllSock(conn.sock, slice) or !sendAllSock(conn.sock, "\r\n")) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    conn.last_activity_ms = nowMs();
    return api.JSValueMakeBoolean(cx, true);
}

fn httpStreamEndNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&host.conns) |*conn| {
        if (conn.state == .streaming and conn.req_id == req_id) {
            if (conn.sock != INVALID_SOCKET) _ = sendAllSock(conn.sock, "0\r\n\r\n");
            conn.reset(host.allocator);
            host.gc_work_ops +|= 1;
            return api.JSValueMakeBoolean(cx, true);
        }
    }
    return api.JSValueMakeBoolean(cx, false);
}

fn httpStreamOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&host.conns) |*conn| {
        if ((conn.state == .streaming or conn.state == .waiting_js) and conn.req_id == req_id) {
            if (conn.sock == INVALID_SOCKET) {
                conn.reset(host.allocator);
                return api.JSValueMakeBoolean(cx, false);
            }
            var pfd = WSAPollFd{ .fd = conn.sock, .events = POLLRDNORM, .revents = 0 };
            const prc = wsa.WSAPoll(@ptrCast(&pfd), 1, 0);
            if (prc > 0) {
                if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) {
                    conn.reset(host.allocator);
                    return api.JSValueMakeBoolean(cx, false);
                }
                if ((pfd.revents & POLLRDNORM) != 0) {
                    var peek_byte: [1]u8 = undefined;
                    const rn = wsa.recv(conn.sock, &peek_byte, 1, MSG_PEEK);
                    if (rn == 0) {
                        conn.reset(host.allocator);
                        return api.JSValueMakeBoolean(cx, false);
                    }
                }
            }
            return api.JSValueMakeBoolean(cx, true);
        }
    }
    return api.JSValueMakeBoolean(cx, false);
}

fn tcpListenOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const hostname = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(hostname);
    const port_num = api.JSValueToNumber(cx, argv[1], null);
    const port: u16 = if (std.math.isFinite(port_num) and port_num >= 0 and port_num <= 65535) @intFromFloat(port_num) else 0;

    const s = wsa.socket(AF_INET, SOCK_STREAM, 0);
    if (s == INVALID_SOCKET) return api.JSValueMakeNull(cx);
    const one: i32 = 1;
    _ = wsa.setsockopt(s, SOL_SOCKET, SO_REUSEADDR, std.mem.asBytes(&one).ptr, @sizeOf(i32));
    var addr = SockAddrIn{
        .sin_family = AF_INET,
        .sin_port = std.mem.nativeToBig(u16, port),
        .sin_addr = parseHostV4(hostname),
    };
    if (wsa.bind(s, &addr, @sizeOf(SockAddrIn)) != 0 or wsa.listen(s, 16) != 0) {
        _ = wsa.closesocket(s);
        return api.JSValueMakeNull(cx);
    }
    var bound: SockAddrIn = undefined;
    var blen: i32 = @sizeOf(SockAddrIn);
    var actual_port = port;
    if (wsa.getsockname(s, &bound, &blen) == 0) actual_port = std.mem.bigToNative(u16, bound.sin_port);
    const obj = api.JSObjectMake(cx, null, null) orelse {
        _ = wsa.closesocket(s);
        return api.JSValueMakeNull(cx);
    };
    setObjProp(cx, obj, "sock", api.JSValueMakeNumber(cx, @floatFromInt(s)));
    setObjProp(cx, obj, "port", api.JSValueMakeNumber(cx, @floatFromInt(actual_port)));
    return @ptrCast(obj);
}

fn tcpListenCloseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeUndefined(cx);
    const s: SOCKET = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[0], null)));
    if (s != INVALID_SOCKET) _ = wsa.closesocket(s);
    return api.JSValueMakeUndefined(cx);
}

fn secretGetNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const service = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(service);
    const name = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(name);
    const target = std.fmt.allocPrint(allocator, "{s}/{s}", .{ service, name }) catch return api.JSValueMakeNull(cx);
    defer allocator.free(target);
    const wtarget = utf8ToUtf16Z(allocator, target) catch return api.JSValueMakeNull(cx);
    defer allocator.free(wtarget);

    var cred: ?*CREDENTIALW = null;
    if (advapi32.CredReadW(wtarget.ptr, CRED_TYPE_GENERIC, 0, &cred) == 0 or cred == null) {
        return api.JSValueMakeNull(cx);
    }
    defer advapi32.CredFree(cred);
    const c_ptr = cred.?;
    if (c_ptr.CredentialBlob == null or c_ptr.CredentialBlobSize == 0) return makeJsString(cx, "");
    return makeJsString(cx, c_ptr.CredentialBlob.?[0..c_ptr.CredentialBlobSize]);
}

fn secretSetNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return api.JSValueMakeBoolean(cx, false);
    const allocator = std.heap.smp_allocator;
    const service = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(service);
    const name = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(name);
    const value = valueToUtf8(allocator, cx, argv[2]) orelse return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(value);
    const target = std.fmt.allocPrint(allocator, "{s}/{s}", .{ service, name }) catch return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(target);
    const wtarget = utf8ToUtf16Z(allocator, target) catch return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(wtarget);
    const wuser = utf8ToUtf16Z(allocator, name) catch return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(wuser);

    var cred = CREDENTIALW{
        .Type = CRED_TYPE_GENERIC,
        .TargetName = wtarget.ptr,
        .UserName = wuser.ptr,
        .CredentialBlobSize = @intCast(value.len),
        .CredentialBlob = if (value.len > 0) value.ptr else null,
        .Persist = CRED_PERSIST_LOCAL_MACHINE,
    };
    return api.JSValueMakeBoolean(cx, advapi32.CredWriteW(&cred, 0) != 0);
}

fn secretDeleteNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeBoolean(cx, false);
    const allocator = std.heap.smp_allocator;
    const service = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(service);
    const name = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(name);
    const target = std.fmt.allocPrint(allocator, "{s}/{s}", .{ service, name }) catch return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(target);
    const wtarget = utf8ToUtf16Z(allocator, target) catch return api.JSValueMakeBoolean(cx, false);
    defer allocator.free(wtarget);
    return api.JSValueMakeBoolean(cx, advapi32.CredDeleteW(wtarget.ptr, CRED_TYPE_GENERIC, 0) != 0);
}

fn httpStopNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| host.stopServer();
    return api.JSValueMakeUndefined(cx);
}

fn fetchStartNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return api.JSValueMakeNumber(cx, -1);
    const allocator = std.heap.smp_allocator;
    const method = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    errdefer allocator.free(method);
    const url = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    errdefer allocator.free(url);
    const headers_json = valueToUtf8(allocator, cx, argv[2]) orelse return api.JSValueMakeNumber(cx, -1);
    errdefer allocator.free(headers_json);
    var req_body: ?[]u8 = null;
    errdefer if (req_body) |b| allocator.free(b);
    if (argc >= 4 and argv[3] != null and !api.JSValueIsNull(cx, argv[3]) and !api.JSValueIsUndefined(cx, argv[3])) {
        if (getTypedArraySlice(cx, argv[3])) |slice| {
            req_body = allocator.dupe(u8, slice) catch return api.JSValueMakeNumber(cx, -1);
        } else if (valueToUtf8(allocator, cx, argv[3])) |s| {
            req_body = s;
        }
    }
    const follow_redirects = if (argc >= 5 and argv[4] != null and !api.JSValueIsUndefined(cx, argv[4]))
        api.JSValueToBoolean(cx, argv[4])
    else
        true;
    const decompress_opt = if (argc >= 6 and argv[5] != null and !api.JSValueIsUndefined(cx, argv[5]))
        api.JSValueToBoolean(cx, argv[5])
    else
        true;
    var chosen: ?usize = null;
    for (&g_fetch_slots, 0..) |*slot, i| {
        if (slot.state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) { chosen = i; break; }
    }
    const idx = chosen orelse {
        allocator.free(method); allocator.free(url); allocator.free(headers_json);
        if (req_body) |b| allocator.free(b);
        return api.JSValueMakeNumber(cx, -1);
    };
    const id = g_next_fetch_id;
    g_next_fetch_id += 1;
    const slot = &g_fetch_slots[idx];
    slot.id = id;
    slot.req_method = method;
    slot.req_url = url;
    slot.req_headers_json = headers_json;
    slot.req_body = req_body;
    slot.follow_redirects = follow_redirects;
    slot.decompress = decompress_opt;
    slot.status = 0;
    slot.final_url = &.{};
    slot.resp_headers_json = &.{};
    slot.resp_body = null;
    slot.err_msg = null;
    const thread = std.Thread.spawn(.{}, fetchWorker, .{idx}) catch {
        allocator.free(method); allocator.free(url); allocator.free(headers_json);
        if (req_body) |b| allocator.free(b);
        slot.state.store(0, .release);
        return api.JSValueMakeNumber(cx, -1);
    };
    thread.detach();
    return api.JSValueMakeNumber(cx, @floatFromInt(id));
}

fn fetchPollNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const allocator = std.heap.smp_allocator;
    for (&g_fetch_slots) |*slot| {
        if (slot.id != id) continue;
        if (slot.state.load(.acquire) != 2) return api.JSValueMakeNull(cx);
        const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
        if (slot.err_msg) |em| {
            setObjProp(cx, obj, "error", makeJsString(cx, em));
            allocator.free(em);
            slot.err_msg = null;
        } else {
            setObjProp(cx, obj, "status", api.JSValueMakeNumber(cx, @floatFromInt(slot.status)));
            setObjProp(cx, obj, "url", makeJsString(cx, slot.final_url));
            setObjProp(cx, obj, "headersJson", makeJsString(cx, slot.resp_headers_json));
            if (slot.resp_body) |rb| {
                setObjProp(cx, obj, "body", makeJsUint8Array(cx, rb));
                allocator.free(rb);
                slot.resp_body = null;
            } else setObjProp(cx, obj, "body", makeJsUint8Array(cx, &.{}));
        }
        if (slot.final_url.len > 0) allocator.free(slot.final_url);
        if (slot.resp_headers_json.len > 0) allocator.free(slot.resp_headers_json);
        slot.final_url = &.{};
        slot.resp_headers_json = &.{};
        slot.id = 0;
        slot.state.store(0, .release);
        return @ptrCast(obj);
    }
    return api.JSValueMakeNull(cx);
}

// ---------------------------------------------------------------------------
// Native Win32 Filesystem callbacks
// ---------------------------------------------------------------------------

fn fsStatNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(p);
    const w = utf8ToUtf16Z(allocator, p) catch return api.JSValueMakeNull(cx);
    defer allocator.free(w);
    var data: WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (k32.GetFileAttributesExW(w.ptr, 0, &data) == 0) {
        const err_obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
        setObjProp(cx, err_obj, "error", makeJsString(cx, winErrCode(k32.GetLastError())));
        return @ptrCast(err_obj);
    }
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    const size: u64 = (@as(u64, data.nFileSizeHigh) << 32) | @as(u64, data.nFileSizeLow);
    const is_dir = (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
    const is_link = (data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;
    setObjProp(cx, obj, "size", api.JSValueMakeNumber(cx, @floatFromInt(size)));
    setObjProp(cx, obj, "isDir", api.JSValueMakeBoolean(cx, is_dir));
    setObjProp(cx, obj, "isFile", api.JSValueMakeBoolean(cx, !is_dir and !is_link));
    setObjProp(cx, obj, "isSymlink", api.JSValueMakeBoolean(cx, is_link));
    setObjProp(cx, obj, "mtimeMs", api.JSValueMakeNumber(cx, filetimeToMs(data.ftLastWriteTime)));
    setObjProp(cx, obj, "atimeMs", api.JSValueMakeNumber(cx, filetimeToMs(data.ftLastAccessTime)));
    setObjProp(cx, obj, "birthtimeMs", api.JSValueMakeNumber(cx, filetimeToMs(data.ftCreationTime)));
    return @ptrCast(obj);
}

fn fsReaddirNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(p);
    const trimmed = std.mem.trimEnd(u8, p, "\\/");
    const pattern = std.fmt.allocPrint(allocator, "{s}\\*", .{if (trimmed.len == 0) "." else trimmed}) catch return api.JSValueMakeNull(cx);
    defer allocator.free(pattern);
    const wp = utf8ToUtf16Z(allocator, pattern) catch return api.JSValueMakeNull(cx);
    defer allocator.free(wp);

    var fd: WIN32_FIND_DATAW = undefined;
    const h = k32.FindFirstFileW(wp.ptr, &fd);
    if (h == INVALID_HANDLE_VALUE) {
        const err = k32.GetLastError();
        if (err == 2 or err == 18) return makeJsString(cx, "[]");
        const err_str = std.fmt.allocPrint(allocator, "ERR:{s}", .{winErrCode(err)}) catch return api.JSValueMakeNull(cx);
        defer allocator.free(err_str);
        return makeJsString(cx, err_str);
    }
    defer _ = k32.FindClose(h);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    out.append(allocator, '[') catch return api.JSValueMakeNull(cx);
    var first = true;
    while (true) {
        const wname = std.mem.sliceTo(&fd.cFileName, 0);
        if (utf16ToUtf8(allocator, wname)) |name| {
            defer allocator.free(name);
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                if (!first) out.append(allocator, ',') catch {};
                first = false;
                const kind: u8 = if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) 3 else if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) 2 else 1;
                out.append(allocator, '[') catch {};
                appendJsonString(allocator, &out, name) catch {};
                var kb: [4]u8 = undefined;
                const ks = std.fmt.bufPrint(&kb, ",{d}]", .{kind}) catch ",1]";
                out.appendSlice(allocator, ks) catch {};
            }
        } else |_| {}
        if (k32.FindNextFileW(h, &fd) == 0) break;
    }
    out.append(allocator, ']') catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, out.items);
}

fn fsReadFileNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(p);
    const bytes = std.Io.Dir.cwd().readFileAlloc(g_io, p, allocator, std.Io.Limit.unlimited) catch {
        return makeJsString(cx, "ERR:ENOENT");
    };
    defer allocator.free(bytes);
    return makeJsUint8Array(cx, bytes);
}

fn fsWriteFileNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(p);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    const append = api.JSValueToBoolean(cx, argv[2]);
    const w = utf8ToUtf16Z(allocator, p) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(w);
    const disp: DWORD = if (append) 4 else 2; // OPEN_ALWAYS vs CREATE_ALWAYS
    const h = k32.CreateFileW(w.ptr, GENERIC_WRITE, FILE_SHARE_READ, null, disp, 0, null);
    if (h == INVALID_HANDLE_VALUE) return makeJsString(cx, winErrCode(k32.GetLastError()));
    defer _ = k32.CloseHandle(h);
    if (append) _ = k32.SetFilePointerEx(h, 0, null, 2); // FILE_END
    var off: usize = 0;
    while (off < slice.len) {
        const chunk: DWORD = @intCast(@min(slice.len - off, 1024 * 1024));
        var n: DWORD = 0;
        if (k32.WriteFile(h, slice.ptr + off, chunk, &n, null) == 0) return makeJsString(cx, winErrCode(k32.GetLastError()));
        off += n;
    }
    return api.JSValueMakeNull(cx);
}

fn fsMkdirNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(p);
    const recursive = api.JSValueToBoolean(cx, argv[1]);
    if (recursive) {
        std.Io.Dir.cwd().createDirPath(g_io, p) catch return makeJsString(cx, "EIO");
        return api.JSValueMakeNull(cx);
    }
    const w = utf8ToUtf16Z(allocator, p) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(w);
    if (k32.CreateDirectoryW(w.ptr, null) != 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, winErrCode(k32.GetLastError()));
}

fn fsUnlinkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(p);
    const w = utf8ToUtf16Z(allocator, p) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(w);
    if (k32.DeleteFileW(w.ptr) != 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, winErrCode(k32.GetLastError()));
}

fn fsRmdirNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(p);
    const w = utf8ToUtf16Z(allocator, p) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(w);
    if (k32.RemoveDirectoryW(w.ptr) != 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, winErrCode(k32.GetLastError()));
}

fn fsRenameNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const src = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(src);
    const dst = valueToUtf8(allocator, cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(dst);
    const ws = utf8ToUtf16Z(allocator, src) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(ws);
    const wd = utf8ToUtf16Z(allocator, dst) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(wd);
    if (k32.MoveFileExW(ws.ptr, wd.ptr, 1 | 2) != 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, winErrCode(k32.GetLastError()));
}

fn fsCopyNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const src = valueToUtf8(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(src);
    const dst = valueToUtf8(allocator, cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(dst);
    const ws = utf8ToUtf16Z(allocator, src) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(ws);
    const wd = utf8ToUtf16Z(allocator, dst) catch return makeJsString(cx, "EINVAL");
    defer allocator.free(wd);
    if (k32.CopyFileW(ws.ptr, wd.ptr, 0) != 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, winErrCode(k32.GetLastError()));
}

fn fsRealpathNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(p);
    const w = utf8ToUtf16Z(allocator, p) catch return api.JSValueMakeNull(cx);
    defer allocator.free(w);
    const h = k32.CreateFileW(w.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
    if (h == INVALID_HANDLE_VALUE) return api.JSValueMakeNull(cx);
    defer _ = k32.CloseHandle(h);
    var out_w: [4096]u16 = undefined;
    const n = k32.GetFinalPathNameByHandleW(h, &out_w, out_w.len, 0);
    if (n == 0 or n >= out_w.len) return makeJsString(cx, p);
    const utf8 = utf16ToUtf8(allocator, out_w[0..n]) catch return makeJsString(cx, p);
    defer allocator.free(utf8);
    const clean = if (std.mem.startsWith(u8, utf8, "\\\\?\\")) utf8[4..] else utf8;
    return makeJsString(cx, clean);
}

fn fsStatfsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(p);
    const w = utf8ToUtf16Z(allocator, p) catch return api.JSValueMakeNull(cx);
    defer allocator.free(w);
    var avail: u64 = 0;
    var total: u64 = 0;
    var free: u64 = 0;
    if (k32.GetDiskFreeSpaceExW(w.ptr, &avail, &total, &free) == 0) return api.JSValueMakeNull(cx);
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    const bsize: u64 = 4096;
    setObjProp(cx, obj, "bsize", api.JSValueMakeNumber(cx, @floatFromInt(bsize)));
    setObjProp(cx, obj, "blocks", api.JSValueMakeNumber(cx, @floatFromInt(total / bsize)));
    setObjProp(cx, obj, "bfree", api.JSValueMakeNumber(cx, @floatFromInt(free / bsize)));
    setObjProp(cx, obj, "bavail", api.JSValueMakeNumber(cx, @floatFromInt(avail / bsize)));
    return @ptrCast(obj);
}

fn fsOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const allocator = std.heap.smp_allocator;
    const p = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    defer allocator.free(p);
    const mode = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    defer allocator.free(mode);
    const w = utf8ToUtf16Z(allocator, p) catch return api.JSValueMakeNumber(cx, -1);
    defer allocator.free(w);
    const access: DWORD = if (std.mem.eql(u8, mode, "r")) GENERIC_READ else if (std.mem.eql(u8, mode, "w") or std.mem.eql(u8, mode, "a")) GENERIC_WRITE else GENERIC_READ | GENERIC_WRITE;
    const disp: DWORD = if (std.mem.eql(u8, mode, "r") or std.mem.eql(u8, mode, "r+")) OPEN_EXISTING else if (std.mem.eql(u8, mode, "w") or std.mem.eql(u8, mode, "w+")) 2 else 4;
    const h = k32.CreateFileW(w.ptr, access, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, disp, 0, null);
    if (h == INVALID_HANDLE_VALUE) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, @floatFromInt(host.allocHandle(h)));
}

fn fsPreadNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const h = host.getHandle(id) orelse return api.JSValueMakeNumber(cx, -1);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const pos: i64 = @intFromFloat(api.JSValueToNumber(cx, argv[4], null));
    if (pos >= 0) _ = k32.SetFilePointerEx(h, pos, null, 0);
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    var n: DWORD = 0;
    if (k32.ReadFile(h, slice.ptr + off, @intCast(@min(len, slice.len - off)), &n, null) == 0) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn fsPwriteNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const h = host.getHandle(id) orelse return api.JSValueMakeNumber(cx, -1);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const pos: i64 = @intFromFloat(api.JSValueToNumber(cx, argv[4], null));
    if (pos >= 0) _ = k32.SetFilePointerEx(h, pos, null, 0);
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    var n: DWORD = 0;
    if (k32.WriteFile(h, slice.ptr + off, @intCast(@min(len, slice.len - off)), &n, null) == 0) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn fsCloseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, 0);
    if (argc >= 1) host.closeHandleId(@intFromFloat(api.JSValueToNumber(cx, argv[0], null)));
    return api.JSValueMakeNumber(cx, 0);
}

// ---------------------------------------------------------------------------
// Native Win32 CreateProcessW + anonymous pipes (async & sync)
// ---------------------------------------------------------------------------

fn quoteWinArg(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), arg: []const u8) !void {
    const needs_quote = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") != null;
    if (!needs_quote) { try out.appendSlice(allocator, arg); return; }
    try out.append(allocator, '"');
    var backslashes: usize = 0;
    for (arg) |ch| {
        if (ch == '\\') {
            backslashes += 1;
        } else if (ch == '"') {
            try out.appendNTimes(allocator, '\\', backslashes * 2 + 1);
            try out.append(allocator, '"');
            backslashes = 0;
        } else {
            if (backslashes > 0) { try out.appendNTimes(allocator, '\\', backslashes); backslashes = 0; }
            try out.append(allocator, ch);
        }
    }
    if (backslashes > 0) try out.appendNTimes(allocator, '\\', backslashes * 2);
    try out.append(allocator, '"');
}

fn spawnNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 2) return api.JSValueMakeNull(cx);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv_json = valueToUtf8(arena, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    const opts_json = valueToUtf8(arena, cx, argv[1]) orelse "{}";

    const parsed_argv = std.json.parseFromSlice(std.json.Value, arena, argv_json, .{}) catch return api.JSValueMakeNull(cx);
    if (parsed_argv.value != .array or parsed_argv.value.array.items.len == 0) return api.JSValueMakeNull(cx);

    var cmdline: std.ArrayListUnmanaged(u8) = .empty;
    for (parsed_argv.value.array.items, 0..) |item, i| {
        if (item != .string) return api.JSValueMakeNull(cx);
        if (i > 0) cmdline.append(arena, ' ') catch return api.JSValueMakeNull(cx);
        quoteWinArg(arena, &cmdline, item.string) catch return api.JSValueMakeNull(cx);
    }
    const wcmd = utf8ToUtf16Z(arena, cmdline.items) catch return api.JSValueMakeNull(cx);

    var cwd_w: ?[:0]u16 = null;
    var env_block: ?[]u16 = null;
    var stdin_mode: []const u8 = "ignore";
    var stdout_mode: []const u8 = "pipe";
    var stderr_mode: []const u8 = "pipe";
    var detached = false;
    var hide_window = true;

    if (std.json.parseFromSlice(std.json.Value, arena, opts_json, .{})) |po| {
        if (po.value == .object) {
            if (po.value.object.get("cwd")) |v| if (v == .string and v.string.len > 0) { cwd_w = utf8ToUtf16Z(arena, v.string) catch null; };
            if (po.value.object.get("stdin")) |v| if (v == .string) { stdin_mode = v.string; };
            if (po.value.object.get("stdout")) |v| if (v == .string) { stdout_mode = v.string; };
            if (po.value.object.get("stderr")) |v| if (v == .string) { stderr_mode = v.string; };
            if (po.value.object.get("detached")) |v| if (v == .bool) { detached = v.bool; };
            if (po.value.object.get("windowsHide")) |v| if (v == .bool) { hide_window = v.bool; };
            if (po.value.object.get("env")) |v| if (v == .object) {
                var ebuf: std.ArrayListUnmanaged(u16) = .empty;
                var it = v.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    const pair = std.fmt.allocPrint(arena, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.*.string }) catch continue;
                    const wp = utf8ToUtf16Z(arena, pair) catch continue;
                    ebuf.appendSlice(arena, wp) catch continue;
                    ebuf.append(arena, 0) catch continue;
                }
                ebuf.append(arena, 0) catch {};
                env_block = ebuf.items;
            };
        }
    } else |_| {}

    var sa = SECURITY_ATTRIBUTES{ .bInheritHandle = 1 };
    var si: STARTUPINFOW = .{ .dwFlags = STARTF_USESTDHANDLES };
    var pi: PROCESS_INFORMATION = .{};

    var p_stdin_r: HANDLE = null;
    var p_stdin_w: HANDLE = null;
    var p_stdout_r: HANDLE = null;
    var p_stdout_w: HANDLE = null;
    var p_stderr_r: HANDLE = null;
    var p_stderr_w: HANDLE = null;
    var nul_r: HANDLE = null;
    var nul_w: HANDLE = null;
    defer {
        if (p_stdin_r != null) _ = k32.CloseHandle(p_stdin_r);
        if (p_stdout_w != null) _ = k32.CloseHandle(p_stdout_w);
        if (p_stderr_w != null) _ = k32.CloseHandle(p_stderr_w);
        if (nul_r != null and nul_r != INVALID_HANDLE_VALUE) _ = k32.CloseHandle(nul_r);
        if (nul_w != null and nul_w != INVALID_HANDLE_VALUE) _ = k32.CloseHandle(nul_w);
    }

    const nul_wpath = [_:0]u16{ 'N', 'U', 'L' };
    if (std.mem.eql(u8, stdin_mode, "pipe")) {
        if (k32.CreatePipe(&p_stdin_r, &p_stdin_w, &sa, 0) == 0) return api.JSValueMakeNull(cx);
        _ = k32.SetHandleInformation(p_stdin_w, HANDLE_FLAG_INHERIT, 0);
        si.hStdInput = p_stdin_r;
    } else if (std.mem.eql(u8, stdin_mode, "inherit")) {
        si.hStdInput = k32.GetStdHandle(@bitCast(@as(i32, -10)));
    } else {
        nul_r = k32.CreateFileW(&nul_wpath, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, null);
        si.hStdInput = nul_r;
    }

    if (std.mem.eql(u8, stdout_mode, "pipe")) {
        if (k32.CreatePipe(&p_stdout_r, &p_stdout_w, &sa, 0) == 0) return api.JSValueMakeNull(cx);
        _ = k32.SetHandleInformation(p_stdout_r, HANDLE_FLAG_INHERIT, 0);
        si.hStdOutput = p_stdout_w;
    } else if (std.mem.eql(u8, stdout_mode, "inherit")) {
        si.hStdOutput = k32.GetStdHandle(@bitCast(@as(i32, -11)));
    } else {
        nul_w = k32.CreateFileW(&nul_wpath, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, null);
        si.hStdOutput = nul_w;
    }

    if (std.mem.eql(u8, stderr_mode, "pipe")) {
        if (k32.CreatePipe(&p_stderr_r, &p_stderr_w, &sa, 0) == 0) return api.JSValueMakeNull(cx);
        _ = k32.SetHandleInformation(p_stderr_r, HANDLE_FLAG_INHERIT, 0);
        si.hStdError = p_stderr_w;
    } else if (std.mem.eql(u8, stderr_mode, "inherit")) {
        si.hStdError = k32.GetStdHandle(@bitCast(@as(i32, -12)));
    } else {
        if (nul_w == null) nul_w = k32.CreateFileW(&nul_wpath, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, &sa, OPEN_EXISTING, 0, null);
        si.hStdError = nul_w;
    }

    var flags: DWORD = 0;
    if (hide_window) flags |= CREATE_NO_WINDOW;
    if (env_block != null) flags |= CREATE_UNICODE_ENVIRONMENT;
    if (detached) flags |= DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP;

    const ok = k32.CreateProcessW(
        null,
        wcmd.ptr,
        null,
        null,
        1,
        flags,
        if (env_block) |eb| @ptrCast(eb.ptr) else null,
        if (cwd_w) |cw| cw.ptr else null,
        &si,
        &pi,
    );
    if (ok == 0) {
        if (p_stdin_w != null) _ = k32.CloseHandle(p_stdin_w);
        if (p_stdout_r != null) _ = k32.CloseHandle(p_stdout_r);
        if (p_stderr_r != null) _ = k32.CloseHandle(p_stderr_r);
        return api.JSValueMakeNull(cx);
    }
    if (pi.hThread != null) _ = k32.CloseHandle(pi.hThread);

    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    setObjProp(cx, obj, "pid", api.JSValueMakeNumber(cx, @floatFromInt(pi.dwProcessId)));
    setObjProp(cx, obj, "procHandle", api.JSValueMakeNumber(cx, @floatFromInt(host.allocHandle(pi.hProcess))));
    setObjProp(cx, obj, "stdinFd", api.JSValueMakeNumber(cx, @floatFromInt(host.allocHandle(p_stdin_w))));
    setObjProp(cx, obj, "stdoutFd", api.JSValueMakeNumber(cx, @floatFromInt(host.allocHandle(p_stdout_r))));
    setObjProp(cx, obj, "stderrFd", api.JSValueMakeNumber(cx, @floatFromInt(host.allocHandle(p_stderr_r))));
    return @ptrCast(obj);
}

fn procPollNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 1) return api.JSValueMakeNull(cx);
    const id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const wait_ms: DWORD = if (argc >= 2 and argv[1] != null) @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[1], null))) else 0;
    const h = host.getHandle(id) orelse return api.JSValueMakeNumber(cx, 0);
    if (k32.WaitForSingleObject(h, wait_ms) != WAIT_OBJECT_0) return api.JSValueMakeNull(cx);
    var code: DWORD = 0;
    _ = k32.GetExitCodeProcess(h, &code);
    host.closeHandleId(id);
    return api.JSValueMakeNumber(cx, @floatFromInt(code));
}

fn pipeReadNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -2);
    if (argc < 2) return api.JSValueMakeNumber(cx, -2);
    const id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const h = host.getHandle(id) orelse return api.JSValueMakeNumber(cx, 0);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -2);
    var avail: DWORD = 0;
    if (k32.PeekNamedPipe(h, null, 0, null, &avail, null) == 0) {
        return api.JSValueMakeNumber(cx, 0); // broken pipe -> EOF
    }
    if (avail == 0) return api.JSValueMakeNumber(cx, -1); // would block
    var n: DWORD = 0;
    if (k32.ReadFile(h, slice.ptr, @intCast(@min(avail, slice.len)), &n, null) == 0) return api.JSValueMakeNumber(cx, 0);
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn pipeWriteNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const id: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const h = host.getHandle(id) orelse return api.JSValueMakeNumber(cx, -1);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    var n: DWORD = 0;
    if (k32.WriteFile(h, slice.ptr, @intCast(slice.len), &n, null) == 0) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn gcRequestNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| host.gc_requested = true;
    return api.JSValueMakeUndefined(cx);
}

fn setEventTickNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const fn_obj = api.JSValueToObject(cx, argv[0], null) orelse return api.JSValueMakeBoolean(cx, false);
    if (!api.JSObjectIsFunction(cx, fn_obj)) return api.JSValueMakeBoolean(cx, false);
    if (host.event_tick_fn) |prev| api.JSValueUnprotect(cx, @ptrCast(prev));
    api.JSValueProtect(cx, @ptrCast(fn_obj));
    host.event_tick_fn = fn_obj;
    return api.JSValueMakeBoolean(cx, true);
}

pub const Host = WinHost;

fn setExitHooksNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeUndefined(cx);
    if (argc < 2) return api.JSValueMakeUndefined(cx);
    const handler = argv[0] orelse return api.JSValueMakeUndefined(cx);
    const exit_value = argv[1] orelse return api.JSValueMakeUndefined(cx);
    const exit_fn = api.JSValueToObject(cx, exit_value, null) orelse return api.JSValueMakeUndefined(cx);
    api.JSValueProtect(cx, handler);
    api.JSValueProtect(cx, exit_value);
    host.uncaught_handler = handler;
    host.natural_exit_fn = exit_fn;
    return api.JSValueMakeUndefined(cx);
}
