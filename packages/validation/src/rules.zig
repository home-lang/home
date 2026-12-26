const std = @import("std");

/// Check if value is a valid integer
pub fn isInteger(value: []const u8) bool {
    if (value.len == 0) return false;

    var start: usize = 0;
    if (value[0] == '-' or value[0] == '+') {
        start = 1;
        if (value.len == 1) return false;
    }

    for (value[start..]) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

/// Check if value is a valid float
pub fn isFloat(value: []const u8) bool {
    if (value.len == 0) return false;

    var has_dot = false;
    var has_digit = false;
    var start: usize = 0;

    if (value[0] == '-' or value[0] == '+') {
        start = 1;
        if (value.len == 1) return false;
    }

    for (value[start..]) |c| {
        if (c == '.') {
            if (has_dot) return false;
            has_dot = true;
        } else if (c >= '0' and c <= '9') {
            has_digit = true;
        } else {
            return false;
        }
    }
    return has_digit;
}

/// Check if value is a valid boolean
pub fn isBoolean(value: []const u8) bool {
    return std.mem.eql(u8, value, "true") or
        std.mem.eql(u8, value, "false") or
        std.mem.eql(u8, value, "1") or
        std.mem.eql(u8, value, "0");
}

/// Check if value is a valid email (basic check)
pub fn isEmail(value: []const u8) bool {
    if (value.len < 3 or value.len > 254) return false;

    const at_pos = std.mem.indexOfScalar(u8, value, '@') orelse return false;
    if (at_pos == 0 or at_pos == value.len - 1) return false;
    // Reject multiple '@' signs.
    if (std.mem.indexOfScalarPos(u8, value, at_pos + 1, '@') != null) return false;

    const local = value[0..at_pos];
    if (local[0] == '.' or local[local.len - 1] == '.') return false;
    var prev_dot = false;
    for (local) |c| {
        if (!isValidEmailChar(c)) return false;
        if (c == '.') {
            if (prev_dot) return false;
            prev_dot = true;
        } else {
            prev_dot = false;
        }
    }

    const domain = value[at_pos + 1 ..];
    if (std.mem.indexOfScalar(u8, domain, '.') == null) return false;
    var labels = std.mem.splitScalar(u8, domain, '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63) return false;
        if (label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| {
            const ok = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
                (c >= '0' and c <= '9') or c == '-';
            if (!ok) return false;
        }
    }

    return true;
}

fn isValidEmailChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or
        (c >= 'A' and c <= 'Z') or
        (c >= '0' and c <= '9') or
        c == '.' or c == '_' or c == '-' or c == '+';
}

/// Check if value is a valid HTTP(S) URL
pub fn isUrl(value: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, value, "https://"))
        value["https://".len..]
    else if (std.mem.startsWith(u8, value, "http://"))
        value["http://".len..]
    else
        return false;

    if (rest.len == 0) return false;
    // Reject whitespace and control characters anywhere in the URL.
    for (rest) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    const auth_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..auth_end];
    if (authority.len == 0) return false;
    // Strip optional userinfo (`user@host`) and validate non-empty host.
    const host_port = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at|
        authority[at + 1 ..]
    else
        authority;
    if (host_port.len == 0) return false;
    if (host_port[0] == '[') {
        const close = std.mem.indexOfScalar(u8, host_port, ']') orelse return false;
        return close > 1;
    }
    const host = if (std.mem.indexOfScalar(u8, host_port, ':')) |colon| blk: {
        const port_str = host_port[colon + 1 ..];
        if (port_str.len == 0) return false;
        _ = std.fmt.parseInt(u16, port_str, 10) catch return false;
        break :blk host_port[0..colon];
    } else host_port;
    return host.len > 0 and host[0] != '.' and host[host.len - 1] != '.';
}

/// Check if value contains only alphabetic characters
pub fn isAlpha(value: []const u8) bool {
    for (value) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z'))) {
            return false;
        }
    }
    return value.len > 0;
}

/// Check if value contains only alphanumeric characters
pub fn isAlphanumeric(value: []const u8) bool {
    for (value) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9'))) {
            return false;
        }
    }
    return value.len > 0;
}

/// Check if value contains only numeric characters
pub fn isNumeric(value: []const u8) bool {
    for (value) |c| {
        if (c < '0' or c > '9') return false;
    }
    return value.len > 0;
}

