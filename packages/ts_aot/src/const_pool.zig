//! Build-Time Static String Pool, Constant Folding, & Ahead-of-Time RegExp Table (#1081, D017).
//!
//! Eliminates runtime string literal allocation, property-key hashing, and dynamic RegExp
//! parsing/cache bloat by deduplicating strings and precompiling static `/pattern/flags`
//! literals into read-only `.rodata` descriptors at build time.

const std = @import("std");
const aot_rt = @import("aot_rt");

pub const StringId = u32;
pub const RegexId = u32;

pub const InternedString = struct {
    id: StringId,
    bytes: []u8,
    hash: u32,
    rodata_offset: usize = 0,
};

pub const RegexFlags = packed struct(u8) {
    global: bool = false,
    ignore_case: bool = false,
    multiline: bool = false,
    dot_all: bool = false,
    unicode: bool = false,
    sticky: bool = false,
    _pad: u2 = 0,
};

/// Precompiled `.rodata` RegExp descriptor (linear-time O(N*M) Thompson NFA bytecode).
pub const PrecompiledRegex = struct {
    id: RegexId,
    pattern: []u8,
    flags: RegexFlags,
    anchored_start: bool = false,
    anchored_end: bool = false,
    literal_prefix: []u8,
    /// Compact AOT NFA bytecode:
    /// 0x01=LIT(u8), 0x02=ANY, 0x03=DIGIT(\d), 0x04=WORD(\w), 0x05=SPACE(\s),
    /// 0x06=CLASS(neg:u8, cnt:u8, [lo,hi]*cnt), 0x07=BOL(^), 0x08=EOL($),
    /// 0x09=WBOUND(\b), 0x0A=JMP(i16_le), 0x0B=SPLIT(i16_le),
    /// 0x13=NDIGIT(\D), 0x14=NWORD(\W), 0x15=NSPACE(\S), 0x19=NWBOUND(\B), 0xFF=MATCH.
    bytecode: []u8,

    pub fn deinit(self: *PrecompiledRegex, allocator: std.mem.Allocator) void {
        allocator.free(self.pattern);
        allocator.free(self.literal_prefix);
        allocator.free(self.bytecode);
    }

    /// Execute the precompiled Thompson NFA bytecode in guaranteed linear time O(N * M)
    /// (immune to catastrophic ReDoS backtracking).
    pub fn testMatch(self: *const PrecompiledRegex, input: []const u8) bool {
        const anchored_zero = self.flags.sticky or (self.anchored_start and !self.flags.multiline);
        if (self.literal_prefix.len > 0) {
            if (anchored_zero) {
                if (!startsWithCase(input, self.literal_prefix, self.flags.ignore_case)) return false;
            } else {
                if (findSubstringCase(input, self.literal_prefix, self.flags.ignore_case) == null) return false;
            }
        }
        return matchNfa(self.bytecode, input, self.flags, anchored_zero);
    }
};

const RxOp = struct {
    const LIT: u8 = 0x01;
    const ANY: u8 = 0x02;
    const DIGIT: u8 = 0x03;
    const WORD: u8 = 0x04;
    const SPACE: u8 = 0x05;
    const CLASS: u8 = 0x06;
    const BOL: u8 = 0x07;
    const EOL: u8 = 0x08;
    const WBOUND: u8 = 0x09;
    const JMP: u8 = 0x0A;
    const SPLIT: u8 = 0x0B;
    const NDIGIT: u8 = 0x13;
    const NWORD: u8 = 0x14;
    const NSPACE: u8 = 0x15;
    const NWBOUND: u8 = 0x19;
    const MATCH: u8 = 0xFF;
};

