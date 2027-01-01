//! Native application-runtime host primitives for Home (`home-app` & `home-tool`).
//!
//! Uses only the public-C JSC ABI (`extern_fns.zig` / `callback.zig`), so every
//! primitive works identically across `zig-js` and system `JavaScriptCore`.
//!
//! Capabilities:
//! - Concurrent HTTP/1.1 server (`Bun.serve` / `Home.serve`) with zero-copy
//!   static file streaming (`new Response(Bun.file(path))`)
//! - Non-blocking native Zig HTTP/TLS 1.3 `fetch()` on worker threads with
//!   full response headers, redirect following, and large-body disk streaming
//! - Non-blocking async process spawn (`fork` + `execvp` with `O_NONBLOCK` pipes),
//!   detached double-fork `setsid()` spawn, `waitpid`, `kill`, and POSIX signal delivery
//! - Zero-copy POSIX file I/O (`pread`/`pwrite` into JS `Uint8Array`), OS file
//!   descriptors (`open`/`fstat`/`fsync`/`ftruncate`), `opendir` errno probe,
//!   `statfs`, `rmdir`, `truncate`, `getloadavg`, `getifaddrs`, `getppid`, `execPath`
//! - Unified `poll()`-based event loop integrating `tool_timers.Loop`, HTTP
//!   sockets, async pipes, background fetches, and POSIX signals with 0% idle CPU.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const buffer_native = @import("tool_buffer_native.zig");
const dns = @import("tool_dns.zig");
const timers_mod = @import("tool_timers.zig");
const tool_sockets = @import("tool_sockets.zig");
const tls_serve = @import("tool_tls_serve.zig");
const tool_js_minify = @import("tool_js_minify.zig");

const PIPE_HANDLE_BASE: c_int = 0x1000_0000;
const PIPE_HANDLE_MAX: c_int = 0x7000_0000;

const c = std.c;
const JSValue = types.JSValue;
const JSContextRef = types.JSContextRef;
const JSObject = types.JSObject;
const JSGlobalObject = types.JSGlobalObject;

extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn getloadavg(loadavg: [*]f64, nelem: c_int) c_int;
extern "c" fn gethostname(name: [*]u8, namelen: usize) c_int;
extern "c" fn symlink(target: [*:0]const u8, linkpath: [*:0]const u8) c_int;
extern "c" fn link(oldpath: [*:0]const u8, newpath: [*:0]const u8) c_int;
const TimevalC = extern struct { tv_sec: c_long, tv_usec: c_int };
extern "c" fn utimes(path: [*:0]const u8, times: ?*const [2]TimevalC) c_int;

const DarwinStatfs = extern struct {
    f_bsize: u32,
    f_iosize: i32,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_fsid: [2]i32,
    f_owner: u32,
    f_type: u32,
    f_flags: u32,
    f_fssubtype: u32,
    f_fstypename: [16]u8,
    f_mntonname: [1024]u8,
    f_mntfromname: [1024]u8,
    f_flags_ext: u32,
    f_reserved: [7]u32,
};

const LinuxStatvfs = extern struct {
    f_bsize: c_ulong,
    f_frsize: c_ulong,
    f_blocks: u64,
    f_bfree: u64,
    f_bavail: u64,
    f_files: u64,
    f_ffree: u64,
    f_favail: u64,
    f_fsid: c_ulong,
    f_flag: c_ulong,
    f_namemax: c_ulong,
    __f_spare: [6]c_int,
};

extern "c" fn statvfs(path: [*:0]const u8, buf: *LinuxStatvfs) c_int;

const _darwin_ns = if (builtin.os.tag == .macos) struct {
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
    extern "c" fn statfs(path: [*:0]const u8, buf: *DarwinStatfs) c_int;
    extern "c" fn sysctlbyname(name: [*:0]const u8, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*const anyopaque, newlen: usize) c_int;
    extern "c" fn mach_host_self() u32;
    extern "c" fn host_statistics64(host_priv: u32, flavor: c_int, info: [*]u32, count: *u32) c_int;
    extern "c" fn getpagesize() c_int;
} else struct {};

const IfAddrs = extern struct {
    ifa_next: ?*IfAddrs,
    ifa_name: ?[*:0]const u8,
    ifa_flags: c_uint,
    ifa_addr: ?*c.sockaddr,
    ifa_netmask: ?*c.sockaddr,
    ifa_dstaddr: ?*c.sockaddr,
    ifa_data: ?*anyopaque,
};
extern "c" fn getifaddrs(ifap: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(ifa: ?*IfAddrs) void;

extern "c" fn JSC__VM__notifyNeedTermination(vm_ref: ?*anyopaque) void;
extern "c" fn JSGlobalObject__requestTermination(global: ?*JSContextRef) void;

// ---------------------------------------------------------------------------
// POSIX signal flag (async-signal-safe atomic bitmask)
// ---------------------------------------------------------------------------

var g_pending_signals = std.atomic.Value(u32).init(0);
var g_trapped_signal_mask = std.atomic.Value(u32).init(0);
var g_signals_installed = std.atomic.Value(bool).init(false);
var g_wake_pipe = [2]c_int{ -1, -1 };

var g_vm_break_on_sigint_active = std.atomic.Value(bool).init(false);
var g_vm_break_sigint_caught = std.atomic.Value(bool).init(false);
var g_vm_break_vm_ref = std.atomic.Value(usize).init(0);
var g_vm_break_ctx_ref = std.atomic.Value(usize).init(0);

const SIG_BIT_INT: u32 = 1 << 0;
const SIG_BIT_TERM: u32 = 1 << 1;
const SIG_BIT_HUP: u32 = 1 << 2;
const SIG_BIT_CHLD: u32 = 1 << 3;
const USER_SIG_MASK: u32 = SIG_BIT_INT | SIG_BIT_TERM | SIG_BIT_HUP;

fn wakeEventLoop() void {
    const wfd = g_wake_pipe[1];
    if (wfd >= 0) {
        var b: [1]u8 = .{1};
        _ = c.write(wfd, &b, 1);
    }
}

fn drainWakePipe() void {
    const rfd = g_wake_pipe[0];
    if (rfd < 0) return;
    var buf: [64]u8 = undefined;
    while (c.read(rfd, &buf, buf.len) > 0) {}
}

fn nowMs() i64 {
    var ts: c.timespec = .{ .sec = 0, .nsec = 0 };
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn signalHandler(sig: c.SIG) callconv(.c) void {
    if (sig == .INT and g_vm_break_on_sigint_active.load(.acquire)) {
        g_vm_break_sigint_caught.store(true, .release);
        if (comptime options.use_zig_js) {
            const vm_ptr = g_vm_break_vm_ref.load(.acquire);
            if (vm_ptr != 0) JSC__VM__notifyNeedTermination(@ptrFromInt(vm_ptr));
            const ctx_ptr = g_vm_break_ctx_ref.load(.acquire);
            if (ctx_ptr != 0) JSGlobalObject__requestTermination(@ptrFromInt(ctx_ptr));
        }
        return;
    }
    const bit: u32 = switch (sig) {
        .INT => SIG_BIT_INT,
        .TERM => SIG_BIT_TERM,
        .HUP => SIG_BIT_HUP,
        .CHLD => SIG_BIT_CHLD,
        else => 0,
    };
    if (bit != 0) {
        _ = g_pending_signals.fetchOr(bit, .release);
        wakeEventLoop();
    }
}

fn emptySigset() c.sigset_t {
    var mask: c.sigset_t = std.mem.zeroes(c.sigset_t);
    _ = c.sigemptyset(&mask);
    return mask;
}

fn updatePosixSignalHandlers() void {
    const mask = g_trapped_signal_mask.load(.acquire);
    const trap_int = ((mask & SIG_BIT_INT) != 0) or g_vm_break_on_sigint_active.load(.acquire);
    const trap_term = (mask & SIG_BIT_TERM) != 0;
    const trap_hup = (mask & SIG_BIT_HUP) != 0;

    var act = c.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = emptySigset(),
        .flags = c.SA.RESTART,
    };
    var dfl = c.Sigaction{
        .handler = .{ .handler = c.SIG.DFL },
        .mask = emptySigset(),
        .flags = 0,
    };
    _ = c.sigaction(c.SIG.INT, if (trap_int) &act else &dfl, null);
    _ = c.sigaction(c.SIG.TERM, if (trap_term) &act else &dfl, null);
    _ = c.sigaction(c.SIG.HUP, if (trap_hup) &act else &dfl, null);
}

pub fn enterVmBreakOnSigint(vm_ref: ?*anyopaque, eval_ctx: ?*JSContextRef) void {
    g_vm_break_sigint_caught.store(false, .release);
    g_vm_break_vm_ref.store(if (vm_ref) |p| @intFromPtr(p) else 0, .release);
    g_vm_break_ctx_ref.store(if (eval_ctx) |p| @intFromPtr(p) else 0, .release);
    g_vm_break_on_sigint_active.store(true, .release);
    updatePosixSignalHandlers();
}

pub fn exitVmBreakOnSigint() void {
    g_vm_break_on_sigint_active.store(false, .release);
    g_vm_break_vm_ref.store(0, .release);
    g_vm_break_ctx_ref.store(0, .release);
    updatePosixSignalHandlers();
}

pub fn takeVmBreakSigintCaught() bool {
    return g_vm_break_sigint_caught.swap(false, .acq_rel);
}

fn installPosixSignals() void {
    if (g_signals_installed.swap(true, .acq_rel)) return;
    if (c.pipe(&g_wake_pipe) == 0) {
        setNonBlocking(g_wake_pipe[0]);
        setNonBlocking(g_wake_pipe[1]);
    }
    // Ignore SIGPIPE so closed HTTP clients or child pipes never kill the process.
    var ign = c.Sigaction{
        .handler = .{ .handler = c.SIG.IGN },
        .mask = emptySigset(),
        .flags = 0,
    };
    _ = c.sigaction(c.SIG.PIPE, &ign, null);

    // Leave SIGINT/SIGTERM/SIGHUP at SIG_DFL until JS registers a listener or
    // vm breakOnSigint activates, so default OS signals terminate infinite loops.
    updatePosixSignalHandlers();
    var chld = c.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = emptySigset(),
        .flags = c.SA.RESTART | c.SA.NOCLDSTOP,
    };
    _ = c.sigaction(c.SIG.CHLD, &chld, null);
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

fn valueToUtf8Z(allocator: std.mem.Allocator, ctx: *JSContextRef, val: ?*JSValue) ?[:0]u8 {
    const raw = valueToUtf8(allocator, ctx, val) orelse return null;
    defer allocator.free(raw);
    return allocator.dupeSentinel(u8, raw, 0) catch null;
}

fn makeJsString(ctx: *JSContextRef, text: []const u8) ?*JSValue {
    var stack_z: [4096]u8 = undefined;
    if (text.len < stack_z.len) {
        @memcpy(stack_z[0..text.len], text);
        stack_z[text.len] = 0;
        const s = api.JSStringCreateWithUTF8CString(@ptrCast(&stack_z)) orelse return api.JSValueMakeNull(ctx);
        defer api.JSStringRelease(s);
        return api.JSValueMakeString(ctx, s);
    }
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

fn makeJsBuffer(ctx: *JSContextRef, bytes: []const u8, use_pool: bool) ?*JSValue {
    const host = if (active) |h| (if (h.ctx == ctx) h else null) else null;
    var arr: ?*JSObject = null;
    var byte_off: usize = 0;
    if (host) |h| {
        if (bytes.len == 0) {
            if (h.buf_zero_ab == null) {
                if (api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, 0, null)) |tmp| {
                    if (api.JSObjectGetTypedArrayBuffer(ctx, tmp, null)) |ab| {
                        api.JSValueProtect(ctx, @ptrCast(ab));
                        h.buf_zero_ab = ab;
                    }
                }
            }
            if (h.buf_zero_ab) |zab| {
                arr = api.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx, .kJSTypedArrayTypeUint8Array, zab, 0, 0, null);
            }
        } else if (use_pool and bytes.len < 4096) {
            if (h.buf_pool_ab == null or h.buf_pool_off + bytes.len > 8192) {
                if (h.buf_pool_ab) |old_ab| {
                    api.JSValueUnprotect(ctx, @ptrCast(old_ab));
                    h.buf_pool_ab = null;
                }
                if (api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, 8192, null)) |tmp| {
                    if (api.JSObjectGetTypedArrayBuffer(ctx, tmp, null)) |ab| {
                        api.JSValueProtect(ctx, @ptrCast(ab));
                        h.buf_pool_ab = ab;
                        h.buf_pool_off = 0;
                    }
                }
            }
            if (h.buf_pool_ab) |pab| {
                byte_off = h.buf_pool_off;
                arr = api.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx, .kJSTypedArrayTypeUint8Array, pab, byte_off, bytes.len, null);
                if (arr != null) {
                    h.buf_pool_off = (byte_off + bytes.len + 7) & ~@as(usize, 7);
                }
            }
        }
    }
    if (arr == null) {
        byte_off = 0;
        arr = api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, bytes.len, null);
    }
    const obj = arr orelse return api.JSValueMakeNull(ctx);
    if (bytes.len > 0) {
        if (api.JSObjectGetTypedArrayBytesPtr(ctx, obj, null)) |ptr| {
            @memcpy(@as([*]u8, @ptrCast(ptr))[byte_off..][0..bytes.len], bytes);
        }
    }
    if (host) |h| {
        if (h.buf_proto) |bp| {
            api.JSObjectSetPrototype(ctx, obj, bp);
        }
    }
    return @ptrCast(obj);
}

fn makeJsPooledEmptyBuffer(ctx: *JSContextRef, len: usize) ?*JSValue {
    const host = if (active) |h| (if (h.ctx == ctx) h else null) else null;
    var arr: ?*JSObject = null;
    if (host) |h| {
        if (len == 0) {
            if (h.buf_zero_ab == null) {
                if (api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, 0, null)) |tmp| {
                    if (api.JSObjectGetTypedArrayBuffer(ctx, tmp, null)) |ab| {
                        api.JSValueProtect(ctx, @ptrCast(ab));
                        h.buf_zero_ab = ab;
                    }
                }
            }
            if (h.buf_zero_ab) |zab| {
                arr = api.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx, .kJSTypedArrayTypeUint8Array, zab, 0, 0, null);
            }
        } else if (len < 4096) {
            if (h.buf_pool_ab == null or h.buf_pool_off + len > 8192) {
                if (h.buf_pool_ab) |old_ab| {
                    api.JSValueUnprotect(ctx, @ptrCast(old_ab));
                    h.buf_pool_ab = null;
                }
                if (api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, 8192, null)) |tmp| {
                    if (api.JSObjectGetTypedArrayBuffer(ctx, tmp, null)) |ab| {
                        api.JSValueProtect(ctx, @ptrCast(ab));
                        h.buf_pool_ab = ab;
                        h.buf_pool_off = 0;
                    }
                }
            }
            if (h.buf_pool_ab) |pab| {
                const off = h.buf_pool_off;
                arr = api.JSObjectMakeTypedArrayWithArrayBufferAndOffset(ctx, .kJSTypedArrayTypeUint8Array, pab, off, len, null);
                if (arr != null) {
                    h.buf_pool_off = (off + len + 7) & ~@as(usize, 7);
                }
            }
        }
    }
    if (arr == null) {
        arr = api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, len, null);
    }
    const obj = arr orelse return api.JSValueMakeNull(ctx);
    if (host) |h| {
        if (h.buf_proto) |bp| {
            api.JSObjectSetPrototype(ctx, obj, bp);
        }
    }
    return @ptrCast(obj);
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

fn errnoName(e: std.posix.E) []const u8 {
    return switch (e) {
        .PERM => "EPERM",
        .NOENT => "ENOENT",
        .SRCH => "ESRCH",
        .INTR => "EINTR",
        .IO => "EIO",
        .BADF => "EBADF",
        .AGAIN => "EAGAIN",
        .NOMEM => "ENOMEM",
        .ACCES => "EACCES",
        .BUSY => "EBUSY",
        .EXIST => "EEXIST",
        .NOTDIR => "ENOTDIR",
        .ISDIR => "EISDIR",
        .INVAL => "EINVAL",
        .MFILE => "EMFILE",
        .NFILE => "ENFILE",
        .NOSPC => "ENOSPC",
        .ROFS => "EROFS",
        .PIPE => "EPIPE",
        .NAMETOOLONG => "ENAMETOOLONG",
        .NOTEMPTY => "ENOTEMPTY",
        .LOOP => "ELOOP",
        .OPNOTSUPP => "EOPNOTSUPP",
        else => "EIO",
    };
}

fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        const nonblock_bit: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(fd, c.F.SETFL, flags | nonblock_bit);
    }
    if (fd > 2) _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    // Disable Nagle's algorithm on TCP sockets (ignored on pipes / non-TCP FDs).
    var one: c_int = 1;
    _ = c.setsockopt(fd, 6, 1, &one, @sizeOf(c_int));
}

/// Writes what a non-blocking `fd` has room for. Null when it is broken.
fn writeSome(fd: c_int, data: []const u8) ?usize {
    var off: usize = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) switch (std.posix.errno(n)) {
            .INTR => continue,
            .AGAIN => break,
            else => return null,
        };
        if (n == 0) return null;
        off += @intCast(n);
    }
    return off;
}

fn writeAllFd(fd: c_int, data: []const u8) bool {
    var off: usize = 0;
    var deadline_ms: i64 = 0;
    while (off < data.len) {
        const n = c.write(fd, data.ptr + off, data.len - off);
        if (n < 0) {
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) {
                const now = nowMs();
                if (deadline_ms == 0) deadline_ms = now + 10_000;
                const remaining = deadline_ms - now;
                if (remaining <= 0) return false;
                var pfd = c.pollfd{ .fd = fd, .events = c.POLL.OUT, .revents = 0 };
                const prc = c.poll(@ptrCast(&pfd), 1, @intCast(@min(remaining, 2000)));
                if (prc <= 0 or (pfd.revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL)) != 0) return false;
                continue;
            }
            return false;
        }
        if (n == 0) return false;
        off += @intCast(n);
    }
    return true;
}

// ---------------------------------------------------------------------------
// Concurrent HTTP/1.1 Server
// ---------------------------------------------------------------------------

const MAX_HTTP_SERVERS = 16;
const MAX_HTTP_CONNS = 512;
const MAX_PIPE_FDS = 128;
const MAX_HEADER_BYTES = 64 * 1024;
const MAX_BODY_BYTES = 32 * 1024 * 1024;
const HTTP_READ_IDLE_TIMEOUT_MS: i64 = 30_000;
/// How long a peer may take nothing of a response before it is given up.
const HTTP_WRITE_IDLE_TIMEOUT_MS: i64 = 30_000;
const HTTP_BACKLOG = 512;

const HttpConnState = enum {
    free,
    reading,
    waiting_js,
    streaming,
    /// The response is complete, but the peer has yet to take all of it.
    flushing,
};

const HttpServer = struct {
    fd: c_int = -1,
    port: u16 = 0,
    is_unix: bool = false,
    unix_path: ?[]u8 = null,
    handler: ?*JSObject = null,
    handler_raw: ?*JSObject = null,
    /// Set for https.
    tls: ?*tls_serve.Options = null,
};

const HttpConn = struct {
    state: HttpConnState = .free,
    fd: c_int = -1,
    server_idx: usize = 0,
    req_id: u64 = 0,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    header_end: ?usize = null,
    content_length: usize = 0,
    /// Set while a `Transfer-Encoding: chunked` body arrives. Chunks are joined
    /// in place, so once the last one is in the request looks like any other.
    chunks: ?ChunkedBody = null,
    last_activity_ms: i64 = 0,
    is_head: bool = false,
    keep_alive: bool = false,
    /// Whether `read_buf` holds bytes of the next request that nobody looked at.
    has_next: bool = false,
    remote_ip_buf: [64]u8 = @splat(0),
    remote_ip_len: usize = 0,
    remote_port: u16 = 0,
    /// Response bytes the socket had no room for, sent as the peer reads.
    out: std.ArrayListUnmanaged(u8) = .empty,
    out_sent: usize = 0,
    /// A file whose contents follow `out`.
    out_file: c_int = -1,
    /// How much of the file the head of the response promised and is still to come.
    out_file_left: u64 = 0,
    last_sent_ms: i64 = 0,
    /// Between the socket and everything above, for https.
    tls: ?tls_serve.Connection = null,

    fn hasUnsent(self: *const HttpConn) bool {
        return self.out_sent < self.out.items.len or self.out_file >= 0 or self.unsentCipher() > 0;
    }

    fn unsentCipher(self: *const HttpConn) usize {
        return if (self.tls) |*secure| secure.unsent() else 0;
    }

    /// Writes what there is room for. Null when the connection is broken.
    fn write(self: *HttpConn, bytes: []const u8) ?usize {
        return if (self.tls) |*secure| secure.write(self.fd, bytes) else writeSome(self.fd, bytes);
    }

    fn read(self: *HttpConn, buf: []u8) tls_serve.Connection.Read {
        if (self.tls) |*secure| return secure.read(self.fd, buf);
        while (true) {
            const n = c.read(self.fd, buf.ptr, buf.len);
            if (n > 0) return .{ .bytes = @intCast(n) };
            if (n == 0) return .end;
            switch (std.posix.errno(n)) {
                .INTR => continue,
                .AGAIN => return .again,
                else => return .failed,
            }
        }
    }

    fn close(self: *HttpConn) void {
        if (self.tls) |*secure| secure.deinit(self.fd);
        self.tls = null;
        if (self.fd >= 0) _ = c.close(self.fd);
        self.fd = -1;
    }

    /// Sends `bytes` after everything sent before, without waiting for a slow
    /// peer. False when the connection is gone.
    fn send(self: *HttpConn, allocator: std.mem.Allocator, bytes: []const u8) bool {
        var rest = bytes;
        if (!self.hasUnsent()) {
            self.last_sent_ms = nowMs();
            rest = bytes[self.write(bytes) orelse return false ..];
        }
        if (rest.len == 0) return true;
        self.out.appendSlice(allocator, rest) catch return false;
        return true;
    }

    /// Sends what the socket has room for now. False when the connection is gone.
    fn flush(self: *HttpConn, allocator: std.mem.Allocator) bool {
        // One fast reader of a large file must not keep the others waiting.
        var turns: usize = 16;
        while (turns > 0) : (turns -= 1) {
            const unsent = self.out.items[self.out_sent..];
            const waiting = self.unsentCipher();
            const sent = self.write(unsent) orelse return false;
            if (sent > 0 or self.unsentCipher() < waiting) self.last_sent_ms = nowMs();
            self.out_sent += sent;
            if (sent < unsent.len or self.unsentCipher() > 0) return true;
            self.out.clearRetainingCapacity();
            self.out_sent = 0;
            if (self.out_file < 0) break;
            self.out.ensureTotalCapacity(allocator, 64 * 1024) catch return false;
            const space = self.out.allocatedSlice();
            const n = c.read(self.out_file, space.ptr, @min(space.len, self.out_file_left));
            if (n < 0) {
                if (std.posix.errno(n) == .INTR) continue;
                return false;
            }
            // The file got shorter: only a closed connection can say so now.
            if (n == 0 and self.out_file_left > 0) return false;
            self.out.items.len = @intCast(n);
            self.out_file_left -= @intCast(n);
            if (self.out_file_left == 0) {
                _ = c.close(self.out_file);
                self.out_file = -1;
            }
        }
        if (!self.hasUnsent() and self.out.capacity > 64 * 1024) self.out.clearAndFree(allocator);
        return true;
    }

    fn unsentValue(self: *const HttpConn, cx: *JSContextRef) ?*JSValue {
        return api.JSValueMakeNumber(cx, @floatFromInt(self.out.items.len - self.out_sent + self.unsentCipher()));
    }

    /// Closes the connection once the peer has everything.
    fn finish(self: *HttpConn, allocator: std.mem.Allocator) void {
        if (self.hasUnsent()) self.state = .flushing else self.reset(allocator);
    }

    /// `given` is what the handler has to say about the connection.
    fn appendConnectionHeader(self: *HttpConn, allocator: std.mem.Allocator, head: *std.ArrayListUnmanaged(u8), given: ?[]const u8) std.mem.Allocator.Error!void {
        if (given) |value| if (containsIgnoreCase(value, "close")) {
            self.keep_alive = false;
        };
        const value = if (given != null and (self.keep_alive or !containsIgnoreCase(given.?, "keep-alive")))
            given.?
        else if (self.keep_alive)
            return
        else
            "close";
        try head.appendSlice(allocator, "Connection: ");
        try head.appendSlice(allocator, value);
        try head.appendSlice(allocator, "\r\n");
    }

    /// The response is complete: waits for another request if the client may send one.
    fn answered(self: *HttpConn, host: *Host) void {
        if (!self.keep_alive) return self.finish(host.allocator);
        const next_id = host.next_req_id;
        host.next_req_id += 1;
        self.reuseForNextRequest(next_id);
    }

    /// Sends the last bytes there are and closes the connection.
    fn end(self: *HttpConn, allocator: std.mem.Allocator, last: []const u8) void {
        if (self.send(allocator, last)) self.finish(allocator) else self.reset(allocator);
    }

    fn reset(self: *HttpConn, allocator: std.mem.Allocator) void {
        self.close();
        self.read_buf.clearRetainingCapacity();
        if (self.read_buf.capacity > 64 * 1024) {
            self.read_buf.deinit(allocator);
            self.read_buf = .empty;
        }
        self.out.clearRetainingCapacity();
        if (self.out.capacity > 64 * 1024) self.out.clearAndFree(allocator);
        self.out_sent = 0;
        if (self.out_file >= 0) {
            _ = c.close(self.out_file);
            self.out_file = -1;
        }
        self.state = .free;
        self.req_id = 0;
        self.header_end = null;
        self.content_length = 0;
        self.chunks = null;
        self.last_activity_ms = 0;
        self.is_head = false;
        self.keep_alive = false;
        self.has_next = false;
    }

    /// Reuse an open TCP socket for the next HTTP/1.1 keep-alive request.
    fn reuseForNextRequest(self: *HttpConn, next_req_id: u64) void {
        const consumed = (self.header_end orelse 0) + self.content_length;
        if (consumed < self.read_buf.items.len) {
            const rem = self.read_buf.items.len - consumed;
            std.mem.copyForwards(u8, self.read_buf.items[0..rem], self.read_buf.items[consumed..]);
            self.read_buf.items.len = rem;
        } else {
            self.read_buf.clearRetainingCapacity();
        }
        self.state = .reading;
        self.req_id = next_req_id;
        self.header_end = null;
        self.content_length = 0;
        self.chunks = null;
        self.is_head = false;
        self.keep_alive = false;
        self.has_next = self.read_buf.items.len > 0;
        self.last_activity_ms = nowMs();
    }

    fn deinit(self: *HttpConn, allocator: std.mem.Allocator) void {
        self.close();
        if (self.out_file >= 0) {
            _ = c.close(self.out_file);
            self.out_file = -1;
        }
        self.out.deinit(allocator);
        self.read_buf.deinit(allocator);
        self.state = .free;
    }
};

