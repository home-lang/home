const std = @import("std");
const ast = @import("ast");
const macro_system = @import("macro_system.zig");
const Macro = macro_system.Macro;
const MacroRule = macro_system.MacroRule;
const MacroPattern = macro_system.MacroPattern;
const MacroFragment = macro_system.MacroFragment;

/// Macro expansion engine with hygiene
pub const MacroExpander = struct {
    allocator: std.mem.Allocator,
    /// Registered macros
    macros: std.StringHashMap(*Macro),
    /// Hygiene context for preventing name capture
    hygiene_ctx: HygieneContext,
    /// Expansion counter for generating unique names
    expansion_counter: usize,
    /// Recursion depth tracking
    recursion_depth: usize,
    /// Maximum recursion depth
    max_recursion: usize,
    errors: std.ArrayList(ExpansionError),

    pub const ExpansionError = struct {
        message: []const u8,
        loc: ast.SourceLocation,
    };

    pub fn init(allocator: std.mem.Allocator) MacroExpander {
        return .{
            .allocator = allocator,
            .macros = std.StringHashMap(*Macro).init(allocator),
            .hygiene_ctx = HygieneContext.init(allocator),
            .expansion_counter = 0,
            .recursion_depth = 0,
            .max_recursion = 128,
            .errors = std.ArrayList(ExpansionError).empty,
        };
    }

    pub fn deinit(self: *MacroExpander) void {
        self.macros.deinit();
        self.hygiene_ctx.deinit();
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
    }

    /// Register a macro definition
    pub fn registerMacro(self: *MacroExpander, macro: *Macro) !void {
        try self.macros.put(macro.name, macro);
    }

    /// Expand a macro invocation
    pub fn expand(
        self: *MacroExpander,
        macro_name: []const u8,
        args: []const ast.Expr,
        loc: ast.SourceLocation,
    ) !?[]ast.Stmt {
        // Check recursion depth
        if (self.recursion_depth >= self.max_recursion) {
            try self.addError("Macro recursion limit exceeded", loc);
            return null;
        }

        // Find the macro
        const macro = self.macros.get(macro_name) orelse {
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Undefined macro '{s}'",
                .{macro_name},
            );
            try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
            return null;
        };

        self.recursion_depth += 1;
        defer self.recursion_depth -= 1;

        // Try each rule until one matches
        for (macro.rules) |rule| {
            if (try self.matchPattern(rule.pattern, args)) |bindings_val| {
                var bindings = bindings_val;
                defer bindings.deinit();

                // Expand the template with bindings
                const result = try self.expandTemplate(rule.template, bindings, loc);
                return result;
            }
        }

        try self.addError("No matching macro rule found", loc);
        return null;
    }

    /// Match macro arguments against a pattern
    fn matchPattern(
        self: *MacroExpander,
        pattern: MacroPattern,
        args: []const ast.Expr,
    ) !?MacroBindings {
        var bindings = MacroBindings.init(self.allocator);
        errdefer bindings.deinit();

        // Match pattern fragments against arguments
        var arg_idx: usize = 0;
        for (pattern.fragments) |fragment| {
            switch (fragment) {
                .Literal => |lit| {
                    // Check literal matches
                    if (arg_idx >= args.len or !self.matchLiteral(args[arg_idx], lit)) {
                        bindings.deinit();
                        return null;
                    }
                    arg_idx += 1;
                },
                .Variable => |var_info| {
                    // Bind variable to argument
                    if (arg_idx >= args.len) {
                        bindings.deinit();
                        return null;
                    }
                    const expr_slice = try self.allocator.alloc(ast.Expr, 1);
                    errdefer self.allocator.free(expr_slice);
                    expr_slice[0] = args[arg_idx];
                    try bindings.bind(var_info.name, expr_slice);
                    arg_idx += 1;
                },
                .Repetition => |rep| {
                    // Match repetition (zero or more / one or more / optional)
                    var rep_exprs = std.ArrayList(ast.Expr).empty;
                    defer rep_exprs.deinit(self.allocator);

                    while (arg_idx < args.len) {
                        // Separator only appears between items (i.e. once at least 1 item matched).
                        if (rep.separator) |sep| {
                            if (rep_exprs.items.len > 0) {
                                if (!self.matchSeparator(args[arg_idx], sep)) break;
                                arg_idx += 1;
                            }
                        }
                        if (arg_idx >= args.len) break;
                        try rep_exprs.append(self.allocator, args[arg_idx]);
                        arg_idx += 1;
                    }

                    if (rep.kind == .OneOrMore and rep_exprs.items.len == 0) {
                        bindings.deinit();
                        return null;
                    }
                    if (rep.kind == .ZeroOrOne and rep_exprs.items.len > 1) {
                        bindings.deinit();
                        return null;
                    }

                    var rep_name: []const u8 = "rep";
                    for (rep.pattern.fragments) |inner| {
                        if (inner == .Variable) {
                            rep_name = inner.Variable.name;
                            break;
                        }
                    }

                    const rep_slice = try rep_exprs.toOwnedSlice(self.allocator);
                    errdefer self.allocator.free(rep_slice);
                    try bindings.bind(rep_name, rep_slice);
                },
                .Optional => {},
            }
        }

        // Reject trailing unmatched arguments
        if (arg_idx != args.len) {
            bindings.deinit();
            return null;
        }

        return bindings;
    }

    fn matchLiteral(self: *MacroExpander, expr: ast.Expr, expected: []const u8) bool {
        _ = self;
        // Match expression against literal token
        return switch (expr) {
            .Identifier => |id| std.mem.eql(u8, id.name, expected),
            else => false,
        };
    }

    fn matchSeparator(self: *MacroExpander, expr: ast.Expr, sep: []const u8) bool {
        _ = self;
        return switch (expr) {
            .Identifier => |id| std.mem.eql(u8, id.name, sep),
            else => false,
        };
    }

    /// Expand a template with variable bindings
    fn expandTemplate(
        self: *MacroExpander,
        template: macro_system.MacroTemplate,
        bindings: MacroBindings,
        loc: ast.SourceLocation,
    ) ![]ast.Stmt {
        var result = std.ArrayList(ast.Stmt).empty;
        errdefer {
            for (result.items) |stmt| {
                ast.Program.deinitStmt(stmt, self.allocator);
            }
            result.deinit(self.allocator);
        }

        try self.hygiene_ctx.enterScope();
        defer self.hygiene_ctx.exitScope();

        for (template.fragments) |frag| {
            try self.expandTemplateFragment(&result, frag, bindings, loc, null);
        }

        for (result.items) |*stmt| {
            try self.applyHygiene(stmt);
        }

        return try result.toOwnedSlice(self.allocator);
    }

    fn findRepetitionLength(fragments: []const macro_system.TemplateFragment, bindings: MacroBindings) usize {
        for (fragments) |sub| {
            switch (sub) {
                .Variable => |var_name| {
                    if (bindings.get(var_name)) |exprs| return exprs.len;
                },
                .Repetition => |nested| {
                    const n = findRepetitionLength(nested.fragments, bindings);
                    if (n > 0) return n;
                },
                .Literal => {},
            }
        }
        return 0;
    }

    fn expandTemplateFragment(
        self: *MacroExpander,
        result: *std.ArrayList(ast.Stmt),
        frag: macro_system.TemplateFragment,
        bindings: MacroBindings,
        loc: ast.SourceLocation,
        rep_idx: ?usize,
    ) anyerror!void {
        switch (frag) {
            .Literal => |lit| {
                const stmt = try self.tokenToStmt(lit, loc);
                if (stmt) |s| try result.append(self.allocator, s);
            },
            .Variable => |var_name| {
                if (bindings.get(var_name)) |exprs| {
                    if (rep_idx) |idx| {
                        if (idx < exprs.len) {
                            const stmt = try self.exprToStmt(exprs[idx], loc);
                            if (stmt) |s| try result.append(self.allocator, s);
                        }
                    } else {
                        for (exprs) |expr| {
                            const stmt = try self.exprToStmt(expr, loc);
                            if (stmt) |s| try result.append(self.allocator, s);
                        }
                    }
                }
            },
            .Repetition => |rep| {
                const count = findRepetitionLength(rep.fragments, bindings);
                var idx: usize = 0;
                while (idx < count) : (idx += 1) {
                    for (rep.fragments) |sub| {
                        try self.expandTemplateFragment(result, sub, bindings, loc, idx);
                    }
                }
            },
        }
    }

    fn tokenToStmt(self: *MacroExpander, token: []const u8, loc: ast.SourceLocation) !?ast.Stmt {
        const trimmed = std.mem.trim(u8, token, " \t\r\n");
        if (trimmed.len == 0) return null;
        const heap_expr = try self.allocator.create(ast.Expr);
        errdefer self.allocator.destroy(heap_expr);
        heap_expr.* = ast.Expr{ .Identifier = ast.Identifier.init(trimmed, loc) };
        return ast.Stmt{ .ExprStmt = heap_expr };
    }

    fn exprToStmt(self: *MacroExpander, expr: ast.Expr, loc: ast.SourceLocation) !?ast.Stmt {
        _ = loc;
        const heap_expr = try self.allocator.create(ast.Expr);
        heap_expr.* = expr;
        return ast.Stmt{ .ExprStmt = heap_expr };
    }

    /// Apply hygiene to prevent variable capture across all statement & expression forms
    fn applyHygiene(self: *MacroExpander, stmt: *ast.Stmt) anyerror!void {
        switch (stmt.*) {
            .LetDecl => |let_stmt| {
                if (let_stmt.value) |val| {
                    try self.applyHygieneExpr(val);
                }
                const hygienic_name = try self.generateHygienicName(let_stmt.name);
                try self.hygiene_ctx.addRename(let_stmt.name, hygienic_name);
                let_stmt.name = hygienic_name;
            },
            .BlockStmt => |block| {
                try self.hygiene_ctx.enterScope();
                defer self.hygiene_ctx.exitScope();
                for (block.statements) |*child| {
                    try self.applyHygiene(child);
                }
            },
            .IfStmt => |if_stmt| {
                try self.applyHygieneExpr(if_stmt.condition);
                var then_s = ast.Stmt{ .BlockStmt = if_stmt.then_block };
                try self.applyHygiene(&then_s);
                if (if_stmt.else_block) |eb| {
                    var else_s = ast.Stmt{ .BlockStmt = eb };
                    try self.applyHygiene(&else_s);
                }
            },
            .WhileStmt => |while_stmt| {
                try self.applyHygieneExpr(while_stmt.condition);
                var body_s = ast.Stmt{ .BlockStmt = while_stmt.body };
                try self.applyHygiene(&body_s);
            },
            .ForStmt => |for_stmt| {
                try self.applyHygieneExpr(for_stmt.iterable);
                try self.hygiene_ctx.enterScope();
                defer self.hygiene_ctx.exitScope();
                const hyg_iter = try self.generateHygienicName(for_stmt.iterator);
                try self.hygiene_ctx.addRename(for_stmt.iterator, hyg_iter);
                for_stmt.iterator = hyg_iter;
                for (for_stmt.body.statements) |*child| {
                    try self.applyHygiene(child);
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| try self.applyHygieneExpr(val);
            },
            .ExprStmt => |expr| {
                try self.applyHygieneExpr(expr);
            },
            else => {},
        }
    }

    fn applyHygieneExpr(self: *MacroExpander, expr: *ast.Expr) anyerror!void {
        switch (expr.*) {
            .Identifier => |*id| {
                if (self.hygiene_ctx.getRename(id.name)) |new_name| {
                    id.name = new_name;
                }
            },
            .CallExpr => |call| {
                try self.applyHygieneExpr(call.callee);
                for (call.args) |arg| {
                    try self.applyHygieneExpr(arg);
                }
            },
            .BinaryExpr => |bin| {
                try self.applyHygieneExpr(bin.left);
                try self.applyHygieneExpr(bin.right);
            },
            .UnaryExpr => |un| {
                try self.applyHygieneExpr(un.operand);
            },
            .AssignmentExpr => |assign| {
                try self.applyHygieneExpr(assign.target);
                try self.applyHygieneExpr(assign.value);
            },
            .MemberExpr => |m| {
                try self.applyHygieneExpr(m.object);
            },
            .IndexExpr => |idx| {
                try self.applyHygieneExpr(idx.array);
                try self.applyHygieneExpr(idx.index);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.applyHygieneExpr(el);
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.applyHygieneExpr(el);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.applyHygieneExpr(f.value);
            },
            .IfExpr => |ie| {
                try self.applyHygieneExpr(ie.condition);
                try self.applyHygieneExpr(ie.then_branch);
                try self.applyHygieneExpr(ie.else_branch);
            },
            .BlockExpr => |be| {
                try self.hygiene_ctx.enterScope();
                defer self.hygiene_ctx.exitScope();
                for (be.statements) |*s| try self.applyHygiene(@constCast(s));
            },
            else => {},
        }
    }

    /// Generate a unique hygienic name
    fn generateHygienicName(self: *MacroExpander, base_name: []const u8) ![]const u8 {
        const name = try std.fmt.allocPrint(
            self.allocator,
            "{s}_{d}",
            .{ base_name, self.expansion_counter },
        );
        self.expansion_counter += 1;
        return name;
    }

    fn addError(self: *MacroExpander, message: []const u8, loc: ast.SourceLocation) !void {
        const msg = try self.allocator.dupe(u8, message);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
    }

    pub fn hasErrors(self: *MacroExpander) bool {
        return self.errors.items.len > 0;
    }
};

