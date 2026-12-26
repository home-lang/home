const std = @import("std");
const Parser = @import("parser.zig").Parser;
const ast = @import("ast");
const Token = @import("lexer").Token;
const TokenType = @import("lexer").TokenType;

/// Parse a trait declaration
/// Grammar: trait IDENTIFIER typeParams? (':' traitList)? whereClause? '{' traitBody '}'
pub fn parseTraitDeclaration(self: *Parser) !ast.Stmt {
    const trait_token = self.previous();
    
    // Parse trait name
    const name_token = try self.expect(.Identifier, "Expected trait name");
    const name = try self.allocator.dupe(u8, name_token.lexeme);
    errdefer self.allocator.free(name);
    
    // Parse optional generic parameters
    var generic_params = std.ArrayList(ast.GenericParam).empty;
    errdefer {
        for (generic_params.items) |gp| {
            self.allocator.free(gp.name);
            for (gp.bounds) |b| self.allocator.free(b);
            self.allocator.free(gp.bounds);
        }
        generic_params.deinit(self.allocator);
    }
    
    if (self.match(&.{.Less})) {
        while (!self.check(.Greater) and !self.isAtEnd()) {
            const param_token = try self.expect(.Identifier, "Expected generic parameter name");
            const param_name = try self.allocator.dupe(u8, param_token.lexeme);
            errdefer self.allocator.free(param_name);

            // Parse optional trait bounds (T: Clone + Debug)
            var bounds = std.ArrayList([]const u8).empty;
            errdefer {
                for (bounds.items) |b| self.allocator.free(b);
                bounds.deinit(self.allocator);
            }

            if (self.match(&.{.Colon})) {
                while (true) {
                    const bound_token = try self.expect(.Identifier, "Expected trait bound");
                    const bound = try self.allocator.dupe(u8, bound_token.lexeme);
                    errdefer self.allocator.free(bound);
                    try bounds.append(self.allocator, bound);

                    if (!self.match(&.{.Plus})) break;
                }
            }

            const owned_bounds = try bounds.toOwnedSlice(self.allocator);
            errdefer {
                for (owned_bounds) |b| self.allocator.free(b);
                self.allocator.free(owned_bounds);
            }
            try generic_params.append(self.allocator, .{
                .name = param_name,
                .bounds = owned_bounds,
                .default_type = null,
            });

            if (!self.match(&.{.Comma})) break;
        }

        _ = try self.expect(.Greater, "Expected '>' after generic parameters");
    }
    
    // Parse optional super traits (: Trait1 + Trait2)
    var super_traits = std.ArrayList([]const u8).empty;
    errdefer {
        for (super_traits.items) |st| self.allocator.free(st);
        super_traits.deinit(self.allocator);
    }
    
    if (self.match(&.{.Colon})) {
        while (true) {
            const trait_token_super = try self.expect(.Identifier, "Expected super trait name");
            const super_trait = try self.allocator.dupe(u8, trait_token_super.lexeme);
            errdefer self.allocator.free(super_trait);
            try super_traits.append(self.allocator, super_trait);
            
            if (!self.match(&.{.Plus})) break;
        }
    }
    
    // Parse optional where clause
    var where_clause: ?*ast.WhereClause = null;
    if (self.match(&.{.Where})) {
        where_clause = try self.parseWhereClause();
    }
    
    // Parse trait body
    _ = try self.expect(.LeftBrace, "Expected '{' after trait declaration");
    
    var methods = std.ArrayList(ast.TraitMethod).empty;
    errdefer methods.deinit(self.allocator);
    
    var associated_types = std.ArrayList(ast.AssociatedType).empty;
    errdefer {
        for (associated_types.items) |at| {
            self.allocator.free(at.name);
            for (at.bounds) |b| self.allocator.free(b);
            self.allocator.free(at.bounds);
        }
        associated_types.deinit(self.allocator);
    }
    
    while (!self.check(.RightBrace) and !self.isAtEnd()) {
        // Associated type: type Name: Bounds = DefaultType;
        if (self.match(&.{.Type})) {
            const type_name_token = try self.expect(.Identifier, "Expected associated type name");
            const type_name = try self.allocator.dupe(u8, type_name_token.lexeme);
            errdefer self.allocator.free(type_name);

            var type_bounds = std.ArrayList([]const u8).empty;
            errdefer {
                for (type_bounds.items) |b| self.allocator.free(b);
                type_bounds.deinit(self.allocator);
            }
            
            if (self.match(&.{.Colon})) {
                while (true) {
                    const bound_token = try self.expect(.Identifier, "Expected trait bound");
                    const bound = try self.allocator.dupe(u8, bound_token.lexeme);
                    errdefer self.allocator.free(bound);
                    try type_bounds.append(self.allocator, bound);
                    
                    if (!self.match(&.{.Plus})) break;
                }
            }
            
            var default_type: ?*ast.TypeExpr = null;
            if (self.match(&.{.Equal})) {
                default_type = try self.parseTypeExpr();
            }
            
            _ = try self.expect(.Semicolon, "Expected ';' after associated type");
            
            const owned_type_bounds = try type_bounds.toOwnedSlice(self.allocator);
            errdefer {
                for (owned_type_bounds) |b| self.allocator.free(b);
                self.allocator.free(owned_type_bounds);
            }
            try associated_types.append(self.allocator, .{
                .name = type_name,
                .bounds = owned_type_bounds,
                .default_type = default_type,
            });
            continue;
        }
        
        // Method signature
        const is_async = self.match(&.{.Async});
        _ = try self.expect(.Fn, "Expected 'fn' for trait method");
        
        const method_name_token = try self.expect(.Identifier, "Expected method name");
        const method_name = try self.allocator.dupe(u8, method_name_token.lexeme);
        errdefer self.allocator.free(method_name);

        // Parse parameters
        _ = try self.expect(.LeftParen, "Expected '(' after method name");
        
        var params = std.ArrayList(ast.FnParam).empty;
        defer params.deinit(self.allocator);
        
        while (!self.check(.RightParen) and !self.isAtEnd()) {
            // Check for self parameter
            const is_self = self.check(.SelfValue);
            var is_mut = false;
            var param_name: []const u8 = undefined;
            var type_expr: *ast.TypeExpr = undefined;
            
            if (is_self) {
                _ = self.advance();
                param_name = try self.allocator.dupe(u8, "self");
                
                // Create Self type
                type_expr = try self.allocator.create(ast.TypeExpr);
                type_expr.* = .SelfType;
            } else if (self.match(&.{.Ampersand})) {
                // Reference parameter
                is_mut = self.match(&.{.Mut});
                
                if (self.match(&.{.SelfValue})) {
                    param_name = try self.allocator.dupe(u8, "self");
                    
                    const inner = try self.allocator.create(ast.TypeExpr);
                    inner.* = .SelfType;
                    
                    type_expr = try self.allocator.create(ast.TypeExpr);
                    type_expr.* = .{ .Reference = .{ .is_mut = is_mut, .inner = inner } };
                } else {
                    const param_name_token = try self.expect(.Identifier, "Expected parameter name");
                    param_name = try self.allocator.dupe(u8, param_name_token.lexeme);
                    _ = try self.expect(.Colon, "Expected ':' after parameter name");
                    type_expr = try self.parseTypeExpr();
                }
            } else {
                const param_name_token = try self.expect(.Identifier, "Expected parameter name");
                param_name = try self.allocator.dupe(u8, param_name_token.lexeme);
                _ = try self.expect(.Colon, "Expected ':' after parameter name");
                type_expr = try self.parseTypeExpr();
            }
            
            try params.append(self.allocator, .{
                .name = param_name,
                .type_expr = type_expr,
                .is_mut = is_mut,
                .is_self = is_self,
            });
            
            if (!self.match(&.{.Comma})) break;
        }
        
        _ = try self.expect(.RightParen, "Expected ')' after parameters");
        
        // Parse return type (TypeScript-style with colon)
        var return_type: ?*ast.TypeExpr = null;
        if (self.match(&.{.Colon})) {
            return_type = try self.parseTypeExpr();
        }
        
        // Check for default implementation
        var has_default = false;
        var default_body: ?*ast.BlockStmt = null;
        
        if (self.check(.LeftBrace)) {
            has_default = true;
            default_body = try self.blockStatement();
        } else {
            _ = try self.expect(.Semicolon, "Expected ';' after method signature");
        }
        
        try methods.append(self.allocator, .{
            .name = method_name,
            .params = try params.toOwnedSlice(self.allocator),
            .return_type = return_type,
            .is_async = is_async,
            .has_default_impl = has_default,
            .default_body = default_body,
        });
    }
    
    _ = try self.expect(.RightBrace, "Expected '}' after trait body");
    
    const trait_decl = try self.allocator.create(ast.TraitDecl);
    trait_decl.* = ast.TraitDecl.init(
        name,
        try generic_params.toOwnedSlice(self.allocator),
        try super_traits.toOwnedSlice(self.allocator),
        try methods.toOwnedSlice(self.allocator),
        try associated_types.toOwnedSlice(self.allocator),
        where_clause,
        ast.SourceLocation.fromToken(trait_token),
    );
    
    return ast.Stmt{ .TraitDecl = trait_decl };
}

