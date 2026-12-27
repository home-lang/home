// Home Programming Language - Environment Variable Parser
// Parser for .env files and environment variable syntax

const std = @import("std");

pub const ParseError = error{
    UnterminatedString,
    UnterminatedVariable,
    InvalidSyntax,
    InvalidEscapeSequence,
} || std.mem.Allocator.Error;

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
};

// Parse a single line from .env file
pub fn parseLine(allocator: std.mem.Allocator, line: []const u8) ParseError!?Entry {
    // Trim whitespace
    const trimmed = std.mem.trim(u8, line, " \t\r\n");

    // Skip empty lines and comments
    if (trimmed.len == 0 or trimmed[0] == '#') {
        return null;
    }

    // Find '=' separator — non-empty, non-comment lines without '=' are invalid syntax
    const eq_pos = std.mem.indexOfScalar(u8, trimmed, '=') orelse return error.InvalidSyntax;

    var key = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
    // Support standard shell-style `export KEY=VALUE` syntax
    if (std.mem.startsWith(u8, key, "export ") or std.mem.startsWith(u8, key, "export\t")) {
        key = std.mem.trim(u8, key["export".len..], " \t");
    }
    if (key.len == 0) return error.InvalidSyntax;

    // Validate key: must start with ASCII letter or '_' and contain only [A-Za-z0-9_]
    if (std.ascii.isDigit(key[0])) return error.InvalidSyntax;
    for (key) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') {
            return error.InvalidSyntax;
        }
    }

    const value_raw = std.mem.trim(u8, trimmed[eq_pos + 1 ..], " \t");
    const value = try parseValue(allocator, value_raw);
    errdefer allocator.free(value);
    const owned_key = try allocator.dupe(u8, key);

    return Entry{
        .key = owned_key,
        .value = value,
    };
}

// Parse value with quote handling and escape sequences
fn parseValue(allocator: std.mem.Allocator, value: []const u8) ParseError![]const u8 {
    if (value.len == 0) {
        return try allocator.dupe(u8, "");
    }

    // Handle quoted strings
    if (value[0] == '"') {
        return try parseDoubleQuoted(allocator, value);
    } else if (value[0] == '\'') {
        return try parseSingleQuoted(allocator, value);
    }

    // Unquoted value: only treat `#` as an inline comment when preceded by whitespace
    // so `#` inside passwords/URLs/colors (`FOO=abc#123`) is not truncated.
    var idx: usize = 0;
    while (idx < value.len) : (idx += 1) {
        if (value[idx] == '#' and (idx == 0 or value[idx - 1] == ' ' or value[idx - 1] == '\t')) {
            const before_comment = std.mem.trimEnd(u8, value[0..idx], " \t");
            return try allocator.dupe(u8, before_comment);
        }
    }

    return try allocator.dupe(u8, value);
}

// Parse double-quoted string with escape sequences
fn parseDoubleQuoted(allocator: std.mem.Allocator, value: []const u8) ParseError![]const u8 {
    if (value.len < 2 or value[0] != '"') {
        return error.InvalidSyntax;
    }

    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    var i: usize = 1; // Skip opening quote
    var found_closing_quote = false;

    while (i < value.len) {
        if (value[i] == '"') {
            found_closing_quote = true;
            break;
        }

        if (value[i] == '\\' and i + 1 < value.len) {
            i += 1;
            const escaped: u8 = switch (value[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '\\' => '\\',
                '"' => '"',
                '\'' => '\'',
                else => return error.InvalidEscapeSequence,
            };
            try result.append(allocator, escaped);
        } else {
            try result.append(allocator, value[i]);
        }

        i += 1;
    }

    if (!found_closing_quote) {
        return error.UnterminatedString;
    }

    // Reject trailing non-comment garbage after closing quote
    const trailing = std.mem.trim(u8, value[i + 1 ..], " \t");
    if (trailing.len > 0 and trailing[0] != '#') {
        return error.InvalidSyntax;
    }

    return try result.toOwnedSlice(allocator);
}

// Parse single-quoted string (no escape sequences)
fn parseSingleQuoted(allocator: std.mem.Allocator, value: []const u8) ParseError![]const u8 {
    if (value.len < 2 or value[0] != '\'') {
        return error.InvalidSyntax;
    }

    const closing_pos = std.mem.indexOfScalarPos(u8, value, 1, '\'') orelse {
        return error.UnterminatedString;
    };

    const trailing = std.mem.trim(u8, value[closing_pos + 1 ..], " \t");
    if (trailing.len > 0 and trailing[0] != '#') {
        return error.InvalidSyntax;
    }

    return try allocator.dupe(u8, value[1..closing_pos]);
}

// Parse multi-line value
pub fn parseMultiLine(allocator: std.mem.Allocator, lines: []const []const u8) ParseError![]const u8 {
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);

    for (lines, 0..) |line, i| {
        if (i > 0) try result.append(allocator, '\n');
        try result.appendSlice(allocator, line);
    }

    return try result.toOwnedSlice(allocator);
}

