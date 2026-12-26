//! JSONC parser — JSON with `//` line comments, `/* */` block comments,
//! and trailing commas. The format `tsconfig.json` actually uses (and
//! that VS Code calls "JSON with Comments").
//!
//! Per TS_PARITY_PLAN §2.2 ("JSON parsing with comments and trailing
//! commas (`tsconfig.json` is JSON-with-comments)").
//!
//! Self-contained: no dependency on the main `packages/json/`. The
//! tsconfig schema sits on top of this in `tsconfig.zig`.
//!
//! Behavior intentionally mirrors `tsc`'s permissive parser:
//!
//!   - Trailing commas in arrays and objects are accepted.
//!   - Single-line `//` and multi-line `/* */` comments are stripped.
//!   - Bare keys are *not* allowed (must be quoted strings, per JSON).
//!   - All standard JSON escape sequences in strings.
//!   - Numbers: leading minus, decimal, exponent — same as JSON proper.
//!     `tsconfig.json` doesn't use NaN / Infinity, so we don't either.

const std = @import("std");

/// Byte and display position captured before parsing a JSONC token.
/// `line` is 1-based, while `column` is 0-based to match the parser's
/// diagnostics; terminal renderers add one to the column.
pub const SourceLocation = struct {
    pos: u32,
    line: u32,
    column: u32,
};

/// Half-open byte extent in the original JSONC source, before unescaping.
pub const Span = struct {
    start: u32,
    end: u32,
};

pub const Value = union(enum) {
    null_,
    bool_: bool,
    number: f64,
    string: []const u8,
    array: Array,
    object: Object,
    invalid: Invalid,

    pub const Array = struct {
        items: []Value,
        /// Parsed elements have one span each. Constructed values may omit it.
        spans: []const Span = &.{},
    };

    pub const Object = struct {
        location: ?SourceLocation = null,
        /// Keys and values held in parallel arrays. Order is preserved
        /// (matters for `extends` array order and for diagnostics).
        keys: [][]const u8,
        values: []Value,
        key_locations: []SourceLocation,
        value_locations: []SourceLocation,

        pub fn get(self: Object, key: []const u8) ?Value {
            for (self.keys, 0..) |k, i| {
                if (std.mem.eql(u8, k, key)) return self.values[i];
            }
            return null;
        }

        pub fn contains(self: Object, key: []const u8) bool {
            return self.get(key) != null;
        }

        pub fn keyLocation(self: Object, key: []const u8) ?SourceLocation {
            for (self.keys, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate, key)) return self.key_locations[i];
            }
            return null;
        }

        pub fn valueLocation(self: Object, key: []const u8) ?SourceLocation {
            for (self.keys, 0..) |candidate, i| {
                if (std.mem.eql(u8, candidate, key)) return self.value_locations[i];
            }
            return null;
        }
    };

    pub const Invalid = struct {
        pos: u32,
        line: u32,
        column: u32,
    };

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            else => null,
        };
    }

    pub fn asBool(self: Value) ?bool {
        return switch (self) {
            .bool_ => |b| b,
            else => null,
        };
    }

    pub fn asNumber(self: Value) ?f64 {
        return switch (self) {
            .number => |n| n,
            else => null,
        };
    }

    pub fn asArray(self: Value) ?[]Value {
        return switch (self) {
            .array => |a| a.items,
            else => null,
        };
    }

    pub fn arraySpan(self: Value, index: usize) ?Span {
        return switch (self) {
            .array => |a| if (index < a.items.len and index < a.spans.len) a.spans[index] else null,
            else => null,
        };
    }

    pub fn asObject(self: Value) ?Object {
        return switch (self) {
            .object => |o| o,
            else => null,
        };
    }
};

pub const ParseError = error{
    UnexpectedCharacter,
    UnexpectedEof,
    UnterminatedString,
    InvalidNumber,
    InvalidEscape,
    DuplicateKey,
    MaxDepthExceeded,
    OutOfMemory,
};

const MAX_NESTING_DEPTH: u32 = 128;

pub const Diagnostic = struct {
    pos: u32,
    line: u32,
    column: u32,
    message: []const u8,
};

