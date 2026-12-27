//! tsc-compatible diagnostic formatting.
//!
//! Per TS_PARITY_PLAN §2.4. Tools that scrape `tsc` output rely on a
//! specific text format; this module produces byte-equivalent output.
//!
//!   - **Default**: `path/file.ts(line,col): error TSxxxx: message`
//!   - **--pretty**: ANSI-colored with source-code excerpts and
//!     squiggly underlines. Default on TTY.
//!   - **Localized**: messages routed through a catalog table; ship
//!     `en` first, others as data files.
//!
//! Error codes follow tsc's `TSxxxx` numeric scheme; Home-specific
//! diagnostics use `HMxxxx`. Exit codes match tsc: 0 success, 1 type
//! errors, 2 CLI/config errors, 3 internal errors.

const std = @import("std");

pub const Severity = enum(u8) {
    err,
    warning,
    suggestion,
    message,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warning => "warning",
            .suggestion => "suggestion",
            .message => "message",
        };
    }

    /// Process exit code for the most-severe diagnostic of this level.
    pub fn exitCode(self: Severity) u8 {
        return switch (self) {
            .err => 1,
            .warning => 0,
            .suggestion => 0,
            .message => 0,
        };
    }
};

/// One nested elaboration entry under a parent diagnostic, mirroring
/// tsc's `messageChain` (typescript-go `ast.Diagnostic.messageChain`).
/// Each entry has its own message and may nest deeper `children`.
/// Rendered as indented continuation lines beneath the parent header
/// (`flattenDiagnosticMessageChain` in typescript-go), two spaces per
/// nesting level.
pub const ChainEntry = struct {
    message: []const u8,
    children: []const ChainEntry = &.{},
};

/// One "related information" anchor under a diagnostic, mirroring tsc's
/// `relatedInformation[]` (typescript-go `ast.Diagnostic.relatedInformation`).
/// Each anchor points at its own location and carries its own message
/// (e.g. "'x' was imported here.", "and here."). Rendered as an indented
/// line beneath the primary header — the location followed by the
/// message, matching typescript-go's `FormatDiagnosticWithColorAndContext`
/// related-info loop. A source span determines its own line and UTF16 column;
/// `line`/`col` remain the fallback for callers without source bytes.
/// Source bytes remain owned by the caller for the duration of formatting.
pub const SourceSpan = struct {
    source: []const u8,
    start: u32,
    length: u32,
};

pub const Related = struct {
    /// File the anchor points into. Empty renders the location-less
    /// message only.
    file: []const u8 = "",
    line: u32 = 0,
    col: u32 = 0,
    code: u32 = 0,
    code_prefix: Diagnostic.CodePrefix = .TS,
    message: []const u8,
    /// Borrowed source and byte extent for an optional related source frame.
    source_span: ?SourceSpan = null,
    /// Length of the source excerpt to underline (in source bytes).
    /// 0 means single-character underline when `source` is provided.
    span_len: u32 = 0,
    /// Optional source text for rendering an indented excerpt in pretty mode.
    source: ?[]const u8 = null,
};

pub const Diagnostic = struct {
    /// File path the diagnostic relates to. Empty for whole-program
    /// diagnostics.
    file: []const u8,
    /// 1-based line number, 1-based column number.
    line: u32,
    col: u32,
    /// Numeric code (e.g. 2304 for "Cannot find name"). 0 for
    /// uncategorized.
    code: u32,
    /// `TS` for upstream-compatible codes; `HM` for Home-only codes.
    code_prefix: CodePrefix,
    severity: Severity,
    message: []const u8,
    /// Length of the source excerpt to underline (in source bytes).
    /// 0 means no specific extent.
    span_len: u32,
    /// Optional nested elaboration chain. Empty by default so existing
    /// single-message formatting is byte-identical. When non-empty,
    /// `formatDefault`/`formatPretty` append each entry as an indented
    /// continuation line (tsc `messageChain` render).
    chain: []const ChainEntry = &.{},
    /// Optional related-information anchors (tsc `relatedInformation`).
    /// Empty by default so flat diagnostics render byte-identically.
    /// Plain `tsc --pretty false` omits these; pretty output includes them
    /// after the source excerpt, as does TypeScript 5.7.3.
    related: []const Related = &.{},

    pub const CodePrefix = enum { TS, HM };
};

/// Produce a tsc-compatible single-line diagnostic header:
/// `path/file.ts(line,col): error TS2304: Cannot find name 'foo'.`
/// Caller owns the returned slice.
pub fn formatDefault(gpa: std.mem.Allocator, d: Diagnostic) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    if (d.file.len > 0) {
        try buf.appendSlice(gpa, d.file);
        var nbuf: [32]u8 = undefined;
        const formatted = try std.fmt.bufPrint(&nbuf, "({d},{d}): ", .{ d.line, d.col });
        try buf.appendSlice(gpa, formatted);
    }
    try buf.appendSlice(gpa, d.severity.label());
    try buf.append(gpa, ' ');
    try writeCode(&buf, gpa, d.code_prefix, d.code);
    try buf.appendSlice(gpa, ": ");
    try buf.appendSlice(gpa, d.message);
    try writeMessageChain(&buf, gpa, d.chain, 1);
    return try buf.toOwnedSlice(gpa);
}

fn utf16Width(bytes: []const u8) usize {
    const view = std.unicode.Utf8View.init(bytes) catch return bytes.len;
    var iterator = view.iterator();
    var width: usize = 0;
    while (iterator.nextCodepoint()) |cp| width += if (cp > 0xffff) @as(usize, 2) else 1;
    return width;
}

/// Match the Unicode White_Space set used by the native writer's IsSpace.
fn trimSourceDisplaySpace(bytes: []const u8) []const u8 {
    const view = std.unicode.Utf8View.init(bytes) catch return std.mem.trimEnd(u8, bytes, " \t\r");
    var iterator = view.iterator();
    var offset: usize = 0;
    var end: usize = 0;
    while (iterator.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch unreachable;
        offset += slice.len;
        const is_space = switch (cp) {
            0x9...0xd, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
            else => false,
        };
        if (!is_space) end = offset;
    }
    return bytes[0..end];
}

/// ECMAScript line boundaries: CRLF is one break, and CR, LF, LS and PS
/// each start the next line. Offsets stay in the original source bytes.
fn sourceLineBounds(source: []const u8, start: usize) struct { end: usize, next: usize } {
    var end = start;
    while (end < source.len) : (end += 1) {
        if (source[end] == '\r') return .{
            .end = end,
            .next = end + if (end + 1 < source.len and source[end + 1] == '\n') @as(usize, 2) else 1,
        };
        if (source[end] == '\n') return .{ .end = end, .next = end + 1 };
        if (std.mem.startsWith(u8, source[end..], "\u{2028}") or
            std.mem.startsWith(u8, source[end..], "\u{2029}")) return .{ .end = end, .next = end + 3 };
    }
    return .{ .end = source.len, .next = source.len };
}

const FrameLocation = struct { line: usize, col: usize };

