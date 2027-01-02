//! Native non-blocking POSIX TCP, IPC (Unix domain), and UDP sockets for
//! `node:net`, `node:dgram`, `Bun.listen` and `Bun.connect`. Installed for
//! `home run`, `home eval`, `home test` and packaged apps, but not for
//! `home run-profile`, whose profile contracts stay untouched.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const opaques = @import("opaques.zig");

const c = std.c;
const JSContextRef = opaques.JSContextRef;
const JSObject = opaques.JSObject;
const JSValue = opaques.JSValue;

extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: c.socklen_t) c_int;
extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*c.socklen_t) c_int;
extern "c" fn sendto(fd: c_int, buf: *const anyopaque, len: usize, flags: c_int, dest: ?*const anyopaque, addrlen: c.socklen_t) isize;
extern "c" fn recvfrom(fd: c_int, buf: *anyopaque, len: usize, flags: c_int, src: ?*anyopaque, addrlen: ?*c.socklen_t) isize;
extern "c" fn inet_pton(af: c_int, src: [*:0]const u8, dst: *anyopaque) c_int;
extern "c" fn inet_ntop(af: c_int, src: *const anyopaque, dst: [*]u8, size: c.socklen_t) ?[*:0]const u8;
extern "c" fn getpeername(fd: c_int, addr: *anyopaque, len: *c.socklen_t) c_int;
extern "c" fn getsockopt(fd: c_int, level: c_int, optname: c_int, optval: *anyopaque, optlen: *c.socklen_t) c_int;
extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
extern "c" fn socketpair(domain: c_int, sock_type: c_int, protocol: c_int, sv: *[2]c_int) c_int;
extern "c" fn dup(oldfd: c_int) c_int;

const SCM_RIGHTS: c_int = 1;
const CmsgHdr = extern struct {
    len: if (builtin.os.tag == .macos) c.socklen_t else usize,
    level: c_int,
    type: c_int,
};
inline fn cmsgAlign(n: usize) usize {
    const a: usize = if (builtin.os.tag == .macos) @sizeOf(u32) else @sizeOf(usize);
    return (n + a - 1) & ~(a - 1);
}

const PollFd = extern struct { fd: c_int, events: c_short, revents: c_short };
extern "c" fn poll(fds: [*]PollFd, nfds: c_uint, timeout: c_int) c_int;

const POLLIN: c_short = 0x0001;
const POLLOUT: c_short = 0x0004;
const POLLERR: c_short = 0x0008;
const POLLHUP: c_short = 0x0010;
const POLLNVAL: c_short = 0x0020;

const IPPROTO_IP: c_int = 0;
const IPPROTO_TCP: c_int = 6;
const IPPROTO_IPV6: c_int = 41;
const TCP_NODELAY: c_int = 1;
const IPV6_V6ONLY: c_int = if (builtin.os.tag == .macos) 27 else 26;
const IP_TTL_OPT: c_int = if (builtin.os.tag == .macos) 4 else 2;
const SO_NOSIGPIPE_OPT: c_int = 0x1022;
const SO_REUSEPORT_OPT: c_int = if (@hasDecl(c.SO, "REUSEPORT")) c.SO.REUSEPORT else if (builtin.os.tag == .macos) 0x0200 else 15;
const MSG_NOSIGNAL_FLAG: c_int = if (builtin.os.tag == .linux) 0x4000 else 0;
const O_NONBLOCK_BIT: c_int = if (builtin.os.tag == .macos) 0x0004 else 0x0800;

fn getErrno() c_int {
    return c._errno().*;
}

fn isWouldBlock(err: c_int) bool {
    if (err == @intFromEnum(c.E.AGAIN)) return true;
    if (comptime @hasField(c.E, "WOULDBLOCK")) {
        return err == @intFromEnum(c.E.WOULDBLOCK);
    }
    return false;
}

fn isInProgress(err: c_int) bool {
    return err == @intFromEnum(c.E.INPROGRESS);
}

fn errnoCodeName(err: c_int) []const u8 {
    return switch (err) {
        @intFromEnum(c.E.ADDRINUSE) => "EADDRINUSE",
        @intFromEnum(c.E.ADDRNOTAVAIL) => "EADDRNOTAVAIL",
        @intFromEnum(c.E.CONNREFUSED) => "ECONNREFUSED",
        @intFromEnum(c.E.CONNRESET) => "ECONNRESET",
        @intFromEnum(c.E.PIPE) => "EPIPE",
        @intFromEnum(c.E.TIMEDOUT) => "ETIMEDOUT",
        @intFromEnum(c.E.ACCES) => "EACCES",
        @intFromEnum(c.E.PERM) => "EPERM",
        @intFromEnum(c.E.NOENT) => "ENOENT",
        @intFromEnum(c.E.INVAL) => "EINVAL",
        @intFromEnum(c.E.BADF) => "EBADF",
        @intFromEnum(c.E.NOTCONN) => "ENOTCONN",
        @intFromEnum(c.E.ISCONN) => "EISCONN",
        @intFromEnum(c.E.HOSTUNREACH) => "EHOSTUNREACH",
        @intFromEnum(c.E.NETUNREACH) => "ENETUNREACH",
        @intFromEnum(c.E.AFNOSUPPORT) => "EAFNOSUPPORT",
        @intFromEnum(c.E.MSGSIZE) => "EMSGSIZE",
        @intFromEnum(c.E.AGAIN) => "EAGAIN",
        @intFromEnum(c.E.NOTSOCK) => "ENOTSOCK",
        @intFromEnum(c.E.NAMETOOLONG) => "ENAMETOOLONG",
        @intFromEnum(c.E.CONNABORTED) => "ECONNABORTED",
        @intFromEnum(c.E.PROTOTYPE) => "EPROTOTYPE",
        @intFromEnum(c.E.NOTDIR) => "ENOTDIR",
        @intFromEnum(c.E.ISDIR) => "EISDIR",
        @intFromEnum(c.E.LOOP) => "ELOOP",
        @intFromEnum(c.E.OPNOTSUPP) => "EOPNOTSUPP",
        @intFromEnum(c.E.PROTONOSUPPORT) => "EPROTONOSUPPORT",
        @intFromEnum(c.E.FAULT) => "EFAULT",
        else => "EIO",
    };
}

fn configureNonBlocking(fd: c_int) void {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags >= 0) {
        _ = c.fcntl(fd, c.F.SETFL, flags | O_NONBLOCK_BIT);
    }
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    var one: c_int = 1;
    if (comptime builtin.os.tag == .macos) {
        _ = c.setsockopt(fd, c.SOL.SOCKET, SO_NOSIGPIPE_OPT, &one, @sizeOf(c_int));
    }
    // Disable Nagle's algorithm on TCP sockets (ignored by non-TCP FDs).
    _ = c.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, @sizeOf(c_int));
}

fn makeJsString(ctx: *JSContextRef, text: []const u8) ?*JSValue {
    const allocator = std.heap.smp_allocator;
    const z = allocator.dupeSentinel(u8, text, 0) catch return api.JSValueMakeNull(ctx);
    defer allocator.free(z);
    const s = api.JSStringCreateWithUTF8CString(z.ptr) orelse return api.JSValueMakeNull(ctx);
    defer api.JSStringRelease(s);
    return api.JSValueMakeString(ctx, s);
}

fn readJsString(allocator: std.mem.Allocator, ctx: *JSContextRef, val: ?*JSValue) ?[:0]u8 {
    if (val == null or api.JSValueIsUndefined(ctx, val) or api.JSValueIsNull(ctx, val)) return null;
    const js_str = api.JSValueToStringCopy(ctx, val, null) orelse return null;
    defer api.JSStringRelease(js_str);
    const max_len = api.JSStringGetLength(js_str) * 4 + 1;
    const buf = allocator.alloc(u8, max_len) catch return null;
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, max_len);
    const actual = if (written > 0) written - 1 else 0;
    const out = allocator.dupeSentinel(u8, buf[0..actual], 0) catch {
        allocator.free(buf);
        return null;
    };
    allocator.free(buf);
    return out;
}

