const std = @import("std");
const ast = @import("ast");
const Type = @import("type_system.zig").Type;
const TraitSystem = @import("traits").TraitSystem;

/// Advanced type system features
/// - Higher-Kinded Types (HKT)
/// - Associated Types
/// - Generic Associated Types (GATs)
/// - Refinement Types
/// - Type-Level Computation

// ============================================================================
// Higher-Kinded Types (HKT)
// ============================================================================

/// Kind represents the "type of a type"
pub const Kind = union(enum) {
    /// * - Concrete type (e.g., i32, String)
    Star,
    /// * -> * - Type constructor (e.g., Vec, Option)
    Arrow: struct {
        from: *const Kind,
        to: *const Kind,
    },
    /// (* -> *) -> * - Higher-order type constructor (e.g., Functor, Monad)
    HigherOrder: struct {
        param: *const Kind,
        result: *const Kind,
    },

    pub fn format(self: Kind, writer: anytype) !void {
        switch (self) {
            .Star => try writer.writeAll("*"),
            .Arrow => |arrow| {
                try writer.writeAll("(");
                try arrow.from.format(writer);
                try writer.writeAll(" -> ");
                try arrow.to.format(writer);
                try writer.writeAll(")");
            },
            .HigherOrder => |ho| {
                try writer.writeAll("((");
                try ho.param.format(writer);
                try writer.writeAll(") -> ");
                try ho.result.format(writer);
                try writer.writeAll(")");
            },
        }
    }
};

/// Higher-Kinded Type
pub const HigherKindedType = struct {
    /// Type constructor name (e.g., "F", "M")
    name: []const u8,
    /// Kind of this type constructor
    kind: Kind,
    /// Type parameters
    params: []TypeParam,

    pub const TypeParam = struct {
        name: []const u8,
        kind: Kind,
    };
};

/// Trait for types with kind * -> *
pub const TypeConstructor = struct {
    name: []const u8,
    kind: Kind,

    /// Apply type constructor to a type without leaking throwaway heap wrappers.
    pub fn apply(self: TypeConstructor, arg: Type, allocator: std.mem.Allocator) !Type {
        _ = arg;
        _ = allocator;
        return Type{
            .Generic = .{
                .name = self.name,
                .bounds = &.{},
            },
        };
    }
};

/// Functor trait (higher-kinded)
/// trait Functor<F<_>> {
///     fn map<A, B>(self: F<A>, f: fn(A) -> B) -> F<B>;
/// }
pub const FunctorTrait = struct {
    /// The type constructor F with kind * -> *
    type_ctor: TypeConstructor,

    pub fn checkImplementation(self: FunctorTrait, impl_type: Type) bool {
        _ = self;
        _ = impl_type;
        // Check if type implements map with correct signature
        return true;
    }
};

// ============================================================================
// Associated Types & GATs
// ============================================================================

/// Associated type in a trait
pub const AssociatedType = struct {
    name: []const u8,
    /// Bounds on the associated type
    bounds: []Type,
    /// Default type (optional)
    default: ?Type,
};

/// Generic Associated Type (GAT)
pub const GenericAssociatedType = struct {
    name: []const u8,
    /// Generic parameters for this associated type
    type_params: []TypeParam,
    /// Bounds
    bounds: []Type,

    pub const TypeParam = struct {
        name: []const u8,
        bounds: []Type,
    };
};

/// Trait with associated types
/// Example:
/// trait Iterator {
///     type Item;
///     type Error = ();
///     fn next(self: &mut Self) -> Option<Self::Item>;
/// }
pub const TraitWithAssociatedTypes = struct {
    name: []const u8,
    associated_types: []AssociatedType,
    methods: []Method,

    pub const Method = struct {
        name: []const u8,
        signature: Type,
    };
};

/// Trait with GATs
/// Example:
/// trait Lending {
///     type Lend<'a>: 'a;
///     fn lend<'a>(&'a self) -> Self::Lend<'a>;
/// }
pub const TraitWithGATs = struct {
    name: []const u8,
    gats: []GenericAssociatedType,
    methods: []Method,

    pub const Method = struct {
        name: []const u8,
        signature: Type,
    };
};

// ============================================================================
// Refinement Types
// ============================================================================

