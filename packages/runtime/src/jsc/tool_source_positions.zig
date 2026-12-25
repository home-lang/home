//! Stack frames of the modules the loader emits, in terms of the files they
//! were written in. The engine asks for each frame when a stack is read, so
//! mappings are only decoded for modules that an error passed through.
const std = @import("std");
const build_options = @import("build_options");
const extern_fns = @import("extern_fns.zig");
const c = std.c;

const gpa = std.heap.smp_allocator;
const emitted_suffix = "?home-emitted";

const Segment = struct {
    line: u32,
    column: u32,
    source_line: u32,
    source_column: u32,

    fn before(_: void, a: Segment, b: Segment) bool {
        return if (a.line != b.line) a.line < b.line else a.column < b.column;
    }
};

const Module = struct {
    /// The `mappings` of a source map, until a frame needs them.
    encoded: []const u8,
    segments: ?[]const Segment = null,
    /// How many lines the loader puts in front of the emitted source.
    lines_before: u32,

    fn decoded(self: *Module) []const Segment {
        if (self.segments) |segments| return segments;
        const segments = decode(self.encoded) catch &.{};
        self.segments = segments;
        gpa.free(self.encoded);
        self.encoded = &.{};
        return segments;
    }
};

/// Shared by all contexts. Paths stay for good, since frames may name them.
var modules: std.StringHashMapUnmanaged(Module) = .empty;
var modules_lock: c.pthread_mutex_t = .{};

/// Keeps what `path` was emitted from, in place of an earlier version.
pub fn remember(path: []const u8, mappings: []const u8, lines_before: u32) void {
    const encoded = gpa.dupe(u8, mappings) catch return;
    _ = c.pthread_mutex_lock(&modules_lock);
    defer _ = c.pthread_mutex_unlock(&modules_lock);
    const entry = modules.getOrPut(gpa, path) catch return gpa.free(encoded);
    if (entry.found_existing) {
        gpa.free(entry.value_ptr.encoded);
        if (entry.value_ptr.segments) |segments| gpa.free(segments);
    } else {
        entry.key_ptr.* = gpa.dupe(u8, path) catch {
            _ = modules.remove(path);
            return gpa.free(encoded);
        };
    }
    entry.value_ptr.* = .{ .encoded = encoded, .lines_before = lines_before };
}

pub fn install(ctx: *@import("opaques.zig").JSContextRef) void {
    if (comptime build_options.use_zig_js) extern_fns.ZJSContextSetStackFrameMapper(ctx, map, null);
}

fn showsInternalFrames() bool {
    const State = struct {
        var known: ?bool = null;
    };
    if (State.known) |known| return known;
    State.known = c.getenv("HOME_INTERNAL_STACKS") != null;
    return State.known.?;
}

fn map(_: ?*anyopaque, url_ptr: [*]const u8, url_length: usize, position: *extern_fns.ZJSStackFramePosition) callconv(.c) bool {
    const url = url_ptr[0..url_length];
    // The runtime's own scripts have no name, or one that starts with `home:`.
    if (url.len == 0 or std.mem.startsWith(u8, url, "home:")) return showsInternalFrames();
    if (!std.mem.endsWith(u8, url, emitted_suffix) or !std.mem.startsWith(u8, url, "file://")) return true;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const encoded = url["file://".len .. url.len - emitted_suffix.len];
    // A `?` that belongs to the name is escaped.
    const path = decodePath(encoded[0 .. std.mem.indexOfAny(u8, encoded, "?#") orelse encoded.len], &buffer) orelse return true;

    _ = c.pthread_mutex_lock(&modules_lock);
    defer _ = c.pthread_mutex_unlock(&modules_lock);
    const entry = modules.getEntry(path) orelse return true;
    const module = entry.value_ptr;
    // What the loader wraps around the module calls it, and nothing else.
    if (position.line <= module.lines_before) return showsInternalFrames();
    const segment = find(module.decoded(), position.line - module.lines_before - 1, position.column -| 1) orelse return showsInternalFrames();
    position.url = entry.key_ptr.ptr;
    position.url_length = entry.key_ptr.len;
    position.line = segment.source_line + 1;
    position.column = segment.source_column + 1;
    return true;
}

fn decodePath(encoded: []const u8, buffer: []u8) ?[]const u8 {
    if (encoded.len > buffer.len) return null;
    @memcpy(buffer[0..encoded.len], encoded);
    return std.Uri.percentDecodeInPlace(buffer[0..encoded.len]);
}