fn argInt(ctx: *JSContextRef, count: usize, args: [*c]const ?*JSValue, idx: usize, default_val: c_int) c_int {
    if (idx >= count or args[idx] == null or api.JSValueIsUndefined(ctx, args[idx]) or api.JSValueIsNull(ctx, args[idx])) {
        return default_val;
    }
    const n = api.JSValueToNumber(ctx, args[idx], null);
    if (!std.math.isFinite(n)) return default_val;
    const min_f: f64 = @floatFromInt(std.math.minInt(c_int));
    const max_f: f64 = @floatFromInt(std.math.maxInt(c_int));
    if (n < min_f) return std.math.minInt(c_int);
    if (n > max_f) return std.math.maxInt(c_int);
    return @intFromFloat(n);
}

fn typedArrayViewMut(ctx: *JSContextRef, obj: *JSObject) ?[]u8 {
    const len = api.JSObjectGetTypedArrayByteLength(ctx, obj, null);
    if (len == 0) return &.{};
    const off = api.JSObjectGetTypedArrayByteOffset(ctx, obj, null);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, null) orelse return null;
    return @as([*]u8, @ptrCast(ptr))[off .. off + len];
}

fn typedArrayViewConst(ctx: *JSContextRef, obj: *JSObject) ?[]const u8 {
    const len = api.JSObjectGetTypedArrayByteLength(ctx, obj, null);
    if (len == 0) return &.{};
    const off = api.JSObjectGetTypedArrayByteOffset(ctx, obj, null);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, null) orelse return null;
    return @as([*]const u8, @ptrCast(ptr))[off .. off + len];
}

fn argBool(ctx: *JSContextRef, count: usize, args: [*c]const ?*JSValue, idx: usize, default_val: bool) bool {
    if (idx >= count or args[idx] == null or api.JSValueIsUndefined(ctx, args[idx])) return default_val;
    return api.JSValueToBoolean(ctx, args[idx]);
}

const SockAddrUnion = extern union {
    sa: c.sockaddr,
    in4: c.sockaddr.in,
    in6: c.sockaddr.in6,
    un: c.sockaddr.un,
    storage: c.sockaddr.storage,
};

const ResolvedEndpoint = struct {
    addr: SockAddrUnion,
    len: c.socklen_t,
    family: c_int,
};

fn parseEndpoint(host_opt: ?[:0]const u8, port: u16, req_family: c_int) ?ResolvedEndpoint {
    const raw_host: [:0]const u8 = host_opt orelse "";
    var host: [:0]const u8 = raw_host;
    if (std.mem.eql(u8, host, "localhost")) {
        host = if (req_family == 6) "::1" else "127.0.0.1";
    }

    // Try IPv6 first if requested or if host contains ':'
    const try_v6 = (req_family == 6) or (req_family == 0 and std.mem.indexOfScalar(u8, host, ':') != null);
    if (try_v6) {
        var ep: ResolvedEndpoint = .{
            .addr = std.mem.zeroes(SockAddrUnion),
            .len = @sizeOf(c.sockaddr.in6),
            .family = c.AF.INET6,
        };
        ep.addr.in6.family = c.AF.INET6;
        ep.addr.in6.port = std.mem.nativeToBig(u16, port);
        if (host.len == 0 or std.mem.eql(u8, host, "::")) {
            return ep;
        }
        if (inet_pton(c.AF.INET6, host.ptr, &ep.addr.in6.addr) == 1) {
            return ep;
        }
        if (req_family == 6) return null;
    }

    // IPv4
    var ep: ResolvedEndpoint = .{
        .addr = std.mem.zeroes(SockAddrUnion),
        .len = @sizeOf(c.sockaddr.in),
        .family = c.AF.INET,
    };
    ep.addr.in4.family = c.AF.INET;
    ep.addr.in4.port = std.mem.nativeToBig(u16, port);
    if (host.len == 0 or std.mem.eql(u8, host, "0.0.0.0")) {
        ep.addr.in4.addr = 0;
        return ep;
    }
    if (inet_pton(c.AF.INET, host.ptr, &ep.addr.in4.addr) == 1) {
        return ep;
    }
    // Fallback to loopback if requested empty/unspecified, otherwise fail
    return null;
}

const FormattedAddr = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,
    port: u16 = 0,
    family: []const u8 = "IPv4",

    fn slice(self: *const FormattedAddr) []const u8 {
        return self.buf[0..self.len];
    }
};

fn formatSockAddr(addr: *const SockAddrUnion) FormattedAddr {
    var out: FormattedAddr = .{};
    if (addr.sa.family == c.AF.INET) {
        out.family = "IPv4";
        out.port = std.mem.bigToNative(u16, addr.in4.port);
        if (inet_ntop(c.AF.INET, &addr.in4.addr, &out.buf, out.buf.len)) |ptr| {
            out.len = std.mem.len(ptr);
        }
    } else if (addr.sa.family == c.AF.INET6) {
        out.family = "IPv6";
        out.port = std.mem.bigToNative(u16, addr.in6.port);
        if (inet_ntop(c.AF.INET6, &addr.in6.addr, &out.buf, out.buf.len)) |ptr| {
            out.len = std.mem.len(ptr);
        }
    }
    return out;
}

