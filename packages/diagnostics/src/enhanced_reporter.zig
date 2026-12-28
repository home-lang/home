const std = @import("std");
const ast = @import("ast");
const diagnostics = @import("diagnostics.zig");
const Color = diagnostics.Color;
const Severity = diagnostics.Severity;
const suggestions = @import("suggestions.zig");
const colorizer = @import("colorizer.zig");

/// Enhanced diagnostic reporter with rich error messages
pub const EnhancedReporter = struct {
    allocator: std.mem.Allocator,
    source_files: std.StringHashMap([]const u8),
    use_color: bool = true,
    show_suggestions: bool = true,
    show_context: bool = true,
    context_lines: usize = 2,

    pub const Config = struct {
        use_color: bool = true,
        show_suggestions: bool = true,
        show_context: bool = true,
        context_lines: usize = 2,
    };

    pub const EnhancedDiagnostic = struct {
        severity: Severity,
        code: ?[]const u8 = null, // Error code like "E0308"
        message: []const u8,
        location: ast.SourceLocation,
        labels: []Label,
        notes: [][]const u8 = &.{},
        help: ?[]const u8 = null,
        suggestion: ?Suggestion = null,

        pub const Label = struct {
            location: ast.SourceLocation,
            message: []const u8,
            style: Style = .primary,

            pub const Style = enum {
                primary,
                secondary,
                note,
            };
        };

        pub const Suggestion = struct {
            message: []const u8,
            replacement: ?Replacement = null,

            pub const Replacement = struct {
                location: ast.SourceLocation,
                text: []const u8,
            };
        };

        pub fn deinit(self: *EnhancedDiagnostic, allocator: std.mem.Allocator) void {
            if (self.code) |code| allocator.free(code);
            allocator.free(self.message);
            for (self.labels) |label| {
                allocator.free(label.message);
            }
            allocator.free(self.labels);
            for (self.notes) |note| {
                allocator.free(note);
            }
            allocator.free(self.notes);
            if (self.help) |help| allocator.free(help);
            if (self.suggestion) |*sug| {
                allocator.free(sug.message);
                if (sug.replacement) |repl| {
                    allocator.free(repl.text);
                }
            }
        }
    };

    pub fn init(allocator: std.mem.Allocator, config: Config) EnhancedReporter {
        return .{
            .allocator = allocator,
            .source_files = std.StringHashMap([]const u8).init(allocator),
            .use_color = config.use_color,
            .show_suggestions = config.show_suggestions,
            .show_context = config.show_context,
            .context_lines = config.context_lines,
        };
    }

    pub fn deinit(self: *EnhancedReporter) void {
        var it = self.source_files.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.source_files.deinit();
    }

    /// Register source file for better error reporting
    pub fn registerSource(self: *EnhancedReporter, file_path: []const u8, source: []const u8) !void {
        const source_copy = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(source_copy);

        if (self.source_files.getPtr(file_path)) |existing| {
            self.allocator.free(existing.*);
            existing.* = source_copy;
            return;
        }

        const path_copy = try self.allocator.dupe(u8, file_path);
        errdefer self.allocator.free(path_copy);

        try self.source_files.put(path_copy, source_copy);
    }

    const BufWriter = struct {
        allocator: std.mem.Allocator,
        list: *std.ArrayList(u8),

        pub fn writeAll(self: BufWriter, bytes: []const u8) !void {
            try self.list.appendSlice(self.allocator, bytes);
        }

        pub fn print(self: BufWriter, comptime fmt: []const u8, args: anytype) !void {
            var stack_buf: [2048]u8 = undefined;
            const rendered = std.fmt.bufPrint(&stack_buf, fmt, args) catch |err| switch (err) {
                error.NoSpaceLeft => {
                    const heap = try std.fmt.allocPrint(self.allocator, fmt, args);
                    defer self.allocator.free(heap);
                    try self.list.appendSlice(self.allocator, heap);
                    return;
                },
            };
            try self.list.appendSlice(self.allocator, rendered);
        }
    };

    /// Report an enhanced diagnostic with location, code, source context, notes, help, and suggestions
    pub fn report(self: *EnhancedReporter, diagnostic: EnhancedDiagnostic, file_path: []const u8) !void {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        defer aw.deinit();
        const writer = &aw.writer;

        if (self.use_color) {
            if (diagnostic.code) |code| {
                try writer.print("{s}{s}[{s}]{s}: {s}\n", .{
                    Color.Bold.code(),
                    diagnostic.severity.label(),
                    code,
                    Color.Reset.code(),
                    diagnostic.message,
                });
            } else {
                try writer.print("{s}{s}{s}: {s}\n", .{
                    Color.Bold.code(),
                    diagnostic.severity.label(),
                    Color.Reset.code(),
                    diagnostic.message,
                });
            }
        } else {
            if (diagnostic.code) |code| {
                try writer.print("{s}[{s}]: {s}\n", .{ diagnostic.severity.label(), code, diagnostic.message });
            } else {
                try writer.print("{s}: {s}\n", .{ diagnostic.severity.label(), diagnostic.message });
            }
        }
        try self.printLocation(writer, file_path, diagnostic.location);
        if (self.show_context) try self.printSourceContext(writer, file_path, diagnostic);
        for (diagnostic.notes) |note| try self.printNote(writer, note);
        if (diagnostic.help) |help| try self.printHelp(writer, help);
        if (self.show_suggestions) {
            if (diagnostic.suggestion) |suggestion| {
                try self.printSuggestion(writer, suggestion, file_path);
            }
        }
        std.debug.print("{s}", .{aw.written()});
    }

    fn printLocation(self: *EnhancedReporter, writer: anytype, file_path: []const u8, location: ast.SourceLocation) !void {
        if (self.use_color) {
            try writer.print("  {s}-->{s} ", .{ Color.Blue.code(), Color.Reset.code() });
        } else {
            try writer.writeAll("  --> ");
        }

        try writer.print("{s}:{d}:{d}\n", .{ file_path, location.line, location.column });
    }

    fn printSourceContext(self: *EnhancedReporter, writer: anytype, file_path: []const u8, diagnostic: EnhancedDiagnostic) !void {
        const source = self.source_files.get(file_path) orelse return;

        // Get the lines we need to display
        var lines = std.mem.splitScalar(u8, source, '\n');
        var current_line: usize = 1;
        var line_contents: std.ArrayList([]const u8) = .empty;
        defer line_contents.deinit(self.allocator);

        while (lines.next()) |line| : (current_line += 1) {
            try line_contents.append(self.allocator, line);
        }

        const primary_line = diagnostic.location.line;
        const start_line = if (primary_line > self.context_lines) primary_line - self.context_lines else 1;
        const end_line = @min(primary_line + self.context_lines, line_contents.items.len);

        // Calculate max line number width for alignment
        const max_line_width = std.fmt.count("{d}", .{end_line});

        // Print gutter
        try self.printGutter(writer, max_line_width);

        // Print context lines
        var line_num = start_line;
        while (line_num <= end_line) : (line_num += 1) {
            const is_primary = line_num == primary_line;
            const line_content = if (line_num <= line_contents.items.len) line_contents.items[line_num - 1] else "";

            // Line number and content (right-aligned to `max_line_width`)
            const num_width = std.fmt.count("{d}", .{line_num});
            try writer.writeAll(" ");
            if (self.use_color) try writer.writeAll(Color.Blue.code());
            var pad: usize = max_line_width -| num_width;
            while (pad > 0) : (pad -= 1) try writer.writeAll(" ");
            try writer.print("{d}", .{line_num});
            if (self.use_color) {
                try writer.print("{s} {s}|{s} ", .{
                    Color.Reset.code(),
                    Color.Blue.code(),
                    if (is_primary) Color.Reset.code() else Color.Dim.code(),
                });
            } else {
                try writer.writeAll(" | ");
            }

            try writer.print("{s}\n", .{line_content});

            // Print caret/underline for primary line
            if (is_primary) {
                try self.printCarets(writer, diagnostic, line_content, max_line_width);
            }

            if (self.use_color) {
                try writer.writeAll(Color.Reset.code());
            }
        }

        // Final gutter
        try self.printGutter(writer, max_line_width);
    }

    fn printGutter(self: *EnhancedReporter, writer: anytype, width: usize) !void {
        if (self.use_color) {
            try writer.print("  {s}", .{Color.Blue.code()});
        } else {
            try writer.writeAll("  ");
        }

        var i: usize = 0;
        while (i < width) : (i += 1) {
            try writer.writeAll(" ");
        }

        if (self.use_color) {
            try writer.print("|{s}\n", .{Color.Reset.code()});
        } else {
            try writer.writeAll("|\n");
        }
    }

    fn printCarets(self: *EnhancedReporter, writer: anytype, diagnostic: EnhancedDiagnostic, line: []const u8, gutter_width: usize) !void {
        const col = diagnostic.location.column;

        // Print spaces before gutter (aligned with `" " + width + " | "` on source lines)
        try writer.writeAll("  ");
        var i: usize = 0;
        while (i < gutter_width) : (i += 1) {
            try writer.writeAll(" ");
        }
        try writer.writeAll("| ");

        // Print spaces up to error column (col is 1-based)
        const caret_offset = col -| 1;
        i = 0;
        while (i < caret_offset) : (i += 1) {
            if (i < line.len and line[i] == '\t') {
                try writer.writeAll("\t");
            } else {
                try writer.writeAll(" ");
            }
        }

        // Print carets
        if (self.use_color) {
            try writer.print("{s}{s}", .{ Color.Bold.code(), Color.Red.code() });
        }

        // Support multi-character spans by examining primary label
        var span_len: usize = 1; // Default to single character

        // Check if we have a primary label to get span info from (col is 1-based)
        const col0 = if (col > 0) col - 1 else 0;
        if (diagnostic.labels.len > 0) {
            const primary_label = diagnostic.labels[0];
            if (primary_label.style == .primary) {
                // For identifiers, span the whole identifier starting at col0
                if (col0 < line.len) {
                    var pos = col0;
                    while (pos < line.len and isIdentifierChar(line[pos])) {
                        pos += 1;
                    }
                    if (pos > col0) {
                        span_len = pos - col0;
                    }
                }
            }
        }

        // If still just 1, try to infer from context
        if (span_len == 1 and col0 < line.len) {
            // Check for common multi-char tokens
            if (col0 + 1 < line.len) {
                const two_char = line[col0 .. col0 + 2];
                // Check for two-character operators
                if (std.mem.eql(u8, two_char, "==") or
                    std.mem.eql(u8, two_char, "!=") or
                    std.mem.eql(u8, two_char, "<=") or
                    std.mem.eql(u8, two_char, ">=") or
                    std.mem.eql(u8, two_char, "&&") or
                    std.mem.eql(u8, two_char, "||") or
                    std.mem.eql(u8, two_char, "->"))
                {
                    span_len = 2;
                }
            }
        }

        // Print caret
        try writer.writeAll("^");

        // Print underline tildes
        i = 1;
        while (i < span_len) : (i += 1) {
            try writer.writeAll("~");
        }

        // Print primary label message
        if (diagnostic.labels.len > 0) {
            const primary_label = diagnostic.labels[0];
            if (primary_label.style == .primary) {
                try writer.print(" {s}", .{primary_label.message});
            }
        }

        if (self.use_color) {
            try writer.writeAll(Color.Reset.code());
        }

        try writer.writeAll("\n");
    }

    fn isIdentifierChar(c: u8) bool {
        return (c >= 'a' and c <= 'z') or
            (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or
            c == '_';
    }

    fn printNote(self: *EnhancedReporter, writer: anytype, note: []const u8) !void {
        if (self.use_color) {
            try writer.print("  {s}note:{s} {s}\n", .{ Color.Cyan.code(), Color.Reset.code(), note });
        } else {
            try writer.print("  note: {s}\n", .{note});
        }
    }

    fn printHelp(self: *EnhancedReporter, writer: anytype, help: []const u8) !void {
        if (self.use_color) {
            try writer.print("  {s}help:{s} {s}\n", .{ Color.Green.code(), Color.Reset.code(), help });
        } else {
            try writer.print("  help: {s}\n", .{help});
        }
    }

    fn printSuggestion(self: *EnhancedReporter, writer: anytype, suggestion: EnhancedDiagnostic.Suggestion, file_path: []const u8) !void {
        if (self.use_color) {
            try writer.print("\n  {s}help:{s} {s}\n", .{ Color.Green.code(), Color.Reset.code(), suggestion.message });
        } else {
            try writer.print("\n  help: {s}\n", .{suggestion.message});
        }

        if (suggestion.replacement) |replacement| {
            // Show the suggested fix
            try self.printLocation(writer, file_path, replacement.location);

            if (self.use_color) {
                try writer.print("   {s}|{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
                try writer.print("   {s}|{s} {s}{s}{s}\n", .{
                    Color.Blue.code(),
                    Color.Reset.code(),
                    Color.Green.code(),
                    replacement.text,
                    Color.Reset.code(),
                });
                try writer.print("   {s}|{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
            } else {
                try writer.writeAll("   |\n");
                try writer.print("   | {s}\n", .{replacement.text});
                try writer.writeAll("   |\n");
            }
        }
    }
};

test "EnhancedReporter registerSource and deinit free keys and values without leaks" {
    var reporter = EnhancedReporter.init(std.testing.allocator, .{});
    defer reporter.deinit();

    try reporter.registerSource("minimal.home", "export fn kernel_main(dtb: u64): void {}\n");
    try reporter.registerSource("minimal.home", "export fn kernel_main(dtb: u64): void { return }\n");
    try reporter.registerSource("other.home", "fn helper(): void {}\n");

    try std.testing.expectEqual(@as(usize, 2), reporter.source_files.count());
    try std.testing.expectEqualStrings(
        "export fn kernel_main(dtb: u64): void { return }\n",
        reporter.source_files.get("minimal.home").?,
    );
}
