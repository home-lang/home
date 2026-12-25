//! Order-preserving `package.json` / `bun.lock` reader and printer.
//!
//! Accepts comments and trailing commas like Bun's package.json parser, keeps
//! the property order, and prints with the indentation of the source file.
//! Everything is allocated in the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Property = struct {
    key: []const u8,
    value: Value,
};

pub const Object = struct {
    properties: std.ArrayListUnmanaged(Property) = .empty,
};

pub const Array = struct {
    items: []Value,
    single_line: bool,
};

pub const Value = union(enum) {
    null,
    bool: bool,
    /// Source text of the number.
    number: []const u8,
    string: []const u8,
    array: Array,
    object: *Object,

    pub fn get(self: Value, key: []const u8) ?Value {
        const object = self.asObject() orelse return null;
        for (object.properties.items) |property| {
            if (std.mem.eql(u8, property.key, key)) return property.value;
        }
        return null;
    }

    pub fn getString(self: Value, key: []const u8) ?[]const u8 {
        return (self.get(key) orelse return null).asString();
    }

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asObject(self: Value) ?*Object {
        return switch (self) {
            .object => |o| o,
            else => null,
        };
    }
};

pub const Indentation = struct {
    character: u8 = ' ',
    count: usize = 2,
};

pub const Document = struct {
    root: Value,
    indentation: Indentation,
    trailing_newline: bool,
};

pub const ParseError = Allocator.Error || error{InvalidJson};

pub const Parser = struct {
    arena: Allocator,
    source: []const u8,
    index: usize = 0,
    depth: usize = 0,

    const max_depth = 512;

    pub fn init(arena: Allocator, source: []const u8) Parser {
        const bom = "\xEF\xBB\xBF";
        return .{ .arena = arena, .source = source, .index = if (std.mem.startsWith(u8, source, bom)) bom.len else 0 };
    }

    /// 1-based line of the current position, for error messages.
    pub fn line(self: *const Parser) usize {
        return std.mem.countScalar(u8, self.source[0..@min(self.index, self.source.len)], '\n') + 1;
    }

    pub fn parseDocument(self: *Parser) ParseError!Document {
        const root = try self.parseValue();
        _ = try self.skipTrivia();
        if (self.index != self.source.len) return error.InvalidJson;
        return .{
            .root = root,
            .indentation = guessIndentation(self.source),
            .trailing_newline = std.mem.endsWith(u8, self.source, "\n"),
        };
    }

    /// Skips whitespace and comments. Returns whether a newline was crossed.
    fn skipTrivia(self: *Parser) ParseError!bool {
        var newline = false;
        while (self.index < self.source.len) {
            const rest = self.source[self.index..];
            switch (rest[0]) {
                '\n' => {
                    newline = true;
                    self.index += 1;
                },
                ' ', '\t', '\r' => self.index += 1,
                '/' => {
                    if (std.mem.startsWith(u8, rest, "//")) {
                        self.index += std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
                    } else if (std.mem.startsWith(u8, rest, "/*")) {
                        const end = std.mem.indexOfPos(u8, rest, 2, "*/") orelse return error.InvalidJson;
                        if (std.mem.indexOfScalar(u8, rest[0..end], '\n') != null) newline = true;
                        self.index += end + 2;
                    } else return error.InvalidJson;
                },
                else => break,
            }
        }
        return newline;
    }

    fn peek(self: *const Parser) ParseError!u8 {
        return if (self.index < self.source.len) self.source[self.index] else error.InvalidJson;
    }

    fn parseValue(self: *Parser) ParseError!Value {
        _ = try self.skipTrivia();
        switch (try self.peek()) {
            '{' => {
                if (self.depth == max_depth) return error.InvalidJson;
                self.depth += 1;
                defer self.depth -= 1;
                return self.parseObject();
            },
            '[' => {
                if (self.depth == max_depth) return error.InvalidJson;
                self.depth += 1;
                defer self.depth -= 1;
                return self.parseArray();
            },
            '"' => return .{ .string = try self.parseString() },
            '-', '0'...'9' => return self.parseNumber(),
            else => {
                inline for (.{ .{ "true", Value{ .bool = true } }, .{ "false", Value{ .bool = false } }, .{ "null", Value.null } }) |entry| {
                    if (std.mem.startsWith(u8, self.source[self.index..], entry[0])) {
                        self.index += entry[0].len;
                        return entry[1];
                    }
                }
                return error.InvalidJson;
            },
        }
    }

    fn parseNumber(self: *Parser) ParseError!Value {
        const start = self.index;
        while (self.index < self.source.len) : (self.index += 1) {
            switch (self.source[self.index]) {
                '0'...'9', '-', '+', '.', 'e', 'E' => {},
                else => break,
            }
        }
        const text = self.source[start..self.index];
        if (!(std.json.isNumberFormattedLikeAnInteger(text) or isJsonNumber(text))) return error.InvalidJson;
        return .{ .number = text };
    }

    fn isJsonNumber(text: []const u8) bool {
        _ = std.fmt.parseFloat(f64, text) catch return false;
        return true;
    }

    fn parseString(self: *Parser) ParseError![]const u8 {
        const start = self.index;
        self.index += 1;
        while (true) {
            switch (try self.peek()) {
                '"' => break,
                '\\' => self.index += 2,
                '\n' => return error.InvalidJson,
                else => self.index += 1,
            }
        }
        self.index += 1;
        return std.json.parseFromSliceLeaky([]const u8, self.arena, self.source[start..self.index], .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
    }

    fn parseArray(self: *Parser) ParseError!Value {
        self.index += 1;
        var items: std.ArrayListUnmanaged(Value) = .empty;
        var single_line = true;
        while (true) {
            if (try self.skipTrivia()) single_line = false;
            if (try self.peek() == ']') break;
            try items.append(self.arena, try self.parseValue());
            if (try self.skipTrivia()) single_line = false;
            switch (try self.peek()) {
                ',' => self.index += 1,
                ']' => break,
                else => return error.InvalidJson,
            }
        }
        self.index += 1;
        return .{ .array = .{ .items = items.items, .single_line = single_line } };
    }

    fn parseObject(self: *Parser) ParseError!Value {
        self.index += 1;
        const object = try self.arena.create(Object);
        object.* = .{};
        while (true) {
            _ = try self.skipTrivia();
            switch (try self.peek()) {
                '}' => break,
                '"' => {},
                else => return error.InvalidJson,
            }
            const key = try self.parseString();
            _ = try self.skipTrivia();
            if (try self.peek() != ':') return error.InvalidJson;
            self.index += 1;
            const value = try self.parseValue();
            // A repeated key keeps its first position and its last value.
            for (object.properties.items) |*property| {
                if (std.mem.eql(u8, property.key, key)) {
                    property.value = value;
                    break;
                }
            } else try object.properties.append(self.arena, .{ .key = key, .value = value });
            _ = try self.skipTrivia();
            switch (try self.peek()) {
                ',' => self.index += 1,
                '}' => break,
                else => return error.InvalidJson,
            }
        }
        self.index += 1;
        return .{ .object = object };
    }
};

/// Indentation of the first indented line that follows a newline.
fn guessIndentation(source: []const u8) Indentation {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, i, '\n')) |newline| {
        i = newline + 1;
        while (i < source.len and (source[i] == '\n' or source[i] == '\r')) i += 1;
        if (i >= source.len or (source[i] != ' ' and source[i] != '\t')) continue;
        const start = i;
        while (i < source.len and source[i] == source[start]) i += 1;
        return .{ .character = source[start], .count = i - start };
    }
    return .{};
}