fn sourceSpanLocation(span: SourceSpan) FrameLocation {
    const start = @min(@as(usize, span.start), span.source.len);
    var line: usize = 1;
    var line_start: usize = 0;
    while (line_start < start) {
        const bounds = sourceLineBounds(span.source, line_start);
        if (bounds.next == bounds.end or bounds.next > start) break;
        line += 1;
        line_start = bounds.next;
    }
    return .{ .line = line, .col = utf16Width(span.source[line_start..start]) + 1 };
}

fn writeRelatedSourceFrame(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    span: SourceSpan,
    color: bool,
) !void {
    const start = @min(@as(usize, span.start), span.source.len);
    const end = @min(start +| span.length, span.source.len);
    var first_line: usize = 1;
    var last_line: usize = 1;
    var scan: usize = 0;
    while (scan < end) {
        const bounds = sourceLineBounds(span.source, scan);
        if (bounds.next == bounds.end or bounds.next > end) break;
        // Keep `last_line` on the line ending at `end` when the span ends right at a newline
        // so we don't emit an extra blank-underline line.
        if (bounds.next == end and end > start) break;
        last_line += 1;
        if (bounds.next <= start) first_line += 1;
        scan = bounds.next;
    }
    var nbuf: [32]u8 = undefined;
    const elide_middle = (last_line - first_line) >= 5;
    const gutter_width = @max((try std.fmt.bufPrint(&nbuf, "{d}", .{last_line})).len, if (elide_middle) @as(usize, 3) else 1);
    var line: usize = 1;
    var line_start: usize = 0;
    while (line <= last_line) : (line += 1) {
        const bounds = sourceLineBounds(span.source, line_start);
        defer line_start = bounds.next;
        if (line < first_line) continue;
        if (elide_middle and line > first_line + 1 and line < last_line - 1) {
            if (line == first_line + 2) {
                try buf.appendSlice(gpa, "\n    ");
                if (color) try buf.appendSlice(gpa, "\x1b[7m");
                try buf.appendNTimes(gpa, ' ', gutter_width - 3);
                try buf.appendSlice(gpa, "...");
                if (color) try buf.appendSlice(gpa, "\x1b[0m");
                try buf.append(gpa, ' ');
            }
            continue;
        }
        // Locations within a CRLF still count the original CR byte. Retain
        // terminators for position arithmetic and trim only displayed text.
        const raw_text = span.source[line_start..bounds.next];
        const text = trimSourceDisplaySpace(raw_text);
        const number = try std.fmt.bufPrint(&nbuf, "{d}", .{line});
        try buf.appendSlice(gpa, "\n    ");
        if (color) try buf.appendSlice(gpa, "\x1b[7m");
        try buf.appendNTimes(gpa, ' ', gutter_width - number.len);
        try buf.appendSlice(gpa, number);
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
        try buf.append(gpa, ' ');
        for (text) |ch| try buf.append(gpa, if (ch == '\t') ' ' else ch);
        try buf.appendSlice(gpa, "\n    ");
        if (color) try buf.appendSlice(gpa, "\x1b[7m");
        try buf.appendNTimes(gpa, ' ', gutter_width);
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
        try buf.append(gpa, ' ');
        if (color) try buf.appendSlice(gpa, "\x1b[96m");
        const first_byte = if (line == first_line) @min(start - line_start, raw_text.len) else 0;
        const last_byte = if (line == last_line) @min(end - line_start, raw_text.len) else text.len;
        try buf.appendNTimes(gpa, ' ', utf16Width(raw_text[0..first_byte]));
        const width = utf16Width(raw_text[first_byte..@max(first_byte, last_byte)]);
        try buf.appendNTimes(gpa, '~', if (span.length == 0) @max(width, 1) else width);
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
    }
    try buf.append(gpa, '\n');
}
/// Append a diagnostic's nested elaboration chain in tsc's flattened
/// format: each entry on its own line, indented `level * 2` spaces,
/// recursing into `children` at `level + 1`. Mirrors typescript-go's
/// `flattenDiagnosticMessageChain`. No-op for an empty chain, so flat
/// diagnostics render byte-identically to before.
fn writeMessageChain(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    chain: []const ChainEntry,
    level: u32,
) !void {
    for (chain) |entry| {
        try buf.append(gpa, '\n');
        var i: u32 = 0;
        while (i < level) : (i += 1) try buf.appendSlice(gpa, "  ");
        try buf.appendSlice(gpa, entry.message);
        try writeMessageChain(buf, gpa, entry.children, level + 1);
    }
}

/// Pretty format with ANSI styling, inverse line-number gutter, source
/// excerpt (including multi-line spans with ellipsis truncation), squiggly
/// underline, and related-information anchors, matching upstream tsc/tsgo.
///
/// Located or related-bearing diagnostics end with a trailing `\n` so that
/// line-oriented callers emitting `{s}\n` separate blocks with a blank line.
/// Global diagnostics without excerpts or related info do not append an extra
/// trailing `\n`, matching TSgo 7.0.2.
pub fn formatPretty(
    gpa: std.mem.Allocator,
    d: Diagnostic,
    source: ?[]const u8,
    color: bool,
) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);

    if (d.file.len > 0) {
        if (color) try buf.appendSlice(gpa, "\x1b[96m"); // bright cyan
        try buf.appendSlice(gpa, d.file);
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
        try buf.append(gpa, ':');
        if (color) try buf.appendSlice(gpa, "\x1b[93m"); // bright yellow
        var nbuf: [16]u8 = undefined;
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{d.line}));
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
        try buf.append(gpa, ':');
        if (color) try buf.appendSlice(gpa, "\x1b[93m"); // bright yellow
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{d.col}));
        if (color) try buf.appendSlice(gpa, "\x1b[0m");
        try buf.appendSlice(gpa, " - ");
    }
    const sev_ansi = severityAnsi(d.severity);
    if (color) try buf.appendSlice(gpa, sev_ansi);
    try buf.appendSlice(gpa, d.severity.label());
    if (color) try buf.appendSlice(gpa, "\x1b[0m");
    if (color) try buf.appendSlice(gpa, "\x1b[90m"); // gray
    try buf.append(gpa, ' ');
    try writeCode(&buf, gpa, d.code_prefix, d.code);
    try buf.appendSlice(gpa, ": ");
    if (color) try buf.appendSlice(gpa, "\x1b[0m");
    try buf.appendSlice(gpa, d.message);
    try writeMessageChain(&buf, gpa, d.chain, 1);

    if (d.file.len > 0 and d.line >= 1) {
        if (source) |src| {
            if (extractLine(src, d.line) != null) {
                try buf.appendSlice(gpa, "\n\n");
                try writeSourceExcerpt(&buf, gpa, src, d.line, d.col, d.span_len, "", sev_ansi, color);
            }
        }
    }

    if (d.related.len > 0) {
        try buf.append(gpa, '\n');
        try writeRelatedInfoPretty(&buf, gpa, d.related, color);
    }

    return try buf.toOwnedSlice(gpa);
}