/// Check if numeric value is at least min
pub fn minValue(value: []const u8, min: usize) bool {
    const num = std.fmt.parseInt(i64, value, 10) catch return false;
    return num >= @as(i64, @intCast(min));
}

/// Check if numeric value is at most max
pub fn maxValue(value: []const u8, max: usize) bool {
    const num = std.fmt.parseInt(i64, value, 10) catch return false;
    return num <= @as(i64, @intCast(max));
}

/// Check if numeric value is between min and max
pub fn between(value: []const u8, min: usize, max: usize) bool {
    const num = std.fmt.parseInt(i64, value, 10) catch return false;
    return num >= @as(i64, @intCast(min)) and num <= @as(i64, @intCast(max));
}

/// Check if value is in list
pub fn inList(value: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, value, item)) return true;
    }
    return false;
}

/// Simple glob matching (`*` matches any prefix/suffix).
pub fn matchesGlob(value: []const u8, pattern: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;
    if (std.mem.startsWith(u8, pattern, "*")) {
        return std.mem.endsWith(u8, value, pattern[1..]);
    }
    if (std.mem.endsWith(u8, pattern, "*")) {
        return std.mem.startsWith(u8, value, pattern[0 .. pattern.len - 1]);
    }
    return std.mem.eql(u8, value, pattern);
}

/// Real regular expression matcher supporting:
/// - Anchors `^` and `$`
/// - Wildcard `.`
/// - Character classes `[a-z]`, `[^0-9]`, `\d`, `\D`, `\w`, `\W`, `\s`, `\S`, escaped literals
/// - Quantifiers `*`, `+`, `?`, `{n}`, `{n,}`, `{n,m}`
/// - Grouping `(...)` and alternation `a|b`
/// Unanchored patterns search anywhere in `value` (matching JS/POSIX regex semantics).
const max_regex_steps: usize = 100_000;

pub fn matchesRegex(value: []const u8, pattern: []const u8) bool {
    if (pattern.len == 0) return true;
    var steps: usize = 0;
    const anchored_start = pattern[0] == '^' and !hasTopLevelAlt(pattern);
    if (anchored_start) {
        return regexMatchBranch(value, 0, pattern[1..], 0, &steps) != null;
    }
    var pos: usize = 0;
    while (pos <= value.len) : (pos += 1) {
        if (steps >= max_regex_steps) return false;
        if (regexMatchBranch(value, pos, pattern, 0, &steps) != null) return true;
        if (pos == value.len) break;
    }
    return false;
}

fn hasTopLevelAlt(pat: []const u8) bool {
    var depth: usize = 0;
    var in_class = false;
    var i: usize = 0;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (in_class) {
            if (pat[i] == ']') in_class = false;
            continue;
        }
        if (pat[i] == '[') {
            in_class = true;
        } else if (pat[i] == '(') {
            depth += 1;
        } else if (pat[i] == ')' and depth > 0) {
            depth -= 1;
        } else if (pat[i] == '|' and depth == 0) {
            return true;
        }
    }
    return false;
}

