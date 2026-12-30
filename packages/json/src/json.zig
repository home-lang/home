// JSON Parser and Stringifier for Home Language
// Simple, ergonomic API for JSON manipulation

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const framer = @import("framer.zig");
pub const JsonFramer = framer.JsonFramer;

/// JSON Value type - represents any JSON value
pub const Value = union(enum) {
    null_value,
    bool_value: bool,
    number_value: f64,
    string_value: []const u8,
    array_value: []Value,
    object_value: Object,

    /// JSON Object type
    pub const Object = struct {
        allocator: Allocator,
        map: std.StringHashMap(Value),

        pub fn init(allocator: Allocator) Object {
            return .{
                .allocator = allocator,
                .map = std.StringHashMap(Value).init(allocator),
            };
        }

        pub fn deinit(self: *Object) void {
            var iter = self.map.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                entry.value_ptr.deinit(self.allocator);
            }
            self.map.deinit();
        }

        pub fn put(self: *Object, key: []const u8, value: Value) !void {
            const owned_key = try self.allocator.dupe(u8, key);
            errdefer self.allocator.free(owned_key);
            try self.putOwned(owned_key, value);
        }

        /// Insert a key already owned by `self.allocator` without duplicating it a second time.
        pub fn putOwned(self: *Object, owned_key: []const u8, value: Value) !void {
            const gop = try self.map.getOrPut(owned_key);
            if (gop.found_existing) {
                self.allocator.free(owned_key);
                gop.value_ptr.deinit(self.allocator);
                gop.value_ptr.* = value;
            } else {
                gop.key_ptr.* = owned_key;
                gop.value_ptr.* = value;
            }
        }

        pub fn get(self: *const Object, key: []const u8) ?Value {
            return self.map.get(key);
        }
    };

    pub fn deinit(self: Value, allocator: Allocator) void {
        switch (self) {
            .string_value => |s| allocator.free(s),
            .array_value => |arr| {
                for (arr) |item| {
                    item.deinit(allocator);
                }
                allocator.free(arr);
            },
            .object_value => |*obj| {
                var obj_mut = obj.*;
                obj_mut.deinit();
            },
            else => {},
        }
    }
};

/// JSON Parse Errors
pub const ParseError = error{
    UnexpectedEndOfInput,
    InvalidNull,
    InvalidBoolean,
    ExpectedQuote,
    UnterminatedString,
    ExpectedOpenBracket,
    ExpectedComma,
    ExpectedOpenBrace,
    ExpectedColon,
    UnexpectedCharacter,
    InvalidToken,
} || Allocator.Error || std.fmt.ParseFloatError;