/// Variable bindings during macro expansion
const MacroBindings = struct {
    bindings: std.StringHashMap([]const ast.Expr),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) MacroBindings {
        return .{
            .bindings = std.StringHashMap([]const ast.Expr).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *MacroBindings) void {
        var it = self.bindings.valueIterator();
        while (it.next()) |slice| {
            self.allocator.free(slice.*);
        }
        self.bindings.deinit();
    }

    pub fn bind(self: *MacroBindings, name: []const u8, exprs: []const ast.Expr) !void {
        if (try self.bindings.fetchPut(name, exprs)) |old| {
            self.allocator.free(old.value);
        }
    }

    pub fn get(self: *MacroBindings, name: []const u8) ?[]const ast.Expr {
        return self.bindings.get(name);
    }
};

/// Hygiene context for preventing variable capture (lexically scoped).
const HygieneContext = struct {
    /// Stack of lexical scope maps (innermost scope last).
    scopes: std.ArrayList(std.StringHashMap([]const u8)),
    /// All allocated hygienic names (kept alive for AST lifetime until deinit).
    allocated_names: std.ArrayList([]const u8),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) HygieneContext {
        return .{
            .scopes = .empty,
            .allocated_names = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *HygieneContext) void {
        for (self.scopes.items) |*scope| {
            scope.deinit();
        }
        self.scopes.deinit(self.allocator);
        for (self.allocated_names.items) |name| {
            self.allocator.free(name);
        }
        self.allocated_names.deinit(self.allocator);
    }

    pub fn enterScope(self: *HygieneContext) !void {
        try self.scopes.append(self.allocator, std.StringHashMap([]const u8).init(self.allocator));
    }

    pub fn exitScope(self: *HygieneContext) void {
        if (self.scopes.pop()) |scope| {
            var s = scope;
            s.deinit();
        }
    }

    pub fn addRename(self: *HygieneContext, original: []const u8, hygienic: []const u8) !void {
        try self.allocated_names.append(self.allocator, hygienic);
        if (self.scopes.items.len == 0) {
            try self.enterScope();
        }
        try self.scopes.items[self.scopes.items.len - 1].put(original, hygienic);
    }

    pub fn getRename(self: *HygieneContext, name: []const u8) ?[]const u8 {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |hygienic| {
                return hygienic;
            }
        }
        return null;
    }
};

