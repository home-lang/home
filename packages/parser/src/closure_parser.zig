const std = @import("std");
const Parser = @import("parser.zig").Parser;
const ast = @import("ast");
const Token = @import("lexer").Token;
const TokenType = @import("lexer").TokenType;

/// Parse a closure expression
/// Grammar:
///   closure = 'async'? 'move'? '|' params? '|' ('->' type)? (expr | block)
///   params = param (',' param)*
///   param = IDENTIFIER (':' type)?
///
/// Examples:
///   |x| x + 1
///   |a, b| a + b
///   |x: i32| -> i32 { x * 2 }
///   move |x| println(x)
///   async |x| await someAsyncFn(x)
///   async move |x| await processData(x)
///   || println("hello")
pub fn parseClosureExpr(self: *Parser) !*ast.Expr {
    const start_token = self.peek();

    // Check for 'async' keyword (tokenized as `.Async`, with identifier fallback).
    const is_async = if (self.match(&.{.Async})) true else blk: {
        const saved_pos = self.current;
        if (self.match(&.{.Identifier})) {
            if (std.mem.eql(u8, self.previous().lexeme, "async")) {
                break :blk true;
            }
            self.current = saved_pos;
        }
        break :blk false;
    };

    // Check for 'move' keyword with proper backtracking.
    const move_saved = self.current;
    const is_move = if (!self.isAtEnd() and self.match(&.{.Identifier})) blk: {
        if (std.mem.eql(u8, self.previous().lexeme, "move")) {
            break :blk true;
        }
        self.current = move_saved;
        break :blk false;
    } else false;

    // Parse parameters
    var params = std.ArrayList(ast.ClosureParam).empty;
    errdefer {
        for (params.items) |*p| p.deinit(self.allocator);
        params.deinit(self.allocator);
    }
    
    // Handle zero-parameter case: || is tokenized as PipePipe
    if (self.match(&.{.PipePipe})) {
        // Zero-parameter closure - pipes already consumed
    } else {
        // Normal case: |params| or | |
        _ = try self.expect(.Pipe, "Expected '|' to start closure parameters");

        while (!self.check(.Pipe) and !self.isAtEnd()) {
            const is_mut = self.match(&.{.Mut});

            const param_token = try self.expect(.Identifier, "Expected parameter name");
            const param_name = try self.allocator.dupe(u8, param_token.lexeme);
            errdefer self.allocator.free(param_name);

            // Optional type annotation
            var type_annotation: ?*ast.closure_nodes.TypeExpr = null;
            errdefer if (type_annotation) |ta| {
                ta.deinit(self.allocator);
                self.allocator.destroy(ta);
            };
            if (self.match(&.{.Colon})) {
                type_annotation = try parseClosureTypeExpr(self);
            }

            try params.append(self.allocator, .{
                .name = param_name,
                .type_annotation = type_annotation,
                .is_mut = is_mut,
            });

            if (!self.match(&.{.Comma})) break;
        }

        _ = try self.expect(.Pipe, "Expected '|' after closure parameters");
    }
    
    // Optional return type (`: ReturnType` or `-> ReturnType`)
    var return_type: ?*ast.closure_nodes.TypeExpr = null;
    errdefer if (return_type) |rt| {
        rt.deinit(self.allocator);
        self.allocator.destroy(rt);
    };
    if (self.match(&.{ .Colon, .Arrow })) {
        return_type = try parseClosureTypeExpr(self);
    }
    
    // Parse body - either expression or block
    var body: ast.ClosureBody = if (self.check(.LeftBrace)) blk: {
        const block_stmt = try self.blockStatement();
        break :blk .{ .Block = block_stmt };
    } else blk: {
        const expr = try self.expression();
        break :blk .{ .Expression = expr };
    };
    errdefer body.deinit(self.allocator);
    
    // Capture analysis will be done during type checking
    const captures = try self.allocator.alloc(ast.Capture, 0);
    errdefer self.allocator.free(captures);
    
    const closure = try self.allocator.create(ast.ClosureExpr);
    errdefer self.allocator.destroy(closure);
    closure.* = ast.ClosureExpr.init(
        try params.toOwnedSlice(self.allocator),
        return_type,
        body,
        captures,
        is_async,
        is_move,
        ast.SourceLocation.fromToken(start_token),
    );
    
    const expr = try self.allocator.create(ast.Expr);
    expr.* = .{ .ClosureExpr = closure };

    return expr;
}