/// JSON Parser
pub const Parser = struct {
    allocator: Allocator,
    source: []const u8,
    pos: usize,
    depth: u16 = 0,

    const max_depth = 128;

    pub fn init(allocator: Allocator, source: []const u8) Parser {
        return .{
            .allocator = allocator,
            .source = source,
            .pos = 0,
        };
    }

    pub fn parse(self: *Parser) ParseError!Value {
        try self.skipWhitespace();
        const value = try self.parseValue();
        errdefer value.deinit(self.allocator);
        try self.skipWhitespace();
        if (self.pos != self.source.len) {
            return error.UnexpectedCharacter;
        }
        return value;
    }

    fn parseValue(self: *Parser) ParseError!Value {
        try self.skipWhitespace();

        if (self.pos >= self.source.len) {
            return error.UnexpectedEndOfInput;
        }

        const char = self.source[self.pos];

        return switch (char) {
            'n' => try self.parseNull(),
            't', 'f' => try self.parseBool(),
            '"' => try self.parseString(),
            '[' => try self.parseArray(),
            '{' => try self.parseObject(),
            '-', '0'...'9' => try self.parseNumber(),
            else => error.UnexpectedCharacter,
        };
    }

    fn parseNull(self: *Parser) ParseError!Value {
        if (self.pos + 4 > self.source.len) return error.UnexpectedEndOfInput;
        if (!std.mem.eql(u8, self.source[self.pos..][0..4], "null")) {
            return error.InvalidNull;
        }
        self.pos += 4;
        return .null_value;
    }

    fn parseBool(self: *Parser) ParseError!Value {
        if (self.source[self.pos] == 't') {
            if (self.pos + 4 > self.source.len) return error.UnexpectedEndOfInput;
            if (!std.mem.eql(u8, self.source[self.pos..][0..4], "true")) {
                return error.InvalidBoolean;
            }
            self.pos += 4;
            return .{ .bool_value = true };
        } else {
            if (self.pos + 5 > self.source.len) return error.UnexpectedEndOfInput;
            if (!std.mem.eql(u8, self.source[self.pos..][0..5], "false")) {
                return error.InvalidBoolean;
            }
            self.pos += 5;
            return .{ .bool_value = false };
        }
    }

    fn parseNumber(self: *Parser) ParseError!Value {
        const start = self.pos;
        const src = self.source;
        var p = start;
        var neg = false;
        if (p < src.len and src[p] == '-') {
            neg = true;
            p += 1;
        }
        if (p >= src.len or src[p] < '0' or src[p] > '9') return error.InvalidToken;

        // RFC 8259 integer part: single '0' or [1-9][0-9]*
        var int_acc: u64 = 0;
        var digit_count: usize = 0;
        if (src[p] == '0') {
            p += 1;
            digit_count = 1;
            if (p < src.len and src[p] >= '0' and src[p] <= '9') return error.InvalidToken; // leading zero
        } else {
            while (p < src.len and src[p] >= '0' and src[p] <= '9') : (p += 1) {
                if (digit_count < 18) {
                    int_acc = int_acc * 10 + (src[p] - '0');
                }
                digit_count += 1;
            }
        }

        // Optional fractional part: '.' [0-9]+
        var has_frac = false;
        if (p < src.len and src[p] == '.') {
            has_frac = true;
            p += 1;
            const frac_start = p;
            while (p < src.len and src[p] >= '0' and src[p] <= '9') : (p += 1) {}
            if (p == frac_start) return error.InvalidToken;
        }

        // Optional exponent part: [eE] [+-]? [0-9]+
        if (p < src.len and (src[p] == 'e' or src[p] == 'E')) {
            has_frac = true;
            p += 1;
            if (p < src.len and (src[p] == '+' or src[p] == '-')) p += 1;
            const exp_start = p;
            while (p < src.len and src[p] >= '0' and src[p] <= '9') : (p += 1) {}
            if (p == exp_start) return error.InvalidToken;
        }

        self.pos = p;
        const num_str = src[start..p];

        if (!has_frac and digit_count > 0 and digit_count <= 18) {
            if (neg and int_acc == 0) return .{ .number_value = -0.0 };
            const signed: i64 = if (neg) -@as(i64, @intCast(int_acc)) else @as(i64, @intCast(int_acc));
            return .{ .number_value = @floatFromInt(signed) };
        }
        if (!has_frac) {
            if (std.fmt.parseInt(i64, num_str, 10)) |int_val| {
                return .{ .number_value = @floatFromInt(int_val) };
            } else |_| {}
        }
        const value = try std.fmt.parseFloat(f64, num_str);
        if (!std.math.isFinite(value)) return error.InvalidToken;
        return .{ .number_value = value };
    }

    fn parseString(self: *Parser) ParseError!Value {
        const src = self.source;
        if (src[self.pos] != '"') return error.ExpectedQuote;
        self.pos += 1;
        const start = self.pos;
        var p = start;

        // Fast SIMD scan for closing '"', escape '\\', or unescaped control char (< 0x20).
        const Vec = @Vector(16, u8);
        const q_vec: Vec = @splat('"');
        const b_vec: Vec = @splat('\\');
        const ctrl_vec: Vec = @splat(0x20);
        while (p + 16 <= src.len) {
            const chunk: Vec = src[p..][0..16].*;
            const mask = (chunk == q_vec) | (chunk == b_vec) | (chunk < ctrl_vec);
            const bits: u16 = @bitCast(mask);
            if (bits != 0) {
                p += @ctz(bits);
                break;
            }
            p += 16;
        }
        while (p < src.len and src[p] != '"' and src[p] != '\\' and src[p] >= 0x20) : (p += 1) {}
        if (p >= src.len) return error.UnterminatedString;
        if (src[p] < 0x20) return error.InvalidToken;

        if (src[p] == '"') {
            self.pos = p + 1;
            return .{ .string_value = try self.allocator.dupe(u8, src[start..p]) };
        }

        // Slow path: string contains escape sequences. Copy clean prefix in one shot.
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.allocator);
        try buf.ensureTotalCapacity(self.allocator, (p - start) + 32);
        if (p > start) try buf.appendSlice(self.allocator, src[start..p]);
        self.pos = p;

        while (self.pos < src.len) {
            const ch = src[self.pos];
            if (ch == '"') {
                self.pos += 1;
                return .{ .string_value = try buf.toOwnedSlice(self.allocator) };
            }
            if (ch < 0x20) return error.InvalidToken;
            if (ch == '\\') {
                self.pos += 1;
                if (self.pos >= src.len) return error.UnterminatedString;
                const esc = src[self.pos];
                self.pos += 1;
                switch (esc) {
                    '"' => try buf.append(self.allocator, '"'),
                    '\\' => try buf.append(self.allocator, '\\'),
                    '/' => try buf.append(self.allocator, '/'),
                    'n' => try buf.append(self.allocator, '\n'),
                    'r' => try buf.append(self.allocator, '\r'),
                    't' => try buf.append(self.allocator, '\t'),
                    'b' => try buf.append(self.allocator, 0x08),
                    'f' => try buf.append(self.allocator, 0x0C),
                    'u' => {
                        if (self.pos + 4 > src.len) return error.UnterminatedString;
                        const hex = src[self.pos..][0..4];
                        const first = std.fmt.parseInt(u21, hex, 16) catch return error.InvalidToken;
                        self.pos += 4;
                        var cp: u21 = first;
                        if (first >= 0xD800 and first <= 0xDBFF) {
                            // High surrogate must be followed by \uXXXX low surrogate
                            if (self.pos + 6 > src.len or src[self.pos] != '\\' or src[self.pos + 1] != 'u') {
                                return error.InvalidToken;
                            }
                            const low_hex = src[self.pos + 2 ..][0..4];
                            const low = std.fmt.parseInt(u21, low_hex, 16) catch return error.InvalidToken;
                            if (low < 0xDC00 or low > 0xDFFF) return error.InvalidToken;
                            self.pos += 6;
                            cp = 0x10000 + ((first - 0xD800) << 10) + (low - 0xDC00);
                        } else if (first >= 0xDC00 and first <= 0xDFFF) {
                            return error.InvalidToken;
                        }
                        if (cp > 0x10FFFF) return error.InvalidToken;
                        var enc: [4]u8 = undefined;
                        const len = std.unicode.utf8Encode(cp, &enc) catch return error.InvalidToken;
                        try buf.appendSlice(self.allocator, enc[0..len]);
                    },
                    else => return error.InvalidToken,
                }
            } else {
                const run_start = self.pos;
                var rp = run_start + 1;
                while (rp < src.len and src[rp] != '"' and src[rp] != '\\' and src[rp] >= 0x20) : (rp += 1) {}
                try buf.appendSlice(self.allocator, src[run_start..rp]);
                self.pos = rp;
            }
        }

        return error.UnterminatedString;
    }

    fn parseArray(self: *Parser) ParseError!Value {
        if (self.source[self.pos] != '[') return error.ExpectedOpenBracket;
        if (self.depth >= max_depth) return error.InvalidToken;
        self.depth += 1;
        defer self.depth -= 1;
        self.pos += 1;

        var items: std.ArrayList(Value) = .empty;
        errdefer {
            for (items.items) |item| {
                item.deinit(self.allocator);
            }
            items.deinit(self.allocator);
        }

        try self.skipWhitespace();

        // Empty array
        if (self.pos < self.source.len and self.source[self.pos] == ']') {
            self.pos += 1;
            return .{ .array_value = try items.toOwnedSlice(self.allocator) };
        }

        while (true) {
            const value = try self.parseValue();
            var value_owned = true;
            errdefer if (value_owned) value.deinit(self.allocator);
            try items.append(self.allocator, value);
            value_owned = false;

            try self.skipWhitespace();
            if (self.pos >= self.source.len) return error.UnexpectedEndOfInput;

            if (self.source[self.pos] == ']') {
                self.pos += 1;
                return .{ .array_value = try items.toOwnedSlice(self.allocator) };
            }

            if (self.source[self.pos] != ',') return error.ExpectedComma;
            self.pos += 1;
            try self.skipWhitespace();

            // JSONC: Allow trailing comma
            if (self.pos < self.source.len and self.source[self.pos] == ']') {
                self.pos += 1;
                return .{ .array_value = try items.toOwnedSlice(self.allocator) };
            }
        }
    }

    fn parseObject(self: *Parser) ParseError!Value {
        if (self.source[self.pos] != '{') return error.ExpectedOpenBrace;
        if (self.depth >= max_depth) return error.InvalidToken;
        self.depth += 1;
        defer self.depth -= 1;
        self.pos += 1;

        var obj = Value.Object.init(self.allocator);
        errdefer obj.deinit();

        try self.skipWhitespace();

        // Empty object
        if (self.pos < self.source.len and self.source[self.pos] == '}') {
            self.pos += 1;
            return .{ .object_value = obj };
        }

        while (true) {
            // Parse key
            try self.skipWhitespace();
            if (self.pos >= self.source.len) return error.UnexpectedEndOfInput;
            if (self.source[self.pos] != '"') return error.ExpectedQuote;

            const key_value = try self.parseString();
            const key = key_value.string_value;
            var key_owned = true;
            errdefer if (key_owned) self.allocator.free(key);

            try self.skipWhitespace();
            if (self.pos >= self.source.len or self.source[self.pos] != ':') {
                return error.ExpectedColon;
            }
            self.pos += 1;

            // Parse value
            const value = try self.parseValue();
            var value_owned = true;
            errdefer if (value_owned) value.deinit(self.allocator);
            try obj.putOwned(key, value);
            key_owned = false;
            value_owned = false;

            try self.skipWhitespace();
            if (self.pos >= self.source.len) return error.UnexpectedEndOfInput;

            if (self.source[self.pos] == '}') {
                self.pos += 1;
                return .{ .object_value = obj };
            }

            if (self.source[self.pos] != ',') return error.ExpectedComma;
            self.pos += 1;
            try self.skipWhitespace();

            // JSONC: Allow trailing comma
            if (self.pos < self.source.len and self.source[self.pos] == '}') {
                self.pos += 1;
                return .{ .object_value = obj };
            }
        }
    }

    fn skipWhitespace(self: *Parser) ParseError!void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
                self.pos += 1;
                continue;
            }
            // JSONC: Skip single-line comments (//)
            if (c == '/' and self.pos + 1 < self.source.len) {
                if (self.source[self.pos + 1] == '/') {
                    self.pos += 2;
                    while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                        self.pos += 1;
                    }
                    continue;
                }
                // JSONC: Skip block comments (/* */)
                if (self.source[self.pos + 1] == '*') {
                    self.pos += 2;
                    var closed = false;
                    while (self.pos + 1 < self.source.len) {
                        if (self.source[self.pos] == '*' and self.source[self.pos + 1] == '/') {
                            self.pos += 2;
                            closed = true;
                            break;
                        }
                        self.pos += 1;
                    }
                    if (!closed) return error.UnexpectedEndOfInput;
                    continue;
                }
            }
            break;
        }
    }
};