/// Joins the chunks of a request body inside the buffer they were read into.
const ChunkedBody = struct {
    /// Where the joined body ends so far.
    out: usize,
    /// Where the next unread chunk starts.
    in: usize,

    const Progress = enum { incomplete, complete };

    fn init(header_end: usize) ChunkedBody {
        return .{ .out = header_end, .in = header_end };
    }

    fn advance(self: *ChunkedBody, buf: *std.ArrayListUnmanaged(u8)) error{InvalidChunk}!Progress {
        while (true) {
            const items = buf.items;
            const line_end = std.mem.indexOfPos(u8, items, self.in, "\r\n") orelse {
                // A size and its extensions are short. Anything longer is not a chunk.
                return if (items.len - self.in > 1024) error.InvalidChunk else .incomplete;
            };
            const line = items[self.in..line_end];
            const digits = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, ';') orelse line.len], " \t");
            if (digits.len == 0) return error.InvalidChunk;
            for (digits) |digit| if (!std.ascii.isHex(digit)) return error.InvalidChunk;
            const size = std.fmt.parseInt(u32, digits, 16) catch return error.InvalidChunk;
            const start = line_end + 2;
            if (size == 0) {
                // Trailers, if any, end with an empty line.
                var pos = start;
                while (true) {
                    const end = std.mem.indexOfPos(u8, items, pos, "\r\n") orelse
                        return if (items.len - pos > MAX_HEADER_BYTES) error.InvalidChunk else .incomplete;
                    const empty = end == pos;
                    pos = end + 2;
                    if (empty) break;
                }
                // What follows belongs to the next request.
                std.mem.copyForwards(u8, items[self.out..], items[pos..]);
                buf.items.len = self.out + (items.len - pos);
                return .complete;
            }
            const end = start + size;
            if (items.len < end + 2) return .incomplete;
            if (!std.mem.eql(u8, items[end .. end + 2], "\r\n")) return error.InvalidChunk;
            std.mem.copyForwards(u8, items[self.out..], items[start..end]);
            self.out += size;
            self.in = end + 2;
        }
    }
};

test "chunked bodies are joined in place however they arrive" {
    const request = "HEAD5\r\nhello\r\n6;note=1\r\n world\r\n0\r\nTrailer: x\r\n\r\nNEXT";
    for (1..request.len) |step| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, request[0..4]);
        var body = ChunkedBody.init(4);
        var sent: usize = 4;
        var done = false;
        while (!done) {
            const next = @min(request.len, sent + step);
            try std.testing.expect(next > sent);
            try buf.appendSlice(std.testing.allocator, request[sent..next]);
            sent = next;
            done = try body.advance(&buf) == .complete;
        }
        try std.testing.expectEqualStrings("HEADhello world", buf.items[0..body.out]);
        try std.testing.expectEqualStrings("NEXT"[0 .. buf.items.len - body.out], buf.items[body.out..]);
    }
}

test "chunked bodies with a bad size or ending are refused" {
    for ([_][]const u8{ "zz\r\nhi\r\n", "\r\nhi", "2\r\nhiXX", "-1\r\nhi\r\n", "fffffffff\r\n" }) |text| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, text);
        var body = ChunkedBody.init(0);
        try std.testing.expectError(error.InvalidChunk, body.advance(&buf));
    }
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

fn statusReason(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        204 => "No Content",
        206 => "Partial Content",
        301 => "Moved Permanently",
        302 => "Found",
        304 => "Not Modified",
        307 => "Temporary Redirect",
        308 => "Permanent Redirect",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        408 => "Request Timeout",
        409 => "Conflict",
        413 => "Payload Too Large",
        422 => "Unprocessable Entity",
        429 => "Too Many Requests",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        504 => "Gateway Timeout",
        else => "OK",
    };
}

// ---------------------------------------------------------------------------
// Background Native Zig HTTP/TLS 1.3 Fetch Pool (lock-free atomic slots)
// ---------------------------------------------------------------------------

/// How many requests run at once. More wait their turn, as in Bun.
const MAX_FETCH_SLOTS = 256;
/// A response is read no further than this ahead of whoever is reading it.
const FETCH_LIVE_LIMIT = 4 * 1024 * 1024;
const FETCH_DISK_THRESHOLD = 256 * 1024;

const FetchSlot = struct {
    // 0 = free, 1 = running, 2 = done
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    id: u64 = 0,
    // Request inputs (owned by worker, freed after request completes)
    req_method: []u8 = &.{},
    req_url: []u8 = &.{},
    req_headers_json: []u8 = &.{},
    req_body: ?[]u8 = null,
    unix_path: ?[]u8 = null,
    stream_to_file: bool = false,
    follow_redirects: bool = true,
    decompress: bool = true,
    // Response outputs (written by worker before state=2, read & freed by main thread)
    status: u16 = 0,
    final_url: []u8 = &.{},
    resp_headers_json: []u8 = &.{},
    resp_body: ?[]u8 = null,
    resp_file_path: ?[]u8 = null,
    err_msg: ?[]u8 = null,
    // A body of unknown length is handed over as it arrives. The worker sets
    // `head_ready` once the response fields above are final, and fills `live`.
    // `lock` guards `live`, `fd` and `cancelled`.
    head_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    head_taken: bool = false,
    lock: c.pthread_mutex_t = .{},
    room: c.pthread_cond_t = .{},
    live: std.ArrayListUnmanaged(u8) = .empty,
    /// The open connection, so that cancelling can end a read in progress.
    fd: c_int = -1,
    cancelled: bool = false,

    fn setConnection(self: *FetchSlot, fd: c_int) error{Cancelled}!void {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        self.fd = fd;
        if (self.cancelled) return error.Cancelled;
    }

    /// Runs before the connection closes, so a later owner of the same number is never shut down.
    fn clearConnection(self: *FetchSlot) void {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        self.fd = -1;
    }

    fn cancel(self: *FetchSlot) void {
        _ = c.pthread_mutex_lock(&self.lock);
        defer _ = c.pthread_mutex_unlock(&self.lock);
        self.cancelled = true;
        if (self.fd >= 0) _ = c.shutdown(self.fd, c.SHUT.RDWR);
        _ = c.pthread_cond_signal(&self.room);
    }

    fn pushLive(self: *FetchSlot, allocator: std.mem.Allocator, bytes: []const u8) !void {
        var should_wake = false;
        {
            _ = c.pthread_mutex_lock(&self.lock);
            defer _ = c.pthread_mutex_unlock(&self.lock);
            while (self.live.items.len >= FETCH_LIVE_LIMIT and !self.cancelled) _ = c.pthread_cond_wait(&self.room, &self.lock);
            if (self.cancelled) return error.Cancelled;
            should_wake = self.live.items.len == 0;
            try self.live.appendSlice(allocator, bytes);
        }
        if (should_wake) wakeEventLoop();
    }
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
        if (slot.unix_path) |u| allocator.free(u);
        slot.req_method = &.{};
        slot.req_url = &.{};
        slot.req_headers_json = &.{};
        slot.req_body = null;
        slot.unix_path = null;
        slot.state.store(2, .release);
        wakeEventLoop();
    }

    runFetchJob(allocator, slot) catch |err| {
        slot.err_msg = std.fmt.allocPrint(allocator, "fetch failed: {s}", .{@errorName(err)}) catch null;
    };
}

const PreparedUnixAddr = struct {
    addr: c.sockaddr.un,
    dir_fd: c_int = -1,
    fn deinit(self: *PreparedUnixAddr) void {
        if (self.dir_fd >= 0) {
            _ = c.close(self.dir_fd);
            self.dir_fd = -1;
        }
    }
};

fn prepareUnixSockaddr(allocator: std.mem.Allocator, unix_path: []const u8, unlink_existing: bool) !PreparedUnixAddr {
    var res = PreparedUnixAddr{
        .addr = c.sockaddr.un{ .path = std.mem.zeroes(@FieldType(c.sockaddr.un, "path")) },
    };
    if (unix_path.len == 0) return error.UnixSocketPathTooLong;
    if (unix_path.len < res.addr.path.len) {
        @memcpy(res.addr.path[0..unix_path.len], unix_path);
        res.addr.path[unix_path.len] = 0;
        if (unlink_existing and unix_path[0] != 0) {
            if (allocator.dupeSentinel(u8, unix_path, 0)) |up_z| {
                _ = c.unlink(up_z.ptr);
                allocator.free(up_z);
            } else |_| {}
        }
        return res;
    }
    if (comptime builtin.os.tag == .linux) {
        if (unix_path[0] != 0) {
            const dir_name = std.fs.path.dirname(unix_path) orelse return error.UnixSocketPathTooLong;
            const base_name = std.fs.path.basename(unix_path);
            if (base_name.len == 0 or base_name.len >= 64) return error.UnixSocketPathTooLong;
            const dir_z = try allocator.dupeSentinel(u8, dir_name, 0);
            defer allocator.free(dir_z);
            const o_flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
            const dir_fd = c.open(dir_z.ptr, o_flags, @as(c.mode_t, 0));
            if (dir_fd < 0) return error.UnixSocketPathTooLong;
            errdefer _ = c.close(dir_fd);
            if (unlink_existing) {
                if (allocator.dupeSentinel(u8, base_name, 0)) |base_z| {
                    _ = c.unlinkat(dir_fd, base_z.ptr, 0);
                    allocator.free(base_z);
                } else |_| {}
            }
            const fd_path = std.fmt.bufPrint(&res.addr.path, "/proc/self/fd/{d}/{s}", .{ dir_fd, base_name }) catch return error.UnixSocketPathTooLong;
            if (fd_path.len >= res.addr.path.len) return error.UnixSocketPathTooLong;
            res.addr.path[fd_path.len] = 0;
            res.dir_fd = dir_fd;
            return res;
        }
    }
    return error.UnixSocketPathTooLong;
}

fn runUnixFetchJob(allocator: std.mem.Allocator, slot: *FetchSlot, unix_path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fd = socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketCreateFailed;
    defer _ = c.close(fd);

    var prep = try prepareUnixSockaddr(arena, unix_path, false);
    defer prep.deinit();

    if (c.connect(fd, @ptrCast(&prep.addr), @sizeOf(c.sockaddr.un)) != 0) {
        return error.ConnectionRefused;
    }
    defer slot.clearConnection();
    try slot.setConnection(fd);

    const uri = try std.Uri.parse(slot.req_url);
    const raw_path = switch (uri.path) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    };
    const req_path = if (raw_path.len > 0) raw_path else "/";
    const req_query: []const u8 = if (uri.query) |q| switch (q) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    } else "";
    const host_hdr: []const u8 = if (uri.host) |h| switch (h) {
        .raw => |s| s,
        .percent_encoded => |s| s,
    } else "localhost";

    var req_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer req_buf.deinit(arena);
    try req_buf.appendSlice(arena, slot.req_method);
    try req_buf.append(arena, ' ');
    try req_buf.appendSlice(arena, req_path);
    if (req_query.len > 0) {
        try req_buf.append(arena, '?');
        try req_buf.appendSlice(arena, req_query);
    }
    try req_buf.appendSlice(arena, " HTTP/1.1\r\n");

    var has_host = false;
    if (slot.req_headers_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, arena, slot.req_headers_json, .{})) |parsed| {
            if (parsed.value == .array) {
                for (parsed.value.array.items) |pair| {
                    if (pair != .array or pair.array.items.len < 2) continue;
                    const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                    const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                    if (std.ascii.eqlIgnoreCase(k, "content-length") or std.ascii.eqlIgnoreCase(k, "connection")) continue;
                    if (std.ascii.eqlIgnoreCase(k, "host")) has_host = true;
                    try req_buf.appendSlice(arena, k);
                    try req_buf.appendSlice(arena, ": ");
                    try req_buf.appendSlice(arena, v);
                    try req_buf.appendSlice(arena, "\r\n");
                }
            }
        } else |_| {}
    }
    if (!has_host) {
        try req_buf.appendSlice(arena, "Host: ");
        try req_buf.appendSlice(arena, host_hdr);
        try req_buf.appendSlice(arena, "\r\n");
    }
    try req_buf.appendSlice(arena, "Connection: close\r\n");
    const payload = slot.req_body orelse &[_]u8{};
    if (payload.len > 0 or std.ascii.eqlIgnoreCase(slot.req_method, "POST") or std.ascii.eqlIgnoreCase(slot.req_method, "PUT") or std.ascii.eqlIgnoreCase(slot.req_method, "PATCH")) {
        var len_buf: [32]u8 = undefined;
        const len_str = std.fmt.bufPrint(&len_buf, "Content-Length: {d}\r\n", .{payload.len}) catch unreachable;
        try req_buf.appendSlice(arena, len_str);
    }
    try req_buf.appendSlice(arena, "\r\n");
    if (payload.len > 0) try req_buf.appendSlice(arena, payload);

    if (!writeAllFd(fd, req_buf.items)) return error.WriteFailed;

    var raw_resp: std.ArrayListUnmanaged(u8) = .empty;
    defer raw_resp.deinit(arena);
    var tmp: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &tmp, tmp.len);
        if (n > 0) {
            try raw_resp.appendSlice(arena, tmp[0..@intCast(n)]);
            if (raw_resp.items.len > 64 * 1024 * 1024) return error.ResponseTooLarge;
        } else if (n == 0) {
            break;
        } else {
            if (std.posix.errno(n) == .INTR) continue;
            return error.ReadFailed;
        }
    }

    const head_end = std.mem.indexOf(u8, raw_resp.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const head = raw_resp.items[0..head_end];
    const body = raw_resp.items[head_end + 4 ..];

    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const status_line = lines.next() orelse return error.InvalidHttpResponse;
    var status_parts = std.mem.splitScalar(u8, status_line, ' ');
    _ = status_parts.next();
    const status_str = status_parts.next() orelse "200";
    slot.status = std.fmt.parseInt(u16, status_str, 10) catch 200;
    slot.final_url = try allocator.dupe(u8, slot.req_url);

    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_json.deinit(allocator);
    try hdr_json.append(allocator, '[');
    var first = true;
    var is_chunked = false;
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const k = std.mem.trim(u8, line[0..colon], " \t");
        const v = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") and containsIgnoreCase(v, "chunked")) {
            is_chunked = true;
        }
        if (!first) try hdr_json.append(allocator, ',');
        first = false;
        try hdr_json.append(allocator, '[');
        try appendJsonString(allocator, &hdr_json, k);
        try hdr_json.append(allocator, ',');
        try appendJsonString(allocator, &hdr_json, v);
        try hdr_json.append(allocator, ']');
    }
    try hdr_json.append(allocator, ']');
    slot.resp_headers_json = try allocator.dupe(u8, hdr_json.items);

    if (is_chunked) {
        var decoded: std.ArrayListUnmanaged(u8) = .empty;
        errdefer decoded.deinit(allocator);
        var p: usize = 0;
        while (p < body.len) {
            const crlf = std.mem.indexOfPos(u8, body, p, "\r\n") orelse break;
            const sz_raw = std.mem.trim(u8, body[p..crlf], " \t");
            const semi = std.mem.indexOfScalar(u8, sz_raw, ';') orelse sz_raw.len;
            const sz = std.fmt.parseInt(usize, sz_raw[0..semi], 16) catch break;
            p = crlf + 2;
            if (sz == 0) break;
            if (p + sz > body.len) {
                try decoded.appendSlice(allocator, body[p..]);
                break;
            }
            try decoded.appendSlice(allocator, body[p .. p + sz]);
            p += sz;
            if (p + 2 <= body.len and body[p] == '\r' and body[p + 1] == '\n') p += 2;
        }
        slot.resp_body = try decoded.toOwnedSlice(allocator);
    } else {
        slot.resp_body = try allocator.dupe(u8, body);
    }
}

fn runFetchJob(allocator: std.mem.Allocator, slot: *FetchSlot) !void {
    if (slot.unix_path) |unix_path| {
        return runUnixFetchJob(allocator, slot, unix_path);
    }
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parse request headers JSON: [[name, value], ...].
    // Route standard headers into `std.http.Client.Request.Headers` so Zig's
    // HTTP client never emits duplicate `User-Agent` / `Accept-Encoding` /
    // `Content-Type` / `Authorization` headers (which Azure/S3 reject with 400).
    var std_headers: std.http.Client.Request.Headers = .{
        .user_agent = .{ .override = "Home/1.0" },
    };
    var keep_alive = true;
    var extra_headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    if (slot.req_headers_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, arena, slot.req_headers_json, .{})) |parsed| {
            if (parsed.value == .array) {
                for (parsed.value.array.items) |pair| {
                    if (pair != .array or pair.array.items.len < 2) continue;
                    const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                    const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                    if (std.ascii.eqlIgnoreCase(k, "content-length")) continue;
                    if (std.ascii.eqlIgnoreCase(k, "connection")) {
                        std_headers.connection = .{ .override = v };
                        if (std.ascii.eqlIgnoreCase(v, "close")) keep_alive = false;
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "host")) {
                        std_headers.host = .{ .override = v };
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "user-agent")) {
                        std_headers.user_agent = .{ .override = v };
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "accept-encoding")) {
                        std_headers.accept_encoding = .{ .override = v };
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "content-type")) {
                        std_headers.content_type = .omit;
                        try extra_headers.append(arena, .{ .name = k, .value = v });
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "authorization")) {
                        std_headers.authorization = .omit;
                        try extra_headers.append(arena, .{ .name = k, .value = v });
                        continue;
                    }
                    try extra_headers.append(arena, .{ .name = k, .value = v });
                }
            }
        } else |_| {}
    }

    const method = std.meta.stringToEnum(std.http.Method, slot.req_method) orelse .GET;
    const uri = try std.Uri.parse(slot.req_url);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    const redirect_behavior: std.http.Client.Request.RedirectBehavior = if (slot.follow_redirects)
        @enumFromInt(@as(u16, 10))
    else
        .unhandled;

    var req = try client.request(method, uri, .{
        .redirect_behavior = redirect_behavior,
        .headers = std_headers,
        .extra_headers = extra_headers.items,
        .keep_alive = keep_alive,
    });
    defer req.deinit();
    // This client makes one request, so there is nothing to save the connection for. To be able to, `deinit` would
    // read whatever is left of the answer, which after a 204 lasts until the server hangs up.
    defer if (req.connection) |conn| {
        conn.closing = true;
    };
    req.accept_encoding[@backingInt(std.http.ContentEncoding.zstd)] = true;
    defer slot.clearConnection();
    if (req.connection) |conn| try slot.setConnection(conn.stream_reader.stream.socket.handle);

    if (method.requestHasBody()) {
        const payload = slot.req_body orelse &[_]u8{};
        req.transfer_encoding = .{ .content_length = payload.len };
        var body_stream = try req.sendBodyUnflushed(&.{});
        if (payload.len > 0) try body_stream.writer.writeAll(payload);
        try body_stream.end();
        if (req.connection) |conn| try conn.flush();
    } else {
        try req.sendBodiless();
    }

    const redirect_buf = try arena.alloc(u8, 16 * 1024);
    var response = try req.receiveHead(redirect_buf);
    // A redirect may have moved the request to another connection.
    if (req.connection) |conn| try slot.setConnection(conn.stream_reader.stream.socket.handle);

    slot.status = @intFromEnum(response.head.status);
    // Reflect the actual post-redirect URI from `req.uri` so `response.url` and `response.redirected` are accurate.
    var final_url_buf: std.Io.Writer.Allocating = .init(allocator);
    defer final_url_buf.deinit();
    req.uri.format(&final_url_buf.writer) catch {};
    slot.final_url = if (final_url_buf.written().len > 0)
        try final_url_buf.toOwnedSlice()
    else
        try allocator.dupe(u8, slot.req_url);

    // Serialize response headers as JSON array [[k, v], ...]
    // Strip stale wire content-encoding / content-length when fetch() auto-decompresses the body.
    const will_decompress = slot.decompress and response.head.content_encoding != .identity and method != .HEAD and slot.status != 204 and slot.status != 304;
    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_json.deinit(allocator);
    try hdr_json.append(allocator, '[');
    var it = response.head.iterateHeaders();
    var first = true;
    var content_length: ?u64 = null;
    while (it.next()) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-length")) {
            content_length = std.fmt.parseInt(u64, std.mem.trim(u8, h.value, " \t"), 10) catch null;
            if (will_decompress) continue;
        } else if (will_decompress and std.ascii.eqlIgnoreCase(h.name, "content-encoding")) {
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

    if (method == .HEAD or slot.status == 204 or slot.status == 304 or (content_length != null and content_length.? == 0)) {
        slot.resp_body = try allocator.dupe(u8, "");
        return;
    }

    var transfer_buf: [64 * 1024]u8 = undefined;
    var decompress_state: std.http.Decompress = undefined;
    const reader = if (slot.decompress) blk: {
        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
            .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        break :blk response.readerDecompressing(&transfer_buf, &decompress_state, decompress_buf);
    } else response.reader(&transfer_buf);

    if (content_length == null and !slot.stream_to_file) {
        // Nobody knows when this ends: an event stream may stay open for days.
        slot.head_ready.store(true, .release);
        wakeEventLoop();
        var part: [256 * 1024]u8 = undefined;
        while (true) {
            var target = [_][]u8{&part};
            const n = reader.readVec(&target) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
            if (n > 0) try slot.pushLive(allocator, part[0..n]);
        }
    }

    const use_temp_file = slot.stream_to_file or (content_length != null and content_length.? > FETCH_DISK_THRESHOLD);
    if (use_temp_file) {
        const tmp_dir = if (c.getenv("TMPDIR")) |p| std.mem.span(p) else "/tmp";
        const trimmed_tmp = std.mem.trimEnd(u8, tmp_dir, "/");
        const tmp_path = try std.fmt.allocPrint(allocator, "{s}/home-fetch-{d}-{d}.tmp", .{
            trimmed_tmp,
            c.getpid(),
            slot.id,
        });
        errdefer allocator.free(tmp_path);
        const tmp_z = try allocator.dupeSentinel(u8, tmp_path, 0);
        defer allocator.free(tmp_z);
        const fd = c.open(tmp_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (fd < 0) return error.TempFileOpenFailed;
        defer _ = c.close(fd);
        var chunk_buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk_buf) catch |err| switch (err) {
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            };
            if (n == 0) break;
            if (!writeAllFd(fd, chunk_buf[0..n])) return error.TempFileWriteFailed;
        }
        slot.resp_file_path = tmp_path;
    } else {
        var body_writer = std.Io.Writer.Allocating.init(allocator);
        defer body_writer.deinit();
        _ = reader.streamRemaining(&body_writer.writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
            else => |e| return e,
        };
        slot.resp_body = try allocator.dupe(u8, body_writer.written());
    }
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

