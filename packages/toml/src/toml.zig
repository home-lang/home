/// Home TOML Parser
///
/// A complete TOML v1.0.0 parser and serializer.
/// Supports all TOML types including inline tables, arrays of tables, and datetime.
///
/// Example usage:
/// ```home
/// const toml = try Toml.parse(
///     \\[server]
///     \\host = "localhost"
///     \\port = 8080
/// );
/// defer toml.deinit();
///
/// const host = toml.get("server.host").?.string;
/// const port = toml.get("server.port").?.integer;
/// ```
const std = @import("std");
const Io = std.Io;
pub const cst_edit = @import("cst_edit.zig");

fn defaultIo() Io {
    return Io.Threaded.global_single_threaded.io();
}

/// TOML value types
pub const Value = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    datetime: DateTime,
    array: []Value,
    table: Table,

    pub fn format(self: Value, comptime fmt: []const u8, options: std.fmt.FormatOptions, writer: anytype) !void {
        _ = fmt;
        _ = options;
        switch (self) {
            .string => |s| try writer.print("\"{s}\"", .{s}),
            .integer => |i| try writer.print("{d}", .{i}),
            .float => |f| try writer.print("{d}", .{f}),
            .boolean => |b| try writer.print("{}", .{b}),
            .datetime => |dt| try dt.format(writer),
            .array => |arr| {
                try writer.writeAll("[");
                for (arr, 0..) |item, idx| {
                    if (idx > 0) try writer.writeAll(", ");
                    try item.format("", .{}, writer);
                }
                try writer.writeAll("]");
            },
            .table => |t| {
                try writer.writeAll("{ ");
                var it = t.entries.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!first) try writer.writeAll(", ");
                    first = false;
                    try writer.print("{s} = ", .{entry.key_ptr.*});
                    try entry.value_ptr.format("", .{}, writer);
                }
                try writer.writeAll(" }");
            },
        }
    }

    pub fn deinit(self: *Value, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| {
                    var mut_item = item.*;
                    mut_item.deinit(allocator);
                }
                allocator.free(arr);
            },
            .table => |*t| t.deinit(),
            else => {},
        }
    }

    /// Get nested value using dot notation
    pub fn get(self: *const Value, path: []const u8) ?*const Value {
        if (self.* != .table) return null;
        return self.table.get(path);
    }

    /// Convert to string
    pub fn asString(self: *const Value) ?[]const u8 {
        return switch (self.*) {
            .string => |s| s,
            else => null,
        };
    }

    /// Convert to integer
    pub fn asInteger(self: *const Value) ?i64 {
        return switch (self.*) {
            .integer => |i| i,
            else => null,
        };
    }

    /// Convert to float
    pub fn asFloat(self: *const Value) ?f64 {
        return switch (self.*) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => null,
        };
    }

    /// Convert to boolean
    pub fn asBoolean(self: *const Value) ?bool {
        return switch (self.*) {
            .boolean => |b| b,
            else => null,
        };
    }

    /// Convert to array
    pub fn asArray(self: *const Value) ?[]const Value {
        return switch (self.*) {
            .array => |a| a,
            else => null,
        };
    }

    /// Convert to table
    pub fn asTable(self: *const Value) ?*const Table {
        return switch (self.*) {
            .table => |*t| t,
            else => null,
        };
    }
};

