//! Source map V3 generator with base64-VLQ encoding.
//!
//! Phase 4 deliverable for TS_PARITY_PLAN. Produces JSON
//! source-map output byte-equivalent to tsc's source-map emitter:
//!
//! ```json
//! {
//!   "version": 3,
//!   "file": "out.js",
//!   "sources": ["in.ts"],
//!   "sourcesContent": ["..."],
//!   "names": ["foo", "bar"],
//!   "mappings": "AAAA;AACA,..."
//! }
//! ```
//!
//! Mapping format per the [V3 spec][v3]:
//!   - Lines separated by `;`
//!   - Segments per line separated by `,`
//!   - Each segment is 1, 4, or 5 base64-VLQ values:
//!       [genCol, srcIdx, srcLine, srcCol, nameIdx?]
//!   - All values are *deltas* from the previous segment's
//!     equivalent value, except `genCol` resets at each line.
//!
//! [v3]: https://sourcemaps.info/spec.html

const std = @import("std");

/// One mapping from a generated-file (line, column) to a source
/// position. Keep `gen_col` zero-based.
pub const Mapping = struct {
    gen_line: u32,
    gen_col: u32,
    /// Index into the `sources` array.
    src_idx: u32,
    src_line: u32,
    src_col: u32,
    /// Index into the `names` array, or `null` if no name.
    name_idx: ?u32,
};