const Parser = struct {
    arena: std.mem.Allocator,
    source: []const u8,
    pos: u32,
    line: u32,
    line_start: u32,
    depth: u32 = 0,
    unterminated_block_comment: bool = false,
    recover_incomplete_objects: bool = false,
    diags: *std.ArrayListUnmanaged(Diagnostic),
    diag_arena: std.mem.Allocator,
    gpa_for_diags: std.mem.Allocator,

    fn peek(self: *const Parser) u8 {
        if (self.pos >= self.source.len) return 0;
        return self.source[self.pos];
    }

    fn peekAt(self: *const Parser, offset: u32) u8 {
        const p = self.pos + offset;
        if (p >= self.source.len) return 0;
        return self.source[p];
    }

    fn advance(self: *Parser) u8 {
        if (self.pos >= self.source.len) return 0;
        const c = self.source[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.line_start = self.pos;
        } else if (c == '\r' and (self.pos >= self.source.len or self.source[self.pos] != '\n')) {
            self.line += 1;
            self.line_start = self.pos;
        }
        return c;
    }

    fn currentLocation(self: *const Parser) SourceLocation {
        return .{
            .pos = self.pos,
            .line = self.line,
            .column = self.pos - self.line_start,
        };
    }

    fn report(self: *Parser, message: []const u8) void {
        const owned = self.diag_arena.dupe(u8, message) catch return;
        self.diags.append(self.gpa_for_diags, .{
            .pos = self.pos,
            .line = self.line,
            .column = self.pos - self.line_start,
            .message = owned,
        }) catch {};
    }

    fn skipWhitespace(self: *Parser) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            switch (c) {
                ' ', '\t', '\r', '\n' => _ = self.advance(),
                '/' => {
                    if (self.peekAt(1) == '/') {
                        // Line comment (stops at LF or CR).
                        self.pos += 2;
                        while (self.pos < self.source.len and self.source[self.pos] != '\n' and self.source[self.pos] != '\r') self.pos += 1;
                    } else if (self.peekAt(1) == '*') {
                        // Block comment.
                        self.pos += 2;
                        var terminated = false;
                        while (self.pos + 1 < self.source.len) {
                            if (self.source[self.pos] == '*' and self.source[self.pos + 1] == '/') {
                                self.pos += 2;
                                terminated = true;
                                break;
                            }
                            _ = self.advance();
                        }
                        if (!terminated) {
                            while (self.pos < self.source.len) _ = self.advance();
                            self.unterminated_block_comment = true;
                            self.report("unterminated block comment");
                            return;
                        }
                    } else return;
                },
                else => return,
            }
        }
    }

    fn parseValue(self: *Parser) ParseError!Value {
        if (self.depth >= MAX_NESTING_DEPTH) {
            self.report("maximum JSON nesting depth exceeded");
            return error.MaxDepthExceeded;
        }
        self.depth += 1;
        defer self.depth -= 1;

        self.skipWhitespace();
        if (self.pos >= self.source.len) {
            self.report("unexpected EOF");
            return error.UnexpectedEof;
        }
        const c = self.source[self.pos];
        return switch (c) {
            '{' => try self.parseObject(),
            '[' => try self.parseArray(),
            '"' => Value{ .string = try self.parseString() },
            't' => if (self.startsWithKeyword("true")) try self.parseBool() else Value{ .invalid = self.parseInvalidValue() },
            'f' => if (self.startsWithKeyword("false")) try self.parseBool() else Value{ .invalid = self.parseInvalidValue() },
            'n' => if (self.startsWithKeyword("null")) try self.parseNull() else Value{ .invalid = self.parseInvalidValue() },
            '-', '0', '1', '2', '3', '4', '5', '6', '7', '8', '9' => Value{ .number = try self.parseNumber() },
            else => Value{ .invalid = self.parseInvalidValue() },
        };
    }

    fn startsWithKeyword(self: *const Parser, text: []const u8) bool {
        if (self.pos + text.len > self.source.len) return false;
        if (!std.mem.eql(u8, self.source[self.pos .. self.pos + text.len], text)) return false;
        if (self.pos + text.len < self.source.len) {
            const next_ch = self.source[self.pos + text.len];
            if (std.ascii.isAlphanumeric(next_ch) or next_ch == '_' or next_ch == '$') return false;
        }
        return true;
    }

    fn parseInvalidValue(self: *Parser) Value.Invalid {
        const start = Value.Invalid{
            .pos = self.pos,
            .line = self.line,
            .column = self.pos - self.line_start,
        };
        var depth: u32 = 0;
        var consumed_any = false;
        while (self.pos < self.source.len) {
            const c = self.peek();
            if (depth == 0 and (c == ',' or c == '}' or c == ']')) break;
            consumed_any = true;
            switch (c) {
                '"' => self.skipStringLiteral(),
                '\'' => self.skipSingleQuotedLiteral(),
                '/' => if (self.peekAt(1) == '/' or self.peekAt(1) == '*') {
                    self.skipWhitespace();
                } else {
                    _ = self.advance();
                },
                '(', '{', '[' => {
                    depth += 1;
                    _ = self.advance();
                },
                ')', '}', ']' => {
                    if (depth == 0) break;
                    depth -= 1;
                    _ = self.advance();
                },
                else => _ = self.advance(),
            }
        }
        if (!consumed_any and self.pos < self.source.len) _ = self.advance();
        return start;
    }

    fn skipStringLiteral(self: *Parser) void {
        if (self.peek() != '"') return;
        _ = self.advance();
        while (self.pos < self.source.len) {
            const c = self.advance();
            if (c == '\\') {
                _ = self.advance();
                continue;
            }
            if (c == '"') break;
        }
    }

    fn skipSingleQuotedLiteral(self: *Parser) void {
        if (self.peek() != '\'') return;
        _ = self.advance();
        while (self.pos < self.source.len) {
            const c = self.advance();
            if (c == '\\') {
                _ = self.advance();
                continue;
            }
            if (c == '\'') break;
        }
    }

    fn parseObject(self: *Parser) ParseError!Value {
        std.debug.assert(self.source[self.pos] == '{');
        const location = self.currentLocation();
        self.pos += 1;

        var keys: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer keys.deinit(self.arena);
        var values: std.ArrayListUnmanaged(Value) = .empty;
        errdefer values.deinit(self.arena);
        var key_locations: std.ArrayListUnmanaged(SourceLocation) = .empty;
        errdefer key_locations.deinit(self.arena);
        var value_locations: std.ArrayListUnmanaged(SourceLocation) = .empty;
        errdefer value_locations.deinit(self.arena);
        // Hash index switched on for large objects to avoid O(N^2) duplicate-key scans.
        var key_index: std.StringHashMapUnmanaged(usize) = .empty;
        defer key_index.deinit(self.gpa_for_diags);

        while (true) {
            self.skipWhitespace();
            if (self.pos >= self.source.len) {
                if (self.recover_incomplete_objects) {
                    self.report("'}' expected.");
                    break;
                }
                self.report("unterminated object");
                return error.UnexpectedEof;
            }
            if (self.source[self.pos] == '}') {
                self.pos += 1;
                break;
            }

            const key_location = self.currentLocation();
            const key = try self.parseString();
            // Duplicate-key check: strict JSON rejects with DuplicateKey, while
            // tsconfig recovery mode uses last-writer-wins (matching tsc).
            var dup_idx: ?usize = null;
            if (key_index.count() > 0) {
                if (key_index.get(key)) |idx| {
                    if (!self.recover_incomplete_objects) {
                        self.report("duplicate object key");
                        return error.DuplicateKey;
                    }
                    dup_idx = idx;
                }
            } else {
                for (keys.items, 0..) |existing, idx| {
                    if (std.mem.eql(u8, existing, key)) {
                        if (!self.recover_incomplete_objects) {
                            self.report("duplicate object key");
                            return error.DuplicateKey;
                        }
                        dup_idx = idx;
                        break;
                    }
                }
            }

            self.skipWhitespace();
            if (self.peek() != ':') {
                self.report("expected ':' after object key");
                return error.UnexpectedCharacter;
            }
            self.pos += 1;

            const value_start = self.currentLocation();
            self.skipWhitespace();
            const missing_value = self.recover_incomplete_objects and self.pos >= self.source.len;
            const value_location = if (missing_value) value_start else self.currentLocation();
            const v: Value = if (missing_value) blk: {
                const end = self.pos;
                const end_line = self.line;
                const end_line_start = self.line_start;
                self.pos = value_start.pos;
                self.line = value_start.line;
                self.line_start = value_start.pos - value_start.column;
                self.report("Expression expected.");
                self.pos = end;
                self.line = end_line;
                self.line_start = end_line_start;
                break :blk .{ .invalid = .{ .pos = end, .line = self.line, .column = end - self.line_start } };
            } else try self.parseValue();
            if (dup_idx) |idx| {
                values.items[idx] = v;
                key_locations.items[idx] = key_location;
                value_locations.items[idx] = value_location;
            } else {
                const new_idx = keys.items.len;
                try keys.append(self.arena, key);
                try values.append(self.arena, v);
                try key_locations.append(self.arena, key_location);
                try value_locations.append(self.arena, value_location);
                if (key_index.count() > 0) {
                    try key_index.put(self.gpa_for_diags, key, new_idx);
                } else if (keys.items.len == 16) {
                    try key_index.ensureTotalCapacity(self.gpa_for_diags, 32);
                    for (keys.items, 0..) |k, idx| {
                        try key_index.put(self.gpa_for_diags, k, idx);
                    }
                }
            }

            self.skipWhitespace();
            if (self.peek() == ',') {
                self.pos += 1;
                self.skipWhitespace();
                if (self.peek() == '}') {
                    // Trailing comma — accept per JSONC.
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (self.peek() == '}') {
                self.pos += 1;
                break;
            }
            if (self.pos >= self.source.len and self.recover_incomplete_objects) {
                self.report("'}' expected.");
                break;
            }
            if (self.peek() == '"') {
                self.report("',' expected.");
                continue;
            }
            self.report("expected ',' or '}' in object");
            return error.UnexpectedCharacter;
        }

        return Value{ .object = .{
            .location = location,
            .keys = try keys.toOwnedSlice(self.arena),
            .values = try values.toOwnedSlice(self.arena),
            .key_locations = try key_locations.toOwnedSlice(self.arena),
            .value_locations = try value_locations.toOwnedSlice(self.arena),
        } };
    }

    fn parseArray(self: *Parser) ParseError!Value {
        std.debug.assert(self.source[self.pos] == '[');
        self.pos += 1;

        var items: std.ArrayListUnmanaged(Value) = .empty;
        errdefer items.deinit(self.arena);
        var spans: std.ArrayListUnmanaged(Span) = .empty;
        errdefer spans.deinit(self.arena);

        while (true) {
            self.skipWhitespace();
            if (self.pos >= self.source.len) {
                self.report("unterminated array");
                return error.UnexpectedEof;
            }
            if (self.source[self.pos] == ']') {
                self.pos += 1;
                break;
            }
            const start = self.pos;
            const v = try self.parseValue();
            try items.append(self.arena, v);
            try spans.append(self.arena, .{ .start = start, .end = self.pos });
            self.skipWhitespace();
            if (self.peek() == ',') {
                self.pos += 1;
                self.skipWhitespace();
                if (self.peek() == ']') {
                    self.pos += 1;
                    break;
                }
                continue;
            }
            if (self.peek() == ']') {
                self.pos += 1;
                break;
            }
            self.report("expected ',' or ']' in array");
            return error.UnexpectedCharacter;
        }
        return Value{ .array = .{
            .items = try items.toOwnedSlice(self.arena),
            .spans = try spans.toOwnedSlice(self.arena),
        } };
    }

    fn parseString(self: *Parser) ParseError![]const u8 {
        self.skipWhitespace();
        if (self.peek() != '"') {
            self.report("expected '\"'");
            return error.UnexpectedCharacter;
        }
        self.pos += 1;
        const start = self.pos;

        var has_escape = false;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '"') {
                if (!has_escape) {
                    const slice = self.source[start..self.pos];
                    self.pos += 1;
                    // Borrow from source — JSONC strings without
                    // escapes alias the source.
                    return slice;
                }
                // Build the unescaped string.
                const slice = self.source[start..self.pos];
                self.pos += 1;
                return try unescape(self.arena, slice);
            }
            if (c == '\\') {
                has_escape = true;
                if (self.pos + 1 >= self.source.len) {
                    self.report("unterminated string at EOF");
                    return error.UnterminatedString;
                }
                self.pos += 2;
                continue;
            }
            if (c == '\n' or c == '\r') {
                self.report("unterminated string");
                return error.UnterminatedString;
            }
            self.pos += 1;
        }
        self.report("unterminated string at EOF");
        return error.UnterminatedString;
    }

    fn parseBool(self: *Parser) ParseError!Value {
        if (self.pos + 4 <= self.source.len and std.mem.eql(u8, self.source[self.pos .. self.pos + 4], "true")) {
            self.pos += 4;
            return Value{ .bool_ = true };
        }
        if (self.pos + 5 <= self.source.len and std.mem.eql(u8, self.source[self.pos .. self.pos + 5], "false")) {
            self.pos += 5;
            return Value{ .bool_ = false };
        }
        self.report("invalid boolean");
        return error.UnexpectedCharacter;
    }

    fn parseNull(self: *Parser) ParseError!Value {
        if (self.pos + 4 <= self.source.len and std.mem.eql(u8, self.source[self.pos .. self.pos + 4], "null")) {
            self.pos += 4;
            return Value{ .null_ = {} };
        }
        self.report("invalid null");
        return error.UnexpectedCharacter;
    }

    fn parseNumber(self: *Parser) ParseError!f64 {
        const start = self.pos;
        if (self.peek() == '-') self.pos += 1;
        // Integer part
        if (self.peek() == '0') {
            self.pos += 1;
        } else if (isDigit(self.peek())) {
            while (isDigit(self.peek())) self.pos += 1;
        } else {
            self.report("expected digit");
            return error.InvalidNumber;
        }
        // Fraction
        if (self.peek() == '.') {
            self.pos += 1;
            if (!isDigit(self.peek())) {
                self.report("digit expected after decimal point");
                return error.InvalidNumber;
            }
            while (isDigit(self.peek())) self.pos += 1;
        }
        // Exponent
        if (self.peek() == 'e' or self.peek() == 'E') {
            self.pos += 1;
            if (self.peek() == '+' or self.peek() == '-') self.pos += 1;
            if (!isDigit(self.peek())) {
                self.report("digit expected in exponent");
                return error.InvalidNumber;
            }
            while (isDigit(self.peek())) self.pos += 1;
        }
        const slice = self.source[start..self.pos];
        return std.fmt.parseFloat(f64, slice) catch error.InvalidNumber;
    }
};

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn parseHexCodeUnit(raw: []const u8) ParseError!u16 {
    if (raw.len < 4) return error.InvalidEscape;
    var unit: u16 = 0;
    for (raw[0..4]) |c| {
        const digit = std.fmt.charToDigit(c, 16) catch return error.InvalidEscape;
        unit = (unit << 4) | digit;
    }
    return unit;
}

