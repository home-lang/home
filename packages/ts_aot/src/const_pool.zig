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

/// Precompiled `.rodata` RegExp descriptor (anchored fast-path + literal/wildcard bytecode).
pub const PrecompiledRegex = struct {
    id: RegexId,
    pattern: []u8,
    flags: RegexFlags,
    anchored_start: bool = false,
    anchored_end: bool = false,
    literal_prefix: []u8,
    /// Compact AOT bytecode ops (0x01=lit, 0x02=any, 0x03=digit, 0x04=word, 0x05=alt, 0xFF=match).
    bytecode: []u8,

    pub fn deinit(self: *PrecompiledRegex, allocator: std.mem.Allocator) void {
        allocator.free(self.pattern);
        allocator.free(self.literal_prefix);
        allocator.free(self.bytecode);
    }

    /// Execute the precompiled bytecode on an input slice (fast-path matcher for AOT regexes).
    pub fn testMatch(self: *const PrecompiledRegex, input: []const u8) bool {
        if (self.literal_prefix.len > 0) {
            if (self.anchored_start) {
                if (!startsWithCase(input, self.literal_prefix, self.flags.ignore_case)) return false;
            } else {
                if (findSubstringCase(input, self.literal_prefix, self.flags.ignore_case) == null) return false;
            }
        }
        if (self.anchored_start and self.anchored_end) {
            return matchAt(self.bytecode, input, 0, self.flags.ignore_case, true);
        }
        if (self.anchored_start) {
            return matchAt(self.bytecode, input, 0, self.flags.ignore_case, false);
        }
        for (0..input.len + 1) |pos| {
            if (matchAt(self.bytecode, input, pos, self.flags.ignore_case, self.anchored_end)) return true;
        }
        return false;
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
        try self.strings.append(self.allocator, .{
            .id = id,
            .bytes = owned,
            .hash = aot_rt.nanbox.fnv1a32(owned),
        });
        try self.str_dedup.put(owned, id);
        return id;
    }

    /// Compile a static `/pattern/flags` literal at build time into `.rodata` bytecode.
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

        var p = pattern;
        var anchored_start = false;
        var anchored_end = false;
        if (p.len > 0 and p[0] == '^') {
            anchored_start = true;
            p = p[1..];
        }
        if (p.len > 0 and p[p.len - 1] == '$' and (p.len < 2 or p[p.len - 2] != '\\')) {
            anchored_end = true;
            p = p[0 .. p.len - 1];
        }

        // Extract literal prefix for O(N) fast-path skip + emit compact bytecode.
        var prefix: std.ArrayListUnmanaged(u8) = .empty;
        errdefer prefix.deinit(self.allocator);
        var in_prefix = true;

        var bc: std.ArrayListUnmanaged(u8) = .empty;
        errdefer bc.deinit(self.allocator);

        var i: usize = 0;
        while (i < p.len) : (i += 1) {
            if (p[i] == '\\' and i + 1 < p.len) {
                i += 1;
                switch (p[i]) {
                    'd' => {
                        in_prefix = false;
                        try bc.append(self.allocator, 0x03);
                    },
                    'w' => {
                        in_prefix = false;
                        try bc.append(self.allocator, 0x04);
                    },
                    else => {
                        if (in_prefix) try prefix.append(self.allocator, p[i]);
                        try bc.append(self.allocator, 0x01);
                        try bc.append(self.allocator, p[i]);
                    },
                }
            } else if (p[i] == '.') {
                in_prefix = false;
                try bc.append(self.allocator, 0x02);
            } else {
                if (in_prefix) try prefix.append(self.allocator, p[i]);
                try bc.append(self.allocator, 0x01);
                try bc.append(self.allocator, p[i]);
            }
        }
        try bc.append(self.allocator, 0xFF);

        const id: RegexId = @intCast(self.regexes.items.len);
        try self.regexes.append(self.allocator, .{
            .id = id,
            .pattern = try self.allocator.dupe(u8, pattern),
            .flags = flags,
            .anchored_start = anchored_start,
            .anchored_end = anchored_end,
            .literal_prefix = try prefix.toOwnedSlice(self.allocator),
            .bytecode = try bc.toOwnedSlice(self.allocator),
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

fn matchAt(bc: []const u8, input: []const u8, start_pos: usize, icase: bool, must_end: bool) bool {
    var ip: usize = 0;
    var pos: usize = start_pos;
    while (ip < bc.len) {
        const op = bc[ip];
        ip += 1;
        switch (op) {
            0xFF => return if (must_end) pos == input.len else true,
            0x01 => {
                if (pos >= input.len or ip >= bc.len) return false;
                if (!charEq(input[pos], bc[ip], icase)) return false;
                ip += 1;
                pos += 1;
            },
            0x02 => {
                if (pos >= input.len or input[pos] == '\n') return false;
                pos += 1;
            },
            0x03 => {
                if (pos >= input.len or !std.ascii.isDigit(input[pos])) return false;
                pos += 1;
            },
            0x04 => {
                if (pos >= input.len) return false;
                const c = input[pos];
                if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
                pos += 1;
            },
            else => return false,
        }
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
}