pub const SourceMap = struct {
    gpa: std.mem.Allocator,
    /// File name of the generated output.
    file: []const u8,
    /// Borrowed metadata; the owning emitter resolves and normalizes this root.
    source_root: []const u8 = "",
    include_sources_content: bool = true,
    sources: std.ArrayListUnmanaged([]const u8),
    sources_content: std.ArrayListUnmanaged(?[]const u8),
    names: std.ArrayListUnmanaged([]const u8),
    /// Mappings, sorted stably by (gen_line, gen_col) before encoding.
    mappings: std.ArrayListUnmanaged(Mapping),
    /// Incremental cursor for `addSourcePosition` to avoid O(N^2) generated-text rescans.
    gen_scan_offset: usize = 0,
    gen_scan_line: u32 = 0,
    gen_scan_col: u32 = 0,
    /// Known positions in the most recent `source` slice, in order.
    src_cached_ptr: ?[*]const u8 = null,
    src_cached_len: usize = 0,
    src_checkpoints: std.ArrayListUnmanaged(Checkpoint) = .empty,
    /// The last position looked up. An emitter walks the source forwards, so
    /// the next one is usually a few bytes further on.
    src_cursor: Checkpoint = .{ .offset = 0, .line = 0, .col = 0 },

    pub fn init(gpa: std.mem.Allocator, file: []const u8) SourceMap {
        return .{
            .gpa = gpa,
            .file = file,
            .sources = .empty,
            .sources_content = .empty,
            .names = .empty,
            .mappings = .empty,
        };
    }

    pub fn deinit(self: *SourceMap) void {
        self.sources.deinit(self.gpa);
        self.sources_content.deinit(self.gpa);
        self.names.deinit(self.gpa);
        self.mappings.deinit(self.gpa);
        self.src_checkpoints.deinit(self.gpa);
    }

    /// Add a source file; returns its index.
    pub fn addSource(self: *SourceMap, name: []const u8, content: ?[]const u8) !u32 {
        const idx: u32 = @intCast(self.sources.items.len);
        try self.sources.append(self.gpa, name);
        errdefer _ = self.sources.pop();
        try self.sources_content.append(self.gpa, content);
        return idx;
    }

    /// Add a name to the names array; returns its index. Caller is
    /// responsible for de-duping if desired.
    pub fn addName(self: *SourceMap, name: []const u8) !u32 {
        const idx: u32 = @intCast(self.names.items.len);
        try self.names.append(self.gpa, name);
        return idx;
    }

    /// Deduplicated name interning for renamed/mangled symbol mappings.
    pub fn internName(self: *SourceMap, name: []const u8) !u32 {
        for (self.names.items, 0..) |existing, i| {
            if (std.mem.eql(u8, existing, name)) return @intCast(i);
        }
        return self.addName(name);
    }

    pub fn addMapping(self: *SourceMap, m: Mapping) !void {
        if (self.mappings.items.len > 0) {
            const previous = &self.mappings.items[self.mappings.items.len - 1];
            if (previous.gen_line == m.gen_line and previous.gen_col == m.gen_col) {
                previous.* = m;
                return;
            }
        }
        try self.mappings.append(self.gpa, m);
    }

    /// Reset incremental generated-text cursor after out-of-order buffer splices.
    pub fn invalidateGeneratedCursor(self: *SourceMap) void {
        self.gen_scan_offset = 0;
        self.gen_scan_line = 0;
        self.gen_scan_col = 0;
    }

    /// Move the generated-text cursor across text inserted at the given mark, so
    /// the next mapping reads on from here instead of from the first byte.
    /// `last_len` is the UTF-16 length of the inserted text's last line.
    pub fn shiftGeneratedCursor(
        self: *SourceMap,
        mark_byte: usize,
        mark_line: u32,
        mark_col: u32,
        inserted_len: usize,
        added_lines: u32,
        last_len: u32,
    ) void {
        if (self.gen_scan_offset < mark_byte) return;
        self.gen_scan_offset += inserted_len;
        if (self.gen_scan_line > mark_line) {
            self.gen_scan_line += added_lines;
        } else if (added_lines > 0) {
            self.gen_scan_line += added_lines;
            self.gen_scan_col = self.gen_scan_col - mark_col + last_len;
        } else {
            self.gen_scan_col += last_len;
        }
    }

    pub fn addSourcePosition(self: *SourceMap, generated: []const u8, source: []const u8, source_offset: usize, source_index: u32) !void {
        // Advance generated-text cursor incrementally (O(1) amortized) when generated grows monotonically.
        if (generated.len < self.gen_scan_offset) {
            self.gen_scan_offset = 0;
            self.gen_scan_line = 0;
            self.gen_scan_col = 0;
        }
        // If the previous scan ended on `\r` and the next chunk starts with `\n`,
        // consume the `\n` as part of that CRLF instead of incrementing `line` twice.
        if (self.gen_scan_offset > 0 and self.gen_scan_offset < generated.len and
            generated[self.gen_scan_offset - 1] == '\r' and generated[self.gen_scan_offset] == '\n')
        {
            self.gen_scan_offset += 1;
        }
        const gen = advanceTextPosition(generated, self.gen_scan_offset, generated.len, self.gen_scan_line, self.gen_scan_col);
        self.gen_scan_offset = generated.len;
        self.gen_scan_line = gen.line;
        self.gen_scan_col = gen.col;

        // Build/reuse the checkpoint table for O(log N) source position lookup.
        try self.ensureSrcCheckpoints(source);
        const src = self.lookupSrcPosition(source, source_offset);
        try self.addMapping(.{ .gen_line = gen.line, .gen_col = gen.col, .src_idx = source_index, .src_line = src.line, .src_col = src.col, .name_idx = null });
    }

    const Checkpoint = struct { offset: u32, line: u32, col: u32 };

    /// How far a lookup may have to read on from a checkpoint. Line starts alone
    /// are not enough: minified packages put a whole file on one line, and
    /// rescanning that line for every mapping took seconds.
    const checkpoint_distance = 256;

    fn ensureSrcCheckpoints(self: *SourceMap, source: []const u8) !void {
        if (self.src_cached_ptr == source.ptr and self.src_cached_len == source.len and self.src_checkpoints.items.len > 0) {
            return;
        }
        // Clear cached identity before rebuilding so OOM never marks a partial table valid.
        self.src_cached_ptr = null;
        self.src_cached_len = 0;
        self.src_checkpoints.clearRetainingCapacity();
        self.src_cursor = .{ .offset = 0, .line = 0, .col = 0 };
        var at: Checkpoint = .{ .offset = 0, .line = 0, .col = 0 };
        try self.src_checkpoints.append(self.gpa, at);
        while (at.offset < source.len) {
            var end = @min(@as(usize, at.offset) + checkpoint_distance, source.len);
            while (!canContinueFrom(source, end)) end += 1;
            const next = advanceTextPosition(source, at.offset, end, at.line, at.col);
            at = .{ .offset = @intCast(end), .line = next.line, .col = next.col };
            try self.src_checkpoints.append(self.gpa, at);
        }
        self.src_cached_ptr = source.ptr;
        self.src_cached_len = source.len;
    }

    /// Whether a scan may stop at `offset` and go on from there later: not
    /// inside a character, and not inside a CRLF.
    fn canContinueFrom(source: []const u8, offset: usize) bool {
        if (offset == 0 or offset >= source.len) return true;
        return source[offset] & 0xc0 != 0x80 and !(source[offset] == '\n' and source[offset - 1] == '\r');
    }

    const LineCol = struct { line: u32, col: u32 };

    fn lookupSrcPosition(self: *SourceMap, source: []const u8, offset: usize) LineCol {
        const limit = @min(offset, source.len);
        const checkpoints = self.src_checkpoints.items;
        if (checkpoints.len == 0) return textPosition(source, limit);
        const cursor = self.src_cursor;
        const from = if (cursor.offset <= limit and limit - cursor.offset < checkpoint_distance) cursor else self.checkpointBefore(limit);
        const found = advanceTextPosition(source, from.offset, limit, from.line, from.col);
        if (canContinueFrom(source, limit)) self.src_cursor = .{ .offset = @intCast(limit), .line = found.line, .col = found.col };
        return found;
    }

    fn checkpointBefore(self: *const SourceMap, limit: usize) Checkpoint {
        const checkpoints = self.src_checkpoints.items;
        // Binary search for the last checkpoint at or before limit.
        var lo: usize = 0;
        var hi: usize = checkpoints.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (checkpoints[mid].offset <= limit) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        return checkpoints[lo];
    }

    fn advanceTextPosition(text: []const u8, start: usize, limit: usize, init_line: u32, init_col: u32) LineCol {
        var line = init_line;
        var col = init_col;
        var i: usize = start;
        while (i < limit) {
            if (text[i] == '\n' or text[i] == '\r') {
                const cr = text[i] == '\r';
                i += 1;
                if (cr and i < limit and text[i] == '\n') i += 1;
                line += 1;
                col = 0;
            } else if (text[i] < 0x80) {
                col += 1;
                i += 1;
            } else {
                const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
                    col += 1;
                    i += 1;
                    continue;
                };
                if (i + len > limit) {
                    col += 1;
                    i += 1;
                    continue;
                }
                const scalar = std.unicode.utf8Decode(text[i .. i + len]) catch {
                    // Advance by 1 byte on invalid UTF-8 so a malformed lead byte never skips `\n`.
                    col += 1;
                    i += 1;
                    continue;
                };
                col += if (scalar > 0xffff) @as(u32, 2) else 1;
                i += len;
            }
        }
        return .{ .line = line, .col = col };
    }

    fn textPosition(text: []const u8, offset: usize) LineCol {
        return advanceTextPosition(text, 0, @min(offset, text.len), 0, 0);
    }

    /// Populate a basic line-level mapping for `generated` text:
    /// for each generated line (0..N) emit a segment mapping
    /// `(gen_col=0) -> (src_idx, src_line=line, src_col=0)`. Lines
    /// in the generated text are determined by counting `\n` bytes.
    ///
    /// This is a v0 fallback for callers that don't (or can't) record
    /// per-token mappings — it produces a non-empty `"mappings"`
    /// string that decodes back to a coherent line-by-line mapping.
    /// `src_line_count`, when non-null, caps the source line index so
    /// the generated mapping doesn't run past the end of the source.
    pub fn fillLineMappings(
        self: *SourceMap,
        generated: []const u8,
        src_idx: u32,
        src_line_count: ?u32,
    ) !void {
        var line: u32 = 0;
        // First line always gets a mapping.
        try self.addLineMappingClamped(0, src_idx, src_line_count);
        for (generated) |c| {
            if (c == '\n') {
                line += 1;
                try self.addLineMappingClamped(line, src_idx, src_line_count);
            }
        }
    }

    fn addLineMappingClamped(
        self: *SourceMap,
        line: u32,
        src_idx: u32,
        src_line_count: ?u32,
    ) !void {
        const src_line: u32 = if (src_line_count) |n|
            (if (n == 0) 0 else @min(line, n - 1))
        else
            line;
        try self.addMapping(.{
            .gen_line = line,
            .gen_col = 0,
            .src_idx = src_idx,
            .src_line = src_line,
            .src_col = 0,
            .name_idx = null,
        });
    }

    /// Render the source map as a JSON string. Caller owns the result.
    pub fn toJson(self: *SourceMap) ![]u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.gpa);

        try buf.appendSlice(self.gpa, "{\"version\":3,\"file\":");
        try writeJsonString(&buf, self.gpa, self.file);
        try buf.appendSlice(self.gpa, ",\"sourceRoot\":");
        try writeJsonString(&buf, self.gpa, self.source_root);
        try buf.appendSlice(self.gpa, ",\"sources\":[");
        for (self.sources.items, 0..) |s, i| {
            if (i > 0) try buf.append(self.gpa, ',');
            try writeJsonString(&buf, self.gpa, s);
        }
        try buf.append(self.gpa, ']');
        try buf.appendSlice(self.gpa, ",\"names\":[");
        for (self.names.items, 0..) |n, i| {
            if (i > 0) try buf.append(self.gpa, ',');
            try writeJsonString(&buf, self.gpa, n);
        }
        try buf.appendSlice(self.gpa, "],\"mappings\":\"");
        try self.encodeMappings(&buf);
        try buf.append(self.gpa, '"');
        if (self.include_sources_content) {
            try buf.appendSlice(self.gpa, ",\"sourcesContent\":[");
            for (self.sources_content.items, 0..) |maybe_c, i| {
                if (i > 0) try buf.append(self.gpa, ',');
                if (maybe_c) |c| {
                    try writeJsonString(&buf, self.gpa, c);
                } else {
                    try buf.appendSlice(self.gpa, "null");
                }
            }
            try buf.append(self.gpa, ']');
        }
        try buf.append(self.gpa, '}');

        return try buf.toOwnedSlice(self.gpa);
    }

    /// Render only the V3 base64-VLQ `mappings` string. Caller owns the result.
    pub fn encodeMappingsAlloc(self: *SourceMap) ![]u8 {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        try self.encodeMappings(&buf);
        return try buf.toOwnedSlice(self.gpa);
    }

    fn encodeMappings(self: *SourceMap, buf: *std.ArrayListUnmanaged(u8)) !void {
        // Stable sort by (gen_line, gen_col) — insertion sort is O(N) on the
        // common already-sorted stream and preserves insertion order for ties.
        std.sort.insertion(Mapping, self.mappings.items, {}, mappingLessThan);

        var prev_gen_line: u32 = 0;
        var prev_src_idx: u32 = 0;
        var prev_src_line: u32 = 0;
        var prev_src_col: u32 = 0;
        var prev_name_idx: u32 = 0;
        var prev_gen_col: u32 = 0;
        var first_in_line = true;

        for (self.mappings.items) |m| {
            // Pad for skipped lines.
            while (prev_gen_line < m.gen_line) {
                try buf.append(self.gpa, ';');
                prev_gen_line += 1;
                prev_gen_col = 0;
                first_in_line = true;
            }
            if (!first_in_line) try buf.append(self.gpa, ',');
            first_in_line = false;
            try encodeVlq64(buf, self.gpa, deltaSigned64(m.gen_col, prev_gen_col));
            prev_gen_col = m.gen_col;
            try encodeVlq64(buf, self.gpa, deltaSigned64(m.src_idx, prev_src_idx));
            prev_src_idx = m.src_idx;
            try encodeVlq64(buf, self.gpa, deltaSigned64(m.src_line, prev_src_line));
            prev_src_line = m.src_line;
            try encodeVlq64(buf, self.gpa, deltaSigned64(m.src_col, prev_src_col));
            prev_src_col = m.src_col;
            if (m.name_idx) |ni| {
                try encodeVlq64(buf, self.gpa, deltaSigned64(ni, prev_name_idx));
                prev_name_idx = ni;
            }
        }
    }
};