/// JSON Stringifier
pub const Stringifier = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8),
    indent_level: usize,
    pretty: bool,

    pub fn init(allocator: Allocator, pretty: bool) Stringifier {
        return .{
            .allocator = allocator,
            .buffer = .empty,
            .indent_level = 0,
            .pretty = pretty,
        };
    }

    pub fn deinit(self: *Stringifier) void {
        self.buffer.deinit(self.allocator);
    }

    pub fn stringify(self: *Stringifier, value: Value) ![]u8 {
        try self.stringifyValue(value);
        return self.buffer.toOwnedSlice(self.allocator);
    }

    fn stringifyValue(self: *Stringifier, value: Value) Allocator.Error!void {
        switch (value) {
            .null_value => try self.buffer.appendSlice(self.allocator, "null"),
            .bool_value => |b| try self.buffer.appendSlice(self.allocator, if (b) "true" else "false"),
            .number_value => |n| {
                if (std.math.isNan(n) or std.math.isInf(n)) {
                    try self.buffer.appendSlice(self.allocator, "null");
                } else {
                    var num_buf: [512]u8 = undefined;
                    if (std.fmt.bufPrint(&num_buf, "{d}", .{n})) |str| {
                        try self.buffer.appendSlice(self.allocator, str);
                    } else |_| {
                        const alloc_str = try std.fmt.allocPrint(self.allocator, "{d}", .{n});
                        defer self.allocator.free(alloc_str);
                        try self.buffer.appendSlice(self.allocator, alloc_str);
                    }
                }
            },
            .string_value => |s| try self.stringifyEscapedString(s),
            .array_value => |arr| try self.stringifyArray(arr),
            .object_value => |obj| try self.stringifyObject(obj),
        }
    }

    fn stringifyEscapedString(self: *Stringifier, s: []const u8) Allocator.Error!void {
        try self.buffer.append(self.allocator, '"');
        const Vec = @Vector(16, u8);
        const q_vec: Vec = @splat('"');
        const b_vec: Vec = @splat('\\');
        const ctrl_vec: Vec = @splat(0x20);
        var i: usize = 0;
        while (i < s.len) {
            const run_start = i;
            while (i + 16 <= s.len) {
                const chunk: Vec = s[i..][0..16].*;
                const mask = (chunk < ctrl_vec) | (chunk == q_vec) | (chunk == b_vec);
                const bits: u16 = @bitCast(mask);
                if (bits != 0) {
                    i += @ctz(bits);
                    break;
                }
                i += 16;
            }
            while (i < s.len and s[i] >= 0x20 and s[i] != '"' and s[i] != '\\') : (i += 1) {}
            if (i > run_start) try self.buffer.appendSlice(self.allocator, s[run_start..i]);
            if (i >= s.len) break;
            const ch = s[i];
            i += 1;
            switch (ch) {
                '"' => try self.buffer.appendSlice(self.allocator, "\\\""),
                '\\' => try self.buffer.appendSlice(self.allocator, "\\\\"),
                '\n' => try self.buffer.appendSlice(self.allocator, "\\n"),
                '\r' => try self.buffer.appendSlice(self.allocator, "\\r"),
                '\t' => try self.buffer.appendSlice(self.allocator, "\\t"),
                0x08 => try self.buffer.appendSlice(self.allocator, "\\b"),
                0x0C => try self.buffer.appendSlice(self.allocator, "\\f"),
                else => {
                    const hex = "0123456789abcdef";
                    const esc = [6]u8{ '\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 0x0F] };
                    try self.buffer.appendSlice(self.allocator, &esc);
                },
            }
        }
        try self.buffer.append(self.allocator, '"');
    }

    fn stringifyArray(self: *Stringifier, arr: []const Value) Allocator.Error!void {
        try self.buffer.append(self.allocator, '[');

        if (self.pretty and arr.len > 0) {
            self.indent_level += 1;
        }

        for (arr, 0..) |item, i| {
            if (i > 0) try self.buffer.append(self.allocator, ',');

            if (self.pretty) {
                try self.buffer.append(self.allocator, '\n');
                try self.writeIndent();
            }

            try self.stringifyValue(item);
        }

        if (self.pretty and arr.len > 0) {
            self.indent_level -= 1;
            try self.buffer.append(self.allocator, '\n');
            try self.writeIndent();
        }

        try self.buffer.append(self.allocator, ']');
    }

    fn stringifyObject(self: *Stringifier, obj: Value.Object) Allocator.Error!void {
        try self.buffer.append(self.allocator, '{');

        if (self.pretty and obj.map.count() > 0) {
            self.indent_level += 1;
        }

        var iter = obj.map.iterator();
        var first = true;

        while (iter.next()) |entry| {
            if (!first) try self.buffer.append(self.allocator, ',');
            first = false;

            if (self.pretty) {
                try self.buffer.append(self.allocator, '\n');
                try self.writeIndent();
            }

            try self.stringifyEscapedString(entry.key_ptr.*);
            try self.buffer.append(self.allocator, ':');

            if (self.pretty) try self.buffer.append(self.allocator, ' ');

            try self.stringifyValue(entry.value_ptr.*);
        }

        if (self.pretty and obj.map.count() > 0) {
            self.indent_level -= 1;
            try self.buffer.append(self.allocator, '\n');
            try self.writeIndent();
        }

        try self.buffer.append(self.allocator, '}');
    }

    fn writeIndent(self: *Stringifier) Allocator.Error!void {
        var i: usize = 0;
        while (i < self.indent_level) : (i += 1) {
            try self.buffer.appendSlice(self.allocator, "  ");
        }
    }
};

