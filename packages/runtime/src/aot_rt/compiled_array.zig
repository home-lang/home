//! Reading compiled arrays. Their elements are raw 64-bit slots, and only the compiler knows what a
//! slot holds, so it passes an `ElementKind` along when the runtime has to print or join them.

const std = @import("std");
const cs = @import("compiled_shape.zig");
const nb = @import("nanbox.zig");
const abi = @import("abi.zig");

const Allocator = std.mem.Allocator;
const PackedArray = abi.PackedArray;
const SimpleStr = abi.SimpleStr;
const Text = std.ArrayListUnmanaged(u8);

/// The typed arrays of JavaScript. Integers are held as i64 and floats as f64, whatever the class.
pub const TypedKind = enum(u4) {
    none,
    int8,
    uint8,
    uint8_clamped,
    int16,
    uint16,
    int32,
    uint32,
    float32,
    float64,

    pub fn fromName(name: []const u8) ?TypedKind {
        for (std.enums.values(TypedKind)) |kind| {
            if (kind != .none and std.mem.eql(u8, name, kind.className())) return kind;
        }
        return null;
    }

    pub fn className(self: TypedKind) []const u8 {
        return switch (self) {
            .none => "Array",
            .int8 => "Int8Array",
            .uint8 => "Uint8Array",
            .uint8_clamped => "Uint8ClampedArray",
            .int16 => "Int16Array",
            .uint16 => "Uint16Array",
            .int32 => "Int32Array",
            .uint32 => "Uint32Array",
            .float32 => "Float32Array",
            .float64 => "Float64Array",
        };
    }

    pub fn isFloat(self: TypedKind) bool {
        return self == .float32 or self == .float64;
    }

    /// The slot that holds `v` once it is stored in an array of this kind.
    pub fn slot(self: TypedKind, v: f64) u64 {
        switch (self) {
            .none, .float64 => return @bitCast(v),
            .float32 => return @bitCast(@as(f64, @as(f32, @floatCast(v)))),
            .uint8_clamped => {
                if (!(v > 0)) return 0;
                if (v >= 255) return 255;
                const low = @floor(v);
                // Halves go to the even neighbor.
                const up = v - low > 0.5 or (v - low == 0.5 and @mod(low, 2) == 1);
                return @as(u64, @intFromFloat(low)) + @intFromBool(up);
            },
            else => {},
        }
        if (!std.math.isFinite(v)) return 0;
        const n: i64 = @intFromFloat(@rem(@trunc(v), 4294967296.0));
        return switch (self) {
            .int8 => @bitCast(@as(i64, @as(i8, @truncate(n)))),
            .int16 => @bitCast(@as(i64, @as(i16, @truncate(n)))),
            .int32 => @bitCast(@as(i64, @as(i32, @truncate(n)))),
            .uint8 => @as(u8, @truncate(@as(u64, @bitCast(n)))),
            .uint16 => @as(u16, @truncate(@as(u64, @bitCast(n)))),
            .uint32 => @as(u32, @truncate(@as(u64, @bitCast(n)))),
            else => unreachable,
        };
    }
};

/// What the elements of an array are.
pub const ElementKind = packed struct(u16) {
    /// The elements themselves, or those of the innermost arrays.
    leaf: Leaf = .int,
    /// How many arrays are between this one and `leaf`.
    depth: u4 = 0,
    /// The class of the innermost arrays.
    typed: TypedKind = .none,
    /// The innermost arrays are the `[key, value]` pairs of `Object.entries`: a string, then `leaf`.
    pair: bool = false,
    reserved: u3 = 0,

    pub const Leaf = enum(u4) { int, float, string, boolean, boxed, object };

    pub fn code(self: ElementKind) i64 {
        return @as(u16, @bitCast(self));
    }

    pub fn fromCode(value: i64) ElementKind {
        return @bitCast(@as(u16, @intCast(value)));
    }

    /// Whether the elements are plain numbers or strings.
    pub fn isFlat(self: ElementKind) bool {
        return self.depth == 0 and self.typed == .none and !self.pair and @backingInt(self.leaf) <= @backingInt(Leaf.string);
    }

    fn inner(self: ElementKind) ElementKind {
        var kind = self;
        kind.depth -= 1;
        return kind;
    }

    /// What the element `raw` at `index` is. `null` and `undefined` are boxed, also among pointers.
    fn leafAt(self: ElementKind, index: usize, raw: u64) Leaf {
        const leaf = if (self.pair and index == 0) .string else self.leaf;
        return if ((leaf == .string or leaf == .object) and raw >> 48 != 0) .boxed else leaf;
    }
};