/// TOML table (ordered map)
pub const Table = struct {
    allocator: std.mem.Allocator,
    entries: std.StringArrayHashMapUnmanaged(Value),

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{
            .allocator = allocator,
            .entries = .empty,
        };
    }

    pub fn deinit(self: *Table) void {
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            var val = entry.value_ptr.*;
            val.deinit(self.allocator);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn put(self: *Table, key: []const u8, value: Value) !void {
        // If the key already exists, reuse its owned copy and free the old
        // value. StringArrayHashMap.put keeps the existing key on replace,
        // so duping again would leak both the new key and the old value.
        if (self.entries.getPtr(key)) |old_val| {
            old_val.deinit(self.allocator);
            old_val.* = value;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.entries.put(self.allocator, owned_key, value);
    }

    pub fn get(self: *const Table, path: []const u8) ?*const Value {
        // Support dot notation
        var current: ?*const Value = null;
        var path_iter = std.mem.splitSequence(u8, path, ".");
        var first = true;

        while (path_iter.next()) |segment| {
            if (first) {
                current = self.entries.getPtr(segment);
                first = false;
            } else if (current) |c| {
                if (c.* == .table) {
                    current = c.table.entries.getPtr(segment);
                } else {
                    return null;
                }
            } else {
                return null;
            }
        }

        return current;
    }

    pub fn contains(self: *const Table, key: []const u8) bool {
        return self.entries.contains(key);
    }

    pub fn keys(self: *const Table) []const []const u8 {
        return self.entries.keys();
    }
};

/// TOML datetime
pub const DateTime = struct {
    year: ?u16 = null,
    month: ?u8 = null,
    day: ?u8 = null,
    hour: ?u8 = null,
    minute: ?u8 = null,
    second: ?u8 = null,
    nanosecond: ?u32 = null,
    offset_hours: ?i8 = null,
    offset_minutes: ?u8 = null,
    is_local: bool = true,

    pub fn format(self: DateTime, writer: anytype) !void {
        if (self.year) |y| {
            try writer.print("{d:0>4}", .{y});
            if (self.month) |m| {
                try writer.print("-{d:0>2}", .{m});
                if (self.day) |d| {
                    try writer.print("-{d:0>2}", .{d});
                }
            }
        }

        if (self.hour) |h| {
            if (self.year != null) try writer.writeAll("T");
            try writer.print("{d:0>2}", .{h});
            if (self.minute) |min| {
                try writer.print(":{d:0>2}", .{min});
                if (self.second) |s| {
                    try writer.print(":{d:0>2}", .{s});
                    if (self.nanosecond) |ns| {
                        if (ns > 0) {
                            try writer.print(".{d:0>9}", .{ns});
                        }
                    }
                }
            }
        }

        if (!self.is_local) {
            if (self.offset_hours) |oh| {
                if (oh == 0 and (self.offset_minutes orelse 0) == 0) {
                    try writer.writeAll("Z");
                } else {
                    const sign: u8 = if (oh >= 0) '+' else '-';
                    const abs_hours_val = @abs(oh);
                    const abs_hours: u8 = if (abs_hours_val <= 23) @intCast(abs_hours_val) else 0;
                    try writer.print("{c}{d:0>2}:{d:0>2}", .{ sign, abs_hours, self.offset_minutes orelse 0 });
                }
            }
        }
    }
};

/// TOML parser error types
pub const ParseError = error{
    UnexpectedCharacter,
    UnexpectedEndOfInput,
    InvalidEscapeSequence,
    InvalidNumber,
    InvalidDateTime,
    InvalidKey,
    DuplicateKey,
    InvalidTable,
    InvalidArray,
    InvalidValue,
    InvalidUnicode,
    InvalidNewlineInString,
    MixedArrayTypes,
    OutOfMemory,
};

/// TOML document
pub const Toml = struct {
    allocator: std.mem.Allocator,
    root: Table,

    pub fn init(allocator: std.mem.Allocator) Toml {
        return .{
            .allocator = allocator,
            .root = Table.init(allocator),
        };
    }

    pub fn deinit(self: *Toml) void {
        self.root.deinit();
    }

    /// Parse TOML from string
    pub fn parse(allocator: std.mem.Allocator, input: []const u8) ParseError!Toml {
        var parser = Parser.init(allocator, input);
        return parser.parse();
    }

    /// Parse TOML from file
    pub fn parseFile(allocator: std.mem.Allocator, path: []const u8) !Toml {
        return parseFileWithIo(allocator, defaultIo(), path);
    }

    /// Parse TOML from a file using the caller-provided I/O implementation.
    pub fn parseFileWithIo(allocator: std.mem.Allocator, io: Io, path: []const u8) !Toml {
        // Cap at 64 MiB so a malicious/huge TOML file can't exhaust memory.
        const content = try Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(64 * 1024 * 1024),
        );
        defer allocator.free(content);

        return parse(allocator, content);
    }

    /// Get a value by path (dot notation)
    pub fn get(self: *const Toml, path: []const u8) ?*const Value {
        return self.root.get(path);
    }

    /// Get string value
    pub fn getString(self: *const Toml, path: []const u8) ?[]const u8 {
        const val = self.get(path) orelse return null;
        return val.asString();
    }

    /// Get integer value
    pub fn getInteger(self: *const Toml, path: []const u8) ?i64 {
        const val = self.get(path) orelse return null;
        return val.asInteger();
    }

    /// Get float value
    pub fn getFloat(self: *const Toml, path: []const u8) ?f64 {
        const val = self.get(path) orelse return null;
        return val.asFloat();
    }

    /// Get boolean value
    pub fn getBoolean(self: *const Toml, path: []const u8) ?bool {
        const val = self.get(path) orelse return null;
        return val.asBoolean();
    }

    /// Get array value
    pub fn getArray(self: *const Toml, path: []const u8) ?[]const Value {
        const val = self.get(path) orelse return null;
        return val.asArray();
    }

    /// Get table value
    pub fn getTable(self: *const Toml, path: []const u8) ?*const Table {
        const val = self.get(path) orelse return null;
        return val.asTable();
    }

    /// Serialize to TOML string
    pub fn serialize(self: *const Toml, allocator: std.mem.Allocator) ![]u8 {
        var output: Io.Writer.Allocating = .init(allocator);
        errdefer output.deinit();

        serializeTable(&output, &self.root, &.{}, 0) catch |err| switch (err) {
            // Allocating writers have no external sink; WriteFailed can only
            // mean their backing allocation failed.
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };

        return output.toOwnedSlice();
    }

    fn isAllTables(arr: []const Value) bool {
        if (arr.len == 0) return false;
        for (arr) |item| {
            if (item != .table) return false;
        }
        return true;
    }

    fn isBareKey(key: []const u8) bool {
        if (key.len == 0) return false;
        for (key) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
        }
        return true;
    }

    fn writeTomlKey(writer: *Io.Writer, key: []const u8) !void {
        if (isBareKey(key)) {
            try writer.writeAll(key);
        } else {
            try writeEscapedTomlString(writer, key);
        }
    }

    fn serializeTable(output: *Io.Writer.Allocating, table: *const Table, prefix: []const []const u8, depth: usize) !void {
        if (depth > Parser.max_depth) return ParseError.InvalidTable;
        const writer = &output.writer;
        // First, write simple key-value pairs (including mixed/non-table arrays)
        var it = table.entries.iterator();
        while (it.next()) |entry| {
            const val = entry.value_ptr;
            if (val.* != .table and val.* != .array) {
                try serializeValue(writer, entry.key_ptr.*, val, depth);
            } else if (val.* == .array) {
                if (!isAllTables(val.array)) {
                    try serializeValue(writer, entry.key_ptr.*, val, depth);
                }
            }
        }

        // Then write sub-tables and arrays of tables
        it = table.entries.iterator();
        while (it.next()) |entry| {
            const val = entry.value_ptr;
            if (val.* == .table) {
                // Build full path
                var full_path = std.array_list.Managed([]const u8).init(output.allocator);
                defer full_path.deinit();
                for (prefix) |p| try full_path.append(p);
                try full_path.append(entry.key_ptr.*);

                try writer.writeAll("\n[");
                for (full_path.items, 0..) |p, i| {
                    if (i > 0) try writer.writeByte('.');
                    try writeTomlKey(writer, p);
                }
                try writer.writeAll("]\n");

                try serializeTable(output, &val.table, full_path.items, depth + 1);
            } else if (val.* == .array) {
                const arr = val.array;
                if (isAllTables(arr)) {
                    var full_path = std.array_list.Managed([]const u8).init(output.allocator);
                    defer full_path.deinit();
                    for (prefix) |p| try full_path.append(p);
                    try full_path.append(entry.key_ptr.*);

                    // Array of tables
                    for (arr) |item| {
                        try writer.writeAll("\n[[");
                        for (full_path.items, 0..) |p, i| {
                            if (i > 0) try writer.writeByte('.');
                            try writeTomlKey(writer, p);
                        }
                        try writer.writeAll("]]\n");

                        try serializeTable(output, &item.table, full_path.items, depth + 1);
                    }
                }
            }
        }
    }

    fn writeEscapedTomlString(writer: *Io.Writer, s: []const u8) !void {
        try writer.writeByte('"');
        for (s) |c| {
            switch (c) {
                0x08 => try writer.writeAll("\\b"),
                0x0C => try writer.writeAll("\\f"),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                '\\' => try writer.writeAll("\\\\"),
                '"' => try writer.writeAll("\\\""),
                else => {
                    if (c < 0x20 or c == 0x7F) {
                        try writer.print("\\u{x:0>4}", .{c});
                    } else {
                        try writer.writeByte(c);
                    }
                },
            }
        }
        try writer.writeByte('"');
    }

    fn serializeInlineValue(writer: *Io.Writer, value: *const Value, depth: usize) !void {
        if (depth > Parser.max_depth) return ParseError.InvalidTable;
        switch (value.*) {
            .string => |s| try writeEscapedTomlString(writer, s),
            .integer => |i| try writer.print("{d}", .{i}),
            .float => |f| {
                if (std.math.isNan(f)) {
                    try writer.writeAll("nan");
                } else if (std.math.isInf(f)) {
                    if (f < 0) try writer.writeByte('-');
                    try writer.writeAll("inf");
                } else {
                    try writer.print("{d}", .{f});
                }
            },
            .boolean => |b| try writer.writeAll(if (b) "true" else "false"),
            .datetime => |dt| try dt.format(writer),
            .array => |arr| {
                try writer.writeByte('[');
                for (arr, 0..) |*item, idx| {
                    if (idx > 0) try writer.writeAll(", ");
                    try serializeInlineValue(writer, item, depth + 1);
                }
                try writer.writeByte(']');
            },
            .table => |*t| {
                try writer.writeAll("{ ");
                var it = t.entries.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!first) try writer.writeAll(", ");
                    first = false;
                    try writeTomlKey(writer, entry.key_ptr.*);
                    try writer.writeAll(" = ");
                    try serializeInlineValue(writer, entry.value_ptr, depth + 1);
                }
                try writer.writeAll(" }");
            },
        }
    }

    fn serializeValue(writer: *Io.Writer, key: []const u8, value: *const Value, depth: usize) !void {
        try writeTomlKey(writer, key);
        try writer.writeAll(" = ");
        try serializeInlineValue(writer, value, depth);
        try writer.writeByte('\n');
    }
};

