const std = @import("std");

/// Regular expression engine for Home
pub const Regex = struct {
    allocator: std.mem.Allocator,
    pattern: []const u8,
    compiled: CompiledRegex,

    pub fn compile(allocator: std.mem.Allocator, pattern: []const u8) !*Regex {
        const regex = try allocator.create(Regex);
        errdefer allocator.destroy(regex);

        // Dupe pattern FIRST so CharClass slices borrow `owned_pattern` rather
        // than the caller's temporary slice (prevents UAF).
        const owned_pattern = try allocator.dupe(u8, pattern);
        errdefer allocator.free(owned_pattern);

        var compiled = try compilePattern(allocator, owned_pattern);
        errdefer compiled.deinit();

        regex.* = .{
            .allocator = allocator,
            .pattern = owned_pattern,
            .compiled = compiled,
        };

        return regex;
    }

    pub fn deinit(self: *Regex) void {
        self.allocator.free(self.pattern);
        self.compiled.deinit();
        self.allocator.destroy(self);
    }

    /// Test if pattern matches the entire string
    pub fn isMatch(self: *Regex, text: []const u8) bool {
        var matcher = Matcher.init(self.allocator, &self.compiled, text);
        defer matcher.deinit();

        return matcher.matches() catch false;
    }

    /// Find first match in text
    pub fn find(self: *Regex, text: []const u8) ?Match {
        var matcher = Matcher.init(self.allocator, &self.compiled, text);
        defer matcher.deinit();

        return matcher.findNext() catch null;
    }

    /// Find all matches in text
    pub fn findAll(self: *Regex, text: []const u8) ![]Match {
        var matcher = Matcher.init(self.allocator, &self.compiled, text);
        defer matcher.deinit();

        var matches = std.ArrayList(Match).init(self.allocator);
        errdefer matches.deinit();

        while (try matcher.findNext()) |match| {
            try matches.append(match);
        }

        return matches.toOwnedSlice();
    }

    /// Replace first match
    pub fn replace(self: *Regex, text: []const u8, replacement: []const u8) ![]u8 {
        if (self.find(text)) |match| {
            var result = std.ArrayList(u8).init(self.allocator);
            errdefer result.deinit();

            try result.appendSlice(text[0..match.start]);
            try result.appendSlice(replacement);
            try result.appendSlice(text[match.end..]);

            return result.toOwnedSlice();
        }

        return try self.allocator.dupe(u8, text);
    }

    /// Replace all matches
    pub fn replaceAll(self: *Regex, text: []const u8, replacement: []const u8) ![]u8 {
        const matches = try self.findAll(text);
        defer self.allocator.free(matches);

        if (matches.len == 0) {
            return try self.allocator.dupe(u8, text);
        }

        var result = std.ArrayList(u8).init(self.allocator);
        errdefer result.deinit();
        var last_end: usize = 0;

        for (matches) |match| {
            try result.appendSlice(text[last_end..match.start]);
            try result.appendSlice(replacement);
            last_end = match.end;
        }

        try result.appendSlice(text[last_end..]);

        return result.toOwnedSlice();
    }

    /// Split text by regex pattern
    pub fn split(self: *Regex, text: []const u8) ![][]const u8 {
        const matches = try self.findAll(text);
        defer self.allocator.free(matches);

        var parts = std.ArrayList([]const u8).init(self.allocator);
        errdefer parts.deinit();
        var last_end: usize = 0;

        for (matches) |match| {
            try parts.append(text[last_end..match.start]);
            last_end = match.end;
        }

        try parts.append(text[last_end..]);

        return parts.toOwnedSlice();
    }
};

pub const Match = struct {
    start: usize,
    end: usize,
    text: []const u8,
};

/// Compiled regular expression
const CompiledRegex = struct {
    allocator: std.mem.Allocator,
    instructions: []Instruction,

    pub fn deinit(self: *CompiledRegex) void {
        freeInstructions(self.allocator, self.instructions);
    }
};

fn freeAtom(allocator: std.mem.Allocator, atom: Atom) void {
    switch (atom) {
        .Group => |sub| freeInstructions(allocator, sub),
        else => {},
    }
}