/// Convert a pre-formatted plain global diagnostic line (`error TSxxxx: ...`)
/// into upstream pretty ANSI styling when `color` is enabled. Non-matching
/// lines or `color == false` return an owned copy unchanged.
pub fn formatPrettyPlainLine(gpa: std.mem.Allocator, raw: []const u8, color: bool) ![]u8 {
    if (!color) return try gpa.dupe(u8, raw);
    const sev_spec: struct { label: []const u8, ansi: []const u8 } = blk: {
        if (std.mem.startsWith(u8, raw, "error ")) break :blk .{ .label = "error", .ansi = "\x1b[91m" };
        if (std.mem.startsWith(u8, raw, "warning ")) break :blk .{ .label = "warning", .ansi = "\x1b[93m" };
        if (std.mem.startsWith(u8, raw, "suggestion ")) break :blk .{ .label = "suggestion", .ansi = "\x1b[94m" };
        if (std.mem.startsWith(u8, raw, "message ")) break :blk .{ .label = "message", .ansi = "\x1b[94m" };
        return try gpa.dupe(u8, raw);
    };
    const after_sev = raw[sev_spec.label.len..];
    if (after_sev.len < 5) return try gpa.dupe(u8, raw);
    if (!(std.mem.startsWith(u8, after_sev, " TS") or std.mem.startsWith(u8, after_sev, " HM"))) {
        return try gpa.dupe(u8, raw);
    }
    var idx: usize = 3;
    const digits_start = idx;
    while (idx < after_sev.len and std.ascii.isDigit(after_sev[idx])) : (idx += 1) {}
    if (idx == digits_start or idx + 2 > after_sev.len or !std.mem.eql(u8, after_sev[idx .. idx + 2], ": ")) {
        return try gpa.dupe(u8, raw);
    }
    const code_segment = after_sev[0 .. idx + 2];
    const rest = after_sev[idx + 2 ..];
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, sev_spec.ansi);
    try buf.appendSlice(gpa, sev_spec.label);
    try buf.appendSlice(gpa, "\x1b[0m\x1b[90m");
    try buf.appendSlice(gpa, code_segment);
    try buf.appendSlice(gpa, "\x1b[0m");
    try buf.appendSlice(gpa, rest);
    return try buf.toOwnedSlice(gpa);
}

fn severityAnsi(severity: Severity) []const u8 {
    return switch (severity) {
        .err => "\x1b[91m", // bright red
        .warning => "\x1b[93m", // bright yellow
        .suggestion => "\x1b[94m", // bright blue
        .message => "\x1b[94m", // bright blue
    };
}

fn decimalDigits(value: u32) usize {
    var n = value;
    var digits: usize = 1;
    while (n >= 10) : (digits += 1) n /= 10;
    return digits;
}

fn trimTrailingCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') return line[0 .. line.len - 1];
    return line;
}

fn lineBreakLen(source: []const u8, i: usize) usize {
    if (i >= source.len) return 0;
    if (source[i] == '\n') return 1;
    if (source[i] == '\r') return if (i + 1 < source.len and source[i + 1] == '\n') 2 else 1;
    // UTF-8 Line Separator (U+2028 = E2 80 A8) and Paragraph Separator (U+2029 = E2 80 A9).
    if (source[i] == 0xE2 and i + 2 < source.len and source[i + 1] == 0x80 and
        (source[i + 2] == 0xA8 or source[i + 2] == 0xA9))
    {
        return 3;
    }
    return 0;
}

/// Decode a single validated UTF-8 codepoint step at `bytes[i..]`.
/// Invalid lead or continuation bytes advance by 1 byte / 1 UTF-16 unit so
/// malformed UTF-8 sequences can NEVER skip past an ASCII `\n` or `\r`.
fn nextUtf8Step(bytes: []const u8, i: usize) struct { step: usize, units: usize } {
    const seq_len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch return .{ .step = 1, .units = 1 };
    if (i + seq_len > bytes.len) return .{ .step = 1, .units = 1 };
    const cp = std.unicode.utf8Decode(bytes[i .. i + seq_len]) catch return .{ .step = 1, .units = 1 };
    return .{ .step = seq_len, .units = if (cp > 0xffff) 2 else 1 };
}

/// Convert a 0-based UTF-16 code-unit column within `line` into a byte offset.
fn utf16ColToByteOffset(line: []const u8, utf16_col: usize) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < line.len and units < utf16_col) {
        const s = nextUtf8Step(line, i);
        units += s.units;
        i += s.step;
    }
    return i;
}

/// Count UTF-16 code units in `slice`.
fn utf16Len(slice: []const u8) usize {
    var i: usize = 0;
    var units: usize = 0;
    while (i < slice.len) {
        const s = nextUtf8Step(slice, i);
        units += s.units;
        i += s.step;
    }
    return units;
}

fn lineStartOffset(source: []const u8, line_no: u32) ?usize {
    if (line_no == 0) return null;
    if (line_no == 1) return 0;
    var current_line: u32 = 1;
    var i: usize = 0;
    while (i < source.len) {
        const brk = lineBreakLen(source, i);
        if (brk > 0) {
            i += brk;
            current_line += 1;
            if (current_line == line_no) return i;
            continue;
        }
        i += 1;
    }
    return null;
}

fn writeRightAlignedGutter(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    indent: []const u8,
    text: []const u8,
    gutter_width: usize,
    color: bool,
) !void {
    try buf.appendSlice(gpa, indent);
    if (color) try buf.appendSlice(gpa, "\x1b[7m");
    var pad: usize = text.len;
    while (pad < gutter_width) : (pad += 1) try buf.append(gpa, ' ');
    try buf.appendSlice(gpa, text);
    if (color) try buf.appendSlice(gpa, "\x1b[0m");
    try buf.append(gpa, ' ');
}

fn writeBlankGutter(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    indent: []const u8,
    gutter_width: usize,
    color: bool,
) !void {
    try buf.appendSlice(gpa, indent);
    if (color) try buf.appendSlice(gpa, "\x1b[7m");
    var i: usize = 0;
    while (i < gutter_width) : (i += 1) try buf.append(gpa, ' ');
    if (color) try buf.appendSlice(gpa, "\x1b[0m");
    try buf.append(gpa, ' ');
}

fn sliceLineAt(src: []const u8, start_off: usize) []const u8 {
    var i = start_off;
    while (i < src.len and lineBreakLen(src, i) == 0) : (i += 1) {}
    return src[start_off..i];
}

fn lineOffsetFrom(src: []const u8, base_line: u32, base_off: usize, target_line: u32) ?usize {
    if (target_line < base_line) return lineStartOffset(src, target_line);
    var cur_line = base_line;
    var i = base_off;
    while (cur_line < target_line) {
        while (i < src.len) {
            const brk = lineBreakLen(src, i);
            if (brk > 0) {
                i += brk;
                cur_line += 1;
                break;
            }
            i += 1;
        } else return null;
    }
    return i;
}

