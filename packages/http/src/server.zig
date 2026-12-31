// Home HTTP Multi-Core Non-Blocking Server
//
// Features:
// - One independent accept + non-blocking poll() event loop per core via SO_REUSEPORT
// - Non-blocking client sockets: slow or stalled clients never block other requests
// - Incremental streaming request header & body accumulation (Content-Length and
//   Transfer-Encoding: chunked) with configurable max body limit (no 8 KiB cap)
// - Configurable bind address (host + port, including ephemeral port 0)
// - HTTP/1.1 Keep-Alive, middleware stack, routing, static file serving, and WebSocket

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Method = @import("method.zig").Method;
pub const Request = @import("request.zig").Request;
pub const Response = @import("response.zig").Response;
const Router = @import("router.zig").Router;
const Handler = @import("router.zig").Handler;
const MiddlewareStack = @import("middleware.zig").Stack;

const c_sock = struct {
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
    extern "c" fn bind(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, addrlen: ?*u32) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, addrlen: u32) c_int;
    extern "c" fn getsockname(fd: c_int, addr: *anyopaque, addrlen: *u32) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
    extern "c" fn poll(fds: [*]PollFd, nfds: u32, timeout_ms: c_int) c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn nanosleep(req: *const std.c.timespec, rem: ?*std.c.timespec) c_int;

    const AF_INET: c_int = 2;
    const SOCK_STREAM: c_int = 1;
    const IPPROTO_TCP: c_int = 6;
    const TCP_NODELAY: c_int = 1;

    const SOL_SOCKET: c_int = if (builtin.os.tag == .macos) 0xffff else 1;
    const SO_REUSEADDR: c_int = if (builtin.os.tag == .macos) 0x0004 else 2;
    const SO_REUSEPORT: c_int = if (builtin.os.tag == .macos) 0x0200 else 15;

    const F_GETFL: c_int = 3;
    const F_SETFL: c_int = 4;
    const O_NONBLOCK: c_int = if (builtin.os.tag == .macos) 0x0004 else 0x0800;

    const POLLIN: i16 = 0x0001;
    const POLLOUT: i16 = 0x0004;
    const POLLERR: i16 = 0x0008;
    const POLLHUP: i16 = 0x0010;
    const POLLNVAL: i16 = 0x0020;

    const PollFd = extern struct {
        fd: c_int,
        events: i16,
        revents: i16,
    };

    const SockAddrIn = extern struct {
        len_or_family: u16,
        port_be: u16,
        addr_be: u32,
        zero: [8]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },

        fn init(ip: [4]u8, port: u16) SockAddrIn {
            const family_field: u16 = if (builtin.os.tag == .macos)
                (@as(u16, 2) << 8) | 16 // sin_len=16, sin_family=AF_INET(2) in little-endian
            else
                2; // sin_family=AF_INET(2)
            return .{
                .len_or_family = family_field,
                .port_be = std.mem.nativeToBig(u16, port),
                .addr_be = std.mem.bytesToValue(u32, &ip),
            };
        }

        fn getPort(self: SockAddrIn) u16 {
            return std.mem.bigToNative(u16, self.port_be);
        }
    };

    fn setNonBlocking(fd: c_int) bool {
        const flags = fcntl(fd, F_GETFL);
        if (flags < 0) return false;
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0;
    }

    fn sleepMs(ms: u64) void {
        const ts = std.c.timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1_000_000),
        };
        _ = nanosleep(&ts, null);
    }

    fn getErrno() std.c.E {
        return @enumFromInt(@as(u16, @intCast(std.c._errno().*)));
    }
};

fn parseIpv4(host: []const u8) ![4]u8 {
    if (std.mem.eql(u8, host, "localhost")) return .{ 127, 0, 0, 1 };
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    var idx: usize = 0;
    while (it.next()) |part| {
        if (idx >= 4) return error.InvalidIpAddress;
        out[idx] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidIpAddress;
        idx += 1;
    }
    if (idx != 4) return error.InvalidIpAddress;
    return out;
}

/// MIME type mappings for static file serving
const MimeTypes = struct {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ ".html", "text/html" },
        .{ ".htm", "text/html" },
        .{ ".css", "text/css" },
        .{ ".js", "application/javascript" },
        .{ ".json", "application/json" },
        .{ ".xml", "application/xml" },
        .{ ".txt", "text/plain" },
        .{ ".png", "image/png" },
        .{ ".jpg", "image/jpeg" },
        .{ ".jpeg", "image/jpeg" },
        .{ ".gif", "image/gif" },
        .{ ".svg", "image/svg+xml" },
        .{ ".ico", "image/x-icon" },
        .{ ".webp", "image/webp" },
        .{ ".woff", "font/woff" },
        .{ ".woff2", "font/woff2" },
        .{ ".ttf", "font/ttf" },
        .{ ".eot", "application/vnd.ms-fontobject" },
        .{ ".pdf", "application/pdf" },
        .{ ".zip", "application/zip" },
        .{ ".mp3", "audio/mpeg" },
        .{ ".mp4", "video/mp4" },
        .{ ".webm", "video/webm" },
        .{ ".wasm", "application/wasm" },
    });

    pub fn get(extension: []const u8) []const u8 {
        return map.get(extension) orelse "application/octet-stream";
    }
};

/// WebSocket frame opcodes
pub const WebSocketOpcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
};

/// WebSocket connection handler
pub const WebSocketHandler = *const fn (*WebSocketConnection) void;

/// WebSocket connection for bidirectional communication
pub const WebSocketConnection = struct {
    fd: c_int,
    allocator: std.mem.Allocator,
    is_open: bool,

    pub fn init(fd: c_int, allocator: std.mem.Allocator) WebSocketConnection {
        return .{
            .fd = fd,
            .allocator = allocator,
            .is_open = true,
        };
    }

    pub fn sendText(self: *WebSocketConnection, message: []const u8) !void {
        try self.sendFrame(.text, message);
    }

    pub fn sendBinary(self: *WebSocketConnection, data: []const u8) !void {
        try self.sendFrame(.binary, data);
    }

    pub fn close(self: *WebSocketConnection) !void {
        if (self.is_open) {
            try self.sendFrame(.close, "");
            self.is_open = false;
        }
    }

    fn sendFrame(self: *WebSocketConnection, opcode: WebSocketOpcode, data: []const u8) !void {
        var frame = std.ArrayList(u8).empty;
        defer frame.deinit(self.allocator);

        try frame.append(self.allocator, 0x80 | @as(u8, @intFromEnum(opcode)));
        if (data.len < 126) {
            try frame.append(self.allocator, @intCast(data.len));
        } else if (data.len <= 65535) {
            try frame.append(self.allocator, 126);
            const len_be = std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(data.len)));
            try frame.appendSlice(self.allocator, &len_be);
        } else {
            try frame.append(self.allocator, 127);
            const len_be = std.mem.toBytes(std.mem.nativeToBig(u64, @intCast(data.len)));
            try frame.appendSlice(self.allocator, &len_be);
        }
        try frame.appendSlice(self.allocator, data);

        var written: usize = 0;
        while (written < frame.items.len) {
            const n = c_sock.write(self.fd, frame.items[written..].ptr, frame.items.len - written);
            if (n <= 0) return error.WriteFailed;
            written += @intCast(n);
        }
    }
};

