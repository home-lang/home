//! Source-map mappings, decoded into one table that JavaScript can search.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

/// The table is the number of generated lines, then where each line's segments
/// start (and where the last ends), then the segments: generated column, source
/// line and source column. Segments that name no source are left out.
fn decode(allocator: std.mem.Allocator, mappings: []const u8) ![]i32 {
    const lines = std.mem.count(u8, mappings, ";") + 1;
    const most = std.mem.count(u8, mappings, ",") + lines;
    const table = try allocator.alloc(i32, 2 + lines + most * 3);
    errdefer allocator.free(table);
    table[0] = @intCast(lines);
    table[1] = 0;

    const first = 2 + lines;
    var segments: usize = 0;
    var source_line: i32 = 0;
    var source_column: i32 = 0;
    var generated = std.mem.splitScalar(u8, mappings, ';');
    var line: usize = 0;
    while (generated.next()) |text| : (line += 1) {
        var column: i32 = 0;
        var pieces = std.mem.splitScalar(u8, text, ',');
        while (pieces.next()) |piece| {
            var rest = piece;
            column +%= readVlq(&rest);
            if (rest.len == 0) continue;
            _ = readVlq(&rest);
            source_line +%= readVlq(&rest);
            source_column +%= readVlq(&rest);
            table[first + segments * 3 ..][0..3].* = .{ column, source_line, source_column };
            segments += 1;
        }
        table[2 + line] = @intCast(segments);
    }
    return allocator.realloc(table, first + segments * 3);
}

/// Takes one number off the front of `text`. Anything else reads as zero.
fn readVlq(text: *[]const u8) i32 {
    var value: u32 = 0;
    var shift: u32 = 0;
    while (text.len > 0) {
        const digit: u32 = switch (text.*[0]) {
            'A'...'Z' => |c| c - 'A',
            'a'...'z' => |c| c - 'a' + 26,
            '0'...'9' => |c| c - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => {
                text.* = text.*[1..];
                return 0;
            },
        };
        text.* = text.*[1..];
        if (shift < 32) value |= (digit & 31) << @intCast(shift);
        shift += 5;
        if (digit & 32 == 0) break;
    }
    const size: i32 = @intCast(value >> 1);
    return if (value & 1 == 1) -size else size;
}

fn decodeNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(c);
    const string = api.JSValueToStringCopy(c, args[0].?, exception) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(string);
    const allocator = std.heap.smp_allocator;
    // Mappings are ASCII, so each character is one byte.
    const text = allocator.alloc(u8, api.JSStringGetLength(string) + 1) catch return api.JSValueMakeNull(c);
    defer allocator.free(text);
    const written = api.JSStringGetUTF8CString(string, text.ptr, text.len);
    const table = decode(allocator, text[0..written -| 1]) catch return api.JSValueMakeNull(c);
    defer allocator.free(table);
    const array = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeInt32Array, table.len, exception) orelse return api.JSValueMakeNull(c);
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, array, exception) orelse return api.JSValueMakeNull(c);
    @memcpy(@as([*]u8, @ptrCast(raw))[0 .. table.len * @sizeOf(i32)], std.mem.sliceAsBytes(table));
    return @ptrCast(array);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_source_map_decode", decodeNative);
}

test "decodes lines, names and segments without a source" {
    const table = try decode(std.testing.allocator, "AAAA,CAAC,E;;AACAA,gBADF");
    defer std.testing.allocator.free(table);
    try std.testing.expectEqualSlices(i32, &.{ 3, 0, 2, 2, 4, 0, 0, 0, 1, 0, 1, 0, 1, 1, 16, 0, -1 }, table);
}

test "decodes an empty map" {
    const table = try decode(std.testing.allocator, "");
    defer std.testing.allocator.free(table);
    try std.testing.expectEqualSlices(i32, &.{ 1, 0, 0 }, table);
}