fn writeExcerptLine(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    src: []const u8,
    base_line: u32,
    base_off: usize,
    ln: u32,
    start_line: u32,
    start_col: usize,
    end_line: u32,
    end_col: usize,
    single_line_len: usize,
    gutter_width: usize,
    indent: []const u8,
    squiggle_ansi: []const u8,
    color: bool,
) !void {
    const off = lineOffsetFrom(src, base_line, base_off, ln) orelse return;
    const raw_line = sliceLineAt(src, off);
    const clean_line = trimTrailingCr(raw_line);
    var nbuf: [16]u8 = undefined;
    const ln_str = try std.fmt.bufPrint(&nbuf, "{d}", .{ln});
    try writeRightAlignedGutter(buf, gpa, indent, ln_str, gutter_width, color);
    for (clean_line) |ch| {
        try buf.append(gpa, if (ch == '\t') ' ' else ch);
    }
    try buf.append(gpa, '\n');

    try writeBlankGutter(buf, gpa, indent, gutter_width, color);
    const line_units = utf16Len(clean_line);
    const squig_start: usize = if (ln == start_line) start_col else 0;
    const squig_len: usize = if (start_line == end_line)
        @max(@as(usize, 1), single_line_len)
    else if (ln == start_line)
        @max(@as(usize, 1), line_units -| start_col)
    else if (ln == end_line)
        @max(@as(usize, 1), end_col)
    else
        @max(@as(usize, 1), line_units);

    if (color) try buf.appendSlice(gpa, squiggle_ansi);
    var i: usize = 0;
    while (i < squig_start) : (i += 1) try buf.append(gpa, ' ');
    i = 0;
    while (i < squig_len) : (i += 1) try buf.append(gpa, '~');
    if (color) try buf.appendSlice(gpa, "\x1b[0m");
    try buf.append(gpa, '\n');
}

fn writeSourceExcerpt(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    src: []const u8,
    line: u32,
    col: u32,
    span_len: u32,
    indent: []const u8,
    squiggle_ansi: []const u8,
    color: bool,
) !void {
    const start_col: usize = if (col > 0) col - 1 else 0;
    var end_line: u32 = line;
    var end_col: usize = start_col + @max(@as(u32, 1), span_len);
    var single_line_len: usize = @max(@as(u32, 1), span_len);
    const base_off = lineStartOffset(src, line) orelse return;

    if (span_len > 0) {
        const line_text = sliceLineAt(src, base_off);
        const start_byte_in_line = utf16ColToByteOffset(line_text, start_col);
        const start_off = @min(src.len, base_off + start_byte_in_line);
        const end_off = @min(src.len, start_off + span_len);
        var cur_line: u32 = line;
        var cur_col: usize = start_col;
        var prev_line_off: usize = base_off;
        var cur_line_off: usize = base_off;
        var i: usize = start_off;
        while (i < end_off) {
            const brk = lineBreakLen(src, i);
            if (brk > 0) {
                prev_line_off = cur_line_off;
                cur_line += 1;
                cur_col = 0;
                i += brk;
                cur_line_off = i;
                continue;
            }
            const s = nextUtf8Step(src[0..end_off], i);
            cur_col += s.units;
            i += s.step;
        }
        if (cur_line > line and cur_col == 0) {
            cur_line -= 1;
            cur_col = utf16Len(trimTrailingCr(sliceLineAt(src, prev_line_off)));
        }
        end_line = cur_line;
        end_col = cur_col;
        if (end_line == line) {
            single_line_len = @max(@as(usize, 1), cur_col -| start_col);
        }
    }

    const line_count = end_line - line + 1;
    const gutter_width = if (line_count > 5)
        @max(@as(usize, 3), decimalDigits(end_line))
    else
        decimalDigits(end_line);

    if (line_count > 5) {
        try writeExcerptLine(buf, gpa, src, line, base_off, line, line, start_col, end_line, end_col, single_line_len, gutter_width, indent, squiggle_ansi, color);
        try writeExcerptLine(buf, gpa, src, line, base_off, line + 1, line, start_col, end_line, end_col, single_line_len, gutter_width, indent, squiggle_ansi, color);
        try writeRightAlignedGutter(buf, gpa, indent, "...", gutter_width, color);
        try buf.append(gpa, '\n');
        try writeExcerptLine(buf, gpa, src, line, base_off, end_line - 1, line, start_col, end_line, end_col, single_line_len, gutter_width, indent, squiggle_ansi, color);
        try writeExcerptLine(buf, gpa, src, line, base_off, end_line, line, start_col, end_line, end_col, single_line_len, gutter_width, indent, squiggle_ansi, color);
    } else {
        var ln = line;
        while (ln <= end_line) : (ln += 1) {
            try writeExcerptLine(buf, gpa, src, line, base_off, ln, line, start_col, end_line, end_col, single_line_len, gutter_width, indent, squiggle_ansi, color);
        }
    }
}

fn writeRelatedInfoPretty(
    buf: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    related: []const Related,
    color: bool,
) !void {
    for (related) |r| {
        try buf.appendSlice(gpa, "  ");
        if (r.file.len > 0) {
            const location: FrameLocation = if (r.source_span) |span|
                sourceSpanLocation(span)
            else
                .{ .line = r.line, .col = r.col };
            if (color) try buf.appendSlice(gpa, "\x1b[96m");
            try buf.appendSlice(gpa, r.file);
            if (color) try buf.appendSlice(gpa, "\x1b[0m");
            try buf.append(gpa, ':');
            if (color) try buf.appendSlice(gpa, "\x1b[93m");
            var nbuf: [32]u8 = undefined;
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{location.line}));
            if (color) try buf.appendSlice(gpa, "\x1b[0m");
            try buf.append(gpa, ':');
            if (color) try buf.appendSlice(gpa, "\x1b[93m");
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{location.col}));
            if (color) try buf.appendSlice(gpa, "\x1b[0m");
            try buf.appendSlice(gpa, " - ");
        }
        try buf.appendSlice(gpa, r.message);
        if (r.source_span) |span| {
            try writeRelatedSourceFrame(buf, gpa, span, color);
        } else {
            try buf.append(gpa, '\n');
            if (r.file.len > 0 and r.line >= 1) {
                if (r.source) |rsrc| {
                    if (extractLine(rsrc, r.line) != null) {
                        try writeSourceExcerpt(buf, gpa, rsrc, r.line, r.col, r.span_len, "    ", "\x1b[96m", color);
                    }
                }
            }
        }
    }
}

fn writeCode(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, prefix: Diagnostic.CodePrefix, code: u32) !void {
    try buf.appendSlice(gpa, switch (prefix) {
        .TS => "TS",
        .HM => "HM",
    });
    var nbuf: [16]u8 = undefined;
    try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{code}));
}

/// Extract `line_no` (1-based) from `source`. Returns null if the
/// line is past EOF.
fn extractLine(source: []const u8, line_no: u32) ?[]const u8 {
    if (line_no == 0) return null;
    var current_line: u32 = 1;
    var line_start: usize = 0;
    var i: usize = 0;
    var ended_with_break = false;
    while (i < source.len) {
        const brk = lineBreakLen(source, i);
        if (brk > 0) {
            if (current_line == line_no) {
                return source[line_start..i];
            }
            current_line += 1;
            i += brk;
            line_start = i;
            ended_with_break = (i == source.len);
            continue;
        }
        i += 1;
    }
    if (current_line == line_no and (line_start < source.len or ended_with_break)) {
        return source[line_start..source.len];
    }
    return null;
}