fn errnoJson(ctx: *JSContextRef, err: c_int) ?*JSValue {
    var buf: [160]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{{\"errno\":-{d},\"code\":\"{s}\"}}", .{ err, errnoCodeName(err) }) catch return api.JSValueMakeNull(ctx);
    return makeJsString(ctx, text);
}

fn tcpListen(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const host = if (count >= 1) readJsString(allocator, cx, args[0]) else null;
    defer if (host) |h| allocator.free(h);
    const port_i = argInt(cx, count, args, 1, 0);
    if (port_i < 0 or port_i > 65535) return errnoJson(cx, @intFromEnum(c.E.INVAL));
    const req_family = argInt(cx, count, args, 2, 0);
    const backlog = argInt(cx, count, args, 3, 511);
    const reuse_addr = argBool(cx, count, args, 4, true);
    const reuse_port = argBool(cx, count, args, 5, false);

    const ep = parseEndpoint(host, @intCast(port_i), req_family) orelse return errnoJson(cx, @intFromEnum(c.E.INVAL));
    const fd = socket(ep.family, c.SOCK.STREAM, 0);
    if (fd < 0) return errnoJson(cx, getErrno());
    configureNonBlocking(fd);

    if (reuse_addr) {
        var one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    }
    if (reuse_port) {
        var one: c_int = 1;
        if (c.setsockopt(fd, c.SOL.SOCKET, SO_REUSEPORT_OPT, &one, @sizeOf(c_int)) != 0) {
            const err = getErrno();
            _ = c.close(fd);
            return errnoJson(cx, err);
        }
    }
    if (ep.family == c.AF.INET6 and req_family == 6) {
        var one: c_int = 1;
        _ = c.setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, @sizeOf(c_int));
    }

    if (c.bind(fd, &ep.addr.sa, ep.len) != 0) {
        const err = getErrno();
        _ = c.close(fd);
        return errnoJson(cx, err);
    }
    const eff_backlog: c_uint = @intCast(if (backlog > 0) backlog else 511);
    if (c.listen(fd, eff_backlog) != 0) {
        const err = getErrno();
        _ = c.close(fd);
        return errnoJson(cx, err);
    }

    var bound: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var bound_len: c.socklen_t = @sizeOf(SockAddrUnion);
    _ = c.getsockname(fd, &bound.sa, &bound_len);
    const fmt = formatSockAddr(&bound);

    var out_buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(
        &out_buf,
        "{{\"fd\":{d},\"address\":\"{s}\",\"port\":{d},\"family\":\"{s}\"}}",
        .{ fd, fmt.slice(), fmt.port, fmt.family },
    ) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn ipcListen(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const path = if (count >= 1) readJsString(allocator, cx, args[0]) else null;
    defer if (path) |p| allocator.free(p);
    const p = path orelse return errnoJson(cx, @intFromEnum(c.E.INVAL));
    const backlog = argInt(cx, count, args, 1, 511);

    var addr: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    addr.un.family = c.AF.UNIX;
    var dir_fd: c_int = -1;
    defer if (dir_fd >= 0) {
        _ = c.close(dir_fd);
    };
    var eff_len: usize = p.len;
    if (p.len >= addr.un.path.len) {
        if (comptime builtin.os.tag == .linux) {
            if (p.len == 0 or p[0] == 0) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const dir_name = std.fs.path.dirname(p) orelse return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const base_name = std.fs.path.basename(p);
            if (base_name.len == 0 or base_name.len >= 64) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const dir_z = allocator.dupeSentinel(u8, dir_name, 0) catch return errnoJson(cx, @intFromEnum(c.E.NOMEM));
            defer allocator.free(dir_z);
            const o_flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
            dir_fd = c.open(dir_z.ptr, o_flags, @as(c.mode_t, 0));
            if (dir_fd < 0) return errnoJson(cx, getErrno());
            const fd_path = std.fmt.bufPrint(&addr.un.path, "/proc/self/fd/{d}/{s}", .{ dir_fd, base_name }) catch return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            if (fd_path.len >= addr.un.path.len) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            addr.un.path[fd_path.len] = 0;
            eff_len = fd_path.len;
        } else {
            return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
        }
    } else {
        @memcpy(addr.un.path[0..p.len], p);
        addr.un.path[p.len] = 0;
    }

    const fd = socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return errnoJson(cx, getErrno());
    configureNonBlocking(fd);

    const len: c.socklen_t = @intCast(@offsetOf(c.sockaddr.un, "path") + eff_len + 1);
    if (c.bind(fd, &addr.sa, len) != 0) {
        const err = getErrno();
        _ = c.close(fd);
        return errnoJson(cx, err);
    }
    const eff_backlog: c_uint = @intCast(if (backlog > 0) backlog else 511);
    if (c.listen(fd, eff_backlog) != 0) {
        const err = getErrno();
        _ = c.close(fd);
        return errnoJson(cx, err);
    }

    var out_buf: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&out_buf, "{{\"fd\":{d}}}", .{fd}) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn tcpAccept(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const server_fd = argInt(cx, count, args, 0, -1);
    if (server_fd < 0) return errnoJson(cx, @intFromEnum(c.E.BADF));

    var peer: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var peer_len: c.socklen_t = @sizeOf(SockAddrUnion);
    const client_fd = accept(server_fd, &peer.sa, &peer_len);
    if (client_fd < 0) {
        const err = getErrno();
        if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
        return errnoJson(cx, err);
    }
    configureNonBlocking(client_fd);

    var local: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var local_len: c.socklen_t = @sizeOf(SockAddrUnion);
    _ = c.getsockname(client_fd, &local.sa, &local_len);
    const peer_fmt = formatSockAddr(&peer);
    const local_fmt = formatSockAddr(&local);

    var out_buf: [384]u8 = undefined;
    const json = std.fmt.bufPrint(
        &out_buf,
        "{{\"fd\":{d},\"remoteAddress\":\"{s}\",\"remotePort\":{d},\"remoteFamily\":\"{s}\",\"localAddress\":\"{s}\",\"localPort\":{d},\"localFamily\":\"{s}\"}}",
        .{ client_fd, peer_fmt.slice(), peer_fmt.port, peer_fmt.family, local_fmt.slice(), local_fmt.port, local_fmt.family },
    ) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn tcpConnect(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const host = if (count >= 1) readJsString(allocator, cx, args[0]) else null;
    defer if (host) |h| allocator.free(h);
    const port_i = argInt(cx, count, args, 1, 0);
    if (port_i < 0 or port_i > 65535) return errnoJson(cx, @intFromEnum(c.E.INVAL));
    const req_family = argInt(cx, count, args, 2, 0);
    const local_host = if (count >= 4) readJsString(allocator, cx, args[3]) else null;
    defer if (local_host) |lh| allocator.free(lh);
    const local_port = argInt(cx, count, args, 4, 0);

    const eff_host: ?[:0]const u8 = if (host != null and host.?.len > 0) host else null;
    const ep = parseEndpoint(eff_host orelse (if (req_family == 6) "::1" else "127.0.0.1"), @intCast(port_i), req_family) orelse
        return errnoJson(cx, @intFromEnum(c.E.INVAL));

    const fd = socket(ep.family, c.SOCK.STREAM, 0);
    if (fd < 0) return errnoJson(cx, getErrno());
    configureNonBlocking(fd);

    const has_local_host = local_host != null and local_host.?.len > 0;
    if (has_local_host or local_port > 0) {
        const lep = parseEndpoint(
            if (has_local_host) local_host else null,
            @intCast(@max(0, local_port)),
            if (ep.family == c.AF.INET6) 6 else 4,
        ) orelse {
            _ = c.close(fd);
            return errnoJson(cx, @intFromEnum(c.E.INVAL));
        };
        {
            var one: c_int = 1;
            _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
        }
        if (c.bind(fd, &lep.addr.sa, lep.len) != 0) {
            const err = getErrno();
            _ = c.close(fd);
            return errnoJson(cx, err);
        }
    }

    var connecting = false;
    if (connect(fd, &ep.addr.sa, ep.len) != 0) {
        const err = getErrno();
        if (isInProgress(err) or isWouldBlock(err)) {
            connecting = true;
        } else {
            _ = c.close(fd);
            return errnoJson(cx, err);
        }
    }

    var local: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var local_len: c.socklen_t = @sizeOf(SockAddrUnion);
    _ = c.getsockname(fd, &local.sa, &local_len);
    const local_fmt = formatSockAddr(&local);
    const remote_fmt = formatSockAddr(&ep.addr);

    var out_buf: [384]u8 = undefined;
    const json = std.fmt.bufPrint(
        &out_buf,
        "{{\"fd\":{d},\"connecting\":{s},\"localAddress\":\"{s}\",\"localPort\":{d},\"localFamily\":\"{s}\",\"remoteAddress\":\"{s}\",\"remotePort\":{d},\"remoteFamily\":\"{s}\"}}",
        .{
            fd,
            if (connecting) "true" else "false",
            local_fmt.slice(),
            local_fmt.port,
            local_fmt.family,
            remote_fmt.slice(),
            remote_fmt.port,
            remote_fmt.family,
        },
    ) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn ipcConnect(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const path = if (count >= 1) readJsString(allocator, cx, args[0]) else null;
    defer if (path) |p| allocator.free(p);
    const p = path orelse return errnoJson(cx, @intFromEnum(c.E.INVAL));

    var addr: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    addr.un.family = c.AF.UNIX;
    var dir_fd: c_int = -1;
    defer if (dir_fd >= 0) {
        _ = c.close(dir_fd);
    };
    var eff_len: usize = p.len;
    if (p.len >= addr.un.path.len) {
        if (comptime builtin.os.tag == .linux) {
            if (p.len == 0 or p[0] == 0) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const dir_name = std.fs.path.dirname(p) orelse return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const base_name = std.fs.path.basename(p);
            if (base_name.len == 0 or base_name.len >= 64) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            const dir_z = allocator.dupeSentinel(u8, dir_name, 0) catch return errnoJson(cx, @intFromEnum(c.E.NOMEM));
            defer allocator.free(dir_z);
            const o_flags: c.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
            dir_fd = c.open(dir_z.ptr, o_flags, @as(c.mode_t, 0));
            if (dir_fd < 0) return errnoJson(cx, getErrno());
            const fd_path = std.fmt.bufPrint(&addr.un.path, "/proc/self/fd/{d}/{s}", .{ dir_fd, base_name }) catch return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            if (fd_path.len >= addr.un.path.len) return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
            addr.un.path[fd_path.len] = 0;
            eff_len = fd_path.len;
        } else {
            return errnoJson(cx, @intFromEnum(c.E.NAMETOOLONG));
        }
    } else {
        @memcpy(addr.un.path[0..p.len], p);
        addr.un.path[p.len] = 0;
    }

    const fd = socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return errnoJson(cx, getErrno());
    configureNonBlocking(fd);

    const len: c.socklen_t = @intCast(@offsetOf(c.sockaddr.un, "path") + eff_len + 1);
    var connecting = false;
    if (connect(fd, &addr.sa, len) != 0) {
        const err = getErrno();
        if (isInProgress(err) or isWouldBlock(err)) {
            connecting = true;
        } else {
            _ = c.close(fd);
            return errnoJson(cx, err);
        }
    }

    var out_buf: [128]u8 = undefined;
    const json = std.fmt.bufPrint(&out_buf, "{{\"fd\":{d},\"connecting\":{s}}}", .{ fd, if (connecting) "true" else "false" }) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn checkConnect(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));

    var pfd = [1]PollFd{.{ .fd = fd, .events = POLLOUT, .revents = 0 }};
    const pr = poll(&pfd, 1, 0);
    if (pr < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    if (pr == 0) return api.JSValueMakeNumber(cx, 0);

    var so_err: c_int = 0;
    var opt_len: c.socklen_t = @sizeOf(c_int);
    if (getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &so_err, &opt_len) != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    }
    if (so_err != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(so_err)));
    }
    return api.JSValueMakeNumber(cx, 1);
}