fn findGroupEnd(pat: []const u8, open_idx: usize) ?usize {
    var depth: usize = 0;
    var in_class = false;
    var i: usize = open_idx;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (in_class) {
            if (pat[i] == ']') in_class = false;
            continue;
        }
        if (pat[i] == '[') {
            in_class = true;
        } else if (pat[i] == '(') {
            depth += 1;
        } else if (pat[i] == ')') {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

fn findClassEnd(pat: []const u8, open_idx: usize) ?usize {
    var i: usize = open_idx + 1;
    if (i < pat.len and pat[i] == '^') i += 1;
    if (i < pat.len and pat[i] == ']') i += 1;
    while (i < pat.len) : (i += 1) {
        if (pat[i] == '\\' and i + 1 < pat.len) {
            i += 1;
            continue;
        }
        if (pat[i] == ']') return i;
    }
    return null;
}

fn matchEscape(ch: u8, esc: u8) bool {
    return switch (esc) {
        'd' => ch >= '0' and ch <= '9',
        'D' => !(ch >= '0' and ch <= '9'),
        'w' => (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_',
        'W' => !((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_'),
        's' => ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r',
        'S' => !(ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r'),
        'n' => ch == '\n',
        'r' => ch == '\r',
        't' => ch == '\t',
        else => ch == esc,
    };
}

fn matchCharClass(ch: u8, body: []const u8) bool {
    var negate = false;
    var i: usize = 0;
    if (i < body.len and body[i] == '^') {
        negate = true;
        i += 1;
    }
    var matched = false;
    while (i < body.len) {
        if (body[i] == '\\' and i + 1 < body.len) {
            if (matchEscape(ch, body[i + 1])) matched = true;
            i += 2;
            continue;
        }
        if (i + 2 < body.len and body[i + 1] == '-') {
            if (ch >= body[i] and ch <= body[i + 2]) matched = true;
            i += 3;
            continue;
        }
        if (ch == body[i]) matched = true;
        i += 1;
    }
    return if (negate) !matched else matched;
}

const Quantifier = struct {
    min: usize,
    max: usize,
    next_pat_idx: usize,
};

fn parseQuantifier(pat: []const u8, idx: usize) Quantifier {
    if (idx >= pat.len) return .{ .min = 1, .max = 1, .next_pat_idx = idx };
    return switch (pat[idx]) {
        '*' => .{ .min = 0, .max = std.math.maxInt(usize), .next_pat_idx = idx + 1 },
        '+' => .{ .min = 1, .max = std.math.maxInt(usize), .next_pat_idx = idx + 1 },
        '?' => .{ .min = 0, .max = 1, .next_pat_idx = idx + 1 },
        '{' => blk: {
            const close = std.mem.indexOfScalarPos(u8, pat, idx + 1, '}') orelse break :blk .{ .min = 1, .max = 1, .next_pat_idx = idx };
            const inner = pat[idx + 1 .. close];
            if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
                const min_val = std.fmt.parseInt(usize, inner[0..comma], 10) catch break :blk .{ .min = 1, .max = 1, .next_pat_idx = idx };
                const max_str = inner[comma + 1 ..];
                const max_val = if (max_str.len == 0)
                    std.math.maxInt(usize)
                else
                    std.fmt.parseInt(usize, max_str, 10) catch break :blk .{ .min = 1, .max = 1, .next_pat_idx = idx };
                break :blk .{ .min = min_val, .max = max_val, .next_pat_idx = close + 1 };
            } else {
                const exact = std.fmt.parseInt(usize, inner, 10) catch break :blk .{ .min = 1, .max = 1, .next_pat_idx = idx };
                break :blk .{ .min = exact, .max = exact, .next_pat_idx = close + 1 };
            }
        },
        else => .{ .min = 1, .max = 1, .next_pat_idx = idx },
    };
}

fn regexMatchBranch(value: []const u8, pos: usize, pat: []const u8, depth: usize, steps: *usize) ?usize {
    if (depth > 64 or steps.* >= max_regex_steps) return null;
    steps.* += 1;
    // Split on top-level `|` alternations.
    var alt_start: usize = 0;
    var paren_depth: usize = 0;
    var in_class = false;
    var i: usize = 0;
    var saw_alt = false;
    while (i <= pat.len) : (i += 1) {
        if (i < pat.len) {
            if (pat[i] == '\\' and i + 1 < pat.len) {
                i += 1;
                continue;
            }
            if (in_class) {
                if (pat[i] == ']') in_class = false;
                continue;
            }
            if (pat[i] == '[') {
                in_class = true;
                continue;
            }
            if (pat[i] == '(') {
                paren_depth += 1;
                continue;
            }
            if (pat[i] == ')' and paren_depth > 0) {
                paren_depth -= 1;
                continue;
            }
        }
        if (i == pat.len or (pat[i] == '|' and paren_depth == 0)) {
            if (i < pat.len) saw_alt = true;
            if (saw_alt) {
                if (regexMatchSeq(value, pos, pat[alt_start..i], 0, depth + 1, steps)) |end_pos| {
                    return end_pos;
                }
                alt_start = i + 1;
            }
        }
    }
    if (saw_alt) return null;
    return regexMatchSeq(value, pos, pat, 0, depth + 1, steps);
}

fn regexMatchSeq(value: []const u8, pos: usize, pat: []const u8, pi: usize, depth: usize, steps: *usize) ?usize {
    if (depth > 128 or steps.* >= max_regex_steps) return null;
    steps.* += 1;
    if (pi >= pat.len) return pos;

    if (pat[pi] == '^') {
        if (pos != 0) return null;
        return regexMatchSeq(value, pos, pat, pi + 1, depth + 1, steps);
    }
    if (pat[pi] == '$') {
        if (pos != value.len) return null;
        return regexMatchSeq(value, pos, pat, pi + 1, depth + 1, steps);
    }

    // Parse single atom at pat[pi].
    const Atom = union(enum) {
        any,
        literal: u8,
        escape: u8,
        class: []const u8,
        group: []const u8,
    };

    var atom: Atom = undefined;
    var atom_end: usize = pi + 1;

    if (pat[pi] == '(') {
        const close = findGroupEnd(pat, pi) orelse return null;
        var inner = pat[pi + 1 .. close];
        if (std.mem.startsWith(u8, inner, "?:")) inner = inner[2..];
        atom = .{ .group = inner };
        atom_end = close + 1;
    } else if (pat[pi] == '[') {
        const close = findClassEnd(pat, pi) orelse return null;
        atom = .{ .class = pat[pi + 1 .. close] };
        atom_end = close + 1;
    } else if (pat[pi] == '\\' and pi + 1 < pat.len) {
        atom = .{ .escape = pat[pi + 1] };
        atom_end = pi + 2;
    } else if (pat[pi] == '.') {
        atom = .any;
    } else {
        atom = .{ .literal = pat[pi] };
    }

    const q = parseQuantifier(pat, atom_end);
    const next_pi = q.next_pat_idx;

    switch (atom) {
        .group => |inner| {
            return matchGroupRepeat(value, pos, inner, q.min, q.max, 0, pat, next_pi, depth + 1, steps);
        },
        else => {
            // Collect greedy single-char positions up to q.max, then backtrack down to q.min.
            var count: usize = 0;
            var cur = pos;
            while (count < q.max and cur < value.len) {
                const ch = value[cur];
                const ok = switch (atom) {
                    .any => ch != '\n',
                    .literal => |lit| ch == lit,
                    .escape => |esc| matchEscape(ch, esc),
                    .class => |cls| matchCharClass(ch, cls),
                    .group => unreachable,
                };
                if (!ok) break;
                cur += 1;
                count += 1;
            }
            if (count < q.min) return null;
            var try_count: usize = count;
            while (true) {
                if (steps.* >= max_regex_steps) return null;
                if (regexMatchSeq(value, pos + try_count, pat, next_pi, depth + 1, steps)) |end_pos| {
                    return end_pos;
                }
                if (try_count == q.min) break;
                try_count -= 1;
            }
            return null;
        },
    }
}

fn matchGroupRepeat(
    value: []const u8,
    pos: usize,
    inner: []const u8,
    min: usize,
    max: usize,
    matched: usize,
    pat: []const u8,
    next_pi: usize,
    depth: usize,
    steps: *usize,
) ?usize {
    if (depth > 128 or steps.* >= max_regex_steps) return null;
    steps.* += 1;
    // Try each top-level alternation branch of `inner` with full backtracking into the remainder.
    if (matched < max) {
        var alt_start: usize = 0;
        var pdepth: usize = 0;
        var in_class = false;
        var i: usize = 0;
        while (i <= inner.len) : (i += 1) {
            if (steps.* >= max_regex_steps) return null;
            if (i < inner.len) {
                if (inner[i] == '\\' and i + 1 < inner.len) {
                    i += 1;
                    continue;
                }
                if (in_class) {
                    if (inner[i] == ']') in_class = false;
                    continue;
                }
                if (inner[i] == '[') {
                    in_class = true;
                    continue;
                }
                if (inner[i] == '(') {
                    pdepth += 1;
                    continue;
                }
                if (inner[i] == ')' and pdepth > 0) {
                    pdepth -= 1;
                    continue;
                }
            }
            if (i == inner.len or (inner[i] == '|' and pdepth == 0)) {
                const branch = inner[alt_start..i];
                if (regexMatchSeq(value, pos, branch, 0, depth + 1, steps)) |next_pos| {
                    if (next_pos > pos) {
                        if (matchGroupRepeat(value, next_pos, inner, min, max, matched + 1, pat, next_pi, depth + 1, steps)) |end_pos| {
                            return end_pos;
                        }
                    }
                }
                alt_start = i + 1;
            }
        }
    }
    if (matched >= min) {
        return regexMatchSeq(value, pos, pat, next_pi, depth + 1, steps);
    }
    return null;
}

/// Check if value is a valid UUID
pub fn isUuid(value: []const u8) bool {
    // Format: xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx (36 chars)
    if (value.len != 36) return false;

    const expected_dashes = [_]usize{ 8, 13, 18, 23 };
    for (expected_dashes) |pos| {
        if (value[pos] != '-') return false;
    }

    for (value, 0..) |c, i| {
        // Skip dash positions
        var is_dash_pos = false;
        for (expected_dashes) |pos| {
            if (i == pos) {
                is_dash_pos = true;
                break;
            }
        }
        if (is_dash_pos) continue;

        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F'))) {
            return false;
        }
    }

    return true;
}

/// Check if value is a valid date (YYYY-MM-DD format)
pub fn isDate(value: []const u8) bool {
    if (value.len != 10) return false;
    if (value[4] != '-' or value[7] != '-') return false;

    const year = std.fmt.parseInt(u16, value[0..4], 10) catch return false;
    const month = std.fmt.parseInt(u8, value[5..7], 10) catch return false;
    const day = std.fmt.parseInt(u8, value[8..10], 10) catch return false;

    if (year < 1 or year > 9999) return false;
    if (month < 1 or month > 12) return false;
    if (day < 1 or day > 31) return false;

    // Basic day validation per month
    const days_in_month = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    var max_days = days_in_month[month - 1];

    // Leap year check for February
    if (month == 2) {
        const is_leap = (year % 4 == 0 and year % 100 != 0) or (year % 400 == 0);
        if (is_leap) max_days = 29;
    }

    return day <= max_days;
}

/// Check if value is a valid IP address (v4 or v6)
pub fn isIp(value: []const u8) bool {
    return isIpv4(value) or isIpv6(value);
}

/// Check if value is a valid IPv4 address
pub fn isIpv4(value: []const u8) bool {
    var parts: usize = 0;
    var current: u32 = 0;
    var has_digit = false;

    for (value) |c| {
        if (c == '.') {
            if (!has_digit or current > 255) return false;
            parts += 1;
            if (parts > 3) return false;
            current = 0;
            has_digit = false;
        } else if (c >= '0' and c <= '9') {
            current = current * 10 + (c - '0');
            if (current > 255) return false;
            has_digit = true;
        } else {
            return false;
        }
    }

    if (!has_digit or current > 255) return false;
    return parts == 3;
}

/// Check if value is a valid IPv6 address (basic check)
pub fn isIpv6(value: []const u8) bool {
    if (value.len < 2) return false;

    var groups: usize = 0;
    var current_len: usize = 0;
    var has_double_colon = false;

    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];

        if (c == ':') {
            if (i + 1 < value.len and value[i + 1] == ':') {
                if (has_double_colon) return false; // Only one :: allowed
                has_double_colon = true;
                i += 1;
                if (current_len > 0) groups += 1;
                current_len = 0;
            } else {
                if (current_len == 0 and i > 0) return false;
                if (current_len > 4) return false;
                groups += 1;
                current_len = 0;
            }
        } else if ((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F')) {
            current_len += 1;
            if (current_len > 4) return false;
        } else {
            return false;
        }
        i += 1;
    }

    if (current_len > 0) groups += 1;

    if (has_double_colon) {
        return groups <= 8;
    }
    return groups == 8;
}

/// Check if value is syntactically valid JSON
pub fn isJson(value: []const u8) bool {
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return false;

    var scanner = std.json.Scanner.initCompleteInput(std.heap.page_allocator, trimmed);
    defer scanner.deinit();
    scanner.skipValue() catch return false;
    const next_tok = scanner.next() catch return false;
    return next_tok == .end_of_document;
}

/// Check if value is accepted (true, "true", "yes", "on", "1")
pub fn isAccepted(value: []const u8) bool {
    return std.mem.eql(u8, value, "true") or
        std.mem.eql(u8, value, "yes") or
        std.mem.eql(u8, value, "on") or
        std.mem.eql(u8, value, "1");
}

/// Check if value has exactly count digits
pub fn hasDigits(value: []const u8, count: usize) bool {
    if (value.len != count) return false;
    for (value) |c| {
        if (c < '0' or c > '9') return false;
    }
    return true;
}

// Tests
test "isInteger" {
    try std.testing.expect(isInteger("123"));
    try std.testing.expect(isInteger("-123"));
    try std.testing.expect(isInteger("+123"));
    try std.testing.expect(!isInteger("12.3"));
    try std.testing.expect(!isInteger("abc"));
    try std.testing.expect(!isInteger(""));
}

test "isFloat" {
    try std.testing.expect(isFloat("123.45"));
    try std.testing.expect(isFloat("-123.45"));
    try std.testing.expect(isFloat("123"));
    try std.testing.expect(!isFloat("12.3.4"));
    try std.testing.expect(!isFloat("abc"));
}

test "isEmail" {
    try std.testing.expect(isEmail("test@example.com"));
    try std.testing.expect(isEmail("user.name@domain.co.uk"));
    try std.testing.expect(!isEmail("invalid"));
    try std.testing.expect(!isEmail("@example.com"));
    try std.testing.expect(!isEmail("test@"));
}

test "isUuid" {
    try std.testing.expect(isUuid("550e8400-e29b-41d4-a716-446655440000"));
    try std.testing.expect(!isUuid("invalid-uuid"));
    try std.testing.expect(!isUuid("550e8400e29b41d4a716446655440000")); // missing dashes
}

test "isDate" {
    try std.testing.expect(isDate("2024-01-15"));
    try std.testing.expect(isDate("2024-02-29")); // leap year
    try std.testing.expect(!isDate("2023-02-29")); // not leap year
    try std.testing.expect(!isDate("2024-13-01")); // invalid month
    try std.testing.expect(!isDate("invalid"));
}

test "isIpv4" {
    try std.testing.expect(isIpv4("192.168.1.1"));
    try std.testing.expect(isIpv4("255.255.255.255"));
    try std.testing.expect(isIpv4("0.0.0.0"));
    try std.testing.expect(!isIpv4("256.1.1.1")); // out of range
    try std.testing.expect(!isIpv4("192.168.1")); // too few parts
}

test "inList" {
    const list = [_][]const u8{ "apple", "banana", "cherry" };
    try std.testing.expect(inList("apple", &list));
    try std.testing.expect(inList("banana", &list));
    try std.testing.expect(!inList("orange", &list));
}

test "isAccepted" {
    try std.testing.expect(isAccepted("true"));
    try std.testing.expect(isAccepted("yes"));
    try std.testing.expect(isAccepted("on"));
    try std.testing.expect(isAccepted("1"));
    try std.testing.expect(!isAccepted("false"));
    try std.testing.expect(!isAccepted("no"));
}

test "matchesRegex real regex engine (#789)" {
    // Anchors, character classes, quantifiers
    try std.testing.expect(matchesRegex("2026-12-14", "^\\d{4}-\\d{2}-\\d{2}$"));
    try std.testing.expect(!matchesRegex("2026-12-140", "^\\d{4}-\\d{2}-\\d{2}$"));
    try std.testing.expect(matchesRegex("user_42@home.dev", "^[a-zA-Z0-9_]+@[a-z]+\\.[a-z]{2,4}$"));
    try std.testing.expect(!matchesRegex("user@home.toolong", "^[a-zA-Z0-9_]+@[a-z]+\\.[a-z]{2,4}$"));
    // Grouping and alternation
    try std.testing.expect(matchesRegex("https://home-lang.org", "^(http|https)://[a-z-]+\\.(org|dev)$"));
    try std.testing.expect(!matchesRegex("ftp://home-lang.org", "^(http|https)://[a-z-]+\\.(org|dev)$"));
    try std.testing.expect(matchesRegex("ababab", "^(ab)+$"));
    try std.testing.expect(!matchesRegex("ababa", "^(ab)+$"));
    // Unanchored search and negated character classes
    try std.testing.expect(matchesRegex("order #9912 confirmed", "#\\d+"));
    try std.testing.expect(matchesRegex("hello", "^[^0-9]+$"));
    try std.testing.expect(!matchesRegex("hell0", "^[^0-9]+$"));
    // Dedicated glob helper still works
    try std.testing.expect(matchesGlob("hello.home", "*.home"));
    try std.testing.expect(!matchesGlob("hello.ts", "*.home"));
}