/// Internal parser
const Parser = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    pos: usize,
    line: usize,
    column: usize,
    depth: u16 = 0,
    current_table_depth: u16 = 0,
    /// Tracks arrays created via `[[array_table]]` along with their allocated capacity
    /// so repeated `[[items]]` headers grow geometrically (O(N)) and never mutate static arrays.
    array_table_caps: std.AutoHashMapUnmanaged(usize, usize) = .empty,

    const max_depth: u16 = 128;

    fn init(allocator: std.mem.Allocator, input: []const u8) Parser {
        return .{
            .allocator = allocator,
            .input = input,
            .pos = 0,
            .line = 1,
            .column = 1,
            .depth = 0,
            .current_table_depth = 0,
            .array_table_caps = .empty,
        };
    }

    fn shrinkArrayTables(self: *Parser, table: *Table) void {
        var it = table.entries.iterator();
        while (it.next()) |entry| {
            switch (entry.value_ptr.*) {
                .table => |*sub| self.shrinkArrayTables(sub),
                .array => |*arr| {
                    const ptr_key = @intFromPtr(arr.ptr);
                    if (self.array_table_caps.fetchRemove(ptr_key)) |kv| {
                        const cap = kv.value;
                        if (cap > arr.len) {
                            const full_slice = arr.ptr[0..cap];
                            if (self.allocator.realloc(full_slice, arr.len)) |shrunk| {
                                arr.* = shrunk;
                            } else |_| {
                                // Keep exact allocation if shrink fails (rare); deinit via full cap not possible,
                                // so copy into exact-sized slice.
                                if (self.allocator.alloc(Value, arr.len)) |exact| {
                                    @memcpy(exact, arr.*);
                                    self.allocator.free(full_slice);
                                    arr.* = exact;
                                } else |_| {}
                            }
                        }
                    }
                    for (arr.*) |*elem| {
                        if (elem.* == .table) self.shrinkArrayTables(&elem.table);
                    }
                },
                else => {},
            }
        }
    }

    fn parse(self: *Parser) ParseError!Toml {
        var toml = Toml.init(self.allocator);
        errdefer {
            self.shrinkArrayTables(&toml.root);
            self.array_table_caps.deinit(self.allocator);
            toml.deinit();
        }

        var current_table: *Table = &toml.root;

        while (self.pos < self.input.len) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.input.len) break;

            const c = self.input[self.pos];

            if (c == '[') {
                // Table header
                if (self.pos + 1 < self.input.len and self.input[self.pos + 1] == '[') {
                    // Array of tables [[name]]
                    self.pos += 2;
                    const path = try self.parseTablePath();
                    defer self.freeTablePath(path);

                    self.skipWhitespace();
                    if (self.pos + 1 >= self.input.len or self.input[self.pos] != ']' or self.input[self.pos + 1] != ']') {
                        return ParseError.UnexpectedEndOfInput;
                    }
                    self.pos += 2;

                    current_table = try self.getOrCreateArrayTable(&toml.root, path);
                    self.current_table_depth = @intCast(path.len);
                } else {
                    // Regular table [name]
                    self.pos += 1;
                    const path = try self.parseTablePath();
                    defer self.freeTablePath(path);

                    self.skipWhitespace();
                    if (self.pos >= self.input.len or self.input[self.pos] != ']') {
                        return ParseError.UnexpectedEndOfInput;
                    }
                    self.pos += 1;

                    current_table = try self.getOrCreateTable(&toml.root, path);
                    self.current_table_depth = @intCast(path.len);
                }
            } else if (c == '\n' or c == '\r') {
                self.advance();
            } else {
                // Key-value pair
                const key = try self.parseKey();
                errdefer self.allocator.free(key);

                self.skipWhitespace();

                if (self.pos >= self.input.len or self.input[self.pos] != '=') {
                    return ParseError.UnexpectedCharacter;
                }
                self.pos += 1;

                self.skipWhitespace();

                const value = try self.parseValue();
                errdefer {
                    var mut_val = value;
                    mut_val.deinit(self.allocator);
                }

                if (current_table.entries.contains(key)) {
                    return ParseError.DuplicateKey;
                }

                try current_table.entries.put(self.allocator, key, value);
            }
        }

        self.shrinkArrayTables(&toml.root);
        self.array_table_caps.deinit(self.allocator);
        return toml;
    }

    fn advance(self: *Parser) void {
        if (self.pos < self.input.len) {
            if (self.input[self.pos] == '\n') {
                self.line += 1;
                self.column = 1;
            } else {
                self.column += 1;
            }
            self.pos += 1;
        }
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == ' ' or c == '\t') {
                self.advance();
            } else {
                break;
            }
        }
    }

    fn skipWhitespaceAndComments(self: *Parser) void {
        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.advance();
            } else if (c == '#') {
                // Skip comment
                while (self.pos < self.input.len and self.input[self.pos] != '\n') {
                    self.advance();
                }
            } else {
                break;
            }
        }
    }

    fn freeTablePath(self: *Parser, segments: [][]u8) void {
        for (segments) |seg| self.allocator.free(seg);
        self.allocator.free(segments);
    }

    fn parseTablePath(self: *Parser) ParseError![][]u8 {
        var segments = std.array_list.Managed([]u8).init(self.allocator);
        errdefer {
            for (segments.items) |seg| self.allocator.free(seg);
            segments.deinit();
        }

        self.skipWhitespace();

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];
            if (c == ']') break;

            if (segments.items.len >= max_depth) return ParseError.InvalidTable;
            const seg = try self.parseKey();
            errdefer self.allocator.free(seg);
            try segments.append(seg);

            self.skipWhitespace();
            if (self.pos < self.input.len and self.input[self.pos] == '.') {
                self.advance();
                self.skipWhitespace();
            } else {
                break;
            }
        }

        if (segments.items.len == 0) return ParseError.InvalidTable;
        return segments.toOwnedSlice();
    }

    fn parseKey(self: *Parser) ParseError![]u8 {
        self.skipWhitespace();

        if (self.pos >= self.input.len) return ParseError.UnexpectedEndOfInput;

        const c = self.input[self.pos];

        if (c == '"') {
            return self.parseBasicString();
        } else if (c == '\'') {
            return self.parseLiteralString();
        } else if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            // Bare key
            const start = self.pos;
            while (self.pos < self.input.len) {
                const ch = self.input[self.pos];
                if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
                    self.advance();
                } else {
                    break;
                }
            }
            return self.allocator.dupe(u8, self.input[start..self.pos]);
        } else {
            return ParseError.InvalidKey;
        }
    }

    fn parseValue(self: *Parser) ParseError!Value {
        self.skipWhitespace();

        if (self.pos >= self.input.len) return ParseError.UnexpectedEndOfInput;

        const c = self.input[self.pos];

        // String
        if (c == '"') {
            if (self.pos + 2 < self.input.len and
                self.input[self.pos + 1] == '"' and
                self.input[self.pos + 2] == '"')
            {
                return .{ .string = try self.parseMultilineBasicString() };
            }
            return .{ .string = try self.parseBasicString() };
        }

        if (c == '\'') {
            if (self.pos + 2 < self.input.len and
                self.input[self.pos + 1] == '\'' and
                self.input[self.pos + 2] == '\'')
            {
                return .{ .string = try self.parseMultilineLiteralString() };
            }
            return .{ .string = try self.parseLiteralString() };
        }

        // Array
        if (c == '[') {
            return .{ .array = try self.parseArray() };
        }

        // Inline table
        if (c == '{') {
            return .{ .table = try self.parseInlineTable() };
        }

        // Boolean (require token boundary so `trueish` does not parse as `true`)
        if (self.startsWithKeyword("true")) {
            self.pos += 4;
            return .{ .boolean = true };
        }
        if (self.startsWithKeyword("false")) {
            self.pos += 5;
            return .{ .boolean = false };
        }

        // Special float values
        if (self.startsWithKeyword("nan")) {
            self.pos += 3;
            return .{ .float = std.math.nan(f64) };
        }
        if (self.startsWithKeyword("+nan")) {
            self.pos += 4;
            return .{ .float = std.math.nan(f64) };
        }
        if (self.startsWithKeyword("-nan")) {
            self.pos += 4;
            return .{ .float = -std.math.nan(f64) };
        }
        if (self.startsWithKeyword("inf")) {
            self.pos += 3;
            return .{ .float = std.math.inf(f64) };
        }
        if (self.startsWithKeyword("+inf")) {
            self.pos += 4;
            return .{ .float = std.math.inf(f64) };
        }
        if (self.startsWithKeyword("-inf")) {
            self.pos += 4;
            return .{ .float = -std.math.inf(f64) };
        }

        // Number or datetime
        return self.parseNumberOrDateTime();
    }

    fn startsWith(self: *Parser, prefix: []const u8) bool {
        if (self.pos + prefix.len > self.input.len) return false;
        return std.mem.eql(u8, self.input[self.pos .. self.pos + prefix.len], prefix);
    }

    fn startsWithKeyword(self: *Parser, kw: []const u8) bool {
        if (!self.startsWith(kw)) return false;
        const end = self.pos + kw.len;
        if (end >= self.input.len) return true;
        return switch (self.input[end]) {
            ' ', '\t', '\r', '\n', ',', ']', '}', '#' => true,
            else => false,
        };
    }

    fn parseBasicString(self: *Parser) ParseError![]u8 {
        self.pos += 1; // Skip opening quote

        var result = std.array_list.Managed(u8).init(self.allocator);
        errdefer result.deinit();

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];

            if (c == '"') {
                self.pos += 1;
                return result.toOwnedSlice();
            }

            if (c == '\n' or c == '\r') {
                return ParseError.InvalidNewlineInString;
            }

            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.input.len) return ParseError.InvalidEscapeSequence;

                const escaped = self.input[self.pos];
                self.pos += 1;

                switch (escaped) {
                    'b' => try result.append(0x08),
                    't' => try result.append('\t'),
                    'n' => try result.append('\n'),
                    'f' => try result.append(0x0C),
                    'r' => try result.append('\r'),
                    '"' => try result.append('"'),
                    '\\' => try result.append('\\'),
                    'u' => {
                        const codepoint = try self.parseUnicodeEscape(4);
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(codepoint, &buf) catch return ParseError.InvalidUnicode;
                        try result.appendSlice(buf[0..len]);
                    },
                    'U' => {
                        const codepoint = try self.parseUnicodeEscape(8);
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(codepoint, &buf) catch return ParseError.InvalidUnicode;
                        try result.appendSlice(buf[0..len]);
                    },
                    else => return ParseError.InvalidEscapeSequence,
                }
            } else {
                try result.append(c);
                self.pos += 1;
            }
        }

        return ParseError.UnexpectedEndOfInput;
    }

    fn parseMultilineBasicString(self: *Parser) ParseError![]u8 {
        self.pos += 3; // Skip """

        // Skip newline immediately after opening quotes
        if (self.pos < self.input.len and self.input[self.pos] == '\n') {
            self.pos += 1;
        } else if (self.pos + 1 < self.input.len and
            self.input[self.pos] == '\r' and self.input[self.pos + 1] == '\n')
        {
            self.pos += 2;
        }

        var result = std.array_list.Managed(u8).init(self.allocator);
        errdefer result.deinit();

        while (self.pos < self.input.len) {
            if (self.pos + 2 < self.input.len and
                self.input[self.pos] == '"' and
                self.input[self.pos + 1] == '"' and
                self.input[self.pos + 2] == '"')
            {
                self.pos += 3;
                return result.toOwnedSlice();
            }

            const c = self.input[self.pos];

            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.input.len) return ParseError.InvalidEscapeSequence;

                const escaped = self.input[self.pos];

                // Line-ending backslash
                if (escaped == '\n' or escaped == '\r' or escaped == ' ' or escaped == '\t') {
                    // Skip whitespace and newlines
                    while (self.pos < self.input.len) {
                        const ch = self.input[self.pos];
                        if (ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r') {
                            self.pos += 1;
                        } else {
                            break;
                        }
                    }
                    continue;
                }

                self.pos += 1;

                switch (escaped) {
                    'b' => try result.append(0x08),
                    't' => try result.append('\t'),
                    'n' => try result.append('\n'),
                    'f' => try result.append(0x0C),
                    'r' => try result.append('\r'),
                    '"' => try result.append('"'),
                    '\\' => try result.append('\\'),
                    'u' => {
                        const codepoint = try self.parseUnicodeEscape(4);
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(codepoint, &buf) catch return ParseError.InvalidUnicode;
                        try result.appendSlice(buf[0..len]);
                    },
                    'U' => {
                        const codepoint = try self.parseUnicodeEscape(8);
                        var buf: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(codepoint, &buf) catch return ParseError.InvalidUnicode;
                        try result.appendSlice(buf[0..len]);
                    },
                    else => return ParseError.InvalidEscapeSequence,
                }
            } else {
                try result.append(c);
                self.pos += 1;
            }
        }

        return ParseError.UnexpectedEndOfInput;
    }

    fn parseLiteralString(self: *Parser) ParseError![]u8 {
        self.pos += 1; // Skip opening quote

        const start = self.pos;

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];

            if (c == '\'') {
                const result = try self.allocator.dupe(u8, self.input[start..self.pos]);
                self.pos += 1;
                return result;
            }

            if (c == '\n' or c == '\r') {
                return ParseError.InvalidNewlineInString;
            }

            self.pos += 1;
        }

        return ParseError.UnexpectedEndOfInput;
    }

    fn parseMultilineLiteralString(self: *Parser) ParseError![]u8 {
        self.pos += 3; // Skip '''

        // Skip newline immediately after opening quotes
        if (self.pos < self.input.len and self.input[self.pos] == '\n') {
            self.pos += 1;
        } else if (self.pos + 1 < self.input.len and
            self.input[self.pos] == '\r' and self.input[self.pos + 1] == '\n')
        {
            self.pos += 2;
        }

        const start = self.pos;

        while (self.pos < self.input.len) {
            if (self.pos + 2 < self.input.len and
                self.input[self.pos] == '\'' and
                self.input[self.pos + 1] == '\'' and
                self.input[self.pos + 2] == '\'')
            {
                const result = try self.allocator.dupe(u8, self.input[start..self.pos]);
                self.pos += 3;
                return result;
            }

            self.pos += 1;
        }

        return ParseError.UnexpectedEndOfInput;
    }

    fn parseUnicodeEscape(self: *Parser, digits: usize) ParseError!u21 {
        if (self.pos + digits > self.input.len) return ParseError.InvalidUnicode;

        var value: u32 = 0;
        for (0..digits) |_| {
            const c = self.input[self.pos];
            const digit = std.fmt.charToDigit(c, 16) catch return ParseError.InvalidUnicode;
            value = (value << 4) | @as(u32, digit);
            self.pos += 1;
        }
        if (value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF)) {
            return ParseError.InvalidUnicode;
        }
        return @intCast(value);
    }

    fn parseArray(self: *Parser) ParseError![]Value {
        if (self.current_table_depth +| self.depth >= max_depth) return ParseError.InvalidTable;
        self.depth += 1;
        defer self.depth -= 1;
        self.pos += 1; // Skip [

        var items = std.array_list.Managed(Value).init(self.allocator);
        errdefer {
            for (items.items) |*item| {
                var mut_item = item.*;
                mut_item.deinit(self.allocator);
            }
            items.deinit();
        }

        self.skipWhitespaceAndComments();

        while (self.pos < self.input.len and self.input[self.pos] != ']') {
            var value = try self.parseValue();
            errdefer value.deinit(self.allocator);
            try items.append(value);

            self.skipWhitespaceAndComments();

            if (self.pos < self.input.len and self.input[self.pos] == ',') {
                self.pos += 1;
                self.skipWhitespaceAndComments();
            } else if (self.pos < self.input.len and self.input[self.pos] == ']') {
                break;
            } else {
                return ParseError.UnexpectedCharacter;
            }
        }

        if (self.pos >= self.input.len or self.input[self.pos] != ']') {
            return ParseError.UnexpectedEndOfInput;
        }
        self.pos += 1; // Skip ]

        return items.toOwnedSlice();
    }

    fn parseInlineTable(self: *Parser) ParseError!Table {
        if (self.current_table_depth +| self.depth >= max_depth) return ParseError.InvalidTable;
        self.depth += 1;
        defer self.depth -= 1;
        self.pos += 1; // Skip {

        var table = Table.init(self.allocator);
        errdefer table.deinit();

        self.skipWhitespace();

        while (self.pos < self.input.len and self.input[self.pos] != '}') {
            const key = try self.parseKey();
            errdefer self.allocator.free(key);

            self.skipWhitespace();

            if (self.pos >= self.input.len or self.input[self.pos] != '=') {
                return ParseError.UnexpectedCharacter;
            }
            self.pos += 1;

            self.skipWhitespace();

            const value = try self.parseValue();
            errdefer {
                var mut_val = value;
                mut_val.deinit(self.allocator);
            }

            if (table.entries.contains(key)) {
                return ParseError.DuplicateKey;
            }
            try table.entries.put(self.allocator, key, value);

            self.skipWhitespace();

            if (self.pos < self.input.len and self.input[self.pos] == ',') {
                self.pos += 1;
                self.skipWhitespace();
                if (self.pos < self.input.len and self.input[self.pos] == '}') {
                    return ParseError.UnexpectedCharacter;
                }
            } else if (self.pos < self.input.len and self.input[self.pos] == '}') {
                break;
            } else {
                return ParseError.UnexpectedCharacter;
            }
        }

        if (self.pos >= self.input.len or self.input[self.pos] != '}') {
            return ParseError.UnexpectedEndOfInput;
        }
        self.pos += 1; // Skip }

        return table;
    }

    fn parseNumberOrDateTime(self: *Parser) ParseError!Value {
        const start = self.pos;

        // Collect the token
        var has_dot = false;
        var has_exp = false;
        var has_colon = false;
        var has_dash = false;
        var has_t = false;

        // Handle sign
        if (self.pos < self.input.len and (self.input[self.pos] == '+' or self.input[self.pos] == '-')) {
            self.pos += 1;
        }

        while (self.pos < self.input.len) {
            const c = self.input[self.pos];

            if (c == '.') {
                has_dot = true;
                self.pos += 1;
            } else if (c == 'e' or c == 'E') {
                has_exp = true;
                self.pos += 1;
                // Handle exponent sign
                if (self.pos < self.input.len and (self.input[self.pos] == '+' or self.input[self.pos] == '-')) {
                    self.pos += 1;
                }
            } else if (c == ':') {
                has_colon = true;
                self.pos += 1;
            } else if (c == '-') {
                has_dash = true;
                self.pos += 1;
            } else if (c == 'T' or c == 't' or c == ' ') {
                if (has_dash and self.pos + 1 < self.input.len and std.ascii.isDigit(self.input[self.pos + 1])) {
                    has_t = true;
                    self.pos += 1;
                } else {
                    break;
                }
            } else if (c == 'Z' or c == '+') {
                self.pos += 1;
            } else if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.pos += 1;
            } else {
                break;
            }
        }

        const token = self.input[start..self.pos];

        // Determine if datetime or number (including local dates YYYY-MM-DD)
        const is_local_date = has_dash and token.len >= 10 and token[4] == '-' and token[7] == '-' and
            std.ascii.isDigit(token[0]) and std.ascii.isDigit(token[1]) and
            std.ascii.isDigit(token[2]) and std.ascii.isDigit(token[3]);
        if (has_colon or (has_dash and has_t) or is_local_date) {
            return .{ .datetime = try self.parseDateTime(token) };
        }

        // Remove underscores for parsing
        var clean = std.array_list.Managed(u8).init(self.allocator);
        defer clean.deinit();

        for (token) |c| {
            if (c != '_') try clean.append(c);
        }

        const clean_token = clean.items;

        // Check for hex, octal, binary
        if (clean_token.len > 2) {
            if (clean_token[0] == '0') {
                if (clean_token[1] == 'x' or clean_token[1] == 'X') {
                    const val = std.fmt.parseInt(i64, clean_token[2..], 16) catch return ParseError.InvalidNumber;
                    return .{ .integer = val };
                }
                if (clean_token[1] == 'o' or clean_token[1] == 'O') {
                    const val = std.fmt.parseInt(i64, clean_token[2..], 8) catch return ParseError.InvalidNumber;
                    return .{ .integer = val };
                }
                if (clean_token[1] == 'b' or clean_token[1] == 'B') {
                    const val = std.fmt.parseInt(i64, clean_token[2..], 2) catch return ParseError.InvalidNumber;
                    return .{ .integer = val };
                }
            }
        }

        // Float or integer
        if (has_dot or has_exp) {
            const val = std.fmt.parseFloat(f64, clean_token) catch return ParseError.InvalidNumber;
            return .{ .float = val };
        } else {
            const val = std.fmt.parseInt(i64, clean_token, 10) catch return ParseError.InvalidNumber;
            return .{ .integer = val };
        }
    }

    fn parseDateTime(self: *Parser, token: []const u8) ParseError!DateTime {
        _ = self;
        var dt = DateTime{};

        var pos: usize = 0;

        // Parse date part (YYYY-MM-DD)
        var has_date = false;
        if (token.len >= 10 and token[4] == '-' and token[7] == '-') {
            const year = std.fmt.parseInt(u16, token[0..4], 10) catch return ParseError.InvalidDateTime;
            const month = std.fmt.parseInt(u8, token[5..7], 10) catch return ParseError.InvalidDateTime;
            const day = std.fmt.parseInt(u8, token[8..10], 10) catch return ParseError.InvalidDateTime;
            if (month < 1 or month > 12) return ParseError.InvalidDateTime;
            const is_leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
            const max_day: u8 = switch (month) {
                1, 3, 5, 7, 8, 10, 12 => 31,
                4, 6, 9, 11 => 30,
                2 => if (is_leap) 29 else 28,
                else => return ParseError.InvalidDateTime,
            };
            if (day < 1 or day > max_day) return ParseError.InvalidDateTime;
            dt.year = year;
            dt.month = month;
            dt.day = day;
            has_date = true;
            pos = 10;

            // Skip 'T' or ' '
            if (pos < token.len and (token[pos] == 'T' or token[pos] == 't' or token[pos] == ' ')) {
                pos += 1;
            }
        }

        // Parse time part (HH:MM:SS)
        var has_time = false;
        if (pos + 5 <= token.len and token[pos + 2] == ':') {
            const hour = std.fmt.parseInt(u8, token[pos .. pos + 2], 10) catch return ParseError.InvalidDateTime;
            const minute = std.fmt.parseInt(u8, token[pos + 3 .. pos + 5], 10) catch return ParseError.InvalidDateTime;
            if (hour > 23 or minute > 59) return ParseError.InvalidDateTime;
            dt.hour = hour;
            dt.minute = minute;
            has_time = true;
            pos += 5;

            if (pos + 3 <= token.len and token[pos] == ':') {
                const second = std.fmt.parseInt(u8, token[pos + 1 .. pos + 3], 10) catch return ParseError.InvalidDateTime;
                if (second > 60) return ParseError.InvalidDateTime;
                dt.second = second;
                pos += 3;

                // Fractional seconds
                if (pos < token.len and token[pos] == '.') {
                    pos += 1;
                    const frac_start = pos;
                    while (pos < token.len and std.ascii.isDigit(token[pos])) {
                        pos += 1;
                    }
                    if (pos == frac_start) return ParseError.InvalidDateTime;
                    const frac = token[frac_start..pos];
                    var ns: u32 = 0;
                    for (frac, 0..) |c, i| {
                        if (i >= 9) break;
                        ns = ns * 10 + (c - '0');
                    }
                    // Pad to nanoseconds
                    for (0..9 - @min(frac.len, 9)) |_| {
                        ns *= 10;
                    }
                    dt.nanosecond = ns;
                }
            }
        }

        if (!has_date and !has_time) return ParseError.InvalidDateTime;

        // Parse timezone
        if (pos < token.len) {
            if (token[pos] == 'Z' or token[pos] == 'z') {
                dt.is_local = false;
                dt.offset_hours = 0;
                dt.offset_minutes = 0;
                pos += 1;
            } else if (token[pos] == '+' or token[pos] == '-') {
                dt.is_local = false;
                const sign: i8 = if (token[pos] == '-') -1 else 1;
                pos += 1;
                if (pos + 5 <= token.len and token[pos + 2] == ':') {
                    const hours = std.fmt.parseInt(i8, token[pos .. pos + 2], 10) catch return ParseError.InvalidDateTime;
                    const mins = std.fmt.parseInt(u8, token[pos + 3 .. pos + 5], 10) catch return ParseError.InvalidDateTime;
                    if (hours < 0 or hours > 23 or mins > 59) return ParseError.InvalidDateTime;
                    dt.offset_hours = sign * hours;
                    dt.offset_minutes = mins;
                    pos += 5;
                } else {
                    return ParseError.InvalidDateTime;
                }
            } else {
                return ParseError.InvalidDateTime;
            }
        }
        if (pos != token.len) return ParseError.InvalidDateTime;

        return dt;
    }

    fn getOrCreateTable(self: *Parser, root: *Table, segments: []const []u8) ParseError!*Table {
        if (segments.len == 0 or segments.len > max_depth) return ParseError.InvalidTable;
        var current = root;

        for (segments) |segment| {
            if (current.entries.getPtr(segment)) |existing| {
                if (existing.* == .table) {
                    current = &existing.table;
                } else {
                    return ParseError.InvalidTable;
                }
            } else {
                const new_table = Table.init(self.allocator);
                const key = self.allocator.dupe(u8, segment) catch return ParseError.OutOfMemory;
                errdefer self.allocator.free(key);
                current.entries.put(self.allocator, key, .{ .table = new_table }) catch return ParseError.OutOfMemory;
                current = &current.entries.getPtr(segment).?.table;
            }
        }

        return current;
    }

    fn getOrCreateArrayTable(self: *Parser, root: *Table, segments: []const []u8) ParseError!*Table {
        var current = root;

        if (segments.len == 0 or segments.len > max_depth) return ParseError.InvalidTable;

        // Navigate to parent
        for (segments[0 .. segments.len - 1]) |segment| {
            if (current.entries.getPtr(segment)) |existing| {
                if (existing.* == .table) {
                    current = &existing.table;
                } else if (existing.* == .array) {
                    // Get last table in array
                    if (existing.array.len > 0 and existing.array[existing.array.len - 1] == .table) {
                        current = &existing.array[existing.array.len - 1].table;
                    } else {
                        return ParseError.InvalidTable;
                    }
                } else {
                    return ParseError.InvalidTable;
                }
            } else {
                const new_table = Table.init(self.allocator);
                const key = self.allocator.dupe(u8, segment) catch return ParseError.OutOfMemory;
                errdefer self.allocator.free(key);
                current.entries.put(self.allocator, key, .{ .table = new_table }) catch return ParseError.OutOfMemory;
                current = &current.entries.getPtr(segment).?.table;
            }
        }

        // Handle last segment as array-of-tables (reject static inline arrays; grow geometrically!)
        const last_segment = segments[segments.len - 1];
        if (current.entries.getPtr(last_segment)) |existing| {
            if (existing.* == .array) {
                const old_ptr_key = @intFromPtr(existing.array.ptr);
                const old_cap = self.array_table_caps.get(old_ptr_key) orelse return ParseError.InvalidTable;
                const old_len = existing.array.len;
                if (old_len < old_cap) {
                    const extended = existing.array.ptr[0 .. old_len + 1];
                    extended[old_len] = .{ .table = Table.init(self.allocator) };
                    existing.array = extended;
                    return &existing.array[old_len].table;
                }
                const new_cap = @max(old_cap * 2, old_len + 1);
                const new_buf = self.allocator.alloc(Value, new_cap) catch return ParseError.OutOfMemory;
                @memcpy(new_buf[0..old_len], existing.array);
                new_buf[old_len] = .{ .table = Table.init(self.allocator) };
                self.array_table_caps.put(self.allocator, @intFromPtr(new_buf.ptr), new_cap) catch {
                    self.allocator.free(new_buf);
                    return ParseError.OutOfMemory;
                };
                _ = self.array_table_caps.remove(old_ptr_key);
                self.allocator.free(existing.array.ptr[0..old_cap]);
                existing.array = new_buf[0 .. old_len + 1];
                return &existing.array[old_len].table;
            } else {
                return ParseError.InvalidTable;
            }
        } else {
            // Create new array-of-tables with initial capacity 4
            const init_cap: usize = 4;
            const buf = self.allocator.alloc(Value, init_cap) catch return ParseError.OutOfMemory;
            errdefer self.allocator.free(buf);
            buf[0] = .{ .table = Table.init(self.allocator) };
            self.array_table_caps.put(self.allocator, @intFromPtr(buf.ptr), init_cap) catch return ParseError.OutOfMemory;
            errdefer _ = self.array_table_caps.remove(@intFromPtr(buf.ptr));
            const key = self.allocator.dupe(u8, last_segment) catch return ParseError.OutOfMemory;
            errdefer self.allocator.free(key);
            current.entries.put(self.allocator, key, .{ .array = buf[0..1] }) catch return ParseError.OutOfMemory;
            return &current.entries.getPtr(last_segment).?.array[0].table;
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "parse basic string" {
    var toml = try Toml.parse(std.testing.allocator,
        \\name = "Tom"
    );
    defer toml.deinit();

    try std.testing.expectEqualStrings("Tom", toml.getString("name").?);
}

test "parse integer" {
    var toml = try Toml.parse(std.testing.allocator,
        \\port = 8080
    );
    defer toml.deinit();

    try std.testing.expectEqual(@as(i64, 8080), toml.getInteger("port").?);
}

test "parse float" {
    var toml = try Toml.parse(std.testing.allocator,
        \\pi = 3.14159
    );
    defer toml.deinit();

    try std.testing.expectApproxEqAbs(@as(f64, 3.14159), toml.getFloat("pi").?, 0.00001);
}

test "parse boolean" {
    var toml = try Toml.parse(std.testing.allocator,
        \\enabled = true
        \\disabled = false
    );
    defer toml.deinit();

    try std.testing.expect(toml.getBoolean("enabled").?);
    try std.testing.expect(!toml.getBoolean("disabled").?);
}

test "parse array" {
    var toml = try Toml.parse(std.testing.allocator,
        \\numbers = [1, 2, 3]
    );
    defer toml.deinit();

    const arr = toml.getArray("numbers").?;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expectEqual(@as(i64, 1), arr[0].integer);
    try std.testing.expectEqual(@as(i64, 2), arr[1].integer);
    try std.testing.expectEqual(@as(i64, 3), arr[2].integer);
}

test "parse table" {
    var toml = try Toml.parse(std.testing.allocator,
        \\[server]
        \\host = "localhost"
        \\port = 3000
    );
    defer toml.deinit();

    try std.testing.expectEqualStrings("localhost", toml.getString("server.host").?);
    try std.testing.expectEqual(@as(i64, 3000), toml.getInteger("server.port").?);
}

test "parse nested tables" {
    var toml = try Toml.parse(std.testing.allocator,
        \\[database.connection]
        \\host = "127.0.0.1"
        \\port = 5432
    );
    defer toml.deinit();

    try std.testing.expectEqualStrings("127.0.0.1", toml.getString("database.connection.host").?);
    try std.testing.expectEqual(@as(i64, 5432), toml.getInteger("database.connection.port").?);
}

test "parse inline table" {
    var toml = try Toml.parse(std.testing.allocator,
        \\point = { x = 10, y = 20 }
    );
    defer toml.deinit();

    try std.testing.expectEqual(@as(i64, 10), toml.getInteger("point.x").?);
    try std.testing.expectEqual(@as(i64, 20), toml.getInteger("point.y").?);
}

test "parse datetime" {
    var toml = try Toml.parse(std.testing.allocator,
        \\date = 2023-12-25T10:30:00Z
    );
    defer toml.deinit();

    const val = toml.get("date").?;
    try std.testing.expect(val.* == .datetime);
    const dt = val.datetime;
    try std.testing.expectEqual(@as(u16, 2023), dt.year.?);
    try std.testing.expectEqual(@as(u8, 12), dt.month.?);
    try std.testing.expectEqual(@as(u8, 25), dt.day.?);
}

test "parse hex octal binary" {
    var toml = try Toml.parse(std.testing.allocator,
        \\hex = 0xDEADBEEF
        \\oct = 0o755
        \\bin = 0b11010110
    );
    defer toml.deinit();

    try std.testing.expectEqual(@as(i64, 0xDEADBEEF), toml.getInteger("hex").?);
    try std.testing.expectEqual(@as(i64, 0o755), toml.getInteger("oct").?);
    try std.testing.expectEqual(@as(i64, 0b11010110), toml.getInteger("bin").?);
}

test "parse comments" {
    var toml = try Toml.parse(std.testing.allocator,
        \\# This is a comment
        \\key = "value" # inline comment
    );
    defer toml.deinit();

    try std.testing.expectEqualStrings("value", toml.getString("key").?);
}

fn exerciseTomlAllocations(allocator: std.mem.Allocator) !void {
    var toml = try Toml.parse(allocator,
        \\name = "home"
        \\numbers = [1, 2, 3]
        \\point = { x = 10, y = 20 }
        \\[server]
        \\host = "localhost"
        \\port = 8080
    );
    defer toml.deinit();

    const serialized = try toml.serialize(allocator);
    defer allocator.free(serialized);
}

test "parse and serialize release every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        exerciseTomlAllocations,
        .{},
    );
}

test "parseFile supports explicit and default IO" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "home.toml" });
    defer allocator.free(path);
    try Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = path,
        .data = "name = \"home\"\nversion = 1\n",
    });

    var explicit = try Toml.parseFileWithIo(allocator, std.testing.io, path);
    defer explicit.deinit();
    try std.testing.expectEqualStrings("home", explicit.getString("name").?);

    var implicit = try Toml.parseFile(allocator, path);
    defer implicit.deinit();
    try std.testing.expectEqual(@as(i64, 1), implicit.getInteger("version").?);
}