fn unescape(arena: std.mem.Allocator, raw: []const u8) ParseError![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(arena);
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        if (c != '\\') {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= raw.len) return error.InvalidEscape;
        const esc = raw[i];
        i += 1;
        switch (esc) {
            '"' => try out.append(arena, '"'),
            '\\' => try out.append(arena, '\\'),
            '/' => try out.append(arena, '/'),
            'n' => try out.append(arena, '\n'),
            't' => try out.append(arena, '\t'),
            'r' => try out.append(arena, '\r'),
            'b' => try out.append(arena, 0x08),
            'f' => try out.append(arena, 0x0C),
            'u' => {
                var cp: u21 = try parseHexCodeUnit(raw[i..]);
                i += 4;
                // JSON escapes represent UTF16 code units. Combine adjacent
                // surrogate pairs; retain unpaired units in WTF8, as the
                // scanner does for JavaScript string values.
                if (std.unicode.utf16IsHighSurrogate(@intCast(cp)) and
                    i + 6 <= raw.len and raw[i] == '\\' and raw[i + 1] == 'u')
                {
                    const low = try parseHexCodeUnit(raw[i + 2 ..]);
                    if (std.unicode.utf16IsLowSurrogate(low)) {
                        cp = std.unicode.utf16DecodeSurrogatePair(&.{ @intCast(cp), low }) catch unreachable;
                        i += 6;
                    }
                }
                var buf: [4]u8 = undefined;
                const len = std.unicode.wtf8Encode(cp, &buf) catch return error.InvalidEscape;
                try out.appendSlice(arena, buf[0..len]);
            },
            else => return error.InvalidEscape,
        }
    }
    return try out.toOwnedSlice(arena);
}

