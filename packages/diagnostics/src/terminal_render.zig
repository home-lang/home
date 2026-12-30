//! Scalpel terminal color policy, terminal escape-sequence hazard sanitizer,
//! and deduplicated causal borrow/move diagnostic notes, inspired by Blood's
//! `std/sys/color.blood`, `compiler/diag/scalpel_tests.blood`, `pkg/terminal`,
//! and `compiler/diag/causal_notes_tests.blood` (RFC 0003 Wave 2).

const std = @import("std");

pub const ColorMode = enum {
    never,
    always,
    auto,

    pub fn parse(text: []const u8) ?ColorMode {
        if (std.mem.eql(u8, text, "never")) return .never;
        if (std.mem.eql(u8, text, "always")) return .always;
        if (std.mem.eql(u8, text, "auto")) return .auto;
        return null;
    }

    /// Resolve whether ANSI escapes should be emitted, honoring strict `no-color.org` precedence:
    /// 1. Explicit `.never` / `.always`
    /// 2. Non-empty `NO_COLOR` disables color
    /// 3. Non-empty, non-`"0"` `FORCE_COLOR` or `CLICOLOR_FORCE` enables color
    /// 4. `CLICOLOR=0` or `TERM=dumb` disables color
    /// 5. Otherwise `is_tty`
    pub fn shouldEmitColor(
        self: ColorMode,
        is_tty: bool,
        no_color: ?[]const u8,
        force_color: ?[]const u8,
        clicolor_force: ?[]const u8,
        clicolor: ?[]const u8,
        term: ?[]const u8,
    ) bool {
        return switch (self) {
            .never => false,
            .always => true,
            .auto => blk: {
                if (no_color) |v| if (v.len > 0) break :blk false;
                if (force_color) |v| if (v.len > 0 and !std.mem.eql(u8, v, "0")) break :blk true;
                if (clicolor_force) |v| if (v.len > 0 and !std.mem.eql(u8, v, "0")) break :blk true;
                if (clicolor) |v| if (std.mem.eql(u8, v, "0")) break :blk false;
                if (term) |v| if (std.mem.eql(u8, v, "dumb")) break :blk false;
                break :blk is_tty;
            },
        };
    }
};

pub const ColorDepth = enum {
    mono,
    c16,
    c256,
    truecolor,
};

/// Convert 24-bit RGB into the closest xterm 256-color palette index (16..255).
pub fn rgbTo256(r: u8, g: u8, b: u8) u8 {
    if (r == g and g == b) {
        if (r < 8) return 16;
        if (r > 248) return 231;
        return @intCast(232 + (@as(u16, r) - 8) * 24 / 247);
    }
    const r6: u8 = @intCast(@as(u16, r) * 5 / 255);
    const g6: u8 = @intCast(@as(u16, g) * 5 / 255);
    const b6: u8 = @intCast(@as(u16, b) * 5 / 255);
    return 16 + 36 * r6 + 6 * g6 + b6;
}

/// Detect whether untrusted text contains C0/C1 control codes or ANSI/OSC/CSI
/// escape sequences that could spoof or corrupt terminal output.
pub fn hasTermHazard(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const b = text[i];
        if (b == '\n' or b == '\t') continue;
        if (b < 0x20 or b == 0x7f) return true;
        // UTF-8 C1 control block U+0080..U+009F (`0xC2 0x80..0x9F`).
        if (b == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) return true;
    }
    return false;
}

/// Strip ANSI CSI/OSC escape sequences and dangerous C0/C1 control bytes from
/// untrusted strings before rendering to a terminal (`text_untrusted`).
pub fn sanitizeUntrustedAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        // CSI sequence: ESC '[' ... final byte in 0x40..0x7E
        if (b == 0x1b and i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) : (i += 1) {}
            if (i < text.len) i += 1;
            continue;
        }
        // OSC sequence: ESC ']' ... BEL or ST (ESC '\')
        if (b == 0x1b and i + 1 < text.len and text[i + 1] == ']') {
            i += 2;
            while (i < text.len) : (i += 1) {
                if (text[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                    i += 2;
                    break;
                }
            }
            continue;
        }
        // UTF-8 C1 control block U+0080..U+009F
        if (b == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            i += 2;
            continue;
        }
        // Preserve safe whitespace and printable bytes; drop C0 controls & DEL.
        if (b == '\n' or b == '\t' or (b >= 0x20 and b != 0x7f)) {
            try out.append(allocator, b);
        }
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

pub const CausalKind = enum { borrowed_here, moved_here, mutated_here };

pub const CausalNote = struct {
    kind: CausalKind,
    file: []const u8,
    line: usize,
    column: usize,
    expr_id: u32,
};

/// Deduplicate repeated borrow/move causal notes per `(kind, expr_id)` in first-seen
/// order so multi-loan diagnostics stay crisp and readable (Blood `causal_notes`).
pub fn dedupeCausalNotesAlloc(
    allocator: std.mem.Allocator,
    notes: []const CausalNote,
) ![]CausalNote {
    var seen = std.AutoHashMap(u64, void).init(allocator);
    defer seen.deinit();

    var out = std.ArrayList(CausalNote).empty;
    errdefer out.deinit(allocator);

    for (notes) |n| {
        const key: u64 = (@as(u64, @intFromEnum(n.kind)) << 32) | @as(u64, n.expr_id);
        if (seen.contains(key)) continue;
        try seen.put(key, {});
        try out.append(allocator, n);
    }
    return out.toOwnedSlice(allocator);
}

test "terminal_render: ColorMode precedence, rgbTo256, hazard sanitizer, and causal note dedupe" {
    try std.testing.expect(!ColorMode.auto.shouldEmitColor(true, "1", "1", null, null, "xterm-256color"));
    try std.testing.expect(ColorMode.auto.shouldEmitColor(false, null, "1", null, null, "xterm-256color"));
    try std.testing.expect(!ColorMode.auto.shouldEmitColor(true, null, null, null, null, "dumb"));

    try std.testing.expectEqual(@as(u8, 16), rgbTo256(0, 0, 0));
    try std.testing.expectEqual(@as(u8, 231), rgbTo256(255, 255, 255));
    try std.testing.expect(rgbTo256(128, 128, 128) >= 232);

    const malicious = "hello \x1b[31mred\x1b[0m \x1b]0;pwned\x07\xc2\x9bworld";
    try std.testing.expect(hasTermHazard(malicious));
    const clean = try sanitizeUntrustedAlloc(std.testing.allocator, malicious);
    defer std.testing.allocator.free(clean);
    try std.testing.expect(!hasTermHazard(clean));
    try std.testing.expectEqualStrings("hello red world", clean);

    const raw_notes = [_]CausalNote{
        .{ .kind = .borrowed_here, .file = "a.home", .line = 1, .column = 1, .expr_id = 0 },
        .{ .kind = .borrowed_here, .file = "a.home", .line = 1, .column = 1, .expr_id = 0 },
        .{ .kind = .moved_here, .file = "a.home", .line = 1, .column = 1, .expr_id = 0 },
        .{ .kind = .moved_here, .file = "a.home", .line = 1, .column = 3, .expr_id = 2 },
    };
    const deduped = try dedupeCausalNotesAlloc(std.testing.allocator, &raw_notes);
    defer std.testing.allocator.free(deduped);
    try std.testing.expectEqual(@as(usize, 3), deduped.len);
    try std.testing.expectEqual(CausalKind.borrowed_here, deduped[0].kind);
    try std.testing.expectEqual(CausalKind.moved_here, deduped[1].kind);
    try std.testing.expectEqual(@as(u32, 2), deduped[2].expr_id);
}