threadlocal var sock_read_scratch: [65536]u8 = undefined;

fn sockRead(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    const max_bytes_i = argInt(cx, count, args, 1, 65536);
    const max_bytes: usize = @intCast(@min(@max(max_bytes_i, 1), 1024 * 1024));

    const allocator = std.heap.smp_allocator;
    const heap_buf: ?[]u8 = if (max_bytes > sock_read_scratch.len)
        (allocator.alloc(u8, max_bytes) catch return api.JSValueMakeNull(cx))
    else
        null;
    defer if (heap_buf) |owned| allocator.free(owned);
    const buf: []u8 = heap_buf orelse sock_read_scratch[0..max_bytes];

    const n = c.recv(fd, buf.ptr, buf.len, 0);
    if (n > 0) {
        const un: usize = @intCast(n);
        const ta = api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, un, null) orelse return api.JSValueMakeNull(cx);
        if (api.JSObjectGetTypedArrayBytesPtr(cx, ta, null)) |dst| {
            @memcpy(@as([*]u8, @ptrCast(dst))[0..un], buf[0..un]);
        }
        return @ptrCast(ta);
    }
    if (n == 0) return api.JSValueMakeNumber(cx, 0);
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

fn fdRead(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    const max_bytes_i = argInt(cx, count, args, 1, 65536);
    const max_bytes: usize = @intCast(@min(@max(max_bytes_i, 1), 1024 * 1024));

    // Check readiness with poll(0) before read() so blocking pipes/FIFOs/sockets
    // never block the JS event loop and caller-owned O_NONBLOCK flags stay intact.
    var pfd = [1]PollFd{.{ .fd = fd, .events = POLLIN, .revents = 0 }};
    const pr = poll(&pfd, 1, 0);
    if (pr == 0) return api.JSValueMakeNull(cx);
    if (pr < 0) {
        const err = getErrno();
        if (err == @intFromEnum(c.E.INTR)) return api.JSValueMakeNull(cx);
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
    }
    if ((pfd[0].revents & POLLNVAL) != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    }

    const allocator = std.heap.smp_allocator;
    const heap_buf: ?[]u8 = if (max_bytes > sock_read_scratch.len)
        (allocator.alloc(u8, max_bytes) catch return api.JSValueMakeNull(cx))
    else
        null;
    defer if (heap_buf) |owned| allocator.free(owned);
    const buf: []u8 = heap_buf orelse sock_read_scratch[0..max_bytes];

    const n = c.read(fd, buf.ptr, buf.len);
    if (n > 0) {
        const un: usize = @intCast(n);
        const ta = api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, un, null) orelse return api.JSValueMakeNull(cx);
        if (api.JSObjectGetTypedArrayBytesPtr(cx, ta, null)) |dst| {
            @memcpy(@as([*]u8, @ptrCast(dst))[0..un], buf[0..un]);
        }
        return @ptrCast(ta);
    }
    if (n == 0) return api.JSValueMakeNumber(cx, 0);
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

fn sockDiscard(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    var total: usize = 0;
    var iter: usize = 0;
    while (iter < 64) : (iter += 1) {
        const n = c.recv(fd, &sock_read_scratch, sock_read_scratch.len, 0);
        if (n > 0) {
            total += @intCast(n);
            if (@as(usize, @intCast(n)) < sock_read_scratch.len) break;
            continue;
        }
        if (n == 0) {
            if (total > 0) return api.JSValueMakeNumber(cx, @floatFromInt(total));
            return api.JSValueMakeNumber(cx, 0);
        }
        const err = getErrno();
        if (isWouldBlock(err)) {
            if (total > 0) return api.JSValueMakeNumber(cx, @floatFromInt(total));
            return api.JSValueMakeNull(cx);
        }
        if (total > 0) return api.JSValueMakeNumber(cx, @floatFromInt(total));
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
    }
    return api.JSValueMakeNumber(cx, @floatFromInt(total));
}

fn sockWrite(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0 or count < 2 or args[1] == null) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    }
    if (api.JSValueGetTypedArrayType(cx, args[1], null) == .kJSTypedArrayTypeNone) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    }
    const obj = api.JSValueToObject(cx, args[1], null) orelse return api.JSValueMakeNumber(cx, 0);
    const view = typedArrayViewConst(cx, obj) orelse return api.JSValueMakeNumber(cx, 0);
    const base_len = view.len;
    const default_len_i: c_int = @intCast(@min(base_len, @as(usize, @intCast(std.math.maxInt(c_int)))));
    const off_i = argInt(cx, count, args, 2, 0);
    const len_i = argInt(cx, count, args, 3, default_len_i);
    const off: usize = @min(@as(usize, @intCast(@max(0, off_i))), base_len);
    const rem = base_len - off;
    const len: usize = @min(@as(usize, @intCast(@max(0, len_i))), rem);
    if (len == 0) return api.JSValueMakeNumber(cx, 0);

    const n = c.send(fd, view.ptr + off, len, MSG_NOSIGNAL_FLAG);
    if (n >= 0) return api.JSValueMakeNumber(cx, @floatFromInt(n));
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

fn sockWritev(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0 or count < 4 or args[1] == null) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    }
    const arr = api.JSValueToObject(cx, args[1], null) orelse return api.JSValueMakeNumber(cx, 0);
    const start_i = argInt(cx, count, args, 2, 0);
    const first_off_i = argInt(cx, count, args, 3, 0);
    const max_i = argInt(cx, count, args, 4, 32);
    if (start_i < 0 or max_i <= 0) return api.JSValueMakeNumber(cx, 0);
    const start: u32 = @intCast(start_i);
    const max_n: usize = @min(@as(usize, @intCast(max_i)), 32);
    const first_off: usize = if (first_off_i > 0) @intCast(first_off_i) else 0;

    const buf_key = api.JSStringCreateWithUTF8CString("buf") orelse return api.JSValueMakeNumber(cx, 0);
    defer api.JSStringRelease(buf_key);

    var iovs: [32]std.posix.iovec_const = undefined;
    var iov_count: usize = 0;
    var idx: usize = 0;
    while (idx < max_n) : (idx += 1) {
        const elem_val = api.JSObjectGetPropertyAtIndex(cx, arr, start + @as(u32, @intCast(idx)), null) orelse break;
        const elem_obj = api.JSValueToObject(cx, elem_val, null) orelse break;
        const buf_val = api.JSObjectGetProperty(cx, elem_obj, buf_key, null) orelse break;
        if (api.JSValueGetTypedArrayType(cx, buf_val, null) == .kJSTypedArrayTypeNone) break;
        const buf_obj = api.JSValueToObject(cx, buf_val, null) orelse break;
        const view = typedArrayViewConst(cx, buf_obj) orelse break;
        const off = if (idx == 0) @min(first_off, view.len) else 0;
        const rem = view.len - off;
        if (rem == 0) continue;
        iovs[iov_count] = .{ .base = view.ptr + off, .len = rem };
        iov_count += 1;
    }
    if (iov_count == 0) return api.JSValueMakeNumber(cx, 0);
    const n = std.c.writev(fd, &iovs, @intCast(iov_count));
    if (n >= 0) return api.JSValueMakeNumber(cx, @floatFromInt(n));
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

threadlocal var sock_write_str_scratch: [65536]u8 = undefined;