/// Parse an impl declaration
/// Grammar: impl typeParams? TRAIT? for TYPE whereClause? '{' implBody '}'
pub fn parseImplDeclaration(self: *Parser) !ast.Stmt {
    const impl_token = self.previous();
    
    // Parse optional generic parameters
    var generic_params = std.ArrayList(ast.GenericParam).empty;
    defer generic_params.deinit(self.allocator);
    
    if (self.match(&.{.Less})) {
        while (!self.check(.Greater) and !self.isAtEnd()) {
            const param_token = try self.expect(.Identifier, "Expected generic parameter name");
            const param_name = try self.allocator.dupe(u8, param_token.lexeme);
            errdefer self.allocator.free(param_name);

            var bounds = std.ArrayList([]const u8).empty;
            defer bounds.deinit(self.allocator);
            
            if (self.match(&.{.Colon})) {
                while (true) {
                    const bound_token = try self.expect(.Identifier, "Expected trait bound");
                    const bound = try self.allocator.dupe(u8, bound_token.lexeme);
                    try bounds.append(self.allocator, bound);
                    
                    if (!self.match(&.{.Plus})) break;
                }
            }
            
            try generic_params.append(self.allocator, .{
                .name = param_name,
                .bounds = try bounds.toOwnedSlice(self.allocator),
                .default_type = null,
            });
            
            if (!self.match(&.{.Comma})) break;
        }
        
        _ = try self.expect(.Greater, "Expected '>' after generic parameters");
    }
    
    // Parse trait name (optional for inherent impl)
    var trait_name: ?[]const u8 = null;
    var for_type: *ast.TypeExpr = undefined;
    
    // Look ahead to determine if this is "impl Trait[<Args>] for Type" or "impl Type"
    if (self.check(.Identifier)) {
        const checkpoint = self.current;
        const first_ident = self.advance();
        // Skip optional generic trait arguments (`impl Add<i32> for Vec2`) during lookahead.
        if (self.match(&.{.Less})) {
            var angle_depth: usize = 1;
            while (angle_depth > 0 and !self.isAtEnd()) {
                if (self.match(&.{.Less})) {
                    angle_depth += 1;
                } else if (self.match(&.{.RightShift})) {
                    angle_depth -|= 2;
                } else if (self.match(&.{.Greater})) {
                    angle_depth -= 1;
                } else {
                    _ = self.advance();
                }
            }
        }
        if (self.check(.For)) {
            // Reconstruct trait name (including generic args if present)
            var tbuf = std.ArrayList(u8).empty;
            defer tbuf.deinit(self.allocator);
            var ti = checkpoint;
            while (ti < self.current) : (ti += 1) {
                try tbuf.appendSlice(self.allocator, self.tokens[ti].lexeme);
            }
            trait_name = try tbuf.toOwnedSlice(self.allocator);
            _ = first_ident;
            errdefer if (trait_name) |tn| self.allocator.free(tn);
            _ = self.advance(); // consume 'for'
            for_type = try self.parseTypeExpr();
        } else {
            // This is "impl Type" - restore and parse type
            self.current = checkpoint;
            for_type = try self.parseTypeExpr();
        }
    } else {
        for_type = try self.parseTypeExpr();
    }
    
    // Parse optional where clause
    var where_clause: ?*ast.WhereClause = null;
    if (self.match(&.{.Where})) {
        where_clause = try self.parseWhereClause();
    }
    
    // Parse impl body
    _ = try self.expect(.LeftBrace, "Expected '{' after impl declaration");
    
    var methods = std.ArrayList(*ast.FnDecl).empty;
    defer methods.deinit(self.allocator);
    
    while (!self.check(.RightBrace) and !self.isAtEnd()) {
        // Parse method (must be a function), preserving `pub` and `async` modifiers!
        const is_pub = self.match(&.{.Pub});
        const is_async = self.match(&.{.Async});
        _ = try self.expect(.Fn, "Expected 'fn' in impl block");

        const method_stmt = try self.functionDeclaration(false, false);
        if (method_stmt == .FnDecl) {
            method_stmt.FnDecl.is_public = is_pub;
            method_stmt.FnDecl.is_async = is_async;
            try methods.append(self.allocator, method_stmt.FnDecl);
        }
    }
    
    _ = try self.expect(.RightBrace, "Expected '}' after impl body");
    
    const impl_decl = try self.allocator.create(ast.ImplDecl);
    impl_decl.* = ast.ImplDecl.init(
        trait_name,
        for_type,
        try generic_params.toOwnedSlice(self.allocator),
        try methods.toOwnedSlice(self.allocator),
        where_clause,
        ast.SourceLocation.fromToken(impl_token),
        self.allocator,
    );
    
    return ast.Stmt{ .ImplDecl = impl_decl };
}