/// Convert a byte position (0-based) into a (line, col) pair (1-based,
/// matching tsc, with `col` measured in UTF-16 code units).
pub fn positionToLineCol(source: []const u8, pos: u32) struct { line: u32, col: u32 } {
    var line: u32 = 1;
    var col: u32 = 1;
    const limit: usize = @min(@as(usize, pos), source.len);
    var i: usize = 0;
    while (i < limit) {
        const brk = lineBreakLen(source, i);
        if (brk > 0) {
            line += 1;
            col = 1;
            i += brk;
            continue;
        }
        const s = nextUtf8Step(source, i);
        col += @intCast(s.units);
        i += s.step;
    }
    return .{ .line = line, .col = col };
}

// =============================================================================
// Common error codes (subset; full table lives in TS source)
// =============================================================================

pub const TsCodes = struct {
    pub const cannot_find_name: u32 = 2304;
    pub const cannot_find_module: u32 = 2307;
    pub const type_not_assignable: u32 = 2322;
    pub const property_does_not_exist: u32 = 2339;
    pub const expected_n_arguments: u32 = 2554;
    pub const argument_type_mismatch: u32 = 2345;
    pub const duplicate_identifier: u32 = 2300;
    pub const generic_type_requires_args: u32 = 2314;
    pub const expected_token: u32 = 1005;
    pub const unexpected_token: u32 = 1109;
    pub const unterminated_string: u32 = 1002;
    pub const unterminated_regex: u32 = 1161;
};

/// Home-only diagnostic codes (`HMxxxx`). These cover constructs that
/// have no tsc analogue: native-frontend features used in TS context,
/// HIR-side mismatches, exhaustiveness/borrow checks, FFI, and native
/// codegen limitations.
/// Phase 8 §8.A.29 — full upstream TS diagnostic catalogue
/// (~2 000 entries). Powers the LSP hover that pops up a TS code's
/// canonical definition when the cursor lands on a `TSnnnn` token.
pub const codes = @import("ts_diagnostic_codes.zig");

pub const HmCodes = struct {
    /// Explicit `any` under Home sound mode.
    pub const explicit_any_in_sound_mode: u32 = 9001;
    /// Checker-synthesized any-like recovery exposed by the opt-in trace.
    pub const unmodeled_any_recovery: u32 = 9002;
    /// `readonly` to mutable object/array assignment under Home sound mode (#784).
    pub const readonly_to_mutable_in_sound_mode: u32 = 9003;
    /// Method parameter bivariance or mutable array covariance under Home sound mode (#784).
    pub const unsound_variance_in_sound_mode: u32 = 9004;
    /// Unchecked `as` / `<T>` downcast under Home sound mode (#784).
    pub const unchecked_as_cast_in_sound_mode: u32 = 9005;
    /// Postfix non-null assertion `!` under Home sound mode (#784).
    pub const non_null_assertion_in_sound_mode: u32 = 9006;
    /// `@ts-ignore` / `@ts-expect-error` suppression directive under Home sound mode (#784).
    pub const suppression_directive_in_sound_mode: u32 = 9007;
    /// Unverified user type predicate (`x is T`) under Home sound mode (#784).
    pub const unverified_type_predicate_in_sound_mode: u32 = 9008;
    /// Mixing incompatible machine numeric types (`i8`..`i64`, `u8`..`u64`, `f32`, `f64`) under Home sound mode (#817).
    pub const machine_numeric_type_mismatch: u32 = 9009;
    /// `--explain-aot`: function compiled ahead-of-time to native code (#815).
    pub const aot_function_compiled: u32 = 9101;
    /// `--explain-aot`: function kept on JIT because it uses constructs outside the AOT subset (#815).
    pub const aot_function_fallback_jit: u32 = 9102;
    /// `--explain`: untyped / `any` property access falling back to dynamic shape IC (#1091).
    pub const aot_untyped_prop_access: u32 = 9103;
    /// `--explain`: polymorphic / megamorphic property access (>4 CompiledShapes) (#1091).
    pub const aot_polymorphic_prop_access: u32 = 9104;
    /// `--explain`: dynamic call target cannot be devirtualized (#1091).
    pub const aot_dynamic_call_target: u32 = 9105;
    /// `--explain`: unvalidated `JSON.parse` flowing into property accesses (#1091).
    pub const aot_unvalidated_json_parse: u32 = 9106;
    /// `--explain`: object shape mutation (`delete`, expando, `setPrototypeOf`) breaks sealed CompiledShape (#1091).
    pub const aot_shape_mutation: u32 = 9107;
    /// `--explain`: `eval` / `new Function` retains bytecode VM in output binary (#1091).
    pub const aot_eval_retains_vm: u32 = 9108;
    /// `--explain`: escaping allocation/closure in loop prevents stack promotion / SROA (#1091).
    pub const aot_loop_heap_escape: u32 = 9109;
    /// `--explain`: dynamic `require(expr)` / `globalThis[expr]` restricts `--trim` dead-stripping (#1091).
    pub const aot_dynamic_require_blocks_trim: u32 = 9110;
    /// `--explain`: hot-loop numeric boxing (`f64` <-> `nanbox`) (#1091).
    pub const aot_hot_loop_numeric_boxing: u32 = 9111;
    /// Home-only feature 'X' used in TS context.
    pub const home_feature_in_ts_context: u32 = 1000;
    /// Cross-frontend type mismatch (HIR-side).
    pub const cross_frontend_type_mismatch: u32 = 1001;
    /// Pattern non-exhaustive.
    pub const pattern_non_exhaustive: u32 = 2000;
    /// Borrow-checker violation.
    pub const borrow_checker_violation: u32 = 2001;
    /// Non-`Send` value moved/captured across a thread boundary via `spawn` (#806).
    pub const not_send_across_thread: u32 = 2002;
    /// Reference to non-`Sync` value shared across a thread boundary (#806).
    pub const not_sync_across_thread: u32 = 2003;
    /// Mutable reference `&mut` shared across a thread boundary (#806).
    pub const mut_borrow_across_thread: u32 = 2004;
    /// Borrow of a stack local escaping into an unscoped `spawn` (#806).
    pub const unscoped_borrow_across_thread: u32 = 2005;
    /// FFI signature mismatch.
    pub const ffi_signature_mismatch: u32 = 3000;
    /// Native codegen unsupported subset.
    pub const native_codegen_unsupported: u32 = 5000;
};

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "formatDefault: tsc-compatible header" {
    const d: Diagnostic = .{
        .file = "src/main.ts",
        .line = 12,
        .col = 5,
        .code = TsCodes.cannot_find_name,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'foo'.",
        .span_len = 3,
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings("src/main.ts(12,5): error TS2304: Cannot find name 'foo'.", out);
}

test "formatDefault: HM prefix for Home-only codes" {
    const d: Diagnostic = .{
        .file = "x.ts",
        .line = 1,
        .col = 1,
        .code = HmCodes.explicit_any_in_sound_mode,
        .code_prefix = .HM,
        .severity = .warning,
        .message = "Home-only warning.",
        .span_len = 0,
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings("x.ts(1,1): warning HM9001: Home-only warning.", out);
}

test "formatDefault: unmodeled recovery keeps HM9002 identity" {
    const d: Diagnostic = .{
        .file = "deep.ts",
        .line = 1,
        .col = 151,
        .code = HmCodes.unmodeled_any_recovery,
        .code_prefix = .HM,
        .severity = .warning,
        .message = "Home checker synthesized an unmodeled 'any' recovery type.",
        .span_len = 1,
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "deep.ts(1,151): warning HM9002: Home checker synthesized an unmodeled 'any' recovery type.",
        out,
    );
}

test "formatDefault: single-entry message chain renders one indented line" {
    const d: Diagnostic = .{
        .file = "iface.ts",
        .line = 18,
        .col = 11,
        .code = 2430,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Interface 'I3' incorrectly extends interface 'I1'.",
        .span_len = 2,
        .chain = &.{
            .{ .message = "Types of property 'item' are incompatible." },
        },
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "iface.ts(18,11): error TS2430: Interface 'I3' incorrectly extends interface 'I1'.\n" ++
            "  Types of property 'item' are incompatible.",
        out,
    );
}

test "formatDefault: nested chain indents two spaces per level (tsc flatten)" {
    const d: Diagnostic = .{
        .file = "iface.ts",
        .line = 18,
        .col = 11,
        .code = 2430,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Interface 'I3' incorrectly extends interface 'I1'.",
        .span_len = 2,
        .chain = &.{
            .{
                .message = "Types of property 'item' are incompatible.",
                .children = &.{
                    .{ .message = "Type 'number' is not assignable to type 'string'." },
                },
            },
        },
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "iface.ts(18,11): error TS2430: Interface 'I3' incorrectly extends interface 'I1'.\n" ++
            "  Types of property 'item' are incompatible.\n" ++
            "    Type 'number' is not assignable to type 'string'.",
        out,
    );
}

test "formatDefault: empty chain is byte-identical to flat output" {
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 1,
        .col = 1,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'foo'.",
        .span_len = 3,
        // .chain defaults to empty
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings("a.ts(1,1): error TS2304: Cannot find name 'foo'.", out);
}

test "formatPretty: message chain renders indented lines before the source excerpt" {
    const src = "interface I3 extends I1 { item: number; }";
    const d: Diagnostic = .{
        .file = "iface.ts",
        .line = 1,
        .col = 11,
        .code = 2430,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Interface 'I3' incorrectly extends interface 'I1'.",
        .span_len = 2,
        .chain = &.{
            .{ .message = "Types of property 'item' are incompatible." },
        },
    };
    const out = try formatPretty(T.allocator, d, src, false);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "\n  Types of property 'item' are incompatible.\n") != null);
}