fn appendJsonLatin1String(allocator: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x80...0xff => {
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
// Host instance (per JS context)
// ---------------------------------------------------------------------------

threadlocal var active: ?*Host = null;

const glibc_trim = if (builtin.os.tag == .linux and builtin.link_libc and builtin.abi.isGnu()) struct {
    extern "c" fn malloc_trim(pad: usize) c_int;
    fn trim() void {
        _ = malloc_trim(0);
    }
} else struct {
    fn trim() void {}
};

pub const Host = struct {
    allocator: std.mem.Allocator,
    ctx: *JSContextRef,
    previous: ?*Host = null,
    // HTTP servers (supports concurrent Bun.serve / node:http.createServer listeners)
    servers: [MAX_HTTP_SERVERS]HttpServer = @splat(.{}),
    conns: [MAX_HTTP_CONNS]HttpConn = @splat(.{}),
    next_req_id: u64 = 1,
    // Event-loop tick hook registered by tool_app_host.js
    event_tick_fn: ?*JSObject = null,
    // Cached Buffer.prototype + 8KB slab pool for fast low-RSS native Buffer creation
    buf_proto: ?*JSValue = null,
    buf_pool_ab: ?*JSObject = null,
    buf_pool_off: usize = 0,
    buf_zero_ab: ?*JSObject = null,
    // Kernel-polled async child pipe read FDs (zero busy-wait)
    pipe_fds: [MAX_PIPE_FDS]c_int = @splat(-1),
    // Monotonic opaque handles for async child pipes so closing an already-closed
    // handle can never close a kernel-reused OS FD belonging to another child.
    pipe_handles: std.AutoHashMapUnmanaged(c_int, c_int) = .empty,
    next_pipe_handle: c_int = PIPE_HANDLE_BASE,
    // Quiescent GC bookkeeping (safe to run between turns when no JS frame is active)
    gc_work_ops: u32 = 0,
    gc_requested: bool = false,
    had_explicit_gc: bool = false,
    last_gc_ms: i64 = 0,
    // Set by `home test` once all test suites and afterAll hooks settle so
    // lingering user setIntervals / Bun.serve handles do not hang exit.
    force_quiesce: bool = false,

    pub fn init(allocator: std.mem.Allocator, ctx: *JSContextRef) Host {
        installPosixSignals();
        return .{
            .allocator = allocator,
            .ctx = ctx,
            .last_gc_ms = nowMs(),
        };
    }

    fn registerPipeFd(self: *Host, fd: c_int) void {
        if (fd < 0) return;
        for (&self.pipe_fds) |*slot| {
            if (slot.* == fd) return;
        }
        for (&self.pipe_fds) |*slot| {
            if (slot.* < 0) {
                slot.* = fd;
                return;
            }
        }
    }

    fn unregisterPipeFd(self: *Host, fd: c_int) void {
        if (fd < 0) return;
        for (&self.pipe_fds) |*slot| {
            if (slot.* == fd) slot.* = -1;
        }
    }

    fn allocPipeHandle(self: *Host, os_fd: c_int) c_int {
        if (os_fd < 0) return -1;
        var handle = self.next_pipe_handle;
        self.next_pipe_handle = if (handle >= PIPE_HANDLE_MAX) PIPE_HANDLE_BASE else handle + 1;
        while (self.pipe_handles.contains(handle)) {
            handle = self.next_pipe_handle;
            self.next_pipe_handle = if (handle >= PIPE_HANDLE_MAX) PIPE_HANDLE_BASE else handle + 1;
        }
        self.pipe_handles.put(self.allocator, handle, os_fd) catch return os_fd;
        return handle;
    }

    fn resolvePipeHandle(self: *Host, handle: c_int) c_int {
        if (handle >= PIPE_HANDLE_BASE) {
            return self.pipe_handles.get(handle) orelse -1;
        }
        return handle;
    }

    fn closePipeHandle(self: *Host, handle: c_int) void {
        if (handle >= PIPE_HANDLE_BASE) {
            if (self.pipe_handles.fetchRemove(handle)) |entry| {
                self.unregisterPipeFd(entry.value);
                _ = c.close(entry.value);
            }
            return;
        }
        if (handle >= 0) {
            self.unregisterPipeFd(handle);
            _ = c.close(handle);
        }
    }

    pub fn install(self: *Host, global: *JSGlobalObject, full_app_mode: bool) void {
        self.previous = active;
        active = self;

        // HTTP server
        callback.registerCallback(self.ctx, global, "__home_app_http_serve", httpServeNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_serve_raw", httpServeRawNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_serve_unix", httpServeUnixNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_finish", httpFinishNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_finish_raw", httpFinishRawNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_start", httpStreamStartNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_chunk", httpStreamChunkNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_end", httpStreamEndNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_open", httpStreamOpenNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_detach", httpDetachNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stop", httpStopNative);
        callback.registerCallback(self.ctx, global, "__home_app_listen_open", tcpListenOpenNative);
        callback.registerCallback(self.ctx, global, "__home_app_listen_close", tcpListenCloseNative);

        // Native non-blocking TLS fetch
        callback.registerCallback(self.ctx, global, "__home_app_fetch_start", fetchStartNative);
        callback.registerCallback(self.ctx, global, "__home_app_fetch_poll", fetchPollNative);
        callback.registerCallback(self.ctx, global, "__home_app_fetch_cancel", fetchCancelNative);

        // Async process spawn, pipes, detached spawn, POSIX signals
        callback.registerCallback(self.ctx, global, "__home_app_spawn_async", spawnAsyncNative);
        callback.registerCallback(self.ctx, global, "__home_app_spawn_detached", spawnDetachedNative);
        callback.registerCallback(self.ctx, global, "__home_app_waitpid", waitpidNative);
        callback.registerCallback(self.ctx, global, "__home_app_kill", killNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_read_into", fdReadIntoNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_write_from", fdWriteFromNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_close", fdCloseNative);
        callback.registerCallback(self.ctx, global, "__home_app_register_pipe_fd", registerPipeFdNative);
        callback.registerCallback(self.ctx, global, "__home_app_unregister_pipe_fd", unregisterPipeFdNative);
        callback.registerCallback(self.ctx, global, "__home_app_take_signals", takeSignalsNative);
        callback.registerCallback(self.ctx, global, "__home_app_set_signal_mask", setSignalMaskNative);
        callback.registerCallback(self.ctx, global, "__home_app_tz_local_name", tzLocalNameNative);
        callback.registerCallback(self.ctx, global, "__home_app_tz_parts", tzPartsNative);
        callback.registerCallback(self.ctx, global, "__home_app_iconv_decode", iconvDecodeNative);

        // Zero-copy filesystem & OS primitives
        callback.registerCallback(self.ctx, global, "__home_app_dns_start", dnsStartNative);
        callback.registerCallback(self.ctx, global, "__home_app_dns_take", dnsTakeNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_read_into", fsReadIntoNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_read_text", fsReadTextNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_write_from", fsWriteFromNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_opendir_check", fsOpendirCheckNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_statfs", fsStatfsNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_rmdir", fsRmdirNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_truncate", fsTruncateNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_symlink", fsSymlinkNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_readlink", fsReadlinkNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_link", fsLinkNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_utimes", fsUtimesNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_open", fsFdOpenNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_pread", fsFdPreadNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_pwrite", fsFdPwriteNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_fstat", fsFdFstatNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_fsync", fsFdFsyncNative);
        callback.registerCallback(self.ctx, global, "__home_app_fs_fd_ftruncate", fsFdFtruncateNative);
        callback.registerCallback(self.ctx, global, "__home_app_os_loadavg", osLoadavgNative);
        callback.registerCallback(self.ctx, global, "__home_app_os_sysinfo", osSysinfoNative);
        callback.registerCallback(self.ctx, global, "__home_app_os_network_interfaces", osNetworkInterfacesNative);
        callback.registerCallback(self.ctx, global, "__home_app_process_ppid", processPpidNative);
        callback.registerCallback(self.ctx, global, "__home_app_process_exec_path", processExecPathNative);
        callback.registerCallback(self.ctx, global, "__home_app_process_execve", processExecveNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_index_of", bufIndexOfNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_to_string", bufToStringNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_from_string", bufFromStringNative);
        callback.registerCallback(self.ctx, global, "__home_app_set_buf_proto", setBufProtoNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_alloc_pooled", bufAllocPooledNative);
        callback.registerCallback(self.ctx, global, "__home_app_gc", gcRequestNative);
        callback.registerCallback(self.ctx, global, "__home_app_set_event_tick", setEventTickNative);
        callback.registerCallback(self.ctx, global, "__home_app_quiesce_test_loop", quiesceTestLoopNative);
        callback.registerCallback(self.ctx, global, "__home_app_minify_js", minifyJsNative);

        // Flag controlling whether Bun.file / Bun.spawn keep home-tool's
        // strict bounded contract or unlock full app-runtime mode.
        setObjProp(self.ctx, @ptrCast(global), "__home_app_full_mode", api.JSValueMakeBoolean(self.ctx, full_app_mode));

        const res = evaluate.evaluateUtf8Detailed(
            self.allocator,
            self.ctx,
            @import("minified_js").tool_app_host,
            null,
            1,
        ) catch return;
        defer res.deinit(self.allocator);
        if (res.exception != null) {
            std.debug.print("home-app-host init error: {s}\n", .{res.exception_message orelse "unknown"});
        }

        const minify_hook =
            \\(function(){
            \\  const nativeMinify = globalThis.__home_app_minify_js;
            \\  delete globalThis.__home_app_minify_js;
            \\  if (typeof nativeMinify !== 'function' || !globalThis.Bun) return;
            \\  const builtins = globalThis.__home_tool_builtins || {};
            \\  const fsMod = builtins['node:fs'] || builtins.fs;
            \\  const cryptoMod = builtins['node:crypto'] || builtins.crypto;
            \\  const BufferCtor = globalThis.Buffer;
            \\  function wrapBuild(fn) {
            \\    return async function build(options) {
            \\      const res = await fn.apply(this, arguments);
            \\      if (!res || !res.success || !Array.isArray(res.outputs) || !options || !options.minify) return res;
            \\      const m = options.minify;
            \\      const flags = m === true ? 7
            \\        : (m && typeof m === 'object' ? ((m.whitespace ? 1 : 0) | (m.syntax ? 2 : 0) | (m.identifiers ? 4 : 0)) : 0);
            \\      if (!flags) return res;
            \\      for (let i = 0; i < res.outputs.length; i++) {
            \\        const art = res.outputs[i];
            \\        if (!art || art.kind === 'sourcemap' || art.loader === 'html') continue;
            \\        if (typeof art.type === 'string' && !art.type.startsWith('text/javascript')) continue;
            \\        const raw = await art.text();
            \\        if (typeof raw !== 'string' || raw.length === 0) continue;
            \\        const minified = nativeMinify(raw, flags);
            \\        if (typeof minified !== 'string' || minified.length === 0 || minified === raw) continue;
            \\        const bytes = BufferCtor.from(minified, 'utf8');
            \\        const hash = cryptoMod ? cryptoMod.createHash('sha256').update(minified).digest('hex').slice(0, 8) : art.hash;
            \\        if (options.outdir && fsMod && typeof art.path === 'string' && fsMod.existsSync(art.path)) {
            \\          fsMod.writeFileSync(art.path, minified, 'utf8');
            \\        }
            \\        art.size = bytes.length;
            \\        art.hash = hash;
            \\        art.text = async function() { return minified; };
            \\        art.arrayBuffer = async function() { return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength); };
            \\        art.bytes = async function() { return new Uint8Array(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)); };
            \\        art.blob = async function() { return typeof globalThis.Blob === 'function' ? new globalThis.Blob([bytes], { type: art.type }) : art; };
            \\        art.stream = function() {
            \\          return new globalThis.ReadableStream({
            \\            start(controller) {
            \\              controller.enqueue(new Uint8Array(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)));
            \\              controller.close();
            \\            },
            \\          });
            \\        };
            \\      }
            \\      return res;
            \\    };
            \\  }
            \\  let current = globalThis.Bun.build;
            \\  Object.defineProperty(globalThis.Bun, 'build', {
            \\    configurable: true,
            \\    enumerable: true,
            \\    get() { return current; },
            \\    set(v) {
            \\      if (typeof v === 'function' && v.name === 'bunBuild') {
            \\        const wrapped = wrapBuild(v);
            \\        Object.defineProperty(globalThis.Bun, 'build', {
            \\          value: wrapped,
            \\          writable: true,
            \\          enumerable: true,
            \\          configurable: true,
            \\        });
            \\        current = wrapped;
            \\      } else {
            \\        current = v;
            \\      }
            \\    },
            \\  });
            \\})();
        ;
        const mres = evaluate.evaluateUtf8Detailed(self.allocator, self.ctx, minify_hook, null, 1) catch return;
        defer mres.deinit(self.allocator);
    }

    pub fn deinit(self: *Host) void {
        tool_sockets.resetHostPoll();
        self.stopServer();
        var pipe_it = self.pipe_handles.valueIterator();
        while (pipe_it.next()) |fd_ptr| {
            if (fd_ptr.* >= 0) {
                self.unregisterPipeFd(fd_ptr.*);
                _ = c.close(fd_ptr.*);
            }
        }
        self.pipe_handles.deinit(self.allocator);
        for (&self.conns) |*conn| conn.deinit(self.allocator);
        if (self.event_tick_fn) |fn_obj| {
            api.JSValueUnprotect(self.ctx, @ptrCast(fn_obj));
            self.event_tick_fn = null;
        }
        if (self.buf_proto) |bp| {
            api.JSValueUnprotect(self.ctx, bp);
            self.buf_proto = null;
        }
        if (self.buf_pool_ab) |pab| {
            api.JSValueUnprotect(self.ctx, @ptrCast(pab));
            self.buf_pool_ab = null;
        }
        if (self.buf_zero_ab) |zab| {
            api.JSValueUnprotect(self.ctx, @ptrCast(zab));
            self.buf_zero_ab = null;
        }
        if (active == self) active = self.previous;
    }

    fn stopServerSlot(self: *Host, idx: usize) void {
        const srv = &self.servers[idx];
        if (srv.fd >= 0) {
            _ = c.close(srv.fd);
            srv.fd = -1;
            srv.port = 0;
        }
        if (srv.unix_path) |up| {
            if (self.allocator.dupeSentinel(u8, up, 0)) |up_z| {
                _ = c.unlink(up_z.ptr);
                self.allocator.free(up_z);
            } else |_| {}
            self.allocator.free(up);
            srv.unix_path = null;
        }
        srv.is_unix = false;
        if (srv.handler) |h| {
            api.JSValueUnprotect(self.ctx, @ptrCast(h));
            srv.handler = null;
        }
        if (srv.handler_raw) |h| {
            api.JSValueUnprotect(self.ctx, @ptrCast(h));
            srv.handler_raw = null;
        }
        if (srv.tls) |secure| secure.unref();
        srv.tls = null;
        for (&self.conns) |*conn| {
            if (conn.state == .free or conn.state == .flushing or conn.server_idx != idx) continue;
            if (conn.state == .reading and conn.hasUnsent()) conn.state = .flushing else conn.reset(self.allocator);
        }
    }

    pub fn stopServerPort(self: *Host, port: u16) void {
        for (self.servers, 0..) |srv, idx| {
            if (srv.fd >= 0 and srv.port == port) {
                self.stopServerSlot(idx);
                return;
            }
        }
    }

    pub fn stopServer(self: *Host) void {
        for (0..self.servers.len) |idx| {
            if (self.servers[idx].fd >= 0 or self.servers[idx].handler != null or self.servers[idx].handler_raw != null) {
                self.stopServerSlot(idx);
            }
        }
        for (&self.conns) |*conn| conn.reset(self.allocator);
    }

    pub fn hasActiveServer(self: *const Host) bool {
        for (self.servers) |srv| {
            if (srv.fd >= 0) return true;
        }
        for (&self.conns) |*conn| {
            if (conn.state != .free) return true;
        }
        return false;
    }

    fn hasActiveFetches() bool {
        for (&g_fetch_slots) |*slot| {
            // Once its head is delivered a live body matters only while JavaScript
            // waits for more of it, which the event tick reports.
            if (slot.state.load(.acquire) != 0 and !slot.head_taken) return true;
        }
        return false;
    }

    /// Without a free place, a new client matters more than the connection that waited longest for another request.
    fn makeRoom(self: *Host) void {
        var idlest: ?*HttpConn = null;
        for (&self.conns) |*conn| {
            if (conn.state == .free) return;
            if (conn.state != .reading or conn.read_buf.items.len > 0 or conn.hasUnsent()) continue;
            if (idlest == null or conn.last_activity_ms < idlest.?.last_activity_ms) idlest = conn;
        }
        if (idlest) |conn| conn.reset(self.allocator);
    }

    fn acceptConnections(self: *Host) bool {
        var accepted_any = false;
        for (self.servers, 0..) |srv, srv_idx| {
            if (srv.fd < 0) continue;
            while (true) {
                var addr: c.sockaddr.in = undefined;
                var addr_len: c.socklen_t = @sizeOf(c.sockaddr.in);
                const fd = if (srv.is_unix)
                    c.accept(srv.fd, null, null)
                else
                    c.accept(srv.fd, @ptrCast(&addr), &addr_len);
                if (fd < 0) break;
                setNonBlocking(fd);
                if (!srv.is_unix) {
                    const nodelay_one: c_int = 1;
                    _ = c.setsockopt(fd, 6, 1, &nodelay_one, @sizeOf(c_int)); // IPPROTO_TCP, TCP_NODELAY
                }
                self.makeRoom();
                var placed = false;
                for (&self.conns) |*conn| {
                    if (conn.state == .free) {
                        conn.tls = if (srv.tls) |secure| tls_serve.Connection.init(secure) catch break else null;
                        conn.state = .reading;
                        conn.fd = fd;
                        conn.server_idx = srv_idx;
                        conn.req_id = self.next_req_id;
                        self.next_req_id += 1;
                        conn.read_buf.clearRetainingCapacity();
                        conn.header_end = null;
                        conn.content_length = 0;
                        conn.chunks = null;
                        if (srv.is_unix) {
                            conn.remote_ip_len = 0;
                            conn.remote_port = 0;
                        } else {
                            const ip_bytes: [4]u8 = @bitCast(addr.addr);
                            const formatted_ip = std.fmt.bufPrint(&conn.remote_ip_buf, "{d}.{d}.{d}.{d}", .{ ip_bytes[0], ip_bytes[1], ip_bytes[2], ip_bytes[3] }) catch "";
                            conn.remote_ip_len = formatted_ip.len;
                            conn.remote_port = std.mem.bigToNative(u16, addr.port);
                        }
                        conn.last_activity_ms = nowMs();
                        conn.last_sent_ms = conn.last_activity_ms;
                        conn.is_head = false;
                        placed = true;
                        accepted_any = true;
                        break;
                    }
                }
                if (!placed) {
                    if (srv.tls == null) _ = writeAllFd(fd, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                    _ = c.close(fd);
                }
            }
        }
        return accepted_any;
    }

    fn readConnections(self: *Host, uncaught_handler: *JSValue) !bool {
        var any_reading = false;
        for (&self.conns) |*conn| {
            if (conn.state == .reading and conn.fd >= 0) {
                any_reading = true;
                break;
            }
        }
        if (!any_reading) return false;
        var progressed = false;
        const now = nowMs();
        var tmp: [16 * 1024]u8 = undefined;
        for (&self.conns) |*conn| {
            // The next request waits until the last response is out.
            if (conn.state != .reading or conn.fd < 0 or conn.hasUnsent()) continue;
            if (conn.has_next) {
                conn.has_next = false;
                if (try self.takeRequest(conn, uncaught_handler)) {
                    progressed = true;
                    continue;
                }
            }
            var got_bytes = false;
            while (true) {
                const got = conn.read(&tmp);
                if (conn.unsentCipher() > 0) conn.last_sent_ms = now;
                if (got == .bytes) {
                    got_bytes = true;
                    conn.last_activity_ms = now;
                    const count = got.bytes;
                    if (conn.read_buf.items.len + count > MAX_BODY_BYTES + MAX_HEADER_BYTES) {
                        conn.end(self.allocator, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        break;
                    }
                    try conn.read_buf.appendSlice(self.allocator, tmp[0..count]);
                    progressed = true;
                    if (try self.takeRequest(conn, uncaught_handler)) break;
                } else if (got == .end) {
                    // Whatever is left is not a whole request, and never will be.
                    conn.reset(self.allocator);
                    break;
                } else {
                    if (got == .failed) conn.reset(self.allocator);
                    break;
                }
            }
            if (!got_bytes and conn.state == .reading and conn.last_activity_ms > 0 and now - conn.last_activity_ms > HTTP_READ_IDLE_TIMEOUT_MS) {
                conn.reset(self.allocator);
            }
        }
        return progressed;
    }

    /// Handles the first request in `read_buf`, or refuses it. False while some of it is still to come.
    fn takeRequest(self: *Host, conn: *HttpConn, uncaught_handler: *JSValue) !bool {
        if (conn.header_end == null) {
            // Some clients end a body with a line break that they do not count.
            const blank = std.mem.indexOfNone(u8, conn.read_buf.items, "\r\n") orelse conn.read_buf.items.len;
            if (blank > 0) conn.read_buf.replaceRangeAssumeCapacity(0, blank, "");
            const end = std.mem.indexOf(u8, conn.read_buf.items, "\r\n\r\n") orelse {
                if (conn.read_buf.items.len <= MAX_HEADER_BYTES) return false;
                conn.end(self.allocator, "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return true;
            };
            const head = RequestHead.parse(conn.read_buf.items[0..end]) catch |err| {
                conn.end(self.allocator, switch (err) {
                    error.InvalidRequest => "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    error.BodyTooLarge => "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                });
                return true;
            };
            conn.header_end = end + 4;
            conn.content_length = head.content_length;
            conn.chunks = if (head.chunked) ChunkedBody.init(end + 4) else null;
            // Only the server of node:http tells an old client.
            conn.keep_alive = head.keep_alive and (!head.old or self.servers[conn.server_idx].handler_raw != null);
        }
        const body_start = conn.header_end.?;
        if (conn.chunks) |*chunks| {
            const progress = chunks.advance(&conn.read_buf) catch {
                conn.end(self.allocator, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return true;
            };
            if (progress == .incomplete) return false;
            conn.content_length = chunks.out - body_start;
            conn.chunks = null;
        }
        if (conn.read_buf.items.len < body_start + conn.content_length) return false;
        try self.dispatchHttpConn(conn, uncaught_handler);
        // Handlers take time, and only so many connections
        // can wait to be accepted before more are refused.
        _ = self.acceptConnections();
        return true;
    }

    /// Sends more of the responses whose peers have made room.
    fn writeConnections(self: *Host) bool {
        var progressed = false;
        for (&self.conns) |*conn| {
            if (conn.fd < 0 or !conn.hasUnsent()) continue;
            const before = conn.last_sent_ms;
            const now = nowMs();
            if (!conn.flush(self.allocator) or now - conn.last_sent_ms > HTTP_WRITE_IDLE_TIMEOUT_MS) {
                conn.reset(self.allocator);
                progressed = true;
                continue;
            }
            if (conn.last_sent_ms != before) progressed = true;
            if (conn.hasUnsent()) continue;
            progressed = true;
            if (conn.state == .flushing) conn.reset(self.allocator);
            if (conn.state == .reading) conn.last_activity_ms = now;
        }
        return progressed;
    }

    fn dispatchHttpConn(self: *Host, conn: *HttpConn, uncaught_handler: *JSValue) !void {
        const hend = conn.header_end orelse {
            conn.reset(self.allocator);
            return;
        };
        const header_block = conn.read_buf.items[0 .. hend - 4];
        const body_end = @min(conn.read_buf.items.len, hend + conn.content_length);
        const body_bytes = conn.read_buf.items[hend..body_end];

        const srv = if (conn.server_idx < self.servers.len) &self.servers[conn.server_idx] else {
            conn.end(self.allocator, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        };

        // Fast raw HTTP dispatch path for node:http.createServer: skips JSON header
        // serialization, full_url allocation, and Web Request/Response wrapper overhead.
        if (srv.handler_raw) |raw_handler| {
            const first_crlf = std.mem.indexOf(u8, header_block, "\r\n");
            const req_line = if (first_crlf) |idx| header_block[0..idx] else header_block;
            const raw_headers = if (first_crlf) |idx| header_block[idx + 2 ..] else "";
            var parts = std.mem.splitScalar(u8, req_line, ' ');
            const method = parts.next() orelse "GET";
            const target = parts.next() orelse "/";

            conn.is_head = std.ascii.eqlIgnoreCase(method, "HEAD");
            conn.state = .waiting_js;

            const arg_method = makeJsString(self.ctx, method);
            if (arg_method) |v| api.JSValueProtect(self.ctx, v);
            defer if (arg_method) |v| api.JSValueUnprotect(self.ctx, v);
            const arg_target = makeJsString(self.ctx, target);
            if (arg_target) |v| api.JSValueProtect(self.ctx, v);
            defer if (arg_target) |v| api.JSValueUnprotect(self.ctx, v);
            const arg_headers = makeJsString(self.ctx, raw_headers);
            if (arg_headers) |v| api.JSValueProtect(self.ctx, v);
            defer if (arg_headers) |v| api.JSValueUnprotect(self.ctx, v);
            const arg_body = if (body_bytes.len > 0) makeJsUint8Array(self.ctx, body_bytes) else api.JSValueMakeNull(self.ctx);
            if (arg_body) |v| api.JSValueProtect(self.ctx, v);
            defer if (arg_body) |v| api.JSValueUnprotect(self.ctx, v);

            const args = [_]?*JSValue{
                api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.req_id)),
                arg_method,
                arg_target,
                arg_headers,
                arg_body,
            };
            var exc: ?*JSValue = null;
            _ = api.JSObjectCallAsFunction(self.ctx, raw_handler, null, args.len, &args, &exc);
            if (exc) |thrown| {
                api.JSValueProtect(self.ctx, thrown);
                defer api.JSValueUnprotect(self.ctx, thrown);
                const msg = evaluate.valueToUtf8(self.allocator, self.ctx, thrown) catch null;
                defer if (msg) |m| self.allocator.free(m);
                std.debug.print("home-app http handler error: {s}\n", .{msg orelse "exception"});
                if (conn.state == .waiting_js and conn.fd >= 0) {
                    conn.end(self.allocator, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
                }
                _ = uncaught_handler;
            }
            return;
        }

        const handler = srv.handler orelse {
            conn.end(self.allocator, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        };

        // Parse request line: METHOD SP target SP HTTP/1.x
        var lines = std.mem.splitSequence(u8, header_block, "\r\n");
        const req_line = lines.next() orelse {
            conn.reset(self.allocator);
            return;
        };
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
            try appendJsonLatin1String(self.allocator, &hdr_json, name);
            try hdr_json.append(self.allocator, ',');
            try appendJsonLatin1String(self.allocator, &hdr_json, val);
            try hdr_json.append(self.allocator, ']');
        }
        try hdr_json.append(self.allocator, ']');

        const scheme = if (conn.tls != null) "https" else "http";
        const full_url = if (std.mem.startsWith(u8, target, "http://") or std.mem.startsWith(u8, target, "https://"))
            try self.allocator.dupe(u8, target)
        else
            try std.fmt.allocPrint(self.allocator, "{s}://{s}{s}", .{ scheme, host_hdr, target });
        defer self.allocator.free(full_url);

        conn.is_head = std.ascii.eqlIgnoreCase(method, "HEAD");
        conn.state = .waiting_js;

        const arg_method = makeJsString(self.ctx, method);
        if (arg_method) |v| api.JSValueProtect(self.ctx, v);
        defer if (arg_method) |v| api.JSValueUnprotect(self.ctx, v);
        const arg_url = makeJsString(self.ctx, full_url);
        if (arg_url) |v| api.JSValueProtect(self.ctx, v);
        defer if (arg_url) |v| api.JSValueUnprotect(self.ctx, v);
        const arg_hdrs = makeJsString(self.ctx, hdr_json.items);
        if (arg_hdrs) |v| api.JSValueProtect(self.ctx, v);
        defer if (arg_hdrs) |v| api.JSValueUnprotect(self.ctx, v);
        const arg_body = if (body_bytes.len > 0) makeJsUint8Array(self.ctx, body_bytes) else api.JSValueMakeNull(self.ctx);
        if (arg_body) |v| api.JSValueProtect(self.ctx, v);
        defer if (arg_body) |v| api.JSValueUnprotect(self.ctx, v);
        const arg_ip = if (conn.remote_ip_len > 0) makeJsString(self.ctx, conn.remote_ip_buf[0..conn.remote_ip_len]) else api.JSValueMakeNull(self.ctx);
        if (arg_ip) |v| api.JSValueProtect(self.ctx, v);
        defer if (arg_ip) |v| api.JSValueUnprotect(self.ctx, v);

        const args = [_]?*JSValue{
            api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.req_id)),
            arg_method,
            arg_url,
            arg_hdrs,
            arg_body,
            arg_ip,
            api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.remote_port)),
        };
        var exc: ?*JSValue = null;
        _ = api.JSObjectCallAsFunction(self.ctx, handler, null, args.len, &args, &exc);
        if (exc) |thrown| {
            api.JSValueProtect(self.ctx, thrown);
            defer api.JSValueUnprotect(self.ctx, thrown);
            const msg = evaluate.valueToUtf8(self.allocator, self.ctx, thrown) catch null;
            defer if (msg) |m| self.allocator.free(m);
            std.debug.print("home-app http handler error: {s}\n", .{msg orelse "exception"});
            // Ensure client gets a 500 if handler threw synchronously
            if (conn.state == .waiting_js and conn.fd >= 0) {
                conn.end(self.allocator, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
            }
            _ = uncaught_handler;
        }
    }

    fn callEventTick(self: *Host, uncaught_handler: *JSValue) !struct { active: bool, worked: bool } {
        const tick_fn = self.event_tick_fn orelse return .{ .active = false, .worked = false };
        var exc: ?*JSValue = null;
        // Bit 2 asks for another call: the engine runs promise jobs as each one
        // returns, so one socket's jobs run before the next socket is read.
        const ret = while (true) {
            const value = api.JSObjectCallAsFunction(self.ctx, tick_fn, null, 0, null, &exc);
            if (exc != null or self.force_quiesce) break value;
            const again = if (value) |v| api.JSValueToNumber(self.ctx, v, null) >= 4 else false;
            if (!again) break value;
        };
        if (exc) |thrown| {
            api.JSValueProtect(self.ctx, thrown);
            defer api.JSValueUnprotect(self.ctx, thrown);
            if (api.JSValueToObject(self.ctx, uncaught_handler, null)) |uh| {
                const uargs = [_]?*JSValue{thrown};
                var uexc: ?*JSValue = null;
                _ = api.JSObjectCallAsFunction(self.ctx, uh, null, 1, &uargs, &uexc);
            }
            return .{ .active = false, .worked = true };
        }
        // Return convention: bit 0 = hasActiveHandles, bit 1 = didWork, bit 2 = call again
        const bits: i32 = if (ret) |r| @intFromFloat(api.JSValueToNumber(self.ctx, r, null)) else 0;
        return .{
            .active = (bits & 1) != 0,
            .worked = (bits & 2) != 0,
        };
    }

    fn emitBeforeExit(self: *Host, uncaught_handler: *JSValue) !void {
        const script =
            \\(function() {
            \\  var p = globalThis.process;
            \\  if (!p || p._exiting || typeof p.emit !== "function") return;
            \\  var code = 0;
            \\  if (p.exitCode !== undefined && p.exitCode !== null) {
            \\    var n = Number(p.exitCode);
            \\    if (Number.isFinite(n)) code = Math.trunc(n);
            \\  }
            \\  p.emit("beforeExit", code);
            \\})()
        ;
        var exc: ?*JSValue = null;
        _ = evaluate.evaluateUtf8(self.allocator, self.ctx, script, "home:process-before-exit", 1, &exc) catch {};
        if (exc) |thrown| {
            api.JSValueProtect(self.ctx, thrown);
            defer api.JSValueUnprotect(self.ctx, thrown);
            if (api.JSValueToObject(self.ctx, uncaught_handler, null)) |uh| {
                const uargs = [_]?*JSValue{thrown};
                var uexc: ?*JSValue = null;
                _ = api.JSObjectCallAsFunction(self.ctx, uh, null, 1, &uargs, &uexc);
            }
        }
    }

    /// Unified event loop for both `home-app` and `home-tool`:
    /// drives timers, microtasks, HTTP server, async pipes, background fetches,
    /// and POSIX signals until no referenced handle remains.
    pub fn runEventLoop(self: *Host, timers: *timers_mod.Loop, uncaught_handler: *JSValue) !?[]u8 {
        var idle_iters: u32 = 0;
        var need_initial_checkpoint = true;
        while (true) {
            if (need_initial_checkpoint) {
                need_initial_checkpoint = false;
                if (try timers.checkpointRejectionsOnly(uncaught_handler)) |diag| return diag;
            }
            if (self.force_quiesce) {
                if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                return null;
            }
            if (try timers.flushNextTicks(uncaught_handler)) |diag| return diag;

            // Check loop liveness BEFORE running timers/immediates (matching libuv
            // uv__loop_alive), so unref'd immediates/timers never run when nothing
            // keeps the event loop alive, and `beforeExit` fires on idle.
            var loop_alive = timers.hasReferences() or self.hasActiveServer() or hasActiveFetches();
            if (!loop_alive) {
                const probe_tick = try self.callEventTick(uncaught_handler);
                if (probe_tick.worked) {
                    if (try timers.checkpointRejectionsOnly(uncaught_handler)) |diag| return diag;
                    if (self.force_quiesce) return null;
                    idle_iters = 0;
                    continue;
                }
                loop_alive = probe_tick.active or timers.hasReferences() or self.hasActiveServer() or hasActiveFetches();
                if (!loop_alive) {
                    if (self.had_explicit_gc) {
                        self.had_explicit_gc = false;
                        api.JSGarbageCollect(self.ctx);
                    glibc_trim.trim();
                        if (comptime @import("build_options").use_zig_js) {
                            var fin_exc: ?*types.JSValue = null;
                            _ = api.ZJSEvaluateScriptUTF8(self.ctx, "", 0, null, null, 1, &fin_exc);
                        }
                        continue;
                    }
                    try self.emitBeforeExit(uncaught_handler);
                    if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                    if (self.force_quiesce) return null;
                    if (!timers.hasReferences() and !self.hasActiveServer() and !hasActiveFetches()) {
                        const final_tick = try self.callEventTick(uncaught_handler);
                        if (!final_tick.active and !final_tick.worked and !timers.hasReferences() and !self.hasActiveServer() and !hasActiveFetches()) {
                            return null;
                        }
                        if (final_tick.worked) {
                            if (try timers.checkpointRejectionsOnly(uncaught_handler)) |diag| return diag;
                        }
                    }
                    continue;
                }
            }

            var did_work = false;
            var js_already_drained = false;

            // 1. Timers + immediates + microtasks
            const tstep = try timers.stepOnceFast(uncaught_handler, false);
            if (tstep.diagnostic) |diag| return diag;
            if (tstep.progressed) {
                did_work = true;
                js_already_drained = true;
            }

            // 2. Accept & read HTTP connections
            if (self.acceptConnections()) did_work = true;
            if (self.writeConnections()) did_work = true;
            if (try self.readConnections(uncaught_handler)) {
                did_work = true;
                js_already_drained = true;
            }

            // 3. JS event tick (sockets, pipes, async children, background fetches, POSIX signals)
            const tick = try self.callEventTick(uncaught_handler);
            if (tick.worked) {
                did_work = true;
                js_already_drained = true;
            }

            // 4. Drain microtasks / unhandled rejections whenever anything happened.
            //    Note: JSObjectCallAsFunction on zig-js already drains microtasks before
            //    returning, so when JS just ran we only need the fast rejection check!
            if (did_work) {
                self.gc_work_ops +|= 1;
                if (js_already_drained) {
                    if (try timers.checkpointRejectionsOnly(uncaught_handler)) |diag| return diag;
                } else {
                    if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                }
                if (self.force_quiesce) return null;
                if (self.gc_requested) {
                    self.gc_requested = false;
                    self.gc_work_ops = 0;
                    self.last_gc_ms = nowMs();
                    api.JSGarbageCollect(self.ctx);
                    glibc_trim.trim();
                    if (comptime @import("build_options").use_zig_js) {
                        var fin_exc: ?*types.JSValue = null;
                        _ = api.ZJSEvaluateScriptUTF8(self.ctx, "", 0, null, null, 1, &fin_exc);
                    }
                }
                idle_iters = 0;
                continue;
            }

            // 4b. Quiescent garbage collection: safe because no JS frame is on
            //     the stack here. Reclaims per-request / per-scan allocations
            //     so long-running desktop agents stay at a flat memory footprint.
            if (self.gc_requested or self.gc_work_ops >= 4096) {
                const now = nowMs();
                const elapsed = now - self.last_gc_ms;
                if (self.gc_requested or (self.gc_work_ops >= 4096 and elapsed >= 5000)) {
                    self.gc_requested = false;
                    self.gc_work_ops = 0;
                    self.last_gc_ms = now;
                    api.JSGarbageCollect(self.ctx);
                    glibc_trim.trim();
                    if (comptime @import("build_options").use_zig_js) {
                        var fin_exc: ?*types.JSValue = null;
                        _ = api.ZJSEvaluateScriptUTF8(self.ctx, "", 0, null, null, 1, &fin_exc);
                    }
                }
            }

            // 5. Check exit condition
            if (self.force_quiesce) {
                if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                return null;
            }
            if (try timers.flushNextTicks(uncaught_handler)) |diag| return diag;
            const keep_alive = timers.hasReferences() or self.hasActiveServer() or tick.active or hasActiveFetches();
            if (!keep_alive) {
                // Loop back to the top-of-loop idle check so `beforeExit` is emitted
                // uniformly before natural termination.
                continue;
            }

            // 6. Sleep cleanly on poll() with exact timeout.
            //    HTTP sockets, active child pipe read FDs, and the signal/fetch
            //    wake self-pipe are all kernel-monitored so wakeups are instant
            //    with ~0% idle CPU.
            var pfds: [1 + MAX_HTTP_SERVERS + MAX_HTTP_CONNS + MAX_PIPE_FDS + tool_sockets.MAX_TRACKED_POLL_FDS]c.pollfd = undefined;
            var nfds: usize = 0;
            if (g_wake_pipe[0] >= 0) {
                pfds[nfds] = .{ .fd = g_wake_pipe[0], .events = c.POLL.IN, .revents = 0 };
                nfds += 1;
            }
            for (self.servers) |srv| {
                if (srv.fd >= 0) {
                    pfds[nfds] = .{ .fd = srv.fd, .events = c.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }
            for (&self.conns) |*conn| {
                if ((conn.state == .reading or conn.state == .streaming or conn.state == .flushing) and conn.fd >= 0) {
                    pfds[nfds] = .{ .fd = conn.fd, .events = if (conn.hasUnsent()) c.POLL.OUT else c.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }
            for (self.pipe_fds) |pfd| {
                if (pfd >= 0) {
                    pfds[nfds] = .{ .fd = pfd, .events = c.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }
            const tracked_start = nfds;
            nfds = tool_sockets.appendTrackedPollFds(&pfds, nfds);

            var timeout_ms: i32 = 250;
            if (tstep.next_wait_ms) |wait_ms| {
                timeout_ms = @min(wait_ms, 250);
            }
            if (g_pending_signals.load(.acquire) != 0) timeout_ms = 0;
            // The socket has nothing to say about what is decrypted already.
            for (&self.conns) |*conn| if (conn.state == .reading and !conn.hasUnsent()) {
                if (conn.has_next) timeout_ms = 0;
                if (conn.tls) |*secure| if (secure.buffered() > 0) {
                    timeout_ms = 0;
                };
            };

            if (nfds > 0) {
                const prc = c.poll(@ptrCast(&pfds), @intCast(nfds), timeout_ms);
                tool_sockets.captureTrackedPollRevents(pfds[0..nfds], tracked_start, prc);
                drainWakePipe();
                // Clear SIGCHLD-only wake bit after waking so we don't spin if
                // a child exited and was already reaped (e.g. spawnSync).
                _ = g_pending_signals.fetchAnd(~SIG_BIT_CHLD, .acq_rel);
            } else if (timeout_ms > 0) {
                var dummy_pfd = c.pollfd{ .fd = -1, .events = 0, .revents = 0 };
                _ = c.poll(@ptrCast(&dummy_pfd), 0, timeout_ms);
            }

            idle_iters += 1;
        }
    }
};

/// What the head of a request says about its body and about what follows it.
/// On a connection that is used again, a server and a proxy before it have to agree on where each request ends. Anything
/// they could read in two ways is refused (RFC 9112, sections 6 and 11.2).
const RequestHead = struct {
    content_length: usize = 0,
    chunked: bool = false,
    keep_alive: bool,
    /// HTTP/1.0, whose clients have to ask for `keep_alive` and to be told that they got it.
    old: bool,

    const Error = error{ InvalidRequest, BodyTooLarge };

    fn parse(head: []const u8) Error!RequestHead {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        var parts = std.mem.splitScalar(u8, lines.first(), ' ');
        const method = parts.next().?;
        const target = parts.next() orelse return error.InvalidRequest;
        const version = parts.next() orelse return error.InvalidRequest;
        if (!isToken(method) or target.len == 0 or parts.next() != null) return error.InvalidRequest;
        const current = std.mem.eql(u8, version, "HTTP/1.1");
        if (!current and !std.mem.eql(u8, version, "HTTP/1.0")) return error.InvalidRequest;

        var self: RequestHead = .{ .keep_alive = current, .old = !current };
        var close = false;
        var length: ?u64 = null;
        var encoded = false;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
            const name = line[0..colon];
            if (!isToken(name) or std.mem.indexOfAny(u8, line, "\r\n\x00") != null) return error.InvalidRequest;
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                if (value.len == 0) return error.InvalidRequest;
                for (value) |digit| if (!std.ascii.isDigit(digit)) return error.InvalidRequest;
                const given = std.fmt.parseInt(u64, value, 10) catch return error.BodyTooLarge;
                if (length != null and length.? != given) return error.InvalidRequest;
                length = given;
            } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
                if (encoded or !std.ascii.eqlIgnoreCase(value, "chunked")) return error.InvalidRequest;
                encoded = true;
            } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
                var wishes = std.mem.splitScalar(u8, value, ',');
                while (wishes.next()) |wish| {
                    const word = std.mem.trim(u8, wish, " \t");
                    if (std.ascii.eqlIgnoreCase(word, "close")) close = true;
                    if (std.ascii.eqlIgnoreCase(word, "keep-alive")) self.keep_alive = true;
                }
            }
        }
        if (encoded and length != null) return error.InvalidRequest;
        if ((length orelse 0) > MAX_BODY_BYTES) return error.BodyTooLarge;
        if (close) self.keep_alive = false;
        self.content_length = @intCast(length orelse 0);
        self.chunked = encoded;
        return self;
    }

    fn isToken(text: []const u8) bool {
        for (text) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => {},
            else => return false,
        };
        return text.len > 0;
    }
};

test "the head of a request says where it ends" {
    const expect = std.testing.expect;
    const plain = try RequestHead.parse("GET / HTTP/1.1\r\nHost: a");
    try expect(plain.keep_alive and !plain.chunked and plain.content_length == 0);
    const sized = try RequestHead.parse("POST /a?b HTTP/1.1\r\ncontent-length: 12\r\nContent-Length: 12\r\nConnection: x, Close");
    try expect(!sized.keep_alive and sized.content_length == 12);
    const chunked = try RequestHead.parse("PUT / HTTP/1.1\r\nTransfer-Encoding:Chunked ");
    try expect(chunked.chunked and chunked.keep_alive);
    const old = try RequestHead.parse("GET / HTTP/1.0\r\nConnection: keep-alive");
    try expect(old.old and old.keep_alive);
    try expect(!(try RequestHead.parse("GET / HTTP/1.0")).keep_alive);
    try expect(!(try RequestHead.parse("GET / HTTP/1.1\r\nConnection: close, keep-alive")).keep_alive);
}

test "a request that could end in two places is refused" {
    for ([_][]const u8{
        "GET /",
        "GET / HTTP/2.0",
        "GET / a HTTP/1.1",
        " / HTTP/1.1",
        "GET / HTTP/1.1\r\nno colon",
        "GET / HTTP/1.1\r\nContent-Length : 1",
        "GET / HTTP/1.1\r\nA: b\r\n folded: c",
        "GET / HTTP/1.1\r\nA: b\nContent-Length: 1",
        "GET / HTTP/1.1\r\nContent-Length: +1",
        "GET / HTTP/1.1\r\nContent-Length: 1, 1",
        "GET / HTTP/1.1\r\nContent-Length:",
        "GET / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2",
        "GET / HTTP/1.1\r\nContent-Length: 1\r\nTransfer-Encoding: chunked",
        "GET / HTTP/1.1\r\nTransfer-Encoding: xchunked",
        "GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked",
    }) |head| try std.testing.expectError(error.InvalidRequest, RequestHead.parse(head));
    for ([_][]const u8{ "99999999999", "99999999999999999999999" }) |length| {
        var buf: [64]u8 = undefined;
        const head = try std.fmt.bufPrint(&buf, "GET / HTTP/1.1\r\nContent-Length: {s}", .{length});
        try std.testing.expectError(error.BodyTooLarge, RequestHead.parse(head));
    }
}

fn currentHost(ctx: *JSContextRef) ?*Host {
    const h = active orelse return null;
    return if (h.ctx == ctx) h else null;
}

// ---------------------------------------------------------------------------
// Native Callbacks — HTTP Server
// ---------------------------------------------------------------------------

/// What `serveOptions` of tool_node_tls.js says about the `tls` of a server.
fn tlsArgument(host: *Host, cx: *JSContextRef, value: ?*JSValue) !?*tls_serve.Options {
    const given = value orelse return null;
    if (api.JSValueIsUndefined(cx, given) or api.JSValueIsNull(cx, given)) return null;
    const text = valueToUtf8(host.allocator, cx, given) orelse return error.InvalidArgument;
    defer host.allocator.free(text);
    return try tls_serve.Options.parse(text);
}

fn httpServeImpl(ctx: ?*JSContextRef, argc: usize, argv: [*c]const ?*JSValue, is_raw: bool) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 3) return api.JSValueMakeNull(cx);
    const tls = tlsArgument(host, cx, if (argc > 3) argv[3] else null) catch return api.JSValueMakeNull(cx);
    var listening = false;
    defer if (!listening) if (tls) |secure| secure.unref();

    const hostname = valueToUtf8(host.allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer host.allocator.free(hostname);
    const port_num = api.JSValueToNumber(cx, argv[1], null);
    const port: u16 = if (std.math.isFinite(port_num) and port_num >= 0 and port_num <= 65535) @intFromFloat(port_num) else 0;
    const handler_obj = api.JSValueToObject(cx, argv[2], null) orelse return api.JSValueMakeNull(cx);
    if (!api.JSObjectIsFunction(cx, handler_obj)) return api.JSValueMakeNull(cx);

    var free_slot: ?usize = null;
    for (host.servers, 0..) |srv, idx| {
        if (srv.fd < 0) {
            free_slot = idx;
            break;
        }
    }
    const slot_idx = free_slot orelse return api.JSValueMakeNull(cx);

    const fd = socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return api.JSValueMakeNull(cx);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));

    var addr = c.sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = parseHostV4(hostname),
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0) {
        _ = c.close(fd);
        return api.JSValueMakeNull(cx);
    }
    if (c.listen(fd, HTTP_BACKLOG) != 0) {
        _ = c.close(fd);
        return api.JSValueMakeNull(cx);
    }
    setNonBlocking(fd);

    var bound_addr: c.sockaddr.in = undefined;
    var bound_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    var actual_port: u16 = port;
    if (c.getsockname(fd, @ptrCast(&bound_addr), &bound_len) == 0) {
        actual_port = std.mem.bigToNative(u16, bound_addr.port);
    }

    api.JSValueProtect(cx, @ptrCast(handler_obj));
    host.servers[slot_idx] = .{
        .fd = fd,
        .port = actual_port,
        .handler = if (is_raw) null else handler_obj,
        .handler_raw = if (is_raw) handler_obj else null,
        .tls = tls,
    };
    listening = true;

    return api.JSValueMakeNumber(cx, @floatFromInt(actual_port));
}