/// Parse an extend declaration (extension methods)
/// Grammar: extend TypeExpr '{' methods* '}'
/// Example: extend string { fn is_email(&self): bool { ... } }
pub fn parseExtendDeclaration(self: *Parser) !ast.Stmt {
    const extend_token = self.previous();

    // Parse optional generic parameters
    var generic_params = std.ArrayList(ast.GenericParam).empty;
    defer generic_params.deinit(self.allocator);

    if (self.match(&.{.Less})) {
        while (!self.check(.Greater) and !self.isAtEnd()) {
            const param_token = try self.expect(.Identifier, "Expected generic parameter name");
            const param_name = try self.allocator.dupe(u8, param_token.lexeme);

            var bounds = std.ArrayList([]const u8).empty;
            defer bounds.deinit(self.allocator);

            if (self.match(&.{.Colon})) {
                while (true) {
                    const bound_token = try self.expect(.Identifier, "Expected trait bound");
                    const bound = try self.allocator.dupe(u8, bound_token.lexeme);
                    try bounds.append(self.allocator, bound);

                    if (!self.match(&.{.Plus})) break;
                }
            }

            try generic_params.append(self.allocator, .{
                .name = param_name,
                .bounds = try bounds.toOwnedSlice(self.allocator),
                .default_type = null,
            });

            if (!self.match(&.{.Comma})) break;
        }

        _ = try self.expect(.Greater, "Expected '>' after generic parameters");
    }

    // Parse the target type to extend
    const target_type = try self.parseTypeExpr();

    // Parse optional where clause
    var where_clause: ?*ast.WhereClause = null;
    if (self.match(&.{.Where})) {
        where_clause = try self.parseWhereClause();
    }

    // Parse extend body
    _ = try self.expect(.LeftBrace, "Expected '{' after extend declaration");

    var methods = std.ArrayList(*ast.FnDecl).empty;
    defer methods.deinit(self.allocator);

    while (!self.check(.RightBrace) and !self.isAtEnd()) {
        // Parse method (must be a function), preserving `pub` and `async` modifiers!
        const is_pub = self.match(&.{.Pub});
        const is_async = self.match(&.{.Async});
        _ = try self.expect(.Fn, "Expected 'fn' in extend block");

        const method_stmt = try self.functionDeclaration(false, false);
        if (method_stmt == .FnDecl) {
            method_stmt.FnDecl.is_public = is_pub;
            method_stmt.FnDecl.is_async = is_async;
            try methods.append(self.allocator, method_stmt.FnDecl);
        }
    }

    _ = try self.expect(.RightBrace, "Expected '}' after extend body");

    const extend_decl = try self.allocator.create(ast.ExtendDecl);
    extend_decl.* = ast.ExtendDecl.init(
        target_type,
        try generic_params.toOwnedSlice(self.allocator),
        try methods.toOwnedSlice(self.allocator),
        where_clause,
        ast.SourceLocation.fromToken(extend_token),
    );

    return ast.Stmt{ .ExtendDecl = extend_decl };
}