/// Result of a parse, holding the value tree plus any diagnostics
/// collected along the way. The arena owns all allocations; drop the
/// arena to free everything.
pub const ParseResult = struct {
    value: Value,
    diagnostics: []const Diagnostic,
};

/// Parse a JSONC document. Allocates into `arena`; the returned value
/// borrows from `source` for non-escaped strings, and from `arena` for
/// everything else.
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    source: []const u8,
) ParseError!ParseResult {
    return parseWithRecovery(gpa, arena, source, false);
}

/// Config editing can temporarily leave an object/value unfinished. Retain
/// its parsed properties and diagnostics without changing strict JSON users.
pub fn parseConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8) ParseError!ParseResult {
    return parseWithRecovery(gpa, arena, source, true);
}

fn parseWithRecovery(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, recover: bool) ParseError!ParseResult {
    var diags: std.ArrayListUnmanaged(Diagnostic) = .empty;
    errdefer diags.deinit(gpa);

    const start_pos: u32 = if (source.len >= 3 and source[0] == 0xEF and source[1] == 0xBB and source[2] == 0xBF) 3 else 0;
    var p = Parser{
        .arena = arena,
        .source = source,
        .pos = start_pos,
        .line = 1,
        .line_start = start_pos,
        .diags = &diags,
        .diag_arena = arena,
        .gpa_for_diags = gpa,
        .recover_incomplete_objects = recover,
    };

    p.skipWhitespace();
    if (p.unterminated_block_comment) {
        p.report("Unterminated block comment.");
        return error.UnexpectedEof;
    }
    // TypeScript's JSON source parser represents an empty, whitespace-only,
    // or comment-only config as an empty object with no parse diagnostics.
    // `tsconfig.json` project discovery relies on that distinction: the file
    // exists and contributes default include/exclude semantics even though it
    // has no JSON expression.
    if (p.pos == source.len) {
        return .{
            .value = .{ .object = .{
                .keys = &.{},
                .values = &.{},
                .key_locations = &.{},
                .value_locations = &.{},
            } },
            .diagnostics = try diags.toOwnedSlice(gpa),
        };
    }
    const v = try p.parseValue();
    p.skipWhitespace();
    if (p.pos != source.len) {
        p.report("Unexpected token.");
        _ = p.parseInvalidValue();
        p.skipWhitespace();
    }
    return .{
        .value = v,
        .diagnostics = try diags.toOwnedSlice(gpa),
    };
}

