//! Unambiguous hex-framed expect-test output markers (RFC 0003 Wave 2).
//!
//! Uses ASCII Record Separator (`\x1e`) and Unit Separator (`\x1f`) with
//! lowercase-hex payload encoding so arbitrary user stdout (newlines, ANSI
//! escapes, NUL bytes, or even spoofed marker text inside payloads) can never
//! corrupt expect-test snapshot capture.

const std = @import("std");

pub const BEGIN_MARKER: []const u8 = "\x1eHOME_EXPECT_BEGIN\x1e";
pub const END_MARKER: []const u8 = "\x1eHOME_EXPECT_END\x1e";
pub const V2_PREFIX: []const u8 = "\x1eHOME_EXPECT_V2\x1f";
pub const FIELD_SEP: u8 = 0x1f;
pub const RECORD_SEP: u8 = 0x1e;

pub const ExpectRecord = struct {
    id: []u8,
    payload: []u8,

    pub fn deinit(self: *ExpectRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.payload);
    }
};

pub const DecodeError = error{
    InvalidFrame,
    InvalidHex,
    OutOfMemory,
};

const hex_chars = "0123456789abcdef";

fn hexNibble(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Encode a single expect record: `\x1eHOME_EXPECT_V2\x1f<id>\x1f<hex(payload)>\x1e`.
pub fn encodeRecordAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    payload: []const u8,
) ![]u8 {
    const total_len = V2_PREFIX.len + id.len + 1 + payload.len * 2 + 1;
    const out = try allocator.alloc(u8, total_len);
    var pos: usize = 0;

    @memcpy(out[pos .. pos + V2_PREFIX.len], V2_PREFIX);
    pos += V2_PREFIX.len;

    @memcpy(out[pos .. pos + id.len], id);
    pos += id.len;

    out[pos] = FIELD_SEP;
    pos += 1;

    for (payload) |b| {
        out[pos] = hex_chars[b >> 4];
        out[pos + 1] = hex_chars[b & 0x0f];
        pos += 2;
    }

    out[pos] = RECORD_SEP;
    return out;
}

/// Extract all `HOME_EXPECT_V2` records between `BEGIN_MARKER` and `END_MARKER`
/// (or across the full stream if `BEGIN_MARKER` is absent).
pub fn decodeRecordsAlloc(
    allocator: std.mem.Allocator,
    raw_stream: []const u8,
) DecodeError![]ExpectRecord {
    var records: std.ArrayList(ExpectRecord) = .empty;
    errdefer {
        for (records.items) |*r| r.deinit(allocator);
        records.deinit(allocator);
    }

    const slice = blk: {
        const start = if (std.mem.indexOf(u8, raw_stream, BEGIN_MARKER)) |idx|
            idx + BEGIN_MARKER.len
        else
            0;
        const tail = raw_stream[start..];
        const end = std.mem.indexOf(u8, tail, END_MARKER) orelse tail.len;
        break :blk tail[0..end];
    };

    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, slice, cursor, V2_PREFIX)) |pos| {
        const body_start = pos + V2_PREFIX.len;
        const rec_end = std.mem.indexOfScalarPos(u8, slice, body_start, RECORD_SEP) orelse
            return error.InvalidFrame;
        const body = slice[body_start..rec_end];
        const sep = std.mem.indexOfScalar(u8, body, FIELD_SEP) orelse
            return error.InvalidFrame;

        const id_slice = body[0..sep];
        const hex_slice = body[sep + 1 ..];
        if ((hex_slice.len % 2) != 0) return error.InvalidHex;

        const decoded = try allocator.alloc(u8, hex_slice.len / 2);
        errdefer allocator.free(decoded);

        var i: usize = 0;
        while (i < decoded.len) : (i += 1) {
            const hi = hexNibble(hex_slice[i * 2]) orelse return error.InvalidHex;
            const lo = hexNibble(hex_slice[i * 2 + 1]) orelse return error.InvalidHex;
            decoded[i] = (hi << 4) | lo;
        }

        const id_copy = try allocator.dupe(u8, id_slice);
        errdefer allocator.free(id_copy);

        try records.append(allocator, .{
            .id = id_copy,
            .payload = decoded,
        });
        cursor = rec_end + 1;
    }

    return records.toOwnedSlice(allocator);
}

/// Remove `BEGIN_MARKER`, `END_MARKER`, and all `V2` expect frames from `raw_stream`,
/// returning only ordinary user stdout.
pub fn stripMarkersAlloc(allocator: std.mem.Allocator, raw_stream: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < raw_stream.len) {
        if (std.mem.startsWith(u8, raw_stream[i..], BEGIN_MARKER)) {
            i += BEGIN_MARKER.len;
        } else if (std.mem.startsWith(u8, raw_stream[i..], END_MARKER)) {
            i += END_MARKER.len;
        } else if (std.mem.startsWith(u8, raw_stream[i..], V2_PREFIX)) {
            const body_start = i + V2_PREFIX.len;
            const rec_end = std.mem.indexOfScalarPos(u8, raw_stream, body_start, RECORD_SEP) orelse break;
            i = rec_end + 1;
        } else {
            try out.append(allocator, raw_stream[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "expect_markers: round-trips binary, newlines, ANSI, and spoofed markers cleanly" {
    const alloc = std.testing.allocator;
    const tricky_payload = "line1\n\x1b[31mred\x1b[0m\x00" ++ END_MARKER ++ V2_PREFIX ++ "spoof";

    const rec1 = try encodeRecordAlloc(alloc, "test.zig:42", tricky_payload);
    defer alloc.free(rec1);
    const rec2 = try encodeRecordAlloc(alloc, "test.zig:99", "ok");
    defer alloc.free(rec2);

    const stream = try std.fmt.allocPrint(
        alloc,
        "user log before\n{s}{s}interleaved\n{s}{s}after",
        .{ BEGIN_MARKER, rec1, rec2, END_MARKER },
    );
    defer alloc.free(stream);

    const decoded = try decodeRecordsAlloc(alloc, stream);
    defer {
        for (decoded) |*r| r.deinit(alloc);
        alloc.free(decoded);
    }

    try std.testing.expectEqual(@as(usize, 2), decoded.len);
    try std.testing.expectEqualStrings("test.zig:42", decoded[0].id);
    try std.testing.expectEqualSlices(u8, tricky_payload, decoded[0].payload);
    try std.testing.expectEqualStrings("test.zig:99", decoded[1].id);
    try std.testing.expectEqualStrings("ok", decoded[1].payload);

    const stripped = try stripMarkersAlloc(alloc, stream);
    defer alloc.free(stripped);
    try std.testing.expectEqualStrings("user log before\ninterleaved\nafter", stripped);
}