fn slots(arr: *const PackedArray) []const u64 {
    const data = arr.data orelse return &.{};
    return data[0..@intCast(arr.len)];
}

/// The slot `raw` as a pointer; `null` for a boxed `null` or `undefined`.
pub fn pointer(comptime T: type, raw: u64) ?*const T {
    return if (raw == 0 or raw >> 48 != 0) null else @ptrFromInt(@as(usize, @intCast(raw)));
}

fn appendInt(allocator: Allocator, out: *Text, raw: u64) !void {
    var buf: [32]u8 = undefined;
    try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{@as(i64, @bitCast(raw))}) catch unreachable);
}

fn appendFloat(allocator: Allocator, out: *Text, v: f64) !void {
    var buf: [64]u8 = undefined;
    try out.appendSlice(allocator, cs.formatJsF64Into(&buf, v, false) orelse "0");
}

fn boxedText(allocator: Allocator, v: nb.Value) Allocator.Error![]u8 {
    return abi.formatValueAlloc(allocator, v) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => allocator.dupe(u8, "[Circular]"),
    };
}

// ---- join ----

/// `Array.prototype.join`.
pub fn join(allocator: Allocator, out: *Text, arr: *const PackedArray, kind: ElementKind, separator: []const u8) Allocator.Error!void {
    for (slots(arr), 0..) |raw, i| {
        if (i > 0) try out.appendSlice(allocator, separator);
        if (kind.depth > 0) {
            if (pointer(PackedArray, raw)) |nested| try join(allocator, out, nested, kind.inner(), ",");
            continue;
        }
        switch (kind.leafAt(i, raw)) {
            .int => try appendInt(allocator, out, raw),
            .float => try appendFloat(allocator, out, @bitCast(raw)),
            .string => if (pointer(SimpleStr, raw)) |s| try out.appendSlice(allocator, s.slice()),
            .boolean => try out.appendSlice(allocator, if (raw != 0) "true" else "false"),
            .object => if (raw != 0) try out.appendSlice(allocator, "[object Object]"),
            .boxed => {
                const v = nb.Value.fromBits(raw);
                if (v.tag() == .undefined or v.tag() == .null) continue;
                const text = try boxedText(allocator, v);
                defer allocator.free(text);
                try out.appendSlice(allocator, text);
            },
        }
    }
}

// ---- JSON.stringify ----

pub fn json(allocator: Allocator, out: *Text, arr: *const PackedArray, kind: ElementKind, depth: usize) Allocator.Error!void {
    if (depth >= 32) return out.appendSlice(allocator, "null");
    // A typed array is written as an object with its indexes as keys.
    const is_typed = kind.depth == 0 and kind.typed != .none;
    try out.append(allocator, if (is_typed) '{' else '[');
    for (slots(arr), 0..) |raw, i| {
        if (i > 0) try out.append(allocator, ',');
        if (is_typed) {
            try out.append(allocator, '"');
            try appendInt(allocator, out, i);
            try out.appendSlice(allocator, "\":");
        }
        if (kind.depth > 0) {
            if (pointer(PackedArray, raw)) |nested| {
                try json(allocator, out, nested, kind.inner(), depth + 1);
            } else try out.appendSlice(allocator, "null");
            continue;
        }
        switch (kind.leafAt(i, raw)) {
            .int => try appendInt(allocator, out, raw),
            .float => {
                const v: f64 = @bitCast(raw);
                if (std.math.isFinite(v)) try appendFloat(allocator, out, v) else try out.appendSlice(allocator, "null");
            },
            .string => abi.appendJsonEscaped(out, if (pointer(SimpleStr, raw)) |s| s.slice() else ""),
            .boolean => try out.appendSlice(allocator, if (raw != 0) "true" else "false"),
            .boxed => abi.appendJsonBoxed(out, raw, depth + 1),
            .object => if (pointer(cs.AotObjectHeader, raw)) |obj| {
                abi.appendJsonAotObj(out, obj, depth + 1);
            } else try out.appendSlice(allocator, "null"),
        }
    }
    try out.append(allocator, if (is_typed) '}' else ']');
}