// =============================================================================
// Tests
// =============================================================================

const t = std.testing;

fn parseString(source: []const u8, arena: std.mem.Allocator) !Value {
    const r = try parse(t.allocator, arena, source);
    defer t.allocator.free(r.diagnostics);
    return r.value;
}

test "jsonc: empty object" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString("{}", arena.allocator());
    try t.expectEqual(@as(usize, 0), v.asObject().?.keys.len);
}

test "jsonc: trivia-only documents are empty objects" {
    for ([_][]const u8{ "", " \t\r\n", "// Comment", "/* Comment */" }) |source| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const result = try parse(t.allocator, arena.allocator(), source);
        defer t.allocator.free(result.diagnostics);
        try t.expectEqual(@as(usize, 0), result.diagnostics.len);
        try t.expectEqual(@as(usize, 0), result.value.asObject().?.keys.len);
    }
}

test "jsonc: unterminated block comment is not an empty document" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.UnexpectedEof, parse(t.allocator, arena.allocator(), "/*"));
}

test "jsonc: simple object with strings and numbers" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{"name": "home", "version": 1.5}
    , arena.allocator());
    const o = v.asObject().?;
    try t.expectEqualStrings("home", o.get("name").?.asString().?);
    try t.expectApproxEqRel(@as(f64, 1.5), o.get("version").?.asNumber().?, 1e-9);
}