// Parse entire .env file content
pub fn parseContent(allocator: std.mem.Allocator, content: []const u8) ParseError!std.StringHashMap([]const u8) {
    var map = std.StringHashMap([]const u8).init(allocator);
    errdefer {
        var iter = map.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        map.deinit();
    }

    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        if (try parseLine(allocator, line)) |entry| {
            if (map.getPtr(entry.key)) |old_value| {
                allocator.free(entry.key);
                allocator.free(old_value.*);
                old_value.* = entry.value;
            } else {
                errdefer allocator.free(entry.key);
                errdefer allocator.free(entry.value);
                try map.put(entry.key, entry.value);
            }
        }
    }

    return map;
}

pub fn deinitContent(allocator: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var iter = map.iterator();
    while (iter.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit();
}

// Validate variable name
pub fn isValidVarName(name: []const u8) bool {
    if (name.len == 0) return false;

    // First character must be letter or underscore
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') {
        return false;
    }

    // Rest can be alphanumeric or underscore
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') {
            return false;
        }
    }

    return true;
}

test "parser parse simple line" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "KEY=value");
    try testing.expect(entry != null);

    const e = entry.?;
    defer allocator.free(e.key);
    defer allocator.free(e.value);

    try testing.expectEqualStrings("KEY", e.key);
    try testing.expectEqualStrings("value", e.value);
}

test "parser parse quoted value" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "KEY=\"hello world\"");
    try testing.expect(entry != null);

    const e = entry.?;
    defer allocator.free(e.key);
    defer allocator.free(e.value);

    try testing.expectEqualStrings("KEY", e.key);
    try testing.expectEqualStrings("hello world", e.value);
}

test "parser parse with escape sequences" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "KEY=\"line1\\nline2\\ttab\"");
    try testing.expect(entry != null);

    const e = entry.?;
    defer allocator.free(e.key);
    defer allocator.free(e.value);

    try testing.expectEqualStrings("KEY", e.key);
    try testing.expectEqualStrings("line1\nline2\ttab", e.value);
}

test "parser skip comments" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "# This is a comment");
    try testing.expectEqual(@as(?Entry, null), entry);
}

test "parser skip empty lines" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "   ");
    try testing.expectEqual(@as(?Entry, null), entry);
}

test "parser inline comments" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "KEY=value # inline comment");
    try testing.expect(entry != null);

    const e = entry.?;
    defer allocator.free(e.key);
    defer allocator.free(e.value);

    try testing.expectEqualStrings("KEY", e.key);
    try testing.expectEqualStrings("value", e.value);
}

test "parser single quotes" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const entry = try parseLine(allocator, "KEY='single quoted'");
    try testing.expect(entry != null);

    const e = entry.?;
    defer allocator.free(e.key);
    defer allocator.free(e.value);

    try testing.expectEqualStrings("KEY", e.key);
    try testing.expectEqualStrings("single quoted", e.value);
}

test "parser validate var name" {
    const testing = std.testing;

    try testing.expect(isValidVarName("VALID_VAR"));
    try testing.expect(isValidVarName("_UNDERSCORE"));
    try testing.expect(isValidVarName("VAR123"));
    try testing.expect(!isValidVarName("123VAR"));
    try testing.expect(!isValidVarName("VAR-NAME"));
    try testing.expect(!isValidVarName(""));
}

test "parser parse content" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const content =
        \\# Comment line
        \\KEY1=value1
        \\KEY2="quoted value"
        \\
        \\KEY3=value3
    ;

    var map = try parseContent(allocator, content);
    defer deinitContent(allocator, &map);

    try testing.expectEqual(@as(usize, 3), map.count());
    try testing.expectEqualStrings("value1", map.get("KEY1").?);
    try testing.expectEqualStrings("quoted value", map.get("KEY2").?);
    try testing.expectEqualStrings("value3", map.get("KEY3").?);
}

fn parseContentForAllocationFailure(allocator: std.mem.Allocator) !void {
    var map = try parseContent(
        allocator,
        "KEY=first\nOTHER=value\nKEY=replacement\nQUOTED=\"line\\nvalue\"\n",
    );
    defer deinitContent(allocator, &map);

    try std.testing.expectEqual(@as(usize, 3), map.count());
    try std.testing.expectEqualStrings("replacement", map.get("KEY").?);
}

test "parser releases duplicate entries across every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        parseContentForAllocationFailure,
        .{},
    );
}