fn mappingLessThan(_: void, a: Mapping, b: Mapping) bool {
    if (a.gen_line != b.gen_line) return a.gen_line < b.gen_line;
    return a.gen_col < b.gen_col;
}

fn deltaSigned64(cur: u32, prev: u32) i64 {
    return @as(i64, cur) - @as(i64, prev);
}

const base64_alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/// Base64-VLQ encode a signed 64-bit delta per the V3 source map spec (safe across full i32/u32 delta range).
pub fn encodeVlq64(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: i64) !void {
    const mag: u64 = if (value < 0) @intCast(-@as(i128, value)) else @intCast(value);
    var v: u64 = (mag << 1) | @as(u64, @intFromBool(value < 0));
    while (true) {
        var digit: usize = @intCast(v & 0x1F);
        v >>= 5;
        if (v != 0) digit |= 0x20;
        try buf.append(gpa, base64_alphabet[digit]);
        if (v == 0) return;
    }
}

/// Base64-VLQ encode a signed integer per the V3 source map spec.
/// The sign bit goes in the low bit of the first 5-bit group.
pub fn encodeVlq(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: i32) !void {
    return encodeVlq64(buf, gpa, value);
}

/// Decode a single base64-VLQ value from `s` starting at `pos`. On
/// success returns `(value, next_pos)`; on truncation or overflow returns null.
pub fn decodeVlq(s: []const u8, pos: usize) ?struct { value: i32, next_pos: usize } {
    var p = pos;
    var v: u64 = 0;
    var shift: u7 = 0;
    while (p < s.len) {
        const c = s[p];
        const digit = base64Decode(c) orelse return null;
        p += 1;
        const cont = (digit & 0x20) != 0;
        if (shift >= 35) return null;
        v |= @as(u64, digit & 0x1F) << @intCast(shift);
        if (!cont) {
            const negative = (v & 1) != 0;
            const magnitude: u64 = v >> 1;
            if (negative) {
                const max_neg: u64 = @intCast(-@as(i64, std.math.minInt(i32)));
                if (magnitude > max_neg) return null;
                const signed_val: i64 = -@as(i64, @intCast(magnitude));
                return .{ .value = @intCast(signed_val), .next_pos = p };
            } else {
                if (magnitude > @as(u64, std.math.maxInt(i32))) return null;
                return .{ .value = @intCast(magnitude), .next_pos = p };
            }
        }
        shift += 5;
    }
    return null;
}