test "jsonc: Unicode escapes retain UTF16 code units and combine surrogate pairs" {
    const cases = .{
        .{ "\\ud801\\udc00", "\u{10400}" },
        .{ "\\uDBFF\\uDFFF", "\u{10ffff}" },
        .{ "\\ud800", "\xed\xa0\x80" },
        .{ "\\udc00", "\xed\xb0\x80" },
        .{ "\\ud800\\u0041", "\xed\xa0\x80A" },
        .{ "\\ud800A", "\xed\xa0\x80A" },
        .{ "\\udc00\\ud800", "\xed\xb0\x80\xed\xa0\x80" },
        .{ "\\ud800\\ud800\\udc00", "\xed\xa0\x80\u{10000}" },
    };
    inline for (cases) |case| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const source = "[\"" ++ case[0] ++ "\"]";
        const value = try parseString(source, arena.allocator());
        try t.expectEqualStrings(case[1], value.asArray().?[0].asString().?);
        const span = value.arraySpan(0) orelse return error.TestExpectedSome;
        try t.expectEqualStrings("\"" ++ case[0] ++ "\"", source[span.start..span.end]);
    }
}

test "jsonc: line comments are skipped" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\// header
        \\{ // intro
        \\  "a": 1, // trailing
        \\  "b": 2  // last
        \\}
    , arena.allocator());
    const o = v.asObject().?;
    try t.expectApproxEqRel(@as(f64, 1), o.get("a").?.asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, 2), o.get("b").?.asNumber().?, 1e-9);
}

