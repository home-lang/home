const std = @import("std");
const ast = @import("ast");

/// Errors that can occur during compile-time evaluation
pub const ComptimeError = error{
    UndefinedVariable,
    TypeMismatch,
    DivisionByZero,
    IntegerOverflow,
    RecursionLimitExceeded,
    NotAFunction,
    ArgumentCountMismatch,
    UnknownType,
    UnsupportedComptimeExpression,
    UnsupportedBinaryOp,
    ExpectedType,
    MissingFieldName,
    NoFields,
    FieldNotFound,
    OutOfMemory,
};

/// Compile-time value representation
pub const ComptimeValue = union(enum) {
    int: i64,
    float: f64,
    bool: bool,
    string: []const u8,
    type_info: TypeInfo,
    @"null": void,
    @"undefined": void,
    array: []ComptimeValue,
    @"struct": StructValue,
    function: FunctionValue,

    pub const StructValue = struct {
        fields: std.StringHashMap(ComptimeValue),
    };

    pub const FunctionValue = struct {
        params: []const []const u8,
        body: *ast.Expr,
        defining_scope: ?*ComptimeExecutor.Scope = null,
    };

    pub fn format(
        self: ComptimeValue,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;

        switch (self) {
            .int => |v| try writer.print("{d}", .{v}),
            .float => |v| try writer.print("{d}", .{v}),
            .bool => |v| try writer.print("{}", .{v}),
            .string => |v| try writer.print("\"{s}\"", .{v}),
            .type_info => |v| try writer.print("Type({s})", .{v.name}),
            .@"null" => try writer.writeAll("null"),
            .@"undefined" => try writer.writeAll("undefined"),
            .array => |arr| {
                try writer.writeAll("[");
                for (arr, 0..) |item, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try item.format("", options, writer);
                }
                try writer.writeAll("]");
            },
            .@"struct" => try writer.writeAll("struct{...}"),
            .function => try writer.writeAll("fn(...) { ... }"),
        }
    }
};

/// Type information for reflection
pub const TypeInfo = struct {
    name: []const u8,
    kind: TypeKind,
    size: usize,
    alignment: usize,
    fields: ?[]FieldInfo,

    pub const TypeKind = enum {
        Integer,
        Float,
        Bool,
        String,
        Array,
        Struct,
        Union,
        Enum,
        Function,
        Pointer,
        Optional,
    };

    pub const FieldInfo = struct {
        name: []const u8,
        type_name: []const u8,
        offset: usize,
    };
};