fn httpServeNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return httpServeImpl(ctx, argc, argv, false);
}

fn httpServeRawNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return httpServeImpl(ctx, argc, argv, true);
}

fn httpServeUnixNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 2) return api.JSValueMakeNull(cx);

    const tls = tlsArgument(host, cx, if (argc > 2) argv[2] else null) catch return api.JSValueMakeNull(cx);
    var listening = false;
    defer if (!listening) if (tls) |secure| secure.unref();

    const unix_path = valueToUtf8(host.allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    errdefer host.allocator.free(unix_path);
    const handler_obj = api.JSValueToObject(cx, argv[1], null) orelse {
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    };
    if (!api.JSObjectIsFunction(cx, handler_obj)) {
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    }

    var free_slot: ?usize = null;
    for (host.servers, 0..) |srv, idx| {
        if (srv.fd < 0) {
            free_slot = idx;
            break;
        }
    }
    const slot_idx = free_slot orelse {
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    };

    var prep = prepareUnixSockaddr(host.allocator, unix_path, true) catch {
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    };
    defer prep.deinit();

    const fd = socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) {
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    }
    if (c.bind(fd, @ptrCast(&prep.addr), @sizeOf(c.sockaddr.un)) != 0) {
        _ = c.close(fd);
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    }
    if (c.listen(fd, HTTP_BACKLOG) != 0) {
        _ = c.close(fd);
        host.allocator.free(unix_path);
        return api.JSValueMakeNull(cx);
    }
    setNonBlocking(fd);

    api.JSValueProtect(cx, @ptrCast(handler_obj));
    host.servers[slot_idx] = .{
        .fd = fd,
        .port = 0,
        .is_unix = true,
        .unix_path = unix_path,
        .handler = handler_obj,
        .handler_raw = null,
        .tls = tls,
    };
    listening = true;

    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(slot_idx + 1)));
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn responseForcesClose(raw_headers: []const u8) bool {
    var pos: usize = 0;
    while (pos < raw_headers.len) {
        const line_end = std.mem.indexOfPos(u8, raw_headers, pos, "\r\n") orelse raw_headers.len;
        const line = raw_headers[pos..line_end];
        if (line.len > 11 and line[10] == ':' and std.ascii.eqlIgnoreCase(line[0..10], "connection")) {
            const val = std.mem.trim(u8, line[11..], " \t");
            if (containsIgnoreCase(val, "close")) return true;
        }
        pos = if (line_end + 2 <= raw_headers.len) line_end + 2 else raw_headers.len;
    }
    return false;
}