test "formatDefault: related-info is omitted from plain tsc output" {
    const d: Diagnostic = .{
        .file = "b.ts",
        .line = 3,
        .col = 5,
        .code = 1380,
        .code_prefix = .TS,
        .severity = .err,
        .message = "An import alias cannot reference a declaration that was imported using 'import type'.",
        .span_len = 1,
        .related = &.{
            .{ .file = "b.ts", .line = 1, .col = 8, .code = 1376, .message = "'X' was imported here." },
        },
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "b.ts(3,5): error TS1380: An import alias cannot reference a declaration that was imported using 'import type'.",
        out,
    );
}

test "formatDefault: empty related list is byte-identical to flat output" {
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 1,
        .col = 1,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'foo'.",
        .span_len = 3,
        // .related defaults to empty
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings("a.ts(1,1): error TS2304: Cannot find name 'foo'.", out);
}

test "formatPretty: related-info renders after the source excerpt" {
    const src = "import type { Foo } from './a';\nimport Bar = Foo;\n";
    const d: Diagnostic = .{
        .file = "b.ts",
        .line = 2,
        .col = 14,
        .code = 1380,
        .code_prefix = .TS,
        .severity = .err,
        .message = "An import alias cannot reference a declaration that was imported using 'import type'.",
        .span_len = 3,
        .related = &.{
            .{ .file = "b.ts", .line = 1, .col = 15, .code = 1376, .message = "'Foo' was imported here.", .span_len = 3, .source = src },
        },
    };
    const out = try formatPretty(T.allocator, d, src, true);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "\x1b[96mb.ts\x1b[0m:\x1b[93m2\x1b[0m:\x1b[93m14\x1b[0m - \x1b[91merror\x1b[0m\x1b[90m TS1380: \x1b[0mAn import alias cannot reference a declaration that was imported using 'import type'.\n" ++
            "\n" ++
            "\x1b[7m2\x1b[0m import Bar = Foo;\n" ++
            "\x1b[7m \x1b[0m \x1b[91m             ~~~\x1b[0m\n" ++
            "\n" ++
            "  \x1b[96mb.ts\x1b[0m:\x1b[93m1\x1b[0m:\x1b[93m15\x1b[0m - 'Foo' was imported here.\n" ++
            "    \x1b[7m1\x1b[0m import type { Foo } from './a';\n" ++
            "    \x1b[7m \x1b[0m \x1b[96m              ~~~\x1b[0m\n",
        out,
    );
}

test "formatDefault: empty file path is omitted" {
    const d: Diagnostic = .{
        .file = "",
        .line = 0,
        .col = 0,
        .code = 1109,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Expression expected.",
        .span_len = 0,
    };
    const out = try formatDefault(T.allocator, d);
    defer T.allocator.free(out);
    try T.expectEqualStrings("error TS1109: Expression expected.", out);
}

test "extractLine: 1-based line addressing" {
    const src = "alpha\nbeta\ngamma\n";
    try T.expectEqualStrings("alpha", extractLine(src, 1).?);
    try T.expectEqualStrings("beta", extractLine(src, 2).?);
    try T.expectEqualStrings("gamma", extractLine(src, 3).?);
    try T.expect(extractLine(src, 99) == null);
}

test "extractLine: last line without trailing newline" {
    const src = "alpha\nbeta";
    try T.expectEqualStrings("beta", extractLine(src, 2).?);
}

test "positionToLineCol: tracks newlines" {
    const src = "abc\ndef\nghi";
    const p1 = positionToLineCol(src, 0);
    try T.expectEqual(@as(u32, 1), p1.line);
    try T.expectEqual(@as(u32, 1), p1.col);
    const p2 = positionToLineCol(src, 4);
    try T.expectEqual(@as(u32, 2), p2.line);
    try T.expectEqual(@as(u32, 1), p2.col);
    const p3 = positionToLineCol(src, 9);
    try T.expectEqual(@as(u32, 3), p3.line);
    try T.expectEqual(@as(u32, 2), p3.col);
}

test "formatPretty: includes source excerpt and underline" {
    const src =
        \\let x = foo + 1;
        \\let y = bar + 2;
    ;
    const d: Diagnostic = .{
        .file = "demo.ts",
        .line = 1,
        .col = 9,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'foo'.",
        .span_len = 3,
    };
    const out = try formatPretty(T.allocator, d, src, false);
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "demo.ts:1:9 - error TS2304:") != null);
    try T.expect(std.mem.indexOf(u8, out, "let x = foo + 1;") != null);
    try T.expect(std.mem.indexOf(u8, out, "~~~") != null);
}

test "formatPretty: 5-char span produces 5 squigglies at correct column" {
    const src = "const value = hello + 1;";
    const d: Diagnostic = .{
        .file = "demo.ts",
        .line = 1,
        .col = 15,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'hello'.",
        .span_len = 5,
    };
    const out = try formatPretty(T.allocator, d, src, false);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "demo.ts:1:15 - error TS2304: Cannot find name 'hello'.\n" ++
            "\n" ++
            "1 const value = hello + 1;\n" ++
            "                ~~~~~\n",
        out,
    );
}