pub fn print(document: Document, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try printValue(document.root, document.indentation, 0, writer);
    if (document.trailing_newline) try writer.writeByte('\n');
}

fn printIndent(indentation: Indentation, depth: usize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeByte('\n');
    try writer.splatByteAll(indentation.character, indentation.count * depth);
}

fn printValue(value: Value, indentation: Indentation, depth: usize, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (value) {
        .null => try writer.writeAll("null"),
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .number => |text| try writer.writeAll(text),
        .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, writer),
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, i| {
                if (i != 0) try writer.writeAll(if (array.single_line) ", " else ",");
                if (!array.single_line) try printIndent(indentation, depth + 1, writer);
                try printValue(item, indentation, if (array.single_line) depth else depth + 1, writer);
            }
            if (!array.single_line and array.items.len != 0) try printIndent(indentation, depth, writer);
            try writer.writeByte(']');
        },
        .object => |object| {
            try writer.writeByte('{');
            for (object.properties.items, 0..) |property, i| {
                if (i != 0) try writer.writeByte(',');
                try printIndent(indentation, depth + 1, writer);
                try std.json.Stringify.encodeJsonString(property.key, .{}, writer);
                try writer.writeAll(": ");
                try printValue(property.value, indentation, depth + 1, writer);
            }
            if (object.properties.items.len != 0) try printIndent(indentation, depth, writer);
            try writer.writeByte('}');
        },
    }
}

test "comments, trailing commas, order and indentation survive a round trip" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const source =
        \\{
        \\    // note
        \\    "z": [1, 2], "a": { "b": [], "c": {}, },
        \\    "s": "q\"\u00e9", "n": 1.5,
        \\}
        \\
    ;
    var parser = Parser.init(arena_state.allocator(), source);
    const document = try parser.parseDocument();
    var out = std.Io.Writer.Allocating.init(arena_state.allocator());
    try print(document, &out.writer);
    try std.testing.expectEqualStrings(
        \\{
        \\    "z": [1, 2],
        \\    "a": {
        \\        "b": [],
        \\        "c": {}
        \\    },
        \\    "s": "q\"é",
        \\    "n": 1.5
        \\}
        \\
    , out.written());

    var broken = Parser.init(arena_state.allocator(), "{\n\"a\": }");
    try std.testing.expectError(error.InvalidJson, broken.parseDocument());
    try std.testing.expectEqual(@as(usize, 2), broken.line());
}