fn containsHeaderIgnoreCase(raw_headers: []const u8, needle: []const u8) bool {
    var pos: usize = 0;
    while (pos < raw_headers.len) {
        const line_end = std.mem.indexOfPos(u8, raw_headers, pos, "\r\n") orelse raw_headers.len;
        const line = raw_headers[pos..line_end];
        if (line.len > needle.len and line[needle.len] == ':' and std.ascii.eqlIgnoreCase(line[0..needle.len], needle)) {
            return true;
        }
        pos = if (line_end + 2 <= raw_headers.len) line_end + 2 else raw_headers.len;
    }
    return false;
}

/// Zero-JSON, stack-buffered raw HTTP/1.1 response writer for node:http.createServer.
/// Args: (reqId, status, rawHeadersStr, bodyStrOrUint8ArrayOrNull, hasContentLengthBool, hasConnectionBool)
fn httpFinishRawNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 3) return api.JSValueMakeBoolean(cx, false);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .waiting_js and conn.req_id == req_id) {
            target = conn;
            break;
        }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    var keep_conn = false;
    defer if (!keep_conn) conn.reset(host.allocator);
    if (conn.fd < 0) return api.JSValueMakeBoolean(cx, false);

    const status_f = api.JSValueToNumber(cx, argv[1], null);
    const status: u16 = if (std.math.isFinite(status_f) and status_f >= 100 and status_f <= 599) @intFromFloat(status_f) else 200;

    // Extract raw headers into a stack buffer when <= 4 KB (zero heap alloc).
    var raw_hdr_stack: [4096]u8 = undefined;
    var raw_hdr_heap: ?[]u8 = null;
    defer if (raw_hdr_heap) |h| host.allocator.free(h);
    var raw_headers: []const u8 = "";
    if (argv[2] != null and !api.JSValueIsNull(cx, argv[2]) and !api.JSValueIsUndefined(cx, argv[2])) {
        if (api.JSValueToStringCopy(cx, argv[2], null)) |hstr| {
            defer api.JSStringRelease(hstr);
            const max_len = api.JSStringGetMaximumUTF8CStringSize(hstr);
            if (max_len <= raw_hdr_stack.len) {
                const n = api.JSStringGetUTF8CString(hstr, &raw_hdr_stack, raw_hdr_stack.len);
                raw_headers = if (n > 0) raw_hdr_stack[0 .. n - 1] else "";
            } else {
                const buf = host.allocator.alloc(u8, max_len) catch return api.JSValueMakeBoolean(cx, false);
                raw_hdr_heap = buf;
                const n = api.JSStringGetUTF8CString(hstr, buf.ptr, buf.len);
                raw_headers = if (n > 0) buf[0 .. n - 1] else "";
            }
        }
    }

    // Extract body directly from either a JS string (into stack buffer if <= 4 KB) or a Uint8Array/Buffer.
    var body_stack: [4096]u8 = undefined;
    var body_heap: ?[]u8 = null;
    defer if (body_heap) |b| host.allocator.free(b);
    var body_slice: []const u8 = "";
    if (argc >= 4 and argv[3] != null and !api.JSValueIsNull(cx, argv[3]) and !api.JSValueIsUndefined(cx, argv[3])) {
        if (api.JSValueIsString(cx, argv[3])) {
            if (api.JSValueToStringCopy(cx, argv[3], null)) |bstr| {
                defer api.JSStringRelease(bstr);
                const max_len = api.JSStringGetMaximumUTF8CStringSize(bstr);
                if (max_len <= body_stack.len) {
                    const n = api.JSStringGetUTF8CString(bstr, &body_stack, body_stack.len);
                    body_slice = if (n > 0) body_stack[0 .. n - 1] else "";
                } else {
                    const buf = host.allocator.alloc(u8, max_len) catch return api.JSValueMakeBoolean(cx, false);
                    body_heap = buf;
                    const n = api.JSStringGetUTF8CString(bstr, buf.ptr, buf.len);
                    body_slice = if (n > 0) buf[0 .. n - 1] else "";
                }
            }
        } else if (getTypedArraySlice(cx, argv[3])) |slice| {
            body_slice = slice;
        }
    }

    const has_cl = if (argc >= 5 and argv[4] != null and api.JSValueIsBoolean(cx, argv[4]))
        api.JSValueToBoolean(cx, argv[4])
    else
        containsHeaderIgnoreCase(raw_headers, "content-length");
    const has_conn = if (argc >= 6 and argv[5] != null and api.JSValueIsBoolean(cx, argv[5]))
        api.JSValueToBoolean(cx, argv[5])
    else
        containsHeaderIgnoreCase(raw_headers, "connection");

    var status_buf: [64]u8 = undefined;
    const status_line = std.fmt.bufPrint(&status_buf, "HTTP/1.1 {d} {s}\r\n", .{ status, statusReason(status) }) catch "HTTP/1.1 200 OK\r\n";
    var cl_buf: [48]u8 = undefined;
    const cl_line: []const u8 = if (!has_cl)
        (std.fmt.bufPrint(&cl_buf, "Content-Length: {d}\r\n", .{body_slice.len}) catch "")
    else
        "";
    const keep_open = conn.keep_alive and !responseForcesClose(raw_headers);
    // If the client requested Connection: close (keep_open == false) but the handler
    // wrote a `connection: keep-alive` header, replace it with `Connection: close` so
    // HTTP/1.1 clients never attempt to reuse a socket we are closing.
    var filtered_hdr_stack: [4096]u8 = undefined;
    var effective_headers: []const u8 = raw_headers;
    var effective_has_conn = has_conn;
    if (!keep_open and has_conn and raw_headers.len <= filtered_hdr_stack.len) {
        var foff: usize = 0;
        var pos: usize = 0;
        while (pos < raw_headers.len) {
            const line_end = std.mem.indexOfPos(u8, raw_headers, pos, "\r\n") orelse raw_headers.len;
            const line = raw_headers[pos..line_end];
            const next_pos = if (line_end + 2 <= raw_headers.len) line_end + 2 else raw_headers.len;
            if (!(line.len > 10 and line[10] == ':' and std.ascii.eqlIgnoreCase(line[0..10], "connection"))) {
                const seg = raw_headers[pos..next_pos];
                @memcpy(filtered_hdr_stack[foff .. foff + seg.len], seg);
                foff += seg.len;
            }
            pos = next_pos;
        }
        effective_headers = filtered_hdr_stack[0..foff];
        effective_has_conn = false;
    }
    const conn_line: []const u8 = if (!effective_has_conn)
        (if (keep_open) "Connection: keep-alive\r\n" else "Connection: close\r\n")
    else
        "";
    const body_to_send: []const u8 = if (conn.is_head) "" else body_slice;

    var write_ok = false;
    const total_len = status_line.len + effective_headers.len + cl_line.len + conn_line.len + 2 + body_to_send.len;
    var out_stack: [8192]u8 = undefined;
    if (total_len <= out_stack.len) {
        var off: usize = 0;
        @memcpy(out_stack[off .. off + status_line.len], status_line);
        off += status_line.len;
        @memcpy(out_stack[off .. off + effective_headers.len], effective_headers);
        off += effective_headers.len;
        @memcpy(out_stack[off .. off + cl_line.len], cl_line);
        off += cl_line.len;
        @memcpy(out_stack[off .. off + conn_line.len], conn_line);
        off += conn_line.len;
        out_stack[off] = '\r';
        out_stack[off + 1] = '\n';
        off += 2;
        if (body_to_send.len > 0) {
            @memcpy(out_stack[off .. off + body_to_send.len], body_to_send);
            off += body_to_send.len;
        }
        write_ok = conn.send(host.allocator, out_stack[0..off]);
    } else {
        // Large response fallback
        var hdr_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer hdr_buf.deinit(host.allocator);
        if (hdr_buf.ensureTotalCapacity(host.allocator, status_line.len + effective_headers.len + cl_line.len + conn_line.len + 2)) {
            hdr_buf.appendSliceAssumeCapacity(status_line);
            hdr_buf.appendSliceAssumeCapacity(effective_headers);
            hdr_buf.appendSliceAssumeCapacity(cl_line);
            hdr_buf.appendSliceAssumeCapacity(conn_line);
            hdr_buf.appendSliceAssumeCapacity("\r\n");
            write_ok = conn.send(host.allocator, hdr_buf.items) and conn.send(host.allocator, body_to_send);
        } else |_| {}
    }

    if (write_ok) {
        conn.keep_alive = keep_open;
        conn.answered(host);
        keep_conn = true;
    }
    host.gc_work_ops +|= 1;
    return api.JSValueMakeBoolean(cx, write_ok);
}

fn httpFinishNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 3) return api.JSValueMakeBoolean(cx, false);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .waiting_js and conn.req_id == req_id) {
            target = conn;
            break;
        }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    var sent = false;
    defer if (sent) conn.answered(host) else conn.reset(host.allocator);
    if (conn.fd < 0) return api.JSValueMakeBoolean(cx, false);

    const status_f = api.JSValueToNumber(cx, argv[1], null);
    const status: u16 = if (std.math.isFinite(status_f) and status_f >= 100 and status_f <= 599) @intFromFloat(status_f) else 200;

    const headers_json = valueToUtf8(host.allocator, cx, argv[2]) orelse return api.JSValueMakeBoolean(cx, false);
    defer host.allocator.free(headers_json);

    // Optional file path for zero-copy static file streaming (arg 4)
    var file_path_z: ?[:0]u8 = null;
    defer if (file_path_z) |p| host.allocator.free(p);
    if (argc >= 5 and argv[4] != null and !api.JSValueIsNull(cx, argv[4]) and !api.JSValueIsUndefined(cx, argv[4])) {
        file_path_z = valueToUtf8Z(host.allocator, cx, argv[4]);
    }

    var file_fd: c_int = -1;
    defer if (file_fd >= 0) {
        _ = c.close(file_fd);
    };
    var body_len: u64 = 0;
    var body_slice: []const u8 = &.{};

    if (file_path_z) |fp| {
        file_fd = c.open(fp.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (file_fd >= 0) {
            if (comptime builtin.os.tag == .linux) {
                var stx: std.os.linux.Statx = undefined;
                if (c.statx(file_fd, "", c.AT.EMPTY_PATH, .{ .SIZE = true }, &stx) == 0) {
                    body_len = stx.size;
                }
            } else {
                var st: c.Stat = undefined;
                if (c.fstat(file_fd, &st) == 0 and st.size >= 0) {
                    body_len = @intCast(st.size);
                }
            }
        } else {
            conn.keep_alive = false;
            sent = conn.send(host.allocator, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
            return api.JSValueMakeBoolean(cx, true);
        }
    } else if (argc >= 4 and argv[3] != null and !api.JSValueIsNull(cx, argv[3]) and !api.JSValueIsUndefined(cx, argv[3])) {
        if (getTypedArraySlice(cx, argv[3])) |slice| {
            body_slice = slice;
            body_len = slice.len;
        }
    }

    var hdr_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_buf.deinit(host.allocator);
    var status_stack: [64]u8 = undefined;
    const status_line = std.fmt.bufPrint(&status_stack, "HTTP/1.1 {d} {s}\r\n", .{ status, statusReason(status) }) catch "HTTP/1.1 200 OK\r\n";
    hdr_buf.appendSlice(host.allocator, status_line) catch return api.JSValueMakeBoolean(cx, false);

    var has_content_length = false;
    var connection: ?[]const u8 = null;
    // Nothing may follow a response that is not as long as it says.
    const bodiless = conn.is_head or status == 204 or status == 304;
    if (status < 200 or (body_len > 0 and (status == 204 or status == 304))) conn.keep_alive = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding")) continue;
                if (std.ascii.eqlIgnoreCase(k, "connection")) {
                    connection = v;
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(k, "content-length")) {
                    has_content_length = true;
                    const given = std.fmt.parseInt(u64, v, 10) catch null;
                    if (!bodiless and given != body_len) conn.keep_alive = false;
                }
                hdr_buf.appendSlice(host.allocator, k) catch continue;
                hdr_buf.appendSlice(host.allocator, ": ") catch continue;
                hdr_buf.appendSlice(host.allocator, v) catch continue;
                hdr_buf.appendSlice(host.allocator, "\r\n") catch continue;
            }
        }
    } else |_| {}

    if (!has_content_length) {
        var cl_stack: [48]u8 = undefined;
        const cl = std.fmt.bufPrint(&cl_stack, "Content-Length: {d}\r\n", .{body_len}) catch "Content-Length: 0\r\n";
        hdr_buf.appendSlice(host.allocator, cl) catch return api.JSValueMakeBoolean(cx, false);
    }
    conn.appendConnectionHeader(host.allocator, &hdr_buf, connection) catch return api.JSValueMakeBoolean(cx, false);
    hdr_buf.appendSlice(host.allocator, "\r\n") catch return api.JSValueMakeBoolean(cx, false);

    if (conn.is_head) {
        sent = conn.send(host.allocator, hdr_buf.items);
    } else if (file_fd >= 0) {
        sent = conn.send(host.allocator, hdr_buf.items);
        conn.out_file = file_fd;
        conn.out_file_left = body_len;
        file_fd = -1;
        sent = sent and conn.flush(host.allocator);
    } else {
        // Headers and a small body go out in a single write().
        const together = body_slice.len <= 64 * 1024;
        if (together) hdr_buf.appendSlice(host.allocator, body_slice) catch return api.JSValueMakeBoolean(cx, false);
        sent = conn.send(host.allocator, hdr_buf.items) and (together or conn.send(host.allocator, body_slice));
    }
    if (!sent) return api.JSValueMakeBoolean(cx, false);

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
        if (conn.state == .waiting_js and conn.req_id == req_id) {
            target = conn;
            break;
        }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    if (conn.fd < 0) {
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

    var connection: ?[]const u8 = null;
    // These have no body, but what follows would look like one.
    if (status < 200 or status == 204 or status == 304) conn.keep_alive = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") or std.ascii.eqlIgnoreCase(k, "content-length")) continue;
                if (std.ascii.eqlIgnoreCase(k, "connection")) {
                    connection = v;
                    continue;
                }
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
    conn.appendConnectionHeader(host.allocator, &hdr_buf, connection) catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };
    hdr_buf.appendSlice(host.allocator, "\r\n") catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };

    if (!conn.send(host.allocator, hdr_buf.items)) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    if (conn.is_head) {
        conn.answered(host);
        return api.JSValueMakeBoolean(cx, false);
    }
    conn.state = .streaming;
    conn.last_activity_ms = nowMs();
    host.gc_work_ops +|= 1;
    return api.JSValueMakeBoolean(cx, true);
}

/// Returns how many bytes still wait for the peer, or -1 once it is gone.
fn httpStreamChunkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    var target: ?*HttpConn = null;
    for (&host.conns) |*conn| {
        if (conn.state == .streaming and conn.req_id == req_id) {
            target = conn;
            break;
        }
    }
    const conn = target orelse return api.JSValueMakeNumber(cx, -1);
    if (conn.fd < 0) {
        conn.reset(host.allocator);
        return api.JSValueMakeNumber(cx, -1);
    }
    const slice = getTypedArraySlice(cx, argv[1]) orelse return conn.unsentValue(cx);
    if (slice.len == 0) return conn.unsentValue(cx);

    var len_buf: [24]u8 = undefined;
    const len_hdr = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{slice.len}) catch return api.JSValueMakeNumber(cx, -1);
    if (!conn.send(host.allocator, len_hdr) or !conn.send(host.allocator, slice) or !conn.send(host.allocator, "\r\n")) {
        conn.reset(host.allocator);
        return api.JSValueMakeNumber(cx, -1);
    }
    conn.last_activity_ms = nowMs();
    return conn.unsentValue(cx);
}

fn httpStreamEndNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&host.conns) |*conn| {
        if (conn.state == .streaming and conn.req_id == req_id) {
            // Without the last chunk the client can tell that the body is not complete.
            const failed = argc >= 2 and api.JSValueToBoolean(cx, argv[1]);
            if (failed) conn.finish(host.allocator) else if (conn.send(host.allocator, "0\r\n\r\n")) conn.answered(host) else conn.reset(host.allocator);
            host.gc_work_ops +|= 1;
            return api.JSValueMakeBoolean(cx, true);
        }
    }
    return api.JSValueMakeBoolean(cx, false);
}

/// Gives a request's connection away, for a protocol that takes it over.
/// Args: (reqId). Returns [fd, bytes already read past the request, the number of its TLS session or 0], or null.
/// The server forgets the connection: closing it is now the caller's job.
fn httpDetachNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 1) return api.JSValueMakeNull(cx);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&host.conns) |*conn| {
        if (conn.state != .waiting_js or conn.req_id != req_id or conn.fd < 0) continue;
        const request_end = @min(conn.read_buf.items.len, (conn.header_end orelse 0) + conn.content_length);
        const rest = makeJsUint8Array(cx, conn.read_buf.items[request_end..]) orelse return api.JSValueMakeNull(cx);
        api.JSValueProtect(cx, rest);
        defer api.JSValueUnprotect(cx, rest);
        const session = if (conn.tls) |*secure| secure.detach() catch return api.JSValueMakeNull(cx) else 0;
        conn.tls = null;
        const items = [_]?*JSValue{ api.JSValueMakeNumber(cx, @floatFromInt(conn.fd)), rest, api.JSValueMakeNumber(cx, @floatFromInt(session)) };
        const taken = api.JSObjectMakeArray(cx, items.len, &items, null) orelse return api.JSValueMakeNull(cx);
        conn.fd = -1;
        conn.reset(host.allocator);
        return @ptrCast(taken);
    }
    return api.JSValueMakeNull(cx);
}

/// Returns how many bytes still wait for the peer, or -1 once it is gone.
fn httpStreamOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNumber(cx, -1);
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);

    const req_id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&host.conns) |*conn| {
        if ((conn.state == .streaming or conn.state == .waiting_js) and conn.req_id == req_id) {
            if (conn.fd < 0) {
                conn.reset(host.allocator);
                return api.JSValueMakeNumber(cx, -1);
            }
            if (conn.tls) |*secure| if (!secure.isOpen(conn.fd)) {
                conn.reset(host.allocator);
                return api.JSValueMakeNumber(cx, -1);
            };
            var pfd = c.pollfd{ .fd = conn.fd, .events = c.POLL.IN, .revents = 0 };
            const prc = c.poll(@ptrCast(&pfd), 1, 0);
            if (prc > 0) {
                if ((pfd.revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL)) != 0) {
                    conn.reset(host.allocator);
                    return api.JSValueMakeNumber(cx, -1);
                }
                if ((pfd.revents & c.POLL.IN) != 0) {
                    var peek_byte: [1]u8 = undefined;
                    const rn = c.recv(conn.fd, &peek_byte, 1, c.MSG.PEEK);
                    if (rn == 0) {
                        conn.reset(host.allocator);
                        return api.JSValueMakeNumber(cx, -1);
                    }
                }
            }
            return conn.unsentValue(cx);
        }
    }
    return api.JSValueMakeNumber(cx, -1);
}

fn tcpListenOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const hostname = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(hostname);
    const port_num = api.JSValueToNumber(cx, argv[1], null);
    const port: u16 = if (std.math.isFinite(port_num) and port_num >= 0 and port_num <= 65535) @intFromFloat(port_num) else 0;

    const fd = socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return api.JSValueMakeNull(cx);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var addr = c.sockaddr.in{
        .port = std.mem.nativeToBig(u16, port),
        .addr = parseHostV4(hostname),
    };
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)) != 0 or c.listen(fd, 16) != 0) {
        _ = c.close(fd);
        return api.JSValueMakeNull(cx);
    }
    setNonBlocking(fd);
    var bound_addr: c.sockaddr.in = undefined;
    var bound_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    var actual_port: u16 = port;
    if (c.getsockname(fd, @ptrCast(&bound_addr), &bound_len) == 0) {
        actual_port = std.mem.bigToNative(u16, bound_addr.port);
    }
    const obj = api.JSObjectMake(cx, null, null) orelse {
        _ = c.close(fd);
        return api.JSValueMakeNull(cx);
    };
    setObjProp(cx, obj, "fd", api.JSValueMakeNumber(cx, @floatFromInt(fd)));
    setObjProp(cx, obj, "port", api.JSValueMakeNumber(cx, @floatFromInt(actual_port)));
    return @ptrCast(obj);
}

fn tcpListenCloseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeUndefined(cx);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    if (fd >= 0) _ = c.close(fd);
    return api.JSValueMakeUndefined(cx);
}

fn httpStopNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| {
        if (argc >= 1 and argv[0] != null and !api.JSValueIsUndefined(cx, argv[0].?) and !api.JSValueIsNull(cx, argv[0].?)) {
            const p = api.JSValueToNumber(cx, argv[0].?, null);
            if (std.math.isFinite(p) and p < 0) {
                const slot_1based: usize = @intFromFloat(-p);
                if (slot_1based >= 1 and slot_1based <= host.servers.len) {
                    host.stopServerSlot(slot_1based - 1);
                    return api.JSValueMakeUndefined(cx);
                }
            }
            if (std.math.isFinite(p) and p >= 1 and p <= 65535) {
                host.stopServerPort(@intFromFloat(p));
                return api.JSValueMakeUndefined(cx);
            }
        }
        host.stopServer();
    }
    return api.JSValueMakeUndefined(cx);
}

// ---------------------------------------------------------------------------
// Native Callbacks — Background Native TLS fetch()
// ---------------------------------------------------------------------------

/// `fetchStart` returns this when every slot is taken, and the request should wait.
const FETCH_BUSY: f64 = -2;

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
    const stream_to_file = argc >= 5 and argv[4] != null and api.JSValueToBoolean(cx, argv[4]);
    const follow_redirects = if (argc >= 6 and argv[5] != null and !api.JSValueIsUndefined(cx, argv[5]))
        api.JSValueToBoolean(cx, argv[5])
    else
        true;
    const decompress_opt = if (argc >= 7 and argv[6] != null and !api.JSValueIsUndefined(cx, argv[6]))
        api.JSValueToBoolean(cx, argv[6])
    else
        true;
    var unix_path: ?[]u8 = null;
    errdefer if (unix_path) |u| allocator.free(u);
    if (argc >= 8 and argv[7] != null and !api.JSValueIsNull(cx, argv[7]) and !api.JSValueIsUndefined(cx, argv[7])) {
        if (valueToUtf8(allocator, cx, argv[7])) |u| {
            if (u.len > 0) unix_path = u else allocator.free(u);
        }
    }

    var chosen: ?usize = null;
    for (&g_fetch_slots, 0..) |*slot, i| {
        if (slot.state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            chosen = i;
            break;
        }
    }
    const idx = chosen orelse {
        allocator.free(method);
        allocator.free(url);
        allocator.free(headers_json);
        if (req_body) |b| allocator.free(b);
        if (unix_path) |u| allocator.free(u);
        return api.JSValueMakeNumber(cx, FETCH_BUSY);
    };

    const id = g_next_fetch_id;
    g_next_fetch_id += 1;
    const slot = &g_fetch_slots[idx];
    slot.id = id;
    slot.req_method = method;
    slot.req_url = url;
    slot.req_headers_json = headers_json;
    slot.req_body = req_body;
    slot.unix_path = unix_path;
    slot.stream_to_file = stream_to_file;
    slot.follow_redirects = follow_redirects;
    slot.decompress = decompress_opt;
    slot.status = 0;
    slot.final_url = &.{};
    slot.resp_headers_json = &.{};
    slot.resp_body = null;
    slot.resp_file_path = null;
    slot.err_msg = null;
    slot.head_ready.store(false, .release);
    slot.head_taken = false;
    slot.live = .empty;
    slot.fd = -1;
    slot.cancelled = false;

    const thread = std.Thread.spawn(.{}, fetchWorker, .{idx}) catch {
        allocator.free(method);
        allocator.free(url);
        allocator.free(headers_json);
        if (req_body) |b| allocator.free(b);
        if (unix_path) |u| allocator.free(u);
        slot.unix_path = null;
        slot.state.store(0, .release);
        return api.JSValueMakeNumber(cx, -1);
    };
    thread.detach();
    return api.JSValueMakeNumber(cx, @floatFromInt(id));
}

