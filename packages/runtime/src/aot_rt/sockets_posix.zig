//! The socket calls of the HTTP server in `abi.zig`, on macOS and Linux.
//! `sockets_win32.zig` has the same calls for Windows.

const std = @import("std");

pub const Socket = std.posix.fd_t;
pub const invalid: Socket = -1;

pub const PollFd = std.posix.pollfd;
pub const POLL = std.posix.POLL;

pub const Listener = struct {
    socket: Socket,
    port: u16,
};

/// How long a client may leave a response unread before it loses the connection.
const send_timeout_ms = 5000;

/// Listens on 127.0.0.1. Port 0 takes any free port.
pub fn listenLoopback(port: u16, backlog: c_uint) ?Listener {
    // Ignore SIGPIPE so client disconnects never terminate the server process.
    const act = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &act, null);

    const sock_rc = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (sock_rc < 0) return null;
    const fd: Socket = @intCast(sock_rc);
    var one: c_int = 1;
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int));

    var addr: std.posix.sockaddr.in = std.mem.zeroes(std.posix.sockaddr.in);
    addr.family = std.posix.AF.INET;
    addr.port = std.mem.nativeToBig(u16, port);
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001); // 127.0.0.1
    if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) != 0 or std.c.listen(fd, backlog) != 0) {
        close(fd);
        return null;
    }
    var bound_addr: std.posix.sockaddr.in = std.mem.zeroes(std.posix.sockaddr.in);
    var bound_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
    const named = std.c.getsockname(fd, @ptrCast(&bound_addr), &bound_len) == 0;
    return .{ .socket = fd, .port = if (named) std.mem.bigToNative(u16, bound_addr.port) else port };
}

pub fn accept(listener: Socket) ?Socket {
    const rc = std.c.accept(listener, null, null);
    return if (rc < 0) null else @intCast(rc);
}

pub fn setNonBlocking(fd: Socket) void {
    const fl = std.c.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    if (fl >= 0) {
        const o_nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        _ = std.c.fcntl(fd, std.posix.F.SETFL, fl | o_nonblock);
    }
}

pub fn setNoDelay(fd: Socket) void {
    var one: c_int = 1;
    _ = std.c.setsockopt(fd, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, @ptrCast(&one), @sizeOf(c_int));
}

/// The number of sockets with events, 0 after `timeout_ms`, negative on failure.
pub fn poll(fds: []PollFd, timeout_ms: c_int) c_int {
    return std.c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
}

/// The number of bytes read, 0 once the other side is done.
pub fn receive(fd: Socket, buf: []u8) error{ WouldBlock, Failed }!usize {
    const n = std.c.read(fd, buf.ptr, buf.len);
    if (n >= 0) return @intCast(n);
    if (std.c._errno().* == @intFromEnum(std.c.E.AGAIN)) return error.WouldBlock;
    return error.Failed;
}

/// Sends all of `bytes`, waiting while the socket's buffer is full. When that
/// fails the connection is shut down, so the client sees it end instead of
/// taking the next response for the missing part.
pub fn send(fd: Socket, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes.ptr + off, bytes.len - off);
        if (n >= 0) {
            off += @intCast(n);
            continue;
        }
        const code = std.c._errno().*;
        if (code == @intFromEnum(std.c.E.INTR)) continue;
        if (code == @intFromEnum(std.c.E.AGAIN)) {
            var fds = [1]PollFd{.{ .fd = fd, .events = POLL.OUT, .revents = 0 }};
            const ready = poll(&fds, send_timeout_ms);
            if (ready > 0 and (fds[0].revents & POLL.OUT) != 0) continue;
            if (ready < 0 and std.c._errno().* == @intFromEnum(std.c.E.INTR)) continue;
        }
        _ = std.c.shutdown(fd, std.posix.SHUT.RDWR);
        return;
    }
}

pub fn close(fd: Socket) void {
    _ = std.c.close(fd);
}
