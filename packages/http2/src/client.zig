const std = @import("std");
const hpack = @import("hpack.zig");
const frame = @import("frame.zig");

/// HTTP/2 Client implementation
///
/// Features:
/// - Binary framing layer
/// - Stream multiplexing
/// - Header compression (HPACK)
/// - Flow control
/// - Server push handling
/// - Connection management
pub const HTTP2Client = struct {
    allocator: std.mem.Allocator,
    stream: std.net.Stream,
    hpack_encoder: hpack.Encoder,
    hpack_decoder: hpack.Decoder,
    streams: std.AutoHashMap(u32, *Stream),
    next_stream_id: u32,
    window_size: u32,
    settings: Settings,
    running: bool,

    pub const Settings = struct {
        header_table_size: u32 = 4096,
        enable_push: bool = true,
        max_concurrent_streams: u32 = 100,
        initial_window_size: u32 = 65535,
        max_frame_size: u32 = 16384,
        max_header_list_size: u32 = std.math.maxInt(u32),
    };

    pub const Stream = struct {
        id: u32,
        state: StreamState,
        window_size: u32,
        headers: std.StringHashMap([]const u8),
        data: std.ArrayList(u8),
        response_complete: bool,

        pub const StreamState = enum {
            idle,
            open,
            half_closed_local,
            half_closed_remote,
            closed,
        };

        pub fn init(allocator: std.mem.Allocator, id: u32) Stream {
            return .{
                .id = id,
                .state = .idle,
                .window_size = 65535,
                .headers = std.StringHashMap([]const u8).init(allocator),
                .data = std.ArrayList(u8).init(allocator),
                .response_complete = false,
            };
        }

        pub fn deinit(self: *Stream) void {
            var it = self.headers.iterator();
            while (it.next()) |entry| {
                self.headers.allocator.free(entry.key_ptr.*);
                self.headers.allocator.free(entry.value_ptr.*);
            }
            self.headers.deinit();
            self.data.deinit();
        }
    };

    pub const Request = struct {
        method: []const u8,
        path: []const u8,
        headers: std.StringHashMap([]const u8),
        body: ?[]const u8,
    };

    pub const Response = struct {
        status: u16,
        headers: std.StringHashMap([]const u8),
        body: []const u8,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Response) void {
            var it = self.headers.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            self.headers.deinit();
            self.allocator.free(self.body);
        }
    };

    pub fn init(allocator: std.mem.Allocator, stream: std.net.Stream) !HTTP2Client {
        return .{
            .allocator = allocator,
            .stream = stream,
            .hpack_encoder = hpack.Encoder.init(allocator),
            .hpack_decoder = hpack.Decoder.init(allocator),
            .streams = std.AutoHashMap(u32, *Stream).init(allocator),
            .next_stream_id = 1,
            .window_size = 65535,
            .settings = .{},
            .running = false,
        };
    }

    pub fn deinit(self: *HTTP2Client) void {
        var it = self.streams.valueIterator();
        while (it.next()) |stream_ptr| {
            stream_ptr.*.deinit();
            self.allocator.destroy(stream_ptr.*);
        }
        self.streams.deinit();
        self.hpack_encoder.deinit();
        self.hpack_decoder.deinit();
        self.stream.close();
    }

    /// Connect and send connection preface
    pub fn connect(self: *HTTP2Client) !void {
        // Send connection preface
        try self.stream.writeAll("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");

        // Send initial SETTINGS frame
        try self.sendSettings();

        self.running = true;
    }

    /// Send a request and return response
    pub fn request(self: *HTTP2Client, req: Request) !Response {
        const stream_id = self.next_stream_id;
        self.next_stream_id += 2; // Client uses odd stream IDs

        // Create stream and always remove+destroy it once this request completes or fails.
        const stream_ptr = try self.allocator.create(Stream);
        errdefer self.allocator.destroy(stream_ptr);
        stream_ptr.* = Stream.init(self.allocator, stream_id);
        errdefer stream_ptr.deinit();
        try self.streams.put(stream_id, stream_ptr);
        defer {
            if (self.streams.fetchRemove(stream_id)) |kv| {
                kv.value.deinit();
                self.allocator.destroy(kv.value);
            }
        }

        // Send HEADERS frame
        try self.sendHeaders(stream_id, req);

        // Send DATA frame if body exists
        if (req.body) |body| {
            try self.sendData(stream_id, body, true);
        }

        // Wait for response
        return try self.readResponse(stream_id);
    }

    fn sendSettings(self: *HTTP2Client) !void {
        var settings_frame = frame.SettingsFrame.init();
        settings_frame.header_table_size = self.settings.header_table_size;
        settings_frame.enable_push = self.settings.enable_push;
        settings_frame.max_concurrent_streams = self.settings.max_concurrent_streams;
        settings_frame.initial_window_size = self.settings.initial_window_size;
        settings_frame.max_frame_size = self.settings.max_frame_size;

        const encoded = try settings_frame.encode(self.allocator);
        defer self.allocator.free(encoded);

        try self.stream.writeAll(encoded);
    }

    fn sendHeaders(self: *HTTP2Client, stream_id: u32, req: Request) !void {
        // Encode pseudo-headers
        var headers = std.ArrayList(hpack.Header).init(self.allocator);
        defer headers.deinit();

        try headers.append(.{ .name = ":method", .value = req.method });
        try headers.append(.{ .name = ":path", .value = req.path });
        try headers.append(.{ .name = ":scheme", .value = "https" });
        try headers.append(.{ .name = ":authority", .value = "localhost" });

        // Add regular headers
        var it = req.headers.iterator();
        while (it.next()) |entry| {
            try headers.append(.{
                .name = entry.key_ptr.*,
                .value = entry.value_ptr.*,
            });
        }

        // Encode with HPACK
        const encoded_headers = try self.hpack_encoder.encode(headers.items);
        defer self.allocator.free(encoded_headers);

        // Create HEADERS frame
        var headers_frame = frame.HeadersFrame.init(stream_id);
        headers_frame.end_headers = true;
        headers_frame.end_stream = (req.body == null);
        headers_frame.fragment = encoded_headers;

        const encoded = try headers_frame.encode(self.allocator);
        defer self.allocator.free(encoded);

        try self.stream.writeAll(encoded);
    }

    fn sendData(self: *HTTP2Client, stream_id: u32, data: []const u8, end_stream: bool) !void {
        const max_chunk: usize = @max(@as(usize, 16384), @as(usize, self.settings.max_frame_size));
        if (data.len == 0) {
            var data_frame = frame.DataFrame.init(stream_id);
            data_frame.end_stream = end_stream;
            data_frame.data = data;
            const encoded = try data_frame.encode(self.allocator);
            defer self.allocator.free(encoded);
            try self.stream.writeAll(encoded);
            return;
        }
        const stream_ptr = self.streams.get(stream_id);
        var offset: usize = 0;
        while (offset < data.len) {
            const stream_win: usize = if (stream_ptr) |sp| sp.window_size else self.window_size;
            const avail_win: usize = @min(@as(usize, self.window_size), stream_win);
            if (avail_win == 0) return error.FlowControlError;

            const chunk_len = @min(data.len - offset, @min(max_chunk, avail_win));
            const end = offset + chunk_len;
            const is_last = end == data.len;
            var data_frame = frame.DataFrame.init(stream_id);
            data_frame.end_stream = end_stream and is_last;
            data_frame.data = data[offset..end];

            const encoded = try data_frame.encode(self.allocator);
            defer self.allocator.free(encoded);
            try self.stream.writeAll(encoded);
            self.window_size -= @intCast(chunk_len);
            if (stream_ptr) |sp| sp.window_size -= @intCast(chunk_len);
            offset = end;
        }
    }

    fn sendWindowUpdate(self: *HTTP2Client, stream_id: u32, increment: u32) !void {
        const wu = frame.WindowUpdateFrame{
            .stream_id = stream_id,
            .increment = increment,
        };
        const encoded = try wu.encode(self.allocator);
        defer self.allocator.free(encoded);
        try self.stream.writeAll(encoded);
    }

    fn readResponse(self: *HTTP2Client, stream_id: u32) !Response {
        const stream_ptr = self.streams.get(stream_id) orelse return error.StreamNotFound;

        // Read frames until response is complete
        while (!stream_ptr.response_complete) {
            const received_frame = try self.readFrame();
            try self.processFrame(received_frame);
        }

        // Build response
        const status_str = stream_ptr.headers.get(":status") orelse return error.MissingStatus;
        const status = try std.fmt.parseInt(u16, status_str, 10);

        var response = Response{
            .status = status,
            .headers = std.StringHashMap([]const u8).init(self.allocator),
            .body = try stream_ptr.data.toOwnedSlice(),
            .allocator = self.allocator,
        };
        errdefer response.deinit();

        // Copy headers (excluding pseudo-headers)
        var it = stream_ptr.headers.iterator();
        while (it.next()) |entry| {
            if (!std.mem.startsWith(u8, entry.key_ptr.*, ":")) {
                const k = try self.allocator.dupe(u8, entry.key_ptr.*);
                errdefer self.allocator.free(k);
                const v = try self.allocator.dupe(u8, entry.value_ptr.*);
                errdefer self.allocator.free(v);
                try response.headers.put(k, v);
            }
        }

        return response;
    }

    fn readFrame(self: *HTTP2Client) !frame.Frame {
        // Read frame header (9 bytes)
        var header_buf: [9]u8 = undefined;
        try self.stream.reader().readNoEof(&header_buf);

        const length = (@as(u32, header_buf[0]) << 16) |
            (@as(u32, header_buf[1]) << 8) |
            @as(u32, header_buf[2]);

        const frame_type = header_buf[3];
        const flags = header_buf[4];
        const stream_id = (@as(u32, header_buf[5] & 0x7F) << 24) |
            (@as(u32, header_buf[6]) << 16) |
            (@as(u32, header_buf[7]) << 8) |
            @as(u32, header_buf[8]);

        // Enforce configured max frame size BEFORE allocating payload
        const max_frame = @min(self.settings.max_frame_size, 16_777_215);
        if (length > max_frame) return error.FrameTooLarge;

        // Read payload
        const payload = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(payload);

        if (length > 0) {
            try self.stream.reader().readNoEof(payload);
        }

        return frame.Frame{
            .type = @enumFromInt(frame_type),
            .flags = flags,
            .stream_id = stream_id,
            .payload = payload,
        };
    }

    fn processFrame(self: *HTTP2Client, received_frame: frame.Frame) !void {
        defer self.allocator.free(received_frame.payload);

        switch (received_frame.type) {
            .HEADERS => {
                const stream_ptr = self.streams.get(received_frame.stream_id) orelse return;

                // Strip optional PADDED (0x08) and PRIORITY (0x20) fields
                var fragment = received_frame.payload;
                var pad_len: usize = 0;
                if ((received_frame.flags & 0x08) != 0) {
                    if (fragment.len < 1) return error.MalformedFrame;
                    pad_len = fragment[0];
                    fragment = fragment[1..];
                }
                if ((received_frame.flags & 0x20) != 0) {
                    if (fragment.len < 5) return error.MalformedFrame;
                    fragment = fragment[5..];
                }
                if (pad_len > fragment.len) return error.MalformedFrame;
                fragment = fragment[0 .. fragment.len - pad_len];

                // Decode HPACK headers
                const headers = try self.hpack_decoder.decode(fragment);
                defer {
                    for (headers) |header| {
                        self.allocator.free(header.name);
                        self.allocator.free(header.value);
                    }
                    self.allocator.free(headers);
                }

                for (headers) |header| {
                    const name_copy = try self.allocator.dupe(u8, header.name);
                    errdefer self.allocator.free(name_copy);
                    const value_copy = try self.allocator.dupe(u8, header.value);
                    errdefer self.allocator.free(value_copy);
                    try stream_ptr.headers.ensureUnusedCapacity(1);
                    if (stream_ptr.headers.fetchRemove(name_copy)) |old| {
                        self.allocator.free(old.key);
                        self.allocator.free(old.value);
                    }
                    stream_ptr.headers.putAssumeCapacity(name_copy, value_copy);
                }

                if ((received_frame.flags & 0x01) != 0) { // END_STREAM
                    stream_ptr.response_complete = true;
                }
            },
            .DATA => {
                const stream_ptr = self.streams.get(received_frame.stream_id) orelse return;
                var data_slice = received_frame.payload;
                if ((received_frame.flags & 0x08) != 0) {
                    if (data_slice.len < 1) return error.MalformedFrame;
                    const pad_len: usize = data_slice[0];
                    data_slice = data_slice[1..];
                    if (pad_len > data_slice.len) return error.MalformedFrame;
                    data_slice = data_slice[0 .. data_slice.len - pad_len];
                }
                try stream_ptr.data.appendSlice(data_slice);

                const is_end_stream = (received_frame.flags & 0x01) != 0;
                if (received_frame.payload.len > 0) {
                    const inc: u32 = @intCast(received_frame.payload.len);
                    try self.sendWindowUpdate(0, inc);
                    if (!is_end_stream) {
                        try self.sendWindowUpdate(received_frame.stream_id, inc);
                    }
                }

                if (is_end_stream) { // END_STREAM
                    stream_ptr.response_complete = true;
                }
            },
            .SETTINGS => {
                if ((received_frame.flags & 0x01) != 0) {
                    if (received_frame.payload.len != 0) return error.MalformedFrame;
                    return;
                }
                // Send SETTINGS ACK
                var ack_frame = frame.SettingsFrame.init();
                ack_frame.ack = true;
                const encoded = try ack_frame.encode(self.allocator);
                defer self.allocator.free(encoded);
                try self.stream.writeAll(encoded);
            },
            .WINDOW_UPDATE => {
                if (received_frame.payload.len != 4) return error.MalformedFrame;
                const increment = (@as(u32, received_frame.payload[0] & 0x7F) << 24) |
                    (@as(u32, received_frame.payload[1]) << 16) |
                    (@as(u32, received_frame.payload[2]) << 8) |
                    @as(u32, received_frame.payload[3]);
                if (increment == 0) return error.ProtocolError;

                if (received_frame.stream_id == 0) {
                    const new_win = std.math.add(u32, self.window_size, increment) catch return error.FlowControlError;
                    if (new_win > 0x7FFFFFFF) return error.FlowControlError;
                    self.window_size = new_win;
                } else if (self.streams.get(received_frame.stream_id)) |stream_ptr| {
                    const new_win = std.math.add(u32, stream_ptr.window_size, increment) catch return error.FlowControlError;
                    if (new_win > 0x7FFFFFFF) return error.FlowControlError;
                    stream_ptr.window_size = new_win;
                }
            },
            .PING => {
                if (received_frame.payload.len != 8) return error.MalformedFrame;
                // Never reply to PING ACK frames (RFC 7540 §6.7)
                if ((received_frame.flags & 0x01) != 0) return;
                // Send PING ACK
                var pong_frame = frame.PingFrame.init();
                pong_frame.ack = true;
                @memcpy(&pong_frame.data, received_frame.payload[0..8]);
                const encoded = try pong_frame.encode(self.allocator);
                defer self.allocator.free(encoded);
                try self.stream.writeAll(encoded);
            },
            .GOAWAY => {
                self.running = false;
            },
            else => {},
        }
    }
};