test "formatPretty: line 1 col 1 has tight gutter alignment" {
    const src = "x;\ny;\n";
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 1,
        .col = 1,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'x'.",
        .span_len = 1,
    };
    const out = try formatPretty(T.allocator, d, src, false);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "a.ts:1:1 - error TS2304: Cannot find name 'x'.\n" ++
            "\n" ++
            "1 x;\n" ++
            "  ~\n",
        out,
    );
}

test "formatPretty: ANSI color matches upstream tsc/tsgo SGR sequences" {
    const src = "export const x: number = 'oops';\n";
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 1,
        .col = 14,
        .code = 2322,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Type 'string' is not assignable to type 'number'.",
        .span_len = 1,
    };
    const out = try formatPretty(T.allocator, d, src, true);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "\x1b[96ma.ts\x1b[0m:\x1b[93m1\x1b[0m:\x1b[93m14\x1b[0m - \x1b[91merror\x1b[0m\x1b[90m TS2322: \x1b[0mType 'string' is not assignable to type 'number'.\n" ++
            "\n" ++
            "\x1b[7m1\x1b[0m export const x: number = 'oops';\n" ++
            "\x1b[7m \x1b[0m \x1b[91m             ~\x1b[0m\n",
        out,
    );
}

test "formatPretty: tabs become single spaces and CRLF is stripped" {
    const src = "\tconst z: number = 'bad';\r\n";
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 1,
        .col = 8,
        .code = 2322,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Type 'string' is not assignable to type 'number'.",
        .span_len = 1,
    };
    const out = try formatPretty(T.allocator, d, src, true);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "\x1b[96ma.ts\x1b[0m:\x1b[93m1\x1b[0m:\x1b[93m8\x1b[0m - \x1b[91merror\x1b[0m\x1b[90m TS2322: \x1b[0mType 'string' is not assignable to type 'number'.\n" ++
            "\n" ++
            "\x1b[7m1\x1b[0m  const z: number = 'bad';\n" ++
            "\x1b[7m \x1b[0m \x1b[91m       ~\x1b[0m\n",
        out,
    );
}

test "formatPretty: multiline span over 5 lines elides middle lines with gutter ellipsis" {
    const src =
        \\function take(n: number) { return n; }
        \\take({
        \\  k1: 1,
        \\  k2: 2,
        \\  k3: 3,
        \\  k4: 4,
        \\  k5: 5,
        \\  k6: 6,
        \\});
    ;
    const start_pos = std.mem.indexOf(u8, src, "{\n  k1:").?;
    const end_pos = std.mem.indexOf(u8, src, "});").? + 1;
    const d: Diagnostic = .{
        .file = "a.ts",
        .line = 2,
        .col = 6,
        .code = 2345,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Argument mismatch.",
        .span_len = @intCast(end_pos - start_pos),
    };
    const out = try formatPretty(T.allocator, d, src, true);
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "\x1b[96ma.ts\x1b[0m:\x1b[93m2\x1b[0m:\x1b[93m6\x1b[0m - \x1b[91merror\x1b[0m\x1b[90m TS2345: \x1b[0mArgument mismatch.\n" ++
            "\n" ++
            "\x1b[7m  2\x1b[0m take({\n" ++
            "\x1b[7m   \x1b[0m \x1b[91m     ~\x1b[0m\n" ++
            "\x1b[7m  3\x1b[0m   k1: 1,\n" ++
            "\x1b[7m   \x1b[0m \x1b[91m~~~~~~~~\x1b[0m\n" ++
            "\x1b[7m...\x1b[0m \n" ++
            "\x1b[7m  8\x1b[0m   k6: 6,\n" ++
            "\x1b[7m   \x1b[0m \x1b[91m~~~~~~~~\x1b[0m\n" ++
            "\x1b[7m  9\x1b[0m });\n" ++
            "\x1b[7m   \x1b[0m \x1b[91m~\x1b[0m\n",
        out,
    );
}

test "formatPrettyPlainLine: styles global TS diagnostics and preserves plain lines" {
    const colored = try formatPrettyPlainLine(T.allocator, "error TS6370: Options 'clean' and 'watch' cannot be combined.", true);
    defer T.allocator.free(colored);
    try T.expectEqualStrings(
        "\x1b[91merror\x1b[0m\x1b[90m TS6370: \x1b[0mOptions 'clean' and 'watch' cannot be combined.",
        colored,
    );
    const plain = try formatPrettyPlainLine(T.allocator, "error TS6370: Options 'clean' and 'watch' cannot be combined.", false);
    defer T.allocator.free(plain);
    try T.expectEqualStrings("error TS6370: Options 'clean' and 'watch' cannot be combined.", plain);
}

test "formatPretty: ANSI escapes only present when with_colors=true" {
    const src = "let x = foo + 1;";
    const d: Diagnostic = .{
        .file = "demo.ts",
        .line = 1,
        .col = 9,
        .code = 2304,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Cannot find name 'foo'.",
        .span_len = 3,
    };
    const colored = try formatPretty(T.allocator, d, src, true);
    defer T.allocator.free(colored);
    try T.expect(std.mem.indexOf(u8, colored, "\x1b[") != null);

    const plain = try formatPretty(T.allocator, d, src, false);
    defer T.allocator.free(plain);
    try T.expect(std.mem.indexOf(u8, plain, "\x1b[") == null);
}

test "Severity: exit codes match tsc" {
    try T.expectEqual(@as(u8, 1), Severity.err.exitCode());
    try T.expectEqual(@as(u8, 0), Severity.warning.exitCode());
    try T.expectEqual(@as(u8, 0), Severity.suggestion.exitCode());
}

test "Severity: labels match tsc" {
    try T.expectEqualStrings("error", Severity.err.label());
    try T.expectEqualStrings("warning", Severity.warning.label());
}

test "HmCodes: stable values for Home-only diagnostics" {
    try T.expectEqual(@as(u32, 1000), HmCodes.home_feature_in_ts_context);
    try T.expectEqual(@as(u32, 1001), HmCodes.cross_frontend_type_mismatch);
    try T.expectEqual(@as(u32, 2000), HmCodes.pattern_non_exhaustive);
    try T.expectEqual(@as(u32, 2001), HmCodes.borrow_checker_violation);
    try T.expectEqual(@as(u32, 2002), HmCodes.not_send_across_thread);
    try T.expectEqual(@as(u32, 2003), HmCodes.not_sync_across_thread);
    try T.expectEqual(@as(u32, 2004), HmCodes.mut_borrow_across_thread);
    try T.expectEqual(@as(u32, 2005), HmCodes.unscoped_borrow_across_thread);
    try T.expectEqual(@as(u32, 3000), HmCodes.ffi_signature_mismatch);
    try T.expectEqual(@as(u32, 5000), HmCodes.native_codegen_unsupported);
    try T.expectEqual(@as(u32, 9009), HmCodes.machine_numeric_type_mismatch);
    try T.expectEqual(@as(u32, 9101), HmCodes.aot_function_compiled);
    try T.expectEqual(@as(u32, 9102), HmCodes.aot_function_fallback_jit);
    try T.expectEqual(@as(u32, 9103), HmCodes.aot_untyped_prop_access);
    try T.expectEqual(@as(u32, 9106), HmCodes.aot_unvalidated_json_parse);
    try T.expectEqual(@as(u32, 9107), HmCodes.aot_shape_mutation);
    try T.expectEqual(@as(u32, 9108), HmCodes.aot_eval_retains_vm);
    try T.expectEqual(@as(u32, 9110), HmCodes.aot_dynamic_require_blocks_trim);
    try T.expectEqual(@as(u32, 9111), HmCodes.aot_hot_loop_numeric_boxing);
}

