const std = @import("std");
const ast = @import("ast");
const Type = @import("type_system.zig").Type;
const TraitSystem = @import("traits").TraitSystem;

/// Generic type system with monomorphization
pub const GenericHandler = struct {
    allocator: std.mem.Allocator,
    /// Arena owning all monomorphized AST clones and substituted composite Type nodes
    arena: std.heap.ArenaAllocator,
    /// Map from (generic function/struct, concrete types) to monomorphized version
    monomorphizations: std.StringHashMap(MonomorphizationInfo),
    errors: std.ArrayList(GenericError),
    trait_system: *TraitSystem,

    pub const GenericError = struct {
        message: []const u8,
        loc: ast.SourceLocation,
    };

    pub const MonomorphizationInfo = struct {
        /// Original generic definition
        generic_name: []const u8,
        /// Concrete type arguments
        type_args: []const Type,
        /// Generated monomorphic name (e.g., "Vec_i32", "max_f64")
        monomorphic_name: []const u8,
        /// The instantiated type/function
        concrete_item: union(enum) {
            Function: *ast.FunctionDecl,
            Struct: Type.StructType,
            Enum: Type.EnumType,
        },
    };

    pub fn init(allocator: std.mem.Allocator, trait_system: *TraitSystem) GenericHandler {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .monomorphizations = std.StringHashMap(MonomorphizationInfo).init(allocator),
            .errors = std.ArrayList(GenericError).empty,
            .trait_system = trait_system,
        };
    }

    pub fn deinit(self: *GenericHandler) void {
        var it = self.monomorphizations.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.monomorphic_name);
            self.allocator.free(entry.value_ptr.type_args);
        }
        self.monomorphizations.deinit();

        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Check if type arguments satisfy trait bounds
    pub fn checkBounds(
        self: *GenericHandler,
        type_params: []const TypeParameter,
        type_args: []const Type,
        loc: ast.SourceLocation,
    ) !bool {
        if (type_params.len != type_args.len) {
            try self.addError("Wrong number of type arguments", loc);
            return false;
        }

        for (type_params, type_args) |param, arg| {
            for (param.bounds) |bound_type| {
                // Check if arg satisfies the trait bound
                if (!try self.satisfiesBound(arg, bound_type, loc)) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Type does not satisfy bound",
                        .{},
                    );
                    try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
                    return false;
                }
            }
        }

        return true;
    }

    /// Check if a type satisfies a trait bound.
    /// Returns true if `typ` implements the trait named by `bound`.
    fn satisfiesBound(
        self: *GenericHandler,
        typ: Type,
        bound: Type,
        loc: ast.SourceLocation,
    ) !bool {
        // Extract the trait name from the bound type.
        // Bounds are typically represented as Generic types whose name is the trait.
        const trait_name: []const u8 = switch (bound) {
            .Generic => |g| g.name,
            .Struct => |s| s.name,
            .Enum => |e| e.name,
            else => {
                // If we can't determine the trait name, report the failure.
                try self.addError("Cannot resolve trait bound to a named trait", loc);
                return false;
            },
        };

        // If the concrete type is itself a Generic type parameter, verify that
        // its declared bounds actually include `trait_name` rather than blindly passing.
        if (typ == .Generic) {
            for (typ.Generic.bounds) |b| {
                const b_name: ?[]const u8 = switch (b) {
                    .Generic => |bg| bg.name,
                    .Struct => |bs| bs.name,
                    .Enum => |be| be.name,
                    else => null,
                };
                if (b_name) |bn| {
                    if (std.mem.eql(u8, bn, trait_name)) return true;
                }
            }
            return false;
        }

        // Delegate to the trait system which tracks explicit `impl Trait for Type` declarations
        // and built-in trait implementations for primitive types.
        if (self.trait_system.implementsTrait(typ, trait_name)) {
            return true;
        }

        // Check built-in trait implementations for primitive types that the trait
        // system may not have registered explicitly.
        const builtin_satisfied = switch (typ) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128 => blk: {
                const int_traits = [_][]const u8{ "Copy", "Clone", "Eq", "Ord", "Debug", "Display", "Hash", "Default", "Comparable", "Hashable", "Numeric", "Add", "Sub", "Mul", "Div" };
                for (int_traits) |t| {
                    if (std.mem.eql(u8, trait_name, t)) break :blk true;
                }
                break :blk false;
            },
            .Float, .F32, .F64 => blk: {
                const float_traits = [_][]const u8{ "Copy", "Clone", "Debug", "Display", "Default", "Numeric", "Add", "Sub", "Mul", "Div" };
                for (float_traits) |t| {
                    if (std.mem.eql(u8, trait_name, t)) break :blk true;
                }
                break :blk false;
            },
            .Bool => blk: {
                const bool_traits = [_][]const u8{ "Copy", "Clone", "Eq", "Ord", "Debug", "Display", "Default", "Hash" };
                for (bool_traits) |t| {
                    if (std.mem.eql(u8, trait_name, t)) break :blk true;
                }
                break :blk false;
            },
            .String => blk: {
                const str_traits = [_][]const u8{ "Clone", "Eq", "Ord", "Debug", "Display", "Hash", "Default", "Comparable" };
                for (str_traits) |t| {
                    if (std.mem.eql(u8, trait_name, t)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };

        return builtin_satisfied;
    }

    /// Monomorphize a generic function with concrete type arguments
    pub fn monomorphizeFunction(
        self: *GenericHandler,
        generic_fn: *ast.FunctionDecl,
        type_args: []const Type,
        loc: ast.SourceLocation,
    ) ![]const u8 {
        if (generic_fn.type_params.len != type_args.len) {
            try self.addError("Wrong number of type arguments for monomorphization", loc);
            return error.TypeArgumentCountMismatch;
        }
        if (!try self.checkBounds(generic_fn.type_params, type_args, loc)) {
            return error.TraitBoundNotSatisfied;
        }

        // Generate monomorphic name: func_T1_T2_...
        const mono_name = try self.generateMonomorphicName(generic_fn.name, type_args);

        // Check if already monomorphized (free temporary name on cache hit)
        if (self.monomorphizations.get(mono_name)) |existing| {
            self.allocator.free(mono_name);
            return existing.monomorphic_name;
        }
        errdefer self.allocator.free(mono_name);

        // Create monomorphized AST by cloning and substituting types
        const mono_fn = try self.createMonomorphizedFunction(generic_fn, type_args, mono_name);
        const duped_args = try self.allocator.dupe(Type, type_args);
        errdefer self.allocator.free(duped_args);

        const info = MonomorphizationInfo{
            .generic_name = generic_fn.name,
            .type_args = duped_args,
            .monomorphic_name = mono_name,
            .concrete_item = .{ .Function = mono_fn },
        };

        const key = try self.allocator.dupe(u8, mono_name);
        errdefer self.allocator.free(key);
        try self.monomorphizations.put(key, info);

        return mono_name;
    }

    /// Generate a unique name for a monomorphized instance
    fn generateMonomorphicName(
        self: *GenericHandler,
        base_name: []const u8,
        type_args: []const Type,
    ) ![]const u8 {
        var name_buf = std.ArrayList(u8).empty;
        defer name_buf.deinit(self.allocator);

        try name_buf.appendSlice(self.allocator, base_name);

        for (type_args) |typ| {
            try name_buf.append(self.allocator, '_');
            try self.appendTypeName(&name_buf, typ);
        }

        return try self.allocator.dupe(u8, name_buf.items);
    }

    fn appendTypeName(self: *GenericHandler, buf: *std.ArrayList(u8), typ: Type) !void {
        try self.appendTypeNameDepth(buf, typ, 0);
    }

    fn appendTypeNameDepth(self: *GenericHandler, buf: *std.ArrayList(u8), typ: Type, depth: usize) !void {
        const a = self.allocator;
        if (depth >= 32) {
            try buf.appendSlice(a, "rec");
            return;
        }
        switch (typ) {
            .Int => try buf.appendSlice(a, "int"),
            .I8 => try buf.appendSlice(a, "i8"),
            .I16 => try buf.appendSlice(a, "i16"),
            .I32 => try buf.appendSlice(a, "i32"),
            .I64 => try buf.appendSlice(a, "i64"),
            .I128 => try buf.appendSlice(a, "i128"),
            .U8 => try buf.appendSlice(a, "u8"),
            .U16 => try buf.appendSlice(a, "u16"),
            .U32 => try buf.appendSlice(a, "u32"),
            .U64 => try buf.appendSlice(a, "u64"),
            .U128 => try buf.appendSlice(a, "u128"),
            .Float => try buf.appendSlice(a, "float"),
            .F32 => try buf.appendSlice(a, "f32"),
            .F64 => try buf.appendSlice(a, "f64"),
            .Bool => try buf.appendSlice(a, "bool"),
            .String => try buf.appendSlice(a, "string"),
            .Void => try buf.appendSlice(a, "void"),
            .Never => try buf.appendSlice(a, "never"),
            .Unknown => try buf.appendSlice(a, "unknown"),
            .TypeVar => |tv| {
                const s = try std.fmt.allocPrint(a, "tv_{d}", .{tv.id});
                defer a.free(s);
                try buf.appendSlice(a, s);
            },
            .Struct => |s| {
                const p = try std.fmt.allocPrint(a, "struct_{d}_{s}", .{ s.name.len, s.name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Enum => |e| {
                const p = try std.fmt.allocPrint(a, "enum_{d}_{s}", .{ e.name.len, e.name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Generic => |g| {
                const p = try std.fmt.allocPrint(a, "gen_{d}_{s}", .{ g.name.len, g.name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Array => |arr| {
                try buf.appendSlice(a, "arr_");
                try self.appendTypeNameDepth(buf, arr.element_type.*, depth + 1);
            },
            .Map => |m| {
                try buf.appendSlice(a, "map_");
                try self.appendTypeNameDepth(buf, m.key_type.*, depth + 1);
                try buf.appendSlice(a, "_to_");
                try self.appendTypeNameDepth(buf, m.value_type.*, depth + 1);
            },
            .Function => |f| {
                const p = try std.fmt.allocPrint(a, "fn_{d}_", .{f.params.len});
                defer a.free(p);
                try buf.appendSlice(a, p);
                for (f.params) |param| {
                    try self.appendTypeNameDepth(buf, param, depth + 1);
                    try buf.append(a, '_');
                }
                try buf.appendSlice(a, "ret_");
                try self.appendTypeNameDepth(buf, f.return_type.*, depth + 1);
            },
            .Tuple => |t| {
                const p = try std.fmt.allocPrint(a, "tup_{d}", .{t.element_types.len});
                defer a.free(p);
                try buf.appendSlice(a, p);
                for (t.element_types) |el| {
                    try buf.append(a, '_');
                    try self.appendTypeNameDepth(buf, el, depth + 1);
                }
            },
            .Result => |r| {
                try buf.appendSlice(a, "res_");
                try self.appendTypeNameDepth(buf, r.ok_type.*, depth + 1);
                try buf.appendSlice(a, "_err_");
                try self.appendTypeNameDepth(buf, r.err_type.*, depth + 1);
            },
            .Future => |f| {
                try buf.appendSlice(a, "fut_");
                try self.appendTypeNameDepth(buf, f.*, depth + 1);
            },
            .Union => |u| {
                const p = try std.fmt.allocPrint(a, "union_{d}_{s}", .{ u.name.len, u.name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Optional => |o| {
                try buf.appendSlice(a, "opt_");
                try self.appendTypeNameDepth(buf, o.*, depth + 1);
            },
            .Reference => |r| {
                try buf.appendSlice(a, "ref_");
                try self.appendTypeNameDepth(buf, r.*, depth + 1);
            },
            .MutableReference => |r| {
                try buf.appendSlice(a, "mutref_");
                try self.appendTypeNameDepth(buf, r.*, depth + 1);
            },
            .Keyof => |k| {
                try buf.appendSlice(a, "keyof_");
                try self.appendTypeNameDepth(buf, k.*, depth + 1);
            },
            .Branded => |b| {
                const p = try std.fmt.allocPrint(a, "brand_{d}_{s}_", .{ b.brand.len, b.brand });
                defer a.free(p);
                try buf.appendSlice(a, p);
                try self.appendTypeNameDepth(buf, b.base_type.*, depth + 1);
            },
            .Intersection => |ix| {
                const p = try std.fmt.allocPrint(a, "isect_{d}", .{ix.types.len});
                defer a.free(p);
                try buf.appendSlice(a, p);
                for (ix.types) |t| {
                    try buf.append(a, '_');
                    try self.appendTypeNameDepth(buf, t.*, depth + 1);
                }
            },
            .Conditional => |c| {
                try buf.appendSlice(a, "cond_");
                try self.appendTypeNameDepth(buf, c.check_type.*, depth + 1);
                try buf.appendSlice(a, "_ext_");
                try self.appendTypeNameDepth(buf, c.extends_type.*, depth + 1);
                try buf.appendSlice(a, "_t_");
                try self.appendTypeNameDepth(buf, c.true_type.*, depth + 1);
                try buf.appendSlice(a, "_f_");
                try self.appendTypeNameDepth(buf, c.false_type.*, depth + 1);
            },
            .Mapped => |m| {
                const p = try std.fmt.allocPrint(a, "mapt_{d}_{s}_", .{ m.key_var.len, m.key_var });
                defer a.free(p);
                try buf.appendSlice(a, p);
                try self.appendTypeNameDepth(buf, m.source_type.*, depth + 1);
                try buf.append(a, '_');
                try self.appendTypeNameDepth(buf, m.value_type.*, depth + 1);
            },
            .IndexAccess => |ia| {
                try buf.appendSlice(a, "idx_");
                try self.appendTypeNameDepth(buf, ia.object_type.*, depth + 1);
                try buf.append(a, '_');
                try self.appendTypeNameDepth(buf, ia.index_type.*, depth + 1);
            },
            .Typeof => |to| {
                const p = try std.fmt.allocPrint(a, "typeof_{d}_{s}", .{ to.expression_name.len, to.expression_name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Infer => |inf| {
                const p = try std.fmt.allocPrint(a, "infer_{d}_{s}", .{ inf.name.len, inf.name });
                defer a.free(p);
                try buf.appendSlice(a, p);
            },
            .Literal => |lit| switch (lit) {
                .string => |s| {
                    const p = try std.fmt.allocPrint(a, "lits_{d}_", .{s.len});
                    defer a.free(p);
                    try buf.appendSlice(a, p);
                    for (s) |ch| {
                        const hx = try std.fmt.allocPrint(a, "{x:0>2}", .{ch});
                        defer a.free(hx);
                        try buf.appendSlice(a, hx);
                    }
                },
                .integer => |n| {
                    const p = try std.fmt.allocPrint(a, "liti_{d}", .{n});
                    defer a.free(p);
                    try buf.appendSlice(a, p);
                },
                .float => |fl| {
                    const bits: u64 = @bitCast(fl);
                    const p = try std.fmt.allocPrint(a, "litf_{x}", .{bits});
                    defer a.free(p);
                    try buf.appendSlice(a, p);
                },
                .boolean => |b| try buf.appendSlice(a, if (b) "litb_true" else "litb_false"),
                .null_type => try buf.appendSlice(a, "lit_null"),
                .undefined_type => try buf.appendSlice(a, "lit_undef"),
            },
            .TemplateLiteral => |tl| {
                const p = try std.fmt.allocPrint(a, "tmpl_{d}", .{tl.parts.len});
                defer a.free(p);
                try buf.appendSlice(a, p);
                for (tl.parts) |part| {
                    try buf.append(a, '_');
                    switch (part) {
                        .literal => |s| {
                            const lp = try std.fmt.allocPrint(a, "l{d}", .{s.len});
                            defer a.free(lp);
                            try buf.appendSlice(a, lp);
                            for (s) |ch| {
                                const hx = try std.fmt.allocPrint(a, "{x:0>2}", .{ch});
                                defer a.free(hx);
                                try buf.appendSlice(a, hx);
                            }
                        },
                        .type_placeholder => |pt| try self.appendTypeNameDepth(buf, pt.*, depth + 1),
                    }
                }
            },
        }
    }

    /// Create a monomorphized copy of a generic function with concrete types.
    /// All cloned AST nodes are allocated from `self.arena` and freed on `deinit()`.
    fn createMonomorphizedFunction(
        self: *GenericHandler,
        generic_fn: *ast.FunctionDecl,
        type_args: []const Type,
        mono_name: []const u8,
    ) !*ast.FunctionDecl {
        const arena_alloc = self.arena.allocator();
        const mono_fn = try arena_alloc.create(ast.FunctionDecl);

        mono_fn.* = .{
            .name = try arena_alloc.dupe(u8, mono_name),
            .type_params = &.{}, // No type params in monomorphized version
            .params = try self.cloneParameters(generic_fn.params, generic_fn.type_params, type_args),
            .return_type = if (generic_fn.return_type) |ret_type|
                try self.substituteType(ret_type, generic_fn.type_params, type_args)
            else
                null,
            .body = try self.cloneBlock(&generic_fn.body, generic_fn.type_params, type_args),
            .is_public = generic_fn.is_public,
            .is_async = generic_fn.is_async,
            .attributes = generic_fn.attributes,
            .node = generic_fn.node,
        };

        return mono_fn;
    }

    /// Clone function parameters with type substitution
    fn cloneParameters(
        self: *GenericHandler,
        params: []const ast.FunctionParam,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) ![]ast.FunctionParam {
        const arena_alloc = self.arena.allocator();
        var new_params = try arena_alloc.alloc(ast.FunctionParam, params.len);

        for (params, 0..) |param, i| {
            new_params[i] = .{
                .name = try arena_alloc.dupe(u8, param.name),
                .type_annotation = if (param.type_annotation) |type_ann|
                    try self.substituteType(type_ann, type_params, type_args)
                else
                    null,
                .default_value = if (param.default_value) |default|
                    try self.cloneExpr(default, type_params, type_args)
                else
                    null,
                .is_mut = param.is_mut,
            };
        }

        return new_params;
    }

    /// Clone a block statement with type substitution
    fn cloneBlock(
        self: *GenericHandler,
        block: *const ast.BlockStmt,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) !ast.BlockStmt {
        const arena_alloc = self.arena.allocator();
        var new_stmts = try arena_alloc.alloc(ast.Stmt, block.statements.len);

        for (block.statements, 0..) |stmt, i| {
            new_stmts[i] = try self.cloneStmt(&stmt, type_params, type_args);
        }

        return ast.BlockStmt{
            .statements = new_stmts,
        };
    }

    /// Clone a statement with type substitution
    fn cloneStmt(
        self: *GenericHandler,
        stmt: *const ast.Stmt,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) !ast.Stmt {
        const arena_alloc = self.arena.allocator();
        return switch (stmt.*) {
            .LetDecl => |let_decl| ast.Stmt{
                .LetDecl = .{
                    .name = try arena_alloc.dupe(u8, let_decl.name),
                    .type_annotation = if (let_decl.type_annotation) |type_ann|
                        try self.substituteType(type_ann, type_params, type_args)
                    else
                        null,
                    .initializer = if (let_decl.initializer) |init_expr|
                        try self.cloneExpr(init_expr, type_params, type_args)
                    else
                        null,
                    .is_mut = let_decl.is_mut,
                    .node = let_decl.node,
                },
            },
            .ReturnStmt => |ret_stmt| ast.Stmt{
                .ReturnStmt = .{
                    .expression = if (ret_stmt.expression) |expr|
                        try self.cloneExpr(expr, type_params, type_args)
                    else
                        null,
                    .node = ret_stmt.node,
                },
            },
            .ExprStmt => |expr| ast.Stmt{
                .ExprStmt = try self.cloneExpr(expr, type_params, type_args),
            },
            .IfStmt => |if_stmt| ast.Stmt{
                .IfStmt = .{
                    .condition = try self.cloneExpr(if_stmt.condition, type_params, type_args),
                    .then_block = try self.cloneBlock(&if_stmt.then_block, type_params, type_args),
                    .else_block = if (if_stmt.else_block) |else_block|
                        try self.cloneBlock(&else_block, type_params, type_args)
                    else
                        null,
                    .node = if_stmt.node,
                },
            },
            // For other statement types, return a simple copy for now
            else => stmt.*,
        };
    }

    /// Clone an expression with type substitution
    fn cloneExpr(
        self: *GenericHandler,
        expr: *ast.Expr,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) !*ast.Expr {
        const arena_alloc = self.arena.allocator();
        const new_expr = try arena_alloc.create(ast.Expr);

        new_expr.* = switch (expr.*) {
            .Identifier => |id| ast.Expr{
                .Identifier = .{
                    .name = try arena_alloc.dupe(u8, id.name),
                    .node = id.node,
                },
            },
            .IntegerLiteral => |lit| ast.Expr{
                .IntegerLiteral = .{
                    .value = lit.value,
                    .node = lit.node,
                },
            },
            .BinaryExpr => |bin| ast.Expr{
                .BinaryExpr = .{
                    .operator = bin.operator,
                    .left = try self.cloneExpr(bin.left, type_params, type_args),
                    .right = try self.cloneExpr(bin.right, type_params, type_args),
                    .node = bin.node,
                },
            },
            .CallExpr => |call| blk: {
                var new_args = try arena_alloc.alloc(*ast.Expr, call.arguments.len);
                for (call.arguments, 0..) |arg, i| {
                    new_args[i] = try self.cloneExpr(arg, type_params, type_args);
                }

                break :blk ast.Expr{
                    .CallExpr = .{
                        .callee = try self.cloneExpr(call.callee, type_params, type_args),
                        .arguments = new_args,
                        .type_args = if (call.type_args) |t_args| blk2: {
                            var new_type_args = try arena_alloc.alloc(Type, t_args.len);
                            for (t_args, 0..) |t_arg, j| {
                                new_type_args[j] = try self.substituteType(t_arg, type_params, type_args);
                            }
                            break :blk2 new_type_args;
                        } else null,
                        .node = call.node,
                    },
                };
            },
            // For other expression types, return a simple copy for now
            else => expr.*,
        };

        return new_expr;
    }

    /// Substitute type parameters with concrete types recursively across composite types
    pub fn substituteType(
        self: *GenericHandler,
        typ: Type,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) !Type {
        return self.substituteTypeDepth(typ, type_params, type_args, 0);
    }

    fn substituteTypeDepth(
        self: *GenericHandler,
        typ: Type,
        type_params: []const TypeParameter,
        type_args: []const Type,
        depth: usize,
    ) !Type {
        if (depth >= 32) return typ;
        const arena_alloc = self.arena.allocator();
        return switch (typ) {
            .Generic => |g| blk: {
                // Find matching type parameter
                const n = @min(type_params.len, type_args.len);
                for (type_params[0..n], type_args[0..n]) |param, arg| {
                    if (std.mem.eql(u8, param.name, g.name)) {
                        break :blk arg;
                    }
                }
                // Not found, return as-is
                break :blk typ;
            },

            .Array => |arr| blk: {
                const elem_type = try self.substituteTypeDepth(arr.element_type.*, type_params, type_args, depth + 1);
                const elem_ptr = try arena_alloc.create(Type);
                elem_ptr.* = elem_type;
                break :blk Type{
                    .Array = .{ .element_type = elem_ptr },
                };
            },

            .Optional => |opt| blk: {
                const inner_type = try self.substituteTypeDepth(opt.*, type_params, type_args, depth + 1);
                const inner_ptr = try arena_alloc.create(Type);
                inner_ptr.* = inner_type;
                break :blk Type{ .Optional = inner_ptr };
            },

            .Result => |res| blk: {
                const ok_type = try self.substituteTypeDepth(res.ok_type.*, type_params, type_args, depth + 1);
                const err_type = try self.substituteTypeDepth(res.err_type.*, type_params, type_args, depth + 1);

                const ok_ptr = try arena_alloc.create(Type);
                ok_ptr.* = ok_type;
                const err_ptr = try arena_alloc.create(Type);
                err_ptr.* = err_type;

                break :blk Type{
                    .Result = .{ .ok_type = ok_ptr, .err_type = err_ptr },
                };
            },

            .Reference => |r| blk: {
                const inner = try self.substituteTypeDepth(r.*, type_params, type_args, depth + 1);
                const inner_ptr = try arena_alloc.create(Type);
                inner_ptr.* = inner;
                break :blk Type{ .Reference = inner_ptr };
            },

            .MutableReference => |r| blk: {
                const inner = try self.substituteTypeDepth(r.*, type_params, type_args, depth + 1);
                const inner_ptr = try arena_alloc.create(Type);
                inner_ptr.* = inner;
                break :blk Type{ .MutableReference = inner_ptr };
            },

            .Function => |f| blk: {
                const new_params = try arena_alloc.alloc(Type, f.params.len);
                for (f.params, 0..) |p, i| {
                    new_params[i] = try self.substituteTypeDepth(p, type_params, type_args, depth + 1);
                }
                const ret_ptr = try arena_alloc.create(Type);
                ret_ptr.* = try self.substituteTypeDepth(f.return_type.*, type_params, type_args, depth + 1);
                break :blk Type{
                    .Function = .{
                        .params = new_params,
                        .return_type = ret_ptr,
                        .required_params = f.required_params,
                        .requires_unsafe = f.requires_unsafe,
                        .is_async = f.is_async,
                    },
                };
            },

            .Tuple => |tup| blk: {
                const new_elems = try arena_alloc.alloc(Type, tup.element_types.len);
                for (tup.element_types, 0..) |el, i| {
                    new_elems[i] = try self.substituteTypeDepth(el, type_params, type_args, depth + 1);
                }
                break :blk Type{
                    .Tuple = .{ .element_types = new_elems },
                };
            },

            .Map => |m| blk: {
                const key_ptr = try arena_alloc.create(Type);
                key_ptr.* = try self.substituteTypeDepth(m.key_type.*, type_params, type_args, depth + 1);
                const val_ptr = try arena_alloc.create(Type);
                val_ptr.* = try self.substituteTypeDepth(m.value_type.*, type_params, type_args, depth + 1);
                break :blk Type{
                    .Map = .{ .key_type = key_ptr, .value_type = val_ptr },
                };
            },

            .Future => |fut| blk: {
                const inner_ptr = try arena_alloc.create(Type);
                inner_ptr.* = try self.substituteTypeDepth(fut.*, type_params, type_args, depth + 1);
                break :blk Type{ .Future = inner_ptr };
            },

            .Branded => |b| blk: {
                const base_ptr = try arena_alloc.create(Type);
                base_ptr.* = try self.substituteTypeDepth(b.base_type.*, type_params, type_args, depth + 1);
                break :blk Type{
                    .Branded = .{
                        .base_type = base_ptr,
                        .brand = b.brand,
                    },
                };
            },

            .Keyof => |k| blk: {
                const inner_ptr = try arena_alloc.create(Type);
                inner_ptr.* = try self.substituteTypeDepth(k.*, type_params, type_args, depth + 1);
                break :blk Type{ .Keyof = inner_ptr };
            },

            .Intersection => |ix| blk: {
                const new_types = try arena_alloc.alloc(*const Type, ix.types.len);
                for (ix.types, 0..) |t, i| {
                    const tp = try arena_alloc.create(Type);
                    tp.* = try self.substituteTypeDepth(t.*, type_params, type_args, depth + 1);
                    new_types[i] = tp;
                }
                break :blk Type{ .Intersection = .{ .types = new_types } };
            },

            .Conditional => |c| blk: {
                const cp = try arena_alloc.create(Type);
                cp.* = try self.substituteTypeDepth(c.check_type.*, type_params, type_args, depth + 1);
                const ep = try arena_alloc.create(Type);
                ep.* = try self.substituteTypeDepth(c.extends_type.*, type_params, type_args, depth + 1);
                const tp = try arena_alloc.create(Type);
                tp.* = try self.substituteTypeDepth(c.true_type.*, type_params, type_args, depth + 1);
                const fp = try arena_alloc.create(Type);
                fp.* = try self.substituteTypeDepth(c.false_type.*, type_params, type_args, depth + 1);
                break :blk Type{ .Conditional = .{
                    .check_type = cp,
                    .extends_type = ep,
                    .true_type = tp,
                    .false_type = fp,
                } };
            },

            .Mapped => |m| blk: {
                const sp = try arena_alloc.create(Type);
                sp.* = try self.substituteTypeDepth(m.source_type.*, type_params, type_args, depth + 1);
                const vp = try arena_alloc.create(Type);
                vp.* = try self.substituteTypeDepth(m.value_type.*, type_params, type_args, depth + 1);
                break :blk Type{ .Mapped = .{
                    .source_type = sp,
                    .key_var = m.key_var,
                    .value_type = vp,
                    .modifiers = m.modifiers,
                } };
            },

            .IndexAccess => |ia| blk: {
                const op = try arena_alloc.create(Type);
                op.* = try self.substituteTypeDepth(ia.object_type.*, type_params, type_args, depth + 1);
                const ip = try arena_alloc.create(Type);
                ip.* = try self.substituteTypeDepth(ia.index_type.*, type_params, type_args, depth + 1);
                break :blk Type{ .IndexAccess = .{
                    .object_type = op,
                    .index_type = ip,
                } };
            },

            .Struct => |s| blk: {
                const new_fields = try arena_alloc.alloc(Type.StructType.Field, s.fields.len);
                for (s.fields, 0..) |field, i| {
                    new_fields[i] = .{
                        .name = field.name,
                        .type = try self.substituteTypeDepth(field.type, type_params, type_args, depth + 1),
                        .readonly = field.readonly,
                    };
                }
                const new_methods = try arena_alloc.alloc(Type.StructType.Field, s.methods.len);
                for (s.methods, 0..) |m, i| {
                    new_methods[i] = .{
                        .name = m.name,
                        .type = try self.substituteTypeDepth(m.type, type_params, type_args, depth + 1),
                        .readonly = m.readonly,
                    };
                }
                break :blk Type{
                    .Struct = .{
                        .name = s.name,
                        .fields = new_fields,
                        .methods = new_methods,
                    },
                };
            },

            .Enum => |e| blk: {
                const new_variants = try arena_alloc.alloc(Type.EnumType.Variant, e.variants.len);
                for (e.variants, 0..) |v, i| {
                    new_variants[i] = .{
                        .name = v.name,
                        .data_type = if (v.data_type) |dt|
                            try self.substituteTypeDepth(dt, type_params, type_args, depth + 1)
                        else
                            null,
                    };
                }
                const new_methods = try arena_alloc.alloc(Type.StructType.Field, e.methods.len);
                for (e.methods, 0..) |m, i| {
                    new_methods[i] = .{
                        .name = m.name,
                        .type = try self.substituteTypeDepth(m.type, type_params, type_args, depth + 1),
                        .readonly = m.readonly,
                    };
                }
                break :blk Type{
                    .Enum = .{
                        .name = e.name,
                        .variants = new_variants,
                        .methods = new_methods,
                    },
                };
            },

            .Union => |u| blk: {
                const new_variants = try arena_alloc.alloc(Type.UnionType.Variant, u.variants.len);
                for (u.variants, 0..) |v, i| {
                    new_variants[i] = .{
                        .name = v.name,
                        .data_type = if (v.data_type) |dt|
                            try self.substituteTypeDepth(dt, type_params, type_args, depth + 1)
                        else
                            null,
                    };
                }
                break :blk Type{
                    .Union = .{
                        .name = u.name,
                        .variants = new_variants,
                    },
                };
            },

            else => typ,
        };
    }

    fn addError(self: *GenericHandler, message: []const u8, loc: ast.SourceLocation) !void {
        const msg = try self.allocator.dupe(u8, message);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
    }

    pub fn hasErrors(self: *GenericHandler) bool {
        return self.errors.items.len > 0;
    }
};

/// Type parameter with bounds
pub const TypeParameter = struct {
    name: []const u8,
    bounds: []const Type,
};

/// Utilities for working with generic types
pub const GenericUtils = struct {
    /// Check if a type contains any generic type parameters
    pub fn isGeneric(typ: Type) bool {
        return switch (typ) {
            .Generic => true,
            .Array => |arr| isGeneric(arr.element_type.*),
            .Optional => |opt| isGeneric(opt.*),
            .Result => |res| isGeneric(res.ok_type.*) or isGeneric(res.err_type.*),
            .Tuple => |tup| blk: {
                for (tup.element_types) |elem| {
                    if (isGeneric(elem)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    /// Extract all type variables from a type
    pub fn extractTypeVars(allocator: std.mem.Allocator, typ: Type) ![][]const u8 {
        var vars = std.ArrayList([]const u8).init(allocator);
        try collectTypeVars(typ, &vars);
        return try vars.toOwnedSlice();
    }

    fn collectTypeVars(typ: Type, vars: *std.ArrayList([]const u8)) !void {
        switch (typ) {
            .Generic => |g| {
                // Check if already added
                for (vars.items) |existing| {
                    if (std.mem.eql(u8, existing, g.name)) return;
                }
                try vars.append(g.name);
            },
            .Array => |arr| try collectTypeVars(arr.element_type.*, vars),
            .Optional => |opt| try collectTypeVars(opt.*, vars),
            .Result => |res| {
                try collectTypeVars(res.ok_type.*, vars);
                try collectTypeVars(res.err_type.*, vars);
            },
            .Tuple => |tup| {
                for (tup.element_types) |elem| {
                    try collectTypeVars(elem, vars);
                }
            },
            else => {},
        }
    }
};