/// Compile-time execution environment
pub const ComptimeExecutor = struct {
    allocator: std.mem.Allocator,
    scope: Scope,
    type_registry: TypeRegistry,
    call_depth: usize = 0,
    eval_depth: usize = 0,

    const MAX_CALL_DEPTH: usize = 128;
    const MAX_EVAL_DEPTH: usize = 256;

    pub const Scope = struct {
        bindings: std.StringHashMap(ComptimeValue),
        parent: ?*Scope,

        pub fn init(allocator: std.mem.Allocator, parent: ?*Scope) Scope {
            return .{
                .bindings = std.StringHashMap(ComptimeValue).init(allocator),
                .parent = parent,
            };
        }

        pub fn deinit(self: *Scope) void {
            self.bindings.deinit();
        }

        pub fn deinitOwnedValues(self: *Scope, allocator: std.mem.Allocator) void {
            var it = self.bindings.valueIterator();
            while (it.next()) |val| {
                switch (val.*) {
                    .array => |arr| allocator.free(arr),
                    .@"struct" => |*sv| sv.fields.deinit(),
                    else => {},
                }
            }
            self.bindings.deinit();
        }

        pub fn get(self: *Scope, name: []const u8) ?ComptimeValue {
            if (self.bindings.get(name)) |value| {
                return value;
            }
            if (self.parent) |parent| {
                return parent.get(name);
            }
            return null;
        }

        pub fn set(self: *Scope, name: []const u8, value: ComptimeValue) !void {
            try self.bindings.put(name, value);
        }
    };

    pub const TypeRegistry = struct {
        types: std.StringHashMap(TypeInfo),

        pub fn init(allocator: std.mem.Allocator) TypeRegistry {
            return .{
                .types = std.StringHashMap(TypeInfo).init(allocator),
            };
        }

        pub fn deinit(self: *TypeRegistry) void {
            self.types.deinit();
        }

        pub fn registerType(self: *TypeRegistry, info: TypeInfo) !void {
            try self.types.put(info.name, info);
        }

        pub fn getType(self: *TypeRegistry, name: []const u8) ?TypeInfo {
            return self.types.get(name);
        }
    };

    pub fn init(allocator: std.mem.Allocator) !ComptimeExecutor {
        var executor = ComptimeExecutor{
            .allocator = allocator,
            .scope = Scope.init(allocator, null),
            .type_registry = TypeRegistry.init(allocator),
        };

        // Register built-in types
        try executor.registerBuiltinTypes();

        return executor;
    }

    pub fn deinit(self: *ComptimeExecutor) void {
        self.scope.deinitOwnedValues(self.allocator);
        self.type_registry.deinit();
    }

    fn registerBuiltinTypes(self: *ComptimeExecutor) !void {
        // Register primitive and sized machine types so `@sizeOf`/`@alignOf` work on all Home scalar types.
        const builtin_ints = [_]struct { name: []const u8, size: usize, align_val: usize }{
            .{ .name = "int", .size = @sizeOf(i64), .align_val = @alignOf(i64) },
            .{ .name = "i8", .size = @sizeOf(i8), .align_val = @alignOf(i8) },
            .{ .name = "i16", .size = @sizeOf(i16), .align_val = @alignOf(i16) },
            .{ .name = "i32", .size = @sizeOf(i32), .align_val = @alignOf(i32) },
            .{ .name = "i64", .size = @sizeOf(i64), .align_val = @alignOf(i64) },
            .{ .name = "i128", .size = @sizeOf(i128), .align_val = @alignOf(i128) },
            .{ .name = "isize", .size = @sizeOf(isize), .align_val = @alignOf(isize) },
            .{ .name = "u8", .size = @sizeOf(u8), .align_val = @alignOf(u8) },
            .{ .name = "u16", .size = @sizeOf(u16), .align_val = @alignOf(u16) },
            .{ .name = "u32", .size = @sizeOf(u32), .align_val = @alignOf(u32) },
            .{ .name = "u64", .size = @sizeOf(u64), .align_val = @alignOf(u64) },
            .{ .name = "u128", .size = @sizeOf(u128), .align_val = @alignOf(u128) },
            .{ .name = "usize", .size = @sizeOf(usize), .align_val = @alignOf(usize) },
        };
        for (builtin_ints) |bi| {
            try self.type_registry.registerType(.{
                .name = bi.name,
                .kind = .Integer,
                .size = bi.size,
                .alignment = bi.align_val,
                .fields = null,
            });
        }

        const builtin_floats = [_]struct { name: []const u8, size: usize, align_val: usize }{
            .{ .name = "float", .size = @sizeOf(f64), .align_val = @alignOf(f64) },
            .{ .name = "f32", .size = @sizeOf(f32), .align_val = @alignOf(f32) },
            .{ .name = "f64", .size = @sizeOf(f64), .align_val = @alignOf(f64) },
        };
        for (builtin_floats) |bf| {
            try self.type_registry.registerType(.{
                .name = bf.name,
                .kind = .Float,
                .size = bf.size,
                .alignment = bf.align_val,
                .fields = null,
            });
        }

        try self.type_registry.registerType(.{
            .name = "bool",
            .kind = .Bool,
            .size = @sizeOf(bool),
            .alignment = @alignOf(bool),
            .fields = null,
        });

        try self.type_registry.registerType(.{
            .name = "string",
            .kind = .String,
            .size = @sizeOf([]const u8),
            .alignment = @alignOf([]const u8),
            .fields = null,
        });
    }

    /// Execute an expression at compile time
    pub fn eval(self: *ComptimeExecutor, expr: *ast.Expr) ComptimeError!ComptimeValue {
        if (self.eval_depth >= MAX_EVAL_DEPTH) {
            return error.RecursionLimitExceeded;
        }
        self.eval_depth += 1;
        defer self.eval_depth -= 1;

        return switch (expr.*) {
            .IntegerLiteral => |lit| ComptimeValue{
                .int = std.math.cast(i64, lit.value) orelse return error.IntegerOverflow,
            },
            .FloatLiteral => |lit| ComptimeValue{ .float = lit.value },
            .BooleanLiteral => |lit| ComptimeValue{ .bool = lit.value },
            .StringLiteral => |lit| ComptimeValue{ .string = lit.value },

            .Identifier => |ident| blk: {
                if (self.scope.get(ident.name)) |value| {
                    break :blk value;
                }
                return error.UndefinedVariable;
            },

            .BinaryExpr => |bin| try self.evalBinaryExpr(bin),
            .UnaryExpr => |un| try self.evalUnaryExpr(un),
            .CallExpr => |call| try self.evalCallExpr(call),
            .ComptimeExpr => |comptime_expr| try self.eval(comptime_expr.expression),
            .ReflectExpr => |reflect| try self.evalReflectExpr(reflect),

            // Conditional: only one branch is evaluated, mirroring runtime semantics.
            .IfExpr => |if_expr| blk: {
                const cond = try self.eval(if_expr.condition);
                if (cond != .bool) return error.TypeMismatch;
                const target = if (cond.bool) if_expr.then_branch else if_expr.else_branch;
                break :blk try self.eval(target);
            },

            // Block expression: execute statements left-to-right in a fresh scope
            // and return the value of the trailing expression statement.
            .BlockExpr => |block| try self.evalBlock(block),

            else => error.UnsupportedComptimeExpression,
        };
    }

    /// Evaluate a `{ ...; expr }` block. Each statement runs in a child scope so
    /// `let` bindings don't leak to the caller. Returns the value of the final
    /// `ExprStmt`, or `void`-equivalent (here: `int = 0`) when the block is empty
    /// or only contains side-effecting statements.
    fn evalBlock(self: *ComptimeExecutor, block: *ast.BlockExpr) ComptimeError!ComptimeValue {
        // Save the outer scope into a fixed local slot BEFORE installing the child
        // scope so `self.scope.parent` points to `saved_parent` (never `&self.scope`,
        // which would create a self-cycle and double-free `bindings`).
        var saved_parent = self.scope;
        self.scope = Scope.init(self.allocator, &saved_parent);
        defer {
            self.scope.deinit();
            self.scope = saved_parent;
        }

        var result: ComptimeValue = .{ .int = 0 };
        for (block.statements) |stmt| {
            switch (stmt) {
                .ExprStmt => |e| result = try self.eval(e),
                .LetDecl => |let_decl| {
                    if (let_decl.value) |init_expr| {
                        const v = try self.eval(init_expr);
                        try self.scope.set(let_decl.name, v);
                    }
                },
                .ReturnStmt => |ret| {
                    if (ret.value) |v| return try self.eval(v);
                    return .{ .int = 0 };
                },
                else => return error.UnsupportedComptimeExpression,
            }
        }
        return result;
    }

    fn evalBinaryExpr(self: *ComptimeExecutor, expr: *ast.BinaryExpr) ComptimeError!ComptimeValue {
        // Short-circuit logical operators before evaluating `expr.right`.
        if (expr.op == .And) {
            const left = try self.eval(expr.left);
            if (left != .bool) return error.TypeMismatch;
            if (!left.bool) return ComptimeValue{ .bool = false };
            const right = try self.eval(expr.right);
            if (right != .bool) return error.TypeMismatch;
            return ComptimeValue{ .bool = right.bool };
        }
        if (expr.op == .Or) {
            const left = try self.eval(expr.left);
            if (left != .bool) return error.TypeMismatch;
            if (left.bool) return ComptimeValue{ .bool = true };
            const right = try self.eval(expr.right);
            if (right != .bool) return error.TypeMismatch;
            return ComptimeValue{ .bool = right.bool };
        }

        const left = try self.eval(expr.left);
        const right = try self.eval(expr.right);

        return switch (expr.op) {
            .Add => blk: {
                if (left == .int and right == .int) {
                    const sum = std.math.add(i64, left.int, right.int) catch return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = sum };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .float = left.float + right.float };
                }
                return error.TypeMismatch;
            },
            .Sub => blk: {
                if (left == .int and right == .int) {
                    const diff = std.math.sub(i64, left.int, right.int) catch return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = diff };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .float = left.float - right.float };
                }
                return error.TypeMismatch;
            },
            .Mul => blk: {
                if (left == .int and right == .int) {
                    const prod = std.math.mul(i64, left.int, right.int) catch return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = prod };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .float = left.float * right.float };
                }
                return error.TypeMismatch;
            },
            .Div => blk: {
                if (left == .int and right == .int) {
                    if (right.int == 0) return error.DivisionByZero;
                    if (left.int == std.math.minInt(i64) and right.int == -1) return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = @divTrunc(left.int, right.int) };
                }
                if (left == .float and right == .float) {
                    if (right.float == 0.0) return error.DivisionByZero;
                    break :blk ComptimeValue{ .float = left.float / right.float };
                }
                return error.TypeMismatch;
            },
            .Mod => blk: {
                if (left == .int and right == .int) {
                    if (right.int == 0) return error.DivisionByZero;
                    if (left.int == std.math.minInt(i64) and right.int == -1) return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = @rem(left.int, right.int) };
                }
                return error.TypeMismatch;
            },
            .Equal => blk: {
                const result = switch (left) {
                    .int => |lv| right == .int and lv == right.int,
                    .float => |lv| right == .float and lv == right.float,
                    .bool => |lv| right == .bool and lv == right.bool,
                    .string => |lv| right == .string and std.mem.eql(u8, lv, right.string),
                    else => false,
                };
                break :blk ComptimeValue{ .bool = result };
            },
            .NotEqual => blk: {
                const result = switch (left) {
                    .int => |lv| right != .int or lv != right.int,
                    .float => |lv| right != .float or lv != right.float,
                    .bool => |lv| right != .bool or lv != right.bool,
                    .string => |lv| right != .string or !std.mem.eql(u8, lv, right.string),
                    else => true,
                };
                break :blk ComptimeValue{ .bool = result };
            },
            .Less => blk: {
                if (left == .int and right == .int) {
                    break :blk ComptimeValue{ .bool = left.int < right.int };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .bool = left.float < right.float };
                }
                return error.TypeMismatch;
            },
            .LessEq => blk: {
                if (left == .int and right == .int) {
                    break :blk ComptimeValue{ .bool = left.int <= right.int };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .bool = left.float <= right.float };
                }
                return error.TypeMismatch;
            },
            .Greater => blk: {
                if (left == .int and right == .int) {
                    break :blk ComptimeValue{ .bool = left.int > right.int };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .bool = left.float > right.float };
                }
                return error.TypeMismatch;
            },
            .GreaterEq => blk: {
                if (left == .int and right == .int) {
                    break :blk ComptimeValue{ .bool = left.int >= right.int };
                }
                if (left == .float and right == .float) {
                    break :blk ComptimeValue{ .bool = left.float >= right.float };
                }
                return error.TypeMismatch;
            },
            .And => blk: {
                if (left == .bool and right == .bool) {
                    break :blk ComptimeValue{ .bool = left.bool and right.bool };
                }
                return error.TypeMismatch;
            },
            .Or => blk: {
                if (left == .bool and right == .bool) {
                    break :blk ComptimeValue{ .bool = left.bool or right.bool };
                }
                return error.TypeMismatch;
            },
            .BitAnd => blk: {
                if (left == .int and right == .int) break :blk ComptimeValue{ .int = left.int & right.int };
                return error.TypeMismatch;
            },
            .BitOr => blk: {
                if (left == .int and right == .int) break :blk ComptimeValue{ .int = left.int | right.int };
                return error.TypeMismatch;
            },
            .BitXor => blk: {
                if (left == .int and right == .int) break :blk ComptimeValue{ .int = left.int ^ right.int };
                return error.TypeMismatch;
            },
            .LeftShift => blk: {
                if (left == .int and right == .int) {
                    if (right.int < 0 or right.int >= 64) return error.IntegerOverflow;
                    const shift: u6 = @intCast(right.int);
                    const bits: u64 = @bitCast(left.int);
                    break :blk ComptimeValue{ .int = @bitCast(bits << shift) };
                }
                return error.TypeMismatch;
            },
            .RightShift => blk: {
                if (left == .int and right == .int) {
                    if (right.int < 0 or right.int >= 64) return error.IntegerOverflow;
                    const shift: u6 = @intCast(right.int);
                    break :blk ComptimeValue{ .int = left.int >> shift };
                }
                return error.TypeMismatch;
            },
            else => error.UnsupportedBinaryOp,
        };
    }

    fn evalUnaryExpr(self: *ComptimeExecutor, expr: *ast.UnaryExpr) ComptimeError!ComptimeValue {
        const operand = try self.eval(expr.operand);

        return switch (expr.op) {
            .Neg => blk: {
                if (operand == .int) {
                    if (operand.int == std.math.minInt(i64)) return error.IntegerOverflow;
                    break :blk ComptimeValue{ .int = -operand.int };
                }
                if (operand == .float) {
                    break :blk ComptimeValue{ .float = -operand.float };
                }
                return error.TypeMismatch;
            },
            .Not => blk: {
                if (operand == .bool) {
                    break :blk ComptimeValue{ .bool = !operand.bool };
                }
                return error.TypeMismatch;
            },
            .BitNot => blk: {
                if (operand == .int) {
                    break :blk ComptimeValue{ .int = ~operand.int };
                }
                return error.TypeMismatch;
            },
            .Deref, .AddressOf, .Borrow, .BorrowMut => error.UnsupportedComptimeExpression,
        };
    }

    fn evalCallExpr(self: *ComptimeExecutor, expr: *ast.CallExpr) ComptimeError!ComptimeValue {
        if (self.call_depth >= MAX_CALL_DEPTH) {
            return error.RecursionLimitExceeded;
        }
        self.call_depth += 1;
        defer self.call_depth -= 1;

        const callee = try self.eval(expr.callee);

        if (callee != .function) {
            return error.NotAFunction;
        }

        const func = callee.function;

        // Evaluate arguments
        var args = try std.ArrayList(ComptimeValue).initCapacity(self.allocator, expr.args.len);
        defer args.deinit(self.allocator);

        for (expr.args) |arg| {
            const value = try self.eval(arg);
            try args.append(self.allocator, value);
        }

        // Bind parameters in a fresh child scope rooted at the function's defining
        // lexical scope (or the global root scope if none was captured) — never
        // dynamically capturing the caller's local variables.
        if (func.params.len != args.items.len) {
            return error.ArgumentCountMismatch;
        }

        var saved_parent = self.scope;
        const lexical_parent: *Scope = func.defining_scope orelse blk: {
            var root: *Scope = &saved_parent;
            while (root.parent) |p| root = p;
            break :blk root;
        };
        self.scope = Scope.init(self.allocator, lexical_parent);
        defer {
            self.scope.deinit();
            self.scope = saved_parent;
        }

        for (func.params, args.items) |param, arg| {
            try self.scope.set(param, arg);
        }

        // Execute function body
        return try self.eval(func.body);
    }

    fn evalReflectExpr(self: *ComptimeExecutor, expr: *ast.ReflectExpr) ComptimeError!ComptimeValue {
        return switch (expr.kind) {
            .TypeOf => blk: {
                const value = try self.eval(expr.target);
                const type_name = switch (value) {
                    .int => "int",
                    .float => "float",
                    .bool => "bool",
                    .string => "string",
                    .type_info => |ti| ti.name,
                    else => "unknown",
                };

                const type_info = self.type_registry.getType(type_name) orelse return error.UnknownType;
                break :blk ComptimeValue{ .type_info = type_info };
            },

            .SizeOf => blk: {
                // Target should be a type expression
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }
                break :blk ComptimeValue{ .int = @intCast(target.type_info.size) };
            },

            .AlignOf => blk: {
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }
                break :blk ComptimeValue{ .int = @intCast(target.type_info.alignment) };
            },

            .OffsetOf => blk: {
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }

                const field_name = expr.field_name orelse return error.MissingFieldName;
                const fields = target.type_info.fields orelse return error.NoFields;

                for (fields) |field| {
                    if (std.mem.eql(u8, field.name, field_name)) {
                        break :blk ComptimeValue{ .int = @intCast(field.offset) };
                    }
                }
                return error.FieldNotFound;
            },

            .TypeInfo => blk: {
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }
                break :blk target;
            },

            .FieldName => blk: {
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }

                const fields = target.type_info.fields orelse return error.NoFields;

                // For simplicity, return first field name
                // In production, would need index parameter
                if (fields.len > 0) {
                    break :blk ComptimeValue{ .string = fields[0].name };
                }
                return error.NoFields;
            },

            .FieldType => blk: {
                const target = try self.eval(expr.target);
                if (target != .type_info) {
                    return error.ExpectedType;
                }

                const field_name = expr.field_name orelse return error.MissingFieldName;
                const fields = target.type_info.fields orelse return error.NoFields;

                for (fields) |field| {
                    if (std.mem.eql(u8, field.name, field_name)) {
                        const field_type = self.type_registry.getType(field.type_name) orelse return error.UnknownType;
                        break :blk ComptimeValue{ .type_info = field_type };
                    }
                }
                return error.FieldNotFound;
            },

            // All other reflect operations not yet supported at comptime
            else => error.UnsupportedComptimeExpression,
        };
    }

    /// Execute a full program at compile time
    pub fn execProgram(self: *ComptimeExecutor, program: *ast.Program) !void {
        for (program.statements) |stmt| {
            try self.execStatement(stmt);
        }
    }

    fn execStatement(self: *ComptimeExecutor, stmt: *ast.Stmt) !void {
        switch (stmt.*) {
            .LetDecl => |decl| {
                const value = if (decl.initializer) |initializer|
                    try self.eval(initializer)
                else
                    ComptimeValue{ .@"undefined" = {} };

                try self.scope.set(decl.name, value);
            },

            .ConstDecl => {
                // Similar to let
                // Would need to extract from const decl
            },

            .ExprStmt => |expr_stmt| {
                _ = try self.eval(expr_stmt.expression);
            },

            else => {
                // Other statements not supported at comptime
            },
        }
    }
};