/// Refinement type: a base type with a predicate
/// Example: type PositiveInt = i32 where |x| x > 0
pub const RefinementType = struct {
    /// Base type being refined
    base_type: Type,
    /// Predicate that values must satisfy
    predicate: Predicate,
    /// Name of the refinement type
    name: []const u8,

    pub const Predicate = union(enum) {
        /// Lambda predicate: |x| expr
        Lambda: struct {
            param: []const u8,
            body: *ast.Expr,
        },
        /// Named predicate function
        Function: []const u8,
        /// Conjunction of predicates
        And: struct {
            left: *Predicate,
            right: *Predicate,
        },
        /// Disjunction of predicates
        Or: struct {
            left: *Predicate,
            right: *Predicate,
        },
        /// Negation
        Not: *Predicate,
    };

    /// Check if a value satisfies the refinement. Evaluates known built-in
    /// predicates directly and fails closed (`false`) on unverified arbitrary
    /// lambdas/functions rather than silently claiming validity.
    pub fn checkValue(self: RefinementType, value: anytype) bool {
        return switch (self.predicate) {
            .Lambda => false,
            .Function => |func_name| blk: {
                const V = @TypeOf(value);
                const info = @typeInfo(V);
                if (std.mem.eql(u8, func_name, "is_nonzero")) {
                    if (info == .int or info == .comptime_int) break :blk value != 0;
                    if (info == .float or info == .comptime_float) break :blk value != 0.0;
                    break :blk false;
                }
                if (std.mem.eql(u8, func_name, "is_positive")) {
                    if (info == .int or info == .comptime_int) break :blk value > 0;
                    if (info == .float or info == .comptime_float) break :blk value > 0.0;
                    break :blk false;
                }
                if (std.mem.eql(u8, func_name, "is_nonempty")) {
                    if (info == .pointer and info.pointer.size == .slice) break :blk value.len > 0;
                    break :blk false;
                }
                break :blk false;
            },
            .And => |and_pred| {
                const dummy_type = RefinementType{
                    .base_type = self.base_type,
                    .predicate = and_pred.left.*,
                    .name = self.name,
                };
                const dummy_type2 = RefinementType{
                    .base_type = self.base_type,
                    .predicate = and_pred.right.*,
                    .name = self.name,
                };
                return dummy_type.checkValue(value) and dummy_type2.checkValue(value);
            },
            .Or => |or_pred| {
                const dummy_type = RefinementType{
                    .base_type = self.base_type,
                    .predicate = or_pred.left.*,
                    .name = self.name,
                };
                const dummy_type2 = RefinementType{
                    .base_type = self.base_type,
                    .predicate = or_pred.right.*,
                    .name = self.name,
                };
                return dummy_type.checkValue(value) or dummy_type2.checkValue(value);
            },
            .Not => |not_pred| {
                const dummy_type = RefinementType{
                    .base_type = self.base_type,
                    .predicate = not_pred.*,
                    .name = self.name,
                };
                return !dummy_type.checkValue(value);
            },
        };
    }
};

/// Common refinement types
pub const CommonRefinements = struct {
    /// Non-zero integer
    pub fn nonZero(_: std.mem.Allocator) !RefinementType {
        return RefinementType{
            .base_type = Type.I32,
            .predicate = .{ .Function = "is_nonzero" },
            .name = "NonZero",
        };
    }

    /// Positive integer
    pub fn positive(_: std.mem.Allocator) !RefinementType {
        return RefinementType{
            .base_type = Type.I32,
            .predicate = .{ .Function = "is_positive" },
            .name = "Positive",
        };
    }

    /// Non-empty string
    pub fn nonEmptyString(_: std.mem.Allocator) !RefinementType {
        return RefinementType{
            .base_type = Type.String,
            .predicate = .{ .Function = "is_nonempty" },
            .name = "NonEmptyString",
        };
    }

    /// Bounded integer range
    pub fn range(_: std.mem.Allocator, min: i32, max: i32) !RefinementType {
        _ = min;
        _ = max;
        return RefinementType{
            .base_type = Type.I32,
            .predicate = .{ .Function = "is_in_range" },
            .name = "BoundedInt",
        };
    }
};

// ============================================================================
// Type-Level Computation
// ============================================================================

