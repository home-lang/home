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
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const timers_mod = @import("tool_timers.zig");
const tool_sockets = @import("tool_sockets.zig");

const c = std.c;
const JSValue = types.JSValue;
const JSContextRef = types.JSContextRef;
const JSObject = types.JSObject;
const JSGlobalObject = types.JSGlobalObject;

extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn socketpair(domain: c_uint, sock_type: c_uint, protocol: c_uint, ends: *[2]c_int) c_int;
extern "c" fn wait4(pid: c.pid_t, status: *c_int, options: c_int, usage: ?*c.rusage) c.pid_t;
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

// ---------------------------------------------------------------------------
// POSIX signal flag (async-signal-safe atomic bitmask)
// ---------------------------------------------------------------------------

var g_pending_signals = std.atomic.Value(u32).init(0);
var g_signals_installed = std.atomic.Value(bool).init(false);
var g_wake_pipe = [2]c_int{ -1, -1 };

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

    var act = c.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = emptySigset(),
        .flags = c.SA.RESTART,
    };
    _ = c.sigaction(c.SIG.INT, &act, null);
    _ = c.sigaction(c.SIG.TERM, &act, null);
    _ = c.sigaction(c.SIG.HUP, &act, null);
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
        .NOEXEC => "ENOEXEC",
        .@"2BIG" => "E2BIG",
        .TXTBSY => "ETXTBSY",
        else => "EIO",
    };
}

fn setNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        const nonblock_bit: c_int = @bitCast(c.O{ .NONBLOCK = true });
        _ = c.fcntl(fd, c.F.SETFL, flags | nonblock_bit);
    }
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    // Disable Nagle's algorithm on TCP sockets (ignored on pipes / non-TCP FDs).
    var one: c_int = 1;
    _ = c.setsockopt(fd, 6, 1, &one, @sizeOf(c_int));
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
const MAX_HTTP_CONNS = 64;
const MAX_PIPE_FDS = 128;
const MAX_HEADER_BYTES = 64 * 1024;
const MAX_BODY_BYTES = 32 * 1024 * 1024;
const HTTP_READ_IDLE_TIMEOUT_MS: i64 = 30_000;

const HttpConnState = enum {
    free,
    reading,
    waiting_js,
    streaming,
};

const HttpServer = struct {
    fd: c_int = -1,
    port: u16 = 0,
    handler: ?*JSObject = null,
    handler_raw: ?*JSObject = null,
};

const HttpConn = struct {
    state: HttpConnState = .free,
    fd: c_int = -1,
    server_idx: usize = 0,
    req_id: u64 = 0,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    header_end: ?usize = null,
    content_length: usize = 0,
    last_activity_ms: i64 = 0,
    is_head: bool = false,
    keep_alive: bool = false,
    remote_ip_buf: [64]u8 = @splat(0),
    remote_ip_len: usize = 0,
    remote_port: u16 = 0,

    fn reset(self: *HttpConn, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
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
        self.keep_alive = false;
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
        self.is_head = false;
        self.keep_alive = false;
    }

    fn deinit(self: *HttpConn, allocator: std.mem.Allocator) void {
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
        self.read_buf.deinit(allocator);
        self.state = .free;
    }
};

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

const MAX_FETCH_SLOTS = 32;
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
    stream_to_file: bool = false,
    follow_redirects: bool = true,
    decompress: bool = true,
    // Response outputs (written by worker before state=2, read & freed by main thread)
    status: u16 = 0,
    redirected: bool = false,
    final_url: []u8 = &.{},
    resp_headers_json: []u8 = &.{},
    resp_body: ?[]u8 = null,
    resp_file_path: ?[]u8 = null,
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
        wakeEventLoop();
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

    // Parse request headers JSON: [[name, value], ...].
    // Route standard headers into `std.http.Client.Request.Headers` so Zig's
    // HTTP client never emits duplicate `User-Agent` / `Accept-Encoding` /
    // `Content-Type` / `Authorization` headers (which Azure/S3 reject with 400).
    var std_headers: std.http.Client.Request.Headers = .{
        .user_agent = .{ .override = "Home/1.0" },
    };
    var extra_headers: std.ArrayListUnmanaged(std.http.Header) = .empty;
    if (slot.req_headers_json.len > 2) {
        if (std.json.parseFromSlice(std.json.Value, arena, slot.req_headers_json, .{})) |parsed| {
            if (parsed.value == .array) {
                for (parsed.value.array.items) |pair| {
                    if (pair != .array or pair.array.items.len < 2) continue;
                    const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                    const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                    if (std.ascii.eqlIgnoreCase(k, "content-length") or std.ascii.eqlIgnoreCase(k, "connection")) continue;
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
                        std_headers.content_type = .{ .override = v };
                        continue;
                    }
                    if (std.ascii.eqlIgnoreCase(k, "authorization")) {
                        std_headers.authorization = .{ .override = v };
                        continue;
                    }
                    try extra_headers.append(arena, .{ .name = k, .value = v });
                }
            }
        } else |_| {}
    }

    var method = std.meta.stringToEnum(std.http.Method, slot.req_method) orelse .GET;
    var uri = try std.Uri.parse(slot.req_url);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var payload: []const u8 = slot.req_body orelse &.{};
    var redirects: usize = 0;
    // Redirects are followed here because the client's own handling of
    // response heads refuses encodings it cannot decode, such as Brotli.
    var req: std.http.Client.Request = undefined;
    var head: ResponseHead = undefined;
    while (true) {
        req = try client.request(method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = std_headers,
            .extra_headers = extra_headers.items,
            .keep_alive = false,
        });
        errdefer req.deinit();
        if (method.requestHasBody()) {
            req.transfer_encoding = .{ .content_length = payload.len };
            var body_stream = try req.sendBodyUnflushed(&.{});
            if (payload.len > 0) try body_stream.writer.writeAll(payload);
            try body_stream.end();
            if (req.connection) |conn| try conn.flush();
        } else {
            try req.sendBodiless();
        }
        head = try .receive(arena, &req);
        const location = head.location orelse break;
        if (!slot.follow_redirects) break;
        if (redirects == max_redirects) return error.TooManyRedirects;
        redirects += 1;

        // Room for the location merged with the current path.
        var buffer = try arena.alloc(u8, location.len + slot.req_url.len + 16 * 1024);
        @memcpy(buffer[0..location.len], location);
        const next = uri.resolveInPlace(location.len, &buffer) catch return error.InvalidRedirectURL;
        if (!std.ascii.eqlIgnoreCase(next.scheme, "http") and !std.ascii.eqlIgnoreCase(next.scheme, "https")) return error.UnsupportedRedirectProtocol;
        if (!try sameOrigin(arena, uri, next)) {
            std_headers.authorization = .default;
            std_headers.host = .default;
            dropHeaders(&extra_headers, &.{ "cookie", "proxy-authorization" });
        }
        const status = @backingInt(head.parsed.status);
        if ((status == 303 and method != .GET and method != .HEAD) or ((status == 301 or status == 302) and method == .POST)) {
            method = .GET;
            payload = &.{};
            std_headers.content_type = .default;
            dropHeaders(&extra_headers, &.{ "content-encoding", "content-language", "content-location" });
        }
        uri = next;
        req.deinit();
    }
    defer req.deinit();

    slot.status = @intCast(@backingInt(head.parsed.status));
    slot.redirected = redirects > 0;
    slot.final_url = if (redirects > 0)
        try std.fmt.allocPrint(allocator, "{f}", .{uri.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })})
    else
        try allocator.dupe(u8, slot.req_url);

    // Serialize response headers as JSON array [[k, v], ...]
    // Strip stale wire content-encoding / content-length when fetch() auto-decompresses the body.
    const will_decompress = slot.decompress and head.encoding != .identity and method != .HEAD and slot.status != 204 and slot.status != 304;
    var hdr_json: std.ArrayListUnmanaged(u8) = .empty;
    defer hdr_json.deinit(allocator);
    try hdr_json.append(allocator, '[');
    var it = std.http.HeaderIterator.init(head.bytes);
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

    var transfer_buf: [8192]u8 = undefined;
    var decompress_state: std.http.Decompress = undefined;
    const reader = if (slot.decompress) blk: {
        const decompress_buf: []u8 = switch (head.encoding) {
            .identity, .compress => &.{},
            .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max),
            .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
        };
        break :blk req.reader.bodyReaderDecompressing(&transfer_buf, head.parsed.transfer_encoding, head.parsed.content_length, head.encoding, &decompress_state, decompress_buf);
    } else req.reader.bodyReader(&transfer_buf, head.parsed.transfer_encoding, head.parsed.content_length);

    // The JavaScript side decodes Brotli, from memory.
    const use_temp_file = !(head.brotli and slot.decompress) and
        (slot.stream_to_file or (content_length != null and content_length.? > FETCH_DISK_THRESHOLD));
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
                error.ReadFailed => return req.reader.body_err orelse error.ReadFailed,
            };
            if (n == 0) break;
            if (!writeAllFd(fd, chunk_buf[0..n])) return error.TempFileWriteFailed;
        }
        slot.resp_file_path = tmp_path;
    } else {
        var body_writer = std.Io.Writer.Allocating.init(allocator);
        defer body_writer.deinit();
        _ = reader.streamRemaining(&body_writer.writer) catch |err| switch (err) {
            error.ReadFailed => return req.reader.body_err orelse error.ReadFailed,
            else => |e| return e,
        };
        slot.resp_body = try allocator.dupe(u8, body_writer.written());
    }
}

