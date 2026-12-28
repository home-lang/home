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

    pub const FormatError = std.mem.Allocator.Error || error{UnsupportedSyntax};

    fn formatStatement(self: *Formatter, stmt: ast.Stmt) FormatError!void {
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
                if (decl.imports) |imports| {
                    try self.output.appendSlice(self.allocator, " { ");
                    for (imports, 0..) |imp, idx| {
                        if (idx > 0) try self.output.appendSlice(self.allocator, ", ");
                        try self.output.appendSlice(self.allocator, imp);
                    }
                    try self.output.appendSlice(self.allocator, " }");
                }
                if (decl.alias) |alias| {
                    try self.output.appendSlice(self.allocator, " as ");
                    try self.output.appendSlice(self.allocator, alias);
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
            .BreakStmt => |brk| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "break");
                if (brk.label) |label| {
                    try self.output.append(self.allocator, ' ');
                    if (!std.mem.startsWith(u8, label, "'")) try self.output.append(self.allocator, '\'');
                    try self.output.appendSlice(self.allocator, label);
                }
                try self.writeSemicolonIfEnabled();
            },
            .ContinueStmt => |cont| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "continue");
                if (cont.label) |label| {
                    try self.output.append(self.allocator, ' ');
                    if (!std.mem.startsWith(u8, label, "'")) try self.output.append(self.allocator, '\'');
                    try self.output.appendSlice(self.allocator, label);
                }
                try self.writeSemicolonIfEnabled();
            },
            .TypeAliasDecl => |ta| {
                try self.writeIndent();
                if (ta.is_public) try self.output.appendSlice(self.allocator, "pub ");
                try self.output.appendSlice(self.allocator, "type ");
                try self.output.appendSlice(self.allocator, ta.name);
                try self.output.appendSlice(self.allocator, " = ");
                try self.output.appendSlice(self.allocator, ta.target_type);
                try self.writeSemicolonIfEnabled();
            },
            .UnionDecl => |u| {
                try self.writeIndent();
                if (u.is_public) try self.output.appendSlice(self.allocator, "pub ");
                try self.output.appendSlice(self.allocator, "union ");
                try self.output.appendSlice(self.allocator, u.name);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (u.variants, 0..) |v, i| {
                    try self.writeIndent();
                    try self.output.appendSlice(self.allocator, v.name);
                    if (v.type_name) |tn| {
                        try self.output.appendSlice(self.allocator, ": ");
                        try self.output.appendSlice(self.allocator, tn);
                    }
                    if (i + 1 < u.variants.len or self.opts.trailing_comma) {
                        try self.output.append(self.allocator, ',');
                    }
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .TraitDecl => |tr| try self.formatTraitDecl(tr),
            .ImplDecl => |im| try self.formatImplDecl(im),
            .ExtendDecl => |ex| try self.formatExtendDecl(ex),
            .AssertStmt => |as| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "assert(");
                try self.formatExpression(as.condition);
                if (as.message) |m| {
                    try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(m);
                }
                try self.output.append(self.allocator, ')');
                try self.writeSemicolonIfEnabled();
            },
            .IfLetStmt => |il| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "if let ");
                try self.output.appendSlice(self.allocator, il.pattern);
                if (il.binding) |b| {
                    try self.output.append(self.allocator, '(');
                    try self.output.appendSlice(self.allocator, b);
                    try self.output.append(self.allocator, ')');
                }
                try self.output.appendSlice(self.allocator, " = ");
                try self.formatExpression(il.value);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (il.then_block.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
                if (il.else_block) |eb| {
                    try self.output.appendSlice(self.allocator, " else");
                    try self.writeOpenBrace();
                    self.indent_level += 1;
                    for (eb.statements) |s| {
                        try self.formatStatement(s);
                        try self.output.append(self.allocator, '\n');
                    }
                    self.indent_level -= 1;
                    try self.writeIndent();
                    try self.output.append(self.allocator, '}');
                }
            },
            .DoWhileStmt => |dw| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "do");
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (dw.body.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "} while ");
                try self.formatExpression(dw.condition);
                try self.writeSemicolonIfEnabled();
            },
            .SwitchStmt => |sw| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "switch ");
                try self.formatExpression(sw.value);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (sw.cases) |cc| {
                    try self.writeIndent();
                    if (cc.is_default) {
                        try self.output.appendSlice(self.allocator, "default:\n");
                    } else {
                        try self.output.appendSlice(self.allocator, "case ");
                        for (cc.patterns, 0..) |p, pi| {
                            if (pi > 0) try self.output.appendSlice(self.allocator, ", ");
                            try self.formatExpression(p);
                        }
                        try self.output.appendSlice(self.allocator, ":\n");
                    }
                    self.indent_level += 1;
                    for (cc.body) |s| {
                        try self.formatStatement(s);
                        try self.output.append(self.allocator, '\n');
                    }
                    self.indent_level -= 1;
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .MatchStmt => |ms| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "match ");
                try self.formatExpression(ms.value);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (ms.arms) |arm| {
                    try self.writeIndent();
                    try self.formatPattern(arm.pattern);
                    if (arm.guard) |g| {
                        try self.output.appendSlice(self.allocator, " if ");
                        try self.formatExpression(g);
                    }
                    try self.output.appendSlice(self.allocator, " => ");
                    try self.formatExpression(arm.body);
                    try self.output.appendSlice(self.allocator, ",\n");
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .TryStmt => |ts| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "try");
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (ts.try_block.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
                for (ts.catch_clauses) |cc| {
                    try self.output.appendSlice(self.allocator, " catch");
                    if (cc.error_name) |en| {
                        try self.output.append(self.allocator, ' ');
                        try self.output.appendSlice(self.allocator, en);
                    }
                    try self.writeOpenBrace();
                    self.indent_level += 1;
                    for (cc.body.statements) |s| {
                        try self.formatStatement(s);
                        try self.output.append(self.allocator, '\n');
                    }
                    self.indent_level -= 1;
                    try self.writeIndent();
                    try self.output.append(self.allocator, '}');
                }
                if (ts.finally_block) |fb| {
                    try self.output.appendSlice(self.allocator, " finally");
                    try self.writeOpenBrace();
                    self.indent_level += 1;
                    for (fb.statements) |s| {
                        try self.formatStatement(s);
                        try self.output.append(self.allocator, '\n');
                    }
                    self.indent_level -= 1;
                    try self.writeIndent();
                    try self.output.append(self.allocator, '}');
                }
            },
            .TupleDestructureDecl => |td| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "let ");
                if (td.is_mutable) try self.output.appendSlice(self.allocator, "mut ");
                try self.output.append(self.allocator, '(');
                for (td.names, 0..) |nm, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.output.appendSlice(self.allocator, nm);
                }
                try self.output.appendSlice(self.allocator, ") = ");
                try self.formatExpression(td.value);
                try self.writeSemicolonIfEnabled();
            },
            .ItTestDecl => |it_decl| {
                try self.writeIndent();
                try self.output.appendSlice(self.allocator, "it(");
                try self.writeStringLiteral(it_decl.description);
                try self.output.append(self.allocator, ')');
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (it_decl.body.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .CaseClause, .MatchArm, .CatchClause, .ConstDecl, .Program,
            .IntegerLiteral, .FloatLiteral, .StringLiteral, .CharLiteral,
            .InterpolatedString, .BooleanLiteral, .NullLiteral, .ArrayLiteral,
            .ArrayRepeat, .MapLiteral, .Identifier, .BinaryExpr, .UnaryExpr,
            .AssignmentExpr, .CallExpr, .StaticCallExpr, .TryExpr, .TypeCastExpr,
            .IndexExpr, .MemberExpr, .RangeExpr, .SliceExpr, .TernaryExpr,
            .PipeExpr, .SpreadExpr, .NullCoalesceExpr, .SafeNavExpr, .ElvisExpr,
            .SafeIndexExpr, .IfExpr, .IsExpr, .ReturnExpr, .MatchExpr, .TupleExpr,
            .GenericTypeExpr, .AwaitExpr, .SpawnExpr, .ComptimeExpr, .ReflectExpr,
            .MacroExpr, .InlineAsm, .ClosureExpr, .BlockExpr, .StructLiteral,
            .TupleStructLiteral, .AnonymousStruct, .ArrayComprehension,
            .DictComprehension, .SetComprehension, .NestedComprehension,
            .GeneratorExpr, .SplatExpr, .ArrayDestructuring, .ObjectDestructuring,
            .DispatchCall => return error.UnsupportedSyntax,
        }
    }

    fn formatTypeExpr(self: *Formatter, te: *const ast.TypeExpr) !void {
        switch (te.*) {
            .Named => |n| try self.output.appendSlice(self.allocator, n),
            .Generic => |g| {
                try self.output.appendSlice(self.allocator, g.base);
                try self.output.append(self.allocator, '<');
                for (g.args, 0..) |arg, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatTypeExpr(arg);
                }
                try self.output.append(self.allocator, '>');
            },
            .Reference => |r| {
                try self.output.append(self.allocator, '&');
                if (r.is_mut) try self.output.appendSlice(self.allocator, "mut ");
                try self.formatTypeExpr(r.inner);
            },
            .Array => |a| {
                try self.output.append(self.allocator, '[');
                try self.formatTypeExpr(a.element);
                try self.output.append(self.allocator, ']');
            },
            .Tuple => |elems| {
                try self.output.append(self.allocator, '(');
                for (elems, 0..) |e, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatTypeExpr(e);
                }
                try self.output.append(self.allocator, ')');
            },
            .Function => |f| {
                try self.output.appendSlice(self.allocator, "fn(");
                for (f.params, 0..) |p, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatTypeExpr(p);
                }
                try self.output.appendSlice(self.allocator, ") -> ");
                try self.formatTypeExpr(f.return_type);
            },
            .Optional => |inner| {
                try self.output.append(self.allocator, '?');
                try self.formatTypeExpr(inner);
            },
            .SelfType => try self.output.appendSlice(self.allocator, "Self"),
            .AssociatedType => |at| {
                try self.formatTypeExpr(at.base);
                try self.output.appendSlice(self.allocator, "::");
                try self.output.appendSlice(self.allocator, at.name);
            },
        }
    }

    fn formatGenericParams(self: *Formatter, params: []const ast.GenericParam) !void {
        if (params.len == 0) return;
        try self.output.append(self.allocator, '<');
        for (params, 0..) |gp, i| {
            if (i > 0) try self.output.appendSlice(self.allocator, ", ");
            try self.output.appendSlice(self.allocator, gp.name);
            if (gp.bounds.len > 0) {
                try self.output.appendSlice(self.allocator, ": ");
                for (gp.bounds, 0..) |b, bi| {
                    if (bi > 0) try self.output.appendSlice(self.allocator, " + ");
                    try self.output.appendSlice(self.allocator, b);
                }
            }
        }
        try self.output.append(self.allocator, '>');
    }

    fn formatTraitDecl(self: *Formatter, tr: *const ast.TraitDecl) !void {
        try self.writeIndent();
        if (tr.is_public) try self.output.appendSlice(self.allocator, "pub ");
        try self.output.appendSlice(self.allocator, "trait ");
        try self.output.appendSlice(self.allocator, tr.name);
        try self.formatGenericParams(tr.generic_params);
        if (tr.super_traits.len > 0) {
            try self.output.appendSlice(self.allocator, ": ");
            for (tr.super_traits, 0..) |st, i| {
                if (i > 0) try self.output.appendSlice(self.allocator, " + ");
                try self.output.appendSlice(self.allocator, st);
            }
        }
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (tr.associated_types) |at| {
            try self.writeIndent();
            try self.output.appendSlice(self.allocator, "type ");
            try self.output.appendSlice(self.allocator, at.name);
            try self.output.append(self.allocator, '\n');
        }
        for (tr.methods) |m| {
            try self.writeIndent();
            if (m.is_async) try self.output.appendSlice(self.allocator, "async ");
            try self.output.appendSlice(self.allocator, "fn ");
            try self.output.appendSlice(self.allocator, m.name);
            try self.output.append(self.allocator, '(');
            for (m.params, 0..) |p, pi| {
                if (pi > 0) try self.output.appendSlice(self.allocator, ", ");
                if (p.is_mut) try self.output.appendSlice(self.allocator, "mut ");
                try self.output.appendSlice(self.allocator, p.name);
                if (!p.is_self) {
                    try self.output.appendSlice(self.allocator, ": ");
                    try self.formatTypeExpr(p.type_expr);
                }
            }
            try self.output.append(self.allocator, ')');
            if (m.return_type) |rt| {
                try self.output.appendSlice(self.allocator, " -> ");
                try self.formatTypeExpr(rt);
            }
            if (m.default_body) |body| {
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (body.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            }
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatImplDecl(self: *Formatter, im: *const ast.ImplDecl) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "impl");
        try self.formatGenericParams(im.generic_params);
        try self.output.append(self.allocator, ' ');
        if (im.trait_name) |tn| {
            try self.output.appendSlice(self.allocator, tn);
            try self.output.appendSlice(self.allocator, " for ");
        }
        try self.formatTypeExpr(im.for_type);
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (im.methods) |method| {
            try self.formatFnDecl(method);
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatExtendDecl(self: *Formatter, ex: *const ast.ExtendDecl) !void {
        try self.writeIndent();
        try self.output.appendSlice(self.allocator, "extend ");
        try self.formatTypeExpr(ex.target_type);
        try self.writeOpenBrace();
        self.indent_level += 1;
        for (ex.methods) |method| {
            try self.formatFnDecl(method);
            try self.output.append(self.allocator, '\n');
        }
        self.indent_level -= 1;
        try self.writeIndent();
        try self.output.append(self.allocator, '}');
    }

    fn formatPattern(self: *Formatter, pat: *const ast.Pattern) !void {
        switch (pat.*) {
            .Wildcard => try self.output.append(self.allocator, '_'),
            .Identifier => |id| try self.output.appendSlice(self.allocator, id.name),
            .IntLiteral => |v| {
                const s = try std.fmt.allocPrint(self.allocator, "{d}", .{v});
                defer self.allocator.free(s);
                try self.output.appendSlice(self.allocator, s);
            },
            .BoolLiteral => |b| try self.output.appendSlice(self.allocator, if (b) "true" else "false"),
            .StringLiteral => |s| try self.writeStringLiteral(s),
            .EnumVariant => |ev| {
                try self.output.appendSlice(self.allocator, ev.variant_name);
                if (ev.payload) |pl| {
                    try self.output.append(self.allocator, '(');
                    try self.formatPattern(pl);
                    try self.output.append(self.allocator, ')');
                }
            },
            else => try self.output.append(self.allocator, '_'),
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
            if (variant.data_type) |dt| {
                try self.output.append(self.allocator, '(');
                try self.output.appendSlice(self.allocator, dt);
                try self.output.append(self.allocator, ')');
            }
            if (variant.value) |val| {
                const vs = try std.fmt.allocPrint(self.allocator, " = {d}", .{val});
                defer self.allocator.free(vs);
                try self.output.appendSlice(self.allocator, vs);
            }
            if (i + 1 < decl.variants.len or self.opts.trailing_comma) {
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
        if (fn_decl.is_extern) try self.output.appendSlice(self.allocator, "extern ");
        if (fn_decl.is_exported) try self.output.appendSlice(self.allocator, "export ");
        if (fn_decl.is_inline) try self.output.appendSlice(self.allocator, "inline ");
        if (fn_decl.is_unsafe) try self.output.appendSlice(self.allocator, "unsafe ");
        if (fn_decl.is_async) try self.output.appendSlice(self.allocator, "async ");
        try self.output.appendSlice(self.allocator, "fn ");
        try self.output.appendSlice(self.allocator, fn_decl.name);
        try self.formatGenericParams(fn_decl.type_params);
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

        for (fn_decl.requires_clauses) |req| {
            try self.output.appendSlice(self.allocator, " requires ");
            try self.formatExpression(req.condition);
        }
        for (fn_decl.ensures_clauses) |ens| {
            try self.output.appendSlice(self.allocator, " ensures ");
            try self.formatExpression(ens.condition);
        }
        if (fn_decl.where_clauses.len > 0) {
            try self.output.appendSlice(self.allocator, " where ");
            for (fn_decl.where_clauses, 0..) |wc, wi| {
                if (wi > 0) try self.output.appendSlice(self.allocator, ", ");
                try self.output.appendSlice(self.allocator, wc.type_param);
                if (wc.trait_bounds.len > 0) {
                    try self.output.appendSlice(self.allocator, ": ");
                    for (wc.trait_bounds, 0..) |b, bi| {
                        if (bi > 0) try self.output.appendSlice(self.allocator, " + ");
                        try self.output.appendSlice(self.allocator, b);
                    }
                }
            }
        }

        if (fn_decl.is_forward_decl) {
            try self.writeSemicolonIfEnabled();
            return;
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
        if (block.is_unsafe) {
            try self.output.appendSlice(self.allocator, "unsafe ");
        }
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
                const needs_parens = switch (unary.operand.*) {
                    .BinaryExpr, .TernaryExpr, .AssignmentExpr, .NullCoalesceExpr, .ElvisExpr, .PipeExpr, .IsExpr => true,
                    else => false,
                };
                if (needs_parens) try self.output.append(self.allocator, '(');
                try self.formatExpression(unary.operand);
                if (needs_parens) try self.output.append(self.allocator, ')');
            },
            .CallExpr => |call| {
                try self.formatExpression(call.callee);
                try self.output.append(self.allocator, '(');
                var emitted_any = false;
                for (call.args) |arg| {
                    if (emitted_any) {
                        try self.output.appendSlice(self.allocator, ", ");
                    }
                    try self.formatExpression(arg);
                    emitted_any = true;
                }
                for (call.named_args) |na| {
                    if (emitted_any) {
                        try self.output.appendSlice(self.allocator, ", ");
                    }
                    try self.output.appendSlice(self.allocator, na.name);
                    try self.output.appendSlice(self.allocator, ": ");
                    try self.formatExpression(na.value);
                    emitted_any = true;
                }
                try self.output.append(self.allocator, ')');
            },
            .TryExpr => |try_expr| {
                try self.output.appendSlice(self.allocator, "try ");
                try self.formatExpression(try_expr.operand);
                if (try_expr.else_branch) |eb| {
                    try self.output.appendSlice(self.allocator, " else ");
                    try self.formatExpression(eb);
                }
            },
            .NullLiteral => |lit| {
                if (lit.isUndefined()) {
                    try self.output.appendSlice(self.allocator, "undefined");
                } else {
                    try self.output.appendSlice(self.allocator, "null");
                }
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
            .CharLiteral => |ch| {
                // Parser stores token.lexeme already wrapped in single quotes; emit verbatim
                // when already quoted so `'a'` never turns into `'''a'''`.
                if (ch.value.len >= 2 and ch.value[0] == '\'' and ch.value[ch.value.len - 1] == '\'') {
                    try self.output.appendSlice(self.allocator, ch.value);
                } else {
                    try self.output.append(self.allocator, '\'');
                    for (ch.value) |c| {
                        switch (c) {
                            '\'' => try self.output.appendSlice(self.allocator, "\\'"),
                            '\\' => try self.output.appendSlice(self.allocator, "\\\\"),
                            '\n' => try self.output.appendSlice(self.allocator, "\\n"),
                            '\r' => try self.output.appendSlice(self.allocator, "\\r"),
                            '\t' => try self.output.appendSlice(self.allocator, "\\t"),
                            0 => try self.output.appendSlice(self.allocator, "\\0"),
                            else => try self.output.append(self.allocator, c),
                        }
                    }
                    try self.output.append(self.allocator, '\'');
                }
            },
            .InterpolatedString => |istr| {
                const quote: u8 = switch (self.opts.quote_style) {
                    .single => '\'',
                    .double => '"',
                };
                try self.output.append(self.allocator, quote);
                for (istr.parts, 0..) |part, idx| {
                    for (part) |c| {
                        switch (c) {
                            '"' => if (quote == '"') try self.output.appendSlice(self.allocator, "\\\"") else try self.output.append(self.allocator, c),
                            '\'' => if (quote == '\'') try self.output.appendSlice(self.allocator, "\\'") else try self.output.append(self.allocator, c),
                            '\\' => try self.output.appendSlice(self.allocator, "\\\\"),
                            '\n' => try self.output.appendSlice(self.allocator, "\\n"),
                            '\r' => try self.output.appendSlice(self.allocator, "\\r"),
                            '\t' => try self.output.appendSlice(self.allocator, "\\t"),
                            else => try self.output.append(self.allocator, c),
                        }
                    }
                    if (idx < istr.expressions.len) {
                        try self.output.appendSlice(self.allocator, "${");
                        try self.formatExpression(&istr.expressions[idx]);
                        try self.output.append(self.allocator, '}');
                    }
                }
                try self.output.append(self.allocator, quote);
            },
            .StructLiteral => |sl| {
                try self.output.appendSlice(self.allocator, sl.type_name);
                try self.output.appendSlice(self.allocator, " { ");
                for (sl.fields, 0..) |f, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.output.appendSlice(self.allocator, f.name);
                    if (!f.is_shorthand) {
                        try self.output.appendSlice(self.allocator, ": ");
                        try self.formatExpression(f.value);
                    }
                }
                try self.output.appendSlice(self.allocator, " }");
            },
            .IfExpr => |ie| {
                try self.output.appendSlice(self.allocator, "if ");
                try self.formatExpression(ie.condition);
                try self.output.appendSlice(self.allocator, " { ");
                try self.formatExpression(ie.then_branch);
                try self.output.appendSlice(self.allocator, " } else { ");
                try self.formatExpression(ie.else_branch);
                try self.output.appendSlice(self.allocator, " }");
            },
            .ClosureExpr => |cl| {
                if (cl.is_async) try self.output.appendSlice(self.allocator, "async ");
                if (cl.is_move) try self.output.appendSlice(self.allocator, "move ");
                try self.output.append(self.allocator, '|');
                for (cl.params, 0..) |p, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    if (p.is_mut) try self.output.appendSlice(self.allocator, "mut ");
                    try self.output.appendSlice(self.allocator, p.name);
                    if (p.type_annotation) |ta| {
                        try self.output.appendSlice(self.allocator, ": ");
                        try self.formatTypeExpr(ta);
                    }
                }
                try self.output.appendSlice(self.allocator, "| ");
                switch (cl.body) {
                    .Expression => |e| try self.formatExpression(e),
                    .Block => |b| try self.formatBlockStmt(b),
                }
            },
            .RangeExpr => |re| {
                try self.formatExpression(re.start);
                try self.output.appendSlice(self.allocator, if (re.inclusive) "..=" else "..");
                try self.formatExpression(re.end);
            },
            .SliceExpr => |se| {
                try self.formatExpression(se.array);
                try self.output.append(self.allocator, '[');
                if (se.start) |st| try self.formatExpression(st);
                try self.output.appendSlice(self.allocator, if (se.inclusive) "..=" else "..");
                if (se.end) |en| try self.formatExpression(en);
                try self.output.append(self.allocator, ']');
            },
            .TupleExpr => |te| {
                try self.output.append(self.allocator, '(');
                for (te.elements, 0..) |e, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(e);
                }
                try self.output.append(self.allocator, ')');
            },
            .TypeCastExpr => |tc| {
                try self.formatExpression(tc.value);
                try self.output.appendSlice(self.allocator, " as ");
                try self.output.appendSlice(self.allocator, tc.target_type);
            },
            .ComptimeExpr => |ce| {
                try self.output.appendSlice(self.allocator, "comptime ");
                try self.formatExpression(ce.expression);
            },
            .AwaitExpr => |ae| {
                try self.output.appendSlice(self.allocator, "await ");
                try self.formatExpression(ae.expression);
            },
            .SpawnExpr => |se| {
                try self.output.appendSlice(self.allocator, "spawn ");
                try self.formatExpression(se.expression);
            },
            .NullCoalesceExpr => |nc| {
                try self.formatExpression(nc.left);
                try self.output.appendSlice(self.allocator, " ?? ");
                try self.formatExpression(nc.right);
            },
            .SafeNavExpr => |sn| {
                try self.formatExpression(sn.object);
                try self.output.appendSlice(self.allocator, "?.");
                try self.output.appendSlice(self.allocator, sn.member);
            },
            .ElvisExpr => |ev| {
                try self.formatExpression(ev.left);
                try self.output.appendSlice(self.allocator, " ?: ");
                try self.formatExpression(ev.right);
            },
            .SafeIndexExpr => |si| {
                try self.formatExpression(si.object);
                try self.output.appendSlice(self.allocator, "?[");
                try self.formatExpression(si.index);
                try self.output.append(self.allocator, ']');
            },
            .PipeExpr => |pe| {
                try self.formatExpression(pe.left);
                try self.output.appendSlice(self.allocator, " |> ");
                try self.formatExpression(pe.right);
            },
            .SpreadExpr => |sp| {
                try self.output.appendSlice(self.allocator, "...");
                try self.formatExpression(sp.operand);
            },
            .IsExpr => |is_e| {
                try self.formatExpression(is_e.value);
                try self.output.appendSlice(self.allocator, if (is_e.negated) " is not " else " is ");
                try self.output.appendSlice(self.allocator, is_e.type_name);
            },
            .ReturnExpr => |re| {
                try self.output.appendSlice(self.allocator, "return");
                if (re.value) |v| {
                    try self.output.append(self.allocator, ' ');
                    try self.formatExpression(v);
                }
            },
            .StaticCallExpr => |sc| {
                try self.output.appendSlice(self.allocator, sc.type_name);
                try self.output.appendSlice(self.allocator, "::");
                try self.output.appendSlice(self.allocator, sc.method_name);
                try self.output.append(self.allocator, '(');
                for (sc.args, 0..) |a, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(a);
                }
                try self.output.append(self.allocator, ')');
            },
            .BlockExpr => |be| {
                if (be.is_unsafe) try self.output.appendSlice(self.allocator, "unsafe ");
                try self.output.appendSlice(self.allocator, "{\n");
                self.indent_level += 1;
                for (be.statements) |s| {
                    try self.formatStatement(s);
                    try self.output.append(self.allocator, '\n');
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .InlineAsm => |ia| {
                try self.output.appendSlice(self.allocator, "asm(");
                try self.writeStringLiteral(ia.instruction);
                try self.output.append(self.allocator, ')');
            },
            .ArrayRepeat => |ar| {
                try self.output.append(self.allocator, '[');
                try self.formatExpression(ar.value);
                try self.output.appendSlice(self.allocator, "; ");
                if (ar.count_expr) |ce| {
                    try self.formatExpression(ce);
                } else {
                    try self.output.appendSlice(self.allocator, ar.count);
                }
                try self.output.append(self.allocator, ']');
            },
            .MapLiteral => |ml| {
                try self.output.appendSlice(self.allocator, "{ ");
                for (ml.entries, 0..) |entry, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(entry.key);
                    try self.output.appendSlice(self.allocator, ": ");
                    try self.formatExpression(entry.value);
                }
                try self.output.appendSlice(self.allocator, " }");
            },
            .MatchExpr => |me| {
                try self.output.appendSlice(self.allocator, "match ");
                try self.formatExpression(me.value);
                try self.writeOpenBrace();
                self.indent_level += 1;
                for (me.arms) |arm| {
                    try self.writeIndent();
                    try self.formatPattern(arm.pattern);
                    if (arm.guard) |g| {
                        try self.output.appendSlice(self.allocator, " if ");
                        try self.formatExpression(g);
                    }
                    try self.output.appendSlice(self.allocator, " => ");
                    try self.formatExpression(arm.body);
                    try self.output.appendSlice(self.allocator, ",\n");
                }
                self.indent_level -= 1;
                try self.writeIndent();
                try self.output.append(self.allocator, '}');
            },
            .GenericTypeExpr => |gt| {
                try self.output.appendSlice(self.allocator, gt.base_type);
                try self.output.append(self.allocator, '<');
                for (gt.type_args, 0..) |ta, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.output.appendSlice(self.allocator, ta);
                }
                try self.output.append(self.allocator, '>');
            },
            .MacroExpr => |mc| {
                try self.output.appendSlice(self.allocator, mc.name);
                try self.output.appendSlice(self.allocator, "!(");
                for (mc.args, 0..) |a, i| {
                    if (i > 0) try self.output.appendSlice(self.allocator, ", ");
                    try self.formatExpression(a);
                }
                try self.output.append(self.allocator, ')');
            },
            else => return error.UnsupportedSyntax,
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