/// Convenience functions
pub fn get(allocator: std.mem.Allocator, url: []const u8) !HTTP2Client.Response {
    const uri = try std.Uri.parse(url);
    const address = try std.net.Address.parseIp(uri.host.?, 443);
    const stream = try std.net.tcpConnectToAddress(address);

    var client = try HTTP2Client.init(allocator, stream);
    defer client.deinit();

    try client.connect();

    var headers = std.StringHashMap([]const u8).init(allocator);
    defer headers.deinit();

    const request = HTTP2Client.Request{
        .method = "GET",
        .path = uri.path,
        .headers = headers,
        .body = null,
    };

    return try client.request(request);
}

pub fn post(
    allocator: std.mem.Allocator,
    url: []const u8,
    body: []const u8,
) !HTTP2Client.Response {
    const uri = try std.Uri.parse(url);
    const address = try std.net.Address.parseIp(uri.host.?, 443);
    const stream = try std.net.tcpConnectToAddress(address);

    var client = try HTTP2Client.init(allocator, stream);
    defer client.deinit();

    try client.connect();

    var headers = std.StringHashMap([]const u8).init(allocator);
    defer headers.deinit();
    try headers.put("content-type", "application/json");

    const request = HTTP2Client.Request{
        .method = "POST",
        .path = uri.path,
        .headers = headers,
        .body = body,
    };

    return try client.request(request);
}