fn freeInstructions(allocator: std.mem.Allocator, instructions: []Instruction) void {
    for (instructions) |inst| {
        switch (inst) {
            .Atom => |a| freeAtom(allocator, a),
            .Repeat => |r| freeAtom(allocator, r.atom),
            .Start, .End => {},
        }
    }
    allocator.free(instructions);
}

const Atom = union(enum) {
    Char: u8,
    AnyChar: void,
    CharClass: CharClass,
    Digit: void,
    Word: void,
    Space: void,
    Group: []Instruction,
};

/// Regex instructions (simplified NFA)
const Instruction = union(enum) {
    Atom: Atom,
    Start: void,
    End: void,
    Repeat: RepeatInfo,
};

const CharClass = struct {
    chars: []const u8,
    negated: bool,
};

const RepeatInfo = struct {
    min: usize,
    max: ?usize, // null = unbounded
    atom: Atom,
};

fn attachQuantifier(instructions: *std.ArrayList(Instruction), min: usize, max: ?usize) !void {
    if (instructions.items.len == 0) return error.InvalidQuantifier;
    const prev = instructions.pop().?;
    const atom = switch (prev) {
        .Atom => |a| a,
        else => return error.InvalidQuantifier,
    };
    try instructions.append(.{
        .Repeat = .{
            .min = min,
            .max = max,
            .atom = atom,
        },
    });
}

/// Pattern compiler (supports parenthesized subexpressions up to bounded nesting)
fn compilePattern(allocator: std.mem.Allocator, pattern: []const u8) !CompiledRegex {
    var pos: usize = 0;
    const instructions = try compileSubpattern(allocator, pattern, &pos, 0);
    if (pos != pattern.len) {
        freeInstructions(allocator, instructions);
        return error.UnmatchedParen;
    }
    return CompiledRegex{
        .allocator = allocator,
        .instructions = instructions,
    };
}

fn compileSubpattern(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    pos: *usize,
    depth: usize,
) anyerror![]Instruction {
    if (depth > 32) return error.PatternTooDeep;

    var instructions = std.ArrayList(Instruction).init(allocator);
    errdefer {
        for (instructions.items) |inst| {
            switch (inst) {
                .Atom => |a| freeAtom(allocator, a),
                .Repeat => |r| freeAtom(allocator, r.atom),
                .Start, .End => {},
            }
        }
        instructions.deinit();
    }

    var i: usize = pos.*;
    while (i < pattern.len) {
        const c = pattern[i];

        switch (c) {
            '(' => {
                i += 1;
                pos.* = i;
                const sub = try compileSubpattern(allocator, pattern, pos, depth + 1);
                errdefer freeInstructions(allocator, sub);
                i = pos.*;
                if (i >= pattern.len or pattern[i] != ')') {
                    return error.UnmatchedParen;
                }
                try instructions.append(.{ .Atom = .{ .Group = sub } });
            },
            ')' => {
                if (depth == 0) return error.UnmatchedParen;
                pos.* = i;
                return try instructions.toOwnedSlice();
            },
            '.' => try instructions.append(.{ .Atom = .AnyChar }),
            '^' => try instructions.append(.Start),
            '$' => try instructions.append(.End),
            '*' => try attachQuantifier(&instructions, 0, null),
            '+' => try attachQuantifier(&instructions, 1, null),
            '?' => try attachQuantifier(&instructions, 0, 1),
            '{' => {
                // Bounded quantifier {m}, {m,}, or {m,n}
                const brace_start = i + 1;
                var j = brace_start;
                while (j < pattern.len and pattern[j] != '}') : (j += 1) {}
                if (j >= pattern.len) {
                    try instructions.append(.{ .Atom = .{ .Char = '{' } });
                } else {
                    const spec = pattern[brace_start..j];
                    if (std.mem.indexOfScalar(u8, spec, ',')) |comma| {
                        const min = std.fmt.parseInt(usize, spec[0..comma], 10) catch return error.InvalidQuantifier;
                        const max_part = spec[comma + 1 ..];
                        const max: ?usize = if (max_part.len == 0)
                            null
                        else
                            std.fmt.parseInt(usize, max_part, 10) catch return error.InvalidQuantifier;
                        if (max) |m| {
                            if (m < min) return error.InvalidQuantifier;
                        }
                        try attachQuantifier(&instructions, min, max);
                    } else {
                        const exact = std.fmt.parseInt(usize, spec, 10) catch return error.InvalidQuantifier;
                        try attachQuantifier(&instructions, exact, exact);
                    }
                    i = j;
                }
            },
            '[' => {
                // Character class (supports ranges like a-z and escapes like \s)
                i += 1;
                const class_start = i;
                while (i < pattern.len and pattern[i] != ']') : (i += 1) {
                    if (pattern[i] == '\\' and i + 1 < pattern.len) i += 1;
                }
                if (i >= pattern.len) return error.UnterminatedCharClass;
                if (class_start == i) return error.EmptyCharClass;

                const negated = pattern[class_start] == '^';
                const chars_start = if (negated) class_start + 1 else class_start;

                try instructions.append(.{
                    .Atom = .{
                        .CharClass = .{
                            .chars = pattern[chars_start..i],
                            .negated = negated,
                        },
                    },
                });
            },
            '\\' => {
                // Escape sequence
                i += 1;
                if (i >= pattern.len) return error.InvalidEscape;
                const escaped = pattern[i];
                const atom: Atom = switch (escaped) {
                    'd' => .Digit,
                    'w' => .Word,
                    's' => .Space,
                    else => .{ .Char = escaped },
                };
                try instructions.append(.{ .Atom = atom });
            },
            else => {
                try instructions.append(.{ .Atom = .{ .Char = c } });
            },
        }

        i += 1;
    }

    pos.* = i;
    return try instructions.toOwnedSlice();
}