/// Direct JS string -> UTF-8 -> c.send() fast path: zero JS Buffer allocation
/// and zero heap allocation for strings up to 64 KB.
/// Returns:
///   >= 0  : number of UTF-8 bytes written (if == total UTF-8 length, caller is done!)
///   null  : EAGAIN / would block (or string > 64 KB — caller falls back to Buffer path)
///   < 0   : negative errno
/// Note: returns `[written, total_utf8_len]` only on partial write, OR single number
/// `written` when `written == total_utf8_len` (99.99% of HTTP responses!).
fn sockWriteString(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0 or count < 2 or args[1] == null) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    }
    const js_str = api.JSValueToStringCopy(cx, args[1], null) orelse return api.JSValueMakeNull(cx);
    defer api.JSStringRelease(js_str);
    const u16_len = api.JSStringGetLength(js_str);
    if (u16_len == 0) return api.JSValueMakeNumber(cx, 0);
    // Quick worst-case UTF-8 size check (3 bytes per UTF-16 unit).
    if (u16_len * 3 > sock_write_str_scratch.len) return api.JSValueMakeNull(cx);

    const chars = api.JSStringGetCharactersPtr(js_str)[0..u16_len];
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < chars.len) {
        const ch = chars[i];
        if (ch < 0x80) {
            sock_write_str_scratch[out_len] = @intCast(ch);
            out_len += 1;
            i += 1;
        } else if (ch < 0x800) {
            sock_write_str_scratch[out_len] = @intCast(0xC0 | (ch >> 6));
            sock_write_str_scratch[out_len + 1] = @intCast(0x80 | (ch & 0x3F));
            out_len += 2;
            i += 1;
        } else if (ch >= 0xD800 and ch <= 0xDBFF and i + 1 < chars.len and chars[i + 1] >= 0xDC00 and chars[i + 1] <= 0xDFFF) {
            const cp: u21 = 0x10000 + ((@as(u21, ch - 0xD800) << 10) | @as(u21, chars[i + 1] - 0xDC00));
            sock_write_str_scratch[out_len] = @intCast(0xF0 | (cp >> 18));
            sock_write_str_scratch[out_len + 1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
            sock_write_str_scratch[out_len + 2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
            sock_write_str_scratch[out_len + 3] = @intCast(0x80 | (cp & 0x3F));
            out_len += 4;
            i += 2;
        } else {
            sock_write_str_scratch[out_len] = @intCast(0xE0 | (ch >> 12));
            sock_write_str_scratch[out_len + 1] = @intCast(0x80 | ((ch >> 6) & 0x3F));
            sock_write_str_scratch[out_len + 2] = @intCast(0x80 | (ch & 0x3F));
            out_len += 3;
            i += 1;
        }
    }

    const n = c.send(fd, &sock_write_str_scratch, out_len, MSG_NOSIGNAL_FLAG);
    if (n == @as(isize, @intCast(out_len))) {
        return api.JSValueMakeNumber(cx, @floatFromInt(out_len));
    }
    if (n >= 0) {
        // Partial write: hand back remaining bytes as a Uint8Array so JS queues only the unsent tail.
        const sent: usize = @intCast(n);
        const rem = out_len - sent;
        const ta = api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, rem, null) orelse return api.JSValueMakeNull(cx);
        if (api.JSObjectGetTypedArrayBytesPtr(cx, ta, null)) |dst| {
            @memcpy(@as([*]u8, @ptrCast(dst))[0..rem], sock_write_str_scratch[sent..out_len]);
        }
        return @ptrCast(ta);
    }
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

fn sockShutdownWrite(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, 0);
    if (shutdown(fd, c.SHUT.WR) != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    }
    return api.JSValueMakeNumber(cx, 0);
}

fn sockClose(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, 0);
    if (c.close(fd) != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    }
    return api.JSValueMakeNumber(cx, 0);
}

fn sockAddr(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNull(cx);

    var local: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var local_len: c.socklen_t = @sizeOf(SockAddrUnion);
    const has_local = c.getsockname(fd, &local.sa, &local_len) == 0;
    const local_fmt = if (has_local) formatSockAddr(&local) else FormattedAddr{};

    var peer: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var peer_len: c.socklen_t = @sizeOf(SockAddrUnion);
    const has_peer = getpeername(fd, &peer.sa, &peer_len) == 0;
    const peer_fmt = if (has_peer) formatSockAddr(&peer) else FormattedAddr{};

    var out_buf: [384]u8 = undefined;
    const json = std.fmt.bufPrint(
        &out_buf,
        "{{\"localAddress\":\"{s}\",\"localPort\":{d},\"localFamily\":\"{s}\",\"remoteAddress\":\"{s}\",\"remotePort\":{d},\"remoteFamily\":\"{s}\"}}",
        .{ local_fmt.slice(), local_fmt.port, local_fmt.family, peer_fmt.slice(), peer_fmt.port, peer_fmt.family },
    ) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn sockSetOpt(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0 or count < 3) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    const opt_name = readJsString(allocator, cx, args[1]) orelse return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    defer allocator.free(opt_name);
    var val: c_int = argInt(cx, count, args, 2, 0);

    var rc: c_int = 0;
    if (std.mem.eql(u8, opt_name, "noDelay")) {
        rc = c.setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "keepAlive")) {
        rc = c.setsockopt(fd, c.SOL.SOCKET, c.SO.KEEPALIVE, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "broadcast")) {
        rc = c.setsockopt(fd, c.SOL.SOCKET, c.SO.BROADCAST, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "reuseAddr")) {
        rc = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "ttl")) {
        rc = c.setsockopt(fd, IPPROTO_IP, IP_TTL_OPT, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "recvBufSize")) {
        rc = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVBUF, &val, @sizeOf(c_int));
    } else if (std.mem.eql(u8, opt_name, "sendBufSize")) {
        rc = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDBUF, &val, @sizeOf(c_int));
    }
    if (rc != 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    return api.JSValueMakeNumber(cx, 0);
}

fn sockPoll(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(cx);
    if (api.JSValueGetTypedArrayType(cx, args[0], null) != .kJSTypedArrayTypeInt32Array) return api.JSValueMakeNull(cx);
    const fds_obj = api.JSValueToObject(cx, args[0], null) orelse return api.JSValueMakeNull(cx);
    const n_fds = blk: {
        const len = api.JSObjectGetTypedArrayLength(cx, fds_obj, null);
        if (count >= 5 and args[4] != null) {
            const default_len_i: c_int = @intCast(@min(len, @as(usize, @intCast(std.math.maxInt(c_int)))));
            const explicit = argInt(cx, count, args, 4, default_len_i);
            if (explicit >= 0 and @as(usize, @intCast(explicit)) <= len) break :blk @as(usize, @intCast(explicit));
        }
        break :blk len;
    };
    if (n_fds == 0) {
        if (count >= 4 and args[3] != null and api.JSValueGetTypedArrayType(cx, args[3], null) != .kJSTypedArrayTypeNone) {
            return args[3];
        }
        return @ptrCast(api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, 0, null) orelse return api.JSValueMakeNull(cx));
    }
    const fds_bytes = typedArrayViewConst(cx, fds_obj) orelse return api.JSValueMakeNull(cx);
    if (fds_bytes.len < n_fds * @sizeOf(i32)) return api.JSValueMakeNull(cx);
    const fds_slice: [*]const i32 = @ptrCast(@alignCast(fds_bytes.ptr));

    const timeout_ms = argInt(cx, count, args, 2, 0);
    const reused_out: ?*JSObject = if (count >= 4 and args[3] != null and api.JSValueGetTypedArrayType(cx, args[3], null) == .kJSTypedArrayTypeUint8Array) blk: {
        const out_obj = api.JSValueToObject(cx, args[3], null) orelse break :blk null;
        if (api.JSObjectGetTypedArrayLength(cx, out_obj, null) < n_fds) break :blk null;
        break :blk out_obj;
    } else null;

    // Fast path: reuse revents captured by tool_app_host.zig's kernel poll()
    // when the FD list matches, avoiding a redundant 2nd poll() syscall per tick!
    if (timeout_ms == 0 and has_cached_revents and n_fds == tracked_count) {
        var matches = true;
        for (0..n_fds) |i| {
            if (tracked_fds[i] != @as(c_int, @intCast(fds_slice[i]))) {
                matches = false;
                break;
            }
        }
        has_cached_revents = false;
        if (matches) {
            const out_ta = reused_out orelse (api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, n_fds, null) orelse return api.JSValueMakeNull(cx));
            if (typedArrayViewMut(cx, out_ta)) |dst| {
                if (dst.len >= n_fds) @memcpy(dst[0..n_fds], tracked_revents[0..n_fds]);
            }
            return @ptrCast(out_ta);
        }
    }
    has_cached_revents = false;

    const allocator = std.heap.smp_allocator;
    var local_pfds: [64]PollFd = undefined;
    const heap_pfds: ?[]PollFd = if (n_fds > local_pfds.len)
        (allocator.alloc(PollFd, n_fds) catch return api.JSValueMakeNull(cx))
    else
        null;
    defer if (heap_pfds) |owned| allocator.free(owned);
    const pfds: []PollFd = heap_pfds orelse local_pfds[0..n_fds];

    const want_out_slice: ?[]const u8 = if (count >= 2 and args[1] != null and api.JSValueGetTypedArrayType(cx, args[1], null) == .kJSTypedArrayTypeUint8Array) blk: {
        const wo_obj = api.JSValueToObject(cx, args[1], null) orelse break :blk null;
        const v = typedArrayViewConst(cx, wo_obj) orelse break :blk null;
        if (v.len < n_fds) break :blk null;
        break :blk v;
    } else null;

    for (0..n_fds) |i| {
        const interest: u8 = if (want_out_slice) |slice| slice[i] else 0;
        const ev: c_short = (if (interest & no_read == 0) POLLIN else 0) | (if (interest & want_out != 0) POLLOUT else 0);
        pfds[i] = .{ .fd = @intCast(fds_slice[i]), .events = ev, .revents = 0 };
    }

    const pr = poll(pfds.ptr, @intCast(n_fds), timeout_ms);
    const out_ta = reused_out orelse (api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, n_fds, null) orelse return api.JSValueMakeNull(cx));
    if (typedArrayViewMut(cx, out_ta)) |dst| {
        if (dst.len >= n_fds) {
            if (pr <= 0) {
                @memset(dst[0..n_fds], 0);
            } else {
                for (0..n_fds) |i| {
                    var mask: u8 = 0;
                    if ((pfds[i].revents & POLLIN) != 0) mask |= 1;
                    if ((pfds[i].revents & POLLOUT) != 0) mask |= 2;
                    if ((pfds[i].revents & (POLLERR | POLLNVAL)) != 0) mask |= 4;
                    if ((pfds[i].revents & POLLHUP) != 0) mask |= 8;
                    dst[i] = mask;
                }
            }
        }
    }
    return @ptrCast(out_ta);
}

