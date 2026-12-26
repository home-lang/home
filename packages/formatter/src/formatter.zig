const std = @import("std");
const ast = @import("ast");
const lexer = @import("lexer");
const parser = @import("parser");

/// Home code formatter
pub const Formatter = struct {
    allocator: std.mem.Allocator,
    program: *const ast.Program,
    indent_level: usize,
    output: std.ArrayList(u8),
    /// Active options, set at the start of `format()` and read throughout
    /// the walk. Defaults apply until the caller passes something else.
    opts: FormatterOptions = .{},

    pub const FormatterOptions = struct {
        indent_size: usize = 4,
        use_spaces: bool = true,
        max_line_length: usize = 100,
        trailing_comma: bool = true,
        quote_style: QuoteStyle = .double,
        semicolons: bool = false,
        brace_style: BraceStyle = .same_line,
    };

    pub const QuoteStyle = enum {
        single,
        double,
    };

    pub const BraceStyle = enum {
        same_line,
        next_line,
    };

    pub fn init(allocator: std.mem.Allocator, program: *const ast.Program) Formatter {
        return .{
            .allocator = allocator,
            .program = program,
            .indent_level = 0,
            .output = std.ArrayList(u8).empty,
        };
    }

    pub fn deinit(self: *Formatter) void {
        self.output.deinit(self.allocator);
    }

    pub fn format(self: *Formatter, options: FormatterOptions) ![]const u8 {
        // Stash the options on self so formatter helpers can read them
        // without threading the struct through every call. We copy the
        // struct (it's small and plain data) to decouple the lifetime.
        self.opts = options;

        // Format each statement
        for (self.program.statements) |stmt| {
            try self.formatStatement(stmt);
            try self.output.append(self.allocator, '\n');
        }

        return try self.output.toOwnedSlice(self.allocator);
    }

    fn writeOpenBrace(self: *Formatter) !void {
        switch (self.opts.brace_style) {
            .same_line => try self.output.appendSlice(self.allocator, " {\n"),
            .next_line => {
                try self.output.append(self.allocator, '\n');
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "{\n");
            },
        }
    }

    fn formatStatement(self: *Formatter, stmt: ast.Stmt) std.mem.Allocator.Error!void {
        switch (stmt) {
            .LetDecl => |decl| try self.formatLetDecl(decl),
            .FnDecl => |fn_decl| try self.formatFnDecl(fn_decl),
            .StructDecl => |struct_decl| try self.formatStructDecl(struct_decl),
            .EnumDecl => |enum_decl| try self.formatEnumDecl(enum_decl),
            .ForStmt => |for_stmt| try self.formatForStmt(for_stmt),
            .ReturnStmt => |ret| try self.formatReturnStmt(ret),
            .IfStmt => |if_stmt| try self.formatIfStmt(if_stmt),
            .ExprStmt => |expr| {
                try self.writeIndent();
                try self.formatExpression(expr);
                try self.writeSemicolonIfEnabled();
            },
            .BlockStmt => |block| try self.formatBlockStmt(block),
            .ImportDecl => |decl| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "import ");
                for (decl.path, 0..) |seg, i| {
                    if (i > 0) try self.output.append(self.allocator, '.');
                    try self.output.appendSlice(self.allocator, seg);
                }
                try self.writeSemicolonIfEnabled();
            },
            .WhileStmt => |while_stmt| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "while ");
                try self.formatExpression(while_stmt.condition);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (while_stmt.body.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .DeferStmt => |defer_stmt| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "defer ");
                try self.formatExpression(defer_stmt.body);
                try self.writeSemicolonIfEnabled();
            },
            .BreakStmt => {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "break");
                try self.writeSemicolonIfEnabled();
            },
            .ContinueStmt => {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "continue");
                try self.writeSemicolonIfEnabled();
            },
            else => {},
        }
    }

    fn formatStructDecl(self: *Formatter, decl: *const ast.StructDecl) !void {
        try self.writeIndent();
        if (decl.is_public) try self.output.appendSlice(self.allocator, "pub ");
        try self.output.appendSlice(self.allocator, "struct ");
        try self.output.appendSlice(self.allocator, decl.name);
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (decl.fields, 0..) |field, i| {
            try self.writeIndent();
            try self.output.appendSlice(self.allocator, field.name);
            try self.output.appendSlice(self.allocator, ": ");
            try self.output.appendSlice(self.allocator, field.type_name);
            if (i + 1 < decl.fields.len or self.opts.trailing_comma) {
                try self.output.append(self.allocator, ',');
            }
            try self.output.append(self.allocator, '\n');
        }
        for (decl.methods) |method| {
            try self.formatFnDecl(method);
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatEnumDecl(self: *Formatter, decl: *const ast.EnumDecl) !void {
        try self.writeIndent();
        if (decl.is_public) try self.output.appendSlice(self.allocator, "pub ");
        try self.output.appendSlice(self.allocator, "enum ");
        try self.output.appendSlice(self.allocator, decl.name);
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (decl.variants, 0..) |variant, i| {
            try self.writeIndent();
            try self.output.appendSlice(self.allocator, variant.name);
            if (i + 1 < decl.variants.len or self.opts.trailing_comma) {
                try self.output.append(self.allocator, ',');
            }
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatForStmt(self: *Formatter, for_stmt: *const ast.ForStmt) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "for ");
        if (for_stmt.index) |idx| {
            try self.output.appendSlice(self.allocator, idx);
            try self.output.appendSlice(self.allocator, ", ");
        }
        try self.output.appendSlice(self.allocator, for_stmt.iterator);
        try self.output.appendSlice(self.allocator, " in ");
        try self.formatExpression(for_stmt.iterable);
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (for_stmt.body.statements) |s| {
            try self.formatStatement(s);
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatLetDecl(self: *Formatter, decl: *const ast.LetDecl) !void {
        try self.writeIndent();
        if (decl.is_public) try self.output.appendSlice(self.allocator, "pub ");
        if (decl.is_static) {
            try self.output.appendSlice(self.allocator, "static ");
        } else {
            try self.output.appendSlice(self.allocator, "let ");
        }
        if (decl.is_mutable) try self.output.appendSlice(self.allocator, "mut ");
        try self.output.appendSlice(self.allocator, decl.name);

        if (decl.type_name) |type_name| {
            try self.output.appendSlice(self.allocator, ": ");
            try self.output.appendSlice(self.allocator, type_name);
        }

        if (decl.value) |value| {
            try self.output.appendSlice(self.allocator, " = ");
            try self.formatExpression(value);
        }
        try self.writeSemicolonIfEnabled();
    }

    fn formatFnDecl(self: *Formatter, fn_decl: *const ast.FnDecl) !void {
        try self.writeIndent();
        if (fn_decl.is_public) try self.output.appendSlice(self.allocator, "pub ");
        if (fn_decl.is_exported) try self.output.appendSlice(self.allocator, "export ");
        if (fn_decl.is_inline) try self.output.appendSlice(self.allocator, "inline ");
        if (fn_decl.is_unsafe) try self.output.appendSlice(self.allocator, "unsafe ");
        if (fn_decl.is_async) try self.output.appendSlice(self.allocator, "async ");
        try self.output.appendSlice(self.allocator, "fn ");
        try self.output.appendSlice(self.allocator, fn_decl.name);
        try self.output.append(self.allocator, '(');

        for (fn_decl.params, 0..) |param, i| {
            if (i > 0) {
                try self.output.appendSlice(self.allocator, ", ");
            }
            try self.output.appendSlice(self.allocator, param.name);
            try self.output.appendSlice(self.allocator, ": ");
            try self.output.appendSlice(self.allocator, param.type_name);
        }

        try self.output.append(self.allocator, ')');

        if (fn_decl.return_type) |ret_type| {
            try self.output.appendSlice(self.allocator, ": ");
            try self.output.appendSlice(self.allocator, ret_type);
        }

        try self.writeOpenBrace();
        self.indent_level += 1;

        for (fn_decl.body.statements) |stmt| {
            try self.formatStatement(stmt);
            try self.output.append(self.allocator, '\n');
        }

        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatReturnStmt(self: *Formatter, ret: *const ast.ReturnStmt) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "return");

        if (ret.value) |value| {
            try self.output.append(self.allocator, ' ');
            try self.formatExpression(value);
        }
        try self.writeSemicolonIfEnabled();
    }

    fn formatIfStmt(self: *Formatter, if_stmt: *const ast.IfStmt) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "if ");
        try self.formatExpression(if_stmt.condition);
        try self.writeOpenBrace();

        self.indent_level += 1;
        for (if_stmt.then_block.statements) |stmt| {
            try self.formatStatement(stmt);
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;

        try self.writeIndent();
        try self.output.append(self.allocator, '}');

        if (if_stmt.else_block) |else_block| {
            try self.output.appendSlice(self.allocator, " else");
            try self.writeOpenBrace();
            self.indent_level += 1;
            for (else_block.statements) |stmt| {
                try self.formatStatement(stmt);
                try self.output.append(self.allocator, '\n');
            }
            self.indent_level -= 1;
            try self.writeIndent();
            try self.output.append(self.allocator, '}');
        }
    }

    fn formatBlockStmt(self: *Formatter, block: *const ast.BlockStmt) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "{\n");
        self.indent_level += 1;

        for (block.statements) |stmt| {
            try self.formatStatement(stmt);
            try self.output.append(self.allocator, '\n');
        }

        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatExpression(self: *Formatter, expr: *const ast.Expr) !void {
        switch (expr.*) {
            .IntegerLiteral => |lit| {
                const str = try std.fmt.allocPrint(self.allocator, "{d}", .{lit.value});
                defer self.allocator.free(str);
                try self.output.appendSlice(self.allocator, str);
            },
            .FloatLiteral => |lit| {
                const str = try std.fmt.allocPrint(self.allocator, "{d}", .{lit.value});
                defer self.allocator.free(str);
                try self.output.appendSlice(self.allocator, str);
            },
            .StringLiteral => |lit| try self.writeStringLiteral(lit.value),
            .BooleanLiteral => |lit| {
                if (lit.value) {
                    try self.output.appendSlice(self.allocator, "true");
                } else {
                    try self.output.appendSlice(self.allocator, "false");
                }
            },
            .Identifier => |id| {
                try self.output.appendSlice(self.allocator, id.name);
            },
            .BinaryExpr => |binary| {
                const parent_prec = binaryPrecedence(binary.op);
                const wrap_left = binary.left.* == .BinaryExpr and binaryPrecedence(binary.left.BinaryExpr.op) < parent_prec;
                const wrap_right = binary.right.* == .BinaryExpr and binaryPrecedence(binary.right.BinaryExpr.op) <= parent_prec;

                if (wrap_left) try self.output.append(self.allocator, '(');
                try self.formatExpression(binary.left);
                if (wrap_left) try self.output.append(self.allocator, ')');

                try self.output.append(self.allocator, ' ');
                try self.formatBinaryOp(binary.op);
                try self.output.append(self.allocator, ' ');

                if (wrap_right) try self.output.append(self.allocator, '(');
                try self.formatExpression(binary.right);
                if (wrap_right) try self.output.append(self.allocator, ')');
            },
            .UnaryExpr => |unary| {
                try self.formatUnaryOp(unary.op);
                try self.formatExpression(unary.operand);
            },
            .CallExpr => |call| {
                try self.formatExpression(call.callee);
                try self.output.append(self.allocator, '(');
                for (call.args, 0..) |arg, i| {
                    if (i > 0) {
                        try self.output.appendSlice(self.allocator, ", ");
                    }
                    try self.formatExpression(arg);
                }
                try self.output.append(self.allocator, ')');
            },
            .TryExpr => |try_expr| {
                try self.output.appendSlice(self.allocator, "try ");
                try self.formatExpression(try_expr.operand);
            },
            .NullLiteral => {
                try self.output.appendSlice(self.allocator, "null");
            },
            .ArrayLiteral => |arr| {
                try self.output.append(self.allocator, '[');
                for (arr.elements, 0..) |elem, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(elem);
                }
                try self.output.append(self.allocator, ']');
            },
            .MemberExpr => |member| {
                try self.formatExpression(member.object);
                try self.output.append(self.allocator, '.');
                try self.output.appendSlice(self.allocator, member.member);
            },
            .IndexExpr => |index| {
                try self.formatExpression(index.array);
                try self.output.append(self.allocator, '[');
                try self.formatExpression(index.index);
                try self.output.append(self.allocator, ']');
            },
            .TernaryExpr => |ternary| {
                try self.formatExpression(ternary.condition);
                try self.output.appendSlice(self.allocator, " ? ");
                try self.formatExpression(ternary.true_val);
                try self.output.appendSlice(self.allocator, " : ");
                try self.formatExpression(ternary.false_val);
            },
            .AssignmentExpr => |assign| {
                try self.formatExpression(assign.target);
                try self.output.appendSlice(self.allocator, " = ");
                try self.formatExpression(assign.value);
            },
            else => {},
        }
    }

    fn binaryPrecedence(op: ast.BinaryOp) u8 {
        return switch (op) {
            .Assign => 1,
            .Or => 2,
            .And => 3,
            .BitOr => 4,
            .BitXor => 5,
            .BitAnd => 6,
            .Equal, .NotEqual => 7,
            .Less, .LessEq, .Greater, .GreaterEq => 8,
            .LeftShift, .RightShift => 9,
            .Add, .Sub, .CheckedAdd, .CheckedSub, .SaturatingAdd, .SaturatingSub, .ClampAdd, .ClampSub => 10,
            .Mul, .Div, .IntDiv, .Mod, .CheckedMul, .CheckedDiv, .SaturatingMul, .SaturatingDiv, .ClampMul => 11,
            .Power => 12,
        };
    }

    fn formatBinaryOp(self: *Formatter, op: ast.BinaryOp) !void {
        const op_str = switch (op) {
            .Add => "+",
            .Sub => "-",
            .Mul => "*",
            .Div => "/",
            .IntDiv => "~/",
            .Mod => "%",
            .Power => "**",
            // Checked arithmetic (panic on overflow)
            .CheckedAdd => "+!",
            .CheckedSub => "-!",
            .CheckedMul => "*!",
            .CheckedDiv => "/!",
            // Checked arithmetic with Option (returns Option)
            .SaturatingAdd => "+?",
            .SaturatingSub => "-?",
            .SaturatingMul => "*?",
            .SaturatingDiv => "/?",
            // Clamping arithmetic (clamps to bounds)
            .ClampAdd => "+|",
            .ClampSub => "-|",
            .ClampMul => "*|",
            .Equal => "==",
            .NotEqual => "!=",
            .Less => "<",
            .LessEq => "<=",
            .Greater => ">",
            .GreaterEq => ">=",
            .And => "&&",
            .Or => "||",
            .BitAnd => "&",
            .BitOr => "|",
            .BitXor => "^",
            .LeftShift => "<<",
            .RightShift => ">>",
            .Assign => "=",
        };
        try self.output.appendSlice(self.allocator, op_str);
    }

    fn formatUnaryOp(self: *Formatter, op: ast.UnaryOp) !void {
        const op_str = switch (op) {
            .Neg => "-",
            .Not => "!",
            .BitNot => "~",
            .Deref => "*",
            .AddressOf => "&",
            .Borrow => "&",
            .BorrowMut => "&mut ",
        };
        try self.output.appendSlice(self.allocator, op_str);
    }

    fn writeIndent(self: *Formatter) !void {
        // Honor the user's indent configuration. Spaces use `indent_size`
        // characters per level; tabs use a single tab character per level
        // (width is handled by the editor). `use_spaces=false` implies tabs.
        const total_indent = self.indent_level * self.opts.indent_size;
        const indent_char: u8 = if (self.opts.use_spaces) ' ' else '\t';
        const repeat_count: usize = if (self.opts.use_spaces) total_indent else self.indent_level;
        var i: usize = 0;
        while (i < repeat_count) : (i += 1) {
            try self.output.append(self.allocator, indent_char);
        }
    }

    /// Emit a string literal with the user's preferred quote style.
    /// The input slice is the raw string contents (without delimiters).
    /// Special characters are escaped so the output is always valid.
    fn writeStringLiteral(self: *Formatter, contents: []const u8) !void {
        const quote: u8 = switch (self.opts.quote_style) {
            .single => '\'',
            .double => '"',
        };
        try self.output.append(self.allocator, quote);
        for (contents) |ch| {
            switch (ch) {
                '"' => if (quote == '"') {
                    try self.output.appendSlice(self.allocator, "\\\"");
                } else {
                    try self.output.append(self.allocator, ch);
                },
                '\'' => if (quote == '\'') {
                    try self.output.appendSlice(self.allocator, "\\'");
                } else {
                    try self.output.append(self.allocator, ch);
                },
                '\\' => try self.output.appendSlice(self.allocator, "\\\\"),
                '\n' => try self.output.appendSlice(self.allocator, "\\n"),
                '\r' => try self.output.appendSlice(self.allocator, "\\r"),
                '\t' => try self.output.appendSlice(self.allocator, "\\t"),
                else => try self.output.append(self.allocator, ch),
            }
        }
        try self.output.append(self.allocator, quote);
    }

    /// Append a statement-terminator semicolon if the user wants them.
    /// Home's syntax treats semicolons as optional, so this only fires in
    /// `semicolons = true` mode.
    fn writeSemicolonIfEnabled(self: *Formatter) !void {
        if (self.opts.semicolons) {
            try self.output.append(self.allocator, ';');
        }
    }
};