// ---- console.log ----

/// Append what Node.js prints for the array. The layout follows `util.inspect` with its default
/// options, in `lib/internal/util/inspect.js`.
pub fn inspect(allocator: Allocator, out: *Text, arr: *const PackedArray, kind: ElementKind) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var printer: Printer = .{ .arena = arena.allocator() };
    try out.appendSlice(allocator, try printer.array(arr, kind, 0));
}

const Printer = struct {
    arena: Allocator,
    /// One more than the level of the array that was laid out last.
    current_depth: usize = 0,

    const break_length = 80;
    const compact = 3;
    const max_level = 2;
    const max_elements = 100;
    /// Longer arrays are laid out in columns.
    const group_from = 7;

    fn array(self: *Printer, arr: *const PackedArray, kind: ElementKind, level: usize) Allocator.Error![]const u8 {
        const all = slots(arr);
        const typed = if (kind.depth == 0) kind.typed else .none;
        const open = if (typed == .none) "[" else try std.fmt.allocPrint(self.arena, "{s}({d}) [", .{ typed.className(), all.len });
        if (all.len == 0) return std.mem.concat(self.arena, u8, &.{ open, "]" });
        if (level > max_level) return std.fmt.allocPrint(self.arena, "[{s}]", .{typed.className()});

        self.current_depth = level + 1;
        const shown = @min(all.len, max_elements);
        var entries: std.ArrayListUnmanaged([]const u8) = .empty;
        for (all[0..shown], 0..) |raw, i| try entries.append(self.arena, try self.element(raw, kind, i, level + 1));
        if (all.len > shown) {
            const more = all.len - shown;
            try entries.append(self.arena, try std.fmt.allocPrint(self.arena, "... {d} more item{s}", .{ more, if (more > 1) "s" else "" }));
        }

        const indentation = 2 * level;
        const lines = if (entries.items.len >= group_from)
            try self.columns(entries.items, shown, indentation, kind.depth == 0 and allNumbers(all, kind))
        else
            entries.items;
        if (self.current_depth - (level + 1) < compact and lines.len == entries.items.len) one_line: {
            var total = 2 * lines.len + indentation + open.len + 10;
            for (lines) |line| {
                if (std.mem.indexOfScalar(u8, line, '\n') != null) break :one_line;
                total += width(line);
            }
            if (total > break_length) break :one_line;
            return std.mem.concat(self.arena, u8, &.{ open, " ", try std.mem.join(self.arena, ", ", lines), " ]" });
        }
        var text: Text = .empty;
        try text.appendSlice(self.arena, open);
        for (lines, 0..) |line, i| {
            try text.appendSlice(self.arena, if (i > 0) ",\n" else "\n");
            try text.appendNTimes(self.arena, ' ', indentation + 2);
            try text.appendSlice(self.arena, line);
        }
        try text.append(self.arena, '\n');
        try text.appendNTimes(self.arena, ' ', indentation);
        try text.append(self.arena, ']');
        return text.items;
    }

    fn element(self: *Printer, raw: u64, kind: ElementKind, index: usize, level: usize) Allocator.Error![]const u8 {
        if (kind.depth > 0) {
            if (pointer(PackedArray, raw)) |nested| return self.array(nested, kind.inner(), level);
            return if (raw != 0 and nb.Value.fromBits(raw).tag() == .null) "null" else "undefined";
        }
        var text: Text = .empty;
        switch (kind.leafAt(index, raw)) {
            .int, .object => try appendInt(self.arena, &text, raw),
            .float => try self.number(&text, @bitCast(raw)),
            .string => return if (pointer(SimpleStr, raw)) |s| self.string(s.slice(), 2 * level) else "undefined",
            .boolean => return if (raw != 0) "true" else "false",
            .boxed => {
                const v = nb.Value.fromBits(raw);
                if (v.isNumber()) {
                    try self.number(&text, v.asNumber());
                } else {
                    const plain = try boxedText(self.arena, v);
                    return if (v.tag() == .string) self.string(plain, 2 * level) else plain;
                }
            },
        }
        return text.items;
    }

    fn number(self: *Printer, text: *Text, v: f64) !void {
        if (v == 0 and std.math.signbit(v)) return text.appendSlice(self.arena, "-0");
        try appendFloat(self.arena, text, v);
    }

    /// A string in quotes. One that does not fit on a line is split after its line breaks.
    fn string(self: *Printer, s: []const u8, indentation: usize) ![]const u8 {
        if (width(s) <= 16 or width(s) + indentation + 4 <= break_length) return self.quote(s);
        var text: Text = .empty;
        var rest = s;
        while (rest.len > 0) {
            const end = if (std.mem.indexOfScalar(u8, rest, '\n')) |at| at + 1 else rest.len;
            if (text.items.len > 0) {
                try text.appendSlice(self.arena, " +\n");
                try text.appendNTimes(self.arena, ' ', indentation + 2);
            }
            try text.appendSlice(self.arena, try self.quote(rest[0..end]));
            rest = rest[end..];
        }
        return text.items;
    }

    fn quote(self: *Printer, s: []const u8) ![]const u8 {
        const has = struct {
            fn call(text: []const u8, part: []const u8) bool {
                return std.mem.indexOf(u8, text, part) != null;
            }
        }.call;
        const mark: u8 = if (!has(s, "'")) '\'' else if (!has(s, "\"")) '"' else if (!has(s, "`") and !has(s, "${")) '`' else '\'';
        var text: Text = .empty;
        try text.append(self.arena, mark);
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            switch (c) {
                '\n' => try text.appendSlice(self.arena, "\\n"),
                '\t' => try text.appendSlice(self.arena, "\\t"),
                '\r' => try text.appendSlice(self.arena, "\\r"),
                0x08 => try text.appendSlice(self.arena, "\\b"),
                0x0c => try text.appendSlice(self.arena, "\\f"),
                '\\' => try text.appendSlice(self.arena, "\\\\"),
                0...0x07, 0x0b, 0x0e...0x1f, 0x7f => try text.print(self.arena, "\\x{X:0>2}", .{c}),
                // U+0080 to U+009F are control characters too.
                0xc2 => if (i + 1 < s.len and s[i + 1] < 0xa0) {
                    i += 1;
                    try text.print(self.arena, "\\x{X:0>2}", .{s[i]});
                } else try text.append(self.arena, c),
                else => {
                    if (c == mark) try text.append(self.arena, '\\');
                    try text.append(self.arena, c);
                },
            }
        }
        try text.append(self.arena, mark);
        return text.items;
    }

    /// `groupArrayElements`: put short entries in columns, several to a line. `count` leaves out a
    /// last entry that says how many more elements there are.
    fn columns(self: *Printer, entries: []const []const u8, count: usize, indentation: usize, align_right: bool) ![]const []const u8 {
        const gap = 2;
        var total: usize = 0;
        var longest: usize = 0;
        for (entries[0..count]) |entry| {
            total += width(entry) + gap;
            longest = @max(longest, width(entry));
        }
        const cell = longest + gap;
        if (cell * 3 + indentation >= break_length) return entries;
        const cell_f: f64 = @floatFromInt(cell);
        const total_f: f64 = @floatFromInt(total);
        if (total_f / cell_f <= 5 and longest > 6) return entries;

        const bias = @sqrt(cell_f - total_f / @as(f64, @floatFromInt(entries.len)));
        const biased = @max(cell_f - 3 - bias, 1);
        const wanted = @floor(@sqrt(2.5 * biased * @as(f64, @floatFromInt(count))) / biased + 0.5);
        const per_line = @min(@as(usize, @intFromFloat(wanted)), (break_length - indentation) / cell, compact * 4, 15);
        if (per_line <= 1) return entries;

        const widths = try self.arena.alloc(usize, per_line);
        @memset(widths, gap);
        for (entries[0..count], 0..) |entry, i| widths[i % per_line] = @max(widths[i % per_line], width(entry) + gap);

        var lines: std.ArrayListUnmanaged([]const u8) = .empty;
        var start: usize = 0;
        while (start < count) : (start += per_line) {
            const row = entries[start..@min(start + per_line, count)];
            var line: Text = .empty;
            for (row, widths[0..row.len], 0..) |entry, column, i| {
                const is_last = i + 1 == row.len;
                const padding = column - gap - width(entry);
                if (align_right) try line.appendNTimes(self.arena, ' ', padding);
                try line.appendSlice(self.arena, entry);
                if (is_last) break;
                try line.appendSlice(self.arena, ", ");
                if (!align_right) try line.appendNTimes(self.arena, ' ', padding);
            }
            try lines.append(self.arena, line.items);
        }
        try lines.appendSlice(self.arena, entries[count..]);
        return lines.items;
    }

    fn allNumbers(all: []const u64, kind: ElementKind) bool {
        if (kind.pair) return false;
        return switch (kind.leaf) {
            .int, .float => true,
            .boxed => for (all) |raw| {
                if (!nb.Value.fromBits(raw).isNumber()) break false;
            } else true,
            else => false,
        };
    }

    /// The length of `text` in JavaScript.
    fn width(text: []const u8) usize {
        var units: usize = 0;
        for (text) |c| {
            if (c & 0xc0 != 0x80) units += if (c >= 0xf0) 2 else 1;
        }
        return units;
    }
};

