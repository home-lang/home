const std = @import("std");
const Io = std.Io;
const linter_mod = @import("linter");
const Linter = linter_mod.Linter;
const LinterConfig = linter_mod.LinterConfig;
const LinterConfigLoader = linter_mod.LinterConfigLoader;
const Formatter = @import("formatter").Formatter;
const Lexer = @import("lexer").Lexer;
const Parser = @import("parser").Parser;

const Color = enum {
    Reset,
    Red,
    Green,
    Yellow,
    Blue,
    Magenta,
    Cyan,

    fn code(self: Color) []const u8 {
        return switch (self) {
            .Reset => "\x1b[0m",
            .Red => "\x1b[31m",
            .Green => "\x1b[32m",
            .Yellow => "\x1b[33m",
            .Blue => "\x1b[34m",
            .Magenta => "\x1b[35m",
            .Cyan => "\x1b[36m",
        };
    }
};

pub fn lintCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, io: Io) !void {
    var fix_mode = false;
    var file_paths = std.ArrayList([]const u8).empty;
    defer file_paths.deinit(allocator);

    // Parse arguments (collect all positional files and reject unknown flags)
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--fix")) {
            fix_mode = true;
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

    // Load config from project directory once
    var config_loader = LinterConfigLoader.init(allocator);
    var config = try config_loader.loadConfig(null);
    defer config.deinit();

    var total_errors: usize = 0;

    for (file_paths.items) |path| {
        const source = Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited) catch |err| {
            std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), path, err });
            return err;
        };
        defer allocator.free(source);

        var linter = Linter.init(allocator, config);
        defer linter.deinit();

        if (fix_mode) {
            std.debug.print("{s}Linting & Fixing:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), path });
        } else {
            std.debug.print("{s}Linting:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), path });
        }

        const diagnostics = try linter.lint(source);

        if (diagnostics.len == 0) {
            std.debug.print("{s}✓{s} No issues found\n", .{ Color.Green.code(), Color.Reset.code() });
            continue;
        }

        // Print diagnostics
        for (diagnostics) |diag| {
            const severity_color = switch (diag.severity) {
                .error_ => Color.Red,
                .warning => Color.Yellow,
                .info => Color.Cyan,
                .hint => Color.Reset,
            };

            std.debug.print(
                "{s}:{d}:{d} {s}{s}{s}: {s} [{s}]\n",
                .{
                    path,
                    diag.line,
                    diag.column,
                    severity_color.code(),
                    diag.severity.toString(),
                    Color.Reset.code(),
                    diag.message,
                    diag.rule_id,
                },
            );

            if (diag.fix) |fix| {
                std.debug.print("  {s}💡 {s}{s}\n", .{ Color.Cyan.code(), fix.message, Color.Reset.code() });
            }
        }

        // Count by severity
        var errors: usize = 0;
        var warnings: usize = 0;
        var info: usize = 0;
        var hints: usize = 0;

        for (diagnostics) |diag| {
            switch (diag.severity) {
                .error_ => errors += 1,
                .warning => warnings += 1,
                .info => info += 1,
                .hint => hints += 1,
            }
        }

        std.debug.print("\n{s}Summary:{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
        if (errors > 0) {
            std.debug.print("  {s}✗ {d} error(s){s}\n", .{ Color.Red.code(), errors, Color.Reset.code() });
        }
        if (warnings > 0) {
            std.debug.print("  {s}⚠ {d} warning(s){s}\n", .{ Color.Yellow.code(), warnings, Color.Reset.code() });
        }
        if (info > 0) {
            std.debug.print("  {s}ℹ {d} info{s}\n", .{ Color.Cyan.code(), info, Color.Reset.code() });
        }
        if (hints > 0) {
            std.debug.print("  {s}💡 {d} hint(s){s}\n", .{ Color.Reset.code(), hints, Color.Reset.code() });
        }

        // Apply non-destructive auto-fixes atomically via temp file + rename
        if (fix_mode) {
            std.debug.print("\n{s}Applying auto-fixes...{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });

            const auto_fixed = try linter.autoFix();
            defer allocator.free(auto_fixed);

            if (std.mem.eql(u8, auto_fixed, source)) {
                total_errors += errors;
                std.debug.print("{s}✓{s} No auto-fixable changes\n", .{ Color.Green.code(), Color.Reset.code() });
                continue;
            }

            // Verify auto-fixed output still parses cleanly before replacing user file
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const arena_allocator = arena.allocator();

            var lexer = Lexer.init(arena_allocator, auto_fixed);
            const tokens = try lexer.tokenize();

            var parser = try Parser.init(arena_allocator, tokens.items);
            parser.source_text = auto_fixed;
            _ = try parser.parse();
            if (parser.errors.items.len > 0) {
                std.debug.print("{s}Error:{s} Refusing to write auto-fixed output with parse errors\n", .{ Color.Red.code(), Color.Reset.code() });
                return error.AutoFixParseFailed;
            }

            // Resolve symlinks and preserve file permissions when writing atomically
            const target_path = Io.Dir.cwd().realPathFileAlloc(io, path, allocator) catch try allocator.dupe(u8, path);
            defer allocator.free(target_path);
            const target_perms: Io.File.Permissions = if (Io.Dir.cwd().statFile(io, target_path, .{})) |st|
                st.permissions
            else |_|
                .default_file;

            // Write atomically to a unique exclusive sibling temp file, then rename into place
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

            // Re-lint the fixed output so exit code reflects remaining errors
            var post_linter = Linter.init(allocator, config);
            defer post_linter.deinit();
            const post_diags = try post_linter.lint(auto_fixed);
            var remaining_errors: usize = 0;
            for (post_diags) |d| {
                if (d.severity == .error_) remaining_errors += 1;
            }
            total_errors += remaining_errors;

            std.debug.print("{s}✓{s} Fixed atomically\n", .{ Color.Green.code(), Color.Reset.code() });
        } else {
            total_errors += errors;
            if (errors > 0 or warnings > 0) {
                std.debug.print("\n{s}Tip:{s} Run with {s}--fix{s} to automatically fix issues\n", .{
                    Color.Cyan.code(),
                    Color.Reset.code(),
                    Color.Green.code(),
                    Color.Reset.code(),
                });
            }
        }
    }

    // Return an error so all defers run cleanly before exiting non-zero
    if (total_errors > 0) {
        return error.LintFailed;
    }
}
