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

    /// The element `raw` at `index` as a JavaScript value.
    pub fn boxed(self: ElementKind, index: usize, raw: u64) nb.Value {
        const p: *anyopaque = if (self.depth > 0)
            @constCast(pointer(PackedArray, raw) orelse return emptyOr(raw))
        else switch (self.leafAt(index, raw)) {
            .int => return .fromNumber(@floatFromInt(@as(i64, @bitCast(raw)))),
            .float => return .fromNumber(@bitCast(raw)),
            .boolean => return .fromBool(raw != 0),
            .boxed => return .fromBits(raw),
            .string => return .fromStringPtr(@constCast(pointer(anyopaque, raw) orelse return emptyOr(raw))),
            .object => return .fromObjectPtr(@constCast(pointer(anyopaque, raw) orelse return emptyOr(raw))),
        };
        const arr: *PackedArray = @ptrCast(@alignCast(p));
        arr.info.describe(self.inner());
        return .fromArrayPtr(arr);
    }

    fn emptyOr(raw: u64) nb.Value {
        return if (raw == 0) .undefinedVal() else .fromBits(raw);
    }

    /// What the element `raw` at `index` is. `null` and `undefined` are boxed, also among pointers.
    fn leafAt(self: ElementKind, index: usize, raw: u64) Leaf {
        const leaf = if (self.pair and index == 0) .string else self.leaf;
        return if ((leaf == .string or leaf == .object) and raw >> 48 != 0) .boxed else leaf;
    }
};