fn base64Decode(c: u8) ?u8 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

fn writeJsonString(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    try buf.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try buf.appendSlice(gpa, "\\\""),
            '\\' => try buf.appendSlice(gpa, "\\\\"),
            '\n' => try buf.appendSlice(gpa, "\\n"),
            '\r' => try buf.appendSlice(gpa, "\\r"),
            '\t' => try buf.appendSlice(gpa, "\\t"),
            '\x08' => try buf.appendSlice(gpa, "\\b"),
            '\x0C' => try buf.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20) {
                    var hex: [6]u8 = undefined;
                    _ = std.fmt.bufPrint(&hex, "\\u{x:0>4}", .{c}) catch unreachable;
                    try buf.appendSlice(gpa, hex[0..6]);
                } else {
                    try buf.append(gpa, c);
                }
            },
        }
    }
    try buf.append(gpa, '"');
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "VLQ: zero" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try encodeVlq(&buf, T.allocator, 0);
    try T.expectEqualStrings("A", buf.items);
}

test "VLQ: small positive" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try encodeVlq(&buf, T.allocator, 1);
    try T.expectEqualStrings("C", buf.items);
}

test "VLQ: small negative" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try encodeVlq(&buf, T.allocator, -1);
    try T.expectEqualStrings("D", buf.items);
}