/// Args: (id). Ends a request that is still running. `fetchPoll` reports it as finished soon after.
fn fetchCancelNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeUndefined(cx);
    const id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    for (&g_fetch_slots) |*slot| {
        if (slot.id == id and slot.state.load(.acquire) == 1) slot.cancel();
    }
    return api.JSValueMakeUndefined(cx);
}

/// Moves what has arrived of a live body into JavaScript.
fn takeLive(cx: *JSContextRef, allocator: std.mem.Allocator, slot: *FetchSlot, obj: *JSObject) void {
    _ = c.pthread_mutex_lock(&slot.lock);
    var bytes = slot.live;
    slot.live = .empty;
    _ = c.pthread_cond_signal(&slot.room);
    _ = c.pthread_mutex_unlock(&slot.lock);
    defer bytes.deinit(allocator);
    if (bytes.items.len > 0) setObjProp(cx, obj, "chunk", makeJsUint8Array(cx, bytes.items));
}

/// Null while there is nothing to report, else one of:
/// - `{ error }` or a whole response, once the request is over;
/// - `{ status, url, headersJson, live: true }`, when the body is still arriving;
/// - `{ chunk }` for each later part of such a body, and `{ chunk?, error?, done: true }` for its end.
fn fetchPollNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const id: u64 = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const allocator = std.heap.smp_allocator;

    for (&g_fetch_slots) |*slot| {
        if (slot.id != id) continue;
        const st = slot.state.load(.acquire);
        if (st == 1) {
            if (!slot.head_ready.load(.acquire)) return api.JSValueMakeNull(cx);
            if (!slot.head_taken) {
                const head = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
                slot.head_taken = true;
                setObjProp(cx, head, "status", api.JSValueMakeNumber(cx, @floatFromInt(slot.status)));
                setObjProp(cx, head, "url", makeJsString(cx, slot.final_url));
                setObjProp(cx, head, "headersJson", makeJsString(cx, slot.resp_headers_json));
                setObjProp(cx, head, "live", api.JSValueMakeBoolean(cx, true));
                return @ptrCast(head);
            }
            _ = c.pthread_mutex_lock(&slot.lock);
            const waiting = slot.live.items.len;
            _ = c.pthread_mutex_unlock(&slot.lock);
            if (waiting == 0) return api.JSValueMakeNull(cx);
            const part = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
            takeLive(cx, allocator, slot, part);
            return @ptrCast(part);
        }
        if (st == 2) {
            const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
            if (slot.head_taken) {
                takeLive(cx, allocator, slot, obj);
                setObjProp(cx, obj, "done", api.JSValueMakeBoolean(cx, true));
            } else if (slot.err_msg == null and slot.head_ready.load(.acquire)) {
                // It ended before anyone looked, so it is like any other response.
                slot.resp_body = slot.live.toOwnedSlice(allocator) catch null;
            }
            defer slot.live.deinit(allocator);
            if (slot.err_msg) |em| {
                setObjProp(cx, obj, "error", makeJsString(cx, em));
                allocator.free(em);
                slot.err_msg = null;
            } else if (!slot.head_taken) {
                setObjProp(cx, obj, "status", api.JSValueMakeNumber(cx, @floatFromInt(slot.status)));
                setObjProp(cx, obj, "url", makeJsString(cx, slot.final_url));
                setObjProp(cx, obj, "headersJson", makeJsString(cx, slot.resp_headers_json));
                if (slot.resp_file_path) |fp| {
                    setObjProp(cx, obj, "bodyFile", makeJsString(cx, fp));
                    allocator.free(fp);
                    slot.resp_file_path = null;
                } else if (slot.resp_body) |rb| {
                    setObjProp(cx, obj, "body", makeJsUint8Array(cx, rb));
                    allocator.free(rb);
                    slot.resp_body = null;
                } else {
                    setObjProp(cx, obj, "body", makeJsUint8Array(cx, &.{}));
                }
            }
            if (slot.final_url.len > 0) allocator.free(slot.final_url);
            if (slot.resp_headers_json.len > 0) allocator.free(slot.resp_headers_json);
            slot.final_url = &.{};
            slot.resp_headers_json = &.{};
            slot.id = 0;
            slot.state.store(0, .release);
            return @ptrCast(obj);
        }
    }
    return api.JSValueMakeNull(cx);
}

// ---------------------------------------------------------------------------
// Native Callbacks — Async Process Spawn, Pipes, Detached Spawn, Signals
// ---------------------------------------------------------------------------

const ExtraFdSpec = struct { target: c_int, src: c_int };

fn parseArgvAndEnv(
    arena: std.mem.Allocator,
    argv_json: []const u8,
    opts_json: []const u8,
) !struct {
    argv: [][*:0]const u8,
    cwd: ?[:0]const u8,
    stdin_mode: []const u8,
    stdout_mode: []const u8,
    stderr_mode: []const u8,
    detached: bool,
    env_pairs: ?[][*:0]const u8,
    extra_fds: []const ExtraFdSpec,
} {
    const parsed_argv = try std.json.parseFromSlice(std.json.Value, arena, argv_json, .{});
    if (parsed_argv.value != .array or parsed_argv.value.array.items.len == 0) return error.InvalidArgv;
    const items = parsed_argv.value.array.items;
    var argv_ptrs = try arena.alloc([*:0]const u8, items.len + 1);
    for (items, 0..) |item, i| {
        if (item != .string) return error.InvalidArgv;
        const z = try arena.dupeSentinel(u8, item.string, 0);
        argv_ptrs[i] = z.ptr;
    }

    var cwd: ?[:0]const u8 = null;
    var stdin_mode: []const u8 = "ignore";
    var stdout_mode: []const u8 = "pipe";
    var stderr_mode: []const u8 = "pipe";
    var detached = false;
    var env_pairs: ?[][*:0]const u8 = null;
    var extra_fds_list: std.ArrayListUnmanaged(ExtraFdSpec) = .empty;

    if (opts_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, arena, opts_json, .{})) |po| {
            if (po.value == .object) {
                if (po.value.object.get("cwd")) |v| {
                    if (v == .string and v.string.len > 0) cwd = try arena.dupeSentinel(u8, v.string, 0);
                }
                if (po.value.object.get("stdin")) |v| {
                    if (v == .string) stdin_mode = v.string;
                }
                if (po.value.object.get("stdout")) |v| {
                    if (v == .string) stdout_mode = v.string;
                }
                if (po.value.object.get("stderr")) |v| {
                    if (v == .string) stderr_mode = v.string;
                }
                if (po.value.object.get("detached")) |v| {
                    if (v == .bool) detached = v.bool;
                }
                if (po.value.object.get("extraFds")) |v| {
                    if (v == .array) {
                        for (v.array.items) |item| {
                            if (item != .object) continue;
                            const tgt_v = item.object.get("target") orelse continue;
                            const src_v = item.object.get("src") orelse continue;
                            if (tgt_v == .integer and src_v == .integer and tgt_v.integer >= 0 and src_v.integer >= 0) {
                                try extra_fds_list.append(arena, .{
                                    .target = @intCast(tgt_v.integer),
                                    .src = @intCast(src_v.integer),
                                });
                            }
                        }
                    }
                }
                if (po.value.object.get("env")) |v| {
                    if (v == .object) {
                        var list: std.ArrayListUnmanaged([*:0]const u8) = .empty;
                        var it = v.object.iterator();
                        while (it.next()) |entry| {
                            if (entry.value_ptr.* != .string) continue;
                            const pair = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.*.string }, 0);
                            try list.append(arena, pair.ptr);
                        }
                        env_pairs = list.items;
                    }
                }
            }
        } else |_| {}
    }

    return .{
        .argv = argv_ptrs[0..items.len],
        .cwd = cwd,
        .stdin_mode = stdin_mode,
        .stdout_mode = stdout_mode,
        .stderr_mode = stderr_mode,
        .detached = detached,
        .env_pairs = env_pairs,
        .extra_fds = extra_fds_list.items,
    };
}

fn spawnAsyncNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv_json = valueToUtf8(arena, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    const opts_json = if (argc >= 2 and argv[1] != null) (valueToUtf8(arena, cx, argv[1]) orelse "{}") else "{}";

    const spec = parseArgvAndEnv(arena, argv_json, opts_json) catch return api.JSValueMakeNull(cx);

    var stdin_pipe = [2]c_int{ -1, -1 };
    var stdout_pipe = [2]c_int{ -1, -1 };
    var stderr_pipe = [2]c_int{ -1, -1 };

    const pipe_stdin = std.mem.eql(u8, spec.stdin_mode, "pipe");
    const pipe_stdout = std.mem.eql(u8, spec.stdout_mode, "pipe");
    const pipe_stderr = std.mem.eql(u8, spec.stderr_mode, "pipe");

    if (pipe_stdin and c.pipe(&stdin_pipe) != 0) return api.JSValueMakeNull(cx);
    if (pipe_stdin) {
        _ = c.fcntl(stdin_pipe[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(stdin_pipe[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }
    if (pipe_stdout and c.pipe(&stdout_pipe) != 0) {
        if (stdin_pipe[0] >= 0) {
            _ = c.close(stdin_pipe[0]);
            _ = c.close(stdin_pipe[1]);
        }
        return api.JSValueMakeNull(cx);
    }
    if (pipe_stdout) {
        _ = c.fcntl(stdout_pipe[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(stdout_pipe[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }
    if (pipe_stderr and c.pipe(&stderr_pipe) != 0) {
        if (stdin_pipe[0] >= 0) {
            _ = c.close(stdin_pipe[0]);
            _ = c.close(stdin_pipe[1]);
        }
        if (stdout_pipe[0] >= 0) {
            _ = c.close(stdout_pipe[0]);
            _ = c.close(stdout_pipe[1]);
        }
        return api.JSValueMakeNull(cx);
    }
    if (pipe_stderr) {
        _ = c.fcntl(stderr_pipe[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(stderr_pipe[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }

    // Build null-terminated argv array
    const c_argv = arena.allocSentinel(?[*:0]const u8, spec.argv.len, null) catch return api.JSValueMakeNull(cx);
    for (spec.argv, 0..) |p, i| c_argv[i] = p;

    // CLOEXEC exec-error pipe so chdir/execvp failures report real POSIX errno
    // (ENOENT/EACCES/ENOTDIR) to the parent instead of looking like exit(127).
    var exec_err_pipe = [2]c_int{ -1, -1 };
    const has_err_pipe = c.pipe(&exec_err_pipe) == 0;
    if (has_err_pipe) {
        _ = c.fcntl(exec_err_pipe[0], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        _ = c.fcntl(exec_err_pipe[1], c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    }

    const pid = c.fork();
    if (pid < 0) {
        if (has_err_pipe) {
            _ = c.close(exec_err_pipe[0]);
            _ = c.close(exec_err_pipe[1]);
        }
        if (stdin_pipe[0] >= 0) {
            _ = c.close(stdin_pipe[0]);
            _ = c.close(stdin_pipe[1]);
        }
        if (stdout_pipe[0] >= 0) {
            _ = c.close(stdout_pipe[0]);
            _ = c.close(stdout_pipe[1]);
        }
        if (stderr_pipe[0] >= 0) {
            _ = c.close(stderr_pipe[0]);
            _ = c.close(stderr_pipe[1]);
        }
        return api.JSValueMakeNull(cx);
    }

    if (pid == 0) {
        // Child process
        if (has_err_pipe) _ = c.close(exec_err_pipe[0]);
        if (spec.detached) _ = c.setsid();
        var dft = c.Sigaction{ .handler = .{ .handler = c.SIG.DFL }, .mask = emptySigset(), .flags = 0 };
        _ = c.sigaction(c.SIG.PIPE, &dft, null);
        _ = c.sigaction(c.SIG.INT, &dft, null);
        _ = c.sigaction(c.SIG.TERM, &dft, null);
        _ = c.sigaction(c.SIG.HUP, &dft, null);

        if (pipe_stdin) {
            _ = c.dup2(stdin_pipe[0], 0);
            _ = c.close(stdin_pipe[0]);
            _ = c.close(stdin_pipe[1]);
        } else if (std.mem.eql(u8, spec.stdin_mode, "ignore")) {
            const devnull = c.open("/dev/null", .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
            if (devnull >= 0) {
                _ = c.dup2(devnull, 0);
                _ = c.close(devnull);
            }
        } else {
            _ = c.fcntl(0, c.F.SETFD, @as(c_int, 0));
        }
        if (pipe_stdout) {
            _ = c.dup2(stdout_pipe[1], 1);
            _ = c.close(stdout_pipe[0]);
            _ = c.close(stdout_pipe[1]);
        } else if (std.mem.eql(u8, spec.stdout_mode, "ignore")) {
            const devnull = c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
            if (devnull >= 0) {
                _ = c.dup2(devnull, 1);
                _ = c.close(devnull);
            }
        } else {
            _ = c.fcntl(1, c.F.SETFD, @as(c_int, 0));
        }
        if (pipe_stderr) {
            _ = c.dup2(stderr_pipe[1], 2);
            _ = c.close(stderr_pipe[0]);
            _ = c.close(stderr_pipe[1]);
        } else if (std.mem.eql(u8, spec.stderr_mode, "ignore")) {
            const devnull = c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(c_uint, 0));
            if (devnull >= 0) {
                _ = c.dup2(devnull, 2);
                _ = c.close(devnull);
            }
        } else {
            _ = c.fcntl(2, c.F.SETFD, @as(c_int, 0));
        }
        for (spec.extra_fds) |ef| {
            if (ef.target >= 0 and ef.src >= 0) {
                if (ef.src != ef.target) {
                    _ = c.dup2(ef.src, ef.target);
                } else {
                    _ = c.fcntl(ef.target, c.F.SETFD, @as(c_int, 0));
                }
            }
        }

        if (spec.cwd) |cwd_z| {
            if (c.chdir(cwd_z.ptr) != 0) {
                if (has_err_pipe) {
                    const e: i32 = @intFromEnum(std.posix.errno(-1));
                    _ = c.write(exec_err_pipe[1], @ptrCast(&e), @sizeOf(i32));
                }
                c._exit(127);
            }
        }
        if (spec.env_pairs) |pairs| {
            const c_env = arena.allocSentinel(?[*:0]const u8, pairs.len, null) catch c._exit(127);
            for (pairs, 0..) |p, i| c_env[i] = p;
            c.environ = @ptrCast(c_env.ptr);
        }
        _ = execvp(spec.argv[0], c_argv.ptr);
        if (has_err_pipe) {
            const e: i32 = @intFromEnum(std.posix.errno(-1));
            _ = c.write(exec_err_pipe[1], @ptrCast(&e), @sizeOf(i32));
        }
        c._exit(127);
    }

    // Parent process: check exec-error pipe before exposing child handles
    if (has_err_pipe) {
        _ = c.close(exec_err_pipe[1]);
        var exec_errno: i32 = 0;
        var got_bytes: usize = 0;
        const dst = std.mem.asBytes(&exec_errno);
        while (got_bytes < dst.len) {
            const nr = c.read(exec_err_pipe[0], dst[got_bytes..].ptr, dst.len - got_bytes);
            if (nr > 0) {
                got_bytes += @intCast(nr);
            } else if (nr < 0 and std.posix.errno(nr) == .INTR) {
                continue;
            } else {
                break;
            }
        }
        _ = c.close(exec_err_pipe[0]);
        if (got_bytes == dst.len and exec_errno != 0) {
            var st: c_int = 0;
            _ = c.waitpid(pid, &st, 0);
            if (pipe_stdin) {
                _ = c.close(stdin_pipe[0]);
                _ = c.close(stdin_pipe[1]);
            }
            if (pipe_stdout) {
                _ = c.close(stdout_pipe[0]);
                _ = c.close(stdout_pipe[1]);
            }
            if (pipe_stderr) {
                _ = c.close(stderr_pipe[0]);
                _ = c.close(stderr_pipe[1]);
            }
            const err_obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
            const ETag = @typeInfo(std.posix.E).@"enum".tag_type;
            const posix_e: std.posix.E = @enumFromInt(@as(ETag, @intCast(@max(0, exec_errno))));
            setObjProp(cx, err_obj, "error", makeJsString(cx, errnoName(posix_e)));
            setObjProp(cx, err_obj, "errno", api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(exec_errno))));
            return @ptrCast(err_obj);
        }
    }

    // Parent process
    var parent_stdin: c_int = -1;
    var parent_stdout: c_int = -1;
    var parent_stderr: c_int = -1;
    const host_opt = currentHost(cx);
    if (pipe_stdin) {
        _ = c.close(stdin_pipe[0]);
        setNonBlocking(stdin_pipe[1]);
        parent_stdin = if (host_opt) |host| host.allocPipeHandle(stdin_pipe[1]) else stdin_pipe[1];
    }
    if (pipe_stdout) {
        _ = c.close(stdout_pipe[1]);
        setNonBlocking(stdout_pipe[0]);
        if (host_opt) |host| {
            host.registerPipeFd(stdout_pipe[0]);
            parent_stdout = host.allocPipeHandle(stdout_pipe[0]);
        } else {
            parent_stdout = stdout_pipe[0];
        }
    }
    if (pipe_stderr) {
        _ = c.close(stderr_pipe[1]);
        setNonBlocking(stderr_pipe[0]);
        if (host_opt) |host| {
            host.registerPipeFd(stderr_pipe[0]);
            parent_stderr = host.allocPipeHandle(stderr_pipe[0]);
        } else {
            parent_stderr = stderr_pipe[0];
        }
    }

    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    setObjProp(cx, obj, "pid", api.JSValueMakeNumber(cx, @floatFromInt(pid)));
    setObjProp(cx, obj, "stdinFd", api.JSValueMakeNumber(cx, @floatFromInt(parent_stdin)));
    setObjProp(cx, obj, "stdoutFd", api.JSValueMakeNumber(cx, @floatFromInt(parent_stdout)));
    setObjProp(cx, obj, "stderrFd", api.JSValueMakeNumber(cx, @floatFromInt(parent_stderr)));
    return @ptrCast(obj);
}

fn spawnDetachedNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv_json = valueToUtf8(arena, cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    const opts_json = if (argc >= 2 and argv[1] != null) (valueToUtf8(arena, cx, argv[1]) orelse "{}") else "{}";
    const spec = parseArgvAndEnv(arena, argv_json, opts_json) catch return api.JSValueMakeNumber(cx, -1);

    const c_argv = arena.allocSentinel(?[*:0]const u8, spec.argv.len, null) catch return api.JSValueMakeNumber(cx, -1);
    for (spec.argv, 0..) |p, i| c_argv[i] = p;

    var pid_pipe = [2]c_int{ -1, -1 };
    if (c.pipe(&pid_pipe) != 0) return api.JSValueMakeNumber(cx, -1);

    const pid1 = c.fork();
    if (pid1 < 0) {
        _ = c.close(pid_pipe[0]);
        _ = c.close(pid_pipe[1]);
        return api.JSValueMakeNumber(cx, -1);
    }
    if (pid1 == 0) {
        _ = c.close(pid_pipe[0]);
        _ = c.setsid();
        const pid2 = c.fork();
        if (pid2 < 0) {
            _ = c.close(pid_pipe[1]);
            c._exit(1);
        }
        if (pid2 > 0) {
            var pval: i32 = @intCast(pid2);
            _ = c.write(pid_pipe[1], @ptrCast(&pval), @sizeOf(i32));
            _ = c.close(pid_pipe[1]);
            c._exit(0);
        }
        _ = c.close(pid_pipe[1]);
        var dft = c.Sigaction{ .handler = .{ .handler = c.SIG.DFL }, .mask = emptySigset(), .flags = 0 };
        _ = c.sigaction(c.SIG.PIPE, &dft, null);
        _ = c.sigaction(c.SIG.INT, &dft, null);
        _ = c.sigaction(c.SIG.TERM, &dft, null);
        _ = c.sigaction(c.SIG.HUP, &dft, null);

        const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c_uint, 0));
        if (devnull >= 0) {
            _ = c.dup2(devnull, 0);
            _ = c.dup2(devnull, 1);
            _ = c.dup2(devnull, 2);
            if (devnull > 2) _ = c.close(devnull);
        }
        if (spec.cwd) |cwd_z| _ = c.chdir(cwd_z.ptr);
        if (spec.env_pairs) |pairs| {
            const c_env = arena.allocSentinel(?[*:0]const u8, pairs.len, null) catch c._exit(127);
            for (pairs, 0..) |p, i| c_env[i] = p;
            c.environ = @ptrCast(c_env.ptr);
        }
        _ = execvp(spec.argv[0], c_argv.ptr);
        c._exit(127);
    }

    _ = c.close(pid_pipe[1]);
    var child_pid: i32 = -1;
    _ = c.read(pid_pipe[0], @ptrCast(&child_pid), @sizeOf(i32));
    _ = c.close(pid_pipe[0]);
    var status: c_int = 0;
    _ = c.waitpid(pid1, &status, 0);
    return api.JSValueMakeNumber(cx, @floatFromInt(child_pid));
}

fn waitpidNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const pid: c.pid_t = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const nohang = argc >= 2 and argv[1] != null and api.JSValueToBoolean(cx, argv[1]);
    var status: c_int = 0;
    const flags: c_int = if (nohang) c.W.NOHANG else 0;
    const rc = c.waitpid(pid, &status, flags);
    if (rc == 0) return api.JSValueMakeNull(cx); // still running
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    if (rc < 0) {
        setObjProp(cx, obj, "done", api.JSValueMakeBoolean(cx, true));
        setObjProp(cx, obj, "exitCode", api.JSValueMakeNumber(cx, 0));
        return @ptrCast(obj);
    }
    setObjProp(cx, obj, "done", api.JSValueMakeBoolean(cx, true));
    const ustatus: u32 = @bitCast(status);
    if (c.W.IFEXITED(ustatus)) {
        setObjProp(cx, obj, "exitCode", api.JSValueMakeNumber(cx, @floatFromInt(c.W.EXITSTATUS(ustatus))));
        setObjProp(cx, obj, "signalNumber", api.JSValueMakeNull(cx));
    } else if (c.W.IFSIGNALED(ustatus)) {
        const sig = c.W.TERMSIG(ustatus);
        setObjProp(cx, obj, "exitCode", api.JSValueMakeNull(cx));
        setObjProp(cx, obj, "signalNumber", api.JSValueMakeNumber(cx, @floatFromInt(@intFromEnum(sig))));
    } else {
        setObjProp(cx, obj, "exitCode", api.JSValueMakeNumber(cx, 1));
    }
    return @ptrCast(obj);
}

fn killNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const pid: c.pid_t = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const sig: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[1], null));
    const rc = c.kill(pid, @enumFromInt(sig));
    if (rc == 0) return api.JSValueMakeNumber(cx, 0);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(std.posix.errno(rc)))));
}

fn fdReadIntoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 4) return api.JSValueMakeNumber(cx, -2);
    const raw_fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const fd: c_int = if (currentHost(cx)) |host| host.resolvePipeHandle(raw_fd) else raw_fd;
    if (fd < 0) return api.JSValueMakeNumber(cx, -2);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -2);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    const to_read = @min(len, slice.len - off);
    const n = c.read(fd, slice.ptr + off, to_read);
    if (n >= 0) return api.JSValueMakeNumber(cx, @floatFromInt(n));
    const err = std.posix.errno(n);
    if (err == .AGAIN or err == .INTR) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, -2);
}

fn fdWriteFromNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 4) return api.JSValueMakeNumber(cx, -1);
    const raw_fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const fd: c_int = if (currentHost(cx)) |host| host.resolvePipeHandle(raw_fd) else raw_fd;
    if (fd < 0) return api.JSValueMakeNumber(cx, -2);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    const to_write = @min(len, slice.len - off);
    const n = c.write(fd, slice.ptr + off, to_write);
    if (n >= 0) return api.JSValueMakeNumber(cx, @floatFromInt(n));
    const err = std.posix.errno(n);
    if (err == .AGAIN or err == .INTR) return api.JSValueMakeNumber(cx, -1);
    return api.JSValueMakeNumber(cx, -2);
}

fn fdCloseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);
    const raw_fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    if (raw_fd >= 0) {
        if (currentHost(cx)) |host| {
            host.closePipeHandle(raw_fd);
        } else {
            _ = c.close(raw_fd);
        }
    }
    return api.JSValueMakeNumber(cx, 0);
}

fn takeSignalsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const bits = g_pending_signals.fetchAnd(~USER_SIG_MASK, .acq_rel) & USER_SIG_MASK;
    return api.JSValueMakeNumber(cx, @floatFromInt(bits));
}

fn setSignalMaskNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc >= 1 and api.JSValueIsNumber(cx, argv[0])) {
        const num = api.JSValueToNumber(cx, argv[0], null);
        if (std.math.isFinite(num) and num >= 0) {
            const mask: u32 = @as(u32, @intFromFloat(@min(num, 255.0))) & USER_SIG_MASK;
            g_trapped_signal_mask.store(mask, .release);
            updatePosixSignalHandlers();
        }
    }
    return api.JSValueMakeUndefined(cx);
}

fn gcRequestNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| {
        host.gc_requested = true;
        host.had_explicit_gc = true;
    }
    return api.JSValueMakeUndefined(cx);
}