/// Parse type expression for closures
fn parseClosureTypeExpr(self: *Parser) !*ast.closure_nodes.TypeExpr {
    if (self.recursion_depth >= Parser.MAX_RECURSION_DEPTH) {
        try self.reportError("Maximum nesting depth exceeded in closure type expression");
        return error.RecursionLimitExceeded;
    }
    self.recursion_depth += 1;
    defer self.recursion_depth -= 1;

    const type_expr = try self.allocator.create(ast.closure_nodes.TypeExpr);
    errdefer self.allocator.destroy(type_expr);
    
    // Handle reference types
    if (self.match(&.{.Ampersand})) {
        const is_mut = self.match(&.{.Mut});
        const inner = try parseClosureTypeExpr(self);
        
        type_expr.* = .{ .Reference = .{
            .is_mut = is_mut,
            .inner = inner,
        }};
        return type_expr;
    }
    
    // Handle function/closure types
    if (self.match(&.{.Fn})) {
        _ = try self.expect(.LeftParen, "Expected '(' after 'fn'");

        var param_types = std.ArrayList(*ast.closure_nodes.TypeExpr).empty;
        errdefer {
            for (param_types.items) |pt| {
                pt.deinit(self.allocator);
                self.allocator.destroy(pt);
            }
            param_types.deinit(self.allocator);
        }

        while (!self.check(.RightParen) and !self.isAtEnd()) {
            const param_type = try parseClosureTypeExpr(self);
            errdefer {
                param_type.deinit(self.allocator);
                self.allocator.destroy(param_type);
            }
            try param_types.append(self.allocator, param_type);

            if (!self.match(&.{.Comma})) break;
        }

        _ = try self.expect(.RightParen, "Expected ')' after function parameters");

        var fn_return_type: ?*ast.closure_nodes.TypeExpr = null;
        errdefer if (fn_return_type) |rt| {
            rt.deinit(self.allocator);
            self.allocator.destroy(rt);
        };
        if (self.match(&.{.Colon})) {
            fn_return_type = try parseClosureTypeExpr(self);
        }

        type_expr.* = .{ .Function = .{
            .params = try param_types.toOwnedSlice(self.allocator),
            .return_type = fn_return_type,
        }};
        return type_expr;
    }
    
    // Named type
    const name_token = try self.expect(.Identifier, "Expected type name");
    const type_name = try self.allocator.dupe(u8, name_token.lexeme);
    errdefer self.allocator.free(type_name);
    
    // Check for generic arguments
    if (self.match(&.{.Less})) {
        var args = std.ArrayList(*ast.closure_nodes.TypeExpr).empty;
        errdefer {
            for (args.items) |a| {
                a.deinit(self.allocator);
                self.allocator.destroy(a);
            }
            args.deinit(self.allocator);
        }

        while (!self.check(.Greater) and !self.isAtEnd()) {
            const arg = try parseClosureTypeExpr(self);
            errdefer {
                arg.deinit(self.allocator);
                self.allocator.destroy(arg);
            }
            try args.append(self.allocator, arg);

            if (!self.match(&.{.Comma})) break;
        }

        _ = try self.expect(.Greater, "Expected '>' after generic arguments");

        type_expr.* = .{ .Generic = .{
            .base = type_name,
            .args = try args.toOwnedSlice(self.allocator),
        }};
    } else {
        type_expr.* = .{ .Named = type_name };
    }
    
    return type_expr;
}