/// Derive macro processor
pub const DeriveMacro = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) DeriveMacro {
        return .{ .allocator = allocator };
    }

    /// Generate Debug trait implementation
    pub fn deriveDebug(self: *DeriveMacro, struct_decl: *ast.StructDecl) ![]ast.Stmt {
        var stmts = std.ArrayList(ast.Stmt).empty;
        errdefer stmts.deinit(self.allocator);

        // Create format string for struct
        var fmt_parts = std.ArrayList(u8).empty;
        defer fmt_parts.deinit(self.allocator);

        try fmt_parts.appendSlice(self.allocator, struct_decl.name);
        try fmt_parts.appendSlice(self.allocator, " { ");

        for (struct_decl.fields, 0..) |field, i| {
            if (i > 0) try fmt_parts.appendSlice(self.allocator, ", ");
            try fmt_parts.appendSlice(self.allocator, field.name);
            try fmt_parts.appendSlice(self.allocator, ": {any}");
        }
        try fmt_parts.appendSlice(self.allocator, " }");

        return try stmts.toOwnedSlice(self.allocator);
    }

    /// Generate Clone trait implementation
    pub fn deriveClone(self: *DeriveMacro, struct_decl: *ast.StructDecl) ![]ast.Stmt {
        var stmts = std.ArrayList(ast.Stmt).empty;
        errdefer stmts.deinit(self.allocator);

        for (struct_decl.fields) |field| {
            _ = field;
        }

        return try stmts.toOwnedSlice(self.allocator);
    }

    /// Generate PartialEq trait implementation
    pub fn derivePartialEq(self: *DeriveMacro, struct_decl: *ast.StructDecl) ![]ast.Stmt {
        var stmts = std.ArrayList(ast.Stmt).empty;
        errdefer stmts.deinit(self.allocator);

        for (struct_decl.fields, 0..) |field, i| {
            _ = field;
            _ = i;
        }

        return try stmts.toOwnedSlice(self.allocator);
    }

    /// Generate Serialize trait implementation
    pub fn deriveSerialize(self: *DeriveMacro, struct_decl: *ast.StructDecl) ![]ast.Stmt {
        var stmts = std.ArrayList(ast.Stmt).empty;
        errdefer stmts.deinit(self.allocator);

        for (struct_decl.fields) |field| {
            _ = field;
        }

        return try stmts.toOwnedSlice(self.allocator);
    }
};