/// Pattern matcher with bounded backtracking budget + failure memoization to prevent ReDoS
const Matcher = struct {
    const MAX_STEPS: usize = 500_000;

    allocator: std.mem.Allocator,
    regex: *const CompiledRegex,
    text: []const u8,
    position: usize,
    steps: usize = 0,
    failed_states: std.AutoHashMap(u64, void),

    pub fn init(allocator: std.mem.Allocator, regex: *const CompiledRegex, text: []const u8) Matcher {
        return .{
            .allocator = allocator,
            .regex = regex,
            .text = text,
            .position = 0,
            .steps = 0,
            .failed_states = std.AutoHashMap(u64, void).init(allocator),
        };
    }

    pub fn deinit(self: *Matcher) void {
        self.failed_states.deinit();
    }

    pub fn matches(self: *Matcher) !bool {
        self.steps = 0;
        self.failed_states.clearRetainingCapacity();
        if (self.matchSeq(self.regex.instructions, 0, 0, true)) |end| {
            return end == self.text.len;
        }
        return false;
    }

    pub fn findNext(self: *Matcher) !?Match {
        while (self.position <= self.text.len) {
            self.steps = 0;
            self.failed_states.clearRetainingCapacity();
            if (self.matchSeq(self.regex.instructions, self.position, 0, true)) |end| {
                const match = Match{
                    .start = self.position,
                    .end = end,
                    .text = self.text[self.position..end],
                };
                // Always advance by at least 1 byte on zero-length matches so
                // `findAll` never loops infinitely.
                self.position = if (end > self.position) end else self.position + 1;
                return match;
            }
            self.position += 1;
        }
        return null;
    }

    fn matchSeq(self: *Matcher, instructions: []const Instruction, start: usize, start_inst: usize, memoize: bool) ?usize {
        if (self.steps >= MAX_STEPS) return null;
        self.steps += 1;

        var memo_key: u64 = 0;
        if (memoize) {
            memo_key = (@as(u64, @truncate(start)) << 32) ^ @as(u64, @truncate(start_inst));
            if (self.failed_states.contains(memo_key)) return null;
        }

        var pos = start;
        var inst_idx = start_inst;

        while (inst_idx < instructions.len) {
            if (self.steps >= MAX_STEPS) return null;
            const inst = instructions[inst_idx];

            switch (inst) {
                .Atom => |atom| {
                    if (!self.matchAtom(atom, &pos)) {
                        if (memoize) self.failed_states.put(memo_key, {}) catch {};
                        return null;
                    }
                },
                .Start => {
                    if (pos != 0) {
                        if (memoize) self.failed_states.put(memo_key, {}) catch {};
                        return null;
                    }
                },
                .End => {
                    if (pos != self.text.len) {
                        if (memoize) self.failed_states.put(memo_key, {}) catch {};
                        return null;
                    }
                },
                .Repeat => |repeat| {
                    // Greedy match recording match end positions (supports multi-byte groups).
                    const max = repeat.max orelse (self.text.len - pos + 1);
                    var positions = std.ArrayList(usize).init(self.allocator);
                    defer positions.deinit();
                    positions.append(pos) catch return null;

                    var cur_pos = pos;
                    var count: usize = 0;
                    while (count < max) {
                        var next_pos = cur_pos;
                        if (!self.matchAtom(repeat.atom, &next_pos)) break;
                        // Stop repeating zero-width group matches after reaching min
                        if (next_pos == cur_pos and count >= repeat.min) break;
                        cur_pos = next_pos;
                        count += 1;
                        positions.append(cur_pos) catch return null;
                    }
                    // Try longest match down to `repeat.min` so suffixes like `a*a` work.
                    var k = count;
                    while (k >= repeat.min) {
                        if (self.matchSeq(instructions, positions.items[k], inst_idx + 1, memoize)) |end_pos| {
                            return end_pos;
                        }
                        if (k == repeat.min) break;
                        k -= 1;
                    }
                    if (memoize) self.failed_states.put(memo_key, {}) catch {};
                    return null;
                },
            }

            inst_idx += 1;
        }

        return pos;
    }

    fn matchCharClass(class: CharClass, ch: u8) bool {
        var matched = false;
        var i: usize = 0;
        while (i < class.chars.len) {
            if (class.chars[i] == '\\' and i + 1 < class.chars.len) {
                const esc = class.chars[i + 1];
                const ok = switch (esc) {
                    'd' => std.ascii.isDigit(ch),
                    'w' => std.ascii.isAlphanumeric(ch) or ch == '_',
                    's' => std.ascii.isWhitespace(ch),
                    else => ch == esc,
                };
                if (ok) {
                    matched = true;
                    break;
                }
                i += 2;
                continue;
            }
            if (i + 2 < class.chars.len and class.chars[i + 1] == '-') {
                if (ch >= class.chars[i] and ch <= class.chars[i + 2]) {
                    matched = true;
                    break;
                }
                i += 3;
                continue;
            }
            if (ch == class.chars[i]) {
                matched = true;
                break;
            }
            i += 1;
        }
        return if (class.negated) !matched else matched;
    }

    fn matchAtom(self: *Matcher, atom: Atom, pos: *usize) bool {
        if (atom == .Group) {
            const sub = atom.Group;
            if (self.matchSeq(sub, pos.*, 0, false)) |end_pos| {
                pos.* = end_pos;
                return true;
            }
            return false;
        }
        if (pos.* >= self.text.len) return false;
        const ch = self.text[pos.*];
        const ok = switch (atom) {
            .Char => |expected| ch == expected,
            .AnyChar => ch != '\n',
            .Digit => std.ascii.isDigit(ch),
            .Word => std.ascii.isAlphanumeric(ch) or ch == '_',
            .Space => std.ascii.isWhitespace(ch),
            .CharClass => |class| matchCharClass(class, ch),
            .Group => unreachable,
        };
        if (!ok) return false;
        pos.* += 1;
        return true;
    }
};

/// Common regex patterns
pub const Patterns = struct {
    pub const EMAIL = "[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}";
    pub const URL = "https?://[a-zA-Z0-9.-]+\\.[a-zA-Z]{2,}(/[^\\s]*)?";
    pub const IPV4 = "\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}";
    pub const HEX_COLOR = "#[0-9a-fA-F]{6}";
    pub const DIGITS = "\\d+";
    pub const LETTERS = "[a-zA-Z]+";
    pub const ALPHANUMERIC = "[a-zA-Z0-9]+";
    pub const WHITESPACE = "\\s+";
};