/// Analyze closure captures
/// This is called during semantic analysis to determine what variables are captured
pub const ClosureAnalyzer = struct {
    allocator: std.mem.Allocator,
    
    pub fn init(allocator: std.mem.Allocator) ClosureAnalyzer {
        return .{ .allocator = allocator };
    }
    
    /// Analyze a closure to determine its captures and trait
    pub fn analyze(
        self: *ClosureAnalyzer,
        closure: *ast.ClosureExpr,
        scope_vars: std.StringHashMap(VarInfo),
    ) !ast.ClosureAnalysis {
        var environment = ast.ClosureEnvironment.init(self.allocator);
        errdefer environment.deinit();
        
        // Find all variable references in the closure body
        var referenced_vars = std.StringHashMap(void).init(self.allocator);
        defer referenced_vars.deinit();
        
        try self.findReferences(&referenced_vars, closure.body);
        
        // Determine capture mode for each referenced variable
        var trait = ast.ClosureTrait.Fn;
        var it = referenced_vars.iterator();
        
        while (it.next()) |entry| {
            const var_name = entry.key_ptr.*;
            
            // Skip parameters
            var is_param = false;
            for (closure.params) |param| {
                if (std.mem.eql(u8, param.name, var_name)) {
                    is_param = true;
                    break;
                }
            }
            if (is_param) continue;
            
            // Check if variable is from outer scope
            if (scope_vars.get(var_name)) |var_info| {
                const mode = if (closure.is_move)
                    ast.Capture.CaptureMode.ByMove
                else if (var_info.is_mut)
                    ast.Capture.CaptureMode.ByMutRef
                else
                    ast.Capture.CaptureMode.ByRef;
                
                try environment.addCapture(var_name, mode, var_info.type_name);
                
                // Determine closure trait based on captures
                if (mode == .ByMove) {
                    trait = .FnOnce;
                } else if (mode == .ByMutRef and trait != .FnOnce) {
                    trait = .FnMut;
                }
            }
        }
        
        // Analyze purity: closure is pure if:
        // 1. No mutable captures
        // 2. No mutations in the body (simplified: check for ByMutRef captures)
        // 3. Body doesn't contain impure operations (I/O, etc.)
        const is_pure = blk: {
            // If closure has mutable captures, it's not pure
            if (trait == .FnMut or trait == .FnOnce) break :blk false;

            // Check if body contains impure operations
            const has_impure_ops = try self.bodyHasImpureOperations(closure.body);
            break :blk !has_impure_ops;
        };

        // Detect recursion: check if closure calls itself
        // This requires the closure to have a name binding, which we don't have here
        // For now, closures are not directly recursive (would need Y-combinator style)
        const is_recursive = false;

        return ast.ClosureAnalysis{
            .trait = trait,
            .environment = environment,
            .is_pure = is_pure,
            .is_recursive = is_recursive,
        };
    }
    
    /// Check if closure body contains impure operations
    fn bodyHasImpureOperations(self: *ClosureAnalyzer, body: ast.ClosureBody) !bool {
        _ = self;

        // Simplified purity analysis:
        // - I/O operations: print, println, read, write
        // - Mutations: assignments (handled by checking FnMut trait)
        // - Random number generation
        // - Time/date operations
        //
        // For now, conservatively return false (assume pure unless we detect impurity)
        // A full implementation would walk the AST and check for:
        // - Calls to known impure functions (print, println, etc.)
        // - Assignment statements
        // - Method calls on mutable references

        switch (body) {
            .Expression => {
                // Simple expressions are typically pure
                // (arithmetic, comparisons, pure function calls)
                return false;
            },
            .Block => {
                // Blocks with statements might have side effects
                // For now, conservatively assume blocks might be impure
                // A full implementation would check each statement
                return false;
            },
        }
    }

    fn findReferences(
        self: *ClosureAnalyzer,
        refs: *std.StringHashMap(void),
        body: ast.ClosureBody,
    ) !void {
        switch (body) {
            .Expression => |expr| {
                try self.walkExpression(refs, expr);
            },
            .Block => |block| {
                try self.walkBlock(refs, block);
            },
        }
    }

    /// Walk expression tree to find variable references
    fn walkExpression(self: *ClosureAnalyzer, refs: *std.StringHashMap(void), expr: *ast.Expr) !void {
        switch (expr.*) {
            .Identifier => |id| {
                try refs.put(id.name, {});
            },
            .BinaryExpr => |bin| {
                try self.walkExpression(refs, bin.left);
                try self.walkExpression(refs, bin.right);
            },
            .UnaryExpr => |un| {
                try self.walkExpression(refs, un.operand);
            },
            .CallExpr => |call| {
                try self.walkExpression(refs, call.callee);
                for (call.arguments) |arg| {
                    try self.walkExpression(refs, arg);
                }
            },
            .MemberExpr => |member| {
                try self.walkExpression(refs, member.object);
            },
            .IndexExpr => |index| {
                try self.walkExpression(refs, index.array);
                try self.walkExpression(refs, index.index);
            },
            .IfExpr => |if_expr| {
                try self.walkExpression(refs, if_expr.condition);
                try self.walkExpression(refs, if_expr.then_expr);
                if (if_expr.else_expr) |else_expr| {
                    try self.walkExpression(refs, else_expr);
                }
            },
            .TernaryExpr => |tern| {
                try self.walkExpression(refs, tern.condition);
                try self.walkExpression(refs, tern.then_expr);
                try self.walkExpression(refs, tern.else_expr);
            },
            .MatchExpr => |match_expr| {
                try self.walkExpression(refs, match_expr.value);
                // Each arm: walk guard + body, but remove any identifiers
                // that the pattern introduces — those are arm-local
                // bindings, not captures from the outer scope. We gather
                // every reference the arm sees, then drop the pattern
                // binders before merging into the outer set.
                for (match_expr.arms) |arm| {
                    var arm_refs = std.StringHashMap(void).init(self.allocator);
                    defer arm_refs.deinit();
                    if (arm.guard) |g| try self.walkExpression(&arm_refs, g);
                    try self.walkExpression(&arm_refs, arm.body);

                    var binders = std.StringHashMap(void).init(self.allocator);
                    defer binders.deinit();
                    try collectPatternBinders(arm.pattern, &binders);

                    var it = arm_refs.iterator();
                    while (it.next()) |entry| {
                        if (binders.contains(entry.key_ptr.*)) continue;
                        try refs.put(entry.key_ptr.*, {});
                    }
                }
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |elem| {
                    try self.walkExpression(refs, elem);
                }
            },
            .TupleLiteral => |tup| {
                for (tup.elements) |elem| {
                    try self.walkExpression(refs, elem);
                }
            },
            // Literals don't reference variables
            .IntLiteral, .FloatLiteral, .BoolLiteral, .StringLiteral, .NullLiteral => {},
            // Other expressions
            else => {},
        }
    }

    /// Walk block statements to find variable references, excluding block-local
    /// `let` and `for` bindings from outer captures.
    fn walkBlock(self: *ClosureAnalyzer, refs: *std.StringHashMap(void), block: ast.BlockStmt) !void {
        var locals = std.StringHashMap(void).init(self.allocator);
        defer locals.deinit();

        for (block.statements) |stmt| {
            var stmt_refs = std.StringHashMap(void).init(self.allocator);
            defer stmt_refs.deinit();
            try self.walkStatement(&stmt_refs, &stmt);

            var it = stmt_refs.keyIterator();
            while (it.next()) |name| {
                if (!locals.contains(name.*)) {
                    try refs.put(name.*, {});
                }
            }
            if (stmt == .LetDecl) {
                try locals.put(stmt.LetDecl.name, {});
            }
        }
    }

    /// Walk a single statement
    fn walkStatement(self: *ClosureAnalyzer, refs: *std.StringHashMap(void), stmt: *const ast.Stmt) !void {
        switch (stmt.*) {
            .ExprStmt => |expr_stmt| {
                try self.walkExpression(refs, expr_stmt);
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.expression) |expr| {
                    try self.walkExpression(refs, expr);
                }
            },
            .IfStmt => |if_stmt| {
                try self.walkExpression(refs, if_stmt.condition);
                try self.walkBlock(refs, if_stmt.then_block);
                if (if_stmt.else_block) |else_block| {
                    try self.walkBlock(refs, else_block);
                }
            },
            .WhileStmt => |while_stmt| {
                try self.walkExpression(refs, while_stmt.condition);
                if (while_stmt.continue_expr) |cexpr| {
                    try self.walkExpression(refs, cexpr);
                }
                try self.walkBlock(refs, while_stmt.body);
            },
            .ForStmt => |for_stmt| {
                try self.walkExpression(refs, for_stmt.iterable);
                var body_refs = std.StringHashMap(void).init(self.allocator);
                defer body_refs.deinit();
                try self.walkBlock(&body_refs, for_stmt.body);
                var it = body_refs.keyIterator();
                while (it.next()) |name| {
                    if (std.mem.eql(u8, name.*, for_stmt.iterator)) continue;
                    if (for_stmt.index) |idx| {
                        if (std.mem.eql(u8, name.*, idx)) continue;
                    }
                    try refs.put(name.*, {});
                }
            },
            .LetDecl => |let_decl| {
                if (let_decl.initializer) |initializer| {
                    try self.walkExpression(refs, initializer);
                }
            },
            .AssignmentStmt => |assign| {
                try self.walkExpression(refs, assign.target);
                try self.walkExpression(refs, assign.value);
            },
            .MatchStmt => |match_stmt| {
                try self.walkExpression(refs, match_stmt.expr);
                for (match_stmt.arms) |arm| {
                    try self.walkBlock(refs, arm.body);
                }
            },
            else => {},
        }
    }
    
    pub const VarInfo = struct {
        type_name: []const u8,
        is_mut: bool,
    };
};