/// Built-in declarative macros
pub const BuiltinMacros = struct {
    /// vec! macro for creating vectors
    pub fn vec(allocator: std.mem.Allocator) !*Macro {
        const macro = try Macro.init(allocator, "vec", .Declarative, .{ .line = 0, .column = 0 });
        errdefer macro.deinit();

        // Rule: vec!($($x:expr),*) => { ... }
        var inner_pattern = MacroPattern.init(allocator);
        try inner_pattern.addFragment(.{ .Variable = .{
            .name = "x",
            .kind = .Expr,
        } });

        var pattern = MacroPattern.init(allocator);
        try pattern.addFragment(.{ .Repetition = .{
            .pattern = inner_pattern,
            .separator = ",",
            .kind = .ZeroOrMore,
            .allocator = allocator,
        } });

        const rep_frags = try allocator.alloc(macro_system.TemplateFragment, 3);
        rep_frags[0] = .{ .Literal = "v.push(" };
        rep_frags[1] = .{ .Variable = "x" };
        rep_frags[2] = .{ .Literal = ");" };

        const template_frags = try allocator.alloc(macro_system.TemplateFragment, 5);
        template_frags[0] = .{ .Literal = "{" };
        template_frags[1] = .{ .Literal = "let mut v = Vec::new();" };
        template_frags[2] = .{ .Repetition = .{
            .fragments = rep_frags,
            .separator = null,
        } };
        template_frags[3] = .{ .Literal = "v" };
        template_frags[4] = .{ .Literal = "}" };

        const rule = MacroRule{
            .pattern = pattern,
            .template = .{
                .fragments = template_frags,
                .allocator = allocator,
            },
        };

        try macro.addRule(rule);
        return macro;
    }

    /// println! macro for formatted printing
    pub fn println(allocator: std.mem.Allocator) !*Macro {
        const macro = try Macro.init(allocator, "println", .Declarative, .{ .line = 0, .column = 0 });
        return macro;
    }

    /// assert! macro for runtime assertions
    pub fn assert(allocator: std.mem.Allocator) !*Macro {
        const macro = try Macro.init(allocator, "assert", .Declarative, .{ .line = 0, .column = 0 });
        return macro;
    }

    /// matches! macro for pattern matching
    pub fn matches(allocator: std.mem.Allocator) !*Macro {
        const macro = try Macro.init(allocator, "matches", .Declarative, .{ .line = 0, .column = 0 });
        return macro;
    }
};
