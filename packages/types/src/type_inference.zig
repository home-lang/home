const std = @import("std");
const ast = @import("ast");
const type_system = @import("types");
const Type = type_system.Type;
const TraitSystem = @import("traits").TraitSystem;

pub const InferenceError = std.mem.Allocator.Error || error{
    UndefinedVariable,
    ArgumentCountMismatch,
    InfiniteType,
    TypeMismatch,
    TraitNotImplemented,
    CannotInferType,
};

/// Comprehensive type inference engine for the Home language.
///
/// This module implements a Hindley-Milner style type inference system with:
/// - Type variable generation and unification
/// - Constraint collection and solving
/// - Bidirectional type checking
/// - Closure parameter and return type inference
/// - Generic type instantiation
/// - Let-polymorphism (generalization)
///
/// The inference algorithm works in three phases:
/// 1. **Constraint Generation**: Walk the AST and generate type constraints
/// 2. **Constraint Solving**: Unify constraints to find a solution
/// 3. **Type Substitution**: Apply the solution to get concrete types
///
/// Example:
/// ```zig
/// var inferencer = try TypeInferencer.init(allocator);
/// defer inferencer.deinit();
///
/// const inferred_type = try inferencer.inferExpression(expr, &env);
/// ```
/// Detailed information about the most recent unification failure.
///
/// Holds rendered type names plus an optional "origin" — a short note describing
/// where the expected type came from (annotation, return position, function arg).
/// Stored on the inferencer so error reporting can produce messages like:
///
///   error: type mismatch
///     expected `int` (from variable annotation)
///     found    `string`
///     hint:    add an explicit conversion or fix the annotation
///
/// `expected_repr` and `found_repr` are owned by the inferencer and freed in
/// `clearLastError`.
pub const TypeMismatchDetail = struct {
    expected_repr: []const u8,
    found_repr: []const u8,
    origin: []const u8 = "",
    suggestion: ?[]const u8 = null,

    pub fn deinit(self: *TypeMismatchDetail, allocator: std.mem.Allocator) void {
        allocator.free(self.expected_repr);
        allocator.free(self.found_repr);
        if (self.origin.len > 0) allocator.free(self.origin);
        if (self.suggestion) |s| allocator.free(s);
    }
};