/// As in Bun.
const max_redirects = 127;

const ResponseHead = struct {
    /// As it arrived.
    bytes: []const u8,
    parsed: std.http.Client.Response.Head,
    encoding: std.http.ContentEncoding,
    brotli: bool,
    /// Where a redirect leads to.
    location: ?[]const u8,

    fn receive(arena: std.mem.Allocator, req: *std.http.Client.Request) !ResponseHead {
        req.connection.?.closing = true;
        while (true) {
            const bytes = try arena.dupe(u8, try req.reader.receiveHead());
            // The parser fails on encodings it does not know, so it does not see any.
            const visible = try arena.dupe(u8, bytes);
            var names = std.mem.indexOf(u8, visible, "\r\n");
            while (names) |line| : (names = std.mem.indexOfPos(u8, visible, line + 2, "\r\n")) {
                if (std.ascii.startsWithIgnoreCase(visible[line + 2 ..], "content-encoding")) visible[line + 2] = 'x';
            }
            var head: ResponseHead = .{
                .bytes = bytes,
                .parsed = try .parse(visible),
                .encoding = .identity,
                .brotli = false,
                .location = null,
            };
            // More follows after these, except when the protocol changes.
            if (head.parsed.status.class() == .informational and head.parsed.status != .switching_protocols) continue;
            head.encoding = head.parsed.content_encoding;
            var headers = std.http.HeaderIterator.init(bytes);
            while (headers.next()) |header| {
                if (!std.ascii.eqlIgnoreCase(header.name, "content-encoding")) continue;
                const name = std.mem.trim(u8, header.value, " \t");
                head.brotli = std.ascii.eqlIgnoreCase(name, "br");
                // The body of an encoding nobody here knows is left as it is.
                head.encoding = if (std.ascii.eqlIgnoreCase(name, "gzip") or std.ascii.eqlIgnoreCase(name, "x-gzip"))
                    .gzip
                else if (std.ascii.eqlIgnoreCase(name, "deflate"))
                    .deflate
                else if (std.ascii.eqlIgnoreCase(name, "zstd"))
                    .zstd
                else
                    .identity;
            }
            switch (@backingInt(head.parsed.status)) {
                301, 302, 303, 307, 308 => head.location = head.parsed.location,
                else => {},
            }
            return head;
        }
    }
};

fn sameOrigin(arena: std.mem.Allocator, a: std.Uri, b: std.Uri) !bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    const default: u16 = if (std.ascii.eqlIgnoreCase(a.scheme, "https")) 443 else 80;
    if ((a.port orelse default) != (b.port orelse default)) return false;
    const hosts = [2]std.Uri.Component{ a.host orelse return false, b.host orelse return false };
    return std.ascii.eqlIgnoreCase(try hosts[0].toRawMaybeAlloc(arena), try hosts[1].toRawMaybeAlloc(arena));
}