/// WebSocket message
pub const WebSocketMessage = struct {
    opcode: WebSocketOpcode,
    data: []u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *WebSocketMessage) void {
        self.allocator.free(self.data);
    }

    pub fn asText(self: *const WebSocketMessage) []const u8 {
        return self.data;
    }
};

/// Static file server configuration
pub const StaticConfig = struct {
    root_path: []const u8,
    index_file: []const u8 = "index.html",
    cache_control: ?[]const u8 = null,
    enable_directory_listing: bool = false,
};

/// Per-connection non-blocking HTTP state machine.
const ClientConn = struct {
    fd: c_int,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    write_buf: std.ArrayListUnmanaged(u8) = .empty,
    write_pos: usize = 0,
    close_after_write: bool = false,
    last_activity_ms: i64 = 0,

    fn deinit(self: *ClientConn, alloc: std.mem.Allocator) void {
        if (self.fd >= 0) {
            _ = c_sock.close(self.fd);
            self.fd = -1;
        }
        self.read_buf.deinit(alloc);
        self.write_buf.deinit(alloc);
    }
};

fn monotonicMillis() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) == 0) {
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
    }
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) == 0) {
        return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
    }
    return 0;
}

fn allocZ(alloc: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try alloc.allocSentinel(u8, s.len, 0);
    @memcpy(buf, s);
    return buf;
}

fn isHttpTokenChar(c: u8) bool {
    return switch (c) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        '0'...'9', 'A'...'Z', 'a'...'z' => true,
        else => false,
    };
}

fn isAsciiDigitsOnly(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

const ParsedRequestHeader = struct {
    method: Method,
    uri: []const u8,
    header_end: usize,
    content_length: usize,
    is_chunked: bool,
    keep_alive: bool,
    headers_block: []const u8,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn parseHeaderPrefix(buf: []const u8) !?ParsedRequestHeader {
    const end_idx = std.mem.indexOf(u8, buf, "\r\n\r\n") orelse return null;
    const headers_block = buf[0..end_idx];

    var lines = std.mem.splitSequence(u8, headers_block, "\r\n");
    const req_line = lines.next() orelse return error.InvalidRequest;
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method_str = parts.next() orelse return error.InvalidRequest;
    const uri = parts.next() orelse return error.InvalidRequest;
    const version_str = parts.next() orelse return error.InvalidRequest;
    // RFC 9112 §3: reject trailing tokens on request-line and unknown HTTP versions.
    if (parts.next() != null or uri.len == 0) return error.InvalidRequest;
    if (!std.mem.eql(u8, version_str, "HTTP/1.1") and !std.mem.eql(u8, version_str, "HTTP/1.0")) {
        return error.InvalidRequest;
    }
    const method = Method.fromString(method_str) orelse return error.InvalidMethod;

    var content_length: usize = 0;
    var has_content_length = false;
    var has_transfer_encoding = false;
    var is_chunked = false;
    var keep_alive = std.mem.eql(u8, version_str, "HTTP/1.1");

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidRequest;
        // RFC 9112 §5.1: NO whitespace allowed between header field-name and colon; enforce tchar.
        const name = line[0..colon];
        if (name.len == 0) return error.InvalidRequest;
        for (name) |ch| {
            if (!isHttpTokenChar(ch)) return error.InvalidRequest;
        }
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            // Reject non-digit (e.g. "+5"), duplicate, or comma-separated Content-Length (RFC 9112 §6.3)
            if (!isAsciiDigitsOnly(val)) return error.InvalidContentLength;
            const parsed_cl = std.fmt.parseInt(usize, val, 10) catch return error.InvalidContentLength;
            if (has_content_length) return error.InvalidContentLength;
            has_content_length = true;
            content_length = parsed_cl;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            // Reject duplicate Transfer-Encoding headers to prevent smuggling
            if (has_transfer_encoding) return error.InvalidTransferEncoding;
            has_transfer_encoding = true;
            if (std.ascii.eqlIgnoreCase(val, "chunked")) {
                is_chunked = true;
            } else {
                return error.InvalidTransferEncoding;
            }
        } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
            if (std.ascii.eqlIgnoreCase(val, "close")) {
                keep_alive = false;
            } else if (std.ascii.eqlIgnoreCase(val, "keep-alive")) {
                keep_alive = true;
            }
        }
    }

    // RFC 9112 §6.3: reject messages containing both Transfer-Encoding and Content-Length
    if (has_transfer_encoding and has_content_length) {
        return error.ConflictingContentLength;
    }

    return ParsedRequestHeader{
        .method = method,
        .uri = uri,
        .header_end = end_idx + 4,
        .content_length = content_length,
        .is_chunked = is_chunked,
        .keep_alive = keep_alive,
        .headers_block = headers_block,
    };
}

/// Incrementally decode HTTP/1.1 chunked transfer-encoding from `raw`.
/// Returns `null` if more bytes are still needed; returns `{ body, consumed }` when complete.
fn tryDecodeChunked(alloc: std.mem.Allocator, raw: []const u8, max_body_bytes: usize) !?struct { body: []u8, consumed: usize } {
    var body = std.ArrayList(u8).empty;
    errdefer body.deinit(alloc);

    var pos: usize = 0;
    while (true) {
        const line_end = std.mem.indexOfPos(u8, raw, pos, "\r\n") orelse {
            body.deinit(alloc);
            return null;
        };
        const size_line = std.mem.trim(u8, raw[pos..line_end], " \t");
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const chunk_size = std.fmt.parseInt(usize, size_line[0..semi], 16) catch return error.InvalidChunkedEncoding;
        pos = line_end + 2;

        if (chunk_size == 0) {
            // Expect final CRLF after optional trailers.
            if (raw.len - pos < 2) {
                body.deinit(alloc);
                return null;
            }
            if (std.mem.eql(u8, raw[pos .. pos + 2], "\r\n")) {
                return .{ .body = try body.toOwnedSlice(alloc), .consumed = pos + 2 };
            }
            const trailer_end = std.mem.indexOfPos(u8, raw, pos, "\r\n\r\n") orelse {
                body.deinit(alloc);
                return null;
            };
            return .{ .body = try body.toOwnedSlice(alloc), .consumed = trailer_end + 4 };
        }

        if (chunk_size > max_body_bytes - body.items.len) {
            return error.PayloadTooLarge;
        }
        const remaining = raw.len - pos;
        if (remaining < 2 or chunk_size > remaining - 2) {
            body.deinit(alloc);
            return null;
        }
        if (!std.mem.eql(u8, raw[pos + chunk_size .. pos + chunk_size + 2], "\r\n")) {
            return error.InvalidChunkedEncoding;
        }
        try body.appendSlice(alloc, raw[pos .. pos + chunk_size]);
        pos += chunk_size + 2; // skip trailing CRLF
    }
}