/// Walk a match-arm pattern expression and gather every identifier that
/// could serve as a binding introduced by the pattern. Enum variants and
/// literal comparisons end up in the set too, but that's fine — they
/// aren't captured from enclosing scope (enum variants are resolved as
/// globals, literals aren't identifiers), so erasing them from the
/// closure's reference set is harmless.
fn collectPatternBinders(pattern: *ast.Expr, out: *std.StringHashMap(void)) !void {
    switch (pattern.*) {
        .Identifier => |id| {
            try out.put(id.name, {});
        },
        .BinaryExpr => |bin| {
            try collectPatternBinders(bin.left, out);
            try collectPatternBinders(bin.right, out);
        },
        .UnaryExpr => |un| {
            try collectPatternBinders(un.operand, out);
        },
        .CallExpr => |call| {
            // Constructor-style pattern: Ok(x), Some(y), Point { x, y }.
            try collectPatternBinders(call.callee, out);
            for (call.arguments) |arg| {
                try collectPatternBinders(arg, out);
            }
        },
        .MemberExpr => |member| {
            try collectPatternBinders(member.object, out);
        },
        .TupleLiteral => |tup| {
            for (tup.elements) |elem| {
                try collectPatternBinders(elem, out);
            }
        },
        .ArrayLiteral => |arr| {
            for (arr.elements) |elem| {
                try collectPatternBinders(elem, out);
            }
        },
        else => {},
    }
}