/// What tool_net_dgram.js waits for with a socket: it has something to write, it takes nothing more to read.
const want_out: u8 = 1;
const no_read: u8 = 2;
pub const MAX_TRACKED_POLL_FDS: usize = 256;
threadlocal var tracked_fds: [MAX_TRACKED_POLL_FDS]c_int = @splat(-1);
threadlocal var tracked_want_out: [MAX_TRACKED_POLL_FDS]u8 = @splat(0);
threadlocal var tracked_revents: [MAX_TRACKED_POLL_FDS]u8 = @splat(0);
threadlocal var tracked_count: usize = 0;
threadlocal var has_cached_revents: bool = false;

pub fn resetHostPoll() void {
    tracked_count = 0;
    has_cached_revents = false;
}

pub fn trackedCount() usize {
    return tracked_count;
}

pub fn appendTrackedPollFds(pfds: []c.pollfd, start_idx: usize) usize {
    var nfds = start_idx;
    const count = @min(tracked_count, MAX_TRACKED_POLL_FDS);
    for (0..count) |i| {
        if (nfds >= pfds.len) break;
        const fd = tracked_fds[i];
        if (fd < 0) continue;
        const interest = tracked_want_out[i];
        const ev: i16 = (if (interest & no_read == 0) @as(i16, c.POLL.IN) else 0) | (if (interest & want_out != 0) @as(i16, c.POLL.OUT) else 0);
        pfds[nfds] = .{ .fd = fd, .events = ev, .revents = 0 };
        nfds += 1;
    }
    return nfds;
}

pub fn captureTrackedPollRevents(pfds: []const c.pollfd, start_idx: usize, ready_rc: c_int) void {
    const count = @min(tracked_count, MAX_TRACKED_POLL_FDS);
    if (count == 0) {
        has_cached_revents = false;
        return;
    }
    var p_idx = start_idx;
    for (0..count) |i| {
        const fd = tracked_fds[i];
        if (fd < 0 or p_idx >= pfds.len) {
            tracked_revents[i] = 0;
            continue;
        }
        if (ready_rc <= 0) {
            tracked_revents[i] = 0;
        } else {
            const rev = pfds[p_idx].revents;
            var mask: u8 = 0;
            if ((rev & c.POLL.IN) != 0) mask |= 1;
            if ((rev & c.POLL.OUT) != 0) mask |= 2;
            if ((rev & (c.POLL.ERR | c.POLL.NVAL)) != 0) mask |= 4;
            if ((rev & c.POLL.HUP) != 0) mask |= 8;
            tracked_revents[i] = mask;
        }
        p_idx += 1;
    }
    has_cached_revents = true;
}

fn syncHostPoll(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (count == 0 or args[0] == null) {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    }
    if (api.JSValueGetTypedArrayType(cx, args[0], null) != .kJSTypedArrayTypeInt32Array) {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    }
    const fds_obj = api.JSValueToObject(cx, args[0], null) orelse {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    };
    const arr_len = api.JSObjectGetTypedArrayLength(cx, fds_obj, null);
    const default_len_i: c_int = @intCast(@min(arr_len, @as(usize, @intCast(std.math.maxInt(c_int)))));
    const explicit = if (count >= 3) argInt(cx, count, args, 2, default_len_i) else default_len_i;
    const n_fds: usize = @min(@min(arr_len, @as(usize, @intCast(@max(0, explicit)))), MAX_TRACKED_POLL_FDS);
    if (n_fds == 0) {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    }
    const fds_bytes = typedArrayViewConst(cx, fds_obj) orelse {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    };
    if (fds_bytes.len < n_fds * @sizeOf(i32)) {
        tracked_count = 0;
        return api.JSValueMakeUndefined(cx);
    }
    const fds_slice: [*]const i32 = @ptrCast(@alignCast(fds_bytes.ptr));
    const want_out_slice: ?[]const u8 = if (count >= 2 and args[1] != null and api.JSValueGetTypedArrayType(cx, args[1], null) == .kJSTypedArrayTypeUint8Array) blk: {
        const wo_obj = api.JSValueToObject(cx, args[1], null) orelse break :blk null;
        const v = typedArrayViewConst(cx, wo_obj) orelse break :blk null;
        if (v.len < n_fds) break :blk null;
        break :blk v;
    } else null;
    for (0..n_fds) |i| {
        tracked_fds[i] = @intCast(fds_slice[i]);
        tracked_want_out[i] = if (want_out_slice) |slice| slice[i] else 0;
    }
    tracked_count = n_fds;
    has_cached_revents = false;
    return api.JSValueMakeUndefined(cx);
}

fn udpCreate(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fam = argInt(cx, count, args, 0, 4);
    const af: c_int = if (fam == 6) c.AF.INET6 else c.AF.INET;
    const fd = socket(af, c.SOCK.DGRAM, 0);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    configureNonBlocking(fd);
    if (af == c.AF.INET6) {
        var one: c_int = 1;
        _ = c.setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, @sizeOf(c_int));
    }
    return api.JSValueMakeNumber(cx, @floatFromInt(fd));
}

fn udpBind(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return errnoJson(cx, @intFromEnum(c.E.BADF));
    const host = if (count >= 2) readJsString(allocator, cx, args[1]) else null;
    defer if (host) |h| allocator.free(h);
    const port_i = argInt(cx, count, args, 2, 0);
    if (port_i < 0 or port_i > 65535) return errnoJson(cx, @intFromEnum(c.E.INVAL));
    const fam = argInt(cx, count, args, 3, 4);
    const reuse_addr = argBool(cx, count, args, 4, false);
    const reuse_port = argBool(cx, count, args, 5, false);

    if (reuse_addr) {
        var one: c_int = 1;
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    }
    if (reuse_port) {
        var one: c_int = 1;
        if (c.setsockopt(fd, c.SOL.SOCKET, SO_REUSEPORT_OPT, &one, @sizeOf(c_int)) != 0) {
            return errnoJson(cx, getErrno());
        }
    }

    const ep = parseEndpoint(host, @intCast(port_i), fam) orelse return errnoJson(cx, @intFromEnum(c.E.INVAL));
    if (c.bind(fd, &ep.addr.sa, ep.len) != 0) {
        return errnoJson(cx, getErrno());
    }

    var bound: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var bound_len: c.socklen_t = @sizeOf(SockAddrUnion);
    _ = c.getsockname(fd, &bound.sa, &bound_len);
    const fmt = formatSockAddr(&bound);

    var out_buf: [256]u8 = undefined;
    const json = std.fmt.bufPrint(
        &out_buf,
        "{{\"address\":\"{s}\",\"port\":{d},\"family\":\"{s}\"}}",
        .{ fmt.slice(), fmt.port, fmt.family },
    ) catch return api.JSValueMakeNull(cx);
    return makeJsString(cx, json);
}