const RegexCompiler = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    bc: std.ArrayListUnmanaged(u8) = .empty,

    const MAX_DEPTH: u32 = 128;

    fn deinit(self: *RegexCompiler) void {
        self.bc.deinit(self.allocator);
    }

    fn emitI16(self: *RegexCompiler, val: i16) !void {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(i16, &bytes, val, .little);
        try self.bc.appendSlice(self.allocator, &bytes);
    }

    fn patchI16(self: *RegexCompiler, offset_pos: usize, target: usize) !void {
        const rel: i32 = @as(i32, @intCast(target)) - @as(i32, @intCast(offset_pos + 2));
        const val: i16 = std.math.cast(i16, rel) orelse return error.RegexTooLarge;
        std.mem.writeInt(i16, self.bc.items[offset_pos..][0..2], val, .little);
    }

    fn parseAlt(self: *RegexCompiler) anyerror!void {
        if (self.depth >= MAX_DEPTH) return error.RegexTooDeep;
        var jmps: std.ArrayListUnmanaged(usize) = .empty;
        defer jmps.deinit(self.allocator);

        var split_patch: ?usize = null;
        while (true) {
            const branch_start = self.bc.items.len;
            if (split_patch) |sp| {
                try self.patchI16(sp, branch_start);
                split_patch = null;
            }
            // Reserve a SPLIT if there is another `|` at this nesting level (we'll know after scanning, or insert).
            // Simpler: compile branch into a temporary buffer so we know if `|` follows!
            var sub = RegexCompiler{ .allocator = self.allocator, .src = self.src, .pos = self.pos, .depth = self.depth + 1 };
            defer sub.deinit();
            try sub.parseSeq();
            self.pos = sub.pos;

            if (self.pos < self.src.len and self.src[self.pos] == '|') {
                self.pos += 1;
                // Emit SPLIT -> next branch, then sub bytecode, then JMP -> end.
                try self.bc.append(self.allocator, RxOp.SPLIT);
                const sp = self.bc.items.len;
                try self.emitI16(0);
                try self.bc.appendSlice(self.allocator, sub.bc.items);
                try self.bc.append(self.allocator, RxOp.JMP);
                const jp = self.bc.items.len;
                try self.emitI16(0);
                try jmps.append(self.allocator, jp);
                split_patch = sp;
            } else {
                try self.bc.appendSlice(self.allocator, sub.bc.items);
                break;
            }
        }
        const end_pos = self.bc.items.len;
        for (jmps.items) |jp| try self.patchI16(jp, end_pos);
    }

    fn parseSeq(self: *RegexCompiler) anyerror!void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == '|' or c == ')') break;
            try self.parseQuant();
        }
    }

    fn parseQuant(self: *RegexCompiler) anyerror!void {
        // Compile one atom into a temp slice so quantifiers (*, +, ?, {m,n}) can wrap or repeat it cleanly.
        var atom = RegexCompiler{ .allocator = self.allocator, .src = self.src, .pos = self.pos, .depth = self.depth };
        defer atom.deinit();
        try atom.parseAtom();
        self.pos = atom.pos;
        if (atom.bc.items.len == 0) return;

        if (self.pos >= self.src.len) {
            try self.bc.appendSlice(self.allocator, atom.bc.items);
            return;
        }
        const q = self.src[self.pos];
        if (q == '*' or q == '+' or q == '?') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '?') self.pos += 1; // non-greedy modifier (same boolean match)
            switch (q) {
                '*' => {
                    // L0: SPLIT L_end; <atom>; JMP L0; L_end:
                    const l0 = self.bc.items.len;
                    try self.bc.append(self.allocator, RxOp.SPLIT);
                    const sp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.bc.appendSlice(self.allocator, atom.bc.items);
                    try self.bc.append(self.allocator, RxOp.JMP);
                    const jp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.patchI16(jp, l0);
                    try self.patchI16(sp, self.bc.items.len);
                },
                '+' => {
                    // L0: <atom>; SPLIT L_end; JMP L0; L_end:
                    const l0 = self.bc.items.len;
                    try self.bc.appendSlice(self.allocator, atom.bc.items);
                    try self.bc.append(self.allocator, RxOp.SPLIT);
                    const sp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.bc.append(self.allocator, RxOp.JMP);
                    const jp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.patchI16(jp, l0);
                    try self.patchI16(sp, self.bc.items.len);
                },
                '?' => {
                    // SPLIT L_end; <atom>; L_end:
                    try self.bc.append(self.allocator, RxOp.SPLIT);
                    const sp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.bc.appendSlice(self.allocator, atom.bc.items);
                    try self.patchI16(sp, self.bc.items.len);
                },
                else => unreachable,
            }
            return;
        }
        if (q == '{') {
            if (self.tryParseBraces()) |range| {
                if (self.pos < self.src.len and self.src[self.pos] == '?') self.pos += 1;
                if (range.min > 64) return error.RegexQuantifierTooLarge;
                if (range.max) |max_raw| {
                    if (max_raw < range.min) return error.InvalidRegexQuantifier;
                    if (max_raw > 64) return error.RegexQuantifierTooLarge;
                }
                const min_c = range.min;
                for (0..min_c) |_| {
                    try self.bc.appendSlice(self.allocator, atom.bc.items);
                }
                if (range.max) |max_raw| {
                    const max_c = max_raw;
                    if (max_c > min_c) {
                        for (0..(max_c - min_c)) |_| {
                            try self.bc.append(self.allocator, RxOp.SPLIT);
                            const sp = self.bc.items.len;
                            try self.emitI16(0);
                            try self.bc.appendSlice(self.allocator, atom.bc.items);
                            try self.patchI16(sp, self.bc.items.len);
                        }
                    }
                } else {
                    // Unbounded `{m,}`: append `*` loop after `min_c` required copies.
                    const l0 = self.bc.items.len;
                    try self.bc.append(self.allocator, RxOp.SPLIT);
                    const sp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.bc.appendSlice(self.allocator, atom.bc.items);
                    try self.bc.append(self.allocator, RxOp.JMP);
                    const jp = self.bc.items.len;
                    try self.emitI16(0);
                    try self.patchI16(jp, l0);
                    try self.patchI16(sp, self.bc.items.len);
                }
                return;
            }
        }
        try self.bc.appendSlice(self.allocator, atom.bc.items);
    }

    fn tryParseBraces(self: *RegexCompiler) ?struct { min: usize, max: ?usize } {
        const saved = self.pos;
        if (self.pos >= self.src.len or self.src[self.pos] != '{') return null;
        self.pos += 1;
        const m_start = self.pos;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
        if (self.pos == m_start or self.pos >= self.src.len) {
            self.pos = saved;
            return null;
        }
        const min_val = std.fmt.parseInt(usize, self.src[m_start..self.pos], 10) catch {
            self.pos = saved;
            return null;
        };
        if (self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min_val, .max = min_val };
        }
        if (self.src[self.pos] != ',') {
            self.pos = saved;
            return null;
        }
        self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '}') {
            self.pos += 1;
            return .{ .min = min_val, .max = null };
        }
        const n_start = self.pos;
        while (self.pos < self.src.len and std.ascii.isDigit(self.src[self.pos])) self.pos += 1;
        if (self.pos == n_start or self.pos >= self.src.len or self.src[self.pos] != '}') {
            self.pos = saved;
            return null;
        }
        const max_val = std.fmt.parseInt(usize, self.src[n_start..self.pos], 10) catch {
            self.pos = saved;
            return null;
        };
        self.pos += 1;
        return .{ .min = min_val, .max = max_val };
    }

    fn parseAtom(self: *RegexCompiler) anyerror!void {
        if (self.pos >= self.src.len) return;
        const c = self.src[self.pos];
        switch (c) {
            '^' => {
                self.pos += 1;
                try self.bc.append(self.allocator, RxOp.BOL);
            },
            '$' => {
                self.pos += 1;
                try self.bc.append(self.allocator, RxOp.EOL);
            },
            '.' => {
                self.pos += 1;
                try self.bc.append(self.allocator, RxOp.ANY);
            },
            '(' => {
                self.pos += 1;
                if (self.pos < self.src.len and self.src[self.pos] == '?') {
                    if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == ':') {
                        self.pos += 2;
                    } else if (self.pos + 1 < self.src.len and self.src[self.pos + 1] == '<' and
                        !(self.pos + 2 < self.src.len and (self.src[self.pos + 2] == '=' or self.src[self.pos + 2] == '!')))
                    {
                        // Named capture group `(?<name>...)`: skip `<name>` header and compile group body cleanly!
                        self.pos += 2;
                        while (self.pos < self.src.len and self.src[self.pos] != '>') : (self.pos += 1) {}
                        if (self.pos >= self.src.len) return error.InvalidRegexGroup;
                        self.pos += 1; // skip '>'
                    } else {
                        // Lookahead `(?=...)`/`(?!...)` or lookbehind `(?<=...)`/`(?<!...)`: fail closed instead of compiling as literals!
                        return error.UnsupportedRegexFeature;
                    }
                }
                self.depth += 1;
                defer self.depth -= 1;
                try self.parseAlt();
                if (self.pos >= self.src.len or self.src[self.pos] != ')') return error.InvalidRegexGroup;
                self.pos += 1;
            },
            '[' => try self.parseCharClass(),
            '\\' => {
                self.pos += 1;
                if (self.pos >= self.src.len) {
                    try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, '\\' });
                    return;
                }
                const esc = self.src[self.pos];
                self.pos += 1;
                switch (esc) {
                    'd' => try self.bc.append(self.allocator, RxOp.DIGIT),
                    'D' => try self.bc.append(self.allocator, RxOp.NDIGIT),
                    'w' => try self.bc.append(self.allocator, RxOp.WORD),
                    'W' => try self.bc.append(self.allocator, RxOp.NWORD),
                    's' => try self.bc.append(self.allocator, RxOp.SPACE),
                    'S' => try self.bc.append(self.allocator, RxOp.NSPACE),
                    'b' => try self.bc.append(self.allocator, RxOp.WBOUND),
                    'B' => try self.bc.append(self.allocator, RxOp.NWBOUND),
                    'n' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, '\n' }),
                    'r' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, '\r' }),
                    't' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, '\t' }),
                    'f' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, 0x0C }),
                    'v' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, 0x0B }),
                    '0' => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, 0 }),
                    '1'...'9' => return error.UnsupportedRegexFeature, // backreference cannot be compiled to Thompson NFA
                    'x' => {
                        if (self.pos + 2 <= self.src.len) {
                            if (std.fmt.parseInt(u8, self.src[self.pos .. self.pos + 2], 16)) |byte_v| {
                                self.pos += 2;
                                try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, byte_v });
                                return;
                            } else |_| {}
                        }
                        try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, 'x' });
                    },
                    'u' => {
                        if (self.pos + 4 <= self.src.len) {
                            if (std.fmt.parseInt(u21, self.src[self.pos .. self.pos + 4], 16)) |cp| {
                                self.pos += 4;
                                var ubuf: [4]u8 = undefined;
                                const ulen = std.unicode.utf8Encode(cp, &ubuf) catch 0;
                                for (ubuf[0..ulen]) |ub| {
                                    try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, ub });
                                }
                                return;
                            } else |_| {}
                        }
                        try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, 'u' });
                    },
                    else => try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, esc }),
                }
            },
            else => {
                // Decode full UTF-8 codepoint as one atomic unit so quantifiers like `é+`
                // repeat the entire multi-byte character instead of only its trailing byte.
                const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const avail = self.src.len - self.pos;
                const step: usize = if (seq_len <= avail) seq_len else 1;
                for (self.src[self.pos .. self.pos + step]) |b| {
                    try self.bc.appendSlice(self.allocator, &.{ RxOp.LIT, b });
                }
                self.pos += step;
            },
        }
    }

    fn decodeCharClassAtom(self: *RegexCompiler) ?u8 {
        if (self.pos >= self.src.len) return null;
        const ch = self.src[self.pos];
        self.pos += 1;
        if (ch != '\\' or self.pos >= self.src.len) return ch;
        const esc = self.src[self.pos];
        self.pos += 1;
        return switch (esc) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'f' => 0x0C,
            'v' => 0x0B,
            '0' => 0,
            'x' => blk: {
                if (self.pos + 2 <= self.src.len) {
                    if (std.fmt.parseInt(u8, self.src[self.pos .. self.pos + 2], 16)) |byte_v| {
                        self.pos += 2;
                        break :blk byte_v;
                    } else |_| {}
                }
                break :blk 'x';
            },
            'u' => blk: {
                if (self.pos + 4 <= self.src.len) {
                    if (std.fmt.parseInt(u16, self.src[self.pos .. self.pos + 4], 16)) |cp| {
                        self.pos += 4;
                        if (cp <= 0xFF) break :blk @intCast(cp);
                    } else |_| {}
                }
                break :blk 'u';
            },
            else => esc,
        };
    }

    fn parseCharClass(self: *RegexCompiler) !void {
        self.pos += 1; // skip '['
        var negated: u8 = 0;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            negated = 1;
            self.pos += 1;
        }
        var ranges: std.ArrayListUnmanaged([2]u8) = .empty;
        defer ranges.deinit(self.allocator);

        while (self.pos < self.src.len and self.src[self.pos] != ']') {
            if (self.src[self.pos] == '\\' and self.pos + 1 < self.src.len) {
                const next_c = self.src[self.pos + 1];
                const is_shorthand = switch (next_c) {
                    'd', 'D', 'w', 'W', 's', 'S' => true,
                    else => false,
                };
                if (is_shorthand) {
                    self.pos += 2;
                    switch (next_c) {
                        'd' => try ranges.append(self.allocator, .{ '0', '9' }),
                        'D' => {
                            try ranges.append(self.allocator, .{ 0, '0' - 1 });
                            try ranges.append(self.allocator, .{ '9' + 1, 255 });
                        },
                        'w' => {
                            try ranges.append(self.allocator, .{ '0', '9' });
                            try ranges.append(self.allocator, .{ 'A', 'Z' });
                            try ranges.append(self.allocator, .{ 'a', 'z' });
                            try ranges.append(self.allocator, .{ '_', '_' });
                        },
                        'W' => {
                            try ranges.append(self.allocator, .{ 0, '0' - 1 });
                            try ranges.append(self.allocator, .{ '9' + 1, 'A' - 1 });
                            try ranges.append(self.allocator, .{ 'Z' + 1, '_' - 1 });
                            try ranges.append(self.allocator, .{ '_' + 1, 'a' - 1 });
                            try ranges.append(self.allocator, .{ 'z' + 1, 255 });
                        },
                        's' => {
                            try ranges.append(self.allocator, .{ ' ', ' ' });
                            try ranges.append(self.allocator, .{ '\t', '\r' });
                        },
                        'S' => {
                            try ranges.append(self.allocator, .{ 0, '\t' - 1 });
                            try ranges.append(self.allocator, .{ '\r' + 1, ' ' - 1 });
                            try ranges.append(self.allocator, .{ ' ' + 1, 255 });
                        },
                        else => unreachable,
                    }
                    continue;
                }
            }
            const lo = self.decodeCharClassAtom() orelse break;
            if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
                self.pos += 1; // skip '-'
                const hi = self.decodeCharClassAtom() orelse return error.InvalidRegexCharClass;
                if (lo > hi) return error.InvalidRegexCharClass;
                try ranges.append(self.allocator, .{ lo, hi });
            } else {
                try ranges.append(self.allocator, .{ lo, lo });
            }
        }
        if (self.pos >= self.src.len or self.src[self.pos] != ']') return error.InvalidRegexCharClass;
        self.pos += 1;

        if (ranges.items.len > 127) return error.RegexClassTooLarge;
        const cnt: u8 = @intCast(ranges.items.len);
        try self.bc.appendSlice(self.allocator, &.{ RxOp.CLASS, negated, cnt });
        for (ranges.items[0..cnt]) |r| {
            try self.bc.appendSlice(self.allocator, &.{ r[0], r[1] });
        }
    }
};

