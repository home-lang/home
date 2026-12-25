//! `.env` loading for the tool runtime.
//!
//! The grammar, precedence and expansion rules follow Bun's
//! `src/dotenv/env_loader.zig`. Values are published through libc's
//! environment before the engine starts, so `process.env`, native getters and
//! child processes observe the same variables.

const std = @import("std");

const g_io = std.Io.Threaded.global_single_threaded.io();

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

const max_file_bytes: usize = 64 * 1024 * 1024;
const whitespace_chars = "\t\x0B\x0C \xA0\n\r";

pub const Suffix = enum { development, production, @"test" };

pub const Options = struct {
    /// `--env-file` operands in command line order. Any entry, including an
    /// empty one, replaces the default files.
    files: []const []const u8 = &.{},
    /// `--no-env-file`, and package scripts: the script's own process loads
    /// its files, because the script may choose a different NODE_ENV.
    skip_default: bool = false,
    /// `home test` reads the test files whatever NODE_ENV says.
    is_test: bool = false,
};

fn isWhitespace(c: u8) bool {
    return std.mem.indexOfScalar(u8, whitespace_chars, c) != null;
}

pub const Map = struct {
    const Entry = struct { key: []const u8, value: []const u8 };

    arena: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn get(map: *const Map, key: []const u8) ?[]const u8 {
        return map.entries.items[map.index.get(key) orelse return null].value;
    }

    /// Existing keys keep their value.
    pub fn putDefault(map: *Map, key: []const u8, value: []const u8) !void {
        const slot = try map.index.getOrPut(map.arena, key);
        if (slot.found_existing) return;
        slot.value_ptr.* = map.entries.items.len;
        try map.entries.append(map.arena, .{ .key = key, .value = value });
    }

    /// Add one file. Variables that were already present win, while a later
    /// line of the same file overrides an earlier one.
    pub fn parse(map: *Map, source: []const u8) !void {
        const first = map.entries.items.len;
        var parser: Parser = .{ .arena = map.arena, .src = source };
        while (parser.pos < source.len) {
            const key = parser.parseKey(true) orelse {
                parser.skipLine();
                continue;
            };
            const value = try parser.parseValue();
            const slot = try map.index.getOrPut(map.arena, key);
            if (slot.found_existing) {
                if (slot.value_ptr.* >= first) map.entries.items[slot.value_ptr.*].value = value;
                continue;
            }
            slot.value_ptr.* = map.entries.items.len;
            try map.entries.append(map.arena, .{ .key = key, .value = value });
        }
        for (map.entries.items[first..]) |*entry| {
            if (try map.expand(entry.value)) |value| entry.value = value;
        }
    }

    fn expand(map: *const Map, value: []const u8) !?[]const u8 {
        if (value.len < 2) return null;
        // Right to left, so a default may itself hold an expanded reference.
        var pieces: std.ArrayListUnmanaged([]const u8) = .empty;
        var pos = value.len - 2;
        var last = value.len;
        while (true) : (pos -= 1) {
            if (value[pos] == '$') {
                if (pos > 0 and value[pos - 1] == '\\') {
                    try pieces.append(map.arena, value[pos..last]);
                    pos -= 1;
                } else {
                    var end = if (value[pos + 1] == '{') pos + 2 else pos + 1;
                    const key_start = end;
                    while (end < value.len and (std.ascii.isAlphanumeric(value[end]) or value[end] == '_')) end += 1;
                    const found = map.get(value[key_start..end]);
                    var default: []const u8 = "";
                    if (std.mem.startsWith(u8, value[end..], ":-")) {
                        end += 2;
                        const default_start = end;
                        while (end < value.len and value[end] != '}' and value[end] != '\\') end += 1;
                        default = value[default_start..end];
                    }
                    if (end < value.len and value[end] == '}') end += 1;
                    if (end < last) try pieces.append(map.arena, value[end..last]);
                    try pieces.append(map.arena, found orelse default);
                }
                last = pos;
            }
            if (pos == 0) break;
        }
        if (last == value.len) return null;
        if (last > 0) try pieces.append(map.arena, value[0..last]);
        std.mem.reverse([]const u8, pieces.items);
        return try std.mem.concat(map.arena, u8, pieces.items);
    }
};

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,

    fn skipLine(parser: *Parser) void {
        if (std.mem.indexOfAny(u8, parser.src[parser.pos..], "\n\r")) |i| {
            parser.pos += i + 1;
        } else {
            parser.pos = parser.src.len;
        }
    }

    fn skipWhitespace(parser: *Parser) void {
        while (parser.pos < parser.src.len and isWhitespace(parser.src[parser.pos])) parser.pos += 1;
    }

    fn parseKey(parser: *Parser, check_export: bool) ?[]const u8 {
        const src = parser.src;
        if (check_export) parser.skipWhitespace();
        const start = parser.pos;
        var end = start;
        while (end < src.len) : (end += 1) switch (src[end]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.' => {},
            else => break,
        };
        if (end < src.len and start < end) {
            parser.pos = end;
            parser.skipWhitespace();
            if (parser.pos < src.len) {
                if (check_export and end < parser.pos and std.mem.eql(u8, src[start..end], "export")) {
                    if (parser.parseKey(false)) |key| return key;
                }
                switch (src[parser.pos]) {
                    '=' => {
                        parser.pos += 1;
                        return src[start..end];
                    },
                    ':' => if (parser.pos + 1 < src.len and isWhitespace(src[parser.pos + 1])) {
                        parser.pos += 2;
                        return src[start..end];
                    },
                    else => {},
                }
            }
        }
        parser.pos = start;
        return null;
    }

    fn parseValue(parser: *Parser) ![]const u8 {
        const src = parser.src;
        const start = parser.pos;
        parser.skipWhitespace();
        if (parser.pos >= src.len) return "";
        switch (src[parser.pos]) {
            '`', '"', '\'' => |quote| if (try parser.parseQuoted(quote)) |value| return value,
            else => {},
        }
        const end = std.mem.indexOfAnyPos(u8, src, start, "#\r\n") orelse src.len;
        parser.pos = end;
        return std.mem.trim(u8, src[start..end], whitespace_chars);
    }

    /// The text between the quotes, or null when nothing closes them.
    fn parseQuoted(parser: *Parser, quote: u8) !?[]const u8 {
        const src = parser.src;
        const start = parser.pos;
        var end = start + 1;
        while (end < src.len) : (end += 1) {
            if (src[end] == '\\') {
                end += 1;
                continue;
            }
            if (src[end] != quote) continue;
            const close = end;
            parser.pos = close + 1;
            parser.skipWhitespace();
            if (parser.pos >= src.len or src[parser.pos] == '#' or
                std.mem.indexOfAny(u8, src[close + 1 .. parser.pos], "\n\r") != null)
            {
                return try parser.unescape(src[start + 1 .. close], quote);
            }
            parser.pos = start;
        }
        return null;
    }

    fn unescape(parser: *Parser, text: []const u8, quote: u8) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.ensureTotalCapacity(parser.arena, text.len);
        var i: usize = 0;
        while (i < text.len) switch (text[i]) {
            '\\' => if (quote == '"' and i + 1 < text.len) {
                switch (text[i + 1]) {
                    'n' => out.appendAssumeCapacity('\n'),
                    'r' => out.appendAssumeCapacity('\r'),
                    else => out.appendSliceAssumeCapacity(text[i..][0..2]),
                }
                i += 2;
            } else {
                out.appendAssumeCapacity('\\');
                i += 1;
            },
            '\r' => {
                i += 1;
                if (i >= text.len or text[i] != '\n') out.appendAssumeCapacity('\n');
            },
            else => |c| {
                out.appendAssumeCapacity(c);
                i += 1;
            },
        };
        return out.items;
    }
};