fn udpConnect(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    const host = if (count >= 2) readJsString(allocator, cx, args[1]) else null;
    defer if (host) |h| allocator.free(h);
    const port_i = argInt(cx, count, args, 2, 0);
    const fam = argInt(cx, count, args, 3, 4);
    if (port_i < 0 or port_i > 65535) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    }

    const ep = parseEndpoint(host orelse (if (fam == 6) "::1" else "127.0.0.1"), @intCast(port_i), fam) orelse
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    if (connect(fd, &ep.addr.sa, ep.len) != 0) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    }
    return api.JSValueMakeNumber(cx, 0);
}

fn udpSendTo(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0 or count < 2 or args[1] == null) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    }
    if (api.JSValueGetTypedArrayType(cx, args[1], null) == .kJSTypedArrayTypeNone) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    }
    const obj = api.JSValueToObject(cx, args[1], null) orelse return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    const view = typedArrayViewConst(cx, obj) orelse return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    const base_len = view.len;
    const default_len_i: c_int = @intCast(@min(base_len, @as(usize, @intCast(std.math.maxInt(c_int)))));
    const off_i = argInt(cx, count, args, 2, 0);
    const len_i = argInt(cx, count, args, 3, default_len_i);
    const off: usize = @min(@as(usize, @intCast(@max(0, off_i))), base_len);
    const len: usize = @min(@as(usize, @intCast(@max(0, len_i))), base_len - off);

    const host = if (count >= 5) readJsString(allocator, cx, args[4]) else null;
    defer if (host) |h| allocator.free(h);
    const port_i = argInt(cx, count, args, 5, 0);
    const fam = argInt(cx, count, args, 6, 4);
    if (port_i < 0 or port_i > 65535) {
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
    }

    var dummy: u8 = 0;
    const data_ptr: *const anyopaque = if (len > 0) @ptrCast(view.ptr + off) else @ptrCast(&dummy);

    const n: isize = if (port_i > 0) blk: {
        const ep = parseEndpoint(host orelse (if (fam == 6) "::1" else "127.0.0.1"), @intCast(port_i), fam) orelse
            return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.INVAL))));
        break :blk sendto(fd, data_ptr, len, MSG_NOSIGNAL_FLAG, &ep.addr.sa, ep.len);
    } else c.send(fd, data_ptr, len, MSG_NOSIGNAL_FLAG);

    if (n >= 0) return api.JSValueMakeNumber(cx, @floatFromInt(n));
    const err = getErrno();
    if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
    return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
}

fn udpRecvFrom(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const fd = argInt(cx, count, args, 0, -1);
    if (fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(@intFromEnum(c.E.BADF))));
    const max_bytes_i = argInt(cx, count, args, 1, 65536);
    const max_bytes: usize = @intCast(@min(@max(max_bytes_i, 1), 256 * 1024));

    const allocator = std.heap.smp_allocator;
    const buf = allocator.alloc(u8, max_bytes) catch return api.JSValueMakeNull(cx);
    defer allocator.free(buf);

    var src: SockAddrUnion = std.mem.zeroes(SockAddrUnion);
    var src_len: c.socklen_t = @sizeOf(SockAddrUnion);
    const n = recvfrom(fd, buf.ptr, buf.len, 0, &src.sa, &src_len);
    if (n < 0) {
        const err = getErrno();
        if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
        return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(err)));
    }

    const un: usize = @intCast(n);
    const ta = api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, un, null) orelse return api.JSValueMakeNull(cx);
    api.JSValueProtect(cx, @ptrCast(ta));
    defer api.JSValueUnprotect(cx, @ptrCast(ta));
    if (un > 0) {
        if (api.JSObjectGetTypedArrayBytesPtr(cx, ta, null)) |dst| {
            @memcpy(@as([*]u8, @ptrCast(dst))[0..un], buf[0..un]);
        }
    }
    const fmt = formatSockAddr(&src);
    const addr_val = makeJsString(cx, fmt.slice());
    if (addr_val) |v| api.JSValueProtect(cx, v);
    defer if (addr_val) |v| api.JSValueUnprotect(cx, v);
    const fam_val = makeJsString(cx, fmt.family);
    if (fam_val) |v| api.JSValueProtect(cx, v);
    defer if (fam_val) |v| api.JSValueUnprotect(cx, v);
    const items = [_]?*JSValue{
        @ptrCast(ta),
        addr_val,
        api.JSValueMakeNumber(cx, @floatFromInt(fmt.port)),
        fam_val,
    };
    return @ptrCast(api.JSObjectMakeArray(cx, items.len, &items, null) orelse return api.JSValueMakeNull(cx));
}

fn setPropNum(ctx: *JSContextRef, obj: *JSObject, name: [:0]const u8, val: f64) void {
    const k = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(k);
    api.JSObjectSetProperty(ctx, obj, k, api.JSValueMakeNumber(ctx, val), 0, null);
}

fn makeErrObj(ctx: *JSContextRef, err_num: c_int) ?*JSValue {
    const obj = api.JSObjectMake(ctx, null, null) orelse return api.JSValueMakeNull(ctx);
    api.JSValueProtect(ctx, @ptrCast(obj));
    defer api.JSValueUnprotect(ctx, @ptrCast(obj));
    const e: c.E = @enumFromInt(err_num);
    var code_buf: [32]u8 = undefined;
    const code = std.fmt.bufPrint(&code_buf, "E{s}", .{@tagName(e)}) catch "EIO";
    const ek = api.JSStringCreateWithUTF8CString("error") orelse return @ptrCast(obj);
    defer api.JSStringRelease(ek);
    api.JSObjectSetProperty(ctx, obj, ek, makeJsString(ctx, code), 0, null);
    setPropNum(ctx, obj, "errno", -@as(f64, @floatFromInt(err_num)));
    return @ptrCast(obj);
}

fn unixSocketPair(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, _: usize, _: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    var sv: [2]c_int = .{ -1, -1 };
    if (socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &sv) != 0) {
        return makeErrObj(cx, getErrno());
    }
    for (sv) |fd| {
        _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
        const fl = c.fcntl(fd, c.F.GETFL);
        if (fl >= 0) _ = c.fcntl(fd, c.F.SETFL, fl | O_NONBLOCK_BIT);
        if (comptime builtin.os.tag == .macos) {
            var one: c_int = 1;
            _ = c.setsockopt(fd, c.SOL.SOCKET, SO_NOSIGPIPE_OPT, &one, @sizeOf(c_int));
        }
    }
    const obj = api.JSObjectMake(cx, null, null) orelse return null;
    setPropNum(cx, obj, "fd0", @floatFromInt(sv[0]));
    setPropNum(cx, obj, "fd1", @floatFromInt(sv[1]));
    return @ptrCast(obj);
}

fn dupFd(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return api.JSValueMakeNumber(cx, -1);
    const old_fd = argInt(cx, argc, argv, 0, -1);
    if (old_fd < 0) return api.JSValueMakeNumber(cx, -1);
    const new_fd = dup(old_fd);
    if (new_fd < 0) return api.JSValueMakeNumber(cx, -@as(f64, @floatFromInt(getErrno())));
    _ = c.fcntl(new_fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    return api.JSValueMakeNumber(cx, @floatFromInt(new_fd));
}

fn sendFd(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, exception: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 3) return makeErrObj(cx, @intFromEnum(c.E.INVAL));
    const ipc_fd = argInt(cx, argc, argv, 0, -1);
    const handle_fd = argInt(cx, argc, argv, 2, -1);
    if (ipc_fd < 0 or handle_fd < 0) return makeErrObj(cx, @intFromEnum(c.E.BADF));
    // Verify handle_fd is a valid open descriptor before sending
    if (c.fcntl(handle_fd, c.F.GETFD) < 0) return makeErrObj(cx, @intFromEnum(c.E.BADF));

    var fallback_byte = [1]u8{0x01};
    var payload: []const u8 = &fallback_byte;
    if (argv[1] != null and api.JSValueGetTypedArrayType(cx, argv[1], exception) == .kJSTypedArrayTypeUint8Array) {
        const obj = api.JSValueToObject(cx, argv[1], exception) orelse return makeErrObj(cx, @intFromEnum(c.E.INVAL));
        const len = api.JSObjectGetTypedArrayByteLength(cx, obj, exception);
        if (len > 0) {
            const off = api.JSObjectGetTypedArrayByteOffset(cx, obj, exception);
            const ptr = api.JSObjectGetTypedArrayBytesPtr(cx, obj, exception) orelse return makeErrObj(cx, @intFromEnum(c.E.INVAL));
            payload = @as([*]const u8, @ptrCast(ptr))[off .. off + len];
        }
    }

    var iov = [1]std.posix.iovec_const{.{
        .base = payload.ptr,
        .len = payload.len,
    }};
    const hdr_len = cmsgAlign(@sizeOf(CmsgHdr));
    const cmsg_len = hdr_len + @sizeOf(c_int);
    const cmsg_space = hdr_len + cmsgAlign(@sizeOf(c_int));
    var ctrl_buf: [64]u8 align(8) = @splat(0);
    const chdr: *CmsgHdr = @ptrCast(@alignCast(&ctrl_buf[0]));
    chdr.len = @intCast(cmsg_len);
    chdr.level = c.SOL.SOCKET;
    chdr.type = SCM_RIGHTS;
    @memcpy(ctrl_buf[hdr_len .. hdr_len + @sizeOf(c_int)], std.mem.asBytes(&handle_fd));

    var msg: c.msghdr_const = std.mem.zeroes(c.msghdr_const);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &ctrl_buf;
    msg.controllen = @intCast(cmsg_space);

    const n = c.sendmsg(ipc_fd, &msg, MSG_NOSIGNAL_FLAG);
    if (n < 0) {
        const err = getErrno();
        if (isWouldBlock(err)) return api.JSValueMakeNumber(cx, 0);
        return makeErrObj(cx, err);
    }
    return api.JSValueMakeNumber(cx, @floatFromInt(n));
}