/// Convenience function to parse JSON string
pub fn parse(allocator: Allocator, source: []const u8) !Value {
    var parser = Parser.init(allocator, source);
    return try parser.parse();
}

/// Convenience function to stringify JSON value
pub fn stringify(allocator: Allocator, value: Value) ![]u8 {
    var stringifier = Stringifier.init(allocator, false);
    defer stringifier.deinit();
    return try stringifier.stringify(value);
}

/// Convenience function to stringify JSON value with pretty formatting
pub fn stringifyPretty(allocator: Allocator, value: Value) ![]u8 {
    var stringifier = Stringifier.init(allocator, true);
    defer stringifier.deinit();
    return try stringifier.stringify(value);
}

// ==================== Tests ====================

test "JSON - parse null" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "null");
    defer value.deinit(allocator);

    try testing.expect(value == .null_value);
}

test "JSON - parse bool" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value_true = try parse(allocator, "true");
    defer value_true.deinit(allocator);
    try testing.expect(value_true.bool_value == true);

    const value_false = try parse(allocator, "false");
    defer value_false.deinit(allocator);
    try testing.expect(value_false.bool_value == false);
}

test "JSON - parse number" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "42.5");
    defer value.deinit(allocator);

    try testing.expectEqual(@as(f64, 42.5), value.number_value);
}