test "jsonc: block comments are skipped" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{
        \\  /* multi
        \\     line */
        \\  "key": "value"
        \\}
    , arena.allocator());
    try t.expectEqualStrings("value", v.asObject().?.get("key").?.asString().?);
}

test "jsonc: trailing commas in objects and arrays" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{"a": 1, "b": [1, 2, 3,],}
    , arena.allocator());
    const arr = v.asObject().?.get("b").?.asArray().?;
    try t.expectEqual(@as(usize, 3), arr.len);
    try t.expectApproxEqRel(@as(f64, 1), arr[0].asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, 3), arr[2].asNumber().?, 1e-9);
}

test "jsonc: missing object comma reports and recovers the next property" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try parse(t.allocator, arena.allocator(),
        \\{
        \\  "a": 1
        \\  "b": 2
        \\}
    );
    defer t.allocator.free(r.diagnostics);
    try t.expectEqual(@as(usize, 1), r.diagnostics.len);
    try t.expectEqualStrings("',' expected.", r.diagnostics[0].message);
    try t.expectEqual(@as(u32, 3), r.diagnostics[0].line);
    try t.expectApproxEqRel(@as(f64, 2), r.value.asObject().?.get("b").?.asNumber().?, 1e-9);
}

test "jsonc: trailing top-level content records TS1012-shaped diagnostic" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const r = try parse(t.allocator, arena.allocator(), "{} {}");
    defer t.allocator.free(r.diagnostics);
    try t.expectEqual(@as(usize, 1), r.diagnostics.len);
    try t.expectEqual(@as(u32, 3), r.diagnostics[0].pos);
    try t.expectEqual(@as(u32, 1), r.diagnostics[0].line);
    try t.expectEqual(@as(u32, 3), r.diagnostics[0].column);
    try t.expectEqualStrings("Unexpected token.", r.diagnostics[0].message);
}

test "jsonc: nested objects" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{
        \\  "compilerOptions": { "strict": true, "target": "es2024" }
        \\}
    , arena.allocator());
    const co = v.asObject().?.get("compilerOptions").?.asObject().?;
    try t.expectEqual(@as(?bool, true), co.get("strict").?.asBool().?);
    try t.expectEqualStrings("es2024", co.get("target").?.asString().?);
}

test "jsonc: object properties retain key and value locations" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const source =
        \\{
        \\  "compilerOptions": {
        \\    // Removed in the TypeScript 7 option dialect.
        \\    "moduleResolution": "node10"
        \\  }
        \\}
    ;
    const v = try parseString(source, arena.allocator());
    const co = v.asObject().?.get("compilerOptions").?.asObject().?;
    try t.expectEqual(SourceLocation{
        .pos = @intCast(std.mem.indexOf(u8, source, "\"moduleResolution\"").?),
        .line = 4,
        .column = 4,
    }, co.keyLocation("moduleResolution").?);
    try t.expectEqual(SourceLocation{
        .pos = @intCast(std.mem.indexOf(u8, source, "\"node10\"").?),
        .line = 4,
        .column = 24,
    }, co.valueLocation("moduleResolution").?);
}

test "jsonc: arrays of strings (e.g. include / exclude)" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{ "include": ["src/**/*", "test/**/*"], "exclude": ["node_modules"] }
    , arena.allocator());
    const inc = v.asObject().?.get("include").?.asArray().?;
    try t.expectEqualStrings("src/**/*", inc[0].asString().?);
    try t.expectEqualStrings("test/**/*", inc[1].asString().?);
    const exc = v.asObject().?.get("exclude").?.asArray().?;
    try t.expectEqualStrings("node_modules", exc[0].asString().?);
}

test "jsonc: booleans and null" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{ "yes": true, "no": false, "nada": null }
    , arena.allocator());
    const o = v.asObject().?;
    try t.expectEqual(true, o.get("yes").?.asBool().?);
    try t.expectEqual(false, o.get("no").?.asBool().?);
    try t.expect(o.get("nada").? == .null_);
}

test "jsonc: string escapes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{ "msg": "line1\nline2\t\"quoted\"" }
    , arena.allocator());
    const s = v.asObject().?.get("msg").?.asString().?;
    try t.expectEqualStrings("line1\nline2\t\"quoted\"", s);
}

test "jsonc: unicode escapes" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{ "u": "é" }
    , arena.allocator());
    try t.expectEqualStrings("é", v.asObject().?.get("u").?.asString().?);
}