fn loadFile(map: *Map, path: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    // A directory or a pipe named `.env` is not an environment file.
    const stat = cwd.statFile(g_io, path, .{}) catch return;
    if (stat.kind != .file) return;
    const source = cwd.readFileAlloc(g_io, path, map.arena, .limited(max_file_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            std.debug.print("{s} error loading {s} file\n", .{ @errorName(err), path });
            return;
        },
    };
    try map.parse(source);
}

fn defaultSuffix(map: *const Map, is_test: bool) Suffix {
    if (is_test) return .@"test";
    const env = map.get("BUN_ENV") orelse map.get("NODE_ENV") orelse "";
    if (std.mem.eql(u8, env, "production")) return .production;
    if (std.mem.eql(u8, env, "test")) return .@"test";
    return .development;
}

pub fn load(allocator: std.mem.Allocator, options: Options) !void {
    if (options.files.len == 0 and options.skip_default) return;

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var map: Map = .{ .arena = arena_state.allocator() };

    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const pair = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        // libc may replace this storage once `setenv` starts below.
        const owned = try map.arena.dupe(u8, pair);
        try map.putDefault(owned[0..eq], owned[eq + 1 ..]);
    }
    const inherited = map.entries.items.len;

    if (options.files.len > 0) {
        // The last file of the last flag has the highest priority.
        var f = options.files.len;
        while (f > 0) : (f -= 1) {
            var paths = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, options.files[f - 1], " "), ',');
            while (paths.next()) |path| if (path.len > 0) try loadFile(&map, path);
        }
    } else {
        const suffix = @tagName(defaultSuffix(&map, options.is_test));
        const is_test = std.mem.eql(u8, suffix, "test");
        try loadFile(&map, try std.fmt.allocPrint(map.arena, ".env.{s}.local", .{suffix}));
        if (!is_test) try loadFile(&map, ".env.local");
        try loadFile(&map, try std.fmt.allocPrint(map.arena, ".env.{s}", .{suffix}));
        try loadFile(&map, ".env");
    }

    for (map.entries.items[inherited..]) |entry| {
        const key = try map.arena.dupeSentinel(u8, entry.key, 0);
        const value = try map.arena.dupeSentinel(u8, entry.value, 0);
        if (setenv(key, value, 0) != 0) return error.OutOfMemory;
    }
}