test "typed array elements wrap, clamp and round like JavaScript" {
    const testing = std.testing;
    const Case = struct { TypedKind, f64, i64 };
    for ([_]Case{
        .{ .uint8, 300, 44 },              .{ .uint8, -1, 255 },            .{ .uint8, 1.9, 1 },
        .{ .uint8, -1.9, 255 },            .{ .int8, 128, -128 },           .{ .int8, -129, 127 },
        .{ .uint16, 65537, 1 },            .{ .int16, 40000, -25536 },      .{ .int32, 2147483648, -2147483648 },
        .{ .uint32, -1, 4294967295 },      .{ .uint32, 4294967297, 1 },     .{ .uint8, std.math.nan(f64), 0 },
        .{ .int32, std.math.inf(f64), 0 }, .{ .uint32, 1e20, 1661992960 },  .{ .uint8_clamped, 300, 255 },
        .{ .uint8_clamped, -5, 0 },        .{ .uint8_clamped, 1.5, 2 },     .{ .uint8_clamped, 2.5, 2 },
        .{ .uint8_clamped, 0.4, 0 },       .{ .uint8_clamped, 254.5, 254 }, .{ .uint8_clamped, std.math.nan(f64), 0 },
    }) |case| try testing.expectEqual(case[2], @as(i64, @bitCast(case[0].slot(case[1]))));
    try testing.expectEqual(@as(f64, 0.10000000149011612), @as(f64, @bitCast(TypedKind.float32.slot(0.1))));
    try testing.expectEqual(TypedKind.uint8, TypedKind.fromName("Uint8Array").?);
    try testing.expectEqual(null, TypedKind.fromName("Array"));
}