test "codes.lookup: hits common TS codes" {
    // Spot-check entries across the catalogue.
    const cf = codes.lookup(2304) orelse return error.MissingEntry;
    try T.expectEqual(@as(u32, 2304), cf.code);
    try T.expectEqual(codes.Category.err, cf.category);
    try T.expectEqualStrings("Cannot find name '{0}'.", cf.message);

    const ut = codes.lookup(1002) orelse return error.MissingEntry;
    try T.expectEqualStrings("Unterminated string literal.", ut.message);

    const arg_count = codes.lookup(2554) orelse return error.MissingEntry;
    try T.expectEqualStrings("Expected {0} arguments, but got {1}.", arg_count.message);
}

test "codes.lookup: returns null for unknown codes" {
    try T.expectEqual(@as(?codes.DiagInfo, null), codes.lookup(0));
    try T.expectEqual(@as(?codes.DiagInfo, null), codes.lookup(99999));
}

test "codes.categoryLabel: matches tsc verb" {
    try T.expectEqualStrings("Error", codes.categoryLabel(.err));
    try T.expectEqualStrings("Warning", codes.categoryLabel(.warning));
    try T.expectEqualStrings("Suggestion", codes.categoryLabel(.suggestion));
    try T.expectEqualStrings("Message", codes.categoryLabel(.message));
}

// Literal frame retained from the pinned TypeScript 7.0.2 root-casing probe.
test "formatPretty: related source frame uses its own source and extent" {
    const source = "{\n  \"files\": [\n\n    \"src/foo.ts\",\n    \"src/Foo.ts\"\n  ]\n}";
    const d: Diagnostic = .{
        .file = "",
        .line = 0,
        .col = 0,
        .code = 1149,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Casing conflict.",
        .span_len = 0,
        .related = &.{.{
            .file = "tsconfig.json",
            .line = 4,
            .col = 5,
            .message = "File is matched by 'files' list specified here.",
            .source_span = .{ .source = source, .start = 20, .length = 12 },
        }},
    };
    const plain = try formatPretty(T.allocator, d, null, false);
    defer T.allocator.free(plain);
    try T.expectEqualStrings("error TS1149: Casing conflict.\n" ++
        "  tsconfig.json:4:5 - File is matched by 'files' list specified here.\n" ++
        "    4     \"src/foo.ts\",\n" ++
        "          ~~~~~~~~~~~~\n", plain);
    const colored = try formatPretty(T.allocator, d, null, true);
    defer T.allocator.free(colored);
    try T.expect(std.mem.indexOf(u8, colored, "  \x1b[96mtsconfig.json\x1b[0m:\x1b[93m4\x1b[0m:\x1b[93m5\x1b[0m - File is matched by 'files' list specified here.\n" ++
        "    \x1b[7m4\x1b[0m     \"src/foo.ts\",\n" ++
        "    \x1b[7m \x1b[0m \x1b[96m    ~~~~~~~~~~~~\x1b[0m") != null);
    const default = try formatDefault(T.allocator, d);
    defer T.allocator.free(default);
    try T.expectEqualStrings("error TS1149: Casing conflict.", default);
}

test "formatPretty: related frames recognize ECMAScript line boundaries" {
    inline for (.{
        .{ "a\rb", @as(u32, 2) },
        .{ "a\r\nb", @as(u32, 3) },
        .{ "a\u{2028}b", @as(u32, 4) },
        .{ "a\u{2029}b", @as(u32, 4) },
    }) |case| {
        const d: Diagnostic = .{
            .file = "",
            .line = 0,
            .col = 0,
            .code = 1149,
            .code_prefix = .TS,
            .severity = .err,
            .message = "Conflict.",
            .span_len = 0,
            .related = &.{.{
                .file = "config.json",
                .line = 2,
                .col = 1,
                .message = "Here.",
                .source_span = .{ .source = case[0], .start = case[1], .length = 1 },
            }},
        };
        const out = try formatPretty(T.allocator, d, null, false);
        defer T.allocator.free(out);
        try T.expectEqualStrings("error TS1149: Conflict.\n" ++
            "  config.json:2:1 - Here.\n    2 b\n      ~\n", out);
    }
}

test "formatPretty: related frames trim display whitespace without trimming spans" {
    inline for (.{
        .{ "x  ", @as(u32, 2), @as(u32, 3), "  config.json:1:3 - Here.\n    1 x\n        ~\n" },
        .{ "x\u{a0}", @as(u32, 0), @as(u32, 1), "  config.json:1:1 - Here.\n    1 x\n      ~\n" },
    }) |case| {
        const d: Diagnostic = .{
            .file = "",
            .line = 0,
            .col = 0,
            .code = 1149,
            .code_prefix = .TS,
            .severity = .err,
            .message = "Conflict.",
            .span_len = 0,
            .related = &.{.{
                .file = "config.json",
                .line = 1,
                .col = case[2],
                .message = "Here.",
                .source_span = .{ .source = case[0], .start = case[1], .length = 1 },
            }},
        };
        const out = try formatPretty(T.allocator, d, null, false);
        defer T.allocator.free(out);
        try T.expectEqualStrings("error TS1149: Conflict.\n" ++ case[3], out);
    }
}

test "formatPretty: related byte spans determine their UTF16 location" {
    const d: Diagnostic = .{
        .file = "",
        .line = 0,
        .col = 0,
        .code = 1149,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Conflict.",
        .span_len = 0,
        .related = &.{.{
            .file = "config.json",
            .message = "Here.",
            .source_span = .{ .source = "a\r\n\u{1f600}x", .start = 7, .length = 1 },
        }},
    };
    const out = try formatPretty(T.allocator, d, null, false);
    defer T.allocator.free(out);
    try T.expectEqualStrings("error TS1149: Conflict.\n" ++
        "  config.json:2:3 - Here.\n    2 \u{1f600}x\n        ~\n", out);
}

test "formatPretty: related zero-width span inside CRLF retains its byte position" {
    const d: Diagnostic = .{
        .file = "",
        .line = 0,
        .col = 0,
        .code = 1149,
        .code_prefix = .TS,
        .severity = .err,
        .message = "Conflict.",
        .span_len = 0,
        .related = &.{.{
            .file = "config.json",
            .message = "Here.",
            .source_span = .{ .source = "a\r\nb", .start = 2, .length = 0 },
        }},
    };
    const out = try formatPretty(T.allocator, d, null, false);
    defer T.allocator.free(out);
    try T.expectEqualStrings("error TS1149: Conflict.\n" ++
        "  config.json:1:3 - Here.\n    1 a\n        ~\n", out);
}