fn dropHeaders(headers: *std.ArrayListUnmanaged(std.http.Header), names: []const []const u8) void {
    var index: usize = 0;
    next: while (index < headers.items.len) {
        for (names) |name| if (std.ascii.eqlIgnoreCase(headers.items[index].name, name)) {
            _ = headers.orderedRemove(index);
            continue :next;
        };
        index += 1;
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

// ---------------------------------------------------------------------------
// Host instance (per JS context)
// ---------------------------------------------------------------------------

threadlocal var active: ?*Host = null;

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
    /// What `runEventLoop` drives, for a wait inside a call from JavaScript.
    loop_timers: ?*timers_mod.Loop = null,
    loop_handler: ?*JSValue = null,
    /// Ends the waits in progress, whose promises then stay pending.
    stop_waiting: bool = false,
    // Kernel-polled async child pipe read FDs (zero busy-wait)
    pipe_fds: [MAX_PIPE_FDS]c_int = @splat(-1),
    /// Descriptors with queued output that the system would not take yet.
    blocked_fds: [MAX_PIPE_FDS]c_int = @splat(-1),
    // Quiescent GC bookkeeping (safe to run between turns when no JS frame is active)
    gc_work_ops: u32 = 0,
    gc_requested: bool = false,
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

    fn addFd(list: *[MAX_PIPE_FDS]c_int, fd: c_int) void {
        if (fd < 0 or std.mem.indexOfScalar(c_int, list, fd) != null) return;
        if (std.mem.indexOfScalar(c_int, list, -1)) |free| list[free] = fd;
    }

    fn removeFd(list: *[MAX_PIPE_FDS]c_int, fd: c_int) void {
        if (fd < 0) return;
        if (std.mem.indexOfScalar(c_int, list, fd)) |index| list[index] = -1;
    }

    fn registerPipeFd(self: *Host, fd: c_int) void {
        addFd(&self.pipe_fds, fd);
    }

    fn unregisterPipeFd(self: *Host, fd: c_int) void {
        removeFd(&self.pipe_fds, fd);
        removeFd(&self.blocked_fds, fd);
    }

    pub fn install(self: *Host, global: *JSGlobalObject, full_app_mode: bool) void {
        self.previous = active;
        active = self;

        // HTTP server
        callback.registerCallback(self.ctx, global, "__home_app_http_serve", httpServeNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_serve_raw", httpServeRawNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_finish", httpFinishNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_finish_raw", httpFinishRawNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_start", httpStreamStartNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_chunk", httpStreamChunkNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_end", httpStreamEndNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stream_open", httpStreamOpenNative);
        callback.registerCallback(self.ctx, global, "__home_app_http_stop", httpStopNative);
        callback.registerCallback(self.ctx, global, "__home_app_listen_open", tcpListenOpenNative);
        callback.registerCallback(self.ctx, global, "__home_app_listen_close", tcpListenCloseNative);

        // Native non-blocking TLS fetch
        callback.registerCallback(self.ctx, global, "__home_app_fetch_start", fetchStartNative);
        callback.registerCallback(self.ctx, global, "__home_app_fetch_poll", fetchPollNative);

        // Async process spawn, pipes, detached spawn, POSIX signals
        callback.registerCallback(self.ctx, global, "__home_app_spawn_async", spawnAsyncNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_adopt", fdAdoptNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_watch", fdWatchNative);
        callback.registerCallback(self.ctx, global, "__home_app_waitpid", waitpidNative);
        callback.registerCallback(self.ctx, global, "__home_app_kill", killNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_read_into", fdReadIntoNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_write_from", fdWriteFromNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_close", fdCloseNative);
        callback.registerCallback(self.ctx, global, "__home_app_fd_poll", fdPollNative);
        callback.registerCallback(self.ctx, global, "__home_app_take_signals", takeSignalsNative);

        // Zero-copy filesystem & OS primitives
        callback.registerCallback(self.ctx, global, "__home_app_fs_read_into", fsReadIntoNative);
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
        callback.registerCallback(self.ctx, global, "__home_app_buf_index_of", bufIndexOfNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_to_string", bufToStringNative);
        callback.registerCallback(self.ctx, global, "__home_app_buf_from_string", bufFromStringNative);
        callback.registerCallback(self.ctx, global, "__home_app_gc", gcRequestNative);
        callback.registerCallback(self.ctx, global, "__home_app_set_event_tick", setEventTickNative);
        callback.registerCallback(self.ctx, global, "__home_app_quiesce_test_loop", quiesceTestLoopNative);
        callback.registerCallback(self.ctx, global, "__home_app_wait_for_promise", waitForPromiseNative);
        callback.registerCallback(self.ctx, global, "__home_app_stop_waiting", stopWaitingNative);

        // Flag controlling whether Bun.file / Bun.spawn keep home-tool's
        // strict bounded contract or unlock full app-runtime mode.
        setObjProp(self.ctx, @ptrCast(global), "__home_app_full_mode", api.JSValueMakeBoolean(self.ctx, full_app_mode));

        const res = evaluate.evaluateUtf8Detailed(
            self.allocator,
            self.ctx,
            @import("minified_js").tool_subprocess ++ "\n;\n" ++ @import("minified_js").tool_app_host,
            null,
            1,
        ) catch return;
        defer res.deinit(self.allocator);
        if (res.exception != null) {
            std.debug.print("home-app-host init error: {s}\n", .{res.exception_message orelse "unknown"});
        }
    }

    pub fn deinit(self: *Host) void {
        tool_sockets.resetHostPoll();
        self.stopServer();
        for (&self.conns) |*conn| conn.deinit(self.allocator);
        if (self.event_tick_fn) |fn_obj| {
            api.JSValueUnprotect(self.ctx, @ptrCast(fn_obj));
            self.event_tick_fn = null;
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
        if (srv.handler) |h| {
            api.JSValueUnprotect(self.ctx, @ptrCast(h));
            srv.handler = null;
        }
        if (srv.handler_raw) |h| {
            api.JSValueUnprotect(self.ctx, @ptrCast(h));
            srv.handler_raw = null;
        }
        for (&self.conns) |*conn| {
            if (conn.state != .free and conn.server_idx == idx) conn.reset(self.allocator);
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
            if (slot.state.load(.acquire) != 0) return true;
        }
        return false;
    }

    fn acceptConnections(self: *Host) bool {
        var accepted_any = false;
        for (self.servers, 0..) |srv, srv_idx| {
            if (srv.fd < 0) continue;
            while (true) {
                var addr: c.sockaddr.in = undefined;
                var addr_len: c.socklen_t = @sizeOf(c.sockaddr.in);
                const fd = c.accept(srv.fd, @ptrCast(&addr), &addr_len);
                if (fd < 0) break;
                setNonBlocking(fd);
                const nodelay_one: c_int = 1;
                _ = c.setsockopt(fd, 6, 1, &nodelay_one, @sizeOf(c_int)); // IPPROTO_TCP, TCP_NODELAY
                var placed = false;
                for (&self.conns) |*conn| {
                    if (conn.state == .free) {
                        conn.state = .reading;
                        conn.fd = fd;
                        conn.server_idx = srv_idx;
                        conn.req_id = self.next_req_id;
                        self.next_req_id += 1;
                        conn.read_buf.clearRetainingCapacity();
                        conn.header_end = null;
                        conn.content_length = 0;
                        const ip_bytes: [4]u8 = @bitCast(addr.addr);
                        const formatted_ip = std.fmt.bufPrint(&conn.remote_ip_buf, "{d}.{d}.{d}.{d}", .{ ip_bytes[0], ip_bytes[1], ip_bytes[2], ip_bytes[3] }) catch "";
                        conn.remote_ip_len = formatted_ip.len;
                        conn.remote_port = std.mem.bigToNative(u16, addr.port);
                        conn.last_activity_ms = nowMs();
                        conn.is_head = false;
                        placed = true;
                        accepted_any = true;
                        break;
                    }
                }
                if (!placed) {
                    _ = writeAllFd(fd, "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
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
            if (conn.state != .reading or conn.fd < 0) continue;
            var got_bytes = false;
            while (true) {
                const n = c.read(conn.fd, &tmp, tmp.len);
                if (n > 0) {
                    got_bytes = true;
                    conn.last_activity_ms = now;
                    const count: usize = @intCast(n);
                    if (conn.read_buf.items.len + count > MAX_BODY_BYTES + MAX_HEADER_BYTES) {
                        _ = writeAllFd(conn.fd, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                        conn.reset(self.allocator);
                        break;
                    }
                    try conn.read_buf.appendSlice(self.allocator, tmp[0..count]);
                    progressed = true;
                    if (conn.header_end == null) {
                        if (std.mem.indexOf(u8, conn.read_buf.items, "\r\n\r\n")) |idx| {
                            conn.header_end = idx + 4;
                            conn.content_length = parseContentLength(conn.read_buf.items[0..idx]);
                        } else if (conn.read_buf.items.len > MAX_HEADER_BYTES) {
                            _ = writeAllFd(conn.fd, "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                            conn.reset(self.allocator);
                            break;
                        }
                    }
                    if (conn.header_end) |hend| {
                        if (conn.read_buf.items.len >= hend + conn.content_length) {
                            try self.dispatchHttpConn(conn, uncaught_handler);
                            break;
                        }
                    }
                } else if (n == 0) {
                    // Peer closed before sending a full request.
                    if (conn.header_end) |hend| {
                        if (conn.read_buf.items.len >= hend) {
                            try self.dispatchHttpConn(conn, uncaught_handler);
                            progressed = true;
                            break;
                        }
                    }
                    conn.reset(self.allocator);
                    break;
                } else {
                    const err = std.posix.errno(n);
                    if (err == .INTR) continue;
                    if (err == .AGAIN) break;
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

    fn dispatchHttpConn(self: *Host, conn: *HttpConn, uncaught_handler: *JSValue) !void {
        const hend = conn.header_end orelse {
            conn.reset(self.allocator);
            return;
        };
        const header_block = conn.read_buf.items[0 .. hend - 4];
        const body_end = @min(conn.read_buf.items.len, hend + conn.content_length);
        const body_bytes = conn.read_buf.items[hend..body_end];

        const srv = if (conn.server_idx < self.servers.len) &self.servers[conn.server_idx] else {
            _ = writeAllFd(conn.fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            conn.reset(self.allocator);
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
            const proto = parts.next() orelse "HTTP/1.1";

            conn.is_head = std.ascii.eqlIgnoreCase(method, "HEAD");
            conn.keep_alive = requestWantsKeepAlive(proto, raw_headers);
            conn.state = .waiting_js;

            const args = [_]?*JSValue{
                api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.req_id)),
                makeJsString(self.ctx, method),
                makeJsString(self.ctx, target),
                makeJsString(self.ctx, raw_headers),
                if (body_bytes.len > 0) makeJsUint8Array(self.ctx, body_bytes) else api.JSValueMakeNull(self.ctx),
            };
            var exc: ?*JSValue = null;
            _ = api.JSObjectCallAsFunction(self.ctx, raw_handler, null, args.len, &args, &exc);
            if (exc) |thrown| {
                const msg = evaluate.valueToUtf8(self.allocator, self.ctx, thrown) catch null;
                defer if (msg) |m| self.allocator.free(m);
                std.debug.print("home-app http handler error: {s}\n", .{msg orelse "exception"});
                if (conn.state == .waiting_js and conn.fd >= 0) {
                    _ = writeAllFd(conn.fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
                    conn.reset(self.allocator);
                }
                _ = uncaught_handler;
            }
            return;
        }

        const handler = srv.handler orelse {
            _ = writeAllFd(conn.fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            conn.reset(self.allocator);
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
            if (conn.remote_ip_len > 0) makeJsString(self.ctx, conn.remote_ip_buf[0..conn.remote_ip_len]) else api.JSValueMakeNull(self.ctx),
            api.JSValueMakeNumber(self.ctx, @floatFromInt(conn.remote_port)),
        };
        var exc: ?*JSValue = null;
        _ = api.JSObjectCallAsFunction(self.ctx, handler, null, args.len, &args, &exc);
        if (exc) |thrown| {
            const msg = evaluate.valueToUtf8(self.allocator, self.ctx, thrown) catch null;
            defer if (msg) |m| self.allocator.free(m);
            std.debug.print("home-app http handler error: {s}\n", .{msg orelse "exception"});
            // Ensure client gets a 500 if handler threw synchronously
            if (conn.state == .waiting_js and conn.fd >= 0) {
                _ = writeAllFd(conn.fd, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 21\r\nConnection: close\r\n\r\nInternal Server Error");
                conn.reset(self.allocator);
            }
            _ = uncaught_handler;
        }
    }

    fn callEventTick(self: *Host, uncaught_handler: *JSValue) !struct { active: bool, worked: bool } {
        const tick_fn = self.event_tick_fn orelse return .{ .active = false, .worked = false };
        var exc: ?*JSValue = null;
        const ret = api.JSObjectCallAsFunction(self.ctx, tick_fn, null, 0, null, &exc);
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
        // Return convention: bit 0 = hasActiveHandles, bit 1 = didWork
        const bits: i32 = if (ret) |r| @intFromFloat(api.JSValueToNumber(self.ctx, r, null)) else 0;
        return .{
            .active = (bits & 1) != 0,
            .worked = (bits & 2) != 0,
        };
    }

    /// Whether something may still happen after the event loop has ended.
    pub fn hasWork(self: *Host, timers: *timers_mod.Loop, uncaught_handler: *JSValue) !bool {
        if (self.force_quiesce) return false;
        if (timers.hasReferences() or self.hasActiveServer() or hasActiveFetches()) return true;
        const tick = try self.callEventTick(uncaught_handler);
        return tick.active or tick.worked;
    }

    /// Unified event loop for both `home-app` and `home-tool`:
    /// drives timers, microtasks, HTTP server, async pipes, background fetches,
    /// and POSIX signals until no referenced handle remains.
    pub fn runEventLoop(self: *Host, timers: *timers_mod.Loop, uncaught_handler: *JSValue) !?[]u8 {
        return self.runLoop(timers, uncaught_handler, null);
    }

    /// Turn the loop until `promise` settles, as Bun's `waitForPromise` does.
    /// It may stay pending: when nothing is left that could settle it, or when
    /// the test that waits has run out of time.
    fn waitForPromise(self: *Host, promise: *JSValue) !?[]u8 {
        const timers = self.loop_timers orelse return null;
        const handler = self.loop_handler orelse return null;
        api.JSValueProtect(self.ctx, promise);
        defer api.JSValueUnprotect(self.ctx, promise);
        const host_active = timers.host_active;
        timers.nested += 1;
        defer {
            timers.nested -= 1;
            timers.host_active = host_active;
            if (timers.nested == 0) self.stop_waiting = false;
        }
        return self.runLoop(timers, handler, promise);
    }

    fn isWaitOver(self: *Host, promise: *JSValue) bool {
        var result: ?*JSValue = null;
        return self.stop_waiting or ZJSPromiseGetState(self.ctx, promise, &result) != 0;
    }

    fn runLoop(self: *Host, timers: *timers_mod.Loop, uncaught_handler: *JSValue, until: ?*JSValue) !?[]u8 {
        var idle_iters: u32 = 0;
        var need_initial_checkpoint = true;
        while (true) {
            const scope = timers_mod.HandleScope.open(self.ctx);
            defer scope.close();
            var did_work = false;
            var js_already_drained = false;

            // 1. Timers + immediates + microtasks
            const tstep = try timers.stepOnceFast(uncaught_handler, need_initial_checkpoint);
            need_initial_checkpoint = false;
            if (tstep.diagnostic) |diag| return diag;
            if (until) |promise| {
                if (self.isWaitOver(promise)) return null;
            }
            if (tstep.progressed) {
                did_work = true;
                js_already_drained = true;
            }

            // 2. Accept & read HTTP connections
            if (self.acceptConnections()) did_work = true;
            if (try self.readConnections(uncaught_handler)) {
                did_work = true;
                js_already_drained = true;
            }

            // 3. JS event tick (sockets, pipes, async children, background fetches, POSIX signals)
            const tick = try self.callEventTick(uncaught_handler);
            timers.host_active = tick.active or self.hasActiveServer() or hasActiveFetches();
            if (tick.worked) {
                did_work = true;
                js_already_drained = true;
            }

            // 4. Drain microtasks / unhandled rejections whenever anything happened.
            //    Note: JSObjectCallAsFunction on zig-js already drains microtasks before
            //    returning, so when JS just ran we only need the fast rejection check!
            if (did_work) {
                self.gc_work_ops +|= 1;
                if (js_already_drained and until == null) {
                    if (try timers.checkpointRejectionsOnly(uncaught_handler)) |diag| return diag;
                } else {
                    if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                }
                if (self.force_quiesce) return null;
                if (until) |promise| {
                    if (self.isWaitOver(promise)) return null;
                }
                idle_iters = 0;
                continue;
            }

            // 4b. Quiescent garbage collection: safe because no JS frame is on
            //     the stack here. Reclaims per-request / per-scan allocations
            //     so long-running desktop agents stay at a flat memory footprint.
            if (until == null and (self.gc_requested or self.gc_work_ops >= 32)) {
                const now = nowMs();
                const elapsed = now - self.last_gc_ms;
                if (self.gc_requested or (self.gc_work_ops >= 32 and elapsed >= 500) or elapsed >= 2500) {
                    self.gc_requested = false;
                    self.gc_work_ops = 0;
                    self.last_gc_ms = now;
                    api.JSGarbageCollect(self.ctx);
                }
            }

            // 5. Check exit condition
            if (self.force_quiesce) {
                if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                return null;
            }
            const keep_alive = timers.hasReferences() or timers.host_active;
            if (!keep_alive) {
                // One final microtask drain before exiting
                if (try timers.checkpoint(uncaught_handler)) |diag| return diag;
                if (!timers.hasReferences() and !self.hasActiveServer() and !hasActiveFetches()) {
                    const final_tick = try self.callEventTick(uncaught_handler);
                    if (!final_tick.active and !final_tick.worked) return null;
                }
                continue;
            }

            // 6. Sleep cleanly on poll() with exact timeout.
            //    HTTP sockets, active child pipe read FDs, and the signal/fetch
            //    wake self-pipe are all kernel-monitored so wakeups are instant
            //    with ~0% idle CPU.
            var pfds: [1 + MAX_HTTP_SERVERS + MAX_HTTP_CONNS + 2 * MAX_PIPE_FDS + tool_sockets.MAX_TRACKED_POLL_FDS]c.pollfd = undefined;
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
                if ((conn.state == .reading or conn.state == .streaming) and conn.fd >= 0) {
                    pfds[nfds] = .{ .fd = conn.fd, .events = c.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }
            for (self.pipe_fds) |pfd| {
                if (pfd >= 0) {
                    pfds[nfds] = .{ .fd = pfd, .events = c.POLL.IN, .revents = 0 };
                    nfds += 1;
                }
            }
            for (self.blocked_fds) |fd| {
                if (fd >= 0) {
                    pfds[nfds] = .{ .fd = fd, .events = c.POLL.OUT, .revents = 0 };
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

fn parseContentLength(headers: []const u8) usize {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            return std.fmt.parseInt(usize, val, 10) catch 0;
        }
    }
    return 0;
}

fn currentHost(ctx: *JSContextRef) ?*Host {
    const h = active orelse return null;
    return if (h.ctx == ctx) h else null;
}

// ---------------------------------------------------------------------------
// Native Callbacks — HTTP Server
// ---------------------------------------------------------------------------

fn httpServeImpl(ctx: ?*JSContextRef, argc: usize, argv: [*c]const ?*JSValue, is_raw: bool) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeNull(cx);
    if (argc < 3) return api.JSValueMakeNull(cx);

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
    if (c.listen(fd, 128) != 0) {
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
    };

    return api.JSValueMakeNumber(cx, @floatFromInt(actual_port));
}

fn httpServeNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return httpServeImpl(ctx, argc, argv, false);
}

fn httpServeRawNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    return httpServeImpl(ctx, argc, argv, true);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn requestWantsKeepAlive(proto: []const u8, raw_headers: []const u8) bool {
    const is_http11 = std.mem.endsWith(u8, proto, "1.1");
    var pos: usize = 0;
    while (pos < raw_headers.len) {
        const line_end = std.mem.indexOfPos(u8, raw_headers, pos, "\r\n") orelse raw_headers.len;
        const line = raw_headers[pos..line_end];
        if (line.len > 11 and line[10] == ':' and std.ascii.eqlIgnoreCase(line[0..10], "connection")) {
            const val = std.mem.trim(u8, line[11..], " \t");
            if (containsIgnoreCase(val, "close")) return false;
            if (containsIgnoreCase(val, "keep-alive")) return true;
        }
        pos = if (line_end + 2 <= raw_headers.len) line_end + 2 else raw_headers.len;
    }
    return is_http11;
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
        write_ok = writeAllFd(conn.fd, out_stack[0..off]);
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
            if (writeAllFd(conn.fd, hdr_buf.items)) {
                write_ok = if (body_to_send.len > 0) writeAllFd(conn.fd, body_to_send) else true;
            }
        } else |_| {}
    }

    if (write_ok and keep_open) {
        const next_id = host.next_req_id;
        host.next_req_id += 1;
        conn.reuseForNextRequest(next_id);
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
    defer conn.reset(host.allocator);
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
            _ = writeAllFd(conn.fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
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
    var has_connection = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding")) continue;
                if (std.ascii.eqlIgnoreCase(k, "content-length")) has_content_length = true;
                if (std.ascii.eqlIgnoreCase(k, "connection")) has_connection = true;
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
    if (!has_connection) {
        hdr_buf.appendSlice(host.allocator, "Connection: close\r\n") catch return api.JSValueMakeBoolean(cx, false);
    }
    hdr_buf.appendSlice(host.allocator, "\r\n") catch return api.JSValueMakeBoolean(cx, false);

    if (!conn.is_head and file_fd < 0 and body_slice.len > 0 and body_slice.len <= 64 * 1024) {
        // Coalesce headers + small response body into a single write() syscall.
        hdr_buf.appendSlice(host.allocator, body_slice) catch {
            if (!writeAllFd(conn.fd, hdr_buf.items)) return api.JSValueMakeBoolean(cx, false);
            _ = writeAllFd(conn.fd, body_slice);
            host.gc_work_ops +|= 1;
            return api.JSValueMakeBoolean(cx, true);
        };
        if (!writeAllFd(conn.fd, hdr_buf.items)) return api.JSValueMakeBoolean(cx, false);
    } else {
        if (!writeAllFd(conn.fd, hdr_buf.items)) return api.JSValueMakeBoolean(cx, false);

        if (!conn.is_head) {
            if (file_fd >= 0) {
                var fbuf: [64 * 1024]u8 = undefined;
                while (true) {
                    const n = c.read(file_fd, &fbuf, fbuf.len);
                    if (n < 0) {
                        if (std.posix.errno(n) == .INTR) continue;
                        break;
                    }
                    if (n == 0) break;
                    if (!writeAllFd(conn.fd, fbuf[0..@intCast(n)])) break;
                }
            } else if (body_slice.len > 0) {
                _ = writeAllFd(conn.fd, body_slice);
            }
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

    var has_connection = false;
    var arena_state = std.heap.ArenaAllocator.init(host.allocator);
    defer arena_state.deinit();
    if (std.json.parseFromSlice(std.json.Value, arena_state.allocator(), headers_json, .{})) |parsed| {
        if (parsed.value == .array) {
            for (parsed.value.array.items) |pair| {
                if (pair != .array or pair.array.items.len < 2) continue;
                const k = if (pair.array.items[0] == .string) pair.array.items[0].string else continue;
                const v = if (pair.array.items[1] == .string) pair.array.items[1].string else continue;
                if (std.ascii.eqlIgnoreCase(k, "transfer-encoding") or std.ascii.eqlIgnoreCase(k, "content-length")) continue;
                if (std.ascii.eqlIgnoreCase(k, "connection")) has_connection = true;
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
    if (!has_connection) {
        hdr_buf.appendSlice(host.allocator, "Connection: close\r\n") catch {
            conn.reset(host.allocator);
            return api.JSValueMakeBoolean(cx, false);
        };
    }
    hdr_buf.appendSlice(host.allocator, "\r\n") catch {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    };

    if (!writeAllFd(conn.fd, hdr_buf.items)) {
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
        if (conn.state == .streaming and conn.req_id == req_id) {
            target = conn;
            break;
        }
    }
    const conn = target orelse return api.JSValueMakeBoolean(cx, false);
    if (conn.fd < 0) {
        conn.reset(host.allocator);
        return api.JSValueMakeBoolean(cx, false);
    }
    const slice = getTypedArraySlice(cx, argv[1]) orelse return api.JSValueMakeBoolean(cx, true);
    if (slice.len == 0) return api.JSValueMakeBoolean(cx, true);

    var len_buf: [24]u8 = undefined;
    const len_hdr = std.fmt.bufPrint(&len_buf, "{x}\r\n", .{slice.len}) catch return api.JSValueMakeBoolean(cx, false);
    if (!writeAllFd(conn.fd, len_hdr) or !writeAllFd(conn.fd, slice) or !writeAllFd(conn.fd, "\r\n")) {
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
            if (conn.fd >= 0) _ = writeAllFd(conn.fd, "0\r\n\r\n");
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
            if (conn.fd < 0) {
                conn.reset(host.allocator);
                return api.JSValueMakeBoolean(cx, false);
            }
            var pfd = c.pollfd{ .fd = conn.fd, .events = c.POLL.IN, .revents = 0 };
            const prc = c.poll(@ptrCast(&pfd), 1, 0);
            if (prc > 0) {
                if ((pfd.revents & (c.POLL.ERR | c.POLL.HUP | c.POLL.NVAL)) != 0) {
                    conn.reset(host.allocator);
                    return api.JSValueMakeBoolean(cx, false);
                }
                if ((pfd.revents & c.POLL.IN) != 0) {
                    var peek_byte: [1]u8 = undefined;
                    const rn = c.recv(conn.fd, &peek_byte, 1, c.MSG.PEEK);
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
    slot.stream_to_file = stream_to_file;
    slot.follow_redirects = follow_redirects;
    slot.decompress = decompress_opt;
    slot.status = 0;
    slot.redirected = false;
    slot.final_url = &.{};
    slot.resp_headers_json = &.{};
    slot.resp_body = null;
    slot.resp_file_path = null;
    slot.err_msg = null;

    const thread = std.Thread.spawn(.{}, fetchWorker, .{idx}) catch {
        allocator.free(method);
        allocator.free(url);
        allocator.free(headers_json);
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
        const st = slot.state.load(.acquire);
        if (st == 1) return api.JSValueMakeNull(cx); // still running
        if (st == 2) {
            const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
            if (slot.err_msg) |em| {
                setObjProp(cx, obj, "error", makeJsString(cx, em));
                allocator.free(em);
                slot.err_msg = null;
            } else {
                setObjProp(cx, obj, "status", api.JSValueMakeNumber(cx, @floatFromInt(slot.status)));
                setObjProp(cx, obj, "url", makeJsString(cx, slot.final_url));
                setObjProp(cx, obj, "redirected", api.JSValueMakeBoolean(cx, slot.redirected));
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

// What a child finds at one of its descriptors.
const StdioSlot = struct {
    mode: enum { pipe, ignore, inherit, ipc, fd },
    /// The descriptor to duplicate, for `.fd`.
    source: c_int = -1,
    /// The two ends of a pipe or socket pair, owned until the child runs.
    parent_end: c_int = -1,
    child_end: c_int = -1,

    fn parse(value: std.json.Value) ?StdioSlot {
        return switch (value) {
            .integer => |fd| .{ .mode = .fd, .source = std.math.cast(c_int, fd) orelse return null },
            .string => |name| .{ .mode = std.meta.stringToEnum(@FieldType(StdioSlot, "mode"), name) orelse return null },
            else => null,
        };
    }

    fn open(slot: *StdioSlot, index: usize) bool {
        if (slot.mode != .pipe and slot.mode != .ipc) return true;
        var ends = [2]c_int{ -1, -1 };
        // Descriptors past stderr carry data in both directions.
        const rc = if (index > 2) socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &ends) else c.pipe(&ends);
        if (rc != 0) return false;
        for (ends) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        slot.child_end = if (index == 0) ends[0] else ends[1];
        slot.parent_end = if (index == 0) ends[1] else ends[0];
        return true;
    }

    fn close(slot: *StdioSlot) void {
        if (slot.child_end >= 0) _ = c.close(slot.child_end);
        if (slot.parent_end >= 0) _ = c.close(slot.parent_end);
        slot.child_end = -1;
        slot.parent_end = -1;
    }
};

const SpawnRequest = struct {
    file: [:0]const u8,
    argv: [:null]const ?[*:0]const u8,
    env: ?[:null]const ?[*:0]const u8,
    cwd: ?[:0]const u8,
    detached: bool,
    uid: ?u32,
    gid: ?u32,
    stdio: []StdioSlot,

    fn parse(arena: std.mem.Allocator, argv_json: []const u8, opts_json: []const u8) !SpawnRequest {
        const Options = struct {
            file: ?[]const u8 = null,
            cwd: ?[]const u8 = null,
            env: ?[]const []const u8 = null,
            detached: bool = false,
            uid: ?u32 = null,
            gid: ?u32 = null,
            stdio: []const std.json.Value,
        };
        const args = try std.json.parseFromSliceLeaky([]const []const u8, arena, argv_json, .{});
        const options = try std.json.parseFromSliceLeaky(Options, arena, opts_json, .{ .ignore_unknown_fields = true });
        if (args.len == 0 or options.stdio.len < 3) return error.InvalidArgv;
        const stdio = try arena.alloc(StdioSlot, options.stdio.len);
        for (stdio, options.stdio) |*slot, value| slot.* = StdioSlot.parse(value) orelse return error.InvalidStdio;
        return .{
            .file = try arena.dupeSentinel(u8, options.file orelse args[0], 0),
            .argv = try cStrings(arena, args),
            .env = if (options.env) |pairs| try cStrings(arena, pairs) else null,
            .cwd = if (options.cwd) |path| try arena.dupeSentinel(u8, path, 0) else null,
            .detached = options.detached,
            .uid = options.uid,
            .gid = options.gid,
            .stdio = stdio,
        };
    }

    fn cStrings(arena: std.mem.Allocator, items: []const []const u8) ![:null]const ?[*:0]const u8 {
        const out = try arena.allocSentinel(?[*:0]const u8, items.len, null);
        for (out, items) |*slot, item| slot.* = (try arena.dupeSentinel(u8, item, 0)).ptr;
        return out;
    }

    const Failure = extern struct { errno: c_int, in_cwd: c_int };

    /// Runs in the child. Only async-signal-safe calls are allowed here: other
    /// threads of the parent may have held locks when it was copied.
    fn exec(request: *const SpawnRequest, report_fd: c_int) noreturn {
        if (request.detached) _ = c.setsid();
        const dft = c.Sigaction{ .handler = .{ .handler = c.SIG.DFL }, .mask = emptySigset(), .flags = 0 };
        for ([_]c.SIG{ .PIPE, .INT, .TERM, .HUP, .USR1, .USR2, .CHLD }) |sig| _ = c.sigaction(sig, &dft, null);
        const unblocked = emptySigset();
        _ = c.sigprocmask(c.SIG.SETMASK, &unblocked, null);

        // A source may sit at a number another slot is about to take, so every
        // source first moves above all slots.
        const count: c_int = @intCast(request.stdio.len);
        const report = c.fcntl(report_fd, c.F.DUPFD_CLOEXEC, count);
        for (request.stdio) |*slot| {
            const from = switch (slot.mode) {
                .pipe, .ipc => slot.child_end,
                .fd => slot.source,
                .ignore => c.open("/dev/null", .{ .ACCMODE = .RDWR }, @as(c_uint, 0)),
                .inherit => continue,
            };
            slot.child_end = c.fcntl(from, c.F.DUPFD_CLOEXEC, count);
            if (slot.child_end < 0) fail(report, false);
        }
        for (request.stdio, 0..) |*slot, index| {
            const target: c_int = @intCast(index);
            if (slot.mode == .inherit) {
                _ = c.fcntl(target, c.F.SETFD, @as(c_int, 0));
            } else if (c.dup2(slot.child_end, target) < 0) fail(report, false);
        }
        // Sockets, files and pipes of this process are not the child's.
        var fd = count;
        while (fd < 1024) : (fd += 1) _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

        if (request.gid) |gid| if (c.setgid(@intCast(gid)) != 0) fail(report, false);
        if (request.uid) |uid| if (c.setuid(@intCast(uid)) != 0) fail(report, false);
        if (request.cwd) |path| if (c.chdir(path.ptr) != 0) fail(report, true);
        if (request.env) |env| c.environ = @ptrCast(@constCast(env.ptr));
        _ = execvp(request.file.ptr, request.argv.ptr);
        fail(report, false);
    }

    fn fail(report: c_int, in_cwd: bool) noreturn {
        const failure: Failure = .{ .errno = c._errno().*, .in_cwd = @intFromBool(in_cwd) };
        _ = c.write(report, @ptrCast(&failure), @sizeOf(Failure));
        c._exit(127);
    }
};

/// Starts a process. Returns `{ pid, fds }`, where `fds` holds this process's
/// end of every pipe (-1 for the others), or `{ code, errno, inCwd }`.
fn spawnAsyncNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNull(cx);
    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv_json = valueToUtf8(arena, cx, argv[0]) orelse return api.JSValueMakeNull(cx);
    const opts_json = valueToUtf8(arena, cx, argv[1]) orelse return api.JSValueMakeNull(cx);
    const request = SpawnRequest.parse(arena, argv_json, opts_json) catch return spawnFailure(cx, .INVAL, false);

    var report = [2]c_int{ -1, -1 };
    if (c.pipe(&report) != 0) return spawnFailure(cx, @fromBackingInt(@intCast(c._errno().*)), false);
    for (report) |fd| _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    for (request.stdio, 0..) |*slot, index| {
        if (slot.open(index)) continue;
        const errno: std.posix.E = @fromBackingInt(@intCast(c._errno().*));
        for (request.stdio) |*opened| opened.close();
        for (report) |fd| _ = c.close(fd);
        return spawnFailure(cx, errno, false);
    }

    const pid = c.fork();
    if (pid == 0) request.exec(report[1]);
    const fork_errno: std.posix.E = @fromBackingInt(@intCast(c._errno().*));
    _ = c.close(report[1]);
    var failure: SpawnRequest.Failure = .{ .errno = 0, .in_cwd = 0 };
    if (pid > 0) {
        // Ends at once when the program starts: its copy closes on exec.
        while (true) {
            const n = c.read(report[0], @ptrCast(&failure), @sizeOf(SpawnRequest.Failure));
            if (n < 0 and std.posix.errno(n) == .INTR) continue;
            break;
        }
    }
    _ = c.close(report[0]);
    if (pid < 0 or failure.errno != 0) {
        for (request.stdio) |*slot| slot.close();
        if (pid < 0) return spawnFailure(cx, fork_errno, false);
        var status: c_int = 0;
        while (c.waitpid(pid, &status, 0) < 0 and @as(std.posix.E, @fromBackingInt(@intCast(c._errno().*))) == .INTR) {}
        return spawnFailure(cx, @fromBackingInt(@intCast(failure.errno)), failure.in_cwd != 0);
    }

    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    setObjProp(cx, obj, "pid", api.JSValueMakeNumber(cx, @floatFromInt(pid)));
    const ends = arena.alloc(?*JSValue, request.stdio.len) catch return api.JSValueMakeNull(cx);
    for (request.stdio, ends, 0..) |*slot, *end, index| {
        if (slot.child_end >= 0) _ = c.close(slot.child_end);
        if (slot.parent_end >= 0) {
            setNonBlocking(slot.parent_end);
            if (index > 0) if (currentHost(cx)) |host| host.registerPipeFd(slot.parent_end);
        }
        end.* = api.JSValueMakeNumber(cx, @floatFromInt(slot.parent_end));
    }
    setObjProp(cx, obj, "fds", @ptrCast(api.JSObjectMakeArray(cx, ends.len, @ptrCast(ends.ptr), null)));
    return @ptrCast(obj);
}

fn spawnFailure(cx: *JSContextRef, errno: std.posix.E, in_cwd: bool) ?*JSValue {
    const obj = api.JSObjectMake(cx, null, null) orelse return api.JSValueMakeNull(cx);
    const name = api.JSStringCreateWithUTF8CString(@ptrCast(errnoName(errno).ptr));
    defer if (name) |text| api.JSStringRelease(text);
    setObjProp(cx, obj, "code", api.JSValueMakeString(cx, name));
    setObjProp(cx, obj, "errno", api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@backingInt(errno)))));
    setObjProp(cx, obj, "inCwd", api.JSValueMakeBoolean(cx, in_cwd));
    return @ptrCast(obj);
}

/// Chooses what wakes the event loop: `watch(fd, readable, writable)`.
fn fdWatchNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return api.JSValueMakeUndefined(cx);
    const host = currentHost(cx) orelse return api.JSValueMakeUndefined(cx);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    if (api.JSValueToBoolean(cx, argv[1])) Host.addFd(&host.pipe_fds, fd) else Host.removeFd(&host.pipe_fds, fd);
    if (api.JSValueToBoolean(cx, argv[2])) Host.addFd(&host.blocked_fds, fd) else Host.removeFd(&host.blocked_fds, fd);
    return api.JSValueMakeUndefined(cx);
}

/// Takes over an inherited descriptor for the event loop. Returns whether it is
/// open.
fn fdAdoptNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeBoolean(cx, false);
    const number = api.JSValueToNumber(cx, argv[0], null);
    if (!(number >= 0 and number <= std.math.maxInt(c_int))) return api.JSValueMakeBoolean(cx, false);
    const fd: c_int = @intFromFloat(number);
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return api.JSValueMakeBoolean(cx, false);
    setNonBlocking(fd);
    if (currentHost(cx)) |host| host.registerPipeFd(fd);
    return api.JSValueMakeBoolean(cx, true);
}

fn waitpidNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNull(cx);
    const pid: c.pid_t = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const nohang = argc >= 2 and argv[1] != null and api.JSValueToBoolean(cx, argv[1]);
    var status: c_int = 0;
    const flags: c_int = if (nohang) c.W.NOHANG else 0;
    var usage: c.rusage = std.mem.zeroes(c.rusage);
    var rc = wait4(pid, &status, flags, &usage);
    while (rc < 0 and std.posix.errno(rc) == .INTR) rc = wait4(pid, &status, flags, &usage);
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
        setObjProp(cx, obj, "signalNumber", api.JSValueMakeNumber(cx, @floatFromInt(@backingInt(sig))));
    } else {
        setObjProp(cx, obj, "exitCode", api.JSValueMakeNumber(cx, 1));
    }
    const number = struct {
        fn of(context: *JSContextRef, object: *JSObject, key: [:0]const u8, value: anytype) void {
            setObjProp(context, object, key, api.JSValueMakeNumber(context, @floatFromInt(value)));
        }
    }.of;
    number(cx, obj, "userTime", @as(i64, usage.utime.sec) * std.time.us_per_s + usage.utime.usec);
    number(cx, obj, "systemTime", @as(i64, usage.stime.sec) * std.time.us_per_s + usage.stime.usec);
    // Bytes on macOS, KiB elsewhere, as the system reports it.
    inline for (.{ "maxrss", "nvcsw", "nivcsw", "msgsnd", "msgrcv", "inblock", "oublock", "nsignals", "nswap" }) |field|
        number(cx, obj, field, @field(usage, field));
    return @ptrCast(obj);
}

fn killNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 2) return api.JSValueMakeNumber(cx, -1);
    const pid: c.pid_t = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    const sig: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[1], null));
    const rc = c.kill(pid, @fromBackingInt(@intCast(sig)));
    if (rc == 0) return api.JSValueMakeNumber(cx, 0);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@backingInt(std.posix.errno(rc)))));
}

fn fdReadIntoNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 4) return api.JSValueMakeNumber(cx, -2);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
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
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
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

/// Waits for some descriptors without running the event loop:
/// `poll(fds, events, count, milliseconds)`, where events are 1 to read and 2
/// to write, and tell afterwards which of the descriptors can go on. Negative
/// milliseconds wait for as long as it takes.
fn fdPollNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const failed = api.JSValueMakeNumber(cx, -1);
    if (argc < 4) return failed;
    const fds = getTypedArraySlice(cx, argv[0]) orelse return failed;
    const events = getTypedArraySlice(cx, argv[1]) orelse return failed;
    var polled: [8]c.pollfd = undefined;
    const count: usize = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));
    if (count > polled.len or count > events.len or count * @sizeOf(c_int) > fds.len) return failed;
    for (polled[0..count], 0..) |*entry, index| {
        const wanted: i16 = if (events[index] == 2) c.POLL.OUT else c.POLL.IN;
        entry.* = .{ .fd = std.mem.bytesToValue(c_int, fds[index * @sizeOf(c_int) ..][0..@sizeOf(c_int)]), .events = wanted, .revents = 0 };
    }
    const timeout: c_int = @intFromFloat(std.math.clamp(api.JSValueToNumber(cx, argv[3], null), -1, std.math.maxInt(c_int)));
    const ready = c.poll(&polled, @intCast(count), timeout);
    // An interrupted wait has nothing ready; the caller tries again.
    for (polled[0..count], events[0..count]) |entry, *event| event.* = @intFromBool(ready > 0 and entry.revents != 0);
    return api.JSValueMakeNumber(cx, @floatFromInt(@max(ready, 0)));
}

fn fdCloseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);
    const fd: c_int = @intFromFloat(api.JSValueToNumber(cx, argv[0], null));
    if (fd >= 0) {
        if (currentHost(cx)) |host| host.unregisterPipeFd(fd);
        _ = c.close(fd);
    }
    return api.JSValueMakeNumber(cx, 0);
}

fn takeSignalsNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const bits = g_pending_signals.fetchAnd(~USER_SIG_MASK, .acq_rel) & USER_SIG_MASK;
    return api.JSValueMakeNumber(cx, @floatFromInt(bits));
}

fn gcRequestNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| host.gc_requested = true;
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
    const mode_str = valueToUtf8(allocator, cx, argv[1]) orelse return api.JSValueMakeNull(cx);
    defer allocator.free(mode_str);
    const perm: c_uint = @intFromFloat(@max(0, api.JSValueToNumber(cx, argv[2], null)));

    var flags: c.O = .{ .CLOEXEC = true };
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
/// enc_code: 0=utf8, 1=hex, 2=base64, 3=base64url, 4=ascii, 5=latin1/binary, 6=utf16le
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
            out.ensureTotalCapacity(allocator, len) catch return makeJsUint8Array(cx, &.{});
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

extern "c" fn ZJSPromiseGetState(?*JSContextRef, ?*JSValue, ?*?*JSValue) c_int;

fn throwMessage(ctx: *JSContextRef, exception: api.ExceptionRef, message: []const u8) void {
    if (exception == null) return;
    const text = makeJsString(ctx, message) orelse return;
    const arguments = [_]?*JSValue{text};
    exception.* = @ptrCast(api.JSObjectMakeError(ctx, 1, &arguments, null) orelse return);
}

fn waitForPromiseNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, exception: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeUndefined(cx);
    if (argc < 1) return api.JSValueMakeUndefined(cx);
    const promise = argv[0] orelse return api.JSValueMakeUndefined(cx);
    const failure = host.waitForPromise(promise) catch |err| {
        throwMessage(cx, exception, @errorName(err));
        return null;
    };
    if (failure) |message| {
        defer host.allocator.free(message);
        throwMessage(cx, exception, message);
        return null;
    }
    return api.JSValueMakeUndefined(cx);
}

fn stopWaitingNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (currentHost(cx)) |host| {
        if (host.loop_timers) |timers| host.stop_waiting = timers.nested != 0;
    }
    return api.JSValueMakeUndefined(cx);
}

fn quiesceTestLoopNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const host = currentHost(cx) orelse return api.JSValueMakeBoolean(cx, false);
    host.force_quiesce = true;
    host.stopServer();
    return api.JSValueMakeBoolean(cx, true);
}