test "VLQ: 16 multi-digit" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try encodeVlq(&buf, T.allocator, 16);
    try T.expectEqualStrings("gB", buf.items);
}

test "VLQ: round-trip" {
    const cases: [10]i32 = .{ 0, 1, -1, 15, 16, -16, 100, -100, 1234567, -987654 };
    for (cases) |v| {
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(T.allocator);
        try encodeVlq(&buf, T.allocator, v);
        const decoded = decodeVlq(buf.items, 0) orelse return error.DecodeFailed;
        try T.expectEqual(v, decoded.value);
        try T.expectEqual(buf.items.len, decoded.next_pos);
    }
}

test "SourceMap: empty produces minimal JSON" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const json = try sm.toJson();
    defer T.allocator.free(json);
    try T.expect(std.mem.indexOf(u8, json, "\"version\":3") != null);
    try T.expect(std.mem.indexOf(u8, json, "\"file\":\"out.js\"") != null);
    try T.expect(std.mem.indexOf(u8, json, "\"mappings\":\"\"") != null);
}

test "SourceMap: single mapping" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const sidx = try sm.addSource("in.ts", "let x = 1;");
    try sm.addMapping(.{
        .gen_line = 0,
        .gen_col = 0,
        .src_idx = sidx,
        .src_line = 0,
        .src_col = 0,
        .name_idx = null,
    });
    const json = try sm.toJson();
    defer T.allocator.free(json);
    // Single segment of all-zeros encodes to "AAAA".
    try T.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA\"") != null);
    try T.expect(std.mem.indexOf(u8, json, "\"sources\":[\"in.ts\"]") != null);
}

