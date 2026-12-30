//! Declarative source migration engine (`home rewrite`) inspired by Blood's
//! `.rename` / `.replace` / `.note` / `.pass` rewrite rules (RFC 0003 Wave 2).

const std = @import("std");
const Io = std.Io;

pub const RuleKind = enum {
    /// Whole-identifier boundary rename (`from` -> `to`).
    rename,
    /// Literal substring replacement (`from` -> `to`).
    replace,
    /// Non-mutating advisory migration note whenever `from` matches.
    note,
};

pub const RewriteRule = struct {
    kind: RuleKind,
    from: []const u8,
    to: []const u8,
    message: []const u8 = "",
};

pub const RewritePass = struct {
    name: []const u8,
    description: []const u8,
    rules: []const RewriteRule,
};

pub const MigrationNote = struct {
    line: usize,
    rule_from: []const u8,
    message: []const u8,
};

pub const RewriteOutcome = struct {
    output: []u8,
    edits_applied: usize,
    notes: []MigrationNote,

    pub fn deinit(self: *RewriteOutcome, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        allocator.free(self.notes);
    }
};

pub const BUILTIN_PASSES = [_]RewritePass{
    .{
        .name = "contracts-v1",
        .description = "Migrate legacy pre/post annotations to RFC 0002/0003 requires/ensures and @budget syntax",
        .rules = &.{
            .{ .kind = .rename, .from = "precondition", .to = "requires" },
            .{ .kind = .rename, .from = "postcondition", .to = "ensures" },
            .{ .kind = .replace, .from = "@no_alloc", .to = "@budget(max_heap_allocs: 0)" },
            .{ .kind = .note, .from = "unsafe {", .to = "", .message = "Review unsafe block and document its soundness invariant." },
        },
    },
    .{
        .name = "collections-v1",
        .description = "Migrate legacy HandleTable/UnsafeMap names to generational SlotMap and SecureMap",
        .rules = &.{
            .{ .kind = .rename, .from = "HandleTable", .to = "SlotMap" },
            .{ .kind = .rename, .from = "UnsafeHashMap", .to = "SecureMap" },
        },
    },
};

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn lineNumberAt(src: []const u8, offset: usize) usize {
    var line: usize = 1;
    for (src[0..@min(offset, src.len)]) |ch| {
        if (ch == '\n') line += 1;
    }
    return line;
}

/// Apply all rules in `pass` sequentially to `source`.
pub fn applyPassAlloc(
    allocator: std.mem.Allocator,
    source: []const u8,
    pass: RewritePass,
) !RewriteOutcome {
    var current = try allocator.dupe(u8, source);
    errdefer allocator.free(current);

    var notes: std.ArrayList(MigrationNote) = .empty;
    errdefer notes.deinit(allocator);

    var total_edits: usize = 0;

    for (pass.rules) |rule| {
        if (rule.from.len == 0) continue;

        if (rule.kind == .note) {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, current, pos, rule.from)) |idx| {
                try notes.append(allocator, .{
                    .line = lineNumberAt(current, idx),
                    .rule_from = rule.from,
                    .message = rule.message,
                });
                pos = idx + rule.from.len;
            }
            continue;
        }

        var next: std.ArrayList(u8) = .empty;
        errdefer next.deinit(allocator);

        var pos: usize = 0;
        var changed = false;
        while (std.mem.indexOfPos(u8, current, pos, rule.from)) |idx| {
            const end = idx + rule.from.len;
            const ok = switch (rule.kind) {
                .replace => true,
                .rename => blk: {
                    const left_ok = (idx == 0) or !isIdentChar(current[idx - 1]);
                    const right_ok = (end >= current.len) or !isIdentChar(current[end]);
                    break :blk left_ok and right_ok;
                },
                .note => false,
            };

            if (ok) {
                try next.appendSlice(allocator, current[pos..idx]);
                try next.appendSlice(allocator, rule.to);
                pos = end;
                total_edits += 1;
                changed = true;
            } else {
                try next.appendSlice(allocator, current[pos .. idx + 1]);
                pos = idx + 1;
            }
        }

        if (changed) {
            try next.appendSlice(allocator, current[pos..]);
            allocator.free(current);
            current = try next.toOwnedSlice(allocator);
        } else {
            next.deinit(allocator);
        }
    }

    return .{
        .output = current,
        .edits_applied = total_edits,
        .notes = try notes.toOwnedSlice(allocator),
    };
}

pub fn findPass(name: []const u8) ?RewritePass {
    for (BUILTIN_PASSES) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

/// CLI entrypoint for `home rewrite [--list] [--pass NAME] [--dry-run|--apply] <file>`.
pub fn rewriteCommand(allocator: std.mem.Allocator, args: []const []const u8, io: Io) !void {
    var pass_name: []const u8 = "contracts-v1";
    var apply = false;
    var target_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                "Usage: home rewrite [--list] [--pass <name>] [--dry-run|--apply] <file>\n" ++
                    "Apply declarative .rename/.replace/.note migration passes to Home source files.\n",
                .{},
            );
            return;
        } else if (std.mem.eql(u8, arg, "--list")) {
            for (BUILTIN_PASSES) |p| {
                std.debug.print("{s}\t{s}\n", .{ p.name, p.description });
            }
            return;
        } else if (std.mem.eql(u8, arg, "--pass") and i + 1 < args.len) {
            i += 1;
            pass_name = args[i];
        } else if (std.mem.eql(u8, arg, "--apply")) {
            apply = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            apply = false;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            target_path = arg;
        }
    }

    const pass = findPass(pass_name) orelse {
        std.debug.print("error: unknown rewrite pass '{s}' (run `home rewrite --list`)\n", .{pass_name});
        std.process.exit(1);
    };

    const path = target_path orelse {
        std.debug.print("error: missing target file path\n", .{});
        std.process.exit(1);
    };

    const source = try Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(8 * 1024 * 1024));
    defer allocator.free(source);

    var outcome = try applyPassAlloc(allocator, source, pass);
    defer outcome.deinit(allocator);

    for (outcome.notes) |n| {
        std.debug.print("{s}:{d}: note: {s}\n", .{ path, n.line, n.message });
    }

    if (apply and outcome.edits_applied > 0) {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = outcome.output });
        std.debug.print("rewrite({s}): applied {d} edit(s) to {s}\n", .{ pass.name, outcome.edits_applied, path });
    } else {
        std.debug.print("rewrite({s}): {d} edit(s) planned for {s} (dry-run; pass --apply to write)\n", .{ pass.name, outcome.edits_applied, path });
    }
}

test "rewrite_engine: respects identifier boundaries on .rename, applies .replace, and emits .note" {
    const alloc = std.testing.allocator;
    const pass = findPass("contracts-v1").?;

    const input =
        \\@no_alloc
        \\fn step(x: i32) -> i32
        \\  precondition x > 0
        \\  postcondition result >= x
        \\{
        \\    let my_precondition_flag = true
        \\    unsafe { return x }
        \\}
        \\
    ;

    var res = try applyPassAlloc(alloc, input, pass);
    defer res.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), res.edits_applied);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "@budget(max_heap_allocs: 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "requires x > 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.output, "ensures result >= x") != null);
    // Must NOT corrupt `my_precondition_flag`!
    try std.testing.expect(std.mem.indexOf(u8, res.output, "my_precondition_flag") != null);

    // Must emit advisory note on `unsafe {` line 7.
    try std.testing.expectEqual(@as(usize, 1), res.notes.len);
    try std.testing.expectEqual(@as(usize, 7), res.notes[0].line);
}