/// What the runtime knows about an array. Compiled code only reads the fields before it.
pub const Info = packed struct(u64) {
    kind: ElementKind = .{},
    /// Whether `kind` was set. The elements are boxed values otherwise.
    is_described: bool = false,
    /// The length never changes: this is a typed array.
    fixed: bool = false,
    reserved: u14 = 0,
    mark: u32 = expected_mark,

    const expected_mark: u32 = 0xA44A_7E1D;

    /// Whether the memory this was read from really is the header of an array.
    pub fn isValid(self: Info) bool {
        return self.mark == expected_mark and self.reserved == 0;
    }

    pub fn describe(self: *Info, kind: ElementKind) void {
        self.kind = kind;
        self.is_described = true;
    }

    pub fn elements(self: Info) ElementKind {
        return if (self.is_described) self.kind else .{ .leaf = .boxed };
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

// ---- join ----

/// `Array.prototype.join`.
pub fn join(allocator: Allocator, out: *Text, arr: *const PackedArray, kind: ElementKind, separator: []const u8) Allocator.Error!void {
    return joinDepth(allocator, out, arr, kind, separator, 0);
}

fn joinDepth(allocator: Allocator, out: *Text, arr: *const PackedArray, kind: ElementKind, separator: []const u8, depth: usize) Allocator.Error!void {
    // An array can contain itself, which JavaScript leaves out.
    if (depth >= 32) return;
    for (slots(arr), 0..) |raw, i| {
        if (i > 0) try out.appendSlice(allocator, separator);
        if (kind.depth > 0) {
            if (pointer(PackedArray, raw)) |nested| try joinDepth(allocator, out, nested, kind.inner(), ",", depth + 1);
            continue;
        }
        switch (kind.leafAt(i, raw)) {
            .int => try appendInt(allocator, out, raw),
            .float => try appendFloat(allocator, out, @bitCast(raw)),
            .string => if (pointer(SimpleStr, raw)) |s| try out.appendSlice(allocator, s.slice()),
            .boolean => try out.appendSlice(allocator, if (raw != 0) "true" else "false"),
            .object => if (raw != 0) try out.appendSlice(allocator, "[object Object]"),
            .boxed => {
                const v = abi.boxedValue(raw);
                if (v.isNumber()) {
                    try appendFloat(allocator, out, v.asNumber());
                    continue;
                }
                switch (v.tag() orelse .undefined) {
                    .undefined, .null => {},
                    .array => {
                        const nested = v.asPtr(PackedArray);
                        try joinDepth(allocator, out, nested, nested.info.elements(), ",", depth + 1);
                    },
                    else => if (abi.__home_rt_nanbox_to_str(v.bits())) |s| try out.appendSlice(allocator, s.slice()),
                }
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

/// The same for a boxed value. Strings are in quotes, as they are inside of objects.
pub fn inspectValue(allocator: Allocator, out: *Text, v: nb.Value) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var printer: Printer = .{ .arena = arena.allocator() };
    try out.appendSlice(allocator, try printer.value(.{ .key = "", .value = v }, 0));
}

const Printer = struct {
    arena: Allocator,
    /// One more than the level of the array or object that was laid out last.
    current_depth: usize = 0,
    /// The arrays and objects that are being laid out.
    seen: std.ArrayListUnmanaged(usize) = .empty,
    /// Those of them that contain themselves, in the order that was found out.
    circular: std.ArrayListUnmanaged(usize) = .empty,

    const break_length = 80;
    const compact = 3;
    const max_level = 2;
    const max_elements = 100;
    /// Longer arrays are laid out in columns.
    const group_from = 7;

    fn array(self: *Printer, arr: *const PackedArray, kind: ElementKind, level: usize) Allocator.Error![]const u8 {
        if (try self.circularText(@intFromPtr(arr))) |text| return text;
        const all = slots(arr);
        const typed = if (kind.depth == 0) kind.typed else .none;
        const open = if (typed == .none) "[" else try std.fmt.allocPrint(self.arena, "{s}({d}) [", .{ typed.className(), all.len });
        if (all.len == 0) return std.mem.concat(self.arena, u8, &.{ open, "]" });
        if (level > max_level) return std.fmt.allocPrint(self.arena, "[{s}]", .{typed.className()});

        try self.seen.append(self.arena, @intFromPtr(arr));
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
        _ = self.seen.pop();
        return self.layout(@intFromPtr(arr), open, "]", lines, lines.len == entries.items.len, level);
    }

    fn object(self: *Printer, obj: *const cs.AotObjectHeader, level: usize) Allocator.Error![]const u8 {
        // Maps and other objects of the runtime have a layout of their own.
        if (!abi.isCompiledObject(@intFromPtr(obj))) return "[Object]";
        if (try self.circularText(@intFromPtr(obj))) |text| return text;
        const name = abi.className(obj);
        const open = if (name.len == 0) "{" else try std.fmt.allocPrint(self.arena, "{s} {{", .{name});
        const properties = try abi.ownProperties(self.arena, obj);
        if (properties.len == 0) return std.mem.concat(self.arena, u8, &.{ open, "}" });
        if (level > max_level) return std.fmt.allocPrint(self.arena, "[{s}]", .{if (name.len == 0) "Object" else name});

        try self.seen.append(self.arena, @intFromPtr(obj));
        self.current_depth = level + 1;
        const lines = try self.arena.alloc([]const u8, properties.len);
        for (lines, properties) |*line, property| {
            const key = if (isPlainKey(property.key)) property.key else try self.quote(property.key);
            line.* = try std.mem.concat(self.arena, u8, &.{ key, ": ", try self.value(property, level + 1) });
        }
        _ = self.seen.pop();
        return self.layout(@intFromPtr(obj), open, "}", lines, true, level);
    }

    fn isPlainKey(key: []const u8) bool {
        for (key, 0..) |c, i| {
            if (!std.ascii.isAlphabetic(c) and c != '_' and (i == 0 or !std.ascii.isDigit(c))) return false;
        }
        return key.len > 0;
    }

    fn value(self: *Printer, property: abi.Property, level: usize) Allocator.Error![]const u8 {
        const v = abi.boxedValue(property.value.bits());
        var text: Text = .empty;
        if (v.isNumber()) {
            try self.number(&text, v.asNumber());
            return text.items;
        }
        return switch (v.tag() orelse .undefined) {
            .undefined => "undefined",
            .null => "null",
            .boolean => if (v.asBool()) "true" else "false",
            .string => self.string(if (abi.__home_rt_nanbox_to_str(v.bits())) |s| s.slice() else "", 2 * level),
            .object => self.object(v.asPtr(cs.AotObjectHeader), level),
            .array => self.array(v.asPtr(PackedArray), property.elements orelse v.asPtr(PackedArray).info.elements(), level),
            .closure => if (property.key.len == 0) "[Function (anonymous)]" else std.fmt.allocPrint(self.arena, "[Function: {s}]", .{property.key}),
        };
    }

    /// What stands for an array or object inside of itself.
    fn circularText(self: *Printer, addr: usize) !?[]const u8 {
        if (std.mem.indexOfScalar(usize, self.seen.items, addr) == null) return null;
        const at = std.mem.indexOfScalar(usize, self.circular.items, addr) orelse blk: {
            try self.circular.append(self.arena, addr);
            break :blk self.circular.items.len - 1;
        };
        return try std.fmt.allocPrint(self.arena, "[Circular *{d}]", .{at + 1});
    }

    /// `reduceToSingleString`: put the entries on one line when that is short enough.
    fn layout(self: *Printer, addr: usize, bare_open: []const u8, close: []const u8, lines: []const []const u8, may_join: bool, level: usize) ![]const u8 {
        const indentation = 2 * level;
        const open = if (std.mem.indexOfScalar(usize, self.circular.items, addr)) |at|
            try std.fmt.allocPrint(self.arena, "<ref *{d}> {s}", .{ at + 1, bare_open })
        else
            bare_open;
        if (self.current_depth - (level + 1) < compact and may_join) one_line: {
            // The space after a reference is not counted.
            var total = 2 * lines.len + indentation + open.len + 10 - @intFromBool(open.len != bare_open.len);
            for (lines) |line| {
                if (std.mem.indexOfScalar(u8, line, '\n') != null) break :one_line;
                total += width(line);
            }
            if (total > break_length) break :one_line;
            return std.mem.concat(self.arena, u8, &.{ open, " ", try std.mem.join(self.arena, ", ", lines), " ", close });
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
        try text.appendSlice(self.arena, close);
        return text.items;
    }

    fn element(self: *Printer, raw: u64, kind: ElementKind, index: usize, level: usize) Allocator.Error![]const u8 {
        if (kind.depth > 0) {
            if (pointer(PackedArray, raw)) |nested| return self.array(nested, kind.inner(), level);
            return if (raw != 0 and nb.Value.fromBits(raw).tag() == .null) "null" else "undefined";
        }
        var text: Text = .empty;
        switch (kind.leafAt(index, raw)) {
            .int => try appendInt(self.arena, &text, raw),
            .object => return if (pointer(cs.AotObjectHeader, raw)) |obj| self.object(obj, level) else "undefined",
            .float => try self.number(&text, @bitCast(raw)),
            .string => return if (pointer(SimpleStr, raw)) |s| self.string(s.slice(), 2 * level) else "undefined",
            .boolean => return if (raw != 0) "true" else "false",
            .boxed => return self.value(.{ .key = "", .value = .fromBits(raw) }, level),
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

    // An array that nothing described holds boxed values.
    var mixed_slots = [_]u64{ nb.Value.fromNumber(1.5).bits(), nb.Value.fromBool(true).bits(), nb.Value.nullVal().bits() };
    const mixed: PackedArray = .{ .data = &mixed_slots, .len = 3, .cap = 3 };
    try testing.expect(mixed.info.isValid());
    try Check.run(inspect, .{ &mixed, mixed.info.elements() }, "[ 1.5, true, null ]");
    try Check.run(join, .{ &mixed, mixed.info.elements(), "-" }, "1.5-true-");
    try Check.run(json, .{ &mixed, mixed.info.elements(), 0 }, "[1.5,true,null]");
    // One that contains itself is only printed once.
    var loop: PackedArray = .{ .data = &mixed_slots, .len = 2, .cap = 3 };
    mixed_slots[1] = nb.Value.fromArrayPtr(&loop).bits();
    try Check.run(inspect, .{ &loop, loop.info.elements() }, "<ref *1> [ 1.5, [Circular *1] ]");
}
