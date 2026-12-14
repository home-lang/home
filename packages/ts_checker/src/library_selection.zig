//! Captured library membership from the pinned declaration reference graph.
//! Option aliases and resolved filenames are distinct inputs: `es6` selects
//! lib.es2015.d.ts, while the convenience lib.es6.d.ts also references DOM.
const std = @import("std");
const file_names = @import("filename_case");
const source = @import("library_graph.zon");

pub const reference_version = source.reference_version;
pub const reference_commit = source.reference_commit;
pub const file_count = source.nodes.len;
const word_count = (file_count + 63) / 64;
const Words = [word_count]u64;
const File = struct { name: []const u8, closure: Words };
const Option = struct { name: []const u8, file_index: usize, compiler_option: bool };
const names: file_names.Context = .{ .case_sensitive = false };

const files = blk: {
    var result: [file_count]File = undefined;
    for (0..file_count) |index| {
        const row = source.nodes[index];
        var closure: Words = undefined;
        for (0..word_count) |word| closure[word] = row.closure[word];
        result[index] = .{ .name = row.file, .closure = closure };
    }
    break :blk result;
};

const options = blk: {
    var result: [source.options.len]Option = undefined;
    for (0..source.options.len) |index| {
        const row = source.options[index];
        result[index] = .{ .name = row.name, .file_index = row.file_index, .compiler_option = row.compiler_option };
    }
    break :blk result;
};

fn optionFile(name: []const u8) ?usize {
    for (options) |option| if (names.eql(option.name, name)) return option.file_index;
    return null;
}

/// Owned by value, allocation-free and independent of borrowed config slices.
/// An empty captured Program selection is authoritative, unlike an absent one.
pub const Selection = struct {
    words: Words = @splat(0),

    pub const empty: Selection = .{};
    pub const allowed_values = source.allowed_values;

    /// Command-line enums accept LibMap keys, unlike the file loader's
    /// broader name-or-filename lookup. Return the canonical key after the
    /// ordinary Unicode lowercase comparison used by option parsing.
    pub fn compilerOptionName(name: []const u8) ?[]const u8 {
        for (options) |option| {
            if (option.compiler_option and file_names.simpleLowerEql(option.name, name)) return option.name;
        }
        return null;
    }

    pub fn fileNameForOption(name: []const u8) ?[]const u8 {
        const index = optionFile(name) orelse return null;
        return files[index].name;
    }

    fn includeFile(self: *Selection, index: usize) void {
        for (&self.words, files[index].closure) |*word, included| word.* |= included;
    }

    /// The same option aliases and full canonical filenames as GetLibFileName.
    /// Invalid inputs leave the selection unchanged; option validation remains
    /// responsible for reporting them before checking.
    pub fn includeOption(self: *Selection, name: []const u8) bool {
        const index = optionFile(name) orelse return false;
        self.includeFile(index);
        return true;
    }

    /// A file the Program actually admitted. Add only that file: a declared
    /// dependency is not evidence that its source was successfully loaded.
    /// Default/convenience files need not be compilerOptions.lib names.
    pub fn includeResolvedFile(self: *Selection, name: []const u8) bool {
        for (files, 0..) |file, index| {
            if (!names.eql(file.name, name)) continue;
            self.words[index / 64] |= @as(u64, 1) << @intCast(index % 64);
            return true;
        }
        return false;
    }

    pub fn contains(self: Selection, name: []const u8) bool {
        const index = optionFile(name) orelse return false;
        return self.words[index / 64] & (@as(u64, 1) << @intCast(index % 64)) != 0;
    }

    pub fn merge(self: *Selection, other: Selection) void {
        for (&self.words, other.words) |*word, included| word.* |= included;
    }

    pub fn forTarget(tier: u16) ?Selection {
        const name: []const u8 = switch (tier) {
            5 => "es5",
            2015 => "es2015",
            2016 => "es2016",
            2017 => "es2017",
            2018 => "es2018",
            2019 => "es2019",
            2020 => "es2020",
            2021 => "es2021",
            2022 => "es2022",
            2023 => "es2023",
            2024 => "es2024",
            2025 => "es2025",
            std.math.maxInt(u16) => "esnext",
            else => return null,
        };
        var selected: Selection = .empty;
        std.debug.assert(selected.includeOption(name));
        return selected;
    }
};