fn recvFd(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, argc: usize, argv: [*c]const ?*JSValue, exception: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    if (argc < 1) return makeErrObj(cx, @intFromEnum(c.E.INVAL));
    const ipc_fd = argInt(cx, argc, argv, 0, -1);
    if (ipc_fd < 0) return makeErrObj(cx, @intFromEnum(c.E.BADF));
    const max_len_i = argInt(cx, argc, argv, 1, 4096);
    const max_len: usize = @intCast(@min(@max(max_len_i, 1), 262144));

    const allocator = std.heap.smp_allocator;
    const data_buf = allocator.alloc(u8, max_len) catch return makeErrObj(cx, @intFromEnum(c.E.NOMEM));
    defer allocator.free(data_buf);

    var iov = [1]std.posix.iovec{.{
        .base = data_buf.ptr,
        .len = data_buf.len,
    }};
    var ctrl_buf: [128]u8 align(8) = @splat(0);
    var msg: c.msghdr = std.mem.zeroes(c.msghdr);
    msg.iov = &iov;
    msg.iovlen = 1;
    msg.control = &ctrl_buf;
    msg.controllen = @intCast(ctrl_buf.len);

    const n = c.recvmsg(ipc_fd, &msg, 0);
    if (n < 0) {
        const err = getErrno();
        if (isWouldBlock(err)) return api.JSValueMakeNull(cx);
        return makeErrObj(cx, err);
    }

    var received_fd: c_int = -1;
    const ctrl_len: usize = @intCast(msg.controllen);
    const hdr_len = cmsgAlign(@sizeOf(CmsgHdr));
    if (ctrl_len >= hdr_len + @sizeOf(c_int)) {
        const chdr: *const CmsgHdr = @ptrCast(@alignCast(&ctrl_buf[0]));
        if (chdr.level == c.SOL.SOCKET and chdr.type == SCM_RIGHTS) {
            var fd_val: c_int = -1;
            @memcpy(std.mem.asBytes(&fd_val), ctrl_buf[hdr_len .. hdr_len + @sizeOf(c_int)]);
            if (fd_val >= 0) {
                _ = c.fcntl(fd_val, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
                const fl = c.fcntl(fd_val, c.F.GETFL);
                if (fl >= 0) _ = c.fcntl(fd_val, c.F.SETFL, fl | O_NONBLOCK_BIT);
                received_fd = fd_val;
            }
        }
    }

    const obj = api.JSObjectMake(cx, null, null) orelse return null;
    api.JSValueProtect(cx, @ptrCast(obj));
    defer api.JSValueUnprotect(cx, @ptrCast(obj));
    const out_len: usize = @intCast(n);
    const arr = api.JSObjectMakeTypedArray(cx, .kJSTypedArrayTypeUint8Array, out_len, exception) orelse return null;
    api.JSValueProtect(cx, @ptrCast(arr));
    defer api.JSValueUnprotect(cx, @ptrCast(arr));
    if (out_len > 0) {
        const ptr = api.JSObjectGetTypedArrayBytesPtr(cx, arr, exception) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(ptr))[0..out_len], data_buf[0..out_len]);
    }
    const dk = api.JSStringCreateWithUTF8CString("data") orelse return null;
    defer api.JSStringRelease(dk);
    api.JSObjectSetProperty(cx, obj, dk, @ptrCast(arr), 0, null);
    setPropNum(cx, obj, "fd", @floatFromInt(received_fd));
    setPropNum(cx, obj, "bytes", @floatFromInt(out_len));
    return @ptrCast(obj);
}

fn setFn(ctx: *JSContextRef, obj: *JSObject, name: [:0]const u8, cb: api.JSObjectCallAsFunctionCallback) void {
    const js_name = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(js_name);
    const fn_obj = api.JSObjectMakeFunctionWithCallback(ctx, js_name, cb) orelse return;
    api.JSObjectSetProperty(ctx, obj, js_name, @ptrCast(fn_obj), 0, null);
}

fn errnoNameFn(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: api.ExceptionRef) callconv(.c) ?*JSValue {
    const cx = ctx orelse return null;
    const err_i = argInt(cx, count, args, 0, 0);
    const abs_err: c_int = if (err_i < 0) (0 -| err_i) else err_i;
    if (abs_err == @intFromEnum(c.E.INPROGRESS)) return makeJsString(cx, "EINPROGRESS");
    return makeJsString(cx, errnoCodeName(abs_err));
}

pub fn install(ctx: *JSContextRef, global: *opaques.JSGlobalObject) void {
    const host_obj = api.JSObjectMake(ctx, null, null) orelse return;
    api.JSValueProtect(ctx, @ptrCast(host_obj));
    defer api.JSValueUnprotect(ctx, @ptrCast(host_obj));
    setFn(ctx, host_obj, "errnoName", errnoNameFn);
    setFn(ctx, host_obj, "tcpListen", tcpListen);
    setFn(ctx, host_obj, "ipcListen", ipcListen);
    setFn(ctx, host_obj, "tcpAccept", tcpAccept);
    setFn(ctx, host_obj, "tcpConnect", tcpConnect);
    setFn(ctx, host_obj, "ipcConnect", ipcConnect);
    setFn(ctx, host_obj, "checkConnect", checkConnect);
    setFn(ctx, host_obj, "read", sockRead);
    setFn(ctx, host_obj, "fdRead", fdRead);
    setFn(ctx, host_obj, "discard", sockDiscard);
    setFn(ctx, host_obj, "write", sockWrite);
    setFn(ctx, host_obj, "writev", sockWritev);
    setFn(ctx, host_obj, "writeString", sockWriteString);
    setFn(ctx, host_obj, "shutdownWrite", sockShutdownWrite);
    setFn(ctx, host_obj, "close", sockClose);
    setFn(ctx, host_obj, "sockAddr", sockAddr);
    setFn(ctx, host_obj, "setOpt", sockSetOpt);
    setFn(ctx, host_obj, "poll", sockPoll);
    setFn(ctx, host_obj, "syncHostPoll", syncHostPoll);
    setFn(ctx, host_obj, "udpCreate", udpCreate);
    setFn(ctx, host_obj, "udpBind", udpBind);
    setFn(ctx, host_obj, "udpConnect", udpConnect);
    setFn(ctx, host_obj, "udpSendTo", udpSendTo);
    setFn(ctx, host_obj, "udpRecvFrom", udpRecvFrom);
    setFn(ctx, host_obj, "unixSocketPair", unixSocketPair);
    setFn(ctx, host_obj, "dupFd", dupFd);
    setFn(ctx, host_obj, "sendFd", sendFd);
    setFn(ctx, host_obj, "recvFd", recvFd);

    const key = api.JSStringCreateWithUTF8CString("__home_tool_sockets") orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, @ptrCast(global), key, @ptrCast(host_obj), 0, null);
}
