const std = @import("std");
const Io = std.Io;
const linter_mod = @import("linter");
const Linter = linter_mod.Linter;
const LinterConfig = linter_mod.LinterConfig;
const LinterConfigLoader = linter_mod.LinterConfigLoader;
const pickier_bridge = linter_mod.pickier_bridge;
const Lexer = @import("lexer").Lexer;
const Parser = @import("parser").Parser;

const Color = enum {
    Reset,
    Red,
    Green,
    Yellow,
    Blue,
    Cyan,

    fn code(self: Color) []const u8 {
        return switch (self) {
            .Reset => "\x1b[0m",
            .Red => "\x1b[31m",
            .Green => "\x1b[32m",
            .Yellow => "\x1b[33m",
            .Blue => "\x1b[34m",
            .Cyan => "\x1b[36m",
        };
    }
};

pub fn lintCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, io: Io) !void {
    var fix_mode = false;
    var dry_run = false;
    var dead_mode = false;
    var reporter: pickier_bridge.Reporter = .stylish;
    var max_warnings: ?usize = null;
    var entry_names = std.ArrayList([]const u8).empty;
    defer entry_names.deinit(allocator);
    var file_paths = std.ArrayList([]const u8).empty;
    defer file_paths.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--fix")) {
            fix_mode = true;
        } else if (std.mem.eql(u8, arg, "--dry-run")) {
            dry_run = true;
        } else if (std.mem.eql(u8, arg, "--dead")) {
            dead_mode = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            reporter = .json;
        } else if (std.mem.startsWith(u8, arg, "--reporter=")) {
            const val = arg["--reporter=".len..];
            reporter = pickier_bridge.Reporter.parse(val) orelse {
                std.debug.print("{s}Error:{s} Unknown reporter '{s}' (expected stylish, compact, or json)\n", .{
                    Color.Red.code(), Color.Reset.code(), val,
                });
                return error.UnknownOption;
            };
        } else if (std.mem.eql(u8, arg, "--reporter")) {
            if (i + 1 >= args.len) return error.MissingArgument;
            i += 1;
            reporter = pickier_bridge.Reporter.parse(args[i]) orelse return error.UnknownOption;
        } else if (std.mem.eql(u8, arg, "--entry")) {
            if (i + 1 >= args.len) return error.MissingArgument;
            i += 1;
            try entry_names.append(allocator, args[i]);
        } else if (std.mem.startsWith(u8, arg, "--entry=")) {
            try entry_names.append(allocator, arg["--entry=".len..]);
        } else if (std.mem.eql(u8, arg, "--max-warnings")) {
            if (i + 1 >= args.len) return error.MissingArgument;
            i += 1;
            max_warnings = std.fmt.parseInt(usize, args[i], 10) catch return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, arg, "--max-warnings=")) {
            max_warnings = std.fmt.parseInt(usize, arg["--max-warnings=".len..], 10) catch return error.InvalidArgument;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            std.debug.print("{s}Error:{s} Unknown option '{s}'\n", .{ Color.Red.code(), Color.Reset.code(), arg });
            return error.UnknownOption;
        } else {
            try file_paths.append(allocator, arg);
        }
    }

    if (file_paths.items.len == 0) {
        std.debug.print("{s}Error:{s} 'lint' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
        return error.MissingFilePath;
    }

    var config_loader = LinterConfigLoader.init(allocator);
    var config = try config_loader.loadConfig(null);
    defer config.deinit();

    var total_errors: usize = 0;
    var total_warnings: usize = 0;

    var report_files = std.ArrayList(pickier_bridge.FileReport).empty;
    defer report_files.deinit(allocator);

    // Keep owned diagnostics alive until the structured report is printed.
    var owned_diag_slices = std.ArrayList([]linter_mod.LintDiagnostic).empty;
    defer {
        for (owned_diag_slices.items) |slice| {
            pickier_bridge.freePickierDiagnostics(allocator, slice);
        }
        owned_diag_slices.deinit(allocator);
    }

    for (file_paths.items) |path| {
        const source = Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err| {
            std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), path, err });
            return err;
        };
        defer allocator.free(source);

        // Route JS/TS files directly through ~/Code/Tools/pickier's native Zig engine (D018).
        if (pickier_bridge.isPickierCodePath(path)) {
            if (!pickier_bridge.has_pickier_native) {
                std.debug.print("{s}Note:{s} Built without pickier native module; run `bunx --bun pickier {s}` for TS/JS linting\n", .{
                    Color.Yellow.code(), Color.Reset.code(), path,
                });
                continue;
            }
            const pickier_diags = try pickier_bridge.lintWithPickierNative(allocator, path, source);
            try owned_diag_slices.append(allocator, pickier_diags);
            for (pickier_diags) |d| {
                if (d.severity == .error_) total_errors += 1 else total_warnings += 1;
            }
            try report_files.append(allocator, .{ .path = path, .diagnostics = pickier_diags });
            continue;
        }

        // `.home` / `.hm` path using Home's AST + semantic/dead-code rules with Pickier reporting & directives.
        var linter = Linter.init(allocator, config);
        defer linter.deinit();

        _ = try linter.lint(source);
        if (dead_mode) {
            _ = try linter.lintDeadCode(source, entry_names.items);
        }

        // Apply overlay-verified non-destructive auto-fixes for `.home` files.
        if (fix_mode) {
            const auto_fixed = try linter.autoFix();
            defer allocator.free(auto_fixed);

            if (!std.mem.eql(u8, auto_fixed, source)) {
                // Overlay parse check: refuse to write output that introduces parse errors.
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const aa = arena.allocator();

                var lexer = Lexer.init(aa, auto_fixed);
                const tokens = try lexer.tokenize();

                var parser = try Parser.init(aa, tokens.items);
                parser.source_text = auto_fixed;
                _ = try parser.parse();
                if (parser.errors.items.len > 0) {
                    std.debug.print("{s}Error:{s} Refusing to write auto-fixed output with parse errors in '{s}'\n", .{
                        Color.Red.code(), Color.Reset.code(), path,
                    });
                    return error.AutoFixParseFailed;
                }

                if (!dry_run) {
                    const target_path: [:0]const u8 = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch
                        try allocator.dupeSentinel(u8, path, 0);
                    defer allocator.free(target_path);
                    const target_perms: Io.File.Permissions = if (Io.Dir.cwd().statFile(io, target_path, .{})) |st|
                        st.permissions
                    else |_|
                        .default_file;

                    var rand_bytes: [8]u8 = undefined;
                    io.random(&rand_bytes);
                    const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
                    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.home-lint-{s}.tmp", .{ target_path, suffix });
                    defer allocator.free(tmp_path);
                    var tmp_created = false;
                    errdefer if (tmp_created) Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

                    {
                        const out_file = try Io.Dir.cwd().createFile(io, tmp_path, .{
                            .exclusive = true,
                            .permissions = target_perms,
                        });
                        tmp_created = true;
                        defer out_file.close(io);
                        try out_file.writeStreamingAll(io, auto_fixed);
                    }
                    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), target_path, io);
                    tmp_created = false;
                }

                // Re-lint the overlay/fixed buffer so remaining counts are exact.
                var post_linter = Linter.init(allocator, config);
                defer post_linter.deinit();
                const post_diags = try post_linter.lint(auto_fixed);
                var cloned = try allocator.alloc(linter_mod.LintDiagnostic, post_diags.len);
                for (post_diags, 0..) |d, idx| {
                    cloned[idx] = d;
                    cloned[idx].rule_id = try allocator.dupe(u8, d.rule_id);
                    cloned[idx].message = try allocator.dupe(u8, d.message);
                    cloned[idx].owns_message = true;
                    cloned[idx].fix = null;
                    if (d.severity == .error_) total_errors += 1 else total_warnings += 1;
                }
                try owned_diag_slices.append(allocator, cloned);
                try report_files.append(allocator, .{ .path = path, .diagnostics = cloned });
                continue;
            }
        }

        const diags = linter.diagnostics.items;
        var cloned = try allocator.alloc(linter_mod.LintDiagnostic, diags.len);
        for (diags, 0..) |d, idx| {
            cloned[idx] = d;
            cloned[idx].rule_id = try allocator.dupe(u8, d.rule_id);
            cloned[idx].message = try allocator.dupe(u8, d.message);
            cloned[idx].owns_message = true;
            cloned[idx].fix = null;
            if (d.severity == .error_) total_errors += 1 else total_warnings += 1;
        }
        try owned_diag_slices.append(allocator, cloned);
        try report_files.append(allocator, .{ .path = path, .diagnostics = cloned });
    }

    const rendered = try pickier_bridge.renderReportAlloc(allocator, report_files.items, reporter);
    defer allocator.free(rendered);
    if (rendered.len > 0) {
        std.debug.print("{s}", .{rendered});
    } else if (reporter != .json) {
        std.debug.print("{s}✓{s} No issues found\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    if (total_errors > 0) {
        return error.LintFailed;
    }
    if (max_warnings) |limit| {
        if (total_warnings > limit) return error.LintFailed;
    }
}