// Export integration module for use in semantic analysis and codegen
pub const integration = @import("integration.zig");

// =================================================================================
//                       COMPTIME EVAL TESTS
// =================================================================================

const dummy_loc_ct = ast.SourceLocation{ .line = 1, .column = 1 };

fn intExpr(value: i64) ast.Expr {
    return .{ .IntegerLiteral = ast.IntegerLiteral.init(value, dummy_loc_ct) };
}

fn boolExpr(value: bool) ast.Expr {
    return .{ .BooleanLiteral = ast.BooleanLiteral.init(value, dummy_loc_ct) };
}

test "comptime: integer literal evaluation" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var e = intExpr(42);
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 42), v.int);
}

test "comptime: addition of literals" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var l = intExpr(2);
    var r = intExpr(3);
    const bin = try ast.BinaryExpr.init(std.testing.allocator, .Add, &l, &r, dummy_loc_ct);
    defer std.testing.allocator.destroy(bin);

    var e: ast.Expr = .{ .BinaryExpr = bin };
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 5), v.int);
}

test "comptime: if true takes then branch" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var cond = boolExpr(true);
    var then_e = intExpr(10);
    var else_e = intExpr(20);
    const if_expr = try ast.IfExpr.init(std.testing.allocator, &cond, &then_e, &else_e, dummy_loc_ct);
    defer std.testing.allocator.destroy(if_expr);

    var e: ast.Expr = .{ .IfExpr = if_expr };
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 10), v.int);
}