// =============================================================================
// Tests
// =============================================================================

test "formatter: FormatterOptions defaults" {
    const testing = std.testing;
    const options = Formatter.FormatterOptions{};

    try testing.expectEqual(@as(usize, 4), options.indent_size);
    try testing.expect(options.use_spaces == true);
    try testing.expectEqual(@as(usize, 100), options.max_line_length);
    try testing.expect(options.trailing_comma == true);
    try testing.expect(options.quote_style == .double);
    try testing.expect(options.semicolons == false);
    try testing.expect(options.brace_style == .same_line);
}

test "formatter: FormatterOptions custom values" {
    const testing = std.testing;
    const options = Formatter.FormatterOptions{
        .indent_size = 2,
        .use_spaces = false,
        .max_line_length = 80,
        .trailing_comma = false,
        .quote_style = .single,
        .semicolons = true,
        .brace_style = .next_line,
    };

    try testing.expectEqual(@as(usize, 2), options.indent_size);
    try testing.expect(options.use_spaces == false);
    try testing.expectEqual(@as(usize, 80), options.max_line_length);
    try testing.expect(options.trailing_comma == false);
    try testing.expect(options.quote_style == .single);
    try testing.expect(options.semicolons == true);
    try testing.expect(options.brace_style == .next_line);
}

test "formatter: QuoteStyle enum" {
    const testing = std.testing;

    try testing.expect(Formatter.QuoteStyle.single != Formatter.QuoteStyle.double);
    try testing.expect(@intFromEnum(Formatter.QuoteStyle.single) == 0);
    try testing.expect(@intFromEnum(Formatter.QuoteStyle.double) == 1);
}

test "formatter: BraceStyle enum" {
    const testing = std.testing;

    try testing.expect(Formatter.BraceStyle.same_line != Formatter.BraceStyle.next_line);
    try testing.expect(@intFromEnum(Formatter.BraceStyle.same_line) == 0);
    try testing.expect(@intFromEnum(Formatter.BraceStyle.next_line) == 1);
}
