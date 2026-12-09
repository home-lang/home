//! Build-time ASI-safe JavaScript minifier for embedded Home runtime shims.
//!
//! Strips `//` line comments, `/* ... */` block comments, leading/trailing line
//! whitespace, and blank lines while preserving string literals, template
//! literals (including nested `${...}` expressions), regex literals, and
//! newlines between statements so JavaScript ASI semantics never change.
//!
//! Usage: minify-js <input-dir> <output-dir>

const std = @import("std");

const g_io = std.Io.Threaded.global_single_threaded.io();

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '_' or c == '$';
}

fn isRegexPrecedingKeyword(word: []const u8) bool {
    const keywords = [_][]const u8{
        "return", "case",   "throw", "typeof", "void",
        "delete", "in",     "of",    "new",    "instanceof",
        "await",  "yield",  "else",  "do",
    };
    for (keywords) |kw| {
        if (std.mem.eql(u8, word, kw)) return true;
    }
    return false;
}

fn canPrecedingAllowRegex(last_sig: u8, last_word: []const u8) bool {
    if (last_sig == 0) return true;
    if (isIdentChar(last_sig)) return isRegexPrecedingKeyword(last_word);
    return switch (last_sig) {
        ')', ']', '"', '\'', '`' => false,
        else => true,
    };
}

fn isNewlineDroppableAfter(c: u8) bool {
    return switch (c) {
        '{', ',', ';', '(', '[' => true,
        else => false,
    };
}

fn isSpaceDroppablePunct(c: u8) bool {
    return switch (c) {
        '(', ')', '{', '}', '[', ']', ';', ',', ':', '=', '?', '&', '|', '!', '~', '*', '%', '^', '<', '>' => true,
        else => false,
    };
}