test "jsonc: numbers — integer / decimal / exponent / negative" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{ "i": 42, "f": 3.14, "e": 1e10, "n": -5, "ne": -1.5e-2 }
    , arena.allocator());
    const o = v.asObject().?;
    try t.expectApproxEqRel(@as(f64, 42), o.get("i").?.asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, 3.14), o.get("f").?.asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, 1e10), o.get("e").?.asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, -5), o.get("n").?.asNumber().?, 1e-9);
    try t.expectApproxEqRel(@as(f64, -1.5e-2), o.get("ne").?.asNumber().?, 1e-9);
}

test "jsonc: duplicate keys are rejected" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.DuplicateKey, parseString(
        \\{"a": 1, "a": 2}
    , arena.allocator()));
}

test "jsonc: unterminated string is an error" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectError(error.UnterminatedString, parseString(
        \\{"k": "oops
    , arena.allocator()));
}

test "jsonc: trailing content is reported and recovered" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{} {}
    , arena.allocator());
    try t.expectEqual(@as(usize, 0), v.asObject().?.keys.len);
}

test "jsonc: invalid property values recover as sentinel values" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{"a": undefined, "b": [function() {}, 1]}
    , arena.allocator());
    const root = v.asObject().?;
    try t.expect(root.get("a").? == .invalid);
    const arr = root.get("b").?.asArray().?;
    try t.expect(arr[0] == .invalid);
    try t.expectApproxEqRel(@as(f64, 1), arr[1].asNumber().?, 1e-9);
}

test "jsonc: real tsconfig fragment" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const v = try parseString(
        \\{
        \\  // minimal home tsconfig
        \\  "compilerOptions": {
        \\    "target": "es2024",
        \\    "module": "esnext",
        \\    "strict": true,
        \\    "skipLibCheck": true,
        \\    "paths": {
        \\      "@/*": ["src/*"]
        \\    }
        \\  },
        \\  "include": ["src/**/*"],
        \\  "exclude": ["node_modules", "dist"],
        \\}
    , arena.allocator());
    const root = v.asObject().?;
    const co = root.get("compilerOptions").?.asObject().?;
    try t.expectEqualStrings("es2024", co.get("target").?.asString().?);
    try t.expectEqual(true, co.get("strict").?.asBool().?);
    const paths = co.get("paths").?.asObject().?;
    const at_slash = paths.get("@/*").?.asArray().?;
    try t.expectEqualStrings("src/*", at_slash[0].asString().?);
}

test "jsonc: array spans retain escaped lexemes and ignore comment decoys" {
    inline for (.{
        .{ "{\n  \"files\": [\n    \"globals.d.ts\",\n    \"src/\\u0066oo.ts\",\n    \"src/Foo.ts\"\n  ]\n}", @as(u32, 39), @as(u32, 56), "\"src/\\u0066oo.ts\"" },
        .{ "{\n  \"files\": [\n    // \"src/foo.ts\" is only a comment\n    \"globals.d.ts\",\n    \"src/foo.ts\",\n    \"src/Foo.ts\"\n  ]\n}", @as(u32, 77), @as(u32, 89), "\"src/foo.ts\"" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const result = try parse(t.allocator, arena.allocator(), case[0]);
        defer t.allocator.free(result.diagnostics);
        try t.expectEqual(@as(usize, 0), result.diagnostics.len);
        const files = result.value.asObject().?.get("files").?;
        try t.expectEqual(@as(usize, 3), files.asArray().?.len);
        try t.expectEqualStrings("src/foo.ts", files.asArray().?[1].asString().?);
        const span = files.arraySpan(1) orelse return error.TestExpectedSome;
        try t.expectEqualDeep(Span{ .start = case[1], .end = case[2] }, span);
        try t.expectEqualStrings(case[3], case[0][span.start..span.end]);
        try t.expect(files.arraySpan(3) == null);
    }
}

test "jsonc: leading UTF-8 BOM is stripped with zero-based line 1 columns" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const res = try parseConfig(t.allocator, arena.allocator(), "\xEF\xBB\xBF{\"compilerOptions\":{\"strict\":true}}");
    defer t.allocator.free(res.diagnostics);
    try t.expectEqual(@as(usize, 0), res.diagnostics.len);
    const root = res.value.asObject().?;
    try t.expectEqual(@as(u32, 1), root.location.?.line);
    try t.expectEqual(@as(u32, 0), root.location.?.column);
    try t.expectEqual(true, root.get("compilerOptions").?.asObject().?.get("strict").?.asBool().?);
}
