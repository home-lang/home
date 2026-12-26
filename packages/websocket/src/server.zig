const std = @import("std");
const posix = std.posix;
const ws = @import("websocket.zig");
const compat = @import("compat.zig");

/// WebSocket server implementation
pub const Server = struct {
    allocator: std.mem.Allocator,
    socket: posix.socket_t,
    clients: std.AutoHashMap(u64, *Client),
    channels: std.StringHashMap(*Channel),
    next_client_id: u64,
    max_message_size: usize,
    on_connect: ?*const fn (*Client) void,
    on_disconnect: ?*const fn (*Client) void,
    on_message: ?*const fn (*Client, Message) void,

    const Self = @This();

    pub const Config = struct {
        port: u16 = 8080,
        max_connections: u32 = 10000,
        ping_interval_ms: u64 = 30000,
        max_message_size: usize = 1024 * 1024, // 1MB
    };

    pub const Message = struct {
        data: []const u8,
        is_binary: bool,
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);

        // Create TCP socket
        const socket = try posix.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
        errdefer posix.close(socket);

        // Set socket options
        const reuseaddr: i32 = 1;
        try posix.setsockopt(socket, posix.SOL.SOCKET, posix.SO.REUSEADDR, std.mem.asBytes(&reuseaddr));

        // Bind to port
        const addr = posix.sockaddr.in{
            .port = std.mem.nativeToBig(u16, config.port),
            .addr = 0, // INADDR_ANY
        };
        try posix.bind(socket, @ptrCast(&addr), @sizeOf(posix.sockaddr.in));

        // Listen
        try posix.listen(socket, @intCast(config.max_connections));

        self.* = .{
            .allocator = allocator,
            .socket = socket,
            .clients = std.AutoHashMap(u64, *Client).init(allocator),
            .channels = std.StringHashMap(*Channel).init(allocator),
            .next_client_id = 1,
            .max_message_size = config.max_message_size,
            .on_connect = null,
            .on_disconnect = null,
            .on_message = null,
        };

        return self;
    }

    pub fn deinit(self: *Self) void {
        // Close all clients
        var client_iter = self.clients.iterator();
        while (client_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.clients.deinit();

        // Cleanup channels
        var channel_iter = self.channels.iterator();
        while (channel_iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.channels.deinit();

        posix.close(self.socket);
        self.allocator.destroy(self);
    }

    /// Accept new connections (call in a loop)
    pub fn acceptConnection(self: *Self) !?*Client {
        var client_addr: posix.sockaddr.in = undefined;
        var addr_len: posix.socklen_t = @sizeOf(posix.sockaddr.in);

        const client_socket = posix.accept(self.socket, @ptrCast(&client_addr), &addr_len) catch |err| {
            if (err == error.WouldBlock) return null;
            return err;
        };

        // Perform WebSocket handshake — clean up client/FD on any failure
        const client = self.createClient(client_socket) catch |err| {
            posix.close(client_socket);
            return err;
        };
        errdefer {
            client.deinit();
            self.allocator.destroy(client);
        }

        try self.performHandshake(client);
        try self.clients.put(client.id, client);

        if (self.on_connect) |callback| {
            callback(client);
        }

        return client;
    }

    fn createClient(self: *Self, socket: posix.socket_t) !*Client {
        const client = try self.allocator.create(Client);
        client.* = .{
            .id = self.next_client_id,
            .socket = socket,
            .allocator = self.allocator,
            .server = self,
            .channels = std.StringHashMap(void).init(self.allocator),
            .user_data = null,
        };
        self.next_client_id += 1;
        return client;
    }

    fn performHandshake(self: *Self, client: *Client) !void {
        _ = self;

        var buf: [4096]u8 = undefined;
        const bytes_read = try posix.recv(client.socket, &buf, 0);
        if (bytes_read == 0) return error.ConnectionClosed;

        const request = buf[0..bytes_read];

        // Validate RFC 6455 §4.2.1 client opening handshake headers
        if (!std.mem.startsWith(u8, request, "GET ")) return error.InvalidHandshake;
        const upgrade_val = compat.httpHeaderValue(request, "Upgrade") orelse return error.InvalidHandshake;
        if (!std.ascii.eqlIgnoreCase(upgrade_val, "websocket")) return error.InvalidHandshake;
        const conn_val = compat.httpHeaderValue(request, "Connection") orelse return error.InvalidHandshake;
        if (std.ascii.indexOfIgnoreCase(conn_val, "upgrade") == null) return error.InvalidHandshake;
        const ver_val = compat.httpHeaderValue(request, "Sec-WebSocket-Version") orelse return error.InvalidHandshake;
        if (!std.mem.eql(u8, ver_val, "13")) return error.InvalidHandshake;

        // Find Sec-WebSocket-Key header (HTTP field names are case-insensitive).
        const ws_key = compat.httpHeaderValue(request, "Sec-WebSocket-Key") orelse return error.InvalidHandshake;

        // Calculate accept key after validating the fixed-width client nonce.
        const accept_key = compat.websocketAccept(ws_key) catch return error.InvalidHandshake;

        // Send response
        const response = try std.fmt.allocPrint(client.allocator,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept_key},
        );
        defer client.allocator.free(response);

        _ = try posix.send(client.socket, response, 0);
    }

    /// Broadcast a message to all connected clients
    pub fn broadcast(self: *Self, data: []const u8, is_binary: bool) !void {
        var iter = self.clients.iterator();
        while (iter.next()) |entry| {
            if (is_binary) {
                entry.value_ptr.*.sendBinary(data) catch continue;
            } else {
                entry.value_ptr.*.send(data) catch continue;
            }
        }
    }

    /// Broadcast to a specific channel
    pub fn broadcastToChannel(self: *Self, channel_name: []const u8, data: []const u8, is_binary: bool) !void {
        const ch = self.channels.get(channel_name) orelse return;
        try ch.broadcast(data, is_binary);
    }

    /// Get or create a channel
    pub fn channel(self: *Self, name: []const u8) !*Channel {
        if (self.channels.get(name)) |ch| {
            return ch;
        }

        const ch = try self.allocator.create(Channel);
        errdefer self.allocator.destroy(ch);
        const ch_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(ch_name);
        ch.* = .{
            .name = ch_name,
            .members = std.AutoHashMap(u64, *Client).init(self.allocator),
            .allocator = self.allocator,
            .on_join = null,
            .on_leave = null,
            .is_presence = false,
        };
        errdefer ch.members.deinit();

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.channels.put(name_copy, ch);

        return ch;
    }

    /// Create a presence channel (tracks who's online)
    pub fn presenceChannel(self: *Self, name: []const u8) !*Channel {
        const ch = try self.channel(name);
        ch.is_presence = true;
        return ch;
    }

    /// Remove a client
    pub fn removeClient(self: *Self, client: *Client) void {
        // Leave all channels
        var channel_iter = client.channels.keyIterator();
        while (channel_iter.next()) |channel_name| {
            if (self.channels.get(channel_name.*)) |ch| {
                ch.removeMember(client);
            }
        }

        if (self.on_disconnect) |callback| {
            callback(client);
        }

        _ = self.clients.remove(client.id);
        client.deinit();
        self.allocator.destroy(client);
    }
};