test "SourceMap: multi-segment mapping with names" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const sidx = try sm.addSource("in.ts", "let foo = 1; let bar = 2;");
    const foo = try sm.addName("foo");
    const bar = try sm.addName("bar");
    try sm.addMapping(.{ .gen_line = 0, .gen_col = 0, .src_idx = sidx, .src_line = 0, .src_col = 0, .name_idx = foo });
    try sm.addMapping(.{ .gen_line = 0, .gen_col = 13, .src_idx = sidx, .src_line = 0, .src_col = 13, .name_idx = bar });
    const json = try sm.toJson();
    defer T.allocator.free(json);
    try T.expect(std.mem.indexOf(u8, json, "\"names\":[\"foo\",\"bar\"]") != null);
    // First segment: gen_col=0, src_idx=0, src_line=0, src_col=0, name=0 → "AAAAA"
    // Second segment: ΔgenCol=13, ΔsrcIdx=0, ΔsrcLine=0, ΔsrcCol=13, Δname=1
    //   13 → "a", 0 → "A", 0 → "A", 13 → "a", 1 → "C" → "aAAaC"
    try T.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAAA,aAAaC\"") != null);
}

test "SourceMap: a lookup matches a scan from the start, without rereading a long line" {
    // A minified file: one long line with wide characters, then every kind of
    // line break, and a run of stray continuation bytes.
    var source: std.ArrayListUnmanaged(u8) = .empty;
    defer source.deinit(T.allocator);
    for (0..400) |n| try source.appendSlice(T.allocator, if (n % 3 == 0) "a=\u{1f600};" else "\u{e9}(b);");
    try source.appendSlice(T.allocator, "\r\nx\ny\rz\r\n\r\n");
    for (0..300) |_| try source.appendSlice(T.allocator, "\r\n");
    try source.appendNTimes(T.allocator, 0x80, 600);
    try source.appendSlice(T.allocator, "\nlast line");

    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    try sm.ensureSrcCheckpoints(source.items);
    for (0..source.items.len + 2) |offset|
        try T.expectEqual(SourceMap.textPosition(source.items, offset), sm.lookupSrcPosition(source.items, offset));
    // A lookup goes on from the one before it, wherever that one was.
    var offset: usize = 0;
    for ([_]usize{ 3, 7, 255, 256, 257, 1009 }) |stride| for (0..source.items.len) |_| {
        offset = (offset + stride) % source.items.len;
        try T.expectEqual(SourceMap.textPosition(source.items, offset), sm.lookupSrcPosition(source.items, offset));
    };

    const checkpoints = sm.src_checkpoints.items;
    for (checkpoints[1..], checkpoints[0 .. checkpoints.len - 1]) |next, previous|
        try T.expect(next.offset > previous.offset);
    // Only malformed text may stretch the distance.
    for (checkpoints[1..8], checkpoints[0..7]) |next, previous|
        try T.expect(next.offset - previous.offset <= SourceMap.checkpoint_distance + 4);
}