// ---------------------------------------------------------------------------
// Native Callbacks — Zero-copy FS, OS, Process
// ---------------------------------------------------------------------------

fn fsReadIntoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    defer allocator.free(path_z);
    const file_off: c.off_t = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[1], null)));
    const slice = getTypedArraySlice(cx, argv[2]) orelse return api.JSValueMakeNumber(cx, -1);
    const target_off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const req_len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[4], null)));
    if (target_off >= slice.len or req_len == 0) return api.JSValueMakeNumber(cx, 0);
    const max_len = @min(req_len, slice.len - target_off);

    const fd = c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return makeJsString(cx, errnoName(std.posix.errno(fd)));
    defer _ = c.close(fd);

    var total: usize = 0;
    while (total < max_len) {
        const n = c.pread(fd, slice.ptr + target_off + total, max_len - total, file_off + @as(c.off_t, @intCast(total)));
        if (n < 0) {
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            if (total == 0) return makeJsString(cx, errnoName(err));
            break;
        }
        if (n == 0) break;
        total += @intCast(n);
    }
    return api.JSValueMakeNumber(cx, @floatFromInt(total));
}

/// Args: (hostname, family, flags). Starts a name lookup on another thread.
fn dnsStartNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return dns.start(ctx orelse return null, argc, argv, wakeEventLoop);
}

/// Args: (id). What that lookup found, or undefined while it is still running.
fn dnsTakeNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    return dns.take(cx, @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[0], null))));
}

/// The size of a regular file. Null for anything else, and for a file
/// that says it is empty: those in /proc do, and still have text to read.
fn regularFileSize(path: [*:0]const u8) ?usize {
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        if (c.statx(c.AT.FDCWD, path, 0, .{ .TYPE = true, .SIZE = true }, &stx) != 0) return null;
        if ((stx.mode & c.S.IFMT) != c.S.IFREG or stx.size == 0) return null;
        return std.math.cast(usize, stx.size);
    }
    var st: c.Stat = undefined;
    if (c.fstatat(c.AT.FDCWD, path, &st, 0) != 0) return null;
    if ((st.mode & c.S.IFMT) != c.S.IFREG or st.size <= 0) return null;
    return std.math.cast(usize, st.size);
}

/// A regular file's text, read in one call. Null when the caller has to read
/// it step by step: to say what went wrong, or because it is not plain UTF-8.
fn fsReadTextNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    return readText(cx, if (argc < 1) null else argv[0]) orelse api.JSValueMakeNull(cx);
}

fn readText(cx: *JSContextRef, path: ?*JSValue) ?*JSValue {
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, path) orelse return null;
    defer allocator.free(path_z);
    // Opening would stop at the NUL, which may name another file.
    if (std.mem.findScalar(u8, path_z, 0) != null) return null;

    // Before opening it: a pipe's writer would see its reader come and go.
    const size = regularFileSize(path_z.ptr) orelse return null;
    const fd = c.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return null;
    defer _ = c.close(fd);

    const text = allocator.allocSentinel(u8, size, 0) catch return null;
    defer allocator.free(text);
    var total: usize = 0;
    while (total < size) {
        const n = c.read(fd, text.ptr + total, size - total);
        if (n < 0 and std.posix.errno(n) == .INTR) continue;
        // Cut short while it was read.
        if (n <= 0) return null;
        total += @intCast(n);
    }
    return buffer_native.stringFromUtf8(cx, text);
}

fn fsWriteFromNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return api.JSValueMakeNumber(cx, -1);
    defer allocator.free(path_z);
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const src_off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const req_len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const append_mode = api.JSValueToBoolean(cx, argv[4]);

    const flags: c.O = if (append_mode)
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }
    else
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = c.open(path_z.ptr, flags, @as(c_uint, 0o666));
    if (fd < 0) return makeJsString(cx, errnoName(std.posix.errno(fd)));
    defer _ = c.close(fd);

    if (src_off >= slice.len or req_len == 0) return api.JSValueMakeNumber(cx, 0);
    const to_write = @min(req_len, slice.len - src_off);
    if (!writeAllFd(fd, slice[src_off .. src_off + to_write])) {
        const err = std.posix.errno(-1);
        return makeJsString(cx, errnoName(err));
    }
    return api.JSValueMakeNumber(cx, @floatFromInt(to_write));
}

fn fsOpendirCheckNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(path_z);

    if (c.opendir(path_z.ptr)) |dir| {
        _ = c.closedir(dir);
        return api.JSValueMakeNull(cx);
    }
    const err = std.posix.errno(-1);
    return makeJsString(cx, errnoName(err));
}

fn fsStatfsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(path_z);

    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    if (comptime builtin.os.tag == .macos) {
        var st: DarwinStatfs = undefined;
        if (_darwin_ns.statfs(path_z.ptr, &st) != 0) return api.JSValueMakeNull(cx);
        setObjProp(cx, obj, "type", api.JSValueMakeNumber(cx, @floatFromInt(st.f_type)));
        setObjProp(cx, obj, "bsize", api.JSValueMakeNumber(cx, @floatFromInt(st.f_bsize)));
        setObjProp(cx, obj, "blocks", api.JSValueMakeNumber(cx, @floatFromInt(st.f_blocks)));
        setObjProp(cx, obj, "bfree", api.JSValueMakeNumber(cx, @floatFromInt(st.f_bfree)));
        setObjProp(cx, obj, "bavail", api.JSValueMakeNumber(cx, @floatFromInt(st.f_bavail)));
        setObjProp(cx, obj, "files", api.JSValueMakeNumber(cx, @floatFromInt(st.f_files)));
        setObjProp(cx, obj, "ffree", api.JSValueMakeNumber(cx, @floatFromInt(st.f_ffree)));
        return @ptrCast(obj);
    } else {
        var st: LinuxStatvfs = undefined;
        if (statvfs(path_z.ptr, &st) != 0) return api.JSValueMakeNull(cx);
        const bsize = if (st.f_frsize != 0) st.f_frsize else st.f_bsize;
        setObjProp(cx, obj, "type", api.JSValueMakeNumber(cx, 0));
        setObjProp(cx, obj, "bsize", api.JSValueMakeNumber(cx, @floatFromInt(bsize)));
        setObjProp(cx, obj, "blocks", api.JSValueMakeNumber(cx, @floatFromInt(st.f_blocks)));
        setObjProp(cx, obj, "bfree", api.JSValueMakeNumber(cx, @floatFromInt(st.f_bfree)));
        setObjProp(cx, obj, "bavail", api.JSValueMakeNumber(cx, @floatFromInt(st.f_bavail)));
        setObjProp(cx, obj, "files", api.JSValueMakeNumber(cx, @floatFromInt(st.f_files)));
        setObjProp(cx, obj, "ffree", api.JSValueMakeNumber(cx, @floatFromInt(st.f_ffree)));
        return @ptrCast(obj);
    }
}

fn fsRmdirNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(path_z);
    const rc = c.rmdir(path_z.ptr);
    if (rc == 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
}

fn fsTruncateNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(path_z);
    const len: c.off_t = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[1], null)));
    const fd = c.open(path_z.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return makeJsString(cx, errnoName(std.posix.errno(fd)));
    defer _ = c.close(fd);
    const rc = c.ftruncate(fd, len);
    if (rc == 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
}

fn fsSymlinkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const target_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(target_z);
    const path_z = valueToUtf8Z(allocator, cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(path_z);
    const rc = symlink(target_z.ptr, path_z.ptr);
    if (rc == 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
}

fn fsReadlinkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(path_z);
    var buf: [4096]u8 = undefined;
    const n = c.readlink(path_z.ptr, &buf, buf.len);
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    if (n < 0) {
        setObjProp(cx, obj, "error", makeJsString(cx, errnoName(std.posix.errno(n))));
    } else {
        setObjProp(cx, obj, "target", makeJsString(cx, buf[0..@intCast(n)]));
    }
    return @ptrCast(obj);
}

fn fsLinkNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const old_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(old_z);
    const new_z = valueToUtf8Z(allocator, cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(new_z);
    const rc = link(old_z.ptr, new_z.ptr);
    if (rc == 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
}

fn fsUtimesNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(path_z);
    const atime = api.JSValueToNumber(cx, argv[1], null);
    const mtime = api.JSValueToNumber(cx, argv[2], null);
    const times = [2]TimevalC{
        .{ .tv_sec = @intFromFloat(@floor(atime)), .tv_usec = @intFromFloat((atime - @floor(atime)) * 1_000_000.0) },
        .{ .tv_sec = @intFromFloat(@floor(mtime)), .tv_usec = @intFromFloat((mtime - @floor(mtime)) * 1_000_000.0) },
    };
    const rc = utimes(path_z.ptr, &times);
    if (rc == 0) return api.JSValueMakeNull(cx);
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
}

fn fsFdOpenNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const path_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(path_z);
    const perm: c_uint = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));

    var flags: c.O = .{ .CLOEXEC = true };
    if (api.JSValueIsNumber(cx, argv[1])) {
        const num = api.JSValueToNumber(cx, argv[1], null);
        if (std.math.isFinite(num) and num >= 0 and num <= @as(f64, @floatFromInt(std.math.maxInt(u32)))) {
            const raw_u32: u32 = @intFromFloat(@trunc(num));
            flags = @bitCast(raw_u32);
            flags.CLOEXEC = true;
        }
    } else {
        const mode_str = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeNull(cx);
        defer allocator.free(mode_str);
        if (std.mem.eql(u8, mode_str, "r") or std.mem.eql(u8, mode_str, "rs")) {
            flags.ACCMODE = .RDONLY;
        } else if (std.mem.eql(u8, mode_str, "r+") or std.mem.eql(u8, mode_str, "rs+")) {
            flags.ACCMODE = .RDWR;
        } else if (std.mem.eql(u8, mode_str, "w")) {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        } else if (std.mem.eql(u8, mode_str, "wx")) {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.EXCL = true;
            flags.TRUNC = true;
        } else if (std.mem.eql(u8, mode_str, "w+")) {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.TRUNC = true;
        } else if (std.mem.eql(u8, mode_str, "a")) {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.APPEND = true;
        } else if (std.mem.eql(u8, mode_str, "a+")) {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
            flags.APPEND = true;
        } else {
            flags.ACCMODE = .RDONLY;
        }
    }

    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    const fd = c.open(path_z.ptr, flags, if (perm == 0) @as(c_uint, 0o666) else perm);
    if (fd < 0) {
        setObjProp(cx, obj, "error", makeJsString(cx, errnoName(std.posix.errno(fd))));
    } else {
        setObjProp(cx, obj, "fd", api.JSValueMakeNumber(cx, @floatFromInt(fd)));
    }
    return @ptrCast(obj);
}

fn fsFdPreadNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const has_pos = argv[4] != null and !api.JSValueIsNull(cx, argv[4]) and !api.JSValueIsUndefined(cx, argv[4]);
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    const to_read = @min(len, slice.len - off);
    const n = if (has_pos)
        c.pread(fd, slice.ptr + off, to_read, @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[4], null))))
    else
        c.read(fd, slice.ptr + off, to_read);
    if (n < 0) return makeJsString(cx, errnoName(std.posix.errno(n)));
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn fsFdPwriteNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 5) return api.JSValueMakeNumber(cx, -1);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeNumber(cx, -1);
    const off: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    const len: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[3], null)));
    const has_pos = argv[4] != null and !api.JSValueIsNull(cx, argv[4]) and !api.JSValueIsUndefined(cx, argv[4]);
    if (off >= slice.len or len == 0) return api.JSValueMakeNumber(cx, 0);
    const to_write = @min(len, slice.len - off);
    const n = if (has_pos)
        c.pwrite(fd, slice.ptr + off, to_write, @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[4], null))))
    else
        c.write(fd, slice.ptr + off, to_write);
    if (n < 0) return makeJsString(cx, errnoName(std.posix.errno(n)));
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn fsFdFstatNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    if (comptime builtin.os.tag == .linux) {
        var stx: std.os.linux.Statx = undefined;
        const fields: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .INO = true, .UID = true, .GID = true, .SIZE = true, .MTIME = true };
        if (c.statx(fd, "", c.AT.EMPTY_PATH, fields, &stx) != 0) return api.JSValueMakeNull(cx);
        setObjProp(cx, obj, "size", api.JSValueMakeNumber(cx, @floatFromInt(stx.size)));
        setObjProp(cx, obj, "mode", api.JSValueMakeNumber(cx, @floatFromInt(stx.mode)));
        setObjProp(cx, obj, "ino", api.JSValueMakeNumber(cx, @floatFromInt(stx.ino)));
        setObjProp(cx, obj, "uid", api.JSValueMakeNumber(cx, @floatFromInt(stx.uid)));
        setObjProp(cx, obj, "gid", api.JSValueMakeNumber(cx, @floatFromInt(stx.gid)));
        const mtime_ms = @as(f64, @floatFromInt(stx.mtime.sec)) * 1000.0 + @as(f64, @floatFromInt(stx.mtime.nsec)) / 1_000_000.0;
        setObjProp(cx, obj, "mtimeMs", api.JSValueMakeNumber(cx, mtime_ms));
        const is_file = (stx.mode & c.S.IFMT) == c.S.IFREG;
        const is_dir = (stx.mode & c.S.IFMT) == c.S.IFDIR;
        const is_link = (stx.mode & c.S.IFMT) == c.S.IFLNK;
        setObjProp(cx, obj, "isFile", api.JSValueMakeBoolean(cx, is_file));
        setObjProp(cx, obj, "isDir", api.JSValueMakeBoolean(cx, is_dir));
        setObjProp(cx, obj, "isLink", api.JSValueMakeBoolean(cx, is_link));
    } else {
        var st: c.Stat = undefined;
        if (c.fstat(fd, &st) != 0) return api.JSValueMakeNull(cx);
        setObjProp(cx, obj, "size", api.JSValueMakeNumber(cx, @floatFromInt(@max(0, st.size))));
        setObjProp(cx, obj, "mode", api.JSValueMakeNumber(cx, @floatFromInt(st.mode)));
        setObjProp(cx, obj, "ino", api.JSValueMakeNumber(cx, @floatFromInt(st.ino)));
        setObjProp(cx, obj, "uid", api.JSValueMakeNumber(cx, @floatFromInt(st.uid)));
        setObjProp(cx, obj, "gid", api.JSValueMakeNumber(cx, @floatFromInt(st.gid)));
        const mtime_ts = st.mtime();
        const mtime_ms = @as(f64, @floatFromInt(mtime_ts.sec)) * 1000.0 + @as(f64, @floatFromInt(mtime_ts.nsec)) / 1_000_000.0;
        setObjProp(cx, obj, "mtimeMs", api.JSValueMakeNumber(cx, mtime_ms));
        const is_file = (st.mode & c.S.IFMT) == c.S.IFREG;
        const is_dir = (st.mode & c.S.IFMT) == c.S.IFDIR;
        const is_link = (st.mode & c.S.IFMT) == c.S.IFLNK;
        setObjProp(cx, obj, "isFile", api.JSValueMakeBoolean(cx, is_file));
        setObjProp(cx, obj, "isDir", api.JSValueMakeBoolean(cx, is_dir));
        setObjProp(cx, obj, "isLink", api.JSValueMakeBoolean(cx, is_link));
    }
    return @ptrCast(obj);
}

fn fsFdFsyncNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    return api.JSValueMakeNumber(cx, @floatFromInt(c.fsync(fd)));
}

fn fsFdFtruncateNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const len: c.off_t = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[1], null)));
    return api.JSValueMakeNumber(cx, @floatFromInt(c.ftruncate(fd, len)));
}

fn osSysinfoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);

    var host_buf: [256]u8 = @splat(0);
    const hostname: []const u8 = if (gethostname(&host_buf, host_buf.len - 1) == 0)
        std.mem.sliceTo(&host_buf, 0)
    else
        "localhost";
    setObjProp(cx, obj, "hostname", makeJsString(cx, hostname));

    var totalmem: u64 = 0;
    var freemem: u64 = 0;
    var uptime: f64 = 0;
    var ver_buf: [256]u8 = @splat(0);
    var version_str: []const u8 = "";

    if (comptime builtin.os.tag == .macos) {
        var mem_len: usize = @sizeOf(u64);
        _ = _darwin_ns.sysctlbyname("hw.memsize", &totalmem, &mem_len, null, 0);

        // HOST_VM_INFO64 = 4, HOST_VM_INFO64_COUNT = 38 (in natural_t/u32 words).
        // vm_statistics64 layout: [0]=free_count (already includes speculative),
        // [1]=active_count, [2]=inactive_count, [3]=wire_count, [4..5]=zero_fill_count (u64!).
        // Match libuv's uv_get_free_memory() on macOS: (free_count + inactive_count) * page_size.
        var vm_info: [40]u32 = @splat(0);
        var vm_count: u32 = 38;
        if (_darwin_ns.host_statistics64(_darwin_ns.mach_host_self(), 4, &vm_info, &vm_count) == 0) {
            const page_size: u64 = @intCast(@max(4096, _darwin_ns.getpagesize()));
            const free_pages: u64 = @as(u64, vm_info[0]) + @as(u64, vm_info[2]);
            freemem = if (totalmem > 0) @min(free_pages * page_size, totalmem) else free_pages * page_size;
        }

        const Timeval = extern struct { tv_sec: i64, tv_usec: i32 };
        var boot: Timeval = .{ .tv_sec = 0, .tv_usec = 0 };
        var boot_len: usize = @sizeOf(Timeval);
        if (_darwin_ns.sysctlbyname("kern.boottime", &boot, &boot_len, null, 0) == 0 and boot.tv_sec > 0) {
            var now_ts: c.timespec = .{ .sec = 0, .nsec = 0 };
            if (c.clock_gettime(c.CLOCK.REALTIME, &now_ts) == 0 and now_ts.sec > boot.tv_sec) {
                uptime = @floatFromInt(now_ts.sec - boot.tv_sec);
            }
        }

        var vlen: usize = ver_buf.len - 1;
        if (_darwin_ns.sysctlbyname("kern.version", &ver_buf, &vlen, null, 0) == 0) {
            const full = std.mem.sliceTo(&ver_buf, 0);
            version_str = if (std.mem.indexOfScalar(u8, full, '\n')) |nl| full[0..nl] else full;
        }
    } else if (comptime builtin.os.tag == .linux) {
        // Parse /proc/meminfo for MemTotal and MemAvailable (fallback MemFree).
        const mfd = c.open("/proc/meminfo", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (mfd >= 0) {
            defer _ = c.close(mfd);
            var mbuf: [4096]u8 = undefined;
            const mn = c.read(mfd, &mbuf, mbuf.len);
            if (mn > 0) {
                var mem_free_kb: u64 = 0;
                var mem_avail_kb: u64 = 0;
                var lines = std.mem.splitScalar(u8, mbuf[0..@intCast(mn)], '\n');
                while (lines.next()) |line| {
                    if (std.mem.startsWith(u8, line, "MemTotal:")) {
                        var it = std.mem.tokenizeAny(u8, line["MemTotal:".len..], " \t");
                        if (it.next()) |tok| totalmem = (std.fmt.parseInt(u64, tok, 10) catch 0) * 1024;
                    } else if (std.mem.startsWith(u8, line, "MemAvailable:")) {
                        var it = std.mem.tokenizeAny(u8, line["MemAvailable:".len..], " \t");
                        if (it.next()) |tok| mem_avail_kb = std.fmt.parseInt(u64, tok, 10) catch 0;
                    } else if (std.mem.startsWith(u8, line, "MemFree:")) {
                        var it = std.mem.tokenizeAny(u8, line["MemFree:".len..], " \t");
                        if (it.next()) |tok| mem_free_kb = std.fmt.parseInt(u64, tok, 10) catch 0;
                    }
                }
                freemem = (if (mem_avail_kb > 0) mem_avail_kb else mem_free_kb) * 1024;
            }
        }
        // Parse /proc/uptime ("<seconds>.<centis> <idle>\n").
        const ufd = c.open("/proc/uptime", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (ufd >= 0) {
            defer _ = c.close(ufd);
            var ubuf: [128]u8 = undefined;
            const un = c.read(ufd, &ubuf, ubuf.len);
            if (un > 0) {
                var it = std.mem.tokenizeAny(u8, ubuf[0..@intCast(un)], " \t\r\n");
                if (it.next()) |tok| uptime = std.fmt.parseFloat(f64, tok) catch 0;
            }
        }
        // Read /proc/version first line.
        const vfd = c.open("/proc/version", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (vfd >= 0) {
            defer _ = c.close(vfd);
            const vn = c.read(vfd, &ver_buf, ver_buf.len - 1);
            if (vn > 0) {
                const raw = ver_buf[0..@intCast(vn)];
                version_str = std.mem.trimEnd(u8, raw, "\r\n");
            }
        }
    }

    setObjProp(cx, obj, "totalmem", api.JSValueMakeNumber(cx, @floatFromInt(totalmem)));
    setObjProp(cx, obj, "freemem", api.JSValueMakeNumber(cx, @floatFromInt(freemem)));
    setObjProp(cx, obj, "uptime", api.JSValueMakeNumber(cx, uptime));
    setObjProp(cx, obj, "type", makeJsString(cx, if (builtin.os.tag == .macos) "Darwin" else "Linux"));
    setObjProp(cx, obj, "machine", makeJsString(cx, @tagName(builtin.cpu.arch)));
    setObjProp(cx, obj, "version", makeJsString(cx, version_str));
    return @ptrCast(obj);
}

fn osLoadavgNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    var vals = [3]f64{ 0, 0, 0 };
    _ = getloadavg(&vals, 3);
    const items = [_]?*JSValue{
        api.JSValueMakeNumber(cx, vals[0]),
        api.JSValueMakeNumber(cx, vals[1]),
        api.JSValueMakeNumber(cx, vals[2]),
    };
    const arr = api.JSObjectMakeArray(cx, 3, &items, null) orelse return api.JSValueMakeNull(cx);
    return @ptrCast(arr);
}

fn osNetworkInterfacesNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    var ifap: ?*IfAddrs = null;
    if (getifaddrs(&ifap) != 0 or ifap == null) return makeJsString(cx, "{}");
    defer freeifaddrs(ifap);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(allocator);
    out.append(allocator, '[') catch return makeJsString(cx, "[]");
    var first = true;
    var cur = ifap;
    while (cur) |ifa| : (cur = ifa.ifa_next) {
        const name_ptr = ifa.ifa_name orelse continue;
        const sa = ifa.ifa_addr orelse continue;
        if (sa.family != c.AF.INET) continue;
        const sin: *const c.sockaddr.in = @ptrCast(@alignCast(sa));
        const ip_bytes: [4]u8 = @bitCast(sin.addr);
        var ip_buf: [32]u8 = undefined;
        const ip = std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ ip_bytes[0], ip_bytes[1], ip_bytes[2], ip_bytes[3] }) catch continue;
        const is_internal = ip_bytes[0] == 127;
        const name = std.mem.span(name_ptr);
        if (!first) out.append(allocator, ',') catch continue;
        first = false;
        out.appendSlice(allocator, "{\"name\":") catch continue;
        appendJsonString(allocator, &out, name) catch continue;
        out.appendSlice(allocator, ",\"address\":") catch continue;
        appendJsonString(allocator, &out, ip) catch continue;
        out.appendSlice(allocator, ",\"family\":\"IPv4\",\"internal\":") catch continue;
        out.appendSlice(allocator, if (is_internal) "true}" else "false}") catch continue;
    }
    out.append(allocator, ']') catch return makeJsString(cx, "[]");
    return makeJsString(cx, out.items);
}

fn processPpidNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    return api.JSValueMakeNumber(cx, @floatFromInt(c.getppid()));
}

fn processExecPathNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    var buf: [4096]u8 = undefined;
    if (comptime builtin.os.tag == .macos) {
        var size: u32 = @intCast(buf.len);
        if (_darwin_ns._NSGetExecutablePath(&buf, &size) == 0) {
            const path = std.mem.sliceTo(&buf, 0);
            return makeJsString(cx, path);
        }
    } else if (comptime builtin.os.tag == .linux) {
        const n = c.readlink("/proc/self/exe", &buf, buf.len);
        if (n > 0) return makeJsString(cx, buf[0..@intCast(n)]);
    }
    return makeJsString(cx, "");
}