/// Parse a where clause
/// Grammar: where TYPE: TRAIT (+ TRAIT)* (, TYPE: TRAIT (+ TRAIT)*)*
pub fn parseWhereClause(self: *Parser) !*ast.WhereClause {
    var bounds = std.ArrayList(ast.WhereBound).empty;
    defer bounds.deinit(self.allocator);
    
    while (true) {
        const type_param_token = try self.expect(.Identifier, "Expected type parameter in where clause");
        const type_param = try self.allocator.dupe(u8, type_param_token.lexeme);
        
        _ = try self.expect(.Colon, "Expected ':' after type parameter");
        
        var trait_bounds = std.ArrayList([]const u8).empty;
        defer trait_bounds.deinit(self.allocator);

        while (true) {
            // Check for function type bound: fn(T1, T2) or fn(&T)
            if (self.check(.Fn)) {
                const fn_type = try self.parseTypeAnnotation();
                try trait_bounds.append(self.allocator, fn_type);
            } else {
                const trait_token = try self.expect(.Identifier, "Expected trait bound");
                const trait_bound = try self.allocator.dupe(u8, trait_token.lexeme);
                try trait_bounds.append(self.allocator, trait_bound);
            }

            if (!self.match(&.{.Plus})) break;
        }
        
        try bounds.append(self.allocator, .{
            .type_param = type_param,
            .trait_bounds = try trait_bounds.toOwnedSlice(self.allocator),
        });
        
        if (!self.match(&.{.Comma})) break;
        if (self.check(.LeftBrace)) break; // End of where clause
    }
    
    const where_clause = try self.allocator.create(ast.WhereClause);
    where_clause.* = .{
        .bounds = try bounds.toOwnedSlice(self.allocator),
    };
    
    return where_clause;
}

