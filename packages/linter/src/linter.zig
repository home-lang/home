const std = @import("std");
const ast = @import("ast");
const lexer_mod = @import("lexer");
const Token = lexer_mod.Token;
const TokenType = lexer_mod.TokenType;
const Lexer = lexer_mod.Lexer;
const Parser = @import("parser").Parser;

pub const LinterConfigLoader = @import("config_loader.zig").LinterConfigLoader;
pub const pickier_bridge = @import("pickier_bridge.zig");
pub const home_rules = @import("home_rules.zig");

pub const Severity = enum {
    error_,
    warning,
    info,
    hint,

    pub fn toString(self: Severity) []const u8 {
        return switch (self) {
            .error_ => "error",
            .warning => "warning",
            .info => "info",
            .hint => "hint",
        };
    }
};

pub const LintDiagnostic = struct {
    rule_id: []const u8,
    severity: Severity,
    message: []const u8,
    line: usize,
    column: usize,
    end_line: usize,
    end_column: usize,
    fix: ?Fix = null,
    owns_message: bool = false,

    pub const Fix = struct {
        message: []const u8,
        edits: []TextEdit,
    };

    pub const TextEdit = struct {
        start_line: usize,
        start_column: usize,
        end_line: usize,
        end_column: usize,
        new_text: []const u8,
        owns_new_text: bool = false,
    };
};

pub const RuleConfig = struct {
    enabled: bool = true,
    severity: Severity = .warning,
    auto_fix: bool = true,
};

pub const LinterConfig = struct {
    rules: std.StringHashMap(RuleConfig),
    max_line_length: usize = 100,
    indent_size: usize = 4,
    use_spaces: bool = true,
    trailing_comma: bool = true,
    semicolons: bool = false,
    quote_style: QuoteStyle = .double,

    pub const QuoteStyle = enum {
        single,
        double,
    };

    pub fn init(allocator: std.mem.Allocator) LinterConfig {
        return .{
            .rules = std.StringHashMap(RuleConfig).init(allocator),
        };
    }

    pub fn deinit(self: *LinterConfig) void {
        var it = self.rules.keyIterator();
        while (it.next()) |key_ptr| {
            self.rules.allocator.free(key_ptr.*);
        }
        self.rules.deinit();
    }

    pub fn setRule(self: *LinterConfig, rule_id: []const u8, config: RuleConfig) !void {
        if (self.rules.getPtr(rule_id)) |existing| {
            existing.* = config;
            return;
        }
        const owned_key = try self.rules.allocator.dupe(u8, rule_id);
        errdefer self.rules.allocator.free(owned_key);
        try self.rules.put(owned_key, config);
    }

    pub fn getRule(self: *const LinterConfig, rule_id: []const u8) ?RuleConfig {
        return self.rules.get(rule_id);
    }
};

