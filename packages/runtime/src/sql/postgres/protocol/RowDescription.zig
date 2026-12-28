// Copied from bun/src/sql/postgres/protocol/RowDescription.zig at
// upstream SHA fd0b6f1a271fca0b8124b69f230b100f4d636af6. MIT — see
// ../../../cli/LICENSE.bun.md.
//
// Postgres RowDescription ('T') backend packet — top-level wrapper
// around a heap-allocated slice of `FieldDescription`. Imports
// rewritten: `@import("bun")` → `@import("home")` (only used for
// `default_allocator`). Decoder body delegates each field record to
// `FieldDescription.decodeInternal`, which trips the wave-16 NewReader
// stub method surface if exercised today.

const RowDescription = @This();

fields: []FieldDescription = &[_]FieldDescription{},
pub fn deinit(this: *@This()) void {
    for (this.fields) |*field| {
        field.deinit();
    }

    home_rt.default_allocator.free(this.fields);
}

pub fn decodeInternal(this: *@This(), comptime Container: type, reader: NewReader(Container)) !void {
    const raw_length = try reader.length();
    if (raw_length < 6) {
        return error.InvalidMessageLength;
    }
    const remaining_bytes: usize = @intCast(raw_length - 4);
    const start_remaining = reader.peek().len;

    const raw_field_count = try reader.short();
    if (raw_field_count < 0) {
        return error.InvalidMessage;
    }
    const field_count: usize = @intCast(raw_field_count);
    // Each FieldDescription requires at least 19 bytes on the wire (1-byte NUL name + 18 bytes fixed fields).
    if ((remaining_bytes - 2) / 19 < field_count) {
        return error.InvalidMessageLength;
    }

    var fields = try home_rt.default_allocator.alloc(
        FieldDescription,
        field_count,
    );
    var remaining = fields;
    errdefer {
        for (fields[0 .. field_count - remaining.len]) |*field| {
            field.deinit();
        }

        home_rt.default_allocator.free(fields);
    }
    while (remaining.len > 0) {
        try remaining[0].decodeInternal(Container, reader);
        remaining = remaining[1..];
    }

    const end_remaining = reader.peek().len;
    if (start_remaining >= end_remaining and start_remaining - end_remaining != remaining_bytes) {
        return error.InvalidMessageLength;
    }

    this.* = .{
        .fields = fields,
    };
}

pub const decode = DecoderWrap(RowDescription, decodeInternal).decode;

test "RowDescription defaults to an empty fields slice" {
    const std_local = @import("std");
    const rd: RowDescription = .{};
    try std_local.testing.expectEqual(@as(usize, 0), rd.fields.len);
}

test "RowDescription deinit of an empty slice is a no-op" {
    var rd: RowDescription = .{};
    rd.deinit();
}

const FieldDescription = @import("./FieldDescription.zig");
const home_rt = @import("home");
const DecoderWrap = @import("./DecoderWrap.zig").DecoderWrap;
const NewReader = @import("./NewReader.zig").NewReader;
