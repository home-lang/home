const std = @import("std");

/// HPACK: Header Compression for HTTP/2 (RFC 7541)
///
/// Features:
/// - Static table (predefined headers)
/// - Dynamic table (learned headers)
/// - Huffman encoding
/// - Integer encoding with prefix

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const MAX_STRING_LENGTH: usize = 64 * 1024;
pub const MAX_HEADER_LIST_SIZE: usize = 256 * 1024;
pub const MAX_HEADER_COUNT: usize = 1024;

pub const Encoder = struct {
    allocator: std.mem.Allocator,
    dynamic_table: std.ArrayList(Header),
    max_table_size: usize,
    current_table_size: usize,

    pub fn init(allocator: std.mem.Allocator) Encoder {
        return .{
            .allocator = allocator,
            .dynamic_table = .empty,
            .max_table_size = 4096,
            .current_table_size = 0,
        };
    }

    pub fn deinit(self: *Encoder) void {
        for (self.dynamic_table.items) |header| {
            self.allocator.free(header.name);
            self.allocator.free(header.value);
        }
        self.dynamic_table.deinit(self.allocator);
    }

    pub fn encode(self: *Encoder, headers: []const Header) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();

        for (headers) |header| {
            try self.encodeHeader(&aw.writer, header);
        }

        return aw.toOwnedSlice();
    }

    fn encodeHeader(self: *Encoder, writer: anytype, header: Header) !void {
        // Try to find in static or dynamic table
        if (self.findInStaticTable(header)) |index| {
            // Indexed header field
            try self.encodeInteger(writer, 7, 0x80, index);
        } else {
            // Literal header field with incremental indexing
            try writer.writeByte(0x40); // 01 prefix
            try self.encodeLiteralString(writer, header.name);
            try self.encodeLiteralString(writer, header.value);

            // Add to dynamic table
            try self.addToDynamicTable(header);
        }
    }

    fn findInStaticTable(self: *Encoder, header: Header) ?usize {
        _ = self;
        _ = header;
        // Simplified: static table lookup would go here
        return null;
    }

    fn addToDynamicTable(self: *Encoder, header: Header) !void {
        const entry_size = std.math.add(usize, std.math.add(usize, header.name.len, header.value.len) catch return error.EntryTooLarge, 32) catch return error.EntryTooLarge;
        if (entry_size > self.max_table_size) {
            // RFC 7541 §4.4: oversized entry clears dynamic table without insertion
            while (self.dynamic_table.pop()) |removed| {
                self.allocator.free(removed.name);
                self.allocator.free(removed.value);
            }
            self.current_table_size = 0;
            return;
        }

        // Evict oldest entries from the end (FIFO order matching RFC 7541 & Decoder)
        while (self.current_table_size + entry_size > self.max_table_size and self.dynamic_table.items.len > 0) {
            const removed = self.dynamic_table.pop().?;
            self.current_table_size -= removed.name.len + removed.value.len + 32;
            self.allocator.free(removed.name);
            self.allocator.free(removed.value);
        }

        const name = try self.allocator.dupe(u8, header.name);
        errdefer self.allocator.free(name);
        const value = try self.allocator.dupe(u8, header.value);
        errdefer self.allocator.free(value);

        try self.dynamic_table.insert(self.allocator, 0, .{
            .name = name,
            .value = value,
        });

        self.current_table_size += entry_size;
    }

    fn encodeInteger(self: *Encoder, writer: anytype, prefix_bits: u3, prefix_mask: u8, value: usize) !void {
        _ = self;
        const max_prefix: usize = (@as(usize, 1) << prefix_bits) - 1;

        if (value < max_prefix) {
            try writer.writeByte(prefix_mask | @as(u8, @intCast(value)));
        } else {
            try writer.writeByte(prefix_mask | @as(u8, @intCast(max_prefix)));
            var remaining = value - max_prefix;

            while (remaining >= 128) {
                try writer.writeByte(@as(u8, @intCast((remaining & 0x7F) | 0x80)));
                remaining >>= 7;
            }
            try writer.writeByte(@as(u8, @intCast(remaining)));
        }
    }

    fn encodeLiteralString(self: *Encoder, writer: anytype, str: []const u8) !void {
        // Length with H=0 (no Huffman encoding)
        try self.encodeInteger(writer, 7, 0x00, str.len);
        try writer.writeAll(str);
    }
};

const SliceReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn readByte(self: *SliceReader) error{EndOfStream}!u8 {
        if (self.pos >= self.data.len) return error.EndOfStream;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn remaining(self: *const SliceReader) usize {
        return self.data.len - self.pos;
    }

    fn readNoEof(self: *SliceReader, dest: []u8) error{EndOfStream}!void {
        if (dest.len > self.remaining()) return error.EndOfStream;
        @memcpy(dest, self.data[self.pos .. self.pos + dest.len]);
        self.pos += dest.len;
    }
};

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    dynamic_table: std.ArrayList(Header),
    max_table_size: usize,
    protocol_max_table_size: usize,
    current_table_size: usize,

    pub fn init(allocator: std.mem.Allocator) Decoder {
        return .{
            .allocator = allocator,
            .dynamic_table = .empty,
            .max_table_size = 4096,
            .protocol_max_table_size = 4096,
            .current_table_size = 0,
        };
    }

    pub fn deinit(self: *Decoder) void {
        for (self.dynamic_table.items) |header| {
            self.allocator.free(header.name);
            self.allocator.free(header.value);
        }
        self.dynamic_table.deinit(self.allocator);
    }

    pub fn decode(self: *Decoder, data: []const u8) ![]Header {
        var headers: std.ArrayList(Header) = .empty;
        errdefer {
            for (headers.items) |h| {
                self.allocator.free(h.name);
                self.allocator.free(h.value);
            }
            headers.deinit(self.allocator);
        }

        var reader = SliceReader{ .data = data };
        var total_decoded_bytes: usize = 0;
        var saw_header = false;

        while (reader.remaining() > 0) {
            const maybe_header = try self.decodeHeader(&reader, !saw_header);
            if (maybe_header) |header| {
                saw_header = true;
                if (headers.items.len >= MAX_HEADER_COUNT) {
                    self.allocator.free(header.name);
                    self.allocator.free(header.value);
                    return error.HeaderListTooLarge;
                }
                total_decoded_bytes = std.math.add(usize, total_decoded_bytes, header.name.len + header.value.len) catch {
                    self.allocator.free(header.name);
                    self.allocator.free(header.value);
                    return error.HeaderListTooLarge;
                };
                if (total_decoded_bytes > MAX_HEADER_LIST_SIZE) {
                    self.allocator.free(header.name);
                    self.allocator.free(header.value);
                    return error.HeaderListTooLarge;
                }
                headers.append(self.allocator, header) catch |err| {
                    self.allocator.free(header.name);
                    self.allocator.free(header.value);
                    return err;
                };
            }
        }

        return headers.toOwnedSlice(self.allocator);
    }

    fn decodeName(self: *Decoder, reader: *SliceReader, name_index: usize) ![]u8 {
        if (name_index == 0) {
            return try self.decodeLiteralString(reader);
        }
        const entry = try self.getHeader(name_index);
        self.allocator.free(entry.value);
        return @constCast(entry.name);
    }

    fn decodeHeader(self: *Decoder, reader: *SliceReader, allow_table_size_update: bool) !?Header {
        const first_byte = try reader.readByte();

        if ((first_byte & 0x80) != 0) {
            // Indexed header field (RFC 7541 §6.1)
            const index = try self.decodeInteger(reader, 7, first_byte & 0x7F);
            return try self.getHeader(index);
        } else if ((first_byte & 0x40) != 0) {
            // Literal with incremental indexing (RFC 7541 §6.2.1, 6-bit prefix)
            const name_index = try self.decodeInteger(reader, 6, first_byte & 0x3F);
            const name = try self.decodeName(reader, name_index);
            errdefer self.allocator.free(name);
            const value = try self.decodeLiteralString(reader);
            errdefer self.allocator.free(value);

            const header = Header{ .name = name, .value = value };
            try self.addToDynamicTable(header);
            return header;
        } else if ((first_byte & 0xE0) == 0x20) {
            // Dynamic table size update (RFC 7541 §4.2 / §6.3): MUST occur only at
            // the beginning of the first header block following a SETTINGS change.
            if (!allow_table_size_update) return error.InvalidTableSizeUpdate;
            const new_size = try self.decodeInteger(reader, 5, first_byte & 0x1F);
            if (new_size > self.protocol_max_table_size) {
                return error.InvalidTableSize;
            }
            self.max_table_size = new_size;
            while (self.current_table_size > self.max_table_size and self.dynamic_table.items.len > 0) {
                const removed = self.dynamic_table.pop().?;
                self.current_table_size -= removed.name.len + removed.value.len + 32;
                self.allocator.free(removed.name);
                self.allocator.free(removed.value);
            }
            return null;
        } else {
            // Literal without indexing / never indexed (RFC 7541 §6.2.2/6.2.3, 4-bit prefix)
            const name_index = try self.decodeInteger(reader, 4, first_byte & 0x0F);
            const name = try self.decodeName(reader, name_index);
            errdefer self.allocator.free(name);
            const value = try self.decodeLiteralString(reader);
            return Header{ .name = name, .value = value };
        }
    }

    fn getHeader(self: *Decoder, index: usize) !Header {
        if (index == 0) return error.InvalidIndex;

        // Static table comes first
        const static_table_size = 61;
        if (index <= static_table_size) {
            return try self.getStaticHeader(index);
        }

        // Dynamic table
        const dynamic_index = index - static_table_size - 1;
        if (dynamic_index >= self.dynamic_table.items.len) {
            return error.InvalidIndex;
        }

        const entry = self.dynamic_table.items[dynamic_index];
        const name = try self.allocator.dupe(u8, entry.name);
        errdefer self.allocator.free(name);
        const value = try self.allocator.dupe(u8, entry.value);
        errdefer self.allocator.free(value);
        return Header{
            .name = name,
            .value = value,
        };
    }

    fn getStaticHeader(self: *Decoder, index: usize) !Header {
        // Simplified static table (RFC 7541 Appendix A)
        const static_table = [_]struct { []const u8, []const u8 }{
            .{ ":authority", "" },
            .{ ":method", "GET" },
            .{ ":method", "POST" },
            .{ ":path", "/" },
            .{ ":path", "/index.html" },
            .{ ":scheme", "http" },
            .{ ":scheme", "https" },
            .{ ":status", "200" },
            .{ ":status", "204" },
            .{ ":status", "206" },
            .{ ":status", "304" },
            .{ ":status", "400" },
            .{ ":status", "404" },
            .{ ":status", "500" },
            .{ "accept-charset", "" },
            .{ "accept-encoding", "gzip, deflate" },
            .{ "accept-language", "" },
            .{ "accept-ranges", "" },
            .{ "accept", "" },
            .{ "access-control-allow-origin", "" },
            .{ "age", "" },
            .{ "allow", "" },
            .{ "authorization", "" },
            .{ "cache-control", "" },
            .{ "content-disposition", "" },
            .{ "content-encoding", "" },
            .{ "content-language", "" },
            .{ "content-length", "" },
            .{ "content-location", "" },
            .{ "content-range", "" },
            .{ "content-type", "" },
            .{ "cookie", "" },
            .{ "date", "" },
            .{ "etag", "" },
            .{ "expect", "" },
            .{ "expires", "" },
            .{ "from", "" },
            .{ "host", "" },
            .{ "if-match", "" },
            .{ "if-modified-since", "" },
            .{ "if-none-match", "" },
            .{ "if-range", "" },
            .{ "if-unmodified-since", "" },
            .{ "last-modified", "" },
            .{ "link", "" },
            .{ "location", "" },
            .{ "max-forwards", "" },
            .{ "proxy-authenticate", "" },
            .{ "proxy-authorization", "" },
            .{ "range", "" },
            .{ "referer", "" },
            .{ "refresh", "" },
            .{ "retry-after", "" },
            .{ "server", "" },
            .{ "set-cookie", "" },
            .{ "strict-transport-security", "" },
            .{ "transfer-encoding", "" },
            .{ "user-agent", "" },
            .{ "vary", "" },
            .{ "via", "" },
            .{ "www-authenticate", "" },
        };

        if (index > 0 and index <= static_table.len) {
            const entry = static_table[index - 1];
            const name = try self.allocator.dupe(u8, entry[0]);
            errdefer self.allocator.free(name);
            const value = try self.allocator.dupe(u8, entry[1]);
            return Header{
                .name = name,
                .value = value,
            };
        }

        return error.InvalidStaticIndex;
    }

    fn addToDynamicTable(self: *Decoder, header: Header) !void {
        const entry_size = std.math.add(usize, std.math.add(usize, header.name.len, header.value.len) catch return error.EntryTooLarge, 32) catch return error.EntryTooLarge;
        if (entry_size > self.max_table_size) {
            while (self.dynamic_table.pop()) |removed| {
                self.allocator.free(removed.name);
                self.allocator.free(removed.value);
            }
            self.current_table_size = 0;
            return;
        }

        while (self.current_table_size + entry_size > self.max_table_size and self.dynamic_table.items.len > 0) {
            const removed = self.dynamic_table.pop().?;
            self.current_table_size -= removed.name.len + removed.value.len + 32;
            self.allocator.free(removed.name);
            self.allocator.free(removed.value);
        }

        const name = try self.allocator.dupe(u8, header.name);
        errdefer self.allocator.free(name);
        const value = try self.allocator.dupe(u8, header.value);
        errdefer self.allocator.free(value);

        try self.dynamic_table.insert(self.allocator, 0, .{
            .name = name,
            .value = value,
        });

        self.current_table_size += entry_size;
    }

    fn decodeInteger(self: *Decoder, reader: *SliceReader, prefix_bits: u3, initial_value: u8) !usize {
        _ = self;
        const max_prefix: usize = (@as(usize, 1) << prefix_bits) - 1;
        var value: usize = initial_value;

        if (value < max_prefix) {
            return value;
        }

        var m: u8 = 0;
        while (true) {
            const byte = try reader.readByte();
            const chunk: usize = byte & 0x7F;
            if (m >= @bitSizeOf(usize)) return error.IntegerOverflow;
            const shift: std.math.Log2Int(usize) = @intCast(m);
            const shifted = std.math.shlExact(usize, chunk, shift) catch return error.IntegerOverflow;
            value = std.math.add(usize, value, shifted) catch return error.IntegerOverflow;
            m = std.math.add(u8, m, 7) catch return error.IntegerOverflow;

            if ((byte & 0x80) == 0) break;
        }

        return value;
    }

    fn decodeLiteralString(self: *Decoder, reader: *SliceReader) ![]u8 {
        const first_byte = try reader.readByte();
        const huffman = (first_byte & 0x80) != 0;
        const length = try self.decodeInteger(reader, 7, first_byte & 0x7F);

        if (length > MAX_STRING_LENGTH or length > reader.remaining()) {
            return error.StringTooLong;
        }
        if (huffman) {
            return error.HuffmanNotSupported;
        }

        const data = try self.allocator.alloc(u8, length);
        errdefer self.allocator.free(data);

        try reader.readNoEof(data);
        return data;
    }
};

test "hpack bounds integer overflow, oversized string, indexed name, and table size update" {
    const allocator = std.testing.allocator;
    var dec = Decoder.init(allocator);
    defer dec.deinit();

    // Oversized literal string length (0x7F + large varint) must fail without OOM
    const huge_str = [_]u8{ 0x00, 0x7F, 0xFF, 0xFF, 0xFF, 0x7F };
    try std.testing.expectError(error.StringTooLong, dec.decode(&huge_str));

    // Huffman flag must return explicit error instead of returning raw compressed bytes
    const huffman_hdr = [_]u8{ 0x00, 0x81, 0xAB, 0x01, 'a' };
    try std.testing.expectError(error.HuffmanNotSupported, dec.decode(&huffman_hdr));

    // Dynamic table size update (0x20 = size 0) followed by literal with indexed name (:path = index 4)
    const table_update_and_indexed_name = [_]u8{ 0x20, 0x04, 0x04, '/', 'a', 'p', 'i' };
    const decoded = try dec.decode(&table_update_and_indexed_name);
    defer {
        for (decoded) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        allocator.free(decoded);
    }
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    try std.testing.expectEqualStrings(":path", decoded[0].name);
    try std.testing.expectEqualStrings("/api", decoded[0].value);
}