test "nested arrays print, join and stringify like Node.js" {
    const testing = std.testing;
    const Check = struct {
        fn run(comptime write: anytype, args: anytype, expected: []const u8) !void {
            var out: Text = .empty;
            defer out.deinit(testing.allocator);
            try @call(.auto, write, .{ testing.allocator, &out } ++ args);
            try testing.expectEqualStrings(expected, out.items);
        }
    };
    var a_slots = [_]u64{ 1, 2 };
    var b_slots = [_]u64{3};
    const a: PackedArray = .{ .data = &a_slots, .len = 2, .cap = 2 };
    const b: PackedArray = .{ .data = &b_slots, .len = 1, .cap = 1 };
    var outer_slots = [_]u64{ @intFromPtr(&a), @intFromPtr(&b) };
    const outer: PackedArray = .{ .data = &outer_slots, .len = 2, .cap = 2 };
    const nested: ElementKind = .{ .depth = 1 };
    try Check.run(inspect, .{ &outer, nested }, "[ [ 1, 2 ], [ 3 ] ]");
    try Check.run(join, .{ &outer, nested, ";" }, "1,2;3");
    try Check.run(json, .{ &outer, nested, 0 }, "[[1,2],[3]]");
    const bytes: ElementKind = .{ .typed = .uint8 };
    try Check.run(inspect, .{ &a, bytes }, "Uint8Array(2) [ 1, 2 ]");
    try Check.run(json, .{ &a, bytes, 0 }, "{\"0\":1,\"1\":2}");

    var ten: [10]u64 = undefined;
    for (&ten, 1..) |*slot, i| slot.* = i;
    const row: PackedArray = .{ .data = &ten, .len = 10, .cap = 10 };
    try Check.run(inspect, .{ &row, ElementKind{} },
        \\[
        \\  1, 2, 3, 4,  5,
        \\  6, 7, 8, 9, 10
        \\]
    );
    try testing.expectEqual(nested, ElementKind.fromCode(nested.code()));
}