pub const TypeInferencer = struct {
    backing_allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    /// Inference types and composite slices live for the whole inference run.
    /// A dedicated arena makes that ownership explicit and releases them in
    /// one operation from `deinit`.
    allocator: std.mem.Allocator,
    /// Counter for generating unique type variables
    next_type_var: usize,
    /// Active constraints that need to be solved
    constraints: std.ArrayList(Constraint),
    /// Current substitution (solution) for type variables
    substitution: Substitution,
    /// Type environment mapping variables to type schemes
    type_env: std.StringHashMap(*TypeScheme),
    /// Trait system for trait bound checking
    trait_system: ?*TraitSystem,
    /// Detail of the most recent unification failure, if any.
    /// Cleared when consumed by the caller via `takeLastError`.
    last_error: ?TypeMismatchDetail,
    /// Optional human-readable note describing where the *current* expected type
    /// originated from. Set by callers (e.g. `let x: int = ...` sets origin to
    /// "variable annotation"). Read by `unify` when recording an error.
    current_origin: []const u8,

    pub fn init(backing_allocator: std.mem.Allocator) std.mem.Allocator.Error!TypeInferencer {
        const arena = try backing_allocator.create(std.heap.ArenaAllocator);
        errdefer backing_allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(backing_allocator);
        const allocator = arena.allocator();
        return .{
            .backing_allocator = backing_allocator,
            .arena = arena,
            .allocator = allocator,
            .next_type_var = 0,
            .constraints = .empty,
            .substitution = Substitution.init(allocator),
            .type_env = std.StringHashMap(*TypeScheme).init(allocator),
            .trait_system = null,
            .last_error = null,
            .current_origin = "",
        };
    }

    pub fn deinit(self: *TypeInferencer) void {
        self.constraints.deinit(self.allocator);
        self.substitution.deinit();

        if (self.last_error) |*err| err.deinit(self.backing_allocator);

        var it = self.type_env.valueIterator();
        while (it.next()) |scheme| {
            scheme.*.deinit(self.backing_allocator);
            self.backing_allocator.destroy(scheme.*);
        }
        self.type_env.deinit();
        self.arena.deinit();
        self.backing_allocator.destroy(self.arena);
    }

    /// Pop the last recorded type-mismatch detail, transferring ownership to the caller.
    pub fn takeLastError(self: *TypeInferencer) ?TypeMismatchDetail {
        const e = self.last_error;
        self.last_error = null;
        return e;
    }

    /// Set the contextual origin string used for the next unification failure.
    /// Caller retains ownership of the string slice; the inferencer dupes it on
    /// error capture so the slice can be transient.
    pub fn setExpectedOrigin(self: *TypeInferencer, origin: []const u8) void {
        self.current_origin = origin;
    }

    /// Find the closest identifier in `type_env` to `needle`, using
    /// Levenshtein distance with a cutoff of 3 edits. Returns null if
    /// nothing is close enough — we'd rather say nothing than suggest a
    /// nonsense match.
    pub fn findClosestIdentifier(self: *TypeInferencer, needle: []const u8) ?[]const u8 {
        var best: ?[]const u8 = null;
        var best_dist: usize = 4;
        var it = self.type_env.keyIterator();
        while (it.next()) |k| {
            const dist = levenshtein(needle, k.*);
            if (dist < best_dist) {
                best_dist = dist;
                best = k.*;
            }
        }
        return best;
    }

    /// Standard iterative-with-two-rows Levenshtein. Short strings only
    /// (caller enforces reasonable length via the identifier namespace).
    fn levenshtein(a: []const u8, b: []const u8) usize {
        if (a.len == 0) return b.len;
        if (b.len == 0) return a.len;

        // Stack-allocate the two rows. Identifiers shouldn't exceed 256
        // chars in any sane codebase; if they do we return a large
        // number so the caller's cutoff rejects the match.
        if (a.len > 256 or b.len > 256) return 999;

        var prev: [257]usize = undefined;
        var curr: [257]usize = undefined;

        var j: usize = 0;
        while (j <= b.len) : (j += 1) prev[j] = j;

        var i: usize = 1;
        while (i <= a.len) : (i += 1) {
            curr[0] = i;
            j = 1;
            while (j <= b.len) : (j += 1) {
                const cost: usize = if (a[i - 1] == b[j - 1]) 0 else 1;
                const del = prev[j] + 1;
                const ins = curr[j - 1] + 1;
                const sub = prev[j - 1] + cost;
                curr[j] = @min(@min(del, ins), sub);
            }
            @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
        }
        return prev[b.len];
    }

    /// Record a type-mismatch detail for the most recent failed unification.
    /// Frees any previously stored detail.
    fn recordMismatch(self: *TypeInferencer, expected: *Type, found: *Type) !void {
        const allocator = self.backing_allocator;
        if (self.last_error) |*old| old.deinit(allocator);
        var expected_buf = std.ArrayList(u8).empty;
        defer expected_buf.deinit(allocator);
        var found_buf = std.ArrayList(u8).empty;
        defer found_buf.deinit(allocator);
        try renderType(expected, &expected_buf, allocator);
        try renderType(found, &found_buf, allocator);

        const origin_copy = if (self.current_origin.len > 0)
            try allocator.dupe(u8, self.current_origin)
        else
            "";

        const suggestion: ?[]const u8 = blk: {
            // Cheap heuristic: int <-> float gets a numeric-conversion hint.
            if (expected.* == .Int and found.* == .Float) {
                break :blk try allocator.dupe(u8, "use `as int` to truncate the float");
            }
            if (expected.* == .Float and found.* == .Int) {
                break :blk try allocator.dupe(u8, "use `as float` or write the literal as e.g. `1.0`");
            }
            if (expected.* == .Bool and (found.* == .Int or found.* == .Float)) {
                break :blk try allocator.dupe(u8, "compare against zero explicitly: `x != 0`");
            }
            break :blk null;
        };

        self.last_error = .{
            .expected_repr = try allocator.dupe(u8, expected_buf.items),
            .found_repr = try allocator.dupe(u8, found_buf.items),
            .origin = origin_copy,
            .suggestion = suggestion,
        };
    }

    /// Set the trait system for trait bound checking
    pub fn setTraitSystem(self: *TypeInferencer, trait_system: *TraitSystem) void {
        self.trait_system = trait_system;
    }

    /// Generate a fresh type variable
    pub fn freshTypeVar(self: *TypeInferencer) !*Type {
        const var_id = self.next_type_var;
        self.next_type_var += 1;

        const ty = try self.allocator.create(Type);
        ty.* = Type{ .TypeVar = .{ .id = var_id, .name = null } };
        return ty;
    }

    /// Generate a named type variable (for debugging)
    pub fn freshNamedTypeVar(self: *TypeInferencer, name: []const u8) !*Type {
        const var_id = self.next_type_var;
        self.next_type_var += 1;

        const name_copy = try self.allocator.dupe(u8, name);
        const ty = try self.allocator.create(Type);
        ty.* = Type{ .TypeVar = .{ .id = var_id, .name = name_copy } };
        return ty;
    }

    // ============================================================================
    // BIDIRECTIONAL TYPE CHECKING
    // ============================================================================

    /// Check mode: Type flows DOWN from context to expression
    /// This is used when we know what type an expression should have (e.g., from annotation)
    /// and want to verify that the expression conforms to that type.
    ///
    /// Example:
    /// ```
    /// let x: int = <expr>;  // We check that <expr> has type int
    /// ```
    pub fn checkExpression(self: *TypeInferencer, expr: *const ast.Expr, expected: *Type, env: *type_system.TypeEnvironment) !void {
        // Synthesize the actual type of the expression
        const actual = try self.synthesizeExpression(expr, env);

        // Unify with expected type
        try self.unify(actual, expected);
    }

    /// Like `checkExpression`, but tags any resulting mismatch with `origin`
    /// so the diagnostic can say where the expected type came from
    /// (annotation, return position, function arg, etc.).
    ///
    /// The origin is stored on the inferencer for the duration of the call;
    /// after `checkExpression` returns we restore the previous value so
    /// callers don't pollute each other's context.
    pub fn checkExpressionWithOrigin(
        self: *TypeInferencer,
        expr: *const ast.Expr,
        expected: *Type,
        env: *type_system.TypeEnvironment,
        origin: []const u8,
    ) !void {
        const saved = self.current_origin;
        self.setExpectedOrigin(origin);
        defer self.current_origin = saved;
        try self.checkExpression(expr, expected, env);
    }

    /// Synthesis mode: Type flows UP from expression to context
    /// This is used when we don't know what type an expression has and need to infer it.
    ///
    /// Example:
    /// ```
    /// let x = <expr>;  // We synthesize the type of <expr>
    /// ```
    pub fn synthesizeExpression(self: *TypeInferencer, expr: *const ast.Expr, env: *type_system.TypeEnvironment) !*Type {
        // This is essentially the same as inferExpression, but with a more explicit name
        return try self.inferExpressionInternal(expr, env, null);
    }

    /// Internal inference with optional expected type for better error messages
    fn inferExpressionInternal(self: *TypeInferencer, expr: *const ast.Expr, env: *type_system.TypeEnvironment, expected: ?*Type) !*Type {
        _ = expected; // Reserved for future use in error messages
        return try self.inferExpression(expr, env);
    }

    /// Infer the type of an expression
    /// This is the legacy function that will gradually be replaced by synthesizeExpression
    pub fn inferExpression(self: *TypeInferencer, expr: *const ast.Expr, env: *type_system.TypeEnvironment) InferenceError!*Type {
        return switch (expr.*) {
            .IntegerLiteral => |lit| {
                // If there's a type suffix, use it; otherwise default to Int
                if (lit.type_suffix) |suffix| {
                    const ty = try self.allocator.create(Type);
                    ty.* = try self.parseTypeSuffix(suffix);
                    return ty;
                }
                const ty = try self.allocator.create(Type);
                ty.* = Type.Int;
                return ty;
            },

            .FloatLiteral => |lit| {
                if (lit.type_suffix) |suffix| {
                    const ty = try self.allocator.create(Type);
                    ty.* = try self.parseTypeSuffix(suffix);
                    return ty;
                }
                const ty = try self.allocator.create(Type);
                ty.* = Type.Float;
                return ty;
            },

            .StringLiteral => {
                const ty = try self.allocator.create(Type);
                ty.* = Type.String;
                return ty;
            },

            .BooleanLiteral => {
                const ty = try self.allocator.create(Type);
                ty.* = Type.Bool;
                return ty;
            },

            .Identifier => |id| {
                // Look up in type environment
                if (self.type_env.get(id.name)) |scheme| {
                    return try self.instantiate(scheme);
                }
                // Fallback to runtime environment
                if (env.get(id.name)) |ty| {
                    const result = try self.allocator.create(Type);
                    result.* = ty;
                    return result;
                }

                // Record a diagnostic with a "did you mean" suggestion.
                // We walk the type_env looking for the closest match by
                // Levenshtein distance ≤ 3, which is the sweet spot for
                // catching typos without producing wild guesses.
                if (self.last_error) |*old| old.deinit(self.allocator);
                const suggestion_name = self.findClosestIdentifier(id.name);
                self.last_error = .{
                    .expected_repr = try self.allocator.dupe(u8, "defined identifier"),
                    .found_repr = try std.fmt.allocPrint(self.allocator, "`{s}`", .{id.name}),
                    .origin = try std.fmt.allocPrint(self.allocator, "identifier `{s}`", .{id.name}),
                    .suggestion = if (suggestion_name) |s|
                        try std.fmt.allocPrint(self.allocator, "did you mean `{s}`?", .{s})
                    else
                        null,
                };
                return error.UndefinedVariable;
            },

            .BinaryExpr => |bin| try self.inferBinaryExpr(bin, env),
            .UnaryExpr => |un| try self.inferUnaryExpr(un, env),
            .CallExpr => |call| try self.inferCallExpr(call, env),
            .ArrayLiteral => |arr| try self.inferArrayLiteral(arr, env),
            .IndexExpr => |idx| try self.inferIndexExpr(idx, env),
            .MemberExpr => |mem| try self.inferMemberExpr(mem, env),
            .TernaryExpr => |tern| try self.inferTernaryExpr(tern, env),
            .ClosureExpr => |closure| try self.inferClosureExpr(closure, env),
            .TupleExpr => |tuple| try self.inferTupleExpr(tuple, env),

            else => error.CannotInferType,
        };
    }

    /// Infer type of binary expression
    fn inferBinaryExpr(self: *TypeInferencer, bin: *const ast.BinaryExpr, env: *type_system.TypeEnvironment) !*Type {
        const left_ty = try self.inferExpression(bin.left, env);
        const right_ty = try self.inferExpression(bin.right, env);

        switch (bin.op) {
            // Arithmetic operators: both operands must be numeric
            .Add, .Sub, .Mul, .Div, .IntDiv, .Mod, .Power,
            .CheckedAdd, .CheckedSub, .CheckedMul, .CheckedDiv,
            .SaturatingAdd, .SaturatingSub, .SaturatingMul, .SaturatingDiv,
            .ClampAdd, .ClampSub, .ClampMul,
            => {
                try self.addConstraint(.{ .Equality = .{ .lhs = left_ty, .rhs = right_ty } });
                // Result type is same as operand type
                return left_ty;
            },

            // Comparison operators: operands must match, result is Bool
            .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq => {
                try self.addConstraint(.{ .Equality = .{ .lhs = left_ty, .rhs = right_ty } });
                const result = try self.allocator.create(Type);
                result.* = Type.Bool;
                return result;
            },

            // Logical operators: both must be Bool
            .And, .Or => {
                const bool_ty = try self.allocator.create(Type);
                bool_ty.* = Type.Bool;
                try self.addConstraint(.{ .Equality = .{ .lhs = left_ty, .rhs = bool_ty } });
                try self.addConstraint(.{ .Equality = .{ .lhs = right_ty, .rhs = bool_ty } });
                return bool_ty;
            },

            // Bitwise operators: both must be Int
            .BitAnd, .BitOr, .BitXor, .LeftShift, .RightShift => {
                const int_ty = try self.allocator.create(Type);
                int_ty.* = Type.Int;
                try self.addConstraint(.{ .Equality = .{ .lhs = left_ty, .rhs = int_ty } });
                try self.addConstraint(.{ .Equality = .{ .lhs = right_ty, .rhs = int_ty } });
                return int_ty;
            },

            else => return try self.freshTypeVar(),
        }
    }

    /// Infer type of unary expression
    fn inferUnaryExpr(self: *TypeInferencer, un: *const ast.UnaryExpr, env: *type_system.TypeEnvironment) !*Type {
        const operand_ty = try self.inferExpression(un.operand, env);

        switch (un.op) {
            .Neg => {
                // Operand must be numeric, result is same type
                return operand_ty;
            },
            .Not => {
                // Operand must be Bool
                const bool_ty = try self.allocator.create(Type);
                bool_ty.* = Type.Bool;
                try self.addConstraint(.{ .Equality = .{ .lhs = operand_ty, .rhs = bool_ty } });
                return bool_ty;
            },
            .BitNot => {
                // Operand must be Int
                const int_ty = try self.allocator.create(Type);
                int_ty.* = Type.Int;
                try self.addConstraint(.{ .Equality = .{ .lhs = operand_ty, .rhs = int_ty } });
                return int_ty;
            },
            else => return try self.freshTypeVar(),
        }
    }

    /// Infer type of function call (with bidirectional checking)
    fn inferCallExpr(self: *TypeInferencer, call: *const ast.CallExpr, env: *type_system.TypeEnvironment) !*Type {
        // Synthesize the type of the callee
        const func_ty = try self.synthesizeExpression(call.callee, env);

        // Try to extract function type information
        const resolved_func_ty = try self.substitution.apply(func_ty, self.allocator);

        if (resolved_func_ty.* == .Function) {
            // We know the parameter types! Use CHECK mode for arguments
            const func_info = resolved_func_ty.Function;

            if (call.args.len != func_info.params.len) {
                // Record a rich diagnostic the caller can surface. Reuses
                // the same `last_error` channel used by unify() mismatches
                // so error reporters see argument-count issues uniformly.
                const allocator = self.backing_allocator;
                if (self.last_error) |*old| old.deinit(allocator);
                const origin_str = try std.fmt.allocPrint(
                    allocator,
                    "function takes {d} argument(s), called with {d}",
                    .{ func_info.params.len, call.args.len },
                );
                self.last_error = .{
                    .expected_repr = try std.fmt.allocPrint(
                        allocator,
                        "{d} argument(s)",
                        .{func_info.params.len},
                    ),
                    .found_repr = try std.fmt.allocPrint(
                        allocator,
                        "{d} argument(s)",
                        .{call.args.len},
                    ),
                    .origin = origin_str,
                    .suggestion = if (call.args.len < func_info.params.len)
                        try allocator.dupe(u8, "too few arguments — add the missing ones")
                    else
                        try allocator.dupe(u8, "too many arguments — remove the extras"),
                };
                return error.ArgumentCountMismatch;
            }

            // CHECK each argument against its expected parameter type. We
            // use the origin-aware checker so a mismatch can say "argument N
            // of function call" instead of just "expected X, got Y".
            for (call.args, func_info.params, 0..) |arg, param_ty, idx| {
                var origin_buf: [64]u8 = undefined;
                const origin = std.fmt.bufPrint(
                    &origin_buf,
                    "function argument #{d}",
                    .{idx + 1},
                ) catch "function argument";
                var param_copy = param_ty;
                try self.checkExpressionWithOrigin(arg, &param_copy, env, origin);
            }

            // Return type is known
            return @constCast(func_info.return_type);
        } else {
            // Function type is not yet known (still a type variable)
            // Fall back to synthesis mode with fresh type variables

            // Generate fresh type variables for parameters and return type
            var param_types = std.ArrayList(Type).empty;
            defer param_types.deinit(self.allocator);

            for (call.args) |_| {
                const param_ty = try self.freshTypeVar();
                try param_types.append(self.allocator, param_ty.*);
            }

            const return_ty = try self.freshTypeVar();

            // Create function type
            const expected_func_ty = try self.allocator.create(Type);
            expected_func_ty.* = Type{ .Function = .{
                .params = try param_types.toOwnedSlice(self.allocator),
                .return_type = return_ty,
            } };

            // Constrain callee to be a function with these types
            try self.addConstraint(.{ .Equality = .{ .lhs = func_ty, .rhs = expected_func_ty } });

            // SYNTHESIZE argument types and constrain them
            for (call.args, 0..) |arg, i| {
                const arg_ty = try self.synthesizeExpression(arg, env);
                try self.addConstraint(.{ .Equality = .{
                    .lhs = arg_ty,
                    .rhs = @constCast(&expected_func_ty.Function.params[i]),
                } });
            }

            return return_ty;
        }
    }

    /// Infer type of array literal (with bidirectional checking)
    fn inferArrayLiteral(self: *TypeInferencer, arr: *const ast.ArrayLiteral, env: *type_system.TypeEnvironment) !*Type {
        if (arr.elements.len == 0) {
            // Empty array: create fresh type variable for element type
            const elem_ty = try self.freshTypeVar();
            const arr_ty = try self.allocator.create(Type);
            arr_ty.* = Type{ .Array = .{ .element_type = elem_ty } };
            return arr_ty;
        }

        // SYNTHESIZE type from first element
        const first_ty = try self.synthesizeExpression(arr.elements[0], env);

        // CHECK that all other elements have the same type. Tag the origin
        // so a mismatch points the user at "must match the first array
        // element's type" rather than just "type mismatch".
        for (arr.elements[1..]) |elem| {
            try self.checkExpressionWithOrigin(elem, first_ty, env, "array element type (inferred from first element)");
        }

        const arr_ty = try self.allocator.create(Type);
        arr_ty.* = Type{ .Array = .{ .element_type = first_ty } };
        return arr_ty;
    }

    /// Infer type of index expression
    fn inferIndexExpr(self: *TypeInferencer, idx: *const ast.IndexExpr, env: *type_system.TypeEnvironment) !*Type {
        const arr_ty = try self.inferExpression(idx.array, env);
        const index_ty = try self.inferExpression(idx.index, env);

        // Index must be Int
        const int_ty = try self.allocator.create(Type);
        int_ty.* = Type.Int;
        try self.addConstraint(.{ .Equality = .{ .lhs = index_ty, .rhs = int_ty } });

        // Object must be an array
        const elem_ty = try self.freshTypeVar();
        const expected_arr_ty = try self.allocator.create(Type);
        expected_arr_ty.* = Type{ .Array = .{ .element_type = elem_ty } };
        try self.addConstraint(.{ .Equality = .{ .lhs = arr_ty, .rhs = expected_arr_ty } });

        return elem_ty;
    }

    /// Infer type of member expression
    fn inferMemberExpr(self: *TypeInferencer, mem: *const ast.MemberExpr, env: *type_system.TypeEnvironment) !*Type {
        const obj_ty = try self.inferExpression(mem.object, env);

        // Resolve type variables if needed
        const resolved_ty = self.resolveType(obj_ty);

        // Look up field type in struct
        switch (resolved_ty.*) {
            .Struct => |struct_ty| {
                // Search for field with matching name
                for (struct_ty.fields) |field| {
                    if (std.mem.eql(u8, field.name, mem.member)) {
                        // Return a copy of the field type
                        const field_ty = try self.allocator.create(Type);
                        field_ty.* = field.type;
                        return field_ty;
                    }
                }
                // Field not found - return error or fresh type variable
                return try self.freshTypeVar();
            },
            .TypeVar => {
                // Object type is still unknown - generate fresh type variable
                return try self.freshTypeVar();
            },
            else => {
                // Not a struct type - error, but return fresh type variable
                return try self.freshTypeVar();
            },
        }
    }

    /// Resolve type variables in a type
    fn resolveType(self: *TypeInferencer, initial: *Type) *Type {
        var ty = initial;
        while (ty.* == .TypeVar) {
            ty = self.substitution.bindings.get(ty.TypeVar.id) orelse return ty;
        }
        return ty;
    }

    /// Infer type of ternary expression
    fn inferTernaryExpr(self: *TypeInferencer, tern: *const ast.TernaryExpr, env: *type_system.TypeEnvironment) !*Type {
        // CHECK that condition is Bool. Tag the origin so a non-bool
        // condition produces "ternary condition must be bool" rather than
        // a generic mismatch.
        const bool_ty = try self.allocator.create(Type);
        bool_ty.* = Type.Bool;
        try self.checkExpressionWithOrigin(tern.condition, bool_ty, env, "ternary condition (must be bool)");

        // SYNTHESIZE type from then branch
        const then_ty = try self.synthesizeExpression(tern.true_val, env);

        // CHECK that else branch matches then branch.
        try self.checkExpressionWithOrigin(tern.false_val, then_ty, env, "ternary else branch (must match then branch)");

        return then_ty;
    }

    /// Infer type of closure expression
    fn inferClosureExpr(self: *TypeInferencer, closure: *const ast.ClosureExpr, env: *type_system.TypeEnvironment) !*Type {
        // Create new environment for closure body
        var closure_env = type_system.TypeEnvironment.init(self.allocator);
        closure_env.parent = env;
        defer closure_env.deinit();

        // Infer or use annotated parameter types
        var param_types = std.ArrayList(Type).empty;
        defer param_types.deinit(self.allocator);

        for (closure.params) |param| {
            const param_ty = if (param.type_annotation) |type_ann|
                // Parse type annotation
                try self.parseTypeAnnotation(type_ann)
            else
                try self.freshTypeVar();

            try param_types.append(self.allocator, param_ty.*);
            try closure_env.define(param.name, param_ty.*);
        }

        // Infer return type from body
        const return_ty = if (closure.return_type) |ret_type|
            // Parse return type annotation
            try self.parseTypeAnnotation(ret_type)
        else
            switch (closure.body) {
                .Expression => |body| try self.inferExpression(body, &closure_env),
                .Block => try self.freshTypeVar(),
            };

        // Create function type
        const func_ty = try self.allocator.create(Type);
        func_ty.* = Type{ .Function = .{
            .params = try param_types.toOwnedSlice(self.allocator),
            .return_type = return_ty,
        } };

        return func_ty;
    }

    /// Infer type of tuple expression
    fn inferTupleExpr(self: *TypeInferencer, tuple: *const ast.TupleExpr, env: *type_system.TypeEnvironment) !*Type {
        var elem_types = std.ArrayList(Type).empty;
        defer elem_types.deinit(self.allocator);

        for (tuple.elements) |elem| {
            const elem_ty = try self.inferExpression(elem, env);
            try elem_types.append(self.allocator, elem_ty.*);
        }

        const tuple_ty = try self.allocator.create(Type);
        tuple_ty.* = Type{ .Tuple = .{
            .element_types = try elem_types.toOwnedSlice(self.allocator),
        } };

        return tuple_ty;
    }

    /// Parse type suffix string into Type
    fn parseTypeSuffix(self: *TypeInferencer, suffix: []const u8) !Type {
        _ = self;
        if (std.mem.eql(u8, suffix, "i8")) return Type.I8;
        if (std.mem.eql(u8, suffix, "i16")) return Type.I16;
        if (std.mem.eql(u8, suffix, "i32")) return Type.I32;
        if (std.mem.eql(u8, suffix, "i64")) return Type.I64;
        if (std.mem.eql(u8, suffix, "i128")) return Type.I128;
        if (std.mem.eql(u8, suffix, "u8")) return Type.U8;
        if (std.mem.eql(u8, suffix, "u16")) return Type.U16;
        if (std.mem.eql(u8, suffix, "u32")) return Type.U32;
        if (std.mem.eql(u8, suffix, "u64")) return Type.U64;
        if (std.mem.eql(u8, suffix, "u128")) return Type.U128;
        if (std.mem.eql(u8, suffix, "f32")) return Type.F32;
        if (std.mem.eql(u8, suffix, "f64")) return Type.F64;
        return Type.Int; // Default
    }

    /// Parse a closure type annotation into the canonical type-system Type.
    fn parseTypeAnnotation(self: *TypeInferencer, type_ann: *const ast.closure_nodes.TypeExpr) InferenceError!*Type {
        const ty = try self.allocator.create(Type);
        ty.* = try self.parseTypeExpr(type_ann);
        return ty;
    }

    fn parseTypeExpr(self: *TypeInferencer, type_ann: *const ast.closure_nodes.TypeExpr) InferenceError!Type {
        return switch (type_ann.*) {
            .Named => |name| self.parseNamedType(name),
            .Reference => |reference| blk: {
                const inner = try self.parseTypeAnnotation(reference.inner);
                break :blk if (reference.is_mut)
                    Type{ .MutableReference = inner }
                else
                    Type{ .Reference = inner };
            },
            .Pointer => |pointer| blk: {
                const inner = try self.parseTypeAnnotation(pointer.inner);
                break :blk if (pointer.is_mut)
                    Type{ .MutableReference = inner }
                else
                    Type{ .Reference = inner };
            },
            .Function => |function| try self.parseFunctionType(function.params, function.return_type),
            .Closure => |function| try self.parseFunctionType(function.params, function.return_type),
            .Generic => |generic| blk: {
                if (generic.args.len == 1 and
                    (std.mem.eql(u8, generic.base, "Array") or
                        std.mem.eql(u8, generic.base, "List") or
                        std.mem.eql(u8, generic.base, "Vec")))
                {
                    break :blk Type{ .Array = .{ .element_type = try self.parseTypeAnnotation(generic.args[0]) } };
                }
                if (generic.args.len == 1 and std.mem.eql(u8, generic.base, "Option")) {
                    break :blk Type{ .Optional = try self.parseTypeAnnotation(generic.args[0]) };
                }
                break :blk Type.Unknown;
            },
        };
    }

    fn parseNamedType(self: *TypeInferencer, type_ann: []const u8) Type {
        return if (std.mem.eql(u8, type_ann, "i8"))
            Type.I8
        else if (std.mem.eql(u8, type_ann, "i16"))
            Type.I16
        else if (std.mem.eql(u8, type_ann, "i32"))
            Type.I32
        else if (std.mem.eql(u8, type_ann, "i64") or std.mem.eql(u8, type_ann, "int"))
            Type.I64
        else if (std.mem.eql(u8, type_ann, "i128"))
            Type.I128
        else if (std.mem.eql(u8, type_ann, "u8"))
            Type.U8
        else if (std.mem.eql(u8, type_ann, "u16"))
            Type.U16
        else if (std.mem.eql(u8, type_ann, "u32"))
            Type.U32
        else if (std.mem.eql(u8, type_ann, "u64"))
            Type.U64
        else if (std.mem.eql(u8, type_ann, "u128"))
            Type.U128
        else if (std.mem.eql(u8, type_ann, "f32"))
            Type.F32
        else if (std.mem.eql(u8, type_ann, "f64") or std.mem.eql(u8, type_ann, "float"))
            Type.F64
        else if (std.mem.eql(u8, type_ann, "bool"))
            Type.Bool
        else if (std.mem.eql(u8, type_ann, "String") or std.mem.eql(u8, type_ann, "str"))
            Type.String
        else if (std.mem.eql(u8, type_ann, "void"))
            Type.Void
        else blk: {
            const var_id = self.next_type_var;
            self.next_type_var += 1;
            break :blk Type{ .TypeVar = .{ .id = var_id, .name = type_ann } };
        };
    }

    fn parseFunctionType(
        self: *TypeInferencer,
        params: []const *ast.closure_nodes.TypeExpr,
        return_type: ?*ast.closure_nodes.TypeExpr,
    ) InferenceError!Type {
        const param_types = try self.allocator.alloc(Type, params.len);
        for (params, 0..) |param, index| {
            param_types[index] = try self.parseTypeExpr(param);
        }
        const return_ty = if (return_type) |ret|
            try self.parseTypeAnnotation(ret)
        else blk: {
            const void_type = try self.allocator.create(Type);
            void_type.* = .Void;
            break :blk void_type;
        };
        return Type{ .Function = .{
            .params = param_types,
            .return_type = return_ty,
            .required_params = params.len,
        } };
    }

    /// Add a type constraint
    fn addConstraint(self: *TypeInferencer, constraint: Constraint) !void {
        try self.constraints.append(self.allocator, constraint);
    }

    /// Solve all constraints using unification
    pub fn solve(self: *TypeInferencer) !void {
        for (self.constraints.items) |constraint| {
            switch (constraint) {
                .Equality => |eq| {
                    try self.unify(eq.lhs, eq.rhs);
                },
                .TraitBound => |tb| {
                    // Check trait bounds
                    try self.checkTraitBound(tb.ty, tb.trait_name);
                },
            }
        }
    }

    /// Unify two types. On failure records a TypeMismatchDetail in `last_error`
    /// so the caller can produce a high-quality error message.
    pub fn unify(self: *TypeInferencer, t1: *Type, t2: *Type) InferenceError!void {
        const t1_resolved = try self.substitution.apply(t1, self.allocator);
        const t2_resolved = try self.substitution.apply(t2, self.allocator);

        // Same type
        if (t1_resolved == t2_resolved) return;

        // Type variable on left
        if (t1_resolved.* == .TypeVar) {
            if (try self.occursCheck(t1_resolved.TypeVar.id, t2_resolved)) {
                try self.recordMismatch(t1_resolved, t2_resolved);
                return error.InfiniteType;
            }
            try self.substitution.bind(t1_resolved.TypeVar.id, t2_resolved);
            return;
        }

        // Type variable on right
        if (t2_resolved.* == .TypeVar) {
            if (try self.occursCheck(t2_resolved.TypeVar.id, t1_resolved)) {
                try self.recordMismatch(t1_resolved, t2_resolved);
                return error.InfiniteType;
            }
            try self.substitution.bind(t2_resolved.TypeVar.id, t1_resolved);
            return;
        }

        // Both are concrete types - must match structurally
        switch (t1_resolved.*) {
            .Array => |arr1| {
                if (t2_resolved.* != .Array) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }
                try self.unify(@constCast(arr1.element_type), @constCast(t2_resolved.Array.element_type));
            },
            .Function => |func1| {
                if (t2_resolved.* != .Function) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }
                const func2 = t2_resolved.Function;

                if (func1.params.len != func2.params.len) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }

                for (func1.params, func2.params) |p1, p2| {
                    // Allocate in the inferencer arena rather than passing
                    // stack-local addresses to `unify` (which stores `*Type`
                    // directly in `Substitution.bindings`).
                    const p1_ptr = try self.allocator.create(Type);
                    p1_ptr.* = p1;
                    const p2_ptr = try self.allocator.create(Type);
                    p2_ptr.* = p2;
                    try self.unify(p1_ptr, p2_ptr);
                }

                try self.unify(@constCast(func1.return_type), @constCast(func2.return_type));
            },
            .Tuple => |tuple1| {
                if (t2_resolved.* != .Tuple) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }
                const tuple2 = t2_resolved.Tuple;

                if (tuple1.element_types.len != tuple2.element_types.len) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }

                for (tuple1.element_types, tuple2.element_types) |e1, e2| {
                    const e1_ptr = try self.allocator.create(Type);
                    e1_ptr.* = e1;
                    const e2_ptr = try self.allocator.create(Type);
                    e2_ptr.* = e2;
                    try self.unify(e1_ptr, e2_ptr);
                }
            },
            else => {
                // For primitive types, check equality
                if (!Type.equals(t1_resolved.*, t2_resolved.*)) {
                    try self.recordMismatch(t1_resolved, t2_resolved);
                    return error.TypeMismatch;
                }
            },
        }
    }

    /// Render a Type into a human-readable name for error messages.
    /// Recursive but bounded by AST depth in practice.
    fn renderType(ty: *Type, buf: *std.ArrayList(u8), allocator: std.mem.Allocator) std.mem.Allocator.Error!void {
        switch (ty.*) {
            .Int => try buf.appendSlice(allocator, "int"),
            .Float => try buf.appendSlice(allocator, "float"),
            .Bool => try buf.appendSlice(allocator, "bool"),
            .String => try buf.appendSlice(allocator, "string"),
            .Void => try buf.appendSlice(allocator, "void"),
            .TypeVar => |tv| {
                if (tv.name) |n| {
                    try buf.appendSlice(allocator, n);
                } else {
                    var num_buf: [32]u8 = undefined;
                    const formatted = std.fmt.bufPrint(&num_buf, "'t{d}", .{tv.id}) catch unreachable;
                    try buf.appendSlice(allocator, formatted);
                }
            },
            .Array => |arr| {
                try buf.appendSlice(allocator, "[");
                try renderType(@constCast(arr.element_type), buf, allocator);
                try buf.appendSlice(allocator, "]");
            },
            .Function => |func| {
                try buf.appendSlice(allocator, "fn(");
                for (func.params, 0..) |p, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    var p_copy = p;
                    try renderType(&p_copy, buf, allocator);
                }
                try buf.appendSlice(allocator, ") -> ");
                try renderType(@constCast(func.return_type), buf, allocator);
            },
            .Tuple => |t| {
                try buf.appendSlice(allocator, "(");
                for (t.element_types, 0..) |e, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    try renderType(@constCast(&e), buf, allocator);
                }
                try buf.appendSlice(allocator, ")");
            },
            else => try buf.appendSlice(allocator, @tagName(ty.*)),
        }
    }

    /// Check if a type variable occurs in a type (prevents infinite types)
    fn occursCheck(self: *TypeInferencer, var_id: usize, ty: *Type) InferenceError!bool {
        const resolved = try self.substitution.apply(ty, self.allocator);

        if (resolved.* == .TypeVar and resolved.TypeVar.id == var_id) {
            return true;
        }

        switch (resolved.*) {
            .Array => |arr| return try self.occursCheck(var_id, @constCast(arr.element_type)),
            .Function => |func| {
                for (func.params) |param| {
                    var param_copy = param;
                    if (try self.occursCheck(var_id, &param_copy)) return true;
                }
                return try self.occursCheck(var_id, @constCast(func.return_type));
            },
            .Tuple => |tuple| {
                for (tuple.element_types) |elem| {
                    var elem_copy = elem;
                    if (try self.occursCheck(var_id, &elem_copy)) return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// Check if a type satisfies a trait bound
    fn checkTraitBound(self: *TypeInferencer, ty: *Type, trait_name: []const u8) !void {
        // Resolve type variables through the current substitution before
        // checking trait satisfaction.
        const resolved_ty = try self.substitution.apply(ty, self.allocator);

        // Check built-in trait implementations
        switch (resolved_ty.*) {
            .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128 => {
                // Integer types implement Copy, Clone, Eq, Ord, Debug
                const builtin_traits = &[_][]const u8{ "Copy", "Clone", "Eq", "Ord", "Debug", "Display" };
                for (builtin_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .F32, .F64 => {
                // Float types implement Copy, Clone, Debug (but not Eq/Ord)
                const builtin_traits = &[_][]const u8{ "Copy", "Clone", "Debug", "Display" };
                for (builtin_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .Bool => {
                // Bool implements Copy, Clone, Eq, Ord, Debug
                const builtin_traits = &[_][]const u8{ "Copy", "Clone", "Eq", "Ord", "Debug", "Display" };
                for (builtin_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .String => {
                // String implements Clone, Eq, Ord, Debug (but not Copy)
                const builtin_traits = &[_][]const u8{ "Clone", "Eq", "Ord", "Debug", "Display" };
                for (builtin_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .TypeVar => {
                // Type variable - constraint will be checked when resolved
                return;
            },
            .Array => {
                // Arrays implement Clone, Debug, Eq (if element type does)
                const arr_traits = &[_][]const u8{ "Clone", "Debug", "Display" };
                for (arr_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .Tuple => {
                // Tuples implement Clone, Debug, Eq (if all element types do)
                const tuple_traits = &[_][]const u8{ "Clone", "Debug", "Eq" };
                for (tuple_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .Optional => {
                // Optional implements Clone, Debug
                const opt_traits = &[_][]const u8{ "Clone", "Debug" };
                for (opt_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
            },
            .Struct => |s| {
                // Check if the struct has an explicit trait implementation registered.
                // Struct names that match common patterns (e.g. "Iterator") get defaults.
                const struct_default_traits = &[_][]const u8{ "Debug" };
                for (struct_default_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
                // If a struct name itself matches the trait, it trivially satisfies it
                // (this covers `impl Display for MyType` style registrations).
                if (std.mem.eql(u8, s.name, trait_name)) return;
            },
            .Enum => |e| {
                // Enums implement Copy, Clone, Eq, Debug by default
                const enum_traits = &[_][]const u8{ "Copy", "Clone", "Eq", "Debug", "Display" };
                for (enum_traits) |builtin| {
                    if (std.mem.eql(u8, trait_name, builtin)) return;
                }
                if (std.mem.eql(u8, e.name, trait_name)) return;
            },
            else => {
                // Unknown types — not satisfied; fall through to error.
            },
        }

        // Trait not implemented - return error
        return error.TraitNotImplemented;
    }

    /// Instantiate a type scheme with fresh type variables
    fn instantiate(self: *TypeInferencer, scheme: *TypeScheme) !*Type {
        if (scheme.forall.len == 0) {
            // No quantified variables, return the type as-is
            const result = try self.allocator.create(Type);
            result.* = scheme.ty.*;
            return result;
        }

        // Create substitution for quantified variables
        var subst = Substitution.init(self.allocator);
        defer subst.deinit();

        for (scheme.forall) |var_id| {
            const fresh = try self.freshTypeVar();
            try subst.bind(var_id, fresh);
        }

        return try subst.apply(scheme.ty, self.allocator);
    }

    /// Generalize a type into a type scheme (let-polymorphism)
    pub fn generalize(self: *TypeInferencer, ty: *Type) !*TypeScheme {
        var free_vars = try self.freeTypeVars(ty);
        defer free_vars.deinit(self.allocator);

        const scheme = try self.backing_allocator.create(TypeScheme);
        errdefer self.backing_allocator.destroy(scheme);
        scheme.* = .{
            .forall = try self.backing_allocator.dupe(usize, free_vars.items),
            .ty = ty,
        };

        return scheme;
    }

    /// Find all free type variables in a type
    fn freeTypeVars(self: *TypeInferencer, ty: *Type) InferenceError!std.ArrayList(usize) {
        var vars = std.ArrayList(usize).empty;
        const resolved = try self.substitution.apply(ty, self.allocator);

        switch (resolved.*) {
            .TypeVar => |tv| {
                try self.appendUniqueTypeVars(&vars, &.{tv.id});
            },
            .Array => |arr| {
                var elem_vars = try self.freeTypeVars(@constCast(arr.element_type));
                defer elem_vars.deinit(self.allocator);
                try self.appendUniqueTypeVars(&vars, elem_vars.items);
            },
            .Function => |func| {
                for (func.params) |param| {
                    var param_copy = param;
                    var param_vars = try self.freeTypeVars(&param_copy);
                    defer param_vars.deinit(self.allocator);
                    try self.appendUniqueTypeVars(&vars, param_vars.items);
                }
                var ret_vars = try self.freeTypeVars(@constCast(func.return_type));
                defer ret_vars.deinit(self.allocator);
                try self.appendUniqueTypeVars(&vars, ret_vars.items);
            },
            .Tuple => |tuple| {
                for (tuple.element_types) |elem| {
                    var elem_copy = elem;
                    var elem_vars = try self.freeTypeVars(&elem_copy);
                    defer elem_vars.deinit(self.allocator);
                    try self.appendUniqueTypeVars(&vars, elem_vars.items);
                }
            },
            else => {},
        }

        return vars;
    }

    fn appendUniqueTypeVars(self: *TypeInferencer, vars: *std.ArrayList(usize), additions: []const usize) std.mem.Allocator.Error!void {
        for (additions) |id| {
            if (std.mem.indexOfScalar(usize, vars.items, id) == null) {
                try vars.append(self.allocator, id);
            }
        }
    }

    /// Apply the current substitution to get the final type
    pub fn applySubstitution(self: *TypeInferencer, ty: *Type) !*Type {
        return try self.substitution.apply(ty, self.allocator);
    }
};

/// Type variable (used during inference)
pub const TypeVar = struct {
    id: usize,
    name: ?[]const u8,
};

/// Type scheme for let-polymorphism (∀a. type)
pub const TypeScheme = struct {
    /// Quantified type variables
    forall: []const usize,
    /// The type with free variables
    ty: *Type,

    pub fn deinit(self: *TypeScheme, allocator: std.mem.Allocator) void {
        allocator.free(self.forall);
    }
};

/// Type constraint for unification
pub const Constraint = union(enum) {
    /// Two types must be equal
    Equality: struct {
        lhs: *Type,
        rhs: *Type,
    },
    /// Type must implement a trait
    TraitBound: struct {
        ty: *Type,
        trait_name: []const u8,
    },
};

/// Substitution mapping type variables to types
pub const Substitution = struct {
    bindings: std.AutoHashMap(usize, *Type),

    pub fn init(allocator: std.mem.Allocator) Substitution {
        return .{
            .bindings = std.AutoHashMap(usize, *Type).init(allocator),
        };
    }

    pub fn deinit(self: *Substitution) void {
        self.bindings.deinit();
    }

    /// Bind a type variable to a type
    pub fn bind(self: *Substitution, var_id: usize, ty: *Type) !void {
        try self.bindings.put(var_id, ty);
    }

    /// Apply substitution to a type
    pub fn apply(self: *Substitution, ty: *Type, allocator: std.mem.Allocator) std.mem.Allocator.Error!*Type {
        switch (ty.*) {
            .TypeVar => |tv| {
                if (self.bindings.get(tv.id)) |bound_ty| {
                    // Recursively apply to handle transitive bindings
                    return try self.apply(bound_ty, allocator);
                }
                return ty;
            },
            .Array => |arr| {
                const elem_ty = try self.apply(@constCast(arr.element_type), allocator);
                if (elem_ty == arr.element_type) return ty;

                const result = try allocator.create(Type);
                result.* = Type{ .Array = .{ .element_type = elem_ty } };
                return result;
            },
            .Function => |func| {
                var params = std.ArrayList(Type).empty;
                defer params.deinit(allocator);

                for (func.params) |param| {
                    const param_ptr = try allocator.create(Type);
                    param_ptr.* = param;
                    const param_ty = try self.apply(param_ptr, allocator);
                    try params.append(allocator, param_ty.*);
                }

                const ret_ty = try self.apply(@constCast(func.return_type), allocator);

                const result = try allocator.create(Type);
                result.* = Type{ .Function = .{
                    .params = try params.toOwnedSlice(allocator),
                    .return_type = ret_ty,
                } };
                return result;
            },
            .Tuple => |tuple| {
                var elems = std.ArrayList(Type).empty;
                defer elems.deinit(allocator);

                for (tuple.element_types) |elem| {
                    const elem_ty = try self.apply(@constCast(&elem), allocator);
                    try elems.append(allocator, elem_ty.*);
                }

                const result = try allocator.create(Type);
                result.* = Type{ .Tuple = .{
                    .element_types = try elems.toOwnedSlice(allocator),
                } };
                return result;
            },
            else => return ty,
        }
    }
};

// =================================================================================
//                       MISMATCH-DETAIL TESTS
// =================================================================================
//
// These exercise the new TypeMismatchDetail bookkeeping in TypeInferencer:
// recordMismatch must capture rendered type names, takeLastError must transfer
// ownership cleanly, and the suggestion heuristics must fire on the cases the
// user is most likely to hit (int↔float, bool from numeric).

test "type inference: mismatch records expected and found names" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    var int_ty: Type = .Int;
    var str_ty: Type = .String;

    try std.testing.expectError(error.TypeMismatch, inferencer.unify(&int_ty, &str_ty));

    const detail = inferencer.takeLastError() orelse {
        try std.testing.expect(false);
        return;
    };
    var owned = detail;
    defer owned.deinit(allocator);

    try std.testing.expectEqualStrings("int", owned.expected_repr);
    try std.testing.expectEqualStrings("string", owned.found_repr);
}

test "type inference: takeLastError transfers ownership" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    var a: Type = .Int;
    var b: Type = .Bool;
    try std.testing.expectError(error.TypeMismatch, inferencer.unify(&a, &b));

    // First take should succeed, second should be null.
    var first = inferencer.takeLastError();
    try std.testing.expect(first != null);
    if (first) |*d| d.deinit(allocator);
    try std.testing.expectEqual(@as(?TypeMismatchDetail, null), inferencer.takeLastError());
}

test "type inference: int↔float mismatch suggests cast" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    var i: Type = .Int;
    var f: Type = .Float;
    try std.testing.expectError(error.TypeMismatch, inferencer.unify(&i, &f));

    var detail = inferencer.takeLastError() orelse return error.TestExpectedEqual;
    defer detail.deinit(allocator);

    try std.testing.expect(detail.suggestion != null);
    if (detail.suggestion) |s| {
        try std.testing.expect(std.mem.indexOf(u8, s, "float") != null);
    }
}

test "type inference: bool from int suggests explicit comparison" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    var b: Type = .Bool;
    var i: Type = .Int;
    try std.testing.expectError(error.TypeMismatch, inferencer.unify(&b, &i));

    var detail = inferencer.takeLastError() orelse return error.TestExpectedEqual;
    defer detail.deinit(allocator);

    try std.testing.expect(detail.suggestion != null);
    if (detail.suggestion) |s| {
        try std.testing.expect(std.mem.indexOf(u8, s, "x != 0") != null);
    }
}

test "type inference: setExpectedOrigin propagates through to error" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    inferencer.setExpectedOrigin("variable annotation `let x: int`");

    var i: Type = .Int;
    var s: Type = .String;
    try std.testing.expectError(error.TypeMismatch, inferencer.unify(&i, &s));

    var detail = inferencer.takeLastError() orelse return error.TestExpectedEqual;
    defer detail.deinit(allocator);

    try std.testing.expectEqualStrings("variable annotation `let x: int`", detail.origin);
}

test "type inference: matching primitives don't create errors" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    var a: Type = .Int;
    var b: Type = .Int;
    try inferencer.unify(&a, &b);

    try std.testing.expectEqual(@as(?TypeMismatchDetail, null), inferencer.last_error);
}

test "type inference: levenshtein distance" {
    try std.testing.expectEqual(@as(usize, 0), TypeInferencer.levenshtein("foo", "foo"));
    try std.testing.expectEqual(@as(usize, 1), TypeInferencer.levenshtein("foo", "foa"));
    try std.testing.expectEqual(@as(usize, 1), TypeInferencer.levenshtein("foo", "foos"));
    // Classic reference: kitten -> sitting is 3 edits
    // (k->s, e->i, +g).
    try std.testing.expectEqual(@as(usize, 3), TypeInferencer.levenshtein("kitten", "sitting"));
    // Empty string edge cases.
    try std.testing.expectEqual(@as(usize, 3), TypeInferencer.levenshtein("", "abc"));
    try std.testing.expectEqual(@as(usize, 3), TypeInferencer.levenshtein("abc", ""));
}

test "type inference: did-you-mean suggests the closest identifier" {
    const allocator = std.testing.allocator;
    var inferencer = try TypeInferencer.init(allocator);
    defer inferencer.deinit();

    // Seed the type environment with a handful of valid names.
    const names = [_][]const u8{ "counter", "length", "visible" };
    for (names) |name| {
        const ty = try inferencer.allocator.create(Type);
        ty.* = .Int;
        const scheme = try allocator.create(TypeScheme);
        scheme.* = .{ .forall = &.{}, .ty = ty };
        try inferencer.type_env.put(name, scheme);
    }

    // "lenght" is one transposition away from "length".
    const got = inferencer.findClosestIdentifier("lenght");
    try std.testing.expect(got != null);
    try std.testing.expectEqualStrings("length", got.?);

    // "xyzqrs" is too far from anything; expect no suggestion.
    try std.testing.expectEqual(@as(?[]const u8, null), inferencer.findClosestIdentifier("xyzqrs"));
}