test "SourceMap: multi-line mappings" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    _ = try sm.addSource("in.ts", "");
    try sm.addMapping(.{ .gen_line = 0, .gen_col = 0, .src_idx = 0, .src_line = 0, .src_col = 0, .name_idx = null });
    try sm.addMapping(.{ .gen_line = 2, .gen_col = 4, .src_idx = 0, .src_line = 1, .src_col = 0, .name_idx = null });
    const json = try sm.toJson();
    defer T.allocator.free(json);
    // Line 0: "AAAA"; line 1: empty; line 2: ΔgenCol=4, ΔsrcIdx=0, ΔsrcLine=1, ΔsrcCol=0 → "IACA"
    try T.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA;;IACA\"") != null);
}

test "SourceMap: JSON-escapes special chars in source content" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    _ = try sm.addSource("in.ts", "let x = \"\\n\";");
    const json = try sm.toJson();
    defer T.allocator.free(json);
    try T.expect(std.mem.indexOf(u8, json, "\\\"") != null);
    try T.expect(std.mem.indexOf(u8, json, "\\\\n") != null);
}

test "SourceMap: fillLineMappings produces non-empty mappings per line" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const sidx = try sm.addSource("in.ts", "let x = 1;\nlet y = 2;\nlet z = 3;");
    const generated = "let x = 1;\nlet y = 2;\nlet z = 3;";
    try sm.fillLineMappings(generated, sidx, 3);
    const json = try sm.toJson();
    defer T.allocator.free(json);

    const mp_pos = std.mem.indexOf(u8, json, "\"mappings\":\"").?;
    const after = json[mp_pos + "\"mappings\":\"".len ..];
    const close = std.mem.indexOf(u8, after, "\"").?;
    const mappings = after[0..close];
    try T.expect(mappings.len > 0);

    // Three lines: ΔgenCol=0, ΔsrcIdx=0, ΔsrcLine=(0|1), ΔsrcCol=0.
    // First "AAAA". Each subsequent "AACA". Joined by ';'.
    try T.expectEqualStrings("AAAA;AACA;AACA", mappings);
}

test "SourceMap: fillLineMappings round-trips via decodeVlq" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const sidx = try sm.addSource("in.ts", "a\nb\nc\nd");
    const generated = "a\nb\nc\nd";
    try sm.fillLineMappings(generated, sidx, 4);

    const json = try sm.toJson();
    defer T.allocator.free(json);
    const mp_pos = std.mem.indexOf(u8, json, "\"mappings\":\"").?;
    const after = json[mp_pos + "\"mappings\":\"".len ..];
    const close = std.mem.indexOf(u8, after, "\"").?;
    const mappings = after[0..close];

    var line_idx: u32 = 0;
    var prev_src_line: i32 = 0;
    var iter = std.mem.splitScalar(u8, mappings, ';');
    while (iter.next()) |seg_str| {
        try T.expect(seg_str.len > 0);
        var pos: usize = 0;
        const v0 = decodeVlq(seg_str, pos) orelse return error.DecodeFailed;
        pos = v0.next_pos;
        const v1 = decodeVlq(seg_str, pos) orelse return error.DecodeFailed;
        pos = v1.next_pos;
        const v2 = decodeVlq(seg_str, pos) orelse return error.DecodeFailed;
        pos = v2.next_pos;
        const v3 = decodeVlq(seg_str, pos) orelse return error.DecodeFailed;
        pos = v3.next_pos;
        try T.expectEqual(seg_str.len, pos);
        try T.expectEqual(@as(i32, 0), v0.value);
        try T.expectEqual(@as(i32, 0), v1.value);
        try T.expectEqual(@as(i32, 0), v3.value);
        const expected_delta: i32 = if (line_idx == 0) 0 else 1;
        try T.expectEqual(expected_delta, v2.value);
        prev_src_line += v2.value;
        try T.expectEqual(@as(i32, @intCast(line_idx)), prev_src_line);
        line_idx += 1;
    }
    try T.expectEqual(@as(u32, 4), line_idx);
}