pub const ConstPool = struct {
    allocator: std.mem.Allocator,
    strings: std.ArrayListUnmanaged(InternedString) = .empty,
    str_dedup: std.StringHashMap(StringId),
    regexes: std.ArrayListUnmanaged(PrecompiledRegex) = .empty,

    pub fn init(allocator: std.mem.Allocator) ConstPool {
        return .{
            .allocator = allocator,
            .str_dedup = std.StringHashMap(StringId).init(allocator),
        };
    }

    pub fn deinit(self: *ConstPool) void {
        for (self.strings.items) |s| self.allocator.free(s.bytes);
        self.strings.deinit(self.allocator);
        self.str_dedup.deinit();
        for (self.regexes.items) |*r| r.deinit(self.allocator);
        self.regexes.deinit(self.allocator);
    }

    /// Intern a string literal or property atom once across all modules in the program.
    pub fn internString(self: *ConstPool, bytes: []const u8) !StringId {
        if (self.str_dedup.get(bytes)) |existing| return existing;
        const id: StringId = @intCast(self.strings.items.len);
        const owned = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(owned);
        try self.str_dedup.ensureUnusedCapacity(1);
        try self.strings.append(self.allocator, .{
            .id = id,
            .bytes = owned,
            .hash = aot_rt.nanbox.fnv1a32(owned),
        });
        self.str_dedup.putAssumeCapacity(owned, id);
        return id;
    }

    /// Compile a static `/pattern/flags` literal at build time into linear-time `.rodata` NFA bytecode.
    pub fn compileRegex(self: *ConstPool, pattern: []const u8, flag_str: []const u8) !RegexId {
        var flags = RegexFlags{};
        for (flag_str) |c| switch (c) {
            'g' => flags.global = true,
            'i' => flags.ignore_case = true,
            'm' => flags.multiline = true,
            's' => flags.dot_all = true,
            'u' => flags.unicode = true,
            'y' => flags.sticky = true,
            else => {},
        };

        var compiler = RegexCompiler{ .allocator = self.allocator, .src = pattern };
        errdefer compiler.deinit();
        try compiler.parseAlt();
        if (compiler.pos != pattern.len) return error.InvalidRegexGroup;
        try compiler.bc.append(self.allocator, RxOp.MATCH);
        if (compiler.bc.items.len > 1024) return error.RegexTooLarge;

        // Determine top-level anchors & extract safe literal prefix (only when no top-level `|` alternation).
        var has_top_alt = false;
        var depth: usize = 0;
        var in_cc = false;
        var si: usize = 0;
        while (si < pattern.len) : (si += 1) {
            if (pattern[si] == '\\') {
                si += 1;
                continue;
            }
            if (in_cc) {
                if (pattern[si] == ']') in_cc = false;
                continue;
            }
            switch (pattern[si]) {
                '[' => in_cc = true,
                '(' => depth += 1,
                ')' => if (depth > 0) {
                    depth -= 1;
                },
                '|' => if (depth == 0) {
                    has_top_alt = true;
                },
                else => {},
            }
        }
        const anchored_start = !has_top_alt and pattern.len > 0 and pattern[0] == '^';
        const anchored_end = !has_top_alt and pattern.len > 0 and pattern[pattern.len - 1] == '$' and (pattern.len < 2 or pattern[pattern.len - 2] != '\\');

        var prefix: std.ArrayListUnmanaged(u8) = .empty;
        errdefer prefix.deinit(self.allocator);
        if (!has_top_alt) {
            var pi: usize = if (anchored_start) 1 else 0;
            while (pi < pattern.len) : (pi += 1) {
                const ch = pattern[pi];
                if (ch == '\\' or ch == '.' or ch == '[' or ch == '(' or ch == ')' or ch == '$' or ch == '^' or ch == '*' or ch == '+' or ch == '?' or ch == '{') break;
                // If followed by `?`, `*`, or `{0`, this char is optional — exclude it from required prefix!
                if (pi + 1 < pattern.len and (pattern[pi + 1] == '?' or pattern[pi + 1] == '*' or pattern[pi + 1] == '{')) break;
                try prefix.append(self.allocator, ch);
            }
        }

        const id: RegexId = @intCast(self.regexes.items.len);
        const pattern_dup = try self.allocator.dupe(u8, pattern);
        errdefer self.allocator.free(pattern_dup);
        const lit_prefix = try prefix.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(lit_prefix);
        const bc_owned = try compiler.bc.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(bc_owned);
        try self.regexes.append(self.allocator, .{
            .id = id,
            .pattern = pattern_dup,
            .flags = flags,
            .anchored_start = anchored_start,
            .anchored_end = anchored_end,
            .literal_prefix = lit_prefix,
            .bytecode = bc_owned,
        });
        return id;
    }

    /// Serialize the deduplicated `.rodata` string table (8-byte aligned, NUL-terminated).
    pub fn buildRodataBlob(self: *ConstPool) ![]u8 {
        var blob: std.ArrayListUnmanaged(u8) = .empty;
        errdefer blob.deinit(self.allocator);
        for (self.strings.items) |*s| {
            while (blob.items.len % 8 != 0) try blob.append(self.allocator, 0);
            s.rodata_offset = blob.items.len;
            try blob.appendSlice(self.allocator, s.bytes);
            try blob.append(self.allocator, 0);
        }
        while (blob.items.len % 8 != 0) try blob.append(self.allocator, 0);
        return blob.toOwnedSlice(self.allocator);
    }
};