test "comptime: if false takes else branch" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var cond = boolExpr(false);
    var then_e = intExpr(10);
    var else_e = intExpr(20);
    const if_expr = try ast.IfExpr.init(std.testing.allocator, &cond, &then_e, &else_e, dummy_loc_ct);
    defer std.testing.allocator.destroy(if_expr);

    var e: ast.Expr = .{ .IfExpr = if_expr };
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 20), v.int);
}

test "comptime: if with non-bool condition errors" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var cond = intExpr(1); // not a bool
    var then_e = intExpr(10);
    var else_e = intExpr(20);
    const if_expr = try ast.IfExpr.init(std.testing.allocator, &cond, &then_e, &else_e, dummy_loc_ct);
    defer std.testing.allocator.destroy(if_expr);

    var e: ast.Expr = .{ .IfExpr = if_expr };
    try std.testing.expectError(error.TypeMismatch, executor.eval(&e));
}

test "comptime: empty block returns zero" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    const block = try ast.BlockExpr.init(std.testing.allocator, &.{}, dummy_loc_ct);
    defer std.testing.allocator.destroy(block);

    var e: ast.Expr = .{ .BlockExpr = block };
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 0), v.int);
}

test "comptime: block with single ExprStmt returns its value" {
    var executor = try ComptimeExecutor.init(std.testing.allocator);
    defer executor.deinit();

    var inner = intExpr(7);
    const stmts = [_]ast.Stmt{.{ .ExprStmt = &inner }};
    const block = try ast.BlockExpr.init(std.testing.allocator, &stmts, dummy_loc_ct);
    defer std.testing.allocator.destroy(block);

    var e: ast.Expr = .{ .BlockExpr = block };
    const v = try executor.eval(&e);
    try std.testing.expectEqual(@as(i64, 7), v.int);
}