test "SourceMap: source positions use UTF-16 columns and collapse CRLF" {
    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    const source = "first\r\n😀éx\rlast";
    const index = try sm.addSource("in.ts", source);
    try sm.addSourcePosition("😀é", source, "first\r\n😀é".len, index);
    try sm.addSourcePosition("😀é\n", source, "first\r\n😀éx\r".len, index);
    try T.expectEqual(@as(u32, 3), sm.mappings.items[0].gen_col);
    try T.expectEqual(@as(u32, 1), sm.mappings.items[0].src_line);
    try T.expectEqual(@as(u32, 3), sm.mappings.items[0].src_col);
    try T.expectEqual(@as(u32, 1), sm.mappings.items[1].gen_line);
    try T.expectEqual(@as(u32, 0), sm.mappings.items[1].gen_col);
    try T.expectEqual(@as(u32, 2), sm.mappings.items[1].src_line);
    try T.expectEqual(@as(u32, 0), sm.mappings.items[1].src_col);
}

test "SourceMap: source root metadata is escaped without rewriting source names" {
    var sm = SourceMap.init(T.allocator, "index.js");
    defer sm.deinit();
    sm.source_root = "https://example.test/\"source/";
    sm.include_sources_content = false;
    _ = try sm.addSource("sub/index.ts", "export const x = 1;");
    const bytes = try sm.toJson();
    defer T.allocator.free(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, bytes, .{});
    defer parsed.deinit();
    try T.expectEqualStrings(sm.source_root, parsed.value.object.get("sourceRoot").?.string);
    try T.expectEqualStrings("sub/index.ts", parsed.value.object.get("sources").?.array.items[0].string);
    try T.expect(parsed.value.object.get("sourcesContent") == null);
}

test "SourceMap: VLQ handles minInt(i32), malformed shift overflow, and null sourcesContent" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(T.allocator);
    try encodeVlq(&buf, T.allocator, std.math.minInt(i32));
    const decoded = decodeVlq(buf.items, 0) orelse return error.TestUnexpectedResult;
    try T.expectEqual(std.math.minInt(i32), decoded.value);

    // 8+ continuation bytes must return null instead of panicking on u5 shift overflow.
    try T.expect(decodeVlq("ggggggggggggA", 0) == null);

    var sm = SourceMap.init(T.allocator, "out.js");
    defer sm.deinit();
    _ = try sm.addSource("missing.ts", null);
    const json = try sm.toJson();
    defer T.allocator.free(json);
    var parsed = try std.json.parseFromSlice(std.json.Value, T.allocator, json, .{});
    defer parsed.deinit();
    try T.expect(parsed.value.object.get("sourcesContent").?.array.items[0] == .null);
}

test "SourceMap: a splice before the cursor keeps generated positions exact" {
    const source = "a\nb\nc\n";
    const Case = struct { before: []const u8, mark: usize, inserted: []const u8, tail: []const u8 };
    const cases = [_]Case{
        .{ .before = "function f() {\n  return 1;\n", .mark = 15, .inserted = "  var _a;\n", .tail = "}\n" },
        .{ .before = "x => { return 1;", .mark = 7, .inserted = "var _a; ", .tail = " }" },
        .{ .before = "x => { return 1;", .mark = 7, .inserted = "var _\u{e9};\r\nvar \u{1f600}; ", .tail = " }" },
        .{ .before = "ab", .mark = 2, .inserted = "var _a;\n", .tail = "c" },
    };
    for (cases) |case| {
        var sm = SourceMap.init(T.allocator, "shift.js");
        defer sm.deinit();
        const idx = try sm.addSource("shift.ts", source);
        try sm.addSourcePosition(case.before, source, 2, idx);
        const mark = SourceMap.textPosition(case.before, case.mark);
        const shape = SourceMap.textPosition(case.inserted, case.inserted.len);
        sm.shiftGeneratedCursor(case.mark, mark.line, mark.col, case.inserted.len, shape.line, shape.col);
        const after = try std.mem.concat(T.allocator, u8, &.{ case.before[0..case.mark], case.inserted, case.before[case.mark..], case.tail });
        defer T.allocator.free(after);
        try sm.addSourcePosition(after, source, 4, idx);
        const last = sm.mappings.items[sm.mappings.items.len - 1];
        const expected = SourceMap.textPosition(after, after.len);
        try T.expectEqual(expected.line, last.gen_line);
        try T.expectEqual(expected.col, last.gen_col);
    }
}
