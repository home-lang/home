const std = @import("std");
const ast = @import("ast");
const Type = @import("type_system.zig").Type;
const TraitSystem = @import("traits").TraitSystem;

/// Generic type system with monomorphization
pub const GenericHandler = struct {
    allocator: std.mem.Allocator,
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

        // If the concrete type is itself generic (unresolved), defer the check.
        if (typ == .Generic) return true;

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

        _ = loc;
        return mono_name;
    }

    /// Generate a unique name for a monomorphized instance
    fn generateMonomorphicName(
        self: *GenericHandler,
        base_name: []const u8,
        type_args: []const Type,
    ) ![]const u8 {
        var name_buf = std.ArrayList(u8).init(self.allocator);
        defer name_buf.deinit();

        try name_buf.appendSlice(base_name);

        for (type_args) |typ| {
            try name_buf.append('_');
            try self.appendTypeName(&name_buf, typ);
        }

        return try self.allocator.dupe(u8, name_buf.items);
    }

    fn appendTypeName(self: *GenericHandler, buf: *std.ArrayList(u8), typ: Type) !void {
        switch (typ) {
            .Int => try buf.appendSlice("int"),
            .I8 => try buf.appendSlice("i8"),
            .I16 => try buf.appendSlice("i16"),
            .I32 => try buf.appendSlice("i32"),
            .I64 => try buf.appendSlice("i64"),
            .I128 => try buf.appendSlice("i128"),
            .U8 => try buf.appendSlice("u8"),
            .U16 => try buf.appendSlice("u16"),
            .U32 => try buf.appendSlice("u32"),
            .U64 => try buf.appendSlice("u64"),
            .U128 => try buf.appendSlice("u128"),
            .Float => try buf.appendSlice("float"),
            .F32 => try buf.appendSlice("f32"),
            .F64 => try buf.appendSlice("f64"),
            .Bool => try buf.appendSlice("bool"),
            .String => try buf.appendSlice("string"),
            .Void => try buf.appendSlice("void"),
            .Never => try buf.appendSlice("never"),
            .Unknown => try buf.appendSlice("unknown"),
            .TypeVar => |tv| try buf.writer().print("tv_{d}", .{tv.id}),
            .Struct => |s| {
                try buf.appendSlice("struct_");
                try buf.appendSlice(s.name);
            },
            .Enum => |e| {
                try buf.appendSlice("enum_");
                try buf.appendSlice(e.name);
            },
            .Generic => |g| {
                try buf.appendSlice("gen_");
                try buf.appendSlice(g.name);
            },
            .Array => |a| {
                try buf.appendSlice("arr_");
                try self.appendTypeName(buf, a.element_type.*);
            },
            .Map => |m| {
                try buf.appendSlice("map_");
                try self.appendTypeName(buf, m.key_type.*);
                try buf.appendSlice("_to_");
                try self.appendTypeName(buf, m.value_type.*);
            },
            .Function => |f| {
                try buf.writer().print("fn_{d}_", .{f.params.len});
                for (f.params) |p| {
                    try self.appendTypeName(buf, p);
                    try buf.append('_');
                }
                try buf.appendSlice("ret_");
                try self.appendTypeName(buf, f.return_type.*);
            },
            .Tuple => |t| {
                try buf.writer().print("tup_{d}", .{t.element_types.len});
                for (t.element_types) |el| {
                    try buf.append('_');
                    try self.appendTypeName(buf, el);
                }
            },
            .Result => |r| {
                try buf.appendSlice("res_");
                try self.appendTypeName(buf, r.ok_type.*);
                try buf.appendSlice("_err_");
                try self.appendTypeName(buf, r.err_type.*);
            },
            .Future => |f| {
                try buf.appendSlice("fut_");
                try self.appendTypeName(buf, f.*);
            },
            .Union => |u| {
                try buf.appendSlice("union_");
                try buf.appendSlice(u.name);
            },
            .Optional => |o| {
                try buf.appendSlice("opt_");
                try self.appendTypeName(buf, o.*);
            },
            .Reference => |r| {
                try buf.appendSlice("ref_");
                try self.appendTypeName(buf, r.*);
            },
            .MutableReference => |r| {
                try buf.appendSlice("mutref_");
                try self.appendTypeName(buf, r.*);
            },
            .Keyof => |k| {
                try buf.appendSlice("keyof_");
                try self.appendTypeName(buf, k.*);
            },
            .Branded => |b| {
                try buf.appendSlice("brand_");
                try buf.appendSlice(b.brand);
                try buf.append('_');
                try self.appendTypeName(buf, b.base_type.*);
            },
            else => {
                try buf.appendSlice("other_");
                try buf.appendSlice(@tagName(typ));
            },
        }
    }

    /// Create a monomorphized copy of a generic function with concrete types
    fn createMonomorphizedFunction(
        self: *GenericHandler,
        generic_fn: *ast.FunctionDecl,
        type_args: []const Type,
        mono_name: []const u8,
    ) !*ast.FunctionDecl {
        // Allocate new function declaration
        const mono_fn = try self.allocator.create(ast.FunctionDecl);

        // Copy basic properties
        mono_fn.* = .{
            .name = try self.allocator.dupe(u8, mono_name),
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
        var new_params = try self.allocator.alloc(ast.FunctionParam, params.len);

        for (params, 0..) |param, i| {
            new_params[i] = .{
                .name = try self.allocator.dupe(u8, param.name),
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
        var new_stmts = try self.allocator.alloc(ast.Stmt, block.statements.len);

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
        return switch (stmt.*) {
            .LetDecl => |let_decl| ast.Stmt{
                .LetDecl = .{
                    .name = try self.allocator.dupe(u8, let_decl.name),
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
        const new_expr = try self.allocator.create(ast.Expr);

        new_expr.* = switch (expr.*) {
            .Identifier => |id| ast.Expr{
                .Identifier = .{
                    .name = try self.allocator.dupe(u8, id.name),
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
                var new_args = try self.allocator.alloc(*ast.Expr, call.arguments.len);
                for (call.arguments, 0..) |arg, i| {
                    new_args[i] = try self.cloneExpr(arg, type_params, type_args);
                }

                break :blk ast.Expr{
                    .CallExpr = .{
                        .callee = try self.cloneExpr(call.callee, type_params, type_args),
                        .arguments = new_args,
                        .type_args = if (call.type_args) |t_args| blk2: {
                            var new_type_args = try self.allocator.alloc(Type, t_args.len);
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

    /// Substitute type parameters with concrete types
    pub fn substituteType(
        self: *GenericHandler,
        typ: Type,
        type_params: []const TypeParameter,
        type_args: []const Type,
    ) !Type {
        return switch (typ) {
            .Generic => |g| blk: {
                // Find matching type parameter
                for (type_params, type_args) |param, arg| {
                    if (std.mem.eql(u8, param.name, g.name)) {
                        break :blk arg;
                    }
                }
                // Not found, return as-is
                break :blk typ;
            },

            .Array => |arr| blk: {
                const elem_type = try self.substituteType(arr.element_type.*, type_params, type_args);
                const elem_ptr = try self.allocator.create(Type);
                elem_ptr.* = elem_type;
                break :blk Type{
                    .Array = .{ .element_type = elem_ptr },
                };
            },

            .Optional => |opt| blk: {
                const inner_type = try self.substituteType(opt.*, type_params, type_args);
                const inner_ptr = try self.allocator.create(Type);
                inner_ptr.* = inner_type;
                break :blk Type{ .Optional = inner_ptr };
            },

            .Result => |res| blk: {
                const ok_type = try self.substituteType(res.ok_type.*, type_params, type_args);
                const err_type = try self.substituteType(res.err_type.*, type_params, type_args);

                const ok_ptr = try self.allocator.create(Type);
                errdefer self.allocator.destroy(ok_ptr);
                ok_ptr.* = ok_type;
                const err_ptr = try self.allocator.create(Type);
                err_ptr.* = err_type;

                break :blk Type{
                    .Result = .{ .ok_type = ok_ptr, .err_type = err_ptr },
                };
            },

            .Reference => |r| blk: {
                const inner = try self.substituteType(r.*, type_params, type_args);
                const inner_ptr = try self.allocator.create(Type);
                inner_ptr.* = inner;
                break :blk Type{ .Reference = inner_ptr };
            },

            .MutableReference => |r| blk: {
                const inner = try self.substituteType(r.*, type_params, type_args);
                const inner_ptr = try self.allocator.create(Type);
                inner_ptr.* = inner;
                break :blk Type{ .MutableReference = inner_ptr };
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
