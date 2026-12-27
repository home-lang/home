const std = @import("std");
const hpack = @import("hpack.zig");
const frame = @import("frame.zig");

/// HTTP/2 Server implementation
///
/// Features:
/// - Binary framing layer
/// - Stream multiplexing
/// - Header compression (HPACK)
/// - Flow control
/// - Server push support
/// - Connection management
/// - Request routing
pub const HTTP2Server = struct {
    allocator: std.mem.Allocator,
    address: std.net.Address,
    listener: ?std.net.Server,
    settings: Settings,
    handler: RequestHandler,
    running: bool,

    pub const Settings = struct {
        header_table_size: u32 = 4096,
        enable_push: bool = true,
        max_concurrent_streams: u32 = 100,
        initial_window_size: u32 = 65535,
        max_frame_size: u32 = 16384,
        max_header_list_size: u32 = std.math.maxInt(u32),
    };

    pub const Request = struct {
        method: []const u8,
        path: []const u8,
        scheme: []const u8,
        authority: []const u8,
        headers: std.StringHashMap([]const u8),
        body: []const u8,
        stream_id: u32,
        allocator: std.mem.Allocator,

        pub fn deinit(self: *Request) void {
            self.allocator.free(self.method);
            self.allocator.free(self.path);
            self.allocator.free(self.scheme);
            self.allocator.free(self.authority);
            var it = self.headers.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.allocator.free(entry.value_ptr.*);
            }
            self.headers.deinit();
            self.allocator.free(self.body);
        }
    };

    pub const Response = struct {
        status: u16,
        headers: std.StringHashMap([]const u8),
        body: []const u8,

        pub fn init(allocator: std.mem.Allocator, status: u16) Response {
            return .{
                .status = status,
                .headers = std.StringHashMap([]const u8).init(allocator),
                .body = &.{},
            };
        }

        pub fn deinit(self: *Response) void {
            self.headers.deinit();
        }

        pub fn setBody(self: *Response, body: []const u8) void {
            self.body = body;
        }

        pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
            try self.headers.put(name, value);
        }
    };

    /// Request handler callback
    pub const RequestHandler = *const fn (req: *Request) anyerror!Response;

    /// Server connection state
    const Connection = struct {
        allocator: std.mem.Allocator,
        stream: std.net.Stream,
        hpack_encoder: hpack.Encoder,
        hpack_decoder: hpack.Decoder,
        streams: std.AutoHashMap(u32, *Stream),
        next_stream_id: u32,
        window_size: u32,
        /// Server's own receive-side limits (immutable by peer SETTINGS frames per RFC 7540 §6.5).
        settings: Settings,
        /// Peer's advertised receive-side limits (updated by incoming SETTINGS frames).
        peer_settings: Settings = .{},
        /// Cumulative buffered request body bytes across active streams on this connection.
        buffered_body_bytes: usize = 0,
        handler: RequestHandler,

        const MAX_STREAM_BODY_BYTES: usize = 16 * 1024 * 1024;
        const MAX_CONN_BODY_BYTES: usize = 64 * 1024 * 1024;

        const Stream = struct {
            id: u32,
            state: StreamState,
            window_size: u32,
            headers: std.StringHashMap([]const u8),
            data: std.ArrayList(u8),
            headers_complete: bool,
            request_complete: bool,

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
                    .headers_complete = false,
                    .request_complete = false,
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

        pub fn init(
            allocator: std.mem.Allocator,
            stream: std.net.Stream,
            settings: Settings,
            handler: RequestHandler,
        ) !Connection {
            return .{
                .allocator = allocator,
                .stream = stream,
                .hpack_encoder = hpack.Encoder.init(allocator),
                .hpack_decoder = hpack.Decoder.init(allocator),
                .streams = std.AutoHashMap(u32, *Stream).init(allocator),
                .next_stream_id = 2, // Server uses even stream IDs
                .window_size = 65535,
                .settings = settings,
                .handler = handler,
            };
        }

        pub fn deinit(self: *Connection) void {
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

        /// Handle client connection
        pub fn handle(self: *Connection) !void {
            // Read connection preface
            var preface_buf: [24]u8 = undefined;
            try self.stream.reader().readNoEof(&preface_buf);

            const expected_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
            if (!std.mem.eql(u8, &preface_buf, expected_preface)) {
                return error.InvalidPreface;
            }

            // Send SETTINGS frame
            try self.sendSettings();

            // Process frames
            while (true) {
                const received_frame = self.readFrame() catch |err| {
                    if (err == error.EndOfStream) break;
                    return err;
                };

                // processFrame's own `defer self.allocator.free(payload)`
                // owns the payload regardless of success/failure; freeing
                // it again here would be a double-free.
                try self.processFrame(received_frame);
            }
        }

        fn sendSettings(self: *Connection) !void {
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

        fn readFrame(self: *Connection) !frame.Frame {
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

        fn processFrame(self: *Connection, received_frame: frame.Frame) !void {
            defer self.allocator.free(received_frame.payload);

            switch (received_frame.type) {
                .HEADERS => try self.handleHeadersFrame(received_frame),
                .DATA => try self.handleDataFrame(received_frame),
                .SETTINGS => try self.handleSettingsFrame(received_frame),
                .WINDOW_UPDATE => try self.handleWindowUpdateFrame(received_frame),
                .PING => try self.handlePingFrame(received_frame),
                .RST_STREAM => try self.handleRstStreamFrame(received_frame),
                .GOAWAY => return,
                else => {},
            }
        }

        fn handleHeadersFrame(self: *Connection, received_frame: frame.Frame) !void {
            const stream_id = received_frame.stream_id;
            if (stream_id == 0) return error.ProtocolError;

            // Strip optional PADDED (0x08) and PRIORITY (0x20) fields per RFC 7540 §6.2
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

            // Get or create stream
            const stream_ptr = try self.getOrCreateStream(stream_id);
            if (stream_ptr.state == .closed or stream_ptr.state == .half_closed_remote) {
                return error.StreamClosed;
            }
            if (stream_ptr.state == .idle) {
                stream_ptr.state = .open;
            }

            // Decode HPACK headers
            const headers = try self.hpack_decoder.decode(fragment);
            defer {
                for (headers) |header| {
                    self.allocator.free(header.name);
                    self.allocator.free(header.value);
                }
                self.allocator.free(headers);
            }

            // Store headers. Dupe name+value first so a failed second
            // dupe doesn't leak the first, and an errdefer guards the
            // `put` call.
            for (headers) |header| {
                const name_copy = try self.allocator.dupe(u8, header.name);
                errdefer self.allocator.free(name_copy);
                const value_copy = try self.allocator.dupe(u8, header.value);
                errdefer self.allocator.free(value_copy);
                if (stream_ptr.headers.fetchRemove(name_copy)) |old| {
                    self.allocator.free(old.key);
                    self.allocator.free(old.value);
                }
                try stream_ptr.headers.put(name_copy, value_copy);
            }

            // Check if headers are complete
            if ((received_frame.flags & 0x04) != 0) { // END_HEADERS
                stream_ptr.headers_complete = true;
            }

            // Check if request is complete (do NOT overwrite `.closed` back to `.open`)
            if ((received_frame.flags & 0x01) != 0) { // END_STREAM
                stream_ptr.state = .half_closed_remote;
                stream_ptr.request_complete = true;
                try self.handleRequest(stream_id);
            }
        }

        fn handleDataFrame(self: *Connection, received_frame: frame.Frame) !void {
            const stream_id = received_frame.stream_id;
            if (stream_id == 0) return error.ProtocolError;
            const stream_ptr = self.streams.get(stream_id) orelse return error.StreamClosed;
            if (stream_ptr.state != .open) return error.StreamClosed;

            // Strip optional PADDED (0x08) bytes per RFC 7540 §6.1
            var data_slice = received_frame.payload;
            if ((received_frame.flags & 0x08) != 0) {
                if (data_slice.len < 1) return error.MalformedFrame;
                const pad_len: usize = data_slice[0];
                data_slice = data_slice[1..];
                if (pad_len > data_slice.len) return error.MalformedFrame;
                data_slice = data_slice[0 .. data_slice.len - pad_len];
            }

            // Enforce per-stream and per-connection body caps before buffering
            if (stream_ptr.data.items.len + data_slice.len > MAX_STREAM_BODY_BYTES or
                self.buffered_body_bytes + data_slice.len > MAX_CONN_BODY_BYTES)
            {
                return error.PayloadTooLarge;
            }

            // Append data
            try stream_ptr.data.appendSlice(data_slice);
            self.buffered_body_bytes += data_slice.len;

            const is_end_stream = (received_frame.flags & 0x01) != 0;

            // Always replenish the connection-level flow-control window (stream 0)
            // for flow-controlled DATA frames, and replenish the stream window while open.
            if (received_frame.payload.len > 0) {
                const inc: u32 = @intCast(received_frame.payload.len);
                try self.sendWindowUpdate(0, inc);
                if (!is_end_stream) {
                    try self.sendWindowUpdate(stream_id, inc);
                }
            }

            // Check if request is complete
            if (is_end_stream) {
                stream_ptr.state = .half_closed_remote;
                stream_ptr.request_complete = true;
                try self.handleRequest(stream_id);
            }
        }

        fn handleSettingsFrame(self: *Connection, received_frame: frame.Frame) !void {
            if ((received_frame.flags & 0x01) != 0) { // ACK
                if (received_frame.payload.len != 0) return error.MalformedFrame;
                return;
            }
            if (received_frame.payload.len % 6 != 0) return error.MalformedFrame;

            // Update `peer_settings` (never overwrite server receive-side `self.settings`!)
            var i: usize = 0;
            while (i + 6 <= received_frame.payload.len) : (i += 6) {
                const id = (@as(u16, received_frame.payload[i]) << 8) |
                    @as(u16, received_frame.payload[i + 1]);
                const value = (@as(u32, received_frame.payload[i + 2]) << 24) |
                    (@as(u32, received_frame.payload[i + 3]) << 16) |
                    (@as(u32, received_frame.payload[i + 4]) << 8) |
                    @as(u32, received_frame.payload[i + 5]);

                switch (id) {
                    0x01 => self.peer_settings.header_table_size = value,
                    0x02 => {
                        if (value > 1) return error.ProtocolError;
                        self.peer_settings.enable_push = (value != 0);
                    },
                    0x03 => self.peer_settings.max_concurrent_streams = value,
                    0x04 => {
                        if (value > 0x7FFFFFFF) return error.FlowControlError;
                        self.peer_settings.initial_window_size = value;
                    },
                    0x05 => {
                        if (value < 16384 or value > 16777215) return error.ProtocolError;
                        self.peer_settings.max_frame_size = value;
                    },
                    0x06 => self.peer_settings.max_header_list_size = value,
                    else => {},
                }
            }

            // Send SETTINGS ACK
            var ack_frame = frame.SettingsFrame.init();
            ack_frame.ack = true;
            const encoded = try ack_frame.encode(self.allocator);
            defer self.allocator.free(encoded);
            try self.stream.writeAll(encoded);
        }

        fn handleWindowUpdateFrame(self: *Connection, received_frame: frame.Frame) !void {
            // WINDOW_UPDATE carries a 4-byte increment; reject malformed
            // frames rather than panicking on OOB access.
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
        }

        fn handlePingFrame(self: *Connection, received_frame: frame.Frame) !void {
            // PING frames carry exactly 8 opaque bytes (RFC 7540 §6.7).
            if (received_frame.payload.len != 8) return error.MalformedFrame;
            // Never reply to PING ACK frames (prevents infinite amplification loop).
            if ((received_frame.flags & 0x01) != 0) return;
            // Send PING ACK
            var pong_frame = frame.PingFrame.init();
            pong_frame.ack = true;
            @memcpy(&pong_frame.data, received_frame.payload[0..8]);
            const encoded = try pong_frame.encode(self.allocator);
            defer self.allocator.free(encoded);
            try self.stream.writeAll(encoded);
        }

        fn handleRstStreamFrame(self: *Connection, received_frame: frame.Frame) !void {
            const stream_id = received_frame.stream_id;
            if (stream_id == 0) return error.ProtocolError;
            if (received_frame.payload.len != 4) return error.MalformedFrame;
            if (self.streams.get(stream_id)) |stream_ptr| {
                self.buffered_body_bytes -|= stream_ptr.data.items.len;
                stream_ptr.data.clearAndFree();
                stream_ptr.state = .closed;
            }
        }

        fn handleRequest(self: *Connection, stream_id: u32) !void {
            const stream_ptr = self.streams.get(stream_id) orelse return;

            if (!stream_ptr.headers_complete or !stream_ptr.request_complete) {
                return;
            }

            // Build request
            var request = Request{
                .method = try self.allocator.dupe(u8, stream_ptr.headers.get(":method") orelse "GET"),
                .path = try self.allocator.dupe(u8, stream_ptr.headers.get(":path") orelse "/"),
                .scheme = try self.allocator.dupe(u8, stream_ptr.headers.get(":scheme") orelse "https"),
                .authority = try self.allocator.dupe(u8, stream_ptr.headers.get(":authority") orelse ""),
                .headers = std.StringHashMap([]const u8).init(self.allocator),
                .body = try stream_ptr.data.toOwnedSlice(),
                .stream_id = stream_id,
                .allocator = self.allocator,
            };
            defer request.deinit();

            // Copy non-pseudo headers. Dupe each piece into a local so
            // a failed second dupe doesn't leak the first, and errdefer
            // guards the `put` call.
            var it = stream_ptr.headers.iterator();
            while (it.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.key_ptr.*, ":")) {
                    const key_copy = try self.allocator.dupe(u8, entry.key_ptr.*);
                    errdefer self.allocator.free(key_copy);
                    const val_copy = try self.allocator.dupe(u8, entry.value_ptr.*);
                    errdefer self.allocator.free(val_copy);
                    try request.headers.put(key_copy, val_copy);
                }
            }

            // Call handler and always release Response header map
            self.buffered_body_bytes -|= request.body.len;
            var response = try self.handler(&request);
            defer response.deinit();

            // Send response
            try self.sendResponse(stream_id, response);

            // Clean up stream
            stream_ptr.state = .closed;
        }

        fn sendResponse(self: *Connection, stream_id: u32, response: Response) !void {
            // Encode headers
            var headers = std.ArrayList(hpack.Header).init(self.allocator);
            defer headers.deinit();

            // Status pseudo-header
            var status_buf: [3]u8 = undefined;
            const status_str = try std.fmt.bufPrint(&status_buf, "{d}", .{response.status});
            try headers.append(.{ .name = ":status", .value = status_str });

            // Regular headers
            var it = response.headers.iterator();
            while (it.next()) |entry| {
                try headers.append(.{
                    .name = entry.key_ptr.*,
                    .value = entry.value_ptr.*,
                });
            }

            // Add content-length if body exists
            if (response.body.len > 0) {
                var len_buf: [32]u8 = undefined;
                const len_str = try std.fmt.bufPrint(&len_buf, "{d}", .{response.body.len});
                try headers.append(.{ .name = "content-length", .value = len_str });
            }

            // Encode with HPACK
            const encoded_headers = try self.hpack_encoder.encode(headers.items);
            defer self.allocator.free(encoded_headers);

            // Send HEADERS frame
            var headers_frame = frame.HeadersFrame.init(stream_id);
            headers_frame.end_headers = true;
            headers_frame.end_stream = (response.body.len == 0);
            headers_frame.fragment = encoded_headers;

            const encoded = try headers_frame.encode(self.allocator);
            defer self.allocator.free(encoded);
            try self.stream.writeAll(encoded);

            // Send DATA frame if body exists
            if (response.body.len > 0) {
                try self.sendData(stream_id, response.body, true);
            }
        }

        fn sendData(self: *Connection, stream_id: u32, data: []const u8, end_stream: bool) !void {
            const max_chunk: usize = @max(@as(usize, 16384), @as(usize, self.peer_settings.max_frame_size));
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

        fn sendWindowUpdate(self: *Connection, stream_id: u32, increment: u32) !void {
            var buffer: [13]u8 = undefined;

            // Frame header
            buffer[0] = 0; // Length (3 bytes)
            buffer[1] = 0;
            buffer[2] = 4;
            buffer[3] = @intFromEnum(frame.FrameType.WINDOW_UPDATE);
            buffer[4] = 0; // Flags
            buffer[5] = @intCast((stream_id >> 24) & 0xFF);
            buffer[6] = @intCast((stream_id >> 16) & 0xFF);
            buffer[7] = @intCast((stream_id >> 8) & 0xFF);
            buffer[8] = @intCast(stream_id & 0xFF);

            // Payload
            buffer[9] = @intCast((increment >> 24) & 0x7F);
            buffer[10] = @intCast((increment >> 16) & 0xFF);
            buffer[11] = @intCast((increment >> 8) & 0xFF);
            buffer[12] = @intCast(increment & 0xFF);

            try self.stream.writeAll(&buffer);
        }

        fn getOrCreateStream(self: *Connection, stream_id: u32) !*Stream {
            if (self.streams.get(stream_id)) |stream_ptr| {
                return stream_ptr;
            }

            // Reap closed streams when table approaches limit so closed streams don't accumulate unboundedly
            if (self.streams.count() >= self.settings.max_concurrent_streams) {
                var to_remove: [32]u32 = undefined;
                var n_remove: usize = 0;
                var it = self.streams.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.*.state == .closed and n_remove < to_remove.len) {
                        to_remove[n_remove] = entry.key_ptr.*;
                        n_remove += 1;
                    }
                }
                for (to_remove[0..n_remove]) |id| {
                    if (self.streams.fetchRemove(id)) |kv| {
                        self.buffered_body_bytes -|= kv.value.data.items.len;
                        kv.value.deinit();
                        self.allocator.destroy(kv.value);
                    }
                }
            }
            if (self.streams.count() >= self.settings.max_concurrent_streams) {
                return error.TooManyStreams;
            }

            const stream_ptr = try self.allocator.create(Stream);
            errdefer self.allocator.destroy(stream_ptr);
            stream_ptr.* = Stream.init(self.allocator, stream_id);
            errdefer stream_ptr.deinit();
            try self.streams.put(stream_id, stream_ptr);
            return stream_ptr;
        }

        /// Server push - send a push promise
        pub fn pushPromise(
            self: *Connection,
            stream_id: u32,
            promised_method: []const u8,
            promised_path: []const u8,
        ) !u32 {
            if (!self.peer_settings.enable_push) return error.PushDisabled;

            // Encode push promise headers
            var headers = std.ArrayList(hpack.Header).init(self.allocator);
            defer headers.deinit();

            try headers.append(.{ .name = ":method", .value = promised_method });
            try headers.append(.{ .name = ":path", .value = promised_path });
            try headers.append(.{ .name = ":scheme", .value = "https" });
            try headers.append(.{ .name = ":authority", .value = "localhost" });

            const encoded_headers = try self.hpack_encoder.encode(headers.items);
            defer self.allocator.free(encoded_headers);

            const payload_len = 4 + encoded_headers.len;
            const max_frame = @min(@as(usize, self.peer_settings.max_frame_size), std.math.maxInt(u24));
            if (payload_len > max_frame) return error.FrameTooLarge;

            const promised_stream_id = self.next_stream_id;
            self.next_stream_id += 2;

            // Build PUSH_PROMISE frame
            var buffer = std.ArrayList(u8).init(self.allocator);
            defer buffer.deinit();

            // Promised stream ID (4 bytes, reserved bit masked)
            try buffer.writer().writeInt(u32, promised_stream_id & 0x7FFFFFFF, .big);

            // Header block fragment
            try buffer.appendSlice(encoded_headers);

            const payload = try buffer.toOwnedSlice();
            defer self.allocator.free(payload);

            // Frame header
            var frame_buf = std.ArrayList(u8).init(self.allocator);
            defer frame_buf.deinit();

            try frame_buf.writer().writeInt(u24, @intCast(payload.len), .big);
            try frame_buf.append(@intFromEnum(frame.FrameType.PUSH_PROMISE));
            try frame_buf.append(0x04); // END_HEADERS flag
            try frame_buf.writer().writeInt(u32, stream_id & 0x7FFFFFFF, .big);
            try frame_buf.appendSlice(payload);

            const encoded = try frame_buf.toOwnedSlice();
            defer self.allocator.free(encoded);

            try self.stream.writeAll(encoded);

            return promised_stream_id;
        }

        /// Send pushed response
        pub fn sendPushedResponse(self: *Connection, stream_id: u32, response: Response) !void {
            try self.sendResponse(stream_id, response);
        }
    };

    pub fn init(allocator: std.mem.Allocator, address: std.net.Address, handler: RequestHandler) HTTP2Server {
        return .{
            .allocator = allocator,
            .address = address,
            .listener = null,
            .settings = .{},
            .handler = handler,
            .running = false,
        };
    }

    pub fn deinit(self: *HTTP2Server) void {
        if (self.listener) |*listener| {
            listener.deinit();
        }
    }

    /// Start the server
    pub fn listen(self: *HTTP2Server) !void {
        self.listener = try self.address.listen(.{
            .reuse_address = true,
        });

        self.running = true;

        std.log.info("HTTP/2 server listening on {}", .{self.address});

        while (self.running) {
            const client_connection = try self.listener.?.accept();
            errdefer client_connection.stream.close();

            // Handle connection in a separate thread (for production, use thread pool)
            const thread = try std.Thread.spawn(.{}, handleConnection, .{
                self.allocator,
                client_connection.stream,
                self.settings,
                self.handler,
            });
            thread.detach();
        }
    }

    fn handleConnection(
        allocator: std.mem.Allocator,
        stream: std.net.Stream,
        settings: Settings,
        handler: RequestHandler,
    ) void {
        var conn = Connection.init(allocator, stream, settings, handler) catch |err| {
            std.log.err("Failed to initialize connection: {}", .{err});
            stream.close();
            return;
        };
        defer conn.deinit();

        conn.handle() catch |err| {
            std.log.err("Connection error: {}", .{err});
        };
    }

    /// Stop the server
    pub fn stop(self: *HTTP2Server) void {
        self.running = false;
    }
};

/// Simple routing helper
pub const Router = struct {
    allocator: std.mem.Allocator,
    routes: std.StringHashMap(RouteHandler),

    pub const RouteHandler = *const fn (req: *HTTP2Server.Request) anyerror!HTTP2Server.Response;

    pub fn init(allocator: std.mem.Allocator) Router {
        return .{
            .allocator = allocator,
            .routes = std.StringHashMap(RouteHandler).init(allocator),
        };
    }

    pub fn deinit(self: *Router) void {
        self.routes.deinit();
    }

    pub fn addRoute(self: *Router, path: []const u8, handler: RouteHandler) !void {
        try self.routes.put(path, handler);
    }

    pub fn handle(self: *Router, req: *HTTP2Server.Request) !HTTP2Server.Response {
        if (self.routes.get(req.path)) |handler| {
            return try handler(req);
        }

        // 404 Not Found
        var response = HTTP2Server.Response.init(self.allocator, 404);
        response.body = "Not Found";
        return response;
    }
};