/// WebSocket client (server-side connection)
pub const Client = struct {
    id: u64,
    socket: posix.socket_t,
    allocator: std.mem.Allocator,
    server: *Server,
    channels: std.StringHashMap(void),
    user_data: ?*anyopaque,

    const Self = @This();

    pub fn deinit(self: *Self) void {
        var iter = self.channels.keyIterator();
        while (iter.next()) |key| {
            self.allocator.free(key.*);
        }
        self.channels.deinit();
        posix.close(self.socket);
    }

    /// Send a text message
    pub fn send(self: *Self, data: []const u8) !void {
        try self.sendFrame(data, false, 0x1); // text frame
    }

    /// Send a binary message
    pub fn sendBinary(self: *Self, data: []const u8) !void {
        try self.sendFrame(data, false, 0x2); // binary frame
    }

    /// Send JSON data
    pub fn sendJson(self: *Self, value: anytype) !void {
        var buf: [8192]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buf);
        try std.json.Stringify.value(value, .{}, &writer);
        try self.send(writer.buffered());
    }

    fn sendFrame(self: *Self, data: []const u8, masked: bool, opcode: u8) !void {
        var frame_buf: [16]u8 = undefined;
        var frame_len: usize = 0;

        // First byte: FIN + opcode
        frame_buf[0] = 0x80 | opcode;
        frame_len += 1;

        // Second byte: mask flag + length
        if (data.len < 126) {
            frame_buf[1] = @intCast(data.len);
            if (masked) frame_buf[1] |= 0x80;
            frame_len += 1;
        } else if (data.len < 65536) {
            frame_buf[1] = 126;
            if (masked) frame_buf[1] |= 0x80;
            frame_buf[2] = @intCast((data.len >> 8) & 0xFF);
            frame_buf[3] = @intCast(data.len & 0xFF);
            frame_len += 3;
        } else {
            frame_buf[1] = 127;
            if (masked) frame_buf[1] |= 0x80;
            var i: u6 = 56;
            var pos: usize = 2;
            while (true) : (i -= 8) {
                frame_buf[pos] = @intCast((data.len >> i) & 0xFF);
                pos += 1;
                if (i == 0) break;
            }
            frame_len = pos;
        }

        // Send frame header
        _ = try posix.send(self.socket, frame_buf[0..frame_len], 0);

        // Send payload
        _ = try posix.send(self.socket, data, 0);
    }

    fn recvExact(socket: posix.socket_t, buf: []u8) !void {
        var offset: usize = 0;
        while (offset < buf.len) {
            const n = try posix.recv(socket, buf[offset..], 0);
            if (n == 0) return error.ConnectionClosed;
            offset += n;
        }
    }

    /// Receive a message (non-blocking)
    pub fn receive(self: *Self) !?Server.Message {
        var header: [2]u8 = undefined;
        const bytes_read = posix.recv(self.socket, &header, posix.MSG.DONTWAIT) catch |err| {
            if (err == error.WouldBlock) return null;
            return err;
        };

        if (bytes_read == 0) return error.ConnectionClosed;
        if (bytes_read == 1) {
            try recvExact(self.socket, header[1..2]);
        }

        const opcode = header[0] & 0x0F;
        const masked = (header[1] & 0x80) != 0;
        // RFC 6455 §5.1: client-to-server frames MUST be masked
        if (!masked) return error.UnmaskedClientFrame;

        var payload_len: u64 = header[1] & 0x7F;

        // Extended payload length
        if (payload_len == 126) {
            var len_bytes: [2]u8 = undefined;
            try recvExact(self.socket, &len_bytes);
            payload_len = (@as(u64, len_bytes[0]) << 8) | @as(u64, len_bytes[1]);
        } else if (payload_len == 127) {
            var len_bytes: [8]u8 = undefined;
            try recvExact(self.socket, &len_bytes);
            if ((len_bytes[0] & 0x80) != 0) return error.InvalidFrame;
            payload_len = 0;
            for (len_bytes) |byte| {
                payload_len = (payload_len << 8) | @as(u64, byte);
            }
        }

        // RFC 6455 §5.5: control frames must have payload <= 125 bytes
        if (opcode >= 0x8 and payload_len > 125) return error.InvalidFrame;
        // Enforce server max_message_size BEFORE @intCast / allocation
        const max_len = self.server.max_message_size;
        if (payload_len > max_len) return error.FrameTooLarge;

        // Masking key
        var mask: [4]u8 = undefined;
        try recvExact(self.socket, &mask);

        // Payload
        const payload = try self.allocator.alloc(u8, @intCast(payload_len));
        errdefer self.allocator.free(payload);

        if (payload_len > 0) {
            try recvExact(self.socket, payload);

            // Unmask
            for (payload, 0..) |*byte, i| {
                byte.* ^= mask[i % 4];
            }
        }

        // Handle control frames
        switch (opcode) {
            0x8 => return error.ConnectionClosed, // close
            0x9 => { // ping
                try self.sendFrame(payload, false, 0xA); // pong
                self.allocator.free(payload);
                return null;
            },
            0xA => { // pong
                self.allocator.free(payload);
                return null;
            },
            else => {},
        }

        return .{
            .data = payload,
            .is_binary = opcode == 0x2,
        };
    }

    /// Join a channel
    pub fn join(self: *Self, channel_name: []const u8) !void {
        const ch = try self.server.channel(channel_name);
        try ch.addMember(self);

        if (!self.channels.contains(channel_name)) {
            const name_copy = try self.allocator.dupe(u8, channel_name);
            errdefer self.allocator.free(name_copy);
            try self.channels.put(name_copy, {});
        }
    }

    /// Leave a channel
    pub fn leave(self: *Self, channel_name: []const u8) void {
        if (self.server.channels.get(channel_name)) |ch| {
            ch.removeMember(self);
        }

        if (self.channels.fetchRemove(channel_name)) |removed| {
            self.allocator.free(removed.key);
        }
    }

    /// Close the connection
    pub fn close(self: *Self) !void {
        try self.sendFrame(&[_]u8{}, false, 0x8); // close frame
        self.server.removeClient(self);
    }

    /// Set user data (e.g., user ID, session info)
    pub fn setUserData(self: *Self, data: *anyopaque) void {
        self.user_data = data;
    }

    /// Get user data
    pub fn getUserData(self: *Self, comptime T: type) ?*T {
        if (self.user_data) |data| {
            return @ptrCast(@alignCast(data));
        }
        return null;
    }
};