/// The last segment at or before a position, all counted from zero.
fn find(segments: []const Segment, line: u32, column: u32) ?Segment {
    var low: usize = 0;
    var high = segments.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const segment = segments[middle];
        if (segment.line < line or (segment.line == line and segment.column <= column)) low = middle + 1 else high = middle;
    }
    // A frame can start left of the first segment of its line.
    if (low < segments.len and segments[low].line == line and (low == 0 or segments[low - 1].line != line)) return segments[low];
    return if (low == 0) null else segments[low - 1];
}

fn decode(mappings: []const u8) ![]Segment {
    var list: std.ArrayListUnmanaged(Segment) = .empty;
    errdefer list.deinit(gpa);
    var line: u32 = 0;
    var column: i64 = 0;
    // Source, its line and its column carry over from segment to segment.
    var state = [_]i64{ 0, 0, 0 };
    var at: usize = 0;
    while (at < mappings.len) {
        switch (mappings[at]) {
            ';' => {
                line += 1;
                column = 0;
                at += 1;
                continue;
            },
            ',' => {
                at += 1;
                continue;
            },
            else => {},
        }
        column += try number(mappings, &at);
        var fields: usize = 0;
        while (at < mappings.len and mappings[at] != ',' and mappings[at] != ';') : (fields += 1) {
            const value = try number(mappings, &at);
            if (fields < state.len) state[fields] += value;
        }
        if (fields < state.len) continue;
        try list.append(gpa, .{
            .line = line,
            .column = std.math.cast(u32, column) orelse return error.InvalidMappings,
            .source_line = std.math.cast(u32, state[1]) orelse return error.InvalidMappings,
            .source_column = std.math.cast(u32, state[2]) orelse return error.InvalidMappings,
        });
    }
    std.sort.pdq(Segment, list.items, {}, Segment.before);
    return list.toOwnedSlice(gpa);
}

/// A base64 VLQ, whose lowest bit is the sign.
fn number(text: []const u8, at: *usize) !i64 {
    var result: u64 = 0;
    var shift: u6 = 0;
    while (at.* < text.len) {
        const digit: u64 = switch (text[at.*]) {
            'A'...'Z' => |ch| ch - 'A',
            'a'...'z' => |ch| ch - 'a' + 26,
            '0'...'9' => |ch| ch - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => return error.InvalidMappings,
        };
        at.* += 1;
        result |= (digit & 31) << shift;
        if (digit & 32 == 0) {
            const magnitude: i64 = @intCast(result >> 1);
            return if (result & 1 == 1) -magnitude else magnitude;
        }
        if (shift >= 30) return error.InvalidMappings;
        shift += 5;
    }
    return error.InvalidMappings;
}

test "mappings decode to positions in the source" {
    // Line 1: 0->0:0, 4->0:9. Line 2 is empty. Line 3: 2->1:0.
    const segments = try decode("AAAA,IAAS;;EACT");
    defer gpa.free(segments);
    try std.testing.expectEqualSlices(Segment, &.{
        .{ .line = 0, .column = 0, .source_line = 0, .source_column = 0 },
        .{ .line = 0, .column = 4, .source_line = 0, .source_column = 9 },
        .{ .line = 2, .column = 2, .source_line = 1, .source_column = 0 },
    }, segments);
    try std.testing.expectEqual(@as(u32, 9), find(segments, 0, 30).?.source_column);
    try std.testing.expectEqual(@as(u32, 0), find(segments, 0, 3).?.source_column);
    try std.testing.expectEqual(@as(u32, 1), find(segments, 2, 0).?.source_line);
    try std.testing.expectEqual(@as(u32, 0), find(segments, 1, 5).?.source_line);
    try std.testing.expectError(error.InvalidMappings, decode("A!"));
}

test "frames name the file the author wrote" {
    remember("/tmp/a b.ts", "AAAA;AACA", 3);
    var position: extern_fns.ZJSStackFramePosition = .{ .line = 5, .column = 7 };
    const url = "file:///tmp/a%20b.ts?v=1" ++ emitted_suffix;
    try std.testing.expect(map(null, url, url.len, &position));
    try std.testing.expectEqualStrings("/tmp/a b.ts", position.url.?[0..position.url_length]);
    try std.testing.expectEqual(@as(u32, 2), position.line);
    try std.testing.expectEqual(@as(u32, 1), position.column);
    position = .{ .line = 3, .column = 1 };
    try std.testing.expect(!map(null, url, url.len, &position));
    position = .{ .line = 1, .column = 1 };
    try std.testing.expect(!map(null, "home:x", 6, &position));
    try std.testing.expect(map(null, "/x.js", 5, &position));
    try std.testing.expect(position.url == null);
}