fn expectParsed(source: []const u8, key: []const u8, expected: ?[]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var map: Map = .{ .arena = arena_state.allocator() };
    try map.putDefault("HOST_VAR", "host");
    try map.parse(source);
    const actual = map.get(key);
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, actual orelse return error.TestExpectedValue);
    } else try std.testing.expect(actual == null);
}

test "dotenv keys, assignment forms and comments" {
    try expectParsed("A=1\nB = 2 # note\n", "B", "2");
    try expectParsed("FOO: foo\n", "FOO", "foo");
    try expectParsed("FOO:foo\n", "FOO", null);
    try expectParsed("export FOO = foo\n", "FOO", "foo");
    try expectParsed("export = foo\n", "export", "foo");
    try expectParsed("# A=1\nA=2\r\nC=3\r\n", "A", "2");
    try expectParsed("A=1\nA=2\n", "A", "2");
    try expectParsed("HOST_VAR=file\n", "HOST_VAR", "host");
    try expectParsed("EMPTY=\nNEXT=1\n", "NEXT", "1");
}

test "dotenv quoting" {
    try expectParsed("A=\"x # y\"\n", "A", "x # y");
    try expectParsed("A='l1\nl2'\n", "A", "l1\nl2");
    try expectParsed("A=\"l1\\nl2\"\n", "A", "l1\nl2");
    try expectParsed("A='l1\\nl2'\n", "A", "l1\\nl2");
    try expectParsed("A=\"open\n", "A", "\"open");
}

test "dotenv expansion" {
    try expectParsed("A=1\nB=$A-${A}\n", "B", "1-1");
    try expectParsed("B=${NOPE:-fallback}!\n", "B", "fallback!");
    try expectParsed("B=\\$A\nA=1\n", "B", "$A");
    try expectParsed("B=$HOST_VAR\n", "B", "host");
}