test "JSON - parse string" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "\"hello world\"");
    defer value.deinit(allocator);

    try testing.expectEqualStrings("hello world", value.string_value);
}

test "JSON - parse array" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "[1, 2, 3]");
    defer value.deinit(allocator);

    try testing.expectEqual(@as(usize, 3), value.array_value.len);
    try testing.expectEqual(@as(f64, 1), value.array_value[0].number_value);
    try testing.expectEqual(@as(f64, 2), value.array_value[1].number_value);
    try testing.expectEqual(@as(f64, 3), value.array_value[2].number_value);
}

test "JSON - parse object" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "{\"name\": \"test\", \"age\": 30}");
    defer value.deinit(allocator);

    try testing.expect(value == .object_value);

    const name = value.object_value.get("name").?;
    try testing.expectEqualStrings("test", name.string_value);

    const age = value.object_value.get("age").?;
    try testing.expectEqual(@as(f64, 30), age.number_value);
}

test "JSON - stringify null" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result = try stringify(allocator, .null_value);
    defer allocator.free(result);

    try testing.expectEqualStrings("null", result);
}

test "JSON - stringify bool" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result_true = try stringify(allocator, .{ .bool_value = true });
    defer allocator.free(result_true);
    try testing.expectEqualStrings("true", result_true);

    const result_false = try stringify(allocator, .{ .bool_value = false });
    defer allocator.free(result_false);
    try testing.expectEqualStrings("false", result_false);
}