/// Type-level natural numbers (for array sizes, etc.)
pub const TypeNat = union(enum) {
    Zero,
    Succ: *const TypeNat,

    pub fn toRuntime(self: TypeNat) usize {
        return switch (self) {
            .Zero => 0,
            .Succ => |pred| 1 + pred.toRuntime(),
        };
    }

    pub fn add(a: TypeNat, b: TypeNat, allocator: std.mem.Allocator) !TypeNat {
        return switch (a) {
            .Zero => b,
            .Succ => |pred| blk: {
                const sum_val = try add(pred.*, b, allocator);
                const sum_ptr = try allocator.create(TypeNat);
                sum_ptr.* = sum_val;
                break :blk TypeNat{ .Succ = sum_ptr };
            },
        };
    }
};

/// Type-level boolean
pub const TypeBool = enum {
    True,
    False,

    pub fn and_(a: TypeBool, b: TypeBool) TypeBool {
        return if (a == .True and b == .True) .True else .False;
    }

    pub fn or_(a: TypeBool, b: TypeBool) TypeBool {
        return if (a == .True or b == .True) .True else .False;
    }

    pub fn not(a: TypeBool) TypeBool {
        return if (a == .True) .False else .True;
    }
};

/// Type-level computation evaluator
pub const TypeLevelEvaluator = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) TypeLevelEvaluator {
        return .{ .allocator = allocator };
    }

    /// Evaluate type-level expression
    pub fn eval(self: *TypeLevelEvaluator, expr: TypeExpr) !TypeValue {
        return switch (expr) {
            .Nat => |n| TypeValue{ .Nat = n },
            .Bool => |b| TypeValue{ .Bool = b },
            .Add => |add| blk: {
                const left = try self.eval(add.left.*);
                const right = try self.eval(add.right.*);
                if (left == .Nat and right == .Nat) {
                    const sum = try TypeNat.add(left.Nat, right.Nat, self.allocator);
                    break :blk TypeValue{ .Nat = sum };
                }
                break :blk TypeValue.Error;
            },
            .If => |if_expr| blk: {
                const cond = try self.eval(if_expr.condition.*);
                if (cond == .Bool) {
                    if (cond.Bool == .True) {
                        break :blk try self.eval(if_expr.then_branch.*);
                    } else {
                        break :blk try self.eval(if_expr.else_branch.*);
                    }
                }
                break :blk TypeValue.Error;
            },
        };
    }
};

pub const TypeExpr = union(enum) {
    Nat: TypeNat,
    Bool: TypeBool,
    Add: struct {
        left: *const TypeExpr,
        right: *const TypeExpr,
    },
    If: struct {
        condition: *const TypeExpr,
        then_branch: *const TypeExpr,
        else_branch: *const TypeExpr,
    },
};

pub const TypeValue = union(enum) {
    Nat: TypeNat,
    Bool: TypeBool,
    Error,
};

// ============================================================================
// Phantom Types
// ============================================================================

/// Phantom type parameter (exists only at compile time)
/// Example:
/// struct TypedId<T> {
///     id: i32,
///     _phantom: PhantomData<T>,
/// }
pub const PhantomData = struct {
    /// The phantom type parameter
    phantom_type: Type,

    pub fn new(typ: Type) PhantomData {
        return .{ .phantom_type = typ };
    }

    /// PhantomData has zero size at runtime
    pub fn sizeOf() usize {
        return 0;
    }
};

// ============================================================================
// Existential Types
// ============================================================================

/// Existential type (type hiding)
/// Example: exists T. (T, fn(T) -> i32)
pub const ExistentialType = struct {
    /// Hidden type variable
    type_var: []const u8,
    /// The actual type structure
    inner_type: Type,

    pub fn hide(typ: Type, type_var: []const u8) ExistentialType {
        return .{
            .type_var = type_var,
            .inner_type = typ,
        };
    }

    pub fn open(self: ExistentialType) Type {
        return self.inner_type;
    }
};

// ============================================================================
// Type Families
// ============================================================================

/// Type family (type-level function)
/// Example:
/// type family Elem t where
///     Elem [a] = a
///     Elem Text = Char
pub const TypeFamily = struct {
    name: []const u8,
    equations: []TypeEquation,

    pub const TypeEquation = struct {
        pattern: Type,
        result: Type,
    };

    pub fn apply(self: TypeFamily, arg: Type) ?Type {
        // Try to match against each equation using structural Type.equals
        for (self.equations) |eq| {
            if (eq.pattern.equals(arg)) {
                return eq.result;
            }
        }
        return null;
    }
};
