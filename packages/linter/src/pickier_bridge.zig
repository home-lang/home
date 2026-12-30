//! Bridge reusing `~/Code/Tools/pickier`'s native Zig lint engine
//! (`packages/zig/src/native/pipeline.zig`) and shared Pickier reporter /
//! disable-directive conventions across both TS/JS and `.home` files (D018).

const std = @import("std");
const linter_build_options = @import("linter_build_options");
const linter_mod = @import("linter.zig");
const LintDiagnostic = linter_mod.LintDiagnostic;
const Severity = linter_mod.Severity;

pub const has_pickier_native: bool = linter_build_options.has_pickier_native;

pub const Reporter = enum {
    stylish,
    compact,
    json,

    pub fn parse(s: []const u8) ?Reporter {
        if (std.mem.eql(u8, s, "stylish")) return .stylish;
        if (std.mem.eql(u8, s, "compact")) return .compact;
        if (std.mem.eql(u8, s, "json")) return .json;
        return null;
    }
};

pub fn isHomePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".home") or std.mem.endsWith(u8, path, ".hm");
}

pub fn isPickierCodePath(path: []const u8) bool {
    const exts = [_][]const u8{ ".ts", ".js", ".tsx", ".jsx", ".mts", ".mjs", ".cts", ".cjs" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

/// Default Pickier rule set for zero-config in-process TS/JS linting.
const default_pickier_rule_ids = [_][]const u8{
    "general/no-unused-vars",
    "general/prefer-const",
    "general/prefer-template",
    "pickier/import-dedupe",
    "pickier/no-unused-imports",
    "style/no-trailing-spaces",
    "style/no-multiple-empty-lines",
    "style/no-mixed-spaces-and-tabs",
    "ts/no-require-imports",
    "ts/no-ts-export-equal",
    "eslint/no-var",
    "eslint/no-eval",
    "eslint/no-with",
    "eslint/use-isnan",
    "general/no-irregular-whitespace",
};

/// Run Pickier's native Zig lint engine in-process on a TS/JS file.
/// Returns owned diagnostics (caller frees via `freeDiagnostics`).
pub fn lintWithPickierNative(
    allocator: std.mem.Allocator,
    path: []const u8,
    source: []const u8,
) ![]LintDiagnostic {
    if (!has_pickier_native) return &.{};

    const pickier = @import("pickier_native");
    const SettingsPtr = @typeInfo(@TypeOf(pickier.lintFile)).@"fn".param_types[3].?;
    const Settings = std.meta.Child(SettingsPtr);
    const RuleSetting = std.meta.Child(@FieldType(Settings, "rules"));
    const Builtins = @FieldType(Settings, "builtins");
    const PickierSev = std.meta.Child(@FieldType(Builtins, "no_debugger"));

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var rules: [default_pickier_rule_ids.len]RuleSetting = undefined;
    for (default_pickier_rule_ids, 0..) |id, i| {
        rules[i] = .{
            .id = id,
            .severity = null,
            .options = null,
            .check_fn = null,
            .default_help = null,
        };
    }

    const settings: Settings = .{
        .quotes = .single,
        .indent = 2,
        .indent_style = .spaces,
        .builtins = .{
            .no_debugger = PickierSev.@"error",
            .no_cond_assign = PickierSev.@"error",
            .no_template_curly_in_string = PickierSev.warning,
        },
        .rules = &rules,
    };

    const issues = pickier.lintFile(aa, path, source, &settings) catch |err| switch (err) {
        error.Declined, error.UnsupportedRule => return &.{},
        else => return err,
    };

    var out = std.ArrayList(LintDiagnostic).empty;
    errdefer {
        for (out.items) |d| {
            if (d.owns_message) allocator.free(d.message);
            allocator.free(d.rule_id);
        }
        out.deinit(allocator);
    }

    for (issues) |issue| {
        const msg = try allocator.dupe(u8, issue.message);
        errdefer allocator.free(msg);
        const rid = try allocator.dupe(u8, issue.rule_id);
        errdefer allocator.free(rid);
        const sev: Severity = if (issue.severity == PickierSev.@"error") .error_ else .warning;
        try out.append(allocator, .{
            .rule_id = rid,
            .severity = sev,
            .message = msg,
            .line = issue.line,
            .column = issue.column,
            .end_line = issue.line,
            .end_column = issue.column + 1,
            .owns_message = true,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freePickierDiagnostics(allocator: std.mem.Allocator, diags: []LintDiagnostic) void {
    for (diags) |d| {
        if (d.owns_message) allocator.free(d.message);
        allocator.free(d.rule_id);
    }
    if (diags.len > 0) allocator.free(diags);
}

/// Check Pickier / ESLint disable directives (`// pickier-disable-next-line <rule>`
/// or `// eslint-disable-next-line <rule>` or `// pickier-disable` / `enable` blocks)
/// so `.home` rules obey the exact same suppression syntax as Pickier.
pub fn isLineSuppressed(source: []const u8, target_line: usize, rule_id: []const u8) bool {
    if (target_line == 0) return false;
    var block_disabled_all = false;
    var line_no: usize = 1;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| : (line_no += 1) {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line_no > target_line) break;

        if (findDirectivePayload(line, "pickier-disable-next-line") orelse
            findDirectivePayload(line, "eslint-disable-next-line")) |payload|
        {
            if (line_no + 1 == target_line and directiveMatchesRule(payload, rule_id)) {
                return true;
            }
            continue;
        }
        if (findDirectivePayload(line, "pickier-disable-line") orelse
            findDirectivePayload(line, "eslint-disable-line")) |payload|
        {
            if (line_no == target_line and directiveMatchesRule(payload, rule_id)) {
                return true;
            }
            continue;
        }
        if (findDirectivePayload(line, "pickier-enable") orelse
            findDirectivePayload(line, "eslint-enable")) |payload|
        {
            if (payload.len == 0 or directiveMatchesRule(payload, rule_id)) {
                block_disabled_all = false;
            }
            continue;
        }
        if (findDirectivePayload(line, "pickier-disable") orelse
            findDirectivePayload(line, "eslint-disable")) |payload|
        {
            if (payload.len == 0 or directiveMatchesRule(payload, rule_id)) {
                block_disabled_all = true;
            }
            continue;
        }
    }
    return block_disabled_all;
}

fn findDirectivePayload(line: []const u8, directive: []const u8) ?[]const u8 {
    const comment_pos = std.mem.indexOf(u8, line, "//") orelse return null;
    const after_slashes = std.mem.trimStart(u8, line[comment_pos + 2 ..], " \t");
    if (!std.mem.startsWith(u8, after_slashes, directive)) return null;
    const rest = after_slashes[directive.len..];
    if (rest.len > 0 and rest[0] != ' ' and rest[0] != '\t' and rest[0] != ':') return null;
    return std.mem.trim(u8, rest, " \t:");
}

fn directiveMatchesRule(payload: []const u8, rule_id: []const u8) bool {
    if (payload.len == 0) return true;
    var tok_it = std.mem.tokenizeAny(u8, payload, " ,\t");
    while (tok_it.next()) |tok| {
        if (std.mem.eql(u8, tok, rule_id)) return true;
        // Also allow bare suffix match (e.g. `silent-catch` for `home/silent-catch`).
        if (std.mem.indexOfScalar(u8, rule_id, '/')) |slash| {
            if (std.mem.eql(u8, tok, rule_id[slash + 1 ..])) return true;
        }
    }
    return false;
}

pub const FileReport = struct {
    path: []const u8,
    diagnostics: []const LintDiagnostic,
};

fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, c),
        }
    }
    try out.append(allocator, '"');
}

/// Render lint results matching Pickier's `stylish`, `compact`, and `json` reporters.
pub fn renderReportAlloc(
    allocator: std.mem.Allocator,
    files: []const FileReport,
    reporter: Reporter,
) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var total_errors: usize = 0;
    var total_warnings: usize = 0;
    for (files) |f| {
        for (f.diagnostics) |d| {
            if (d.severity == .error_) total_errors += 1 else total_warnings += 1;
        }
    }

    switch (reporter) {
        .json => {
            try out.appendSlice(allocator, "{\"errors\":");
            try out.print(allocator, "{d}", .{total_errors});
            try out.appendSlice(allocator, ",\"warnings\":");
            try out.print(allocator, "{d}", .{total_warnings});
            try out.appendSlice(allocator, ",\"issues\":[");
            var first = true;
            for (files) |f| {
                for (f.diagnostics) |d| {
                    if (!first) try out.append(allocator, ',');
                    first = false;
                    try out.appendSlice(allocator, "{\"filePath\":");
                    try appendJsonEscaped(allocator, &out, f.path);
                    try out.print(allocator, ",\"line\":{d},\"column\":{d},\"severity\":", .{ d.line, d.column });
                    try appendJsonEscaped(allocator, &out, d.severity.toString());
                    try out.appendSlice(allocator, ",\"ruleId\":");
                    try appendJsonEscaped(allocator, &out, d.rule_id);
                    try out.appendSlice(allocator, ",\"message\":");
                    try appendJsonEscaped(allocator, &out, d.message);
                    try out.append(allocator, '}');
                }
            }
            try out.appendSlice(allocator, "]}\n");
        },
        .compact => {
            for (files) |f| {
                for (f.diagnostics) |d| {
                    try out.print(allocator, "{s}:{d}:{d} {s} {s} {s}\n", .{
                        f.path,
                        d.line,
                        d.column,
                        d.severity.toString(),
                        d.rule_id,
                        d.message,
                    });
                }
            }
        },
        .stylish => {
            for (files) |f| {
                if (f.diagnostics.len == 0) continue;
                try out.print(allocator, "\n{s}\n", .{f.path});
                for (f.diagnostics) |d| {
                    try out.print(allocator, "  {d}:{d}  {s}  {s}  [{s}]\n", .{
                        d.line,
                        d.column,
                        d.severity.toString(),
                        d.message,
                        d.rule_id,
                    });
                }
            }
            const total = total_errors + total_warnings;
            if (total > 0) {
                try out.print(allocator, "\n✖ {d} {s} ({d} {s}, {d} {s})\n", .{
                    total,
                    if (total == 1) "problem" else "problems",
                    total_errors,
                    if (total_errors == 1) "error" else "errors",
                    total_warnings,
                    if (total_warnings == 1) "warning" else "warnings",
                });
            }
        },
    }

    return out.toOwnedSlice(allocator);
}

test "pickier_bridge: native engine catches var and debugger on TS input when linked" {
    if (!has_pickier_native) return;
    const diags = try lintWithPickierNative(
        std.testing.allocator,
        "sample.ts",
        "var x = 1;\ndebugger;\n",
    );
    defer freePickierDiagnostics(std.testing.allocator, diags);
    try std.testing.expect(diags.len >= 2);
}

test "pickier_bridge: disable directives suppress matching rules" {
    const src =
        \\// pickier-disable-next-line home/silent-catch
        \\catch {}
        \\// eslint-disable-next-line wildcard-enum-match
        \\_ => 0
    ;
    try std.testing.expect(isLineSuppressed(src, 2, "home/silent-catch"));
    try std.testing.expect(!isLineSuppressed(src, 2, "home/sleep-in-test"));
    try std.testing.expect(isLineSuppressed(src, 4, "home/wildcard-enum-match"));
}