fn minifyJs(allocator: std.mem.Allocator, src: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, src.len);

    var i: usize = 0;
    var at_line_start = true;
    var last_sig: u8 = 0;
    var word_buf: [32]u8 = undefined;
    var word_len: usize = 0;

    // Stack for nested `${ ... }` inside template literals: each entry tracks
    // the `{` nesting depth inside that template interpolation.
    var tpl_stack: [64]usize = undefined;
    var tpl_depth: usize = 0;

    while (i < src.len) {
        const c = src[i];

        // Skip leading spaces/tabs/CR at start of line
        if (at_line_start) {
            if (c == ' ' or c == '\t' or c == '\r') {
                i += 1;
                continue;
            }
            if (c == '\n') {
                i += 1;
                continue;
            }
        }

        // Line comment: // ...
        if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
            // Trim any trailing spaces/tabs before the newline we're about to emit
            while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                _ = out.pop();
            }
            if (i < src.len and src[i] == '\n') {
                i += 1;
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                    try out.append(allocator, '\n');
                }
                at_line_start = true;
            }
            continue;
        }

        // Block comment: /* ... */
        if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
            i += 2;
            var has_nl = false;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {
                if (src[i] == '\n') has_nl = true;
            }
            if (i + 1 < src.len) i += 2 else i = src.len;
            if (has_nl) {
                while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                    _ = out.pop();
                }
                if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
                    try out.append(allocator, '\n');
                }
                at_line_start = true;
            } else if (!at_line_start and out.items.len > 0) {
                const prev = out.items[out.items.len - 1];
                if (prev != ' ' and prev != '\t' and prev != '\n') {
                    try out.append(allocator, ' ');
                }
            }
            continue;
        }

        // Single or double quoted string literal
        if (c == '\'' or c == '"') {
            const quote = c;
            at_line_start = false;
            try out.append(allocator, c);
            i += 1;
            while (i < src.len) {
                const sc = src[i];
                try out.append(allocator, sc);
                i += 1;
                if (sc == '\\' and i < src.len) {
                    try out.append(allocator, src[i]);
                    i += 1;
                } else if (sc == quote) {
                    break;
                }
            }
            last_sig = quote;
            word_len = 0;
            continue;
        }

        // Template literal: ` ... ` (may switch into `${ ... }` JS expression)
        if (c == '`') {
            at_line_start = false;
            try out.append(allocator, '`');
            i += 1;
            while (i < src.len) {
                const tc = src[i];
                try out.append(allocator, tc);
                i += 1;
                if (tc == '\\' and i < src.len) {
                    try out.append(allocator, src[i]);
                    i += 1;
                } else if (tc == '`') {
                    last_sig = '`';
                    word_len = 0;
                    break;
                } else if (tc == '$' and i < src.len and src[i] == '{') {
                    try out.append(allocator, '{');
                    i += 1;
                    if (tpl_depth < tpl_stack.len) {
                        tpl_stack[tpl_depth] = 1;
                        tpl_depth += 1;
                    }
                    last_sig = '{';
                    word_len = 0;
                    break;
                }
            }
            continue;
        }

        // Closing `}` that resumes a template literal
        if (c == '}' and tpl_depth > 0) {
            at_line_start = false;
            try out.append(allocator, '}');
            i += 1;
            tpl_stack[tpl_depth - 1] -= 1;
            if (tpl_stack[tpl_depth - 1] == 0) {
                tpl_depth -= 1;
                // Resume scanning template literal content
                while (i < src.len) {
                    const tc = src[i];
                    try out.append(allocator, tc);
                    i += 1;
                    if (tc == '\\' and i < src.len) {
                        try out.append(allocator, src[i]);
                        i += 1;
                    } else if (tc == '`') {
                        last_sig = '`';
                        word_len = 0;
                        break;
                    } else if (tc == '$' and i < src.len and src[i] == '{') {
                        try out.append(allocator, '{');
                        i += 1;
                        if (tpl_depth < tpl_stack.len) {
                            tpl_stack[tpl_depth] = 1;
                            tpl_depth += 1;
                        }
                        last_sig = '{';
                        word_len = 0;
                        break;
                    }
                }
            } else {
                last_sig = '}';
                word_len = 0;
            }
            continue;
        }

        if (c == '{' and tpl_depth > 0) {
            tpl_stack[tpl_depth - 1] += 1;
        }

        // Regex literal: /pattern/flags
        if (c == '/' and canPrecedingAllowRegex(last_sig, word_buf[0..word_len])) {
            at_line_start = false;
            try out.append(allocator, '/');
            i += 1;
            var in_class = false;
            while (i < src.len) {
                const rc = src[i];
                try out.append(allocator, rc);
                i += 1;
                if (rc == '\\' and i < src.len) {
                    try out.append(allocator, src[i]);
                    i += 1;
                } else if (rc == '[') {
                    in_class = true;
                } else if (rc == ']') {
                    in_class = false;
                } else if (rc == '/' and !in_class) {
                    break;
                } else if (rc == '\n') {
                    // Unterminated (defensive fallback)
                    break;
                }
            }
            // Copy regex flags
            while (i < src.len and ((src[i] >= 'a' and src[i] <= 'z') or (src[i] >= 'A' and src[i] <= 'Z'))) {
                try out.append(allocator, src[i]);
                i += 1;
            }
            last_sig = ')'; // regex is an expression value, cannot be followed by another regex
            word_len = 0;
            continue;
        }

        // Newline: strip trailing spaces/tabs and collapse blank lines
        if (c == '\r') {
            i += 1;
            continue;
        }
        if (c == '\n') {
            while (out.items.len > 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
                _ = out.pop();
            }
            if (out.items.len > 0) {
                const prev = out.items[out.items.len - 1];
                if (prev != '\n' and !isNewlineDroppableAfter(prev)) {
                    try out.append(allocator, '\n');
                }
            }
            at_line_start = true;
            i += 1;
            continue;
        }

        // Collapse consecutive inline spaces/tabs and omit spaces around safe punctuators
        if (c == ' ' or c == '\t') {
            var j = i + 1;
            while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
            const next_ch: u8 = if (j < src.len) src[j] else '\n';
            const prev_ch: u8 = if (out.items.len > 0) out.items[out.items.len - 1] else '\n';
            if (prev_ch != ' ' and prev_ch != '\n' and next_ch != '\n' and next_ch != '\r' and
                !isSpaceDroppablePunct(prev_ch) and !isSpaceDroppablePunct(next_ch))
            {
                try out.append(allocator, ' ');
            }
            i = j;
            continue;
        }

        // Normal code byte
        at_line_start = false;
        try out.append(allocator, c);
        if (isIdentChar(c)) {
            if (!isIdentChar(last_sig)) word_len = 0;
            if (word_len < word_buf.len) {
                word_buf[word_len] = c;
                word_len += 1;
            }
        } else {
            word_len = 0;
        }
        last_sig = c;
        i += 1;
    }

    return out.toOwnedSlice(allocator);
}

fn writeFile(dir: std.Io.Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(g_io, name, .{ .truncate = true });
    defer file.close(g_io);
    try file.writeStreamingAll(g_io, data);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);

    if (args.len < 3) {
        std.debug.print("usage: minify-js <output-dir> <input-file.js>...\n", .{});
        std.process.exit(2);
    }
    const out_path = args[1];

    try std.Io.Dir.cwd().createDirPath(g_io, out_path);
    var out_dir = try std.Io.Dir.cwd().openDir(g_io, out_path, .{});
    defer out_dir.close(g_io);

    var index = std.ArrayList(u8).empty;
    defer index.deinit(allocator);
    try index.appendSlice(allocator, "// Auto-generated by packages/runtime/tools/minify_js.zig. Do not edit.\n");

    for (args[2..]) |in_file| {
        const name = std.fs.path.basename(in_file);
        if (!std.mem.endsWith(u8, name, ".js")) continue;
        const raw = try std.Io.Dir.cwd().readFileAlloc(g_io, in_file, allocator, std.Io.Limit.unlimited);
        defer allocator.free(raw);
        const min = try minifyJs(allocator, raw);
        defer allocator.free(min);
        try writeFile(out_dir, name, min);

        const stem = name[0 .. name.len - 3];
        try index.appendSlice(allocator, "pub const @\"");
        try index.appendSlice(allocator, stem);
        try index.appendSlice(allocator, "\" = @embedFile(\"");
        try index.appendSlice(allocator, name);
        try index.appendSlice(allocator, "\");\n");
    }

    try writeFile(out_dir, "minified_js.zig", index.items);
}