/// Multi-core non-blocking HTTP Server
pub const Server = struct {
    router: Router,
    middleware: MiddlewareStack,
    allocator: std.mem.Allocator,
    host_ip: [4]u8,
    port: u16,
    bound_port: std.atomic.Value(u16),
    worker_count: usize,
    max_body_bytes: usize,
    max_header_bytes: usize = 64 * 1024,
    max_write_buf_bytes: usize = 16 * 1024 * 1024,
    idle_timeout_ms: i64 = 30_000,
    is_running: bool,
    static_config: ?StaticConfig,
    websocket_handlers: std.StringHashMap(WebSocketHandler),
    shutdown_requested: std.atomic.Value(bool),
    active_connections: std.atomic.Value(u32),
    workers_ready: std.atomic.Value(u32),

    pub fn init(allocator: std.mem.Allocator) !Server {
        const detected = std.Thread.getCpuCount() catch 4;
        return .{
            .router = Router.init(allocator),
            .middleware = MiddlewareStack.init(allocator),
            .allocator = allocator,
            .host_ip = .{ 127, 0, 0, 1 },
            .port = 3000,
            .bound_port = std.atomic.Value(u16).init(0),
            .worker_count = @max(@as(usize, 1), @min(detected, 8)),
            .max_body_bytes = 16 * 1024 * 1024, // 16 MiB streaming request body ceiling
            .is_running = false,
            .static_config = null,
            .websocket_handlers = std.StringHashMap(WebSocketHandler).init(allocator),
            .shutdown_requested = std.atomic.Value(bool).init(false),
            .active_connections = std.atomic.Value(u32).init(0),
            .workers_ready = std.atomic.Value(u32).init(0),
        };
    }

    pub fn deinit(self: *Server) void {
        self.router.deinit();
        self.middleware.deinit();
        self.websocket_handlers.deinit();
    }

    /// Configure the bind address (`"0.0.0.0"`, `"127.0.0.1"`, etc.) and port.
    pub fn setAddress(self: *Server, host: []const u8, port: u16) !void {
        self.host_ip = try parseIpv4(host);
        self.port = port;
    }

    /// Configure the bind host without changing port.
    pub fn setHost(self: *Server, host: []const u8) !void {
        self.host_ip = try parseIpv4(host);
    }

    /// Configure the number of per-core `SO_REUSEPORT` worker accept loops.
    pub fn setWorkerCount(self: *Server, workers: usize) void {
        self.worker_count = @max(@as(usize, 1), workers);
    }

    /// Configure maximum streaming request body size in bytes.
    pub fn setMaxBodyBytes(self: *Server, max_bytes: usize) void {
        self.max_body_bytes = max_bytes;
    }

    /// Configure static file serving
    pub fn static(self: *Server, root_path: []const u8) void {
        self.static_config = .{ .root_path = root_path };
    }

    pub fn staticWithConfig(self: *Server, config: StaticConfig) void {
        self.static_config = config;
    }

    pub fn ws(self: *Server, path: []const u8, handler: WebSocketHandler) !void {
        try self.websocket_handlers.put(path, handler);
    }

    pub fn get(self: *Server, path: []const u8, handler: Handler) !void {
        try self.router.get(path, handler);
    }

    pub fn post(self: *Server, path: []const u8, handler: Handler) !void {
        try self.router.post(path, handler);
    }

    pub fn put(self: *Server, path: []const u8, handler: Handler) !void {
        try self.router.put(path, handler);
    }

    pub fn delete(self: *Server, path: []const u8, handler: Handler) !void {
        try self.router.delete(path, handler);
    }

    pub fn patch(self: *Server, path: []const u8, handler: Handler) !void {
        try self.router.patch(path, handler);
    }

    pub fn use(self: *Server, name: []const u8, handler: anytype) !void {
        try self.middleware.use(name, handler);
    }

    /// Start serving on the configured host (defaults to 127.0.0.1) and `port`.
    pub fn listen(self: *Server, port: u16) !void {
        self.port = port;
        try self.listenAndServe();
    }

    /// Start serving on an explicit `host` and `port`.
    pub fn listenOn(self: *Server, host: []const u8, port: u16) !void {
        try self.setAddress(host, port);
        try self.listenAndServe();
    }

    fn createListenSocket(self: *const Server, port: u16) !struct { fd: c_int, actual_port: u16 } {
        const fd = c_sock.socket(c_sock.AF_INET, c_sock.SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = c_sock.close(fd);

        const one: c_int = 1;
        _ = c_sock.setsockopt(fd, c_sock.SOL_SOCKET, c_sock.SO_REUSEADDR, &one, @sizeOf(c_int));
        _ = c_sock.setsockopt(fd, c_sock.SOL_SOCKET, c_sock.SO_REUSEPORT, &one, @sizeOf(c_int));
        if (!c_sock.setNonBlocking(fd)) return error.FcntlFailed;

        var addr = c_sock.SockAddrIn.init(self.host_ip, port);
        if (c_sock.bind(fd, &addr, @sizeOf(c_sock.SockAddrIn)) < 0) {
            return error.BindFailed;
        }
        if (c_sock.listen(fd, 1024) < 0) {
            return error.ListenFailed;
        }

        var bound_addr: c_sock.SockAddrIn = undefined;
        var bound_len: u32 = @sizeOf(c_sock.SockAddrIn);
        if (c_sock.getsockname(fd, &bound_addr, &bound_len) < 0) {
            return error.GetSockNameFailed;
        }

        return .{ .fd = fd, .actual_port = bound_addr.getPort() };
    }

    /// Start `worker_count` per-core non-blocking event loops.
    ///
    /// - On Linux: each worker binds its own `SO_REUSEPORT` listener so the
    ///   kernel hashes incoming connections across all cores with zero central bottleneck.
    /// - On macOS/BSD (where XNU `SO_REUSEPORT` delivers all TCP SYNs to a single
    ///   listener): a lightweight non-blocking acceptor distributes accepted sockets
    ///   round-robin across `worker_count` independent per-core `poll()` loops via
    ///   per-worker wake pipes, achieving linear multi-core request scaling.
    pub fn listenAndServe(self: *Server) !void {
        self.shutdown_requested.store(false, .release);
        self.workers_ready.store(0, .release);
        self.is_running = true;
        defer self.is_running = false;

        // Bind primary socket first so ephemeral port 0 resolves cleanly.
        const primary = try self.createListenSocket(self.port);
        const actual_port = primary.actual_port;
        self.bound_port.store(actual_port, .release);

        if (self.worker_count == 1) {
            self.workerLoop(primary.fd, -1);
            return;
        }

        if (comptime builtin.os.tag == .linux) {
            const extra_workers = self.worker_count - 1;
            const threads = try self.allocator.alloc(std.Thread, extra_workers);
            defer self.allocator.free(threads);

            var spawned: usize = 0;
            errdefer {
                self.shutdown_requested.store(true, .release);
                for (threads[0..spawned]) |t| t.join();
                _ = c_sock.close(primary.fd);
            }
            while (spawned < extra_workers) : (spawned += 1) {
                const w_sock = try self.createListenSocket(actual_port);
                threads[spawned] = try std.Thread.spawn(.{}, workerLoop, .{ self, w_sock.fd, -1 });
            }
            self.workerLoop(primary.fd, -1);
            for (threads[0..spawned]) |t| t.join();
            return;
        }

        // macOS / BSD: dedicated acceptor distributes accepted client fds round-robin
        // across `worker_count` independent per-core non-blocking poll() worker loops.
        defer _ = c_sock.close(primary.fd);

        const pipes = try self.allocator.alloc([2]c_int, self.worker_count);
        defer self.allocator.free(pipes);
        var created_pipes: usize = 0;
        errdefer for (pipes[0..created_pipes]) |p| {
            _ = c_sock.close(p[0]);
            _ = c_sock.close(p[1]);
        };
        while (created_pipes < self.worker_count) : (created_pipes += 1) {
            if (c_sock.pipe(&pipes[created_pipes]) < 0) return error.PipeFailed;
            _ = c_sock.setNonBlocking(pipes[created_pipes][0]);
            _ = c_sock.setNonBlocking(pipes[created_pipes][1]);
        }

        const threads = try self.allocator.alloc(std.Thread, self.worker_count);
        defer self.allocator.free(threads);
        var spawned: usize = 0;
        errdefer {
            self.shutdown_requested.store(true, .release);
            for (threads[0..spawned]) |t| t.join();
        }
        while (spawned < self.worker_count) : (spawned += 1) {
            threads[spawned] = try std.Thread.spawn(.{}, workerLoop, .{ self, -1, pipes[spawned][0] });
        }

        // Non-blocking accept loop dispatching client fds round-robin across workers.
        var next_worker: usize = 0;
        var pfd = [1]c_sock.PollFd{.{
            .fd = primary.fd,
            .events = c_sock.POLLIN,
            .revents = 0,
        }};
        while (!self.shutdown_requested.load(.acquire)) {
            pfd[0].revents = 0;
            const ready = c_sock.poll(&pfd, 1, 10);
            if (ready <= 0) continue;
            if ((pfd[0].revents & c_sock.POLLIN) == 0) continue;
            while (true) {
                const client_fd = c_sock.accept(primary.fd, null, null);
                if (client_fd < 0) break;
                if (!c_sock.setNonBlocking(client_fd)) {
                    _ = c_sock.close(client_fd);
                    continue;
                }
                const one: c_int = 1;
                _ = c_sock.setsockopt(client_fd, c_sock.IPPROTO_TCP, c_sock.TCP_NODELAY, &one, @sizeOf(c_int));
                const target = next_worker;
                next_worker = (next_worker + 1) % self.worker_count;
                const fd_bytes = std.mem.toBytes(client_fd);
                // Complete partial 4-byte pipe frames so worker FD framing never misaligns.
                var sent: usize = 0;
                var retries: usize = 0;
                while (sent < fd_bytes.len) {
                    const w = c_sock.write(pipes[target][1], fd_bytes[sent..].ptr, fd_bytes.len - sent);
                    if (w > 0) {
                        sent += @intCast(w);
                    } else {
                        const err = c_sock.getErrno();
                        if (err == .INTR) continue;
                        if (err == .AGAIN) {
                            // If 0 bytes written, safe to drop client without desyncing framing;
                            // if partial bytes were written, finish the 4-byte frame!
                            if (sent == 0) break;
                            retries += 1;
                            if (retries > 1000) break;
                            c_sock.sleepMs(1);
                            continue;
                        }
                        break;
                    }
                }
                if (sent != fd_bytes.len) {
                    _ = c_sock.close(client_fd);
                }
            }
        }

        for (pipes) |p| _ = c_sock.close(p[1]);
        for (threads) |t| t.join();
    }

    /// Wait until all worker accept loops are bound and polling (for tests/benchmarks).
    pub fn waitReady(self: *const Server, timeout_ms: u64) bool {
        var waited: u64 = 0;
        while (waited < timeout_ms) : (waited += 1) {
            if (self.workers_ready.load(.acquire) >= self.worker_count and self.bound_port.load(.acquire) != 0) {
                return true;
            }
            c_sock.sleepMs(1);
        }
        return false;
    }

    pub fn getBoundPort(self: *const Server) u16 {
        return self.bound_port.load(.acquire);
    }

    fn workerLoop(self: *Server, listen_fd: c_int, handoff_pipe_rd: c_int) void {
        defer if (listen_fd >= 0) {
            _ = c_sock.close(listen_fd);
        };
        defer if (handoff_pipe_rd >= 0) {
            _ = c_sock.close(handoff_pipe_rd);
        };

        // Each worker uses page_allocator independently — zero shared-allocator lock contention!
        const worker_alloc = std.heap.page_allocator;
        var conns = std.ArrayListUnmanaged(ClientConn).empty;
        defer {
            for (conns.items) |*conn| conn.deinit(worker_alloc);
            conns.deinit(worker_alloc);
        }
        var pollfds = std.ArrayListUnmanaged(c_sock.PollFd).empty;
        defer pollfds.deinit(worker_alloc);
        var req_arena = std.heap.ArenaAllocator.init(worker_alloc);
        defer req_arena.deinit();

        _ = self.workers_ready.fetchAdd(1, .release);

        const control_fd: c_int = if (listen_fd >= 0) listen_fd else handoff_pipe_rd;
        var read_chunk: [16384]u8 = undefined;
        // Carryover buffer for partial c_int reads on the handoff pipe so FD framing never desyncs
        var pipe_rem: [@sizeOf(c_int)]u8 = undefined;
        var pipe_rem_len: usize = 0;
        const max_worker_conns: usize = 4096;

        while (!self.shutdown_requested.load(.acquire)) {
            pollfds.clearRetainingCapacity();
            pollfds.append(worker_alloc, .{
                .fd = control_fd,
                .events = c_sock.POLLIN,
                .revents = 0,
            }) catch break;

            const now_ms: i64 = if (self.idle_timeout_ms > 0) monotonicMillis() else 0;
            for (conns.items) |*conn| {
                // Apply backpressure: pause reading when write_buf exceeds ceiling.
                var ev: i16 = if (conn.write_buf.items.len < self.max_write_buf_bytes) c_sock.POLLIN else 0;
                if (conn.write_pos < conn.write_buf.items.len) {
                    ev |= c_sock.POLLOUT;
                }
                pollfds.append(worker_alloc, .{
                    .fd = conn.fd,
                    .events = ev,
                    .revents = 0,
                }) catch break;
            }

            const ready = c_sock.poll(pollfds.items.ptr, @intCast(pollfds.items.len), 10);
            if (ready < 0) continue;
            if (ready == 0) {
                // Evict slow/stalled connections exceeding idle_timeout_ms.
                var ti: usize = 0;
                while (ti < conns.items.len) {
                    if (self.idle_timeout_ms > 0 and now_ms - conns.items[ti].last_activity_ms > self.idle_timeout_ms) {
                        var removed = conns.orderedRemove(ti);
                        removed.deinit(worker_alloc);
                        _ = self.active_connections.fetchSub(1, .monotonic);
                    } else {
                        ti += 1;
                    }
                }
                continue;
            }

            // 1. Accept waiting connections (direct listener or round-robin handoff pipe).
            if ((pollfds.items[0].revents & c_sock.POLLIN) != 0) {
                if (listen_fd >= 0) {
                    while (true) {
                        const client_fd = c_sock.accept(listen_fd, null, null);
                        if (client_fd < 0) break;
                        if (conns.items.len >= max_worker_conns) {
                            _ = c_sock.close(client_fd);
                            continue;
                        }
                        if (!c_sock.setNonBlocking(client_fd)) {
                            _ = c_sock.close(client_fd);
                            continue;
                        }
                        const one: c_int = 1;
                        _ = c_sock.setsockopt(client_fd, c_sock.IPPROTO_TCP, c_sock.TCP_NODELAY, &one, @sizeOf(c_int));
                        conns.append(worker_alloc, .{ .fd = client_fd, .last_activity_ms = now_ms }) catch {
                            _ = c_sock.close(client_fd);
                            continue;
                        };
                        _ = self.active_connections.fetchAdd(1, .monotonic);
                    }
                } else {
                    var fd_buf: [@sizeOf(c_int) * 32 + @sizeOf(c_int)]u8 = undefined;
                    while (true) {
                        if (pipe_rem_len > 0) {
                            @memcpy(fd_buf[0..pipe_rem_len], pipe_rem[0..pipe_rem_len]);
                        }
                        const n = c_sock.read(handoff_pipe_rd, fd_buf[pipe_rem_len..].ptr, @sizeOf(c_int) * 32);
                        if (n <= 0) break;
                        const total_bytes: usize = pipe_rem_len + @as(usize, @intCast(n));
                        const count: usize = total_bytes / @sizeOf(c_int);
                        const rem: usize = total_bytes % @sizeOf(c_int);
                        var k: usize = 0;
                        while (k < count) : (k += 1) {
                            const off = k * @sizeOf(c_int);
                            const client_fd = std.mem.bytesToValue(c_int, fd_buf[off .. off + @sizeOf(c_int)]);
                            if (conns.items.len >= max_worker_conns) {
                                _ = c_sock.close(client_fd);
                                continue;
                            }
                            conns.append(worker_alloc, .{ .fd = client_fd, .last_activity_ms = now_ms }) catch {
                                _ = c_sock.close(client_fd);
                                continue;
                            };
                            _ = self.active_connections.fetchAdd(1, .monotonic);
                        }
                        if (rem > 0) {
                            @memcpy(pipe_rem[0..rem], fd_buf[count * @sizeOf(c_int) .. total_bytes]);
                        }
                        pipe_rem_len = rem;
                    }
                }
            }

            // 2. Service ready client sockets (non-blocking read, dispatch, write).
            const polled_count = pollfds.items.len - 1;
            var idx: usize = 0;
            var poll_idx: usize = 0;
            while (poll_idx < polled_count) : (poll_idx += 1) {
                const rev = pollfds.items[poll_idx + 1].revents;
                if (rev == 0) {
                    if (self.idle_timeout_ms > 0 and now_ms - conns.items[idx].last_activity_ms > self.idle_timeout_ms) {
                        var removed = conns.orderedRemove(idx);
                        removed.deinit(worker_alloc);
                        _ = self.active_connections.fetchSub(1, .monotonic);
                        continue;
                    }
                    idx += 1;
                    continue;
                }

                var should_close = (rev & (c_sock.POLLERR | c_sock.POLLNVAL)) != 0;
                const conn = &conns.items[idx];

                if (!should_close and (rev & c_sock.POLLIN) != 0) {
                    while (true) {
                        const n = c_sock.read(conn.fd, &read_chunk, read_chunk.len);
                        if (n > 0) {
                            conn.last_activity_ms = now_ms;
                            const chunk_len: usize = @intCast(n);
                            if (conn.read_buf.items.len + chunk_len > self.max_body_bytes + self.max_header_bytes) {
                                should_close = true;
                                break;
                            }
                            conn.read_buf.appendSlice(worker_alloc, read_chunk[0..chunk_len]) catch {
                                should_close = true;
                                break;
                            };
                            if (chunk_len < read_chunk.len) break;
                        } else if (n == 0) {
                            if (conn.read_buf.items.len == 0 and conn.write_pos >= conn.write_buf.items.len) {
                                should_close = true;
                            }
                            break;
                        } else {
                            const err = c_sock.getErrno();
                            if (err == .AGAIN or err == .INTR) break;
                            should_close = true;
                            break;
                        }
                    }

                    // Process any complete pipelined/keep-alive requests in `read_buf`.
                    if (!should_close) {
                        self.processReadyRequests(worker_alloc, &req_arena, conn, &should_close);
                    }
                }

                // Flush pending response bytes without blocking.
                if (!should_close and conn.write_pos < conn.write_buf.items.len) {
                    while (conn.write_pos < conn.write_buf.items.len) {
                        const rem = conn.write_buf.items[conn.write_pos..];
                        const w = c_sock.write(conn.fd, rem.ptr, rem.len);
                        if (w > 0) {
                            conn.last_activity_ms = now_ms;
                            conn.write_pos += @intCast(w);
                        } else if (w < 0) {
                            const err = c_sock.getErrno();
                            if (err == .AGAIN or err == .INTR) break;
                            should_close = true;
                            break;
                        } else {
                            should_close = true;
                            break;
                        }
                    }
                    if (conn.write_pos >= conn.write_buf.items.len) {
                        conn.write_buf.clearRetainingCapacity();
                        conn.write_pos = 0;
                        if (conn.close_after_write) should_close = true;
                    }
                }

                if ((rev & c_sock.POLLHUP) != 0 and conn.write_pos >= conn.write_buf.items.len) {
                    should_close = true;
                }

                if (should_close) {
                    var removed = conns.orderedRemove(idx);
                    removed.deinit(worker_alloc);
                    _ = self.active_connections.fetchSub(1, .monotonic);
                } else {
                    idx += 1;
                }
            }
        }
    }

    fn processReadyRequests(
        self: *Server,
        worker_alloc: std.mem.Allocator,
        req_arena: *std.heap.ArenaAllocator,
        conn: *ClientConn,
        should_close: *bool,
    ) void {
        while (conn.read_buf.items.len > 0) {
            if (conn.write_buf.items.len >= self.max_write_buf_bytes) return;
            const parsed = parseHeaderPrefix(conn.read_buf.items) catch {
                conn.write_buf.appendSlice(worker_alloc, "HTTP/1.1 400 Bad Request\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBad Request") catch {};
                conn.close_after_write = true;
                conn.read_buf.clearRetainingCapacity();
                return;
            } orelse {
                if (conn.read_buf.items.len > self.max_header_bytes) {
                    conn.write_buf.appendSlice(worker_alloc, "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 23\r\nConnection: close\r\n\r\nRequest Headers Too Big") catch {};
                    conn.close_after_write = true;
                    conn.read_buf.clearRetainingCapacity();
                }
                return; // Incomplete headers — wait for more chunks without blocking!
            };
            if (parsed.header_end > self.max_header_bytes) {
                conn.write_buf.appendSlice(worker_alloc, "HTTP/1.1 431 Request Header Fields Too Large\r\nContent-Length: 23\r\nConnection: close\r\n\r\nRequest Headers Too Big") catch {};
                conn.close_after_write = true;
                conn.read_buf.clearRetainingCapacity();
                return;
            }

            if (parsed.content_length > self.max_body_bytes) {
                conn.write_buf.appendSlice(worker_alloc, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 17\r\nConnection: close\r\n\r\nPayload Too Large") catch {};
                conn.close_after_write = true;
                conn.read_buf.clearRetainingCapacity();
                return;
            }

            defer _ = req_arena.reset(.retain_capacity);
            const ra = req_arena.allocator();

            var body_slice: []const u8 = &.{};
            var total_consumed: usize = 0;

            if (parsed.is_chunked) {
                const decoded = tryDecodeChunked(ra, conn.read_buf.items[parsed.header_end..], self.max_body_bytes) catch |err| {
                    if (err == error.PayloadTooLarge) {
                        conn.write_buf.appendSlice(worker_alloc, "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 17\r\nConnection: close\r\n\r\nPayload Too Large") catch {};
                        conn.close_after_write = true;
                        conn.read_buf.clearRetainingCapacity();
                        return;
                    }
                    should_close.* = true;
                    return;
                } orelse return; // Incomplete chunked body — wait for next poll!
                body_slice = decoded.body;
                total_consumed = parsed.header_end + decoded.consumed;
            } else {
                total_consumed = std.math.add(usize, parsed.header_end, parsed.content_length) catch {
                    should_close.* = true;
                    return;
                };
                if (conn.read_buf.items.len < total_consumed) {
                    return; // Incomplete Content-Length body — slow client waits without blocking!
                }
                body_slice = conn.read_buf.items[parsed.header_end..total_consumed];
            }

            self.dispatchRequestInto(ra, worker_alloc, &parsed, body_slice, &conn.write_buf) catch {
                should_close.* = true;
                return;
            };

            if (!parsed.keep_alive) {
                conn.close_after_write = true;
                conn.read_buf.clearRetainingCapacity();
                return;
            }

            // Shift any pipelined bytes to the front of `read_buf`.
            const remaining = conn.read_buf.items.len - total_consumed;
            if (remaining > 0) {
                std.mem.copyForwards(u8, conn.read_buf.items[0..remaining], conn.read_buf.items[total_consumed..]);
            }
            conn.read_buf.items.len = remaining;
        }
    }

    fn dispatchRequestInto(
        self: *Server,
        req_alloc: std.mem.Allocator,
        out_alloc: std.mem.Allocator,
        parsed: *const ParsedRequestHeader,
        body: []const u8,
        out_buf: *std.ArrayListUnmanaged(u8),
    ) !void {
        // `req_alloc` is backed by the per-worker `req_arena` which is reset
        // via `.retain_capacity` immediately after each request, so per-object
        // `deinit()` teardown walks are redundant here.
        var req = try Request.init(req_alloc, parsed.method, parsed.uri);

        var lines = std.mem.splitSequence(u8, parsed.headers_block, "\r\n");
        _ = lines.next(); // request line
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            try req.headers.set(name, val);
        }

        if (body.len > 0) {
            try req.setBody(body);
        }

        var res = try Response.init(req_alloc);
        _ = try res.setHeader("connection", if (parsed.keep_alive) "keep-alive" else "close");

        const should_continue = try self.middleware.execute(req, res);
        if (should_continue) {
            const path_end = std.mem.indexOfScalar(u8, req.uri, '?') orelse req.uri.len;
            const req_path = req.uri[0..path_end];
            if (self.router.findRoute(parsed.method, req_path)) |route| {
                if (route.is_pattern) {
                    var extracted = try route.extractParams(req_path, req_alloc);
                    var pit = extracted.iterator();
                    while (pit.next()) |entry| {
                        try req.params.put(entry.key_ptr.*, entry.value_ptr.*);
                    }
                    extracted.deinit();
                }
                try route.handler(req, res);
            } else if (self.static_config != null and (parsed.method == .GET or parsed.method == .HEAD)) {
                try self.serveStaticInto(req_alloc, req_path, parsed.method == .HEAD, res);
            } else {
                _ = res.setStatus(.NotFound);
                try res.send("404 Not Found");
            }
        }

        try res.writeInto(out_alloc, out_buf);
    }

    fn percentDecodePath(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
        var out = std.ArrayListUnmanaged(u8).empty;
        errdefer out.deinit(allocator);
        var i: usize = 0;
        while (i < input.len) {
            if (input[i] == '%') {
                if (i + 2 >= input.len) return error.InvalidEncoding;
                const hi = std.fmt.charToDigit(input[i + 1], 16) catch return error.InvalidEncoding;
                const lo = std.fmt.charToDigit(input[i + 2], 16) catch return error.InvalidEncoding;
                try out.append(allocator, (hi << 4) | lo);
                i += 3;
            } else {
                try out.append(allocator, input[i]);
                i += 1;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn guessStaticMimeType(path: []const u8) []const u8 {
        const ext = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(ext, ".html") or std.ascii.eqlIgnoreCase(ext, ".htm")) return "text/html; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(ext, ".css")) return "text/css; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(ext, ".js") or std.ascii.eqlIgnoreCase(ext, ".mjs")) return "application/javascript; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(ext, ".json")) return "application/json; charset=utf-8";
        if (std.ascii.eqlIgnoreCase(ext, ".svg")) return "image/svg+xml";
        if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
        if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
        if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
        if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
        if (std.ascii.eqlIgnoreCase(ext, ".ico")) return "image/x-icon";
        if (std.ascii.eqlIgnoreCase(ext, ".wasm")) return "application/wasm";
        if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain; charset=utf-8";
        return "application/octet-stream";
    }

    fn serveStaticInto(self: *const Server, req_alloc: std.mem.Allocator, req_path: []const u8, head_only: bool, res: *Response) !void {
        const cfg = self.static_config.?;
        const decoded = percentDecodePath(req_alloc, req_path) catch {
            _ = res.setStatus(.BadRequest);
            try res.send("400 Bad Request");
            return;
        };
        const rel = std.mem.trimStart(u8, decoded, "/");
        const target = if (rel.len == 0) cfg.index_file else rel;

        // Reject path traversal, NUL bytes, backslashes, and absolute paths (after percent-decoding!)
        if (std.mem.indexOfScalar(u8, target, 0) != null or
            std.mem.indexOfScalar(u8, target, '\\') != null or
            std.mem.startsWith(u8, target, "/"))
        {
            _ = res.setStatus(.Forbidden);
            try res.send("403 Forbidden");
            return;
        }
        var seg_it = std.mem.splitScalar(u8, target, '/');
        while (seg_it.next()) |seg| {
            if (std.mem.eql(u8, seg, "..")) {
                _ = res.setStatus(.Forbidden);
                try res.send("403 Forbidden");
                return;
            }
        }

        // Thread-safe, TOCTOU-free static file open using `openat` + `O_NOFOLLOW`
        // per path component relative to the opened root directory FD (no shared single-threaded Io).
        const root_z = try allocZ(req_alloc, cfg.root_path);
        var dir_fd = std.c.open(root_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
        if (dir_fd < 0) {
            _ = res.setStatus(.NotFound);
            try res.send("404 Not Found");
            return;
        }
        defer _ = c_sock.close(dir_fd);

        var file_fd: c_int = -1;
        defer if (file_fd >= 0) {
            _ = c_sock.close(file_fd);
        };

        var comps: std.ArrayListUnmanaged([]const u8) = .empty;
        var comp_it = std.mem.splitScalar(u8, target, '/');
        while (comp_it.next()) |seg| {
            if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
            try comps.append(req_alloc, seg);
        }
        if (comps.items.len == 0) {
            _ = res.setStatus(.NotFound);
            try res.send("404 Not Found");
            return;
        }
        for (comps.items, 0..) |seg, ci| {
            const seg_z = try allocZ(req_alloc, seg);
            const is_last = (ci + 1 == comps.items.len);
            if (!is_last) {
                const next_dir = std.c.openat(dir_fd, seg_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
                if (next_dir < 0) {
                    _ = res.setStatus(.NotFound);
                    try res.send("404 Not Found");
                    return;
                }
                _ = c_sock.close(dir_fd);
                dir_fd = next_dir;
            } else {
                file_fd = std.c.openat(dir_fd, seg_z.ptr, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true });
                if (file_fd < 0) {
                    _ = res.setStatus(.NotFound);
                    try res.send("404 Not Found");
                    return;
                }
            }
        }

        const file_size = regularFileSize(file_fd) orelse {
            _ = res.setStatus(.NotFound);
            try res.send("404 Not Found");
            return;
        };
        if (file_size > self.max_body_bytes) {
            _ = res.setStatus(.Forbidden);
            try res.send("403 Forbidden");
            return;
        }
        const data = try req_alloc.alloc(u8, file_size);
        var read_off: usize = 0;
        while (read_off < file_size) {
            const n = c_sock.read(file_fd, data[read_off..].ptr, file_size - read_off);
            if (n <= 0) break;
            read_off += @intCast(n);
        }
        const final_data = data[0..read_off];

        if (cfg.cache_control) |cc| {
            _ = try res.setHeader("Cache-Control", cc);
        }
        _ = try res.setHeader("Content-Type", guessStaticMimeType(target));
        var cl_buf: [32]u8 = undefined;
        const cl_str = std.fmt.bufPrint(&cl_buf, "{d}", .{final_data.len}) catch "0";
        _ = try res.setHeader("Content-Length", cl_str);
        _ = res.setStatus(.OK);
        if (!head_only) {
            try res.body.appendSlice(res.allocator, final_data);
        }
    }

    /// Stop the server cleanly
    pub fn stop(self: *Server) void {
        self.is_running = false;
        self.shutdown_requested.store(true, .release);
    }

    /// Gracefully shutdown with timeout (waits for active connections)
    pub fn gracefulShutdown(self: *Server, timeout_ms: u64) void {
        self.shutdown_requested.store(true, .release);
        self.is_running = false;

        var waited: u64 = 0;
        while (self.active_connections.load(.acquire) > 0 and waited < timeout_ms) : (waited += 10) {
            c_sock.sleepMs(10);
        }
    }

    pub fn getActiveConnections(self: *Server) u32 {
        return self.active_connections.load(.acquire);
    }

    pub fn isShuttingDown(self: *Server) bool {
        return self.shutdown_requested.load(.acquire);
    }

    pub fn group(self: *Server, prefix: []const u8) RouteGroup {
        return RouteGroup{
            .server = self,
            .prefix = prefix,
        };
    }
};

/// Size of the open file, or null when it is not a regular file or cannot be examined.
fn regularFileSize(fd: c_int) ?usize {
    if (builtin.os.tag == .linux) {
        // Zig's std.c has no `fstat` for Linux; an empty path makes statx examine `fd` itself.
        var info: std.os.linux.Statx = undefined;
        if (std.c.statx(fd, "", std.c.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &info) != 0) return null;
        if (!info.mask.TYPE or !info.mask.SIZE or !std.c.S.ISREG(info.mode)) return null;
        return std.math.cast(usize, info.size);
    }
    var info: std.c.Stat = undefined;
    if (std.c.fstat(fd, &info) != 0 or !std.c.S.ISREG(info.mode)) return null;
    return std.math.cast(usize, info.size);
}

/// Route group for organizing routes with a common prefix
pub const RouteGroup = struct {
    server: *Server,
    prefix: []const u8,

    pub fn get(self: *RouteGroup, path: []const u8, handler: Handler) !void {
        var full_path: [256]u8 = undefined;
        const len = std.fmt.bufPrint(&full_path, "{s}{s}", .{ self.prefix, path }) catch return error.PathTooLong;
        try self.server.router.get(len, handler);
    }

    pub fn post(self: *RouteGroup, path: []const u8, handler: Handler) !void {
        var full_path: [256]u8 = undefined;
        const len = std.fmt.bufPrint(&full_path, "{s}{s}", .{ self.prefix, path }) catch return error.PathTooLong;
        try self.server.router.post(len, handler);
    }

    pub fn put(self: *RouteGroup, path: []const u8, handler: Handler) !void {
        var full_path: [256]u8 = undefined;
        const len = std.fmt.bufPrint(&full_path, "{s}{s}", .{ self.prefix, path }) catch return error.PathTooLong;
        try self.server.router.put(len, handler);
    }

    pub fn delete(self: *RouteGroup, path: []const u8, handler: Handler) !void {
        var full_path: [256]u8 = undefined;
        const len = std.fmt.bufPrint(&full_path, "{s}{s}", .{ self.prefix, path }) catch return error.PathTooLong;
        try self.server.router.delete(len, handler);
    }
};

// ============================================================================
// Tests (including #808 non-blocking slow-client, streaming body, and scaling)
// ============================================================================

fn testConnectTcp(port: u16) !c_int {
    const fd = c_sock.socket(c_sock.AF_INET, c_sock.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c_sock.close(fd);
    const one: c_int = 1;
    _ = c_sock.setsockopt(fd, c_sock.IPPROTO_TCP, c_sock.TCP_NODELAY, &one, @sizeOf(c_int));
    var addr = c_sock.SockAddrIn.init(.{ 127, 0, 0, 1 }, port);
    if (c_sock.connect(fd, &addr, @sizeOf(c_sock.SockAddrIn)) < 0) return error.ConnectFailed;
    return fd;
}

fn testWriteAll(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = c_sock.write(fd, data[off..].ptr, data.len - off);
        if (n <= 0) return error.WriteFailed;
        off += @intCast(n);
    }
}

fn testReadHttpResponse(alloc: std.mem.Allocator, fd: c_int) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(alloc);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = c_sock.read(fd, &tmp, tmp.len);
        if (n <= 0) break;
        try buf.appendSlice(alloc, tmp[0..@intCast(n)]);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |hdr_end| {
            // Check Content-Length to return immediately on keep-alive connections.
            var cl: ?usize = null;
            var lines = std.mem.splitSequence(u8, buf.items[0..hdr_end], "\r\n");
            while (lines.next()) |line| {
                if (std.mem.indexOfScalar(u8, line, ':')) |c| {
                    const k = std.mem.trim(u8, line[0..c], " \t");
                    const v = std.mem.trim(u8, line[c + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(k, "content-length")) {
                        cl = std.fmt.parseInt(usize, v, 10) catch null;
                    }
                }
            }
            if (cl) |body_len| {
                if (buf.items.len >= hdr_end + 4 + body_len) break;
            }
        }
    }
    return buf.toOwnedSlice(alloc);
}

test "Server creation" {
    const testing = std.testing;
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    try testing.expect(!server.is_running);
}

test "Server route registration" {
    const testing = std.testing;
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    const handler: Handler = struct {
        fn handle(_: *Request, res: *Response) !void {
            try res.send("Hello");
        }
    }.handle;
    try server.get("/test", handler);
    try testing.expect(server.router.findRoute(.GET, "/test") != null);
}

test "Server configurable bind address" {
    const testing = std.testing;
    var server = try Server.init(testing.allocator);
    defer server.deinit();

    try server.setAddress("0.0.0.0", 8080);
    try testing.expectEqual([4]u8{ 0, 0, 0, 0 }, server.host_ip);
    try testing.expectEqual(@as(u16, 8080), server.port);
}

test "Server #808: slow client never blocks fast clients and streaming >8KB bodies succeed" {
    const testing = std.testing;
    var server = try Server.init(testing.allocator);
    defer server.deinit();
    // Use 1 worker explicitly to prove non-blocking event-loop isolation even on a single core!
    server.setWorkerCount(1);
    try server.setAddress("127.0.0.1", 0);

    const FastHandler = struct {
        fn ok(_: *Request, res: *Response) !void {
            try res.send("fast-ok");
        }
        fn echoLen(req: *Request, res: *Response) !void {
            var buf: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{d}", .{req.body.len});
            try res.send(text);
        }
    };
    try server.get("/fast", FastHandler.ok);
    try server.post("/echo-len", FastHandler.echoLen);

    const ServerThread = struct {
        fn run(s: *Server) void {
            s.listenAndServe() catch {};
        }
    };
    const t = try std.Thread.spawn(.{}, ServerThread.run, .{&server});
    defer {
        server.stop();
        t.join();
    }
    try testing.expect(server.waitReady(2000));
    const port = server.getBoundPort();

    // 1. Open a stalled slow client that sends only partial headers & partial body.
    const slow_fd = try testConnectTcp(port);
    defer _ = c_sock.close(slow_fd);
    try testWriteAll(slow_fd, "POST /echo-len HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\nConnection: close\r\n\r\n12345");

    // 2. While slow client is stalled mid-body, run 20 fast requests on a separate socket.
    const fast_fd = try testConnectTcp(port);
    defer _ = c_sock.close(fast_fd);
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        try testWriteAll(fast_fd, "GET /fast HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n");
        const resp = try testReadHttpResponse(testing.allocator, fast_fd);
        defer testing.allocator.free(resp);
        try testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
        try testing.expect(std.mem.indexOf(u8, resp, "fast-ok") != null);
    }

    // 3. Complete the slow client's remaining 5 bytes and confirm it succeeds too.
    try testWriteAll(slow_fd, "67890");
    const slow_resp = try testReadHttpResponse(testing.allocator, slow_fd);
    defer testing.allocator.free(slow_resp);
    try testing.expect(std.mem.indexOf(u8, slow_resp, "200 OK") != null);
    try testing.expect(std.mem.endsWith(u8, slow_resp, "\r\n\r\n10"));

    // 4. Stream a 64 KiB request body (8x larger than the old 8 KiB buffer) in 1 KiB chunks.
    const stream_fd = try testConnectTcp(port);
    defer _ = c_sock.close(stream_fd);
    try testWriteAll(stream_fd, "POST /echo-len HTTP/1.1\r\nHost: localhost\r\nContent-Length: 65536\r\nConnection: close\r\n\r\n");
    var chunk: [1024]u8 = undefined;
    @memset(&chunk, 'A');
    var c_idx: usize = 0;
    while (c_idx < 64) : (c_idx += 1) {
        try testWriteAll(stream_fd, &chunk);
    }
    const stream_resp = try testReadHttpResponse(testing.allocator, stream_fd);
    defer testing.allocator.free(stream_resp);
    try testing.expect(std.mem.indexOf(u8, stream_resp, "200 OK") != null);
    try testing.expect(std.mem.endsWith(u8, stream_resp, "\r\n\r\n65536"));
}

test "Server #808: multi-core SO_REUSEPORT throughput scales >= 3x at 4 cores" {
    const testing = std.testing;
    const cpus = std.Thread.getCpuCount() catch 1;
    if (cpus < 4) return error.SkipZigTest;

    const Bench = struct {
        fn workHandler(_: *Request, res: *Response) !void {
            // Deterministic lightweight per-request compute (simulates template/JSON/auth work)
            // so core scaling is measured cleanly above loopback kernel overhead.
            var h: u64 = 0xcbf29ce484222325;
            var k: u64 = 0;
            while (k < 80_000) : (k += 1) {
                h = (h ^ k) *% 0x100000001b3;
            }
            var out: [32]u8 = undefined;
            const body = try std.fmt.bufPrint(&out, "{x}", .{h});
            try res.send(body);
        }

        fn serverMain(s: *Server) void {
            s.listenAndServe() catch {};
        }

        fn clientMain(port: u16, requests: usize, ok_count: *std.atomic.Value(usize)) void {
            const fd = testConnectTcp(port) catch return;
            defer _ = c_sock.close(fd);
            var rx_buf: [1024]u8 = undefined;
            var done: usize = 0;
            var r: usize = 0;
            while (r < requests) : (r += 1) {
                testWriteAll(fd, "GET /work HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n") catch break;
                var total: usize = 0;
                while (total < rx_buf.len) {
                    const n = c_sock.read(fd, rx_buf[total..].ptr, rx_buf.len - total);
                    if (n <= 0) break;
                    total += @intCast(n);
                    if (std.mem.indexOf(u8, rx_buf[0..total], "\r\n\r\n")) |hdr_end| {
                        if (total >= hdr_end + 4 + 1) break;
                    }
                }
                if (std.mem.indexOf(u8, rx_buf[0..total], "200 OK") != null) done += 1;
            }
            _ = ok_count.fetchAdd(done, .monotonic);
        }

        fn measureRps(alloc: std.mem.Allocator, workers: usize, total_clients: usize, reqs_per_client: usize) !f64 {
            var s = try Server.init(alloc);
            defer s.deinit();
            s.setWorkerCount(workers);
            try s.setAddress("127.0.0.1", 0);
            try s.get("/work", workHandler);

            const st = try std.Thread.spawn(.{}, serverMain, .{&s});
            defer {
                s.stop();
                st.join();
            }
            if (!s.waitReady(2000)) return error.ServerNotReady;
            const port = s.getBoundPort();

            var ok_count = std.atomic.Value(usize).init(0);
            const clients = try alloc.alloc(std.Thread, total_clients);
            defer alloc.free(clients);

            var t0: std.c.timespec = undefined;
            var t1: std.c.timespec = undefined;
            _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t0);
            for (clients) |*ct| {
                ct.* = try std.Thread.spawn(.{}, clientMain, .{ port, reqs_per_client, &ok_count });
            }
            for (clients) |ct| ct.join();
            _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t1);

            const expected = total_clients * reqs_per_client;
            try testing.expectEqual(expected, ok_count.load(.acquire));

            const elapsed_ns = @max(@as(i128, 1), (@as(i128, t1.sec) - @as(i128, t0.sec)) * 1_000_000_000 + (@as(i128, t1.nsec) - @as(i128, t0.nsec)));
            return @as(f64, @floatFromInt(expected)) / (@as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0);
        }
    };

    const rps_1 = try Bench.measureRps(testing.allocator, 1, 8, 200);
    const rps_4 = try Bench.measureRps(testing.allocator, 4, 8, 200);
    const scaling = rps_4 / rps_1;
    std.debug.print("\n[http #808] 1-core={d:.1} req/s, 4-core={d:.1} req/s -> scaling={d:.2}x\n", .{ rps_1, rps_4, scaling });
    try testing.expect(scaling >= 3.0);
}

test "MIME types" {
    try std.testing.expectEqualStrings("text/html", MimeTypes.get(".html"));
    try std.testing.expectEqualStrings("application/json", MimeTypes.get(".json"));
    try std.testing.expectEqualStrings("application/wasm", MimeTypes.get(".wasm"));
    try std.testing.expectEqualStrings("application/octet-stream", MimeTypes.get(".unknown"));
}

test "WebSocket message" {
    const testing = std.testing;
    const data = try testing.allocator.dupe(u8, "Hello, WebSocket!");
    var msg = WebSocketMessage{
        .opcode = .text,
        .data = data,
        .allocator = testing.allocator,
    };
    defer msg.deinit();
    try testing.expectEqualStrings("Hello, WebSocket!", msg.asText());
}