fn charEq(a: u8, b: u8, icase: bool) bool {
    if (!icase) return a == b;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isSpaceChar(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0B or c == 0x0C;
}

fn startsWithCase(hay: []const u8, needle: []const u8, icase: bool) bool {
    if (needle.len > hay.len) return false;
    for (needle, 0..) |c, i| {
        if (!charEq(hay[i], c, icase)) return false;
    }
    return true;
}

fn findSubstringCase(hay: []const u8, needle: []const u8, icase: bool) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > hay.len) return null;
    for (0..hay.len - needle.len + 1) |i| {
        if (startsWithCase(hay[i..], needle, icase)) return i;
    }
    return null;
}

fn classMatches(bc: []const u8, pc: usize, ch: u8, icase: bool) struct { matched: bool, next_pc: usize } {
    if (pc + 2 >= bc.len) return .{ .matched = false, .next_pc = bc.len };
    const negated = bc[pc + 1] != 0;
    const cnt: usize = bc[pc + 2];
    const end_pc = @min(pc + 3 + cnt * 2, bc.len);
    const ch_lo = if (icase) std.ascii.toLower(ch) else ch;
    const ch_hi = if (icase) std.ascii.toUpper(ch) else ch;
    var hit = false;
    var off = pc + 3;
    while (off + 1 < end_pc) : (off += 2) {
        const lo = bc[off];
        const hi = bc[off + 1];
        if ((ch >= lo and ch <= hi) or (icase and ((ch_lo >= lo and ch_lo <= hi) or (ch_hi >= lo and ch_hi <= hi)))) {
            hit = true;
            break;
        }
    }
    return .{ .matched = if (negated) !hit else hit, .next_pc = end_pc };
}

