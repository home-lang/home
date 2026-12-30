//! Comment- and formatting-preserving CST TOML value editor (RFC 0003 Wave 2).
//!
//! Edits `key = value` assignments in place while preserving leading comments,
//! blank lines, indentation, key-equals spacing, and inline `# trailing comments`.

const std = @import("std");

/// Find the index of an unquoted `#` comment start inside a TOML value tail.
fn findInlineCommentStart(tail: []const u8) ?usize {
    var in_double = false;
    var in_single = false;
    var escaped = false;
    for (tail, 0..) |ch, i| {
        if (in_double) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_double = false;
            }
        } else if (in_single) {
            if (ch == '\'') in_single = false;
        } else {
            if (ch == '"') {
                in_double = true;
            } else if (ch == '\'') {
                in_single = true;
            } else if (ch == '#') {
                return i;
            }
        }
    }
    return null;
}

/// Update `key` in `[section]` (or root table when `section == null`) to
/// `new_value_raw`, preserving all comments, blank lines, and unrelated lines.
/// If `key` does not exist in an existing section, inserts it cleanly at the
/// end of that section; if `[section]` does not exist, appends it at EOF.
pub fn setValueAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
    section: ?[]const u8,
    key: []const u8,
    new_value_raw: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var current_section: ?[]const u8 = null;
    var saw_target_section = (section == null);
    var replaced = false;
    var inserted = false;

    var pos: usize = 0;
    while (pos < source.len) {
        const nl = std.mem.indexOfScalarPos(u8, source, pos, '\n');
        const line_end = nl orelse source.len;
        const has_nl = (nl != null);
        const raw_line = source[pos..line_end];
        const line_no_cr = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
            raw_line[0 .. raw_line.len - 1]
        else
            raw_line;
        const crlf = (line_no_cr.len != raw_line.len);
        const trimmed = std.mem.trim(u8, line_no_cr, " \t");

        // Check section header `[foo.bar]`
        if (trimmed.len >= 2 and trimmed[0] == '[' and !std.mem.startsWith(u8, trimmed, "[[")) {
            if (std.mem.indexOfScalar(u8, trimmed, ']')) |close_idx| {
                // If we are leaving the target section without finding the key, insert it before this header.
                if (saw_target_section and !replaced and !inserted and sectionsEqual(current_section, section)) {
                    try out.appendSlice(allocator, key);
                    try out.appendSlice(allocator, " = ");
                    try out.appendSlice(allocator, new_value_raw);
                    try out.append(allocator, '\n');
                    inserted = true;
                }
                current_section = std.mem.trim(u8, trimmed[1..close_idx], " \t");
                if (sectionsEqual(current_section, section)) {
                    saw_target_section = true;
                }
                try out.appendSlice(allocator, raw_line);
                if (has_nl) try out.append(allocator, '\n');
                pos = if (has_nl) line_end + 1 else source.len;
                continue;
            }
        }

        // Check `key = value` inside matching section.
        if (!replaced and sectionsEqual(current_section, section) and trimmed.len > 0 and trimmed[0] != '#') {
            if (std.mem.indexOfScalar(u8, line_no_cr, '=')) |eq_idx| {
                const lhs = std.mem.trim(u8, line_no_cr[0..eq_idx], " \t");
                if (std.mem.eql(u8, lhs, key)) {
                    const after_eq = line_no_cr[eq_idx + 1 ..];
                    // Preserve whitespace right after `=`.
                    var ws_end: usize = 0;
                    while (ws_end < after_eq.len and (after_eq[ws_end] == ' ' or after_eq[ws_end] == '\t')) : (ws_end += 1) {}
                    const val_and_comment = after_eq[ws_end..];

                    try out.appendSlice(allocator, line_no_cr[0 .. eq_idx + 1]);
                    if (ws_end > 0) {
                        try out.appendSlice(allocator, after_eq[0..ws_end]);
                    } else {
                        try out.append(allocator, ' ');
                    }
                    try out.appendSlice(allocator, new_value_raw);

                    if (findInlineCommentStart(val_and_comment)) |c_idx| {
                        // Preserve whitespace between old value and `# comment`.
                        var pre_c = c_idx;
                        while (pre_c > 0 and (val_and_comment[pre_c - 1] == ' ' or val_and_comment[pre_c - 1] == '\t')) : (pre_c -= 1) {}
                        if (pre_c < c_idx) {
                            try out.appendSlice(allocator, val_and_comment[pre_c..]);
                        } else {
                            try out.append(allocator, ' ');
                            try out.appendSlice(allocator, val_and_comment[c_idx..]);
                        }
                    }

                    if (crlf) try out.append(allocator, '\r');
                    if (has_nl) try out.append(allocator, '\n');
                    replaced = true;
                    pos = if (has_nl) line_end + 1 else source.len;
                    continue;
                }
            }
        }

        try out.appendSlice(allocator, raw_line);
        if (has_nl) try out.append(allocator, '\n');
        pos = if (has_nl) line_end + 1 else source.len;
    }

    if (!replaced and !inserted) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }
        if (!saw_target_section) {
            if (section) |sec| {
                if (out.items.len > 0) try out.append(allocator, '\n');
                try out.append(allocator, '[');
                try out.appendSlice(allocator, sec);
                try out.appendSlice(allocator, "]\n");
            }
        }
        try out.appendSlice(allocator, key);
        try out.appendSlice(allocator, " = ");
        try out.appendSlice(allocator, new_value_raw);
        try out.append(allocator, '\n');
    }

    return out.toOwnedSlice(allocator);
}

fn sectionsEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

test "cst_edit: preserves leading comments, blank lines, and inline comments while editing TOML" {
    const alloc = std.testing.allocator;
    const original =
        \\# Project manifest
        \\[package]
        \\name = "demo" # keep this comment
        \\version = "0.1.0"
        \\
        \\[capabilities]
        \\net = false # sandbox default
        \\
    ;

    const edited1 = try setValueAlloc(alloc, original, "package", "name", "\"home-app\"");
    defer alloc.free(edited1);

    const expected1 =
        \\# Project manifest
        \\[package]
        \\name = "home-app" # keep this comment
        \\version = "0.1.0"
        \\
        \\[capabilities]
        \\net = false # sandbox default
        \\
    ;
    try std.testing.expectEqualStrings(expected1, edited1);

    // Insert missing key into existing section before next header
    const edited2 = try setValueAlloc(alloc, edited1, "package", "edition", "\"2026\"");
    defer alloc.free(edited2);
    try std.testing.expect(std.mem.indexOf(u8, edited2, "edition = \"2026\"\n[capabilities]") != null);

    // Append missing section cleanly
    const edited3 = try setValueAlloc(alloc, edited2, "lint", "pickier", "true");
    defer alloc.free(edited3);
    try std.testing.expect(std.mem.indexOf(u8, edited3, "[lint]\npickier = true\n") != null);
}
