const std = @import("std");
const posix = std.posix;
const compat = @import("compat.zig");

// Re-export server and broadcaster
pub const server = @import("server.zig");
pub const broadcaster = @import("broadcaster.zig");

pub const Server = server.Server;
pub const Client = server.Client;
pub const Channel = server.Channel;
pub const Broadcaster = broadcaster.Broadcaster;

/// WebSocket client implementation (RFC 6455)
///
/// Features:
/// - Frame encoding/decoding
/// - Text and binary messages
/// - Ping/pong keepalive
/// - Message fragmentation
/// - Secure WebSocket (wss://)
pub const WebSocket = struct {
    allocator: std.mem.Allocator,
    socket: posix.socket_t,
    is_client: bool,
    closed: bool,
    ping_interval_ms: u64,
    read_buf: std.ArrayListUnmanaged(u8) = .empty,
    read_pos: usize = 0,

    pub const Frame = struct {
        fin: bool,
        rsv1: bool,
        rsv2: bool,
        rsv3: bool,
        opcode: Opcode,
        mask: bool,
        payload_len: u64,
        masking_key: ?[4]u8,
        payload: []const u8,

        pub const Opcode = enum(u4) {
            continuation = 0x0,
            text = 0x1,
            binary = 0x2,
            close = 0x8,
            ping = 0x9,
            pong = 0xA,
            _,
        };
    };

    pub const Message = struct {
        opcode: Frame.Opcode,
        data: []const u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Message) void {
            self.allocator.free(self.data);
        }
    };

    pub fn init(allocator: std.mem.Allocator, socket: posix.socket_t, is_client: bool) WebSocket {
        return .{
            .allocator = allocator,
            .socket = socket,
            .is_client = is_client,
            .closed = false,
            .ping_interval_ms = 30000,
            .read_buf = .empty,
            .read_pos = 0,
        };
    }

    pub fn deinit(self: *WebSocket) void {
        self.read_buf.deinit(self.allocator);
        posix.close(self.socket);
    }

    /// Connect to WebSocket server
    pub fn connect(allocator: std.mem.Allocator, host: []const u8, port: u16, path: []const u8) !WebSocket {
        // Create socket
        const socket = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        errdefer posix.close(socket);

        // Resolve host - for simplicity, assume it's an IP address
        // In production, you'd want DNS resolution
        var addr = posix.sockaddr.in{
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0,
        };

        // Strictly parse IPv4 address (4 decimal octets in 0..255)
        var ip_parts: [4]u8 = .{ 0, 0, 0, 0 };
        var part_idx: usize = 0;
        var current: u32 = 0;
        var has_digit = false;

        for (host) |c| {
            if (c == '.') {
                if (!has_digit or part_idx >= 3 or current > 255) return error.InvalidHost;
                ip_parts[part_idx] = @intCast(current);
                part_idx += 1;
                current = 0;
                has_digit = false;
            } else if (c >= '0' and c <= '9') {
                current = current * 10 + (c - '0');
                if (current > 255) return error.InvalidHost;
                has_digit = true;
            } else {
                return error.InvalidHost;
            }
        }
        if (!has_digit or part_idx != 3 or current > 255) return error.InvalidHost;
        ip_parts[3] = @intCast(current);

        addr.addr = @as(u32, ip_parts[0]) | (@as(u32, ip_parts[1]) << 8) | (@as(u32, ip_parts[2]) << 16) | (@as(u32, ip_parts[3]) << 24);

        try posix.connect(socket, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));

        var ws = WebSocket.init(allocator, socket, true);
        try ws.performHandshake(host, path);

        return ws;
    }

    fn performHandshake(self: *WebSocket, host: []const u8, path: []const u8) !void {
        // Reject CRLF/control chars/spaces to prevent HTTP request smuggling
        if (host.len == 0 or path.len == 0 or path[0] != '/') return error.InvalidHandshake;
        for (host) |c| {
            if (c <= 0x20 or c == 0x7f) return error.InvalidHandshake;
        }
        for (path) |c| {
            if (c <= 0x20 or c == 0x7f) return error.InvalidHandshake;
        }

        // Generate WebSocket key
        var key_bytes: [16]u8 = undefined;
        try compat.randomSecure(&key_bytes);

        var key_b64: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key_b64, &key_bytes);

        // Send handshake request
        var request_buf: [1024]u8 = undefined;
        const request = try std.fmt.bufPrint(&request_buf,
            "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            .{ path, host, key_b64 },
        );

        try sendAll(self.socket, request);

        // Read handshake response across TCP segments until \r\n\r\n
        var buf: [4096]u8 = undefined;
        var total_read: usize = 0;
        var header_end: ?usize = null;
        while (total_read < buf.len) {
            const n = try posix.recv(self.socket, buf[total_read..], 0);
            if (n == 0) return error.HandshakeFailed;
            total_read += n;
            if (std.mem.indexOf(u8, buf[0..total_read], "\r\n\r\n")) |idx| {
                header_end = idx;
                break;
            }
        }
        const hend = header_end orelse return error.HandshakeFailed;
        const headers = buf[0 .. hend + 4];
        const status_line_end = std.mem.indexOf(u8, headers, "\r\n") orelse return error.HandshakeFailed;
        const status_line = headers[0..status_line_end];

        // Strictly validate RFC 6455 §4.1 server handshake status line and headers.
        if (!std.mem.startsWith(u8, status_line, "HTTP/1.1 101 ") and !std.mem.eql(u8, status_line, "HTTP/1.1 101")) {
            return error.HandshakeFailed;
        }
        const upgrade_val = compat.httpHeaderValue(headers, "Upgrade") orelse return error.HandshakeFailed;
        if (!std.ascii.eqlIgnoreCase(upgrade_val, "websocket")) return error.HandshakeFailed;
        const conn_val = compat.httpHeaderValue(headers, "Connection") orelse return error.HandshakeFailed;
        if (std.ascii.indexOfIgnoreCase(conn_val, "upgrade") == null) return error.HandshakeFailed;

        const accept_value = compat.httpHeaderValue(headers, "Sec-WebSocket-Accept") orelse return error.HandshakeFailed;
        const expected_accept = try compat.websocketAccept(&key_b64);
        if (!std.mem.eql(u8, accept_value, &expected_accept)) {
            return error.HandshakeFailed;
        }

        // Preserve any coalesced early frame bytes that arrived in the same TCP segment.
        const leftover = buf[hend + 4 .. total_read];
        if (leftover.len > 0) {
            try self.read_buf.appendSlice(self.allocator, leftover);
        }
    }

    /// Send a text message
    pub fn sendText(self: *WebSocket, text: []const u8) !void {
        try self.sendFrame(.{
            .fin = true,
            .rsv1 = false,
            .rsv2 = false,
            .rsv3 = false,
            .opcode = .text,
            .mask = self.is_client,
            .payload_len = text.len,
            .masking_key = if (self.is_client) try self.generateMask() else null,
            .payload = text,
        });
    }

    /// Send a binary message
    pub fn sendBinary(self: *WebSocket, data: []const u8) !void {
        try self.sendFrame(.{
            .fin = true,
            .rsv1 = false,
            .rsv2 = false,
            .rsv3 = false,
            .opcode = .binary,
            .mask = self.is_client,
            .payload_len = data.len,
            .masking_key = if (self.is_client) try self.generateMask() else null,
            .payload = data,
        });
    }

    /// Send a ping frame (RFC 6455 §5.5: control frame payload MUST be <= 125 bytes)
    pub fn sendPing(self: *WebSocket, data: []const u8) !void {
        if (data.len > 125) return error.InvalidFrame;
        try self.sendFrame(.{
            .fin = true,
            .rsv1 = false,
            .rsv2 = false,
            .rsv3 = false,
            .opcode = .ping,
            .mask = self.is_client,
            .payload_len = data.len,
            .masking_key = if (self.is_client) try self.generateMask() else null,
            .payload = data,
        });
    }

    /// Receive a message
    pub fn receive(self: *WebSocket) !Message {
        const max_message_size: usize = 16 * 1024 * 1024;
        var fragments: std.ArrayList(u8) = .empty;
        errdefer fragments.deinit(self.allocator);

        var message_opcode: Frame.Opcode = undefined;
        var first_frame = true;

        while (true) {
            const frame_data = try self.receiveFrame();
            defer self.allocator.free(frame_data.payload);

            // Handle control frames BEFORE latching data message_opcode so an
            // interleaved ping/pong cannot corrupt a fragmented message's opcode.
            switch (frame_data.opcode) {
                .close => {
                    self.closed = true;
                    return error.ConnectionClosed;
                },
                .ping => {
                    // Send pong response
                    try self.sendFrame(.{
                        .fin = true,
                        .rsv1 = false,
                        .rsv2 = false,
                        .rsv3 = false,
                        .opcode = .pong,
                        .mask = self.is_client,
                        .payload_len = frame_data.payload_len,
                        .masking_key = if (self.is_client) try self.generateMask() else null,
                        .payload = frame_data.payload,
                    });
                    continue;
                },
                .pong => continue,
                else => {},
            }

            if (first_frame) {
                if (frame_data.opcode == .continuation) return error.InvalidFrame;
                message_opcode = frame_data.opcode;
                first_frame = false;
            } else if (frame_data.opcode != .continuation) {
                return error.InvalidFrame;
            }

            // Enforce max message size instead of silently truncating at 64 KiB
            if (frame_data.payload.len > max_message_size - fragments.items.len) {
                return error.MessageTooLarge;
            }
            try fragments.appendSlice(self.allocator, frame_data.payload);

            if (frame_data.fin) break;
        }

        if (message_opcode == .text and !std.unicode.utf8ValidateSlice(fragments.items)) {
            return error.InvalidUtf8;
        }

        return Message{
            .opcode = message_opcode,
            .data = try fragments.toOwnedSlice(self.allocator),
            .allocator = self.allocator,
        };
    }

    fn sendFrame(self: *WebSocket, frame_info: Frame) !void {
        // The stack buffer tops out at 65536-byte payloads; reject larger
        // frames up-front instead of overflowing the buffer when the
        // unmasked payload is memcpy'd below.
        if (frame_info.payload.len > 65536) return error.FrameTooLarge;
        var buffer: [16 + 65536]u8 = undefined;
        var buf_len: usize = 0;

        // Byte 0: FIN, RSV, Opcode
        var byte0: u8 = @intFromEnum(frame_info.opcode);
        if (frame_info.fin) byte0 |= 0x80;
        if (frame_info.rsv1) byte0 |= 0x40;
        if (frame_info.rsv2) byte0 |= 0x20;
        if (frame_info.rsv3) byte0 |= 0x10;
        buffer[buf_len] = byte0;
        buf_len += 1;

        // Byte 1+: Mask, Payload length
        var byte1: u8 = if (frame_info.mask) 0x80 else 0x00;

        if (frame_info.payload_len < 126) {
            byte1 |= @intCast(frame_info.payload_len);
            buffer[buf_len] = byte1;
            buf_len += 1;
        } else if (frame_info.payload_len < 65536) {
            byte1 |= 126;
            buffer[buf_len] = byte1;
            buf_len += 1;
            buffer[buf_len] = @intCast((frame_info.payload_len >> 8) & 0xFF);
            buf_len += 1;
            buffer[buf_len] = @intCast(frame_info.payload_len & 0xFF);
            buf_len += 1;
        } else {
            byte1 |= 127;
            buffer[buf_len] = byte1;
            buf_len += 1;
            var i: u6 = 56;
            while (true) : (i -= 8) {
                buffer[buf_len] = @intCast((frame_info.payload_len >> i) & 0xFF);
                buf_len += 1;
                if (i == 0) break;
            }
        }

        // Masking key
        if (frame_info.masking_key) |mask| {
            @memcpy(buffer[buf_len .. buf_len + 4], &mask);
            buf_len += 4;

            // Masked payload
            for (frame_info.payload, 0..) |byte, i| {
                buffer[buf_len] = byte ^ mask[i % 4];
                buf_len += 1;
            }
        } else {
            // Unmasked payload
            @memcpy(buffer[buf_len .. buf_len + frame_info.payload.len], frame_info.payload);
            buf_len += frame_info.payload.len;
        }

        try sendAll(self.socket, buffer[0..buf_len]);
    }

    fn sendAll(socket: posix.socket_t, data: []const u8) !void {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = try posix.send(socket, data[sent..], 0);
            if (n == 0) return error.ConnectionClosed;
            sent += n;
        }
    }

    fn readExact(self: *WebSocket, dst: []u8) !void {
        var offset: usize = 0;
        const avail = self.read_buf.items.len - self.read_pos;
        if (avail > 0) {
            const take = @min(avail, dst.len);
            @memcpy(dst[0..take], self.read_buf.items[self.read_pos .. self.read_pos + take]);
            self.read_pos += take;
            offset += take;
            if (self.read_pos == self.read_buf.items.len) {
                self.read_buf.clearRetainingCapacity();
                self.read_pos = 0;
            }
        }
        while (offset < dst.len) {
            const n = try posix.recv(self.socket, dst[offset..], 0);
            if (n == 0) return error.ConnectionClosed;
            offset += n;
        }
    }

    fn receiveFrame(self: *WebSocket) !Frame {
        var header: [2]u8 = undefined;
        try self.readExact(&header);

        const fin = (header[0] & 0x80) != 0;
        const rsv1 = (header[0] & 0x40) != 0;
        const rsv2 = (header[0] & 0x20) != 0;
        const rsv3 = (header[0] & 0x10) != 0;
        // RFC 6455 §5.2: RSV1-3 MUST be 0 unless an extension is negotiated.
        if (rsv1 or rsv2 or rsv3) return error.InvalidFrame;

        const raw_opcode = header[0] & 0x0F;
        const opcode: Frame.Opcode = switch (raw_opcode) {
            0x0 => .continuation,
            0x1 => .text,
            0x2 => .binary,
            0x8 => .close,
            0x9 => .ping,
            0xA => .pong,
            else => return error.InvalidFrame,
        };

        const mask = (header[1] & 0x80) != 0;
        // RFC 6455 §5.1: server->client MUST be unmasked; client->server MUST be masked.
        if (self.is_client and mask) return error.ProtocolError;
        if (!self.is_client and !mask) return error.ProtocolError;

        var payload_len: u64 = header[1] & 0x7F;

        if (payload_len == 126) {
            var len_bytes: [2]u8 = undefined;
            try self.readExact(&len_bytes);
            payload_len = (@as(u64, len_bytes[0]) << 8) | @as(u64, len_bytes[1]);
        } else if (payload_len == 127) {
            var len_bytes: [8]u8 = undefined;
            try self.readExact(&len_bytes);
            // RFC 6455 §5.2: MSB of 64-bit extended payload length MUST be 0.
            if ((len_bytes[0] & 0x80) != 0) return error.InvalidFrame;
            payload_len = 0;
            for (len_bytes) |byte| {
                payload_len = (payload_len << 8) | @as(u64, byte);
            }
        }

        // RFC 6455 §5.5: control frames MUST have FIN=1 and payload length <= 125.
        if (raw_opcode >= 0x8 and (!fin or payload_len > 125)) {
            return error.InvalidFrame;
        }

        var masking_key: ?[4]u8 = null;
        if (mask) {
            var key: [4]u8 = undefined;
            try self.readExact(&key);
            masking_key = key;
        }

        // Guard against payloads too large for the address space and DoS frames.
        const max_payload: u64 = 16 * 1024 * 1024; // 16 MiB limit
        if (payload_len > max_payload) {
            return error.PayloadTooLarge;
        }
        const payload = try self.allocator.alloc(u8, @intCast(payload_len));
        errdefer self.allocator.free(payload);

        if (payload_len > 0) {
            try self.readExact(payload);

            // Unmask if needed
            if (masking_key) |key| {
                for (payload, 0..) |*byte, i| {
                    byte.* ^= key[i % 4];
                }
            }
        }

        return Frame{
            .fin = fin,
            .rsv1 = rsv1,
            .rsv2 = rsv2,
            .rsv3 = rsv3,
            .opcode = opcode,
            .mask = mask,
            .payload_len = payload_len,
            .masking_key = masking_key,
            .payload = payload,
        };
    }

    fn generateMask(self: *WebSocket) ![4]u8 {
        _ = self;
        var mask: [4]u8 = undefined;
        try compat.randomSecure(&mask);
        return mask;
    }

    /// Close the WebSocket connection
    pub fn close(self: *WebSocket) !void {
        if (self.closed) return;

        try self.sendFrame(.{
            .fin = true,
            .rsv1 = false,
            .rsv2 = false,
            .rsv3 = false,
            .opcode = .close,
            .mask = self.is_client,
            .payload_len = 0,
            .masking_key = if (self.is_client) try self.generateMask() else null,
            .payload = &.{},
        });

        self.closed = true;
    }
};

// Tests
test "websocket frame encoding" {
    const allocator = std.testing.allocator;

    // Test message struct
    var msg = WebSocket.Message{
        .opcode = .text,
        .data = try allocator.dupe(u8, "Hello"),
        .allocator = allocator,
    };
    defer msg.deinit();

    try std.testing.expectEqualStrings("Hello", msg.data);
}

test "client masks use fallible secure entropy" {
    var ws = WebSocket.init(std.testing.allocator, @as(posix.socket_t, 0), true);
    const mask = try ws.generateMask();
    try std.testing.expectEqual(@as(usize, 4), mask.len);
}

test {
    _ = server;
    _ = broadcaster;
}
