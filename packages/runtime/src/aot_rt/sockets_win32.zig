//! The socket calls of the HTTP server in `abi.zig`, on Windows.
//! `sockets_posix.zig` has the same calls for macOS and Linux.
//!
//! A Windows socket is not a file descriptor of the C runtime: `read`, `write`
//! and `close` do not take one, and errors are in `WSAGetLastError`, not `errno`.

const std = @import("std");

pub const Socket = enum(usize) { _ };
pub const invalid: Socket = @enumFromInt(std.math.maxInt(usize));

pub const PollFd = extern struct {
    fd: Socket,
    events: i16,
    revents: i16,
};

pub const POLL = struct {
    pub const IN: i16 = 0x0300; // POLLRDNORM | POLLRDBAND
    pub const OUT: i16 = 0x0010; // POLLWRNORM
    pub const ERR: i16 = 0x0001;
    pub const HUP: i16 = 0x0002;
    pub const NVAL: i16 = 0x0004;
};

pub const Listener = struct {
    socket: Socket,
    port: u16,
};

const SockAddrIn = extern struct {
    family: u16 = AF_INET,
    port: u16 = 0,
    addr: u32 = 0,
    zero: [8]u8 = @splat(0),
};

const AF_INET = 2;
const SOCK_STREAM = 1;
const IPPROTO_TCP = 6;
const TCP_NODELAY = 1;
const SD_BOTH = 2;
const FIONBIO: c_long = @bitCast(@as(c_ulong, 0x8004_667e));
const WSAEWOULDBLOCK = 10035;

/// How long a client may leave a response unread before it loses the connection.
const send_timeout_ms = 5000;

extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) c_int;
extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
extern "ws2_32" fn WSAPoll(fds: [*]PollFd, len: c_ulong, timeout_ms: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
extern "ws2_32" fn bind(s: Socket, addr: *const SockAddrIn, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn listen(s: Socket, backlog: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn getsockname(s: Socket, addr: *SockAddrIn, len: *c_int) callconv(.winapi) c_int;
extern "ws2_32" fn ioctlsocket(s: Socket, cmd: c_long, arg: *c_ulong) callconv(.winapi) c_int;
extern "ws2_32" fn setsockopt(s: Socket, level: c_int, name: c_int, value: *const c_int, len: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn recv(s: Socket, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn shutdown(s: Socket, how: c_int) callconv(.winapi) c_int;
extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;

// These names are taken by the functions below.
const winsock = struct {
    extern "ws2_32" fn accept(s: Socket, addr: ?*anyopaque, len: ?*c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn send(s: Socket, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
};

/// Listens on 127.0.0.1. Port 0 takes any free port.
///
/// Without `SO_REUSEADDR`: on Windows it lets two programs share a port, and a
/// port whose last connections are still closing can be bound without it.
pub fn listenLoopback(port: u16, backlog: c_uint) ?Listener {
    // Counted by the system, so once per server is fine. It ends with the process.
    var data: [512]u8 align(@alignOf(usize)) = undefined; // WSADATA takes 408 bytes.
    if (WSAStartup(0x0202, &data) != 0) return null;

    const s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == invalid) return null;
    const addr: SockAddrIn = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7f000001), // 127.0.0.1
    };
    if (bind(s, &addr, @sizeOf(SockAddrIn)) != 0 or listen(s, @intCast(backlog)) != 0) {
        close(s);
        return null;
    }
    var bound: SockAddrIn = .{};
    var bound_len: c_int = @sizeOf(SockAddrIn);
    const named = getsockname(s, &bound, &bound_len) == 0;
    return .{ .socket = s, .port = if (named) std.mem.bigToNative(u16, bound.port) else port };
}

pub fn accept(listener: Socket) ?Socket {
    const s = winsock.accept(listener, null, null);
    return if (s == invalid) null else s;
}

pub fn setNonBlocking(s: Socket) void {
    var on: c_ulong = 1;
    _ = ioctlsocket(s, FIONBIO, &on);
}

pub fn setNoDelay(s: Socket) void {
    const on: c_int = 1;
    _ = setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &on, @sizeOf(c_int));
}

/// The number of sockets with events, 0 after `timeout_ms`, negative on failure.
pub fn poll(fds: []PollFd, timeout_ms: c_int) c_int {
    return WSAPoll(fds.ptr, @intCast(fds.len), timeout_ms);
}

/// The number of bytes read, 0 once the other side is done.
pub fn receive(s: Socket, buf: []u8) error{ WouldBlock, Failed }!usize {
    const n = recv(s, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))), 0);
    if (n >= 0) return @intCast(n);
    if (WSAGetLastError() == WSAEWOULDBLOCK) return error.WouldBlock;
    return error.Failed;
}

/// Sends all of `bytes`. When that fails the connection is shut down, so the
/// client sees it end instead of taking the next response for the missing part.
pub fn send(s: Socket, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = winsock.send(s, bytes.ptr + off, @intCast(@min(bytes.len - off, 1 << 30)), 0);
        if (n >= 0) {
            off += @intCast(n);
            continue;
        }
        if (WSAGetLastError() == WSAEWOULDBLOCK) {
            var fds = [1]PollFd{.{ .fd = s, .events = POLL.OUT, .revents = 0 }};
            if (poll(&fds, send_timeout_ms) > 0 and (fds[0].revents & POLL.OUT) != 0) continue;
        }
        _ = shutdown(s, SD_BOTH);
        return;
    }
}

pub fn close(s: Socket) void {
    _ = closesocket(s);
}