pub const Linter = struct {
    allocator: std.mem.Allocator,
    config: LinterConfig,
    diagnostics: std.ArrayList(LintDiagnostic),
    source: []const u8,

    pub fn init(allocator: std.mem.Allocator, config: LinterConfig) Linter {
        return .{
            .allocator = allocator,
            .config = config,
            .diagnostics = std.ArrayList(LintDiagnostic).empty,
            .source = "",
        };
    }

    fn clearDiagnostics(self: *Linter) void {
        for (self.diagnostics.items) |diag| {
            if (diag.owns_message) self.allocator.free(diag.message);
            if (diag.fix) |fix| {
                for (fix.edits) |edit| {
                    if (edit.owns_new_text) self.allocator.free(edit.new_text);
                }
                self.allocator.free(fix.edits);
            }
        }
        self.diagnostics.clearRetainingCapacity();
    }

    pub fn deinit(self: *Linter) void {
        self.clearDiagnostics();
        self.diagnostics.deinit(self.allocator);
    }

    pub fn lint(self: *Linter, source: []const u8) ![]LintDiagnostic {
        self.source = source;
        self.clearDiagnostics();

        // Tokenize the source code first
        var lexer = Lexer.init(self.allocator, source);
        var tokens = try lexer.tokenize();
        defer tokens.deinit(self.allocator);

        // Parse the tokens
        var parser = try Parser.init(self.allocator, tokens.items);
        defer parser.deinit();

        const program = parser.parse() catch {
            // If parsing fails, return syntax errors
            return self.diagnostics.items;
        };
        defer program.deinit(self.allocator);

        // Run all enabled rules (reusing the single token slice across all token-based rules)
        try self.checkNoUnusedVariables(program, tokens.items);
        try self.checkNoConsoleLog(program);
        try self.checkPreferConst(program);
        try self.checkNoVarKeyword(program);
        try self.checkCamelCase(program);
        try self.checkNoTrailingSpaces();
        try self.checkMaxLineLength();
        try self.checkConsistentIndentation();
        try self.checkNoMultipleEmptyLines();
        try self.checkEofNewline();
        try self.checkNoMixedSpacesAndTabs();
        try self.checkQuoteStyle(program, tokens.items);
        try self.checkSemicolons(program, tokens.items);
        try self.checkTrailingComma(program, tokens.items);
        try self.checkNoShadowedVariables(program);
        try self.checkExplicitReturnTypes(program);
        try self.checkNoMagicNumbers(program);
        try self.checkPreferTemplateStrings(program);
        try self.checkNoEmptyBlocks(program);
        try self.checkConsistentBraceStyle(program);
        try self.checkNoUnreachableCode(program);
        try home_rules.runSemanticRules(self.allocator, source, program, &self.diagnostics);

        // Filter out any diagnostics suppressed by Pickier/ESLint disable directives.
        var write_idx: usize = 0;
        for (self.diagnostics.items) |diag| {
            if (pickier_bridge.isLineSuppressed(source, diag.line, diag.rule_id)) {
                if (diag.owns_message) self.allocator.free(diag.message);
                if (diag.fix) |fix| {
                    for (fix.edits) |edit| {
                        if (edit.owns_new_text) self.allocator.free(edit.new_text);
                    }
                    self.allocator.free(fix.edits);
                }
                continue;
            }
            self.diagnostics.items[write_idx] = diag;
            write_idx += 1;
        }
        self.diagnostics.items.len = write_idx;

        return self.diagnostics.items;
    }

    /// Run whole-module dead-code reachability analysis (`home lint --dead`).
    pub fn lintDeadCode(self: *Linter, source: []const u8, entry_names: []const []const u8) ![]LintDiagnostic {
        self.source = source;
        var lexer = Lexer.init(self.allocator, source);
        var tokens = try lexer.tokenize();
        defer tokens.deinit(self.allocator);

        var parser = try Parser.init(self.allocator, tokens.items);
        defer parser.deinit();

        const program = parser.parse() catch return self.diagnostics.items;
        defer program.deinit(self.allocator);

        try home_rules.runDeadCodeCheck(self.allocator, source, program, entry_names, &self.diagnostics);
        return self.diagnostics.items;
    }

    fn lineColToOffset(source: []const u8, target_line: usize, target_col: usize) ?usize {
        if (target_line == 0 or target_col == 0) return null;
        var line: usize = 1;
        var offset: usize = 0;
        while (line < target_line and offset < source.len) : (offset += 1) {
            if (source[offset] == '\n') line += 1;
        }
        if (line != target_line) return null;
        const col_offset = offset + (target_col - 1);
        if (col_offset > source.len) return null;
        return col_offset;
    }

    pub fn autoFix(self: *Linter) ![]const u8 {
        var fixed_source = std.ArrayList(u8).empty;
        errdefer fixed_source.deinit(self.allocator);

        try fixed_source.appendSlice(self.allocator, self.source);

        // Sort diagnostics by position (reverse order for safe in-place editing)
        const Context = struct {};
        std.mem.sort(LintDiagnostic, self.diagnostics.items, Context{}, struct {
            fn lessThan(_: Context, a: LintDiagnostic, b: LintDiagnostic) bool {
                if (a.line != b.line) return a.line > b.line;
                return a.column > b.column;
            }
        }.lessThan);

        // Apply non-overlapping text edits in reverse document order
        var last_applied_start: usize = fixed_source.items.len;
        for (self.diagnostics.items) |diag| {
            if (diag.fix) |fix| {
                const rule_config = self.config.getRule(diag.rule_id) orelse continue;
                if (!rule_config.auto_fix) continue;

                for (fix.edits) |edit| {
                    const start_off = lineColToOffset(fixed_source.items, edit.start_line, edit.start_column) orelse continue;
                    const end_off = lineColToOffset(fixed_source.items, edit.end_line, edit.end_column) orelse continue;
                    if (start_off > end_off or end_off > last_applied_start) continue;
                    try fixed_source.replaceRange(self.allocator, start_off, end_off - start_off, edit.new_text);
                    last_applied_start = start_off;
                }
            }
        }

        return fixed_source.toOwnedSlice(self.allocator);
    }

    // Rule implementations

    fn checkNoUnusedVariables(self: *Linter, program: *ast.Program, tokens: []const @import("lexer").Token) !void {
        const rule_id = "no-unused-vars";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;
        _ = program;

        // Token-based scan: catches the common case (let/const binding never
        // referenced again). Full AST scope tracking lives in the type checker.
        var rule = @import("rules/unused_variable.zig").UnusedVariable.init(.{});
        const errors = rule.check(self.allocator, tokens) catch return;
        defer {
            for (errors) |*err| err.deinit(self.allocator);
            self.allocator.free(errors);
        }

        for (errors) |err| {
            try self.diagnostics.append(self.allocator, .{
                .rule_id = rule_id,
                .severity = switch (err.severity) {
                    .Error => .error_,
                    .Warning => .warning,
                    .Info => .info,
                },
                .message = try self.allocator.dupe(u8, err.message),
                .line = err.line,
                .column = err.column,
                .end_line = err.line,
                .end_column = err.column + 1,
                .fix = null,
                .owns_message = true,
            });
        }
    }

    fn checkDeadCodeAfterReturn(self: *Linter, program: *ast.Program, tokens: []const @import("lexer").Token) !void {
        const rule_id = "no-unreachable";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;
        _ = program;

        var rule = @import("rules/dead_code_after_return.zig").DeadCodeAfterReturn.init();
        const errors = rule.check(self.allocator, tokens) catch return;
        defer {
            for (errors) |*err| err.deinit(self.allocator);
            self.allocator.free(errors);
        }

        for (errors) |err| {
            try self.diagnostics.append(self.allocator, .{
                .rule_id = rule_id,
                .severity = switch (err.severity) {
                    .Error => .error_,
                    .Warning => .warning,
                    .Info => .info,
                },
                .message = try self.allocator.dupe(u8, err.message),
                .line = err.line,
                .column = err.column,
                .end_line = err.line,
                .end_column = err.column + 1,
                .fix = null,
                .owns_message = true,
            });
        }
    }

    fn checkNoConsoleLog(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-console";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        _ = program;
        // Implementation would traverse AST looking for console.log calls
    }

    fn checkPreferConst(self: *Linter, program: *ast.Program) !void {
        const rule_id = "prefer-const";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        _ = program;
        // Check for 'let' declarations that are never reassigned
    }

    fn checkNoVarKeyword(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-var";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        _ = program;
        // Check for 'var' keyword usage
    }

    fn checkCamelCase(self: *Linter, program: *ast.Program) !void {
        const rule_id = "camelcase";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        _ = program;
        // Check identifier naming conventions
    }

    fn checkNoTrailingSpaces(self: *Linter) !void {
        const rule_id = "no-trailing-spaces";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var line_num: usize = 1;
        var line_start: usize = 0;

        var i: usize = 0;
        while (i <= self.source.len) : (i += 1) {
            const is_eol = (i == self.source.len) or (self.source[i] == '\n');
            if (is_eol) {
                var line_end = i;
                if (line_end > line_start and self.source[line_end - 1] == '\r') {
                    line_end -= 1;
                }
                if (line_end > line_start and (self.source[line_end - 1] == ' ' or self.source[line_end - 1] == '\t')) {
                    var ws_start = line_end;
                    while (ws_start > line_start and (self.source[ws_start - 1] == ' ' or self.source[ws_start - 1] == '\t')) {
                        ws_start -= 1;
                    }

                    const start_col = (ws_start - line_start) + 1;
                    const end_col = (line_end - line_start) + 1;

                    const edits = try self.allocator.alloc(LintDiagnostic.TextEdit, 1);
                    edits[0] = .{
                        .start_line = line_num,
                        .start_column = start_col,
                        .end_line = line_num,
                        .end_column = end_col,
                        .new_text = "",
                    };

                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = config.severity,
                        .message = "Trailing whitespace detected",
                        .line = line_num,
                        .column = start_col,
                        .end_line = line_num,
                        .end_column = end_col,
                        .fix = .{
                            .message = "Remove trailing whitespace",
                            .edits = edits,
                        },
                    });
                }

                line_num += 1;
                line_start = i + 1;
            }
        }
    }

    fn checkMaxLineLength(self: *Linter) !void {
        const rule_id = "max-line-length";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var line_num: usize = 1;
        var line_start: usize = 0;

        var i: usize = 0;
        while (i <= self.source.len) : (i += 1) {
            if (i == self.source.len or self.source[i] == '\n') {
                var line_end = i;
                if (line_end > line_start and self.source[line_end - 1] == '\r') line_end -= 1;
                const line_length = line_end - line_start;
                if (line_length > self.config.max_line_length) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Line exceeds maximum length of {d} characters (current: {d})",
                        .{ self.config.max_line_length, line_length },
                    );
                    errdefer self.allocator.free(msg);
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = config.severity,
                        .message = msg,
                        .line = line_num,
                        .column = 1,
                        .end_line = line_num,
                        .end_column = line_length,
                        .owns_message = true,
                    });
                }
                line_num += 1;
                line_start = i + 1;
            }
        }
    }

    fn checkConsistentIndentation(self: *Linter) !void {
        const rule_id = "indent";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var line_num: usize = 1;
        var line_start: usize = 0;

        for (self.source, 0..) |char, i| {
            if (char == '\n') {
                line_num += 1;
                line_start = i + 1;
            } else if (i == line_start) {
                // Check indentation at start of line
                var indent_spaces: usize = 0;
                var indent_tabs: usize = 0;
                var j = i;

                while (j < self.source.len and (self.source[j] == ' ' or self.source[j] == '\t')) : (j += 1) {
                    if (self.source[j] == ' ') {
                        indent_spaces += 1;
                    } else {
                        indent_tabs += 1;
                    }
                }

                if (self.config.use_spaces and indent_tabs > 0) {
                    const edits = try self.allocator.alloc(LintDiagnostic.TextEdit, 1);
                    errdefer self.allocator.free(edits);
                    // Replace the entire leading whitespace span (spaces + tabs) so mixed
                    // indentation is normalized cleanly without corrupting code.
                    const tab_spaces: usize = @as(usize, indent_tabs) *| @as(usize, self.config.indent_size);
                    const total_spaces: usize = indent_spaces +| tab_spaces;
                    const spaces = try self.allocator.alloc(u8, total_spaces);
                    errdefer self.allocator.free(spaces);
                    @memset(spaces, ' ');

                    const leading_ws_len = indent_spaces + indent_tabs;
                    const fix = LintDiagnostic.Fix{
                        .message = "Replace tabs with spaces",
                        .edits = edits,
                    };
                    fix.edits[0] = .{
                        .start_line = line_num,
                        .start_column = 1,
                        .end_line = line_num,
                        .end_column = leading_ws_len + 1,
                        .new_text = spaces,
                        .owns_new_text = true,
                    };

                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = config.severity,
                        .message = "Expected spaces for indentation",
                        .line = line_num,
                        .column = 1,
                        .end_line = line_num,
                        .end_column = leading_ws_len + 1,
                        .fix = fix,
                    });
                }
            }
        }
    }

    fn checkNoMultipleEmptyLines(self: *Linter) !void {
        const rule_id = "no-multiple-empty-lines";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var line_num: usize = 1;
        var empty_lines: usize = 0;
        var line_start: usize = 0;

        for (self.source, 0..) |char, i| {
            if (char == '\n') {
                var line_end = i;
                if (line_end > line_start and self.source[line_end - 1] == '\r') {
                    line_end -= 1;
                }
                const line_length = line_end - line_start;
                if (line_length == 0) {
                    empty_lines += 1;
                    if (empty_lines > 1) {
                        try self.diagnostics.append(self.allocator, .{
                            .rule_id = rule_id,
                            .severity = config.severity,
                            .message = "Multiple consecutive empty lines",
                            .line = line_num,
                            .column = 1,
                            .end_line = line_num,
                            .end_column = 1,
                        });
                    }
                } else {
                    empty_lines = 0;
                }
                line_num += 1;
                line_start = i + 1;
            }
        }
    }

    fn checkEofNewline(self: *Linter) !void {
        const rule_id = "eol-last";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        if (self.source.len > 0 and self.source[self.source.len - 1] != '\n') {
            // Compute real 1-based `(last_line, last_col)` so `lineColToOffset` accepts the fix.
            var last_line: usize = 1;
            var last_line_start: usize = 0;
            for (self.source, 0..) |ch, idx| {
                if (ch == '\n') {
                    last_line += 1;
                    last_line_start = idx + 1;
                }
            }
            const last_col: usize = (self.source.len - last_line_start) + 1;

            const fix = LintDiagnostic.Fix{
                .message = "Add newline at end of file",
                .edits = try self.allocator.alloc(LintDiagnostic.TextEdit, 1),
            };
            fix.edits[0] = .{
                .start_line = last_line,
                .start_column = last_col,
                .end_line = last_line,
                .end_column = last_col,
                .new_text = "\n",
            };

            try self.diagnostics.append(self.allocator, .{
                .rule_id = rule_id,
                .severity = config.severity,
                .message = "Missing newline at end of file",
                .line = last_line,
                .column = last_col,
                .end_line = last_line,
                .end_column = last_col,
                .fix = fix,
            });
        }
    }

    fn checkNoMixedSpacesAndTabs(self: *Linter) !void {
        const rule_id = "no-mixed-spaces-and-tabs";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var line_num: usize = 1;
        var line_start: usize = 0;

        for (self.source, 0..) |char, i| {
            if (char == '\n') {
                line_num += 1;
                line_start = i + 1;
            } else if (i == line_start) {
                var has_spaces = false;
                var has_tabs = false;
                var j = i;

                while (j < self.source.len and (self.source[j] == ' ' or self.source[j] == '\t')) : (j += 1) {
                    if (self.source[j] == ' ') has_spaces = true;
                    if (self.source[j] == '\t') has_tabs = true;
                }

                if (has_spaces and has_tabs) {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = config.severity,
                        .message = "Mixed spaces and tabs in indentation",
                        .line = line_num,
                        .column = 1,
                        .end_line = line_num,
                        .end_column = j - line_start + 1,
                    });
                }
            }
        }
    }

    fn checkQuoteStyle(self: *Linter, program: *ast.Program, tokens: []const @import("lexer").Token) !void {
        const rule_id = "quotes";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;
        _ = program;

        const want_char: u8 = if (self.config.quote_style == .single) '\'' else '"';
        for (tokens) |tok| {
            if (tok.type != .String or tok.lexeme.len < 2) continue;
            const quote = tok.lexeme[0];
            if ((quote == '"' or quote == '\'') and quote != want_char) {
                try self.diagnostics.append(self.allocator, .{
                    .rule_id = rule_id,
                    .severity = config.severity,
                    .message = if (self.config.quote_style == .single)
                        "Strings must use single quotes"
                    else
                        "Strings must use double quotes",
                    .line = tok.line,
                    .column = tok.column,
                    .end_line = tok.line,
                    .end_column = tok.column + tok.lexeme.len,
                });
            }
        }
    }

    fn checkSemicolons(self: *Linter, program: *ast.Program, tokens: []const @import("lexer").Token) !void {
        const rule_id = "semi";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        _ = program;

        // Check for unnecessary/missing semicolons based on style
        const style: @import("rules/semicolon_style.zig").SemicolonStyle.Config.Style =
            if (self.config.semicolons) .always else .optional;

        var rule = @import("rules/semicolon_style.zig").SemicolonStyle.init(.{
            .style = style,
        });

        const errors = rule.check(self.allocator, tokens) catch return;
        defer {
            for (errors) |*err| {
                err.deinit(self.allocator);
            }
            self.allocator.free(errors);
        }

        // Convert semicolon errors to linter diagnostics
        for (errors) |err| {
            try self.diagnostics.append(self.allocator, .{
                .rule_id = rule_id,
                .severity = switch (err.severity) {
                    .Error => .error_,
                    .Warning => .warning,
                    .Info => .info,
                },
                .message = try self.allocator.dupe(u8, err.message),
                .line = err.line,
                .column = err.column,
                .end_line = err.line,
                .end_column = err.column + 1,
                .fix = null,
                .owns_message = true,
            });
        }
    }

    fn checkTrailingComma(self: *Linter, program: *ast.Program, tokens: []const @import("lexer").Token) !void {
        const rule_id = "comma-dangle";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;
        _ = program;

        if (tokens.len < 2) return;
        for (0..tokens.len - 1) |i| {
            const cur = tokens[i];
            const next = tokens[i + 1];
            const is_close = next.type == .RightBracket or next.type == .RightBrace or next.type == .RightParen;
            if (!is_close) continue;
            if (!self.config.trailing_comma and cur.type == .Comma) {
                try self.diagnostics.append(self.allocator, .{
                    .rule_id = rule_id,
                    .severity = config.severity,
                    .message = "Unexpected trailing comma",
                    .line = cur.line,
                    .column = cur.column,
                    .end_line = cur.line,
                    .end_column = cur.column + 1,
                });
            }
        }
    }

    fn checkNoShadowedVariables(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-shadow";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        var outer_scopes = std.ArrayList(std.StringHashMapUnmanaged(void)).empty;
        defer {
            for (outer_scopes.items) |*s| s.deinit(self.allocator);
            outer_scopes.deinit(self.allocator);
        }
        try outer_scopes.append(self.allocator, .{});
        try self.scanShadowStmts(program.statements, &outer_scopes, rule_id, config.severity);
    }

    fn scanShadowStmts(
        self: *Linter,
        stmts: []const ast.Stmt,
        scopes: *std.ArrayList(std.StringHashMapUnmanaged(void)),
        rule_id: []const u8,
        severity: Severity,
    ) !void {
        for (stmts) |stmt| {
            switch (stmt) {
                .LetDecl => |let_decl| {
                    if (scopes.items.len > 1) {
                        var shadowed = false;
                        for (scopes.items[0 .. scopes.items.len - 1]) |parent| {
                            if (parent.contains(let_decl.name)) {
                                shadowed = true;
                                break;
                            }
                        }
                        if (shadowed) {
                            const msg = try std.fmt.allocPrint(self.allocator, "Variable '{s}' shadows an outer binding", .{let_decl.name});
                            try self.diagnostics.append(self.allocator, .{
                                .rule_id = rule_id,
                                .severity = severity,
                                .message = msg,
                                .line = let_decl.node.loc.line,
                                .column = let_decl.node.loc.column,
                                .end_line = let_decl.node.loc.line,
                                .end_column = let_decl.node.loc.column + let_decl.name.len,
                                .owns_message = true,
                            });
                        }
                    }
                    try scopes.items[scopes.items.len - 1].put(self.allocator, let_decl.name, {});
                },
                .FnDecl => |fn_decl| {
                    try scopes.append(self.allocator, .{});
                    defer {
                        var popped = scopes.pop().?;
                        popped.deinit(self.allocator);
                    }
                    for (fn_decl.params) |p| {
                        try scopes.items[scopes.items.len - 1].put(self.allocator, p.name, {});
                    }
                    try self.scanShadowStmts(fn_decl.body.statements, scopes, rule_id, severity);
                },
                .BlockStmt => |blk| {
                    try scopes.append(self.allocator, .{});
                    defer {
                        var popped = scopes.pop().?;
                        popped.deinit(self.allocator);
                    }
                    try self.scanShadowStmts(blk.statements, scopes, rule_id, severity);
                },
                .IfStmt => |if_stmt| {
                    try scopes.append(self.allocator, .{});
                    try self.scanShadowStmts(if_stmt.then_block.statements, scopes, rule_id, severity);
                    var popped = scopes.pop().?;
                    popped.deinit(self.allocator);
                    if (if_stmt.else_block) |eb| {
                        try scopes.append(self.allocator, .{});
                        defer {
                            var ep = scopes.pop().?;
                            ep.deinit(self.allocator);
                        }
                        try self.scanShadowStmts(eb.statements, scopes, rule_id, severity);
                    }
                },
                .WhileStmt => |w| {
                    try scopes.append(self.allocator, .{});
                    defer {
                        var wp = scopes.pop().?;
                        wp.deinit(self.allocator);
                    }
                    try self.scanShadowStmts(w.body.statements, scopes, rule_id, severity);
                },
                .ForStmt => |f| {
                    try scopes.append(self.allocator, .{});
                    defer {
                        var fp = scopes.pop().?;
                        fp.deinit(self.allocator);
                    }
                    try self.scanShadowStmts(f.body.statements, scopes, rule_id, severity);
                },
                else => {},
            }
        }
    }

    fn checkExplicitReturnTypes(self: *Linter, program: *ast.Program) !void {
        const rule_id = "explicit-function-return-type";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        for (program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| try self.checkFnReturnType(fn_decl, rule_id, config.severity),
                .ImplDecl => |impl_decl| {
                    for (impl_decl.methods) |m| try self.checkFnReturnType(m, rule_id, config.severity);
                },
                .StructDecl => |sd| {
                    for (sd.methods) |m| try self.checkFnReturnType(m, rule_id, config.severity);
                },
                else => {},
            }
        }
    }

    fn checkFnReturnType(self: *Linter, fn_decl: *const ast.FnDecl, rule_id: []const u8, severity: Severity) !void {
        if (fn_decl.return_type != null) return;
        if (fn_decl.is_test or std.mem.eql(u8, fn_decl.name, "main")) return;
        // Only require an explicit return type when the function returns a value
        var returns_value = false;
        for (fn_decl.body.statements) |s| {
            if (s == .ReturnStmt and s.ReturnStmt.value != null) {
                returns_value = true;
                break;
            }
        }
        if (!returns_value) return;
        try self.diagnostics.append(self.allocator, .{
            .rule_id = rule_id,
            .severity = severity,
            .message = "Missing explicit return type on function returning a value",
            .line = fn_decl.node.loc.line,
            .column = fn_decl.node.loc.column,
            .end_line = fn_decl.node.loc.line,
            .end_column = fn_decl.node.loc.column + fn_decl.name.len,
        });
    }

    fn checkNoMagicNumbers(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-magic-numbers";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        for (program.statements) |stmt| {
            try self.scanMagicStmt(stmt, rule_id, config.severity);
        }
    }

    fn scanMagicStmt(self: *Linter, stmt: ast.Stmt, rule_id: []const u8, severity: Severity) !void {
        switch (stmt) {
            .LetDecl => |ld| {
                // Const / top-level bindings naming numbers are the intended way to avoid magic numbers
                if (!ld.is_mutable) return;
                if (ld.value) |v| try self.scanMagicExpr(v, rule_id, severity);
            },
            .ExprStmt => |e| try self.scanMagicExpr(e, rule_id, severity),
            .ReturnStmt => |r| if (r.value) |v| try self.scanMagicExpr(v, rule_id, severity),
            .FnDecl => |f| for (f.body.statements) |s| try self.scanMagicStmt(s, rule_id, severity),
            .BlockStmt => |b| for (b.statements) |s| try self.scanMagicStmt(s, rule_id, severity),
            .IfStmt => |i| {
                try self.scanMagicExpr(i.condition, rule_id, severity);
                for (i.then_block.statements) |s| try self.scanMagicStmt(s, rule_id, severity);
                if (i.else_block) |eb| for (eb.statements) |s| try self.scanMagicStmt(s, rule_id, severity);
            },
            .WhileStmt => |w| {
                try self.scanMagicExpr(w.condition, rule_id, severity);
                for (w.body.statements) |s| try self.scanMagicStmt(s, rule_id, severity);
            },
            else => {},
        }
    }

    fn scanMagicExpr(self: *Linter, expr: *const ast.Expr, rule_id: []const u8, severity: Severity) !void {
        switch (expr.*) {
            .IntegerLiteral => |lit| {
                if (lit.value == -1 or lit.value == 0 or lit.value == 1 or lit.value == 2) return;
                try self.diagnostics.append(self.allocator, .{
                    .rule_id = rule_id,
                    .severity = severity,
                    .message = "Avoid magic number; extract into a named constant",
                    .line = lit.node.loc.line,
                    .column = lit.node.loc.column,
                    .end_line = lit.node.loc.line,
                    .end_column = lit.node.loc.column + 1,
                });
            },
            .BinaryExpr => |b| {
                try self.scanMagicExpr(b.left, rule_id, severity);
                try self.scanMagicExpr(b.right, rule_id, severity);
            },
            .CallExpr => |c| {
                for (c.args) |a| try self.scanMagicExpr(a, rule_id, severity);
            },
            else => {},
        }
    }

    fn checkPreferTemplateStrings(self: *Linter, program: *ast.Program) !void {
        const rule_id = "prefer-template";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        for (program.statements) |stmt| {
            try self.scanTemplateStmt(stmt, rule_id, config.severity);
        }
    }

    fn scanTemplateStmt(self: *Linter, stmt: ast.Stmt, rule_id: []const u8, severity: Severity) !void {
        switch (stmt) {
            .LetDecl => |ld| if (ld.value) |v| try self.scanTemplateExpr(v, rule_id, severity),
            .ExprStmt => |e| try self.scanTemplateExpr(e, rule_id, severity),
            .ReturnStmt => |r| if (r.value) |v| try self.scanTemplateExpr(v, rule_id, severity),
            .FnDecl => |f| for (f.body.statements) |s| try self.scanTemplateStmt(s, rule_id, severity),
            .BlockStmt => |b| for (b.statements) |s| try self.scanTemplateStmt(s, rule_id, severity),
            .IfStmt => |i| {
                for (i.then_block.statements) |s| try self.scanTemplateStmt(s, rule_id, severity);
                if (i.else_block) |eb| for (eb.statements) |s| try self.scanTemplateStmt(s, rule_id, severity);
            },
            else => {},
        }
    }

    fn scanTemplateExpr(self: *Linter, expr: *const ast.Expr, rule_id: []const u8, severity: Severity) !void {
        switch (expr.*) {
            .BinaryExpr => |b| {
                if (b.op == .Add and ((b.left.* == .StringLiteral and b.right.* != .StringLiteral) or
                    (b.right.* == .StringLiteral and b.left.* != .StringLiteral)))
                {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = severity,
                        .message = "Prefer string interpolation over '+' concatenation",
                        .line = b.node.loc.line,
                        .column = b.node.loc.column,
                        .end_line = b.node.loc.line,
                        .end_column = b.node.loc.column + 1,
                    });
                    return;
                }
                try self.scanTemplateExpr(b.left, rule_id, severity);
                try self.scanTemplateExpr(b.right, rule_id, severity);
            },
            .CallExpr => |c| for (c.args) |a| try self.scanTemplateExpr(a, rule_id, severity),
            else => {},
        }
    }

    fn checkNoEmptyBlocks(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-empty";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        for (program.statements) |stmt| {
            try self.scanEmptyBlockStmt(stmt, rule_id, config.severity);
        }
    }

    fn scanEmptyBlockStmt(self: *Linter, stmt: ast.Stmt, rule_id: []const u8, severity: Severity) !void {
        switch (stmt) {
            .BlockStmt => |b| {
                if (b.statements.len == 0) {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = severity,
                        .message = "Empty block statement",
                        .line = b.node.loc.line,
                        .column = b.node.loc.column,
                        .end_line = b.node.loc.line,
                        .end_column = b.node.loc.column + 2,
                    });
                } else {
                    for (b.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                }
            },
            .FnDecl => |f| {
                if (!f.is_extern and !f.is_forward_decl) {
                    for (f.body.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                }
            },
            .IfStmt => |i| {
                if (i.then_block.statements.len == 0) {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = severity,
                        .message = "Empty 'if' block",
                        .line = i.then_block.node.loc.line,
                        .column = i.then_block.node.loc.column,
                        .end_line = i.then_block.node.loc.line,
                        .end_column = i.then_block.node.loc.column + 2,
                    });
                } else {
                    for (i.then_block.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                }
                if (i.else_block) |eb| {
                    if (eb.statements.len == 0) {
                        try self.diagnostics.append(self.allocator, .{
                            .rule_id = rule_id,
                            .severity = severity,
                            .message = "Empty 'else' block",
                            .line = eb.node.loc.line,
                            .column = eb.node.loc.column,
                            .end_line = eb.node.loc.line,
                            .end_column = eb.node.loc.column + 2,
                        });
                    } else {
                        for (eb.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                    }
                }
            },
            .WhileStmt => |w| {
                if (w.body.statements.len == 0) {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = severity,
                        .message = "Empty 'while' loop body",
                        .line = w.body.node.loc.line,
                        .column = w.body.node.loc.column,
                        .end_line = w.body.node.loc.line,
                        .end_column = w.body.node.loc.column + 2,
                    });
                } else {
                    for (w.body.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                }
            },
            .ForStmt => |f| {
                if (f.body.statements.len == 0) {
                    try self.diagnostics.append(self.allocator, .{
                        .rule_id = rule_id,
                        .severity = severity,
                        .message = "Empty 'for' loop body",
                        .line = f.body.node.loc.line,
                        .column = f.body.node.loc.column,
                        .end_line = f.body.node.loc.line,
                        .end_column = f.body.node.loc.column + 2,
                    });
                } else {
                    for (f.body.statements) |s| try self.scanEmptyBlockStmt(s, rule_id, severity);
                }
            },
            else => {},
        }
    }

    fn checkConsistentBraceStyle(self: *Linter, program: *ast.Program) !void {
        const rule_id = "brace-style";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;
        _ = program;

        // Enforce 1TBS (opening `{` on same line as control/fn header, not standalone line)
        var line_num: usize = 1;
        var it = std.mem.splitScalar(u8, self.source, '\n');
        while (it.next()) |line| : (line_num += 1) {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (std.mem.eql(u8, trimmed, "{")) {
                try self.diagnostics.append(self.allocator, .{
                    .rule_id = rule_id,
                    .severity = config.severity,
                    .message = "Opening brace should be on the same line as the preceding declaration/statement",
                    .line = line_num,
                    .column = 1,
                    .end_line = line_num,
                    .end_column = line.len + 1,
                });
            }
        }
    }

    fn checkNoUnreachableCode(self: *Linter, program: *ast.Program) !void {
        const rule_id = "no-unreachable";
        const config = self.config.getRule(rule_id) orelse return;
        if (!config.enabled) return;

        try self.scanUnreachableStmts(program.statements, rule_id, config.severity);
    }

    fn stmtLocation(stmt: ast.Stmt) ast.SourceLocation {
        return switch (stmt) {
            .LetDecl => |d| d.node.loc,
            .FnDecl => |d| d.node.loc,
            .ReturnStmt => |r| r.node.loc,
            .BreakStmt => |b| b.node.loc,
            .ContinueStmt => |c| c.node.loc,
            .IfStmt => |i| i.node.loc,
            .WhileStmt => |w| w.node.loc,
            .ForStmt => |f| f.node.loc,
            .BlockStmt => |b| b.node.loc,
            .ExprStmt => |e| e.getLocation(),
            else => .{ .line = 1, .column = 1 },
        };
    }

    fn scanUnreachableStmts(self: *Linter, stmts: []const ast.Stmt, rule_id: []const u8, severity: Severity) !void {
        var terminated = false;
        for (stmts) |stmt| {
            if (terminated) {
                const loc = stmtLocation(stmt);
                try self.diagnostics.append(self.allocator, .{
                    .rule_id = rule_id,
                    .severity = severity,
                    .message = "Unreachable code after terminating statement",
                    .line = loc.line,
                    .column = loc.column,
                    .end_line = loc.line,
                    .end_column = loc.column + 1,
                });
                break;
            }
            switch (stmt) {
                .ReturnStmt, .BreakStmt, .ContinueStmt => terminated = true,
                .FnDecl => |f| try self.scanUnreachableStmts(f.body.statements, rule_id, severity),
                .BlockStmt => |b| try self.scanUnreachableStmts(b.statements, rule_id, severity),
                .IfStmt => |i| {
                    try self.scanUnreachableStmts(i.then_block.statements, rule_id, severity);
                    if (i.else_block) |eb| try self.scanUnreachableStmts(eb.statements, rule_id, severity);
                },
                .WhileStmt => |w| try self.scanUnreachableStmts(w.body.statements, rule_id, severity),
                .ForStmt => |f| try self.scanUnreachableStmts(f.body.statements, rule_id, severity),
                .ImplDecl => |impl_decl| {
                    for (impl_decl.methods) |m| try self.scanUnreachableStmts(m.body.statements, rule_id, severity);
                },
                else => {},
            }
        }
    }
};