fn processExecveNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return makeJsString(cx, "EINVAL");
    const allocator = std.heap.smp_allocator;
    const file_z = valueToUtf8Z(allocator, cx, argv[0]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(file_z);
    const args_json = valueToUtf8(allocator, cx, argv[1]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(args_json);
    const env_json = valueToUtf8(allocator, cx, argv[2]) orelse return makeJsString(cx, "EINVAL");
    defer allocator.free(env_json);

    const parsed_args = std.json.parseFromSlice([]const []const u8, allocator, args_json, .{}) catch return makeJsString(cx, "EINVAL");
    defer parsed_args.deinit();
    const parsed_env = std.json.parseFromSlice([]const []const u8, allocator, env_json, .{}) catch return makeJsString(cx, "EINVAL");
    defer parsed_env.deinit();

    var argv_ptrs = allocator.alloc(?[*:0]const u8, parsed_args.value.len + 1) catch return makeJsString(cx, "ENOMEM");
    defer allocator.free(argv_ptrs);
    var owned_args = allocator.alloc([:0]u8, parsed_args.value.len) catch return makeJsString(cx, "ENOMEM");
    var args_filled: usize = 0;
    defer {
        for (owned_args[0..args_filled]) |s| allocator.free(s);
        allocator.free(owned_args);
    }
    for (parsed_args.value, 0..) |a, idx| {
        const z = allocator.dupeSentinel(u8, a, 0) catch return makeJsString(cx, "ENOMEM");
        owned_args[idx] = z;
        argv_ptrs[idx] = z.ptr;
        args_filled = idx + 1;
    }
    argv_ptrs[parsed_args.value.len] = null;

    var envp_ptrs = allocator.alloc(?[*:0]const u8, parsed_env.value.len + 1) catch return makeJsString(cx, "ENOMEM");
    defer allocator.free(envp_ptrs);
    var owned_env = allocator.alloc([:0]u8, parsed_env.value.len) catch return makeJsString(cx, "ENOMEM");
    var env_filled: usize = 0;
    defer {
        for (owned_env[0..env_filled]) |s| allocator.free(s);
        allocator.free(owned_env);
    }
    for (parsed_env.value, 0..) |e, idx| {
        const z = allocator.dupeSentinel(u8, e, 0) catch return makeJsString(cx, "ENOMEM");
        owned_env[idx] = z;
        envp_ptrs[idx] = z.ptr;
        env_filled = idx + 1;
    }
    envp_ptrs[parsed_env.value.len] = null;

    const rc = execve(file_z.ptr, @ptrCast(argv_ptrs.ptr), @ptrCast(envp_ptrs.ptr));
    return makeJsString(cx, errnoName(std.posix.errno(rc)));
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
        const end = limit + needle.len;
        if (std.mem.lastIndexOf(u8, haystack[0..end], needle)) |idx| {
            return api.JSValueMakeNumber(cx, @floatFromInt(idx));
        }
        return api.JSValueMakeNumber(cx, -1);
    } else {
        const start: usize = if (!std.math.isFinite(pos_f) or pos_f <= 0) 0 else @intFromFloat(pos_f);
        if (start + needle.len > haystack.len) return api.JSValueMakeNumber(cx, -1);
        if (std.mem.indexOfPos(u8, haystack, start, needle)) |idx| {
            return api.JSValueMakeNumber(cx, @floatFromInt(idx));
        }
        return api.JSValueMakeNumber(cx, -1);
    }
}

fn hexVal(ch: u16) i32 {
    const b = ch & 0xff;
    if (b >= '0' and b <= '9') return @intCast(b - '0');
    if (b >= 'A' and b <= 'F') return @intCast(b - 'A' + 10);
    if (b >= 'a' and b <= 'f') return @intCast(b - 'a' + 10);
    return -1;
}

/// Native O(N) Buffer.prototype.toString(enc, start, end).
/// Avoids tool_buffer.js's O(N^2) hex-string concatenation loop which turned
/// 100KB-500KB UTF-8/base64/hex conversions into multi-GB GC storms.
/// enc_code: 0=utf8, 1=hex, 2=base64, 3=base64url, 4=ascii, 5=latin1/binary, 6=utf16le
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
            // Fast path: valid UTF-8 with no embedded NUL -> direct C-string copy.
            if (std.mem.indexOfScalar(u8, sub, 0) == null and std.unicode.utf8ValidateSlice(sub)) {
                return makeJsString(cx, sub);
            }
            // Fallback: decode UTF-8 -> UTF-16 with U+FFFD replacement (handles NUL & invalid bytes).
            var u16s: std.ArrayListUnmanaged(u16) = .empty;
            defer u16s.deinit(allocator);
            u16s.ensureTotalCapacity(allocator, sub.len) catch return makeJsString(cx, "");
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
            var stack_u16: [4096]u16 = undefined;
            if (sub.len <= stack_u16.len) {
                for (sub, 0..) |b, idx| stack_u16[idx] = @as(u16, b) & mask;
                const js_s = api.JSStringCreateWithCharacters(&stack_u16, sub.len) orelse return makeJsString(cx, "");
                defer api.JSStringRelease(js_s);
                return api.JSValueMakeString(cx, js_s);
            }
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
            for (0..n_units) |idx| {
                out[idx] = @as(u16, sub[idx * 2]) | (@as(u16, sub[idx * 2 + 1]) << 8);
            }
            const js_s = api.JSStringCreateWithCharacters(out.ptr, out.len) orelse return makeJsString(cx, "");
            defer api.JSStringRelease(js_s);
            return api.JSValueMakeString(cx, js_s);
        },
        else => return makeJsString(cx, ""),
    }
}

/// Native O(N) Buffer.from(str, enc).
fn setBufProtoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc >= 1) {
        if (active) |h| {
            if (h.ctx == cx) {
                if (h.buf_proto) |old| api.JSValueUnprotect(cx, old);
                if (argv[0]) |p| {
                    api.JSValueProtect(cx, p);
                    h.buf_proto = p;
                } else {
                    h.buf_proto = null;
                }
            }
        }
    }
    return api.JSValueMakeUndefined(cx);
}

fn bufAllocPooledNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeJsPooledEmptyBuffer(cx, 0);
    const n_f = api.JSValueToNumber(cx, argv[0], null);
    const len: usize = if (n_f > 0) @intFromFloat(n_f) else 0;
    return makeJsPooledEmptyBuffer(cx, len);
}

/// enc_code: 0=utf8, 1=hex, 2=base64, 3=base64url, 4=ascii, 5=latin1/binary, 6=utf16le
fn bufFromStringNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const as_buffer = argc >= 3 and api.JSValueToBoolean(cx, argv[2]);
    if (argc < 2) return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
    const js_str = api.JSValueToStringCopy(cx, argv[0], null) orelse return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
    defer api.JSStringRelease(js_str);
    const enc_code: i32 = @intFromFloat(api.JSValueToNumber(cx, argv[1], null));
    const len = api.JSStringGetLength(js_str);
    if (len == 0) return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});

    const allocator = std.heap.smp_allocator;
    // UTF-8 straight from the engine: its characters would be a second copy of
    // the text, twice the size, to be turned back one by one. Unpaired surrogates
    // become U+FFFD here too. An engine that refuses them writes nothing.
    if (enc_code == 0) {
        var stack: [512]u8 = undefined;
        const capacity = api.JSStringGetMaximumUTF8CStringSize(js_str);
        const room: []u8 = if (capacity <= stack.len) &stack else allocator.alloc(u8, capacity) catch
            return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
        defer if (capacity > stack.len) allocator.free(room);
        const written = api.JSStringGetUTF8CString(js_str, room.ptr, room.len);
        if (written > 1) return if (as_buffer) makeJsBuffer(cx, room[0 .. written - 1], true) else makeJsUint8Array(cx, room[0 .. written - 1]);
    }

    const chars = api.JSStringGetCharactersPtr(js_str)[0..len];

    switch (enc_code) {
        0 => {
            var out: std.ArrayListUnmanaged(u8) = .empty;
            defer out.deinit(allocator);
            out.ensureTotalCapacity(allocator, len) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var cp: u21 = chars[i];
                if (cp >= 0xD800 and cp <= 0xDBFF) {
                    if (i + 1 < len and chars[i + 1] >= 0xDC00 and chars[i + 1] <= 0xDFFF) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (chars[i + 1] - 0xDC00);
                        i += 1;
                    } else {
                        cp = 0xFFFD;
                    }
                } else if (cp >= 0xDC00 and cp <= 0xDFFF) {
                    cp = 0xFFFD;
                }
                var enc_buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &enc_buf) catch 0;
                out.appendSlice(allocator, enc_buf[0..n]) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
            }
            return if (as_buffer) makeJsBuffer(cx, out.items, true) else makeJsUint8Array(cx, out.items);
        },
        1 => {
            if (len < 2 or hexVal(chars[0]) < 0 or hexVal(chars[1]) < 0) {
                return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
            }
            var out = allocator.alloc(u8, len / 2) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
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
            return if (as_buffer) makeJsBuffer(cx, out[0..n], true) else makeJsUint8Array(cx, out[0..n]);
        },
        2, 3 => {
            var out = allocator.alloc(u8, (len * 3) / 4 + 4) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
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
            return if (as_buffer) makeJsBuffer(cx, out[0..n], true) else makeJsUint8Array(cx, out[0..n]);
        },
        4, 5 => {
            const out = allocator.alloc(u8, len) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            for (chars, 0..) |ch, idx| out[idx] = @intCast(ch & 0xff);
            return if (as_buffer) makeJsBuffer(cx, out, true) else makeJsUint8Array(cx, out);
        },
        6 => {
            const out = allocator.alloc(u8, len * 2) catch return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{});
            defer allocator.free(out);
            for (chars, 0..) |ch, idx| {
                out[idx * 2] = @intCast(ch & 0xff);
                out[idx * 2 + 1] = @intCast((ch >> 8) & 0xff);
            }
            return if (as_buffer) makeJsBuffer(cx, out, true) else makeJsUint8Array(cx, out);
        },
        else => return if (as_buffer) makeJsBuffer(cx, &.{}, true) else makeJsUint8Array(cx, &.{}),
    }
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

fn quiesceTestLoopNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    host.force_quiesce = true;
    host.stopServer();
    return api.JSValueMakeBoolean(cx, true);
}

fn registerPipeFdNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const raw_fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const fd: c_int = if (currentHost(cx)) |host| host.resolvePipeHandle(raw_fd) else raw_fd;
    if (fd < 0) return api.JSValueMakeBoolean(cx, false);
    setNonBlocking(fd);
    if (currentHost(cx)) |host| host.registerPipeFd(fd);
    return api.JSValueMakeBoolean(cx, true);
}

fn unregisterPipeFdNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const raw_fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const fd: c_int = if (currentHost(cx)) |host| host.resolvePipeHandle(raw_fd) else raw_fd;
    if (fd < 0) return api.JSValueMakeBoolean(cx, false);
    if (currentHost(cx)) |host| host.unregisterPipeFd(fd);
    return api.JSValueMakeBoolean(cx, true);
}

fn minifyJsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const allocator = std.heap.smp_allocator;
    const src = valueToUtf8(allocator, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(src);
    const flags: u32 = if (argc >= 2 and argv[1] != null and api.JSValueIsNumber(cx, argv[1]))
        @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[1], null)))
    else
        7;
    const opts = tool_js_minify.Options{
        .whitespace = (flags & 1) != 0,
        .syntax = (flags & 2) != 0,
        .identifiers = (flags & 4) != 0,
    };
    const out = tool_js_minify.minifyJs(allocator, src, opts) catch return api.JSValueMakeNull(cx);
    defer allocator.free(out);
    if (std.mem.indexOfScalar(u8, out, 0) != null) return api.JSValueMakeNull(cx);
    return makeJsString(cx, out);
}

fn readLinkSlice(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const n = c.readlink(path.ptr, buf.ptr, buf.len);
    if (n <= 0) return null;
    return buf[0..@intCast(n)];
}

fn tzLocalNameNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (c.getenv("TZ")) |tz_ptr| {
        const tz_raw = std.mem.span(tz_ptr);
        const tz = if (tz_raw.len > 0 and tz_raw[0] == ':') tz_raw[1..] else tz_raw;
        if (tz.len > 0) return makeJsString(cx, tz);
    }
    var link_buf: [512]u8 = undefined;
    if (readLinkSlice("/etc/localtime", &link_buf)) |target| {
        if (std.mem.indexOf(u8, target, "zoneinfo/")) |idx| {
            const zone = target[idx + "zoneinfo/".len ..];
            if (zone.len > 0) return makeJsString(cx, zone);
        }
    }
    return makeJsString(cx, "UTC");
}

fn readTzifFile(allocator: std.mem.Allocator, tz_name: []const u8) ?[]u8 {
    if (tz_name.len == 0 or std.mem.eql(u8, tz_name, "UTC") or std.mem.eql(u8, tz_name, "Etc/UTC") or std.mem.eql(u8, tz_name, "GMT")) {
        return null;
    }
    if (std.mem.indexOf(u8, tz_name, "..") != null or tz_name[0] == '/') return null;
    const roots = [_][]const u8{
        "/var/db/timezone/zoneinfo",
        "/usr/share/zoneinfo",
    };
    for (roots) |root| {
        const full = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ root, tz_name }, 0) catch continue;
        defer allocator.free(full);
        const fd = c.open(full.ptr, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) continue;
        defer _ = c.close(fd);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var tmp: [4096]u8 = undefined;
        while (true) {
            const n = c.read(fd, &tmp, tmp.len);
            if (n > 0) {
                out.appendSlice(allocator, tmp[0..@intCast(n)]) catch {
                    out.deinit(allocator);
                    return null;
                };
                if (out.items.len > 256 * 1024) {
                    out.deinit(allocator);
                    return null;
                }
            } else if (n == 0) {
                break;
            } else {
                if (std.posix.errno(n) == .INTR) continue;
                out.deinit(allocator);
                return null;
            }
        }
        if (out.items.len >= 44 and std.mem.eql(u8, out.items[0..4], "TZif")) {
            return out.toOwnedSlice(allocator) catch null;
        }
        out.deinit(allocator);
    }
    return null;
}

fn tzifOffsetSeconds(data: []const u8, epoch_sec: i64) ?i32 {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return null;
    const version = data[4];
    var off: usize = 0;
    var is_64 = false;

    const v1_isutcnt = std.mem.readInt(u32, data[20..24], .big);
    const v1_isstdcnt = std.mem.readInt(u32, data[24..28], .big);
    const v1_leapcnt = std.mem.readInt(u32, data[28..32], .big);
    const v1_timecnt = std.mem.readInt(u32, data[32..36], .big);
    const v1_typecnt = std.mem.readInt(u32, data[36..40], .big);
    const v1_charcnt = std.mem.readInt(u32, data[40..44], .big);

    if (version == '2' or version == '3') {
        const v1_body: usize = @as(usize, v1_timecnt) * 5 +
            @as(usize, v1_typecnt) * 6 +
            @as(usize, v1_charcnt) +
            @as(usize, v1_leapcnt) * 8 +
            @as(usize, v1_isstdcnt) +
            @as(usize, v1_isutcnt);
        const v2_off = 44 + v1_body;
        if (v2_off + 44 <= data.len and std.mem.eql(u8, data[v2_off .. v2_off + 4], "TZif")) {
            off = v2_off;
            is_64 = true;
        }
    }

    const timecnt: usize = std.mem.readInt(u32, data[off + 32 ..][0..4], .big);
    const typecnt: usize = std.mem.readInt(u32, data[off + 36 ..][0..4], .big);
    if (typecnt == 0) return null;

    const ts_size: usize = if (is_64) 8 else 4;
    const times_off = off + 44;
    const types_off = times_off + timecnt * ts_size;
    const ttinfo_off = types_off + timecnt;
    if (ttinfo_off + typecnt * 6 > data.len) return null;

    var chosen_type: usize = 0;
    if (timecnt > 0) {
        const first_ts: i64 = if (is_64)
            std.mem.readInt(i64, data[times_off..][0..8], .big)
        else
            @as(i64, std.mem.readInt(i32, data[times_off..][0..4], .big));
        if (epoch_sec < first_ts) {
            // Find first non-DST type if any, else type 0
            chosen_type = 0;
            for (0..typecnt) |ti| {
                if (data[ttinfo_off + ti * 6 + 4] == 0) {
                    chosen_type = ti;
                    break;
                }
            }
        } else {
            var lo: usize = 0;
            var hi: usize = timecnt;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                const mid_off = times_off + mid * ts_size;
                const mid_ts: i64 = if (is_64)
                    std.mem.readInt(i64, data[mid_off..][0..8], .big)
                else
                    @as(i64, std.mem.readInt(i32, data[mid_off..][0..4], .big));
                if (mid_ts <= epoch_sec) lo = mid else hi = mid;
            }
            chosen_type = data[types_off + lo];
        }
    }
    if (chosen_type >= typecnt) return null;
    return std.mem.readInt(i32, data[ttinfo_off + chosen_type * 6 ..][0..4], .big);
}

fn civilFromDays(z_in: i64) struct { year: i64, month: u8, day: u8, weekday: u8 } {
    const z = z_in + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    var y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    if (m <= 2) y += 1;
    const wd: u8 = @intCast(@mod(z_in + 4, 7));
    return .{ .year = y, .month = m, .day = d, .weekday = wd };
}

fn tzPartsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const epoch_ms_f = api.JSValueToNumber(cx, argv[0], null);
    if (!std.math.isFinite(epoch_ms_f)) return api.JSValueMakeNull(cx);
    const epoch_ms: i64 = @intFromFloat(@floor(epoch_ms_f));
    const epoch_sec: i64 = @divFloor(epoch_ms, 1000);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tz_name: []const u8 = "UTC";
    if (argc >= 2 and argv[1] != null and !api.JSValueIsNull(cx, argv[1]) and !api.JSValueIsUndefined(cx, argv[1])) {
        if (valueToUtf8(arena, cx, argv[1])) |s| {
            if (s.len > 0) tz_name = s;
        }
    }

    var utoff: i32 = 0;
    const is_utc = std.mem.eql(u8, tz_name, "UTC") or std.mem.eql(u8, tz_name, "Etc/UTC") or std.mem.eql(u8, tz_name, "GMT") or std.mem.eql(u8, tz_name, "Etc/GMT");
    if (!is_utc) {
        if (readTzifFile(arena, tz_name)) |tz_data| {
            if (tzifOffsetSeconds(tz_data, epoch_sec)) |o| utoff = o;
        } else {
            return api.JSValueMakeNull(cx);
        }
    }

    const local_sec = epoch_sec + @as(i64, utoff);
    const days = @divFloor(local_sec, 86400);
    const sec_of_day: u64 = @intCast(@mod(local_sec, 86400));
    const hour: u8 = @intCast(sec_of_day / 3600);
    const minute: u8 = @intCast((sec_of_day % 3600) / 60);
    const second: u8 = @intCast(sec_of_day % 60);
    const civ = civilFromDays(days);

    var buf: [64]u8 = undefined;
    const json = std.fmt.bufPrint(&buf, "[{d},{d},{d},{d},{d},{d},{d}]", .{
        civ.year, civ.month, civ.day, hour, minute, second, civ.weekday,
    }) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

const IconvApi = struct {
    const OpenFn = *const fn ([*:0]const u8, [*:0]const u8) callconv(.c) ?*anyopaque;
    const ConvFn = *const fn (?*anyopaque, *?[*]u8, *usize, *?[*]u8, *usize) callconv(.c) usize;
    const CloseFn = *const fn (?*anyopaque) callconv(.c) c_int;
    extern "c" fn dlopen(path: ?[*:0]const u8, mode: c_int) ?*anyopaque;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
    var loaded: bool = false;
    var open_fn: ?OpenFn = null;
    var conv_fn: ?ConvFn = null;
    var close_fn: ?CloseFn = null;

    fn ensure() bool {
        if (loaded) return open_fn != null and conv_fn != null and close_fn != null;
        loaded = true;
        if (builtin.os.tag == .windows) return false;
        const handle = if (builtin.os.tag.isDarwin())
            dlopen("/usr/lib/libiconv.2.dylib", 1) orelse dlopen(null, 1)
        else
            dlopen(null, 1);
        if (handle == null) return false;
        const p_open = dlsym(handle, "iconv_open") orelse return false;
        const p_conv = dlsym(handle, "iconv") orelse return false;
        const p_close = dlsym(handle, "iconv_close") orelse return false;
        open_fn = @ptrCast(@alignCast(p_open));
        conv_fn = @ptrCast(@alignCast(p_conv));
        close_fn = @ptrCast(@alignCast(p_close));
        return true;
    }
};

fn iconvDecodeNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2 or !IconvApi.ensure()) return api.JSValueMakeUndefined(cx);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const enc_raw = valueToUtf8(arena, cx, argv[0]) orelse return api.JSValueMakeUndefined(cx);
    const bytes = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeUndefined(cx);
    const fatal = argc >= 3 and api.JSValueToBoolean(cx, argv[2]);
    const stream = argc >= 4 and api.JSValueToBoolean(cx, argv[3]);
    const out_consumed_buf: ?[]u8 = if (argc >= 5) getTypedArraySlice(cx, argv[4]) else null;
    if (bytes.len == 0) {
        if (out_consumed_buf) |cb| {
            if (cb.len >= 4) std.mem.writeInt(u32, cb[0..4], 0, .little);
        }
        return makeJsString(cx, "");
    }

    const is_gb18030 = std.ascii.eqlIgnoreCase(enc_raw, "GB18030");
    const enc_z = arena.dupeSentinel(u8, enc_raw, 0) catch return api.JSValueMakeUndefined(cx);
    const cd = IconvApi.open_fn.?("UTF-8", enc_z.ptr);
    const invalid_cd: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    if (cd == null or cd == invalid_cd) return api.JSValueMakeUndefined(cx);
    defer _ = IconvApi.close_fn.?(cd);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    defer out.deinit(arena);
    var in_ptr: ?[*]u8 = @constCast(bytes.ptr);
    var in_left: usize = bytes.len;
    var tmp: [4096]u8 = undefined;

    while (in_left > 0) {
        if (is_gb18030) {
            const p = in_ptr.?;
            if (p[0] >= 0x81 and p[0] <= 0xFE and in_left >= 2 and p[1] >= 0x30 and p[1] <= 0x39) {
                if (in_left < 4) {
                    if (in_left == 3 and !(p[2] >= 0x81 and p[2] <= 0xFE)) {
                        if (fatal) return api.JSValueMakeNull(cx);
                        out.appendSlice(arena, "\xef\xbf\xbd") catch return api.JSValueMakeNull(cx);
                        in_ptr = p + 1;
                        in_left -= 1;
                        continue;
                    }
                    if (stream) break;
                    if (fatal) return api.JSValueMakeNull(cx);
                    out.appendSlice(arena, "\xef\xbf\xbd") catch return api.JSValueMakeNull(cx);
                    in_ptr = p + 1;
                    in_left -= 1;
                    continue;
                }
                if (p[2] >= 0x81 and p[2] <= 0xFE and p[3] >= 0x30 and p[3] <= 0x39) {
                    const pointer: u32 = (((@as(u32, p[0] - 0x81) * 10 + @as(u32, p[1] - 0x30)) * 126) + @as(u32, p[2] - 0x81)) * 10 + @as(u32, p[3] - 0x30);
                    if (pointer >= 189000 and pointer <= 1237575) {
                        const cp: u21 = @intCast(pointer - 189000 + 0x10000);
                        var u8buf: [4]u8 = undefined;
                        const u8len = std.unicode.utf8Encode(cp, &u8buf) catch 0;
                        if (u8len > 0) out.appendSlice(arena, u8buf[0..u8len]) catch return api.JSValueMakeNull(cx);
                        in_ptr = p + 4;
                        in_left -= 4;
                        continue;
                    }
                }
            }
        }
        var out_ptr: ?[*]u8 = &tmp;
        var out_left: usize = tmp.len;
        const rc = IconvApi.conv_fn.?(cd, &in_ptr, &in_left, &out_ptr, &out_left);
        const produced = tmp.len - out_left;
        if (produced > 0) {
            out.appendSlice(arena, tmp[0..produced]) catch return api.JSValueMakeNull(cx);
        }
        if (rc != std.math.maxInt(usize)) break;
        const e = c._errno().*;
        if (e == @intFromEnum(c.E.@"2BIG")) {
            continue;
        } else if (e == @intFromEnum(c.E.INVAL)) {
            if (stream) break;
            if (fatal) return api.JSValueMakeNull(cx);
            out.appendSlice(arena, "\xef\xbf\xbd") catch return api.JSValueMakeNull(cx);
            in_left = 0;
            break;
        } else {
            if (is_gb18030 and in_left >= 2) {
                const p = in_ptr.?;
                if (p[0] >= 0x81 and p[0] <= 0xFE and p[1] >= 0x30 and p[1] <= 0x39) {
                    if (in_left < 4) continue;
                    if (p[2] >= 0x81 and p[2] <= 0xFE and p[3] >= 0x30 and p[3] <= 0x39) {
                        const pointer: u32 = (((@as(u32, p[0] - 0x81) * 10 + @as(u32, p[1] - 0x30)) * 126) + @as(u32, p[2] - 0x81)) * 10 + @as(u32, p[3] - 0x30);
                        if (pointer >= 189000 and pointer <= 1237575) continue;
                    }
                }
            }
            if (fatal) return api.JSValueMakeNull(cx);
            out.appendSlice(arena, "\xef\xbf\xbd") catch return api.JSValueMakeNull(cx);
            if (in_ptr) |p| in_ptr = p + 1;
            in_left -= 1;
        }
    }
    if (out_consumed_buf) |cb| {
        if (cb.len >= 4) {
            const consumed: u32 = @intCast(bytes.len - in_left);
            std.mem.writeInt(u32, cb[0..4], consumed, .little);
        }
    }
    return makeJsString(cx, out.items);
}