test "library selection follows transitive fragments rather than year prefixes" {
    var selected: Selection = .empty;
    try std.testing.expect(selected.includeOption("ES2015.Iterable"));
    try std.testing.expect(selected.contains("es2015.symbol"));
    try std.testing.expect(!selected.contains("es2015.promise"));
    try std.testing.expect(!selected.contains("es2015.core"));
    try std.testing.expect(selected.includeOption("es2015.core"));
    try std.testing.expect(!selected.contains("es2015.promise"));
    try std.testing.expect(selected.includeOption("es2020.promise"));
    try std.testing.expect(!selected.contains("es2015.promise"));
    try std.testing.expect(selected.includeOption("es2015.promise"));
    try std.testing.expect(selected.contains("es2015.promise"));
}

test "library option aliases retain canonical filename policy" {
    try std.testing.expectEqualStrings("lib.es2015.d.ts", Selection.fileNameForOption("ES6").?);
    try std.testing.expect(Selection.fileNameForOption("lib.es6.d.ts") == null);
    var alias: Selection = .empty;
    try std.testing.expect(alias.includeOption("ES6"));
    try std.testing.expect(alias.contains("es2015.promise"));
    try std.testing.expect(!alias.contains("dom"));
    const before = alias;
    try std.testing.expect(!alias.includeOption("lib.es6.d.ts"));
    try std.testing.expectEqual(before, alias);
    try std.testing.expect(alias.includeResolvedFile("lib.es6.d.ts"));
    try std.testing.expect(!alias.contains("dom"));
    try std.testing.expect(alias.includeResolvedFile("lib.dom.d.ts"));
    try std.testing.expect(alias.contains("dom"));
    var legacy: Selection = .empty;
    try std.testing.expect(legacy.includeOption("ESNEXT.SYMBOL"));
    try std.testing.expect(legacy.contains("lib.es2019.symbol.d.ts"));
    try std.testing.expect(!legacy.contains("es2015.symbol"));
    var unicode: Selection = .empty;
    try std.testing.expect(unicode.includeOption("esnext.weaKref"));
    try std.testing.expect(unicode.contains("es2021.weakref"));
}

test "library selections capture default targets and merge resolved default files" {
    const old = Selection.forTarget(5).?;
    try std.testing.expect(!old.contains("es2015.promise"));
    var modern = Selection.forTarget(2020).?;
    try std.testing.expect(modern.contains("es2015.promise"));
    try std.testing.expect(modern.contains("es2015.symbol"));
    try std.testing.expect(!modern.contains("dom"));
    var browser: Selection = .empty;
    try std.testing.expect(browser.includeResolvedFile("lib.esnext.full.d.ts"));
    try std.testing.expect(!browser.contains("dom"));
    try std.testing.expect(!browser.contains("esnext.disposable"));
    try std.testing.expect(browser.includeResolvedFile("lib.dom.d.ts"));
    try std.testing.expect(browser.includeResolvedFile("lib.esnext.disposable.d.ts"));
    modern.merge(browser);
    try std.testing.expect(modern.contains("dom"));
    try std.testing.expect(modern.contains("esnext.disposable"));
    try std.testing.expect(Selection.forTarget(13) == null);
}

test "every option includes its own canonical file and rejects unknown inputs" {
    for (options) |option| {
        var selected: Selection = .empty;
        try std.testing.expect(selected.includeOption(option.name));
        try std.testing.expect(selected.contains(option.name));
        try std.testing.expect(selected.contains(files[option.file_index].name));
        const before = selected;
        try std.testing.expect(!selected.includeOption("unknown-lib"));
        try std.testing.expect(!selected.includeResolvedFile("unknown.d.ts"));
        try std.testing.expectEqual(before, selected);
    }
}

test "compiler library enum keys differ from loader filenames and use ordinary lowercase" {
    try std.testing.expectEqualStrings("es2015.iterable", Selection.compilerOptionName("ES2015.İTERABLE").?);
    try std.testing.expectEqualStrings("esnext.weakref", Selection.compilerOptionName("ESNEXT.WEAKREF").?);
    try std.testing.expect(Selection.compilerOptionName("lib.es5.d.ts") == null);
    try std.testing.expectEqualStrings("lib.es5.d.ts", Selection.fileNameForOption("lib.es5.d.ts").?);
    var count: usize = 0;
    for (options) |option| {
        if (option.compiler_option) {
            count += 1;
            try std.testing.expectEqualStrings(option.name, Selection.compilerOptionName(option.name).?);
        } else try std.testing.expect(Selection.compilerOptionName(option.name) == null);
    }
    try std.testing.expectEqual(@as(usize, 107), count);
}