pub fn createDefaultConfig(allocator: std.mem.Allocator) !LinterConfig {
    var config = LinterConfig.init(allocator);

    // Enable all rules by default with auto-fix
    try config.setRule("no-unused-vars", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-console", .{ .enabled = false, .severity = .warning, .auto_fix = false });
    try config.setRule("prefer-const", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-var", .{ .enabled = true, .severity = .error_, .auto_fix = true });
    try config.setRule("camelcase", .{ .enabled = true, .severity = .warning, .auto_fix = false });
    try config.setRule("no-trailing-spaces", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("max-line-length", .{ .enabled = true, .severity = .warning, .auto_fix = false });
    try config.setRule("indent", .{ .enabled = true, .severity = .error_, .auto_fix = true });
    try config.setRule("no-multiple-empty-lines", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("eol-last", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-mixed-spaces-and-tabs", .{ .enabled = true, .severity = .error_, .auto_fix = true });
    try config.setRule("quotes", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("semi", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("comma-dangle", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-shadow", .{ .enabled = true, .severity = .warning, .auto_fix = false });
    try config.setRule("explicit-function-return-type", .{ .enabled = true, .severity = .warning, .auto_fix = false });
    try config.setRule("no-magic-numbers", .{ .enabled = false, .severity = .warning, .auto_fix = false });
    try config.setRule("prefer-template", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-empty", .{ .enabled = true, .severity = .warning, .auto_fix = false });
    try config.setRule("brace-style", .{ .enabled = true, .severity = .warning, .auto_fix = true });
    try config.setRule("no-unreachable", .{ .enabled = true, .severity = .error_, .auto_fix = false });

    return config;
}

test {
    _ = pickier_bridge;
    _ = home_rules;
}