fn addNfaState(
    bc: []const u8,
    input: []const u8,
    pos: usize,
    flags: RegexFlags,
    list: []u16,
    len: *usize,
    gen: []u32,
    cur_gen: u32,
    start_pc: usize,
) bool {
    var stack: [1024]usize = undefined;
    var sp: usize = 0;
    stack[0] = start_pc;
    sp = 1;

    while (sp > 0) {
        sp -= 1;
        const pc = stack[sp];
        if (pc >= bc.len or pc >= gen.len) continue;
        if (gen[pc] == cur_gen) continue;
        gen[pc] = cur_gen;

        const op = bc[pc];
        switch (op) {
            RxOp.MATCH => return true,
            RxOp.JMP => {
                if (pc + 3 <= bc.len) {
                    const rel = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                    const tgt: isize = @as(isize, @intCast(pc + 3)) + rel;
                    if (tgt >= 0 and sp < stack.len) {
                        stack[sp] = @intCast(tgt);
                        sp += 1;
                    }
                }
            },
            RxOp.SPLIT => {
                if (pc + 3 <= bc.len) {
                    const rel = std.mem.readInt(i16, bc[pc + 1 ..][0..2], .little);
                    const alt: isize = @as(isize, @intCast(pc + 3)) + rel;
                    if (alt >= 0 and sp < stack.len) {
                        stack[sp] = @intCast(alt);
                        sp += 1;
                    }
                    if (sp < stack.len) {
                        stack[sp] = pc + 3;
                        sp += 1;
                    }
                }
            },
            RxOp.BOL => {
                const ok = (pos == 0) or (flags.multiline and pos > 0 and input[pos - 1] == '\n');
                if (ok and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            RxOp.EOL => {
                const ok = (pos == input.len) or (flags.multiline and pos < input.len and input[pos] == '\n');
                if (ok and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            RxOp.WBOUND, RxOp.NWBOUND => {
                const prev_w = pos > 0 and isWordChar(input[pos - 1]);
                const cur_w = pos < input.len and isWordChar(input[pos]);
                const is_b = prev_w != cur_w;
                if ((if (op == RxOp.WBOUND) is_b else !is_b) and sp < stack.len) {
                    stack[sp] = pc + 1;
                    sp += 1;
                }
            },
            else => {
                if (len.* < list.len) {
                    list[len.*] = @intCast(pc);
                    len.* += 1;
                }
            },
        }
    }
    return false;
}

fn matchNfa(bc: []const u8, input: []const u8, flags: RegexFlags, anchored_only_zero: bool) bool {
    const MAX_STATES = 1024;
    if (bc.len == 0 or bc.len > MAX_STATES) return false;

    var cur_list: [MAX_STATES]u16 = undefined;
    var nxt_list: [MAX_STATES]u16 = undefined;
    var gen: [MAX_STATES]u32 = @splat(0);
    var cur_gen: u32 = 1;
    var cur_len: usize = 0;

    if (addNfaState(bc, input, 0, flags, &cur_list, &cur_len, gen[0..bc.len], cur_gen, 0)) return true;

    for (0..input.len) |pos| {
        const ch = input[pos];
        cur_gen +%= 1;
        if (cur_gen == 0) {
            @memset(gen[0..bc.len], 0);
            cur_gen = 1;
        }
        var nxt_len: usize = 0;

        for (cur_list[0..cur_len]) |pc_u16| {
            const pc: usize = pc_u16;
            const op = bc[pc];
            var matched = false;
            var next_pc: usize = pc + 1;
            switch (op) {
                RxOp.LIT => {
                    if (pc + 1 < bc.len) {
                        matched = charEq(ch, bc[pc + 1], flags.ignore_case);
                        next_pc = pc + 2;
                    }
                },
                RxOp.ANY => matched = flags.dot_all or (ch != '\n' and ch != '\r'),
                RxOp.DIGIT => matched = std.ascii.isDigit(ch),
                RxOp.NDIGIT => matched = !std.ascii.isDigit(ch),
                RxOp.WORD => matched = isWordChar(ch),
                RxOp.NWORD => matched = !isWordChar(ch),
                RxOp.SPACE => matched = isSpaceChar(ch),
                RxOp.NSPACE => matched = !isSpaceChar(ch),
                RxOp.CLASS => {
                    const r = classMatches(bc, pc, ch, flags.ignore_case);
                    matched = r.matched;
                    next_pc = r.next_pc;
                },
                else => {},
            }
            if (matched) {
                if (addNfaState(bc, input, pos + 1, flags, &nxt_list, &nxt_len, gen[0..bc.len], cur_gen, next_pc)) {
                    return true;
                }
            }
        }
        // Unanchored patterns may also begin a fresh match at `pos + 1` in the same linear pass!
        if (!anchored_only_zero) {
            if (addNfaState(bc, input, pos + 1, flags, &nxt_list, &nxt_len, gen[0..bc.len], cur_gen, 0)) {
                return true;
            }
        }
        @memcpy(cur_list[0..nxt_len], nxt_list[0..nxt_len]);
        cur_len = nxt_len;
        if (cur_len == 0 and anchored_only_zero) return false;
    }
    return false;
}

test "ConstPool deduplicates strings into .rodata and precompiles static RegExps (#1081)" {
    const testing = std.testing;
    var pool = ConstPool.init(testing.allocator);
    defer pool.deinit();

    const s1 = try pool.internString("hello world");
    const s2 = try pool.internString("hello world");
    const s3 = try pool.internString("length");
    try testing.expectEqual(s1, s2);
    try testing.expect(s1 != s3);

    const blob = try pool.buildRodataBlob();
    defer testing.allocator.free(blob);
    try testing.expectEqualStrings("hello world", blob[pool.strings.items[s1].rodata_offset .. pool.strings.items[s1].rodata_offset + 11]);

    const rx_id = try pool.compileRegex("^tool_\\d\\d$", "i");
    const rx = &pool.regexes.items[rx_id];
    try testing.expect(rx.testMatch("tool_42"));
    try testing.expect(rx.testMatch("TOOL_09"));
    try testing.expect(!rx.testMatch("tool_4"));
    try testing.expect(!rx.testMatch("prefix_tool_42"));

    // Quantifiers, character classes, alternation, shorthands, and s/m flags:
    const rx_email = try pool.compileRegex("^[a-z0-9._-]+@[a-z0-9.-]+\\.[a-z]{2,4}$", "i");
    try testing.expect(pool.regexes.items[rx_email].testMatch("Chris.Dev_1@Home-Lang.org"));

    // Case-insensitive range /[Z-a]/i must match Z/z/[/\/]/^/_/`/a/A, NOT 'b' or 'm'!
    const rx_za = try pool.compileRegex("^[Z-a]$", "i");
    try testing.expect(pool.regexes.items[rx_za].testMatch("Z"));
    try testing.expect(pool.regexes.items[rx_za].testMatch("a"));
    try testing.expect(pool.regexes.items[rx_za].testMatch("_"));
    try testing.expect(!pool.regexes.items[rx_za].testMatch("m"));

    // \D inside character class & sticky flag:
    const rx_nd = try pool.compileRegex("^[\\D]+$", "");
    try testing.expect(pool.regexes.items[rx_nd].testMatch("abc"));
    try testing.expect(!pool.regexes.items[rx_nd].testMatch("a1c"));

    const rx_sticky = try pool.compileRegex("foo", "y");
    try testing.expect(pool.regexes.items[rx_sticky].testMatch("foobar"));
    try testing.expect(!pool.regexes.items[rx_sticky].testMatch("barfoo"));

    // Quantifiers > 64 fail closed instead of silently clamping to 32.
    try testing.expectError(error.RegexQuantifierTooLarge, pool.compileRegex("a{100}", ""));
    try testing.expect(!pool.regexes.items[rx_email].testMatch("bad@a.c"));

    const rx_alt = try pool.compileRegex("\\b(cat|dog|fox)\\s+\\d+\\b", "");
    try testing.expect(pool.regexes.items[rx_alt].testMatch("the fox  99 jumps"));
    try testing.expect(!pool.regexes.items[rx_alt].testMatch("the fox99 jumps"));

    const rx_neg = try pool.compileRegex("^[^0-9]+$", "");
    try testing.expect(pool.regexes.items[rx_neg].testMatch("hello_world"));
    try testing.expect(!pool.regexes.items[rx_neg].testMatch("hello3world"));

    const rx_dotall = try pool.compileRegex("^a.+b$", "s");
    try testing.expect(pool.regexes.items[rx_dotall].testMatch("a\nb"));

    const rx_ml = try pool.compileRegex("^beta$", "m");
    try testing.expect(pool.regexes.items[rx_ml].testMatch("alpha\nbeta\ngamma"));

    // ReDoS stress check: linear-time NFA finishes `(a+)+b` on 40 'a's instantaneously!
    const rx_redos = try pool.compileRegex("^(a+)+b$", "");
    try testing.expect(!pool.regexes.items[rx_redos].testMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try testing.expect(pool.regexes.items[rx_redos].testMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"));
}