/// Channel for grouping connections
pub const Channel = struct {
    name: []const u8,
    members: std.AutoHashMap(u64, *Client),
    allocator: std.mem.Allocator,
    on_join: ?*const fn (*Client) void,
    on_leave: ?*const fn (*Client) void,
    is_presence: bool,

    const Self = @This();

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.name);
        self.members.deinit();
    }

    pub fn addMember(self: *Self, client: *Client) !void {
        try self.members.put(client.id, client);

        if (self.is_presence) {
            // Broadcast presence update
            try self.broadcastPresenceUpdate();
        }

        if (self.on_join) |callback| {
            callback(client);
        }
    }

    pub fn removeMember(self: *Self, client: *Client) void {
        _ = self.members.remove(client.id);

        if (self.is_presence) {
            // Broadcast presence update
            self.broadcastPresenceUpdate() catch {};
        }

        if (self.on_leave) |callback| {
            callback(client);
        }
    }

    pub fn broadcast(self: *Self, data: []const u8, is_binary: bool) !void {
        var iter = self.members.iterator();
        while (iter.next()) |entry| {
            if (is_binary) {
                entry.value_ptr.*.sendBinary(data) catch continue;
            } else {
                entry.value_ptr.*.send(data) catch continue;
            }
        }
    }

    pub fn broadcastExcept(self: *Self, data: []const u8, is_binary: bool, except_client: *Client) !void {
        var iter = self.members.iterator();
        while (iter.next()) |entry| {
            if (entry.key_ptr.* == except_client.id) continue;

            if (is_binary) {
                entry.value_ptr.*.sendBinary(data) catch continue;
            } else {
                entry.value_ptr.*.send(data) catch continue;
            }
        }
    }

    pub fn memberCount(self: *Self) usize {
        return self.members.count();
    }

    fn broadcastPresenceUpdate(self: *Self) !void {
        // Build JSON dynamically to prevent any fixed-buffer stack overflow
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        const w = &aw.writer;

        try w.writeAll("{\"type\":\"presence\",\"channel\":");
        try std.json.Stringify.value(self.name, .{}, w);
        try w.writeAll(",\"members\":[");

        var iter = self.members.keyIterator();
        var i: usize = 0;
        while (iter.next()) |id| : (i += 1) {
            if (i > 0) try w.writeByte(',');
            try w.print("{d}", .{id.*});
        }

        try w.writeAll("]}");
        try self.broadcast(aw.written(), false);
    }

    /// Get all member IDs
    pub fn getMemberIds(self: *Self, out_buf: []u64) usize {
        var count: usize = 0;
        var iter = self.members.keyIterator();
        while (iter.next()) |id| {
            if (count < out_buf.len) {
                out_buf[count] = id.*;
                count += 1;
            }
        }
        return count;
    }
};

// Tests
test "server init" {
    const allocator = std.testing.allocator;
    // Can't actually bind in tests without port conflicts, so just test config
    _ = Server.Config{
        .port = 8080,
        .max_connections = 1000,
    };
    _ = allocator;
}