test "JSON - stringify number" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const result = try stringify(allocator, .{ .number_value = 42.5 });
    defer allocator.free(result);

    try testing.expectEqualStrings("42.5", result);
}

test "JSON - parse and stringify round-trip" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const original = "{\"name\":\"test\",\"value\":123}";
    const value = try parse(allocator, original);
    defer value.deinit(allocator);

    const result = try stringify(allocator, value);
    defer allocator.free(result);

    // Parse again to verify structure
    const reparsed = try parse(allocator, result);
    defer reparsed.deinit(allocator);

    try testing.expect(reparsed == .object_value);
}

// ==================== JSONC Tests ====================

test "JSONC - single-line comments" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator,
        \\{
        \\  // This is a comment
        \\  "name": "test"  // inline comment
        \\}
    );
    defer value.deinit(allocator);

    try testing.expect(value == .object_value);
    const name = value.object_value.get("name").?;
    try testing.expectEqualStrings("test", name.string_value);
}

test "JSONC - block comments" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator,
        \\{
        \\  /* This is a
        \\     multi-line comment */
        \\  "value": 42
        \\}
    );
    defer value.deinit(allocator);

    try testing.expect(value == .object_value);
    const val = value.object_value.get("value").?;
    try testing.expectEqual(@as(f64, 42), val.number_value);
}

test "JSONC - trailing comma in array" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator, "[1, 2, 3,]");
    defer value.deinit(allocator);

    try testing.expectEqual(@as(usize, 3), value.array_value.len);
}

test "JSONC - trailing comma in object" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator,
        \\{
        \\  "a": 1,
        \\  "b": 2,
        \\}
    );
    defer value.deinit(allocator);

    try testing.expect(value == .object_value);
    const a = value.object_value.get("a").?;
    try testing.expectEqual(@as(f64, 1), a.number_value);
}

test "JSONC - combined features" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const value = try parse(allocator,
        \\{
        \\  // Configuration file
        \\  "debug": true,  /* enable debug mode */
        \\  "values": [
        \\    1,
        \\    2,  // trailing comma ok
        \\  ],
        \\}
    );
    defer value.deinit(allocator);

    try testing.expect(value == .object_value);
    const debug = value.object_value.get("debug").?;
    try testing.expect(debug.bool_value == true);
}