/// Parse a type expression
pub fn parseTypeExpr(self: *Parser) !*ast.TypeExpr {
    self.recursion_depth += 1;
    defer self.recursion_depth -= 1;
    if (self.recursion_depth > 256) {
        try self.reportError("Type expression nesting exceeds maximum depth (256)");
        return error.Overflow;
    }

    const type_expr = try self.allocator.create(ast.TypeExpr);
    errdefer self.allocator.destroy(type_expr);
    
    // Handle dyn Trait (trait object)
    if (self.match(&.{.Dyn})) {
        const trait_token = try self.expect(.Identifier, "Expected trait name after 'dyn'");
        const trait_name = try self.allocator.dupe(u8, trait_token.lexeme);
        
        var bounds = std.ArrayList([]const u8).empty;
        defer bounds.deinit(self.allocator);
        
        if (self.match(&.{.Plus})) {
            while (true) {
                const bound_token = try self.expect(.Identifier, "Expected trait bound");
                const bound = try self.allocator.dupe(u8, bound_token.lexeme);
                try bounds.append(self.allocator, bound);
                
                if (!self.match(&.{.Plus})) break;
            }
        }
        
        type_expr.* = .{ .TraitObject = .{
            .trait_name = trait_name,
            .bounds = try bounds.toOwnedSlice(self.allocator),
        }};
        return type_expr;
    }
    
    // Handle Self type
    if (self.match(&.{.SelfType})) {
        type_expr.* = .SelfType;
        return type_expr;
    }
    
    // Handle reference types (&T, &mut T)
    if (self.match(&.{.Ampersand})) {
        const is_mut = self.match(&.{.Mut});
        const inner = try self.parseTypeExpr();

        type_expr.* = .{ .Reference = .{
            .is_mut = is_mut,
            .inner = inner,
        }};
        return type_expr;
    }

    // Handle optional types (?T)
    if (self.match(&.{.Question})) {
        const inner = try self.parseTypeExpr();
        type_expr.* = .{ .Nullable = inner };
        return type_expr;
    }

    // Handle pointer types (*T, *mut T)
    if (self.match(&.{.Star})) {
        const is_mut = self.match(&.{.Mut});
        const inner = try self.parseTypeExpr();
        type_expr.* = .{ .Pointer = .{
            .is_mut = is_mut,
            .inner = inner,
        }};
        return type_expr;
    }

    // Handle slice types ([]T)
    if (self.match(&.{.LeftBracket})) {
        _ = try self.expect(.RightBracket, "Expected ']' for slice type");
        const inner = try self.parseTypeExpr();
        type_expr.* = .{ .Array = .{ .element = inner, .size = null } };
        return type_expr;
    }

    // Handle named types and generics
    const name_token = try self.expect(.Identifier, "Expected type name");
    const type_name = try self.allocator.dupe(u8, name_token.lexeme);
    
    // Check for generic arguments (supports nested `>>` via `pending_greater`)
    if (self.match(&.{.Less})) {
        var args = std.ArrayList(*ast.TypeExpr).empty;
        defer args.deinit(self.allocator);

        while (!self.check(.Greater) and !self.check(.RightShift) and self.pending_greater == 0 and !self.isAtEnd()) {
            const arg = try self.parseTypeExpr();
            try args.append(self.allocator, arg);

            if (self.pending_greater > 0 or !self.match(&.{.Comma})) break;
        }

        if (self.check(.RightShift)) {
            self.pending_greater += 1;
            _ = self.advance();
        } else if (self.pending_greater > 0) {
            self.pending_greater -= 1;
        } else {
            _ = try self.expect(.Greater, "Expected '>' after generic arguments");
        }

        type_expr.* = .{ .Generic = .{
            .base = type_name,
            .args = try args.toOwnedSlice(self.allocator),
        }};
    } else {
        type_expr.* = .{ .Named = type_name };
    }

    // Check for nullable suffix (Type?) only when not mid-`>>` split
    if (self.pending_greater == 0 and self.match(&.{.Question})) {
        const nullable_expr = try self.allocator.create(ast.TypeExpr);
        nullable_expr.* = .{ .Nullable = type_expr };
        return nullable_expr;
    }

    return type_expr;
}
