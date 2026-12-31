const std = @import("std");
const Io = std.Io;
const ast = @import("ast");
const parser_mod = @import("parser");
const Parser = parser_mod.Parser;
const ModuleResolver = parser_mod.ModuleResolver;
const Lexer = @import("lexer").Lexer;
const diagnostics = @import("diagnostics");
const traits_mod = @import("traits");
const TraitSystem = traits_mod.TraitSystem;
const trait_checker = @import("trait_checker.zig");
pub const TraitChecker = trait_checker.TraitChecker;
const comptime_mod = @import("comptime");
const ComptimeIntegration = comptime_mod.integration.ComptimeIntegration;
const ComptimeValueStore = comptime_mod.integration.ComptimeValueStore;
const ownership = @import("ownership.zig");
pub const OwnershipTracker = ownership.OwnershipTracker;
pub const OwnershipState = ownership.OwnershipState;
const null_safety = @import("null_safety.zig");
const bounds_checking = @import("bounds_checking.zig");
const overflow_detection = @import("overflow_detection.zig");
const drop_safety = @import("drop_safety.zig");
const pattern_checker = @import("pattern_checker.zig");
const ts_diagnostics = @import("ts_diagnostics");
const d_ts = @import("d_ts");
pub const PatternChecker = pattern_checker.PatternChecker;
pub const PatternMatcher = pattern_checker.PatternMatcher;
const error_handling = @import("error_handling.zig");
pub const ErrorHandler = error_handling.ErrorHandler;
pub const ErrorConversion = error_handling.ErrorConversion;
pub const ResultUtils = error_handling.ResultUtils;
const generics_mod = @import("generics.zig");
pub const GenericHandler = generics_mod.GenericHandler;
pub const TypeParameter = generics_mod.TypeParameter;
pub const GenericUtils = generics_mod.GenericUtils;
const ts_types = @import("typescript_types.zig");
pub const IntersectionType = ts_types.IntersectionType;
pub const ConditionalType = ts_types.ConditionalType;
pub const MappedType = ts_types.MappedType;
pub const KeyofType = ts_types.KeyofType;
pub const TypeofType = ts_types.TypeofType;
pub const InferType = ts_types.InferType;
pub const LiteralType = ts_types.LiteralType;
pub const TemplateLiteralType = ts_types.TemplateLiteralType;
pub const UtilityTypes = ts_types.UtilityTypes;
pub const TypeInterner = ts_types.TypeInterner;
// New advanced types
pub const IndexAccessType = ts_types.IndexAccessType;
pub const BrandedType = ts_types.BrandedType;
pub const OpaqueType = ts_types.OpaqueType;
pub const StringManipulationType = ts_types.StringManipulationType;
pub const Variance = ts_types.Variance;
pub const VariantTypeParam = ts_types.VariantTypeParam;
pub const TypeGuard = ts_types.TypeGuard;
pub const TypePredicate = ts_types.TypePredicate;
pub const RecursiveTypeAlias = ts_types.RecursiveTypeAlias;
pub const checkVariance = ts_types.checkVariance;

fn typeIsSubtype(from: *const Type, to: *const Type) bool {
    return from.*.isSubtype(to.*);
}

/// Home's static type system with support for advanced features.
///
/// The Type union represents all possible types in the Home language, including:
/// - Primitive types (Int, Float, Bool, String, Void)
/// - Composite types (Array, Tuple, Struct, Enum, Union)
/// - Function types with parameter and return types
/// - Advanced types (Generics, Result/Either, Optional, References)
///
/// Type System Features:
/// - Static type checking with inference
/// - Algebraic data types (enums/tagged unions)
/// - Generic/parametric polymorphism
/// - Result types for error handling (Result<T, E>)
/// - Optional types for null safety (T?)
/// - Reference types for ownership tracking (&T, &mut T)
///
/// The type system integrates with the ownership checker to ensure
/// memory safety without garbage collection.
///
/// Example types:
/// - `[i32]` - Array of integers (ArrayType)
/// - `fn(i32, i32) -> i32` - Function type (FunctionType)
/// - `Result<T, E>` - Result type for error handling
/// - `T?` - Optional type (Optional)
/// - `&T` - Immutable reference (Reference)
/// - `&mut T` - Mutable reference (MutableReference)
pub const Type = union(enum) {
    /// Type variable for type inference (e.g., 'a, 'b)
    TypeVar: TypeVarInfo,
    /// Default integer type (alias for I64)
    Int,
    /// Specific integer types
    I8,
    I16,
    I32,
    I64,
    I128,
    U8,
    U16,
    U32,
    U64,
    U128,
    /// Default float type (alias for F64)
    Float,
    /// Specific float types
    F32,
    F64,
    /// Boolean true/false value
    Bool,
    /// UTF-8 encoded string
    String,
    /// Unit/void type (no value)
    Void,
    /// Bottom type (uninhabited) - represents impossible values
    /// Used for functions that never return, exhaustive pattern matching
    Never,
    /// Top type - represents unknown/any type that requires checking
    /// Safer than a raw "any" - forces explicit narrowing before use
    Unknown,
    /// Homogeneous array type: [T]
    Array: ArrayType,
    /// Key-value map type: Map<K, V>
    Map: MapType,
    /// Function type with parameters and return type
    Function: FunctionType,
    /// Product type with named fields
    Struct: StructType,
    /// Sum type with variants (algebraic data type)
    Enum: EnumType,
    /// Generic/parametric type with bounds
    Generic: GenericType,
    /// Pending result of an async function call: Future<T>
    Future: *const Type,
    /// Result type for error handling: Result<T, E>
    Result: ResultType,
    /// Product type with positional fields: (T1, T2, ...)
    Tuple: TupleType,
    /// Tagged union with variants
    Union: UnionType,
    /// Optional type for null safety: T?
    Optional: *const Type,
    /// Immutable borrowed reference: &T
    Reference: *const Type,
    /// Mutable borrowed reference: &mut T
    MutableReference: *const Type,

    // === TypeScript-like Advanced Types ===

    /// Intersection type: A & B (must satisfy ALL types)
    Intersection: IntersectionTypeInfo,
    /// Conditional type: T extends U ? X : Y
    Conditional: ConditionalTypeInfo,
    /// Mapped type: { [K in keyof T]: V }
    Mapped: MappedTypeInfo,
    /// keyof operator: keyof T (union of property keys)
    Keyof: *const Type,
    /// typeof operator: typeof expr
    Typeof: TypeofInfo,
    /// infer keyword for conditional type extraction
    Infer: InferInfo,
    /// Literal type: exact value types ("hello", 42, true)
    Literal: LiteralTypeInfo,
    /// Template literal type: `${string}_${number}`
    TemplateLiteral: TemplateLiteralInfo,
    /// Branded/nominal type: Brand<T, "name">
    Branded: BrandedTypeInfo,
    /// Index access type: T[K]
    IndexAccess: IndexAccessTypeInfo,

    /// Type variable information for type inference
    pub const TypeVarInfo = struct {
        /// Unique identifier for this type variable
        id: usize,
        /// Optional name for debugging (e.g., "T", "a")
        name: ?[]const u8,
    };

    /// Homogeneous array type.
    ///
    /// Represents an array where all elements have the same type.
    /// Arrays in Home are dynamically sized at runtime.
    ///
    /// Example: `[i32]` is an array of integers
    pub const ArrayType = struct {
        /// Type of elements in the array
        element_type: *const Type,
    };

    /// Key-value map type (hash map/dictionary).
    ///
    /// Represents a hash map where keys map to values.
    /// Both key and value types are homogeneous.
    ///
    /// Examples:
    /// - `Map<string, i32>` is a map from strings to integers
    /// - `HashMap<i32, string>` is a map from integers to strings
    pub const MapType = struct {
        /// Type of keys in the map
        key_type: *const Type,
        /// Type of values in the map
        value_type: *const Type,
    };

    /// Function type with parameters and return type.
    ///
    /// Represents first-class function values, including closures
    /// and function pointers. Used for type checking function calls,
    /// higher-order functions, and callbacks.
    ///
    /// Example: `fn(i32, string) -> bool`
    pub const FunctionType = struct {
        /// Parameter types (ordered)
        params: []const Type,
        /// Return type (Void for procedures)
        return_type: *const Type,
        /// Number of required parameters (without default values)
        /// If null, all parameters are required (for backwards compatibility)
        required_params: ?usize = null,
        /// Calling this function crosses an unsafe boundary. Set for
        /// source-level `unsafe fn` declarations and external/FFI symbols.
        requires_unsafe: bool = false,
        /// Async calls produce `Future<return_type>`; their bodies still
        /// validate explicit returns against the unwrapped return type.
        is_async: bool = false,
    };

    /// Struct type with named fields (product type).
    ///
    /// Represents a nominal record type with named fields. Structs
    /// are nominally typed (name-based) rather than structurally typed.
    ///
    /// Example:
    /// ```home
    /// struct Point {
    ///   x: f64,
    ///   y: f64,
    /// }
    /// ```
    pub const StructType = struct {
        /// Struct type name
        name: []const u8,
        /// Field definitions
        fields: []const Field,
        /// Inline methods declared in the struct body. Their function types
        /// omit the implicit `self` receiver.
        methods: []const Field = &.{},

        /// A single field in a struct.
        pub const Field = struct {
            /// Field name
            name: []const u8,
            /// Field type
            type: Type,
            /// True if this field is `readonly` and forbids mutation after
            /// initialization. Defaults to false so existing call sites that
            /// initialize fields positionally / by-name remain compatible.
            readonly: bool = false,
            /// True if this field declares a default initializer in its struct
            /// definition and may be omitted from struct literals.
            has_default: bool = false,
        };
    };

    /// Enum type with variants (sum type/algebraic data type).
    ///
    /// Represents a tagged union where each variant can optionally
    /// carry associated data. This is the foundation for algebraic
    /// data types and pattern matching.
    ///
    /// Examples:
    /// ```home
    /// enum Option<T> {
    ///   Some(T),
    ///   None,
    /// }
    ///
    /// enum Result<T, E> {
    ///   Ok(T),
    ///   Err(E),
    /// }
    /// ```
    pub const EnumType = struct {
        /// Enum type name
        name: []const u8,
        /// Variant definitions
        variants: []const Variant,
        /// Methods defined on the enum (`enum Foo { ... fn bar(self) ... }`)
        methods: []const StructType.Field = &.{},

        /// A single variant in an enum.
        pub const Variant = struct {
            /// Variant name
            name: []const u8,
            /// Optional associated data type (null for unit variants)
            data_type: ?Type,
        };
    };

    /// Generic/parametric type with trait bounds.
    ///
    /// Represents a type parameter that can be instantiated with
    /// concrete types. Bounds specify trait requirements that
    /// the concrete type must satisfy.
    ///
    /// Example: `T: Comparable + Hashable`
    pub const GenericType = struct {
        /// Type parameter name
        name: []const u8,
        /// Trait bounds (constraints on T)
        bounds: []const Type,
    };

    /// Result type for typed error handling.
    ///
    /// Represents a computation that can either succeed with a value
    /// of type T or fail with an error of type E. This provides
    /// type-safe error handling without exceptions.
    ///
    /// Example: `Result<User, DatabaseError>`
    pub const ResultType = struct {
        /// Success value type
        ok_type: *const Type,
        /// Error value type
        err_type: *const Type,
    };

    /// Tuple type with positional fields (anonymous product type).
    ///
    /// Represents a fixed-size heterogeneous collection accessed
    /// by position rather than name. Useful for multiple return
    /// values and temporary groupings.
    ///
    /// Example: `(i32, string, bool)`
    pub const TupleType = struct {
        /// Types of tuple elements (ordered)
        element_types: []const Type,
    };

    /// Union type with variants (discriminated union).
    ///
    /// Similar to Enum but represents a structural union type.
    /// Each variant can optionally carry associated data.
    pub const UnionType = struct {
        /// Union type name
        name: []const u8,
        /// Variant definitions
        variants: []const Variant,

        /// A single variant in a union.
        pub const Variant = struct {
            /// Variant name
            name: []const u8,
            /// Optional associated data type
            data_type: ?Type,
        };
    };

    // === TypeScript-like Type Info Structs ===

    /// Intersection type info: A & B
    /// Value must satisfy ALL constituent types simultaneously.
    pub const IntersectionTypeInfo = struct {
        /// Types that must all be satisfied
        types: []const *const Type,
    };

    /// Conditional type info: T extends U ? X : Y
    /// Type-level conditional evaluation.
    pub const ConditionalTypeInfo = struct {
        /// The type being checked
        check_type: *const Type,
        /// The type to extend/compare against
        extends_type: *const Type,
        /// Result type if check passes
        true_type: *const Type,
        /// Result type if check fails
        false_type: *const Type,
    };

    /// Mapped type info: { [K in keyof T]: V }
    /// Transforms properties according to a mapping function.
    pub const MappedTypeInfo = struct {
        /// Source type to map over
        source_type: *const Type,
        /// Key variable name (e.g., "K")
        key_var: []const u8,
        /// Value type expression
        value_type: *const Type,
    };

    /// typeof operator info
    pub const TypeofInfo = struct {
        /// Expression name to extract type from
        expression_name: []const u8,
        /// Resolved type (filled during type checking)
        resolved_type: ?*const Type,
    };

    /// infer keyword info for conditional types
    pub const InferInfo = struct {
        /// Name for the inferred type variable
        name: []const u8,
        /// Optional constraint on the inferred type
        constraint: ?*const Type,
    };

    /// Literal type info for exact value types
    pub const LiteralTypeInfo = union(enum) {
        /// String literal: "hello"
        string: []const u8,
        /// Integer literal: 42
        integer: i64,
        /// Float literal: 3.14
        float: f64,
        /// Boolean literal: true/false
        boolean: bool,
        /// Null literal
        null_type,
        /// Undefined literal
        undefined_type,
    };

    /// Template literal type info: `prefix_${T}_suffix`
    pub const TemplateLiteralInfo = struct {
        /// Parts of the template
        parts: []const Part,

        pub const Part = union(enum) {
            /// Literal string part
            literal: []const u8,
            /// Type placeholder
            type_placeholder: *const Type,
        };
    };

    /// Branded/nominal type info: Brand<T, "name">
    /// Creates a distinct type from a base type for nominal safety.
    pub const BrandedTypeInfo = struct {
        /// The underlying base type
        base_type: *const Type,
        /// Unique brand identifier
        brand: []const u8,
    };

    /// Index access type info: T[K]
    /// Accesses a property type from an object/tuple using a key.
    pub const IndexAccessTypeInfo = struct {
        /// The object/tuple type to access
        object_type: *const Type,
        /// The index/key type
        index_type: *const Type,
    };

    /// Check if two types are equivalent.
    ///
    /// Performs structural equality for most types, but uses nominal
    /// equality for named types (structs, enums). Generic types are
    /// compared by name and bounds.
    ///
    /// Parameters:
    ///   - self: First type to compare
    ///   - other: Second type to compare
    ///
    /// Returns: true if types are equivalent, false otherwise
    /// Resolve default types to their concrete types.
    ///
    /// Int resolves to I64, Float resolves to F64
    pub fn resolveDefault(self: Type) Type {
        return switch (self) {
            .Int => .I64,
            .Float => .F64,
            else => self,
        };
    }

    /// Check if this is a default/alias type that needs resolution.
    pub fn isDefaultType(self: Type) bool {
        return switch (self) {
            .Int, .Float => true,
            else => false,
        };
    }

    pub fn equals(self: Type, other: Type) bool {
        const self_tag = @as(std.meta.Tag(Type), self);
        const other_tag = @as(std.meta.Tag(Type), other);
        if (self_tag != other_tag) {
            return false;
        }

        return switch (self) {
            .TypeVar => |tv1| {
                const tv2 = other.TypeVar;
                return tv1.id == tv2.id;
            },
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool, .String, .Void, .Never, .Unknown => true,
            .Array => |a1| {
                const a2 = other.Array;
                return a1.element_type.equals(a2.element_type.*);
            },
            .Map => |m1| {
                const m2 = other.Map;
                return m1.key_type.equals(m2.key_type.*) and m1.value_type.equals(m2.value_type.*);
            },
            .Function => |f1| {
                const f2 = other.Function;
                if (f1.params.len != f2.params.len or
                    f1.requires_unsafe != f2.requires_unsafe or
                    f1.is_async != f2.is_async) return false;
                for (f1.params, f2.params) |p1, p2| {
                    if (!p1.equals(p2)) return false;
                }
                return f1.return_type.equals(f2.return_type.*);
            },
            .Future => |inner| inner.equals(other.Future.*),
            .Reference => |r1| r1.equals(other.Reference.*),
            .MutableReference => |r1| r1.equals(other.MutableReference.*),
            .Struct => |s1| {
                // Nominal struct equality by name only. Structural
                // comparison over fields infinitely recurses on types
                // that contain a pointer to themselves (e.g. a linked
                // list node with `next: *Self`), which every kernel
                // data structure does.
                const s2 = other.Struct;
                return std.mem.eql(u8, s1.name, s2.name);
            },
            .Enum => |e1| {
                const e2 = other.Enum;
                return std.mem.eql(u8, e1.name, e2.name);
            },
            .Generic => |g1| {
                const g2 = other.Generic;
                if (!std.mem.eql(u8, g1.name, g2.name)) return false;
                if (g1.bounds.len != g2.bounds.len) return false;
                for (g1.bounds, g2.bounds) |b1, b2| {
                    if (!b1.equals(b2)) return false;
                }
                return true;
            },
            .Result => |r1| {
                const r2 = other.Result;
                return r1.ok_type.equals(r2.ok_type.*) and r1.err_type.equals(r2.err_type.*);
            },
            .Tuple => |t1| {
                const t2 = other.Tuple;
                if (t1.element_types.len != t2.element_types.len) return false;
                for (t1.element_types, t2.element_types) |e1, e2| {
                    if (!e1.equals(e2)) return false;
                }
                return true;
            },
            .Union => |union1| {
                const union2 = other.Union;
                return std.mem.eql(u8, union1.name, union2.name);
            },
            .Optional => |o1| o1.equals(other.Optional.*),
            // TypeScript-like types
            .Intersection => |inter1| {
                const inter2 = other.Intersection;
                if (inter1.types.len != inter2.types.len) return false;
                for (inter1.types, inter2.types) |t1, t2| {
                    if (!t1.equals(t2.*)) return false;
                }
                return true;
            },
            .Conditional => |c1| {
                const c2 = other.Conditional;
                return c1.check_type.equals(c2.check_type.*) and
                    c1.extends_type.equals(c2.extends_type.*) and
                    c1.true_type.equals(c2.true_type.*) and
                    c1.false_type.equals(c2.false_type.*);
            },
            .Mapped => |m1| {
                const m2 = other.Mapped;
                return m1.source_type.equals(m2.source_type.*) and
                    std.mem.eql(u8, m1.key_var, m2.key_var) and
                    m1.value_type.equals(m2.value_type.*);
            },
            .Keyof => |k1| k1.equals(other.Keyof.*),
            .Typeof => |t1| {
                const t2 = other.Typeof;
                return std.mem.eql(u8, t1.expression_name, t2.expression_name);
            },
            .Infer => |inf1| {
                const inf2 = other.Infer;
                return std.mem.eql(u8, inf1.name, inf2.name);
            },
            .Literal => |l1| {
                const l2 = other.Literal;
                return switch (l1) {
                    .string => |s| if (l2 == .string) std.mem.eql(u8, s, l2.string) else false,
                    .integer => |i| if (l2 == .integer) i == l2.integer else false,
                    .float => |f| if (l2 == .float) f == l2.float else false,
                    .boolean => |b| if (l2 == .boolean) b == l2.boolean else false,
                    .null_type => l2 == .null_type,
                    .undefined_type => l2 == .undefined_type,
                };
            },
            .TemplateLiteral => |tl1| {
                const tl2 = other.TemplateLiteral;
                if (tl1.parts.len != tl2.parts.len) return false;
                for (tl1.parts, tl2.parts) |p1, p2| {
                    switch (p1) {
                        .literal => |lit| {
                            if (p2 != .literal) return false;
                            if (!std.mem.eql(u8, lit, p2.literal)) return false;
                        },
                        .type_placeholder => |ty| {
                            if (p2 != .type_placeholder) return false;
                            if (!ty.equals(p2.type_placeholder.*)) return false;
                        },
                    }
                }
                return true;
            },
            .Branded => |b1| {
                const b2 = other.Branded;
                return std.mem.eql(u8, b1.brand, b2.brand) and
                    b1.base_type.equals(b2.base_type.*);
            },
            .IndexAccess => |ia1| {
                const ia2 = other.IndexAccess;
                return ia1.object_type.equals(ia2.object_type.*) and
                    ia1.index_type.equals(ia2.index_type.*);
            },
        };
    }

    /// Check if this type is a subtype of another type.
    /// Subtyping rules:
    /// - Never is a subtype of all types (bottom type)
    /// - All types are subtypes of Unknown (top type)
    /// - T is subtype of T? (Optional)
    /// - &mut T is subtype of &T (mutable ref to immutable ref)
    /// - Covariance for return types, contravariance for parameters
    /// - Structural subtyping for structs (all fields must match)
    const SubtypePair = struct {
        sub_name: []const u8,
        super_name: []const u8,
    };

    pub fn isSubtype(self: Type, supertype: Type) bool {
        var visited: [32]SubtypePair = undefined;
        return self.isSubtypeRec(supertype, &visited, 0);
    }

    fn isSubtypeRec(self: Type, supertype: Type, visited: *[32]SubtypePair, depth: usize) bool {
        // Equal types are always subtypes
        if (self.equals(supertype)) return true;

        // Never is subtype of everything (bottom type)
        if (self == .Never) return true;

        // Everything is subtype of Unknown (top type)
        if (supertype == .Unknown) return true;

        // T is subtype of T? and Sub? is subtype of Super? (covariant Optional)
        if (std.meta.activeTag(supertype) == .Optional) {
            if (std.meta.activeTag(self) == .Optional) {
                return self.Optional.isSubtypeRec(supertype.Optional.*, visited, depth);
            }
            return self.isSubtypeRec(supertype.Optional.*, visited, depth);
        }

        // Mutable reference is subtype of immutable reference. Array views
        // may widen covariantly only while the destination remains immutable;
        // a mutable destination would permit writes of the wider element type.
        if (std.meta.activeTag(self) == .MutableReference and std.meta.activeTag(supertype) == .Reference) {
            if (self.MutableReference.* == .Array and supertype.Reference.* == .Array) {
                return checkVariance(
                    VariantTypeParam.init("Element", .covariant),
                    self.MutableReference.Array.element_type,
                    supertype.Reference.Array.element_type,
                    typeIsSubtype,
                );
            }
            return self.MutableReference.isSubtypeRec(supertype.Reference.*, visited, depth);
        }

        // Immutable references are covariant. Keep the special case explicit
        // for arrays because bare Array values below are intentionally
        // invariant: only the read-only view may widen its element type.
        if (std.meta.activeTag(self) == .Reference and std.meta.activeTag(supertype) == .Reference) {
            if (self.Reference.* == .Array and supertype.Reference.* == .Array) {
                return checkVariance(
                    VariantTypeParam.init("Element", .covariant),
                    self.Reference.Array.element_type,
                    supertype.Reference.Array.element_type,
                    typeIsSubtype,
                );
            }
            return self.Reference.isSubtypeRec(supertype.Reference.*, visited, depth);
        }

        // Function subtyping (covariant return, contravariant params)
        if (std.meta.activeTag(self) == .Function and std.meta.activeTag(supertype) == .Function) {
            const f1 = self.Function;
            const f2 = supertype.Function;

            if (f1.is_async != f2.is_async) return false;

            // An unsafe callable cannot stand in for a safe callable: doing
            // so would erase the call-site obligation. A safe callable may be
            // used where the destination already requires unsafe.
            if (f1.requires_unsafe and !f2.requires_unsafe) return false;

            // Return type must be covariant (subtype)
            if (!f1.return_type.isSubtypeRec(f2.return_type.*, visited, depth)) return false;

            // Parameters must be contravariant (supertype)
            if (f1.params.len != f2.params.len) return false;
            for (f1.params, f2.params) |p1, p2| {
                // Note: contravariance - p2 must be subtype of p1
                if (!p2.isSubtypeRec(p1, visited, depth)) return false;
            }
            return true;
        }

        // Futures are covariant in their resolved value: a Future<Sub> can
        // be used where Future<Super> is expected, but never as Super itself.
        if (std.meta.activeTag(self) == .Future and std.meta.activeTag(supertype) == .Future) {
            return self.Future.isSubtypeRec(supertype.Future.*, visited, depth);
        }

        // Arrays are mutable values, so their element type is invariant.
        // Covariance is exposed only through immutable assignment contexts or
        // immutable Reference views; otherwise a widened alias could write an
        // element the original array cannot hold.
        if (std.meta.activeTag(self) == .Array and std.meta.activeTag(supertype) == .Array) {
            return checkVariance(
                VariantTypeParam.init("Element", .invariant),
                self.Array.element_type,
                supertype.Array.element_type,
                typeIsSubtype,
            );
        }

        // Struct subtyping (all fields must be subtypes, preserving readonly,
        // with cycle detection and nominal matching for empty structs).
        if (std.meta.activeTag(self) == .Struct and std.meta.activeTag(supertype) == .Struct) {
            const s1 = self.Struct;
            const s2 = supertype.Struct;

            // Empty structs are nominal marker types, never universal supertypes.
            if (s2.fields.len == 0) {
                return std.mem.eql(u8, s1.name, s2.name);
            }

            // Coinductive cycle guard for recursive structs.
            for (visited[0..depth]) |pair| {
                if (std.mem.eql(u8, pair.sub_name, s1.name) and std.mem.eql(u8, pair.super_name, s2.name)) {
                    return true;
                }
            }
            if (depth >= visited.len) {
                return std.mem.eql(u8, s1.name, s2.name);
            }
            visited[depth] = .{ .sub_name = s1.name, .super_name = s2.name };

            // Subtype struct must have at least all fields of supertype
            for (s2.fields) |super_field| {
                var found = false;
                for (s1.fields) |sub_field| {
                    if (std.mem.eql(u8, sub_field.name, super_field.name)) {
                        if (sub_field.readonly and !super_field.readonly) return false;
                        if (!sub_field.type.isSubtypeRec(super_field.type, visited, depth + 1)) return false;
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
            }
            return true;
        }

        // Handle specific subtyping rules for primitives
        return switch (self) {
            // Integer subtyping: smaller signed integers can widen to larger
            .I8 => supertype == .I16 or supertype == .I32 or supertype == .I64 or supertype == .I128 or supertype == .Int,
            .I16 => supertype == .I32 or supertype == .I64 or supertype == .I128 or supertype == .Int,
            .I32 => supertype == .I64 or supertype == .I128 or supertype == .Int,
            .I64 => supertype == .I128 or supertype == .Int,
            .Int => supertype == .I64 or supertype == .I128, // Int resolves to I64

            // Unsigned integer subtyping
            .U8 => supertype == .U16 or supertype == .U32 or supertype == .U64 or supertype == .U128,
            .U16 => supertype == .U32 or supertype == .U64 or supertype == .U128,
            .U32 => supertype == .U64 or supertype == .U128,
            .U64 => supertype == .U128,

            // Float subtyping
            .F32 => supertype == .F64 or supertype == .Float,
            .Float => supertype == .F64, // Float resolves to F64

            else => false,
        };
    }

    /// Check if a value of this type can be assigned to a variable of the target type.
    /// This is stricter than subtyping for mutable contexts.
    /// - For immutable contexts: uses subtyping rules
    /// - For mutable contexts: requires invariance (exact equality)
    pub fn isAssignable(self: Type, target: Type, mutable_context: bool) bool {
        // In mutable context, require exact equality (invariance)
        if (mutable_context) {
            return self.equals(target);
        }

        // A read-only view can widen element types covariantly. This relation
        // must not leak into isSubtype(Array, Array), which represents a
        // mutable alias and is therefore invariant.
        if (self == .Array and target == .Array) {
            return checkVariance(
                VariantTypeParam.init("Element", .covariant),
                self.Array.element_type,
                target.Array.element_type,
                typeIsSubtype,
            );
        }

        // In immutable context, use subtyping
        return self.isSubtype(target);
    }

    /// Check if this type can be coerced to another type.
    /// Coercion is implicit conversion that may involve computation.
    pub fn canCoerceTo(self: Type, target: Type) bool {
        // Subtype relationship allows coercion
        if (self.isSubtype(target)) return true;

        // Additional coercion rules
        return switch (self) {
            // Integer literals can coerce to any integer type
            .Literal => |lit| {
                if (lit == .integer) {
                    return switch (target) {
                        .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128 => true,
                        else => false,
                    };
                }
                if (lit == .float) {
                    return target == .Float or target == .F32 or target == .F64;
                }
                if (lit == .string) {
                    return target == .String;
                }
                if (lit == .boolean) {
                    return target == .Bool;
                }
                return false;
            },
            else => false,
        };
    }

    pub fn format(self: Type, comptime fmt: []const u8, options: anytype, writer: anytype) !void {
        _ = fmt;
        _ = options;
        switch (self) {
            .Int => try writer.writeAll("int"),
            .I8 => try writer.writeAll("i8"),
            .I16 => try writer.writeAll("i16"),
            .I32 => try writer.writeAll("i32"),
            .I64 => try writer.writeAll("i64"),
            .I128 => try writer.writeAll("i128"),
            .U8 => try writer.writeAll("u8"),
            .U16 => try writer.writeAll("u16"),
            .U32 => try writer.writeAll("u32"),
            .U64 => try writer.writeAll("u64"),
            .U128 => try writer.writeAll("u128"),
            .Float => try writer.writeAll("float"),
            .F32 => try writer.writeAll("f32"),
            .F64 => try writer.writeAll("f64"),
            .Bool => try writer.writeAll("bool"),
            .String => try writer.writeAll("string"),
            .Void => try writer.writeAll("void"),
            .Never => try writer.writeAll("never"),
            .Unknown => try writer.writeAll("unknown"),
            .Function => |f| {
                if (f.is_async) try writer.writeAll("async ");
                try writer.writeAll("fn(");
                for (f.params, 0..) |param, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.print("{any}", .{param});
                }
                try writer.print(") -> {}", .{f.return_type.*});
            },
            .Future => |inner| try writer.print("Future<{}>", .{inner.*}),
            .Reference => |r| try writer.print("&{}", .{r.*}),
            .MutableReference => |r| try writer.print("&mut {}", .{r.*}),
            .Result => |r| try writer.print("Result<{}, {}>", .{ r.ok_type.*, r.err_type.* }),
            .Tuple => |t| {
                try writer.writeAll("(");
                for (t.element_types, 0..) |elem, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try writer.print("{any}", .{elem});
                }
                try writer.writeAll(")");
            },
            .Union => |u| try writer.print("union {s}", .{u.name}),
            .Optional => |o| try writer.print("{}?", .{o.*}),
            // TypeScript-like types
            .Intersection => |inter| {
                for (inter.types, 0..) |ty, idx| {
                    if (idx > 0) try writer.writeAll(" & ");
                    try writer.print("{}", .{ty.*});
                }
            },
            .Conditional => |cond| {
                try writer.print("{} extends {} ? {} : {}", .{
                    cond.check_type.*,
                    cond.extends_type.*,
                    cond.true_type.*,
                    cond.false_type.*,
                });
            },
            .Mapped => |mapped| {
                try writer.print("{{ [{s} in keyof {}]: {} }}", .{
                    mapped.key_var,
                    mapped.source_type.*,
                    mapped.value_type.*,
                });
            },
            .Keyof => |k| try writer.print("keyof {}", .{k.*}),
            .Typeof => |t| try writer.print("typeof {s}", .{t.expression_name}),
            .Infer => |inf| try writer.print("infer {s}", .{inf.name}),
            .Literal => |lit| {
                switch (lit) {
                    .string => |s| try writer.print("\"{s}\"", .{s}),
                    .integer => |i| try writer.print("{}", .{i}),
                    .float => |f| try writer.print("{d}", .{f}),
                    .boolean => |b| try writer.print("{}", .{b}),
                    .null_type => try writer.writeAll("null"),
                    .undefined_type => try writer.writeAll("undefined"),
                }
            },
            .TemplateLiteral => |tl| {
                try writer.writeAll("`");
                for (tl.parts) |part| {
                    switch (part) {
                        .literal => |s| try writer.writeAll(s),
                        .type_placeholder => |ty| try writer.print("${{{}}}", .{ty.*}),
                    }
                }
                try writer.writeAll("`");
            },
            .Branded => |b| try writer.print("Brand<{}, \"{s}\">", .{ b.base_type.*, b.brand }),
            .IndexAccess => |ia| try writer.print("{}[{}]", .{ ia.object_type.*, ia.index_type.* }),
            else => try writer.writeAll("<complex-type>"),
        }
    }
};

pub const TypeError = error{
    TypeMismatch,
    UndefinedVariable,
    UndefinedFunction,
    WrongNumberOfArguments,
    InvalidOperation,
    CannotInferType,
    UseAfterMove,
    UseWhileMutablyBorrowed,
    MoveWhileBorrowed,
    MultipleMutableBorrows,
    BorrowWhileMutablyBorrowed,
    MutBorrowWhileBorrowed,
    DivisionByZero,
} || std.mem.Allocator.Error;

fn kernelIntrinsic(comptime params: []const Type, comptime result: Type) Type {
    return .{ .Function = .{ .params = params, .return_type = &result } };
}

// Signatures for the direct calls lowered by HomeKernelCodegen.generateIntrinsic.
const kernel_intrinsic_types = std.StaticStringMap(Type).initComptime(.{
    .{ "outb", kernelIntrinsic(&.{.U16, .U8}, .Void) },
    .{ "outw", kernelIntrinsic(&.{.U16, .U16}, .Void) },
    .{ "outl", kernelIntrinsic(&.{.U16, .U32}, .Void) },
    .{ "inb", kernelIntrinsic(&.{.U16}, .U8) },
    .{ "inw", kernelIntrinsic(&.{.U16}, .U16) },
    .{ "inl", kernelIntrinsic(&.{.U16}, .U32) },
    .{ "arch_halt", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_disable_interrupts", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_enable_interrupts", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_nop", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_spin_hint", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_wait_event", kernelIntrinsic(&.{}, .Void) },
    .{ "hlt", kernelIntrinsic(&.{}, .Void) },
    .{ "cli", kernelIntrinsic(&.{}, .Void) },
    .{ "sti", kernelIntrinsic(&.{}, .Void) },
    .{ "nop", kernelIntrinsic(&.{}, .Void) },
    .{ "pause", kernelIntrinsic(&.{}, .Void) },
    .{ "cpu_halt", kernelIntrinsic(&.{}, .Void) },
    .{ "cpu_disable_interrupts", kernelIntrinsic(&.{}, .Void) },
    .{ "cpu_enable_interrupts", kernelIntrinsic(&.{}, .Void) },
    .{ "cpu_nop", kernelIntrinsic(&.{}, .Void) },
    .{ "cpu_spin_hint", kernelIntrinsic(&.{}, .Void) },
    .{ "mfence", kernelIntrinsic(&.{}, .Void) },
    .{ "barrier_full", kernelIntrinsic(&.{}, .Void) },
    .{ "barrier_loads", kernelIntrinsic(&.{}, .Void) },
    .{ "barrier_stores", kernelIntrinsic(&.{}, .Void) },
    .{ "barrier_sync", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_compiler_barrier", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_memory_barrier", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_allow_user_access", kernelIntrinsic(&.{}, .Void) },
    .{ "arch_forbid_user_access", kernelIntrinsic(&.{}, .Void) },
    .{ "mmio_read8", kernelIntrinsic(&.{.U64}, .U8) },
    .{ "mmio_write8", kernelIntrinsic(&.{.U64, .U8}, .Void) },
    .{ "arch_mmio_read8", kernelIntrinsic(&.{.U64}, .U8) },
    .{ "arch_mmio_write8", kernelIntrinsic(&.{.U64, .U8}, .Void) },
    .{ "mmio_read16", kernelIntrinsic(&.{.U64}, .U16) },
    .{ "mmio_write16", kernelIntrinsic(&.{.U64, .U16}, .Void) },
    .{ "arch_mmio_read16", kernelIntrinsic(&.{.U64}, .U16) },
    .{ "arch_mmio_write16", kernelIntrinsic(&.{.U64, .U16}, .Void) },
    .{ "mmio_read32", kernelIntrinsic(&.{.U64}, .U32) },
    .{ "mmio_write32", kernelIntrinsic(&.{.U64, .U32}, .Void) },
    .{ "arch_mmio_read32", kernelIntrinsic(&.{.U64}, .U32) },
    .{ "arch_mmio_write32", kernelIntrinsic(&.{.U64, .U32}, .Void) },
    .{ "mmio_read64", kernelIntrinsic(&.{.U64}, .U64) },
    .{ "mmio_write64", kernelIntrinsic(&.{.U64, .U64}, .Void) },
    .{ "arch_mmio_read64", kernelIntrinsic(&.{.U64}, .U64) },
    .{ "arch_mmio_write64", kernelIntrinsic(&.{.U64, .U64}, .Void) },
    .{ "arch_save_interrupts", kernelIntrinsic(&.{}, .U64) },
    .{ "arch_read_timestamp", kernelIntrinsic(&.{}, .U64) },
    .{ "arch_read_stack_pointer", kernelIntrinsic(&.{}, .U64) },
    .{ "arch_user_access_allowed", kernelIntrinsic(&.{}, .U64) },
    .{ "arch_restore_interrupts", kernelIntrinsic(&.{.U64}, .Void) },
    .{ "arch_write_stack_pointer", kernelIntrinsic(&.{.U64}, .Void) },
    .{ "arch_invalidate_tlb_page", kernelIntrinsic(&.{.U64}, .Void) },
    .{ "arch_read_sysreg", kernelIntrinsic(&.{.String}, .U64) },
    .{ "arch_write_sysreg", kernelIntrinsic(&.{.String, .U64}, .Void) },
    .{ "arch_atomic_add64", kernelIntrinsic(&.{.U64, .U64}, .U64) },
    .{ "arch_atomic_cmpxchg32", kernelIntrinsic(&.{.U64, .U32, .U32}, .U32) },
    .{ "arch_atomic_xchg32", kernelIntrinsic(&.{.U64, .U32}, .U32) },
    .{ "arch_atomic_add32", kernelIntrinsic(&.{.U64, .U32}, .U32) },
    .{ "arch_atomic_load32", kernelIntrinsic(&.{.U64}, .U32) },
    .{ "arch_atomic_store32", kernelIntrinsic(&.{.U64, .U32}, .Void) },
});

pub const TypeChecker = struct {
    allocator: std.mem.Allocator,
    program: *const ast.Program,
    env: TypeEnvironment,
    errors: std.ArrayList(TypeErrorInfo),
    allocated_types: std.ArrayList(*Type),
    allocated_slices: std.ArrayList([]Type),
    allocated_field_slices: std.ArrayList([]Type.StructType.Field),
    owned_strings: std.ArrayList([]u8),
    comptime_store: ?*ComptimeValueStore,
    ownership_tracker: OwnershipTracker,
    null_safety_tracker: null_safety.NullSafetyTracker,
    bounds_tracker: bounds_checking.BoundsTracker,
    overflow_tracker: overflow_detection.OverflowTracker,
    drop_safety_tracker: drop_safety.DropSafetyTracker,
    pattern_checker: PatternChecker,
    error_handler: ErrorHandler,
    /// Source file path for resolving imports
    source_path: ?[]const u8,
    /// Loaded module cache to avoid re-parsing
    loaded_modules: std.StringHashMap(bool),
    /// Bindings whose struct-shaped type is an imported module namespace.
    /// Keeping this separate from ordinary structs lets member lookup reject
    /// missing exports instead of treating them as dynamic methods that return
    /// `void`.
    module_namespaces: std.StringHashMap(Type),
    /// Namespace bindings and selective imports originating from TypeScript
    /// `.ts`/`.d.ts` modules so cross-frontend call mismatches report `HM1001`.
    ts_imported_namespaces: std.StringHashMap(void),
    ts_imported_symbols: std.StringHashMap(void),
    /// Optional I/O context for file operations
    io: ?Io = null,
    /// Enable signatures for direct calls lowered by the freestanding backend.
    kernel_mode: bool = false,
    /// Names that were declared with `let NAME: TYPE` and have not yet
    /// received a value. Reads of these names trigger a "used before
    /// initialization" warning. A later assignment removes the name.
    uninitialized_vars: std.StringHashMap(ast.SourceLocation),
    /// Pointer-alias map: when `let p = &local` (or any wrapper around
    /// `&local` such as a cast or builtin), `p` aliases `local`. Any
    /// initialisation flowing through `p` (`*p = …`, `p.field = …`, or
    /// `&p` being handed to another callee) is treated as an
    /// initialisation of `local` for may-uninit dataflow. Conservative:
    /// only aliases produced by clear AddressOf-of-local expressions
    /// are recorded; ambiguous let-bindings are not aliased.
    pointer_aliases: std.StringHashMap([]const u8),
    /// Declared return type of the function currently being checked.
    /// Nested statement checking consults this for every ReturnStmt.
    current_function_return_type: ?Type,
    /// Nesting depth of source-level unsafe blocks (or an unsafe function
    /// body). A depth rather than a boolean preserves nested boundaries.
    unsafe_depth: usize,
    /// Raw pointers currently share the Reference representation used by safe
    /// borrows. Record the allocated pointee node for raw-pointer spellings so
    /// dereference/arithmetic checks can distinguish `*T` from `&T` without
    /// weakening either operation or changing Type's public ABI.
    raw_pointer_types: std.AutoHashMap(*const Type, void),
    trait_declarations: std.StringHashMap(*const ast.TraitDecl),
    /// Temporary lookup of private types declared inside a module while
    /// `processImport` resolves exported struct/enum/function signatures.
    module_local_types: ?*const std.StringHashMap(Type) = null,

    pub const TypeErrorInfo = struct {
        message: []const u8,
        loc: ast.SourceLocation,
        /// Stable Home diagnostic code when this error has one (for example
        /// HM2000 for a non-exhaustive pattern match).
        code: ?u32 = null,
        // Enhanced error information
        expected: ?[]const u8 = null,
        actual: ?[]const u8 = null,
        suggestion: ?[]const u8 = null,
        context: ?[]const u8 = null,
    };

    pub fn init(allocator: std.mem.Allocator, program: *const ast.Program) TypeChecker {
        return .{
            .allocator = allocator,
            .program = program,
            .env = TypeEnvironment.init(allocator),
            .errors = std.ArrayList(TypeErrorInfo).empty,
            .allocated_types = std.ArrayList(*Type).empty,
            .allocated_slices = std.ArrayList([]Type).empty,
            .allocated_field_slices = std.ArrayList([]Type.StructType.Field).empty,
            .owned_strings = std.ArrayList([]u8).empty,
            .comptime_store = null,
            .ownership_tracker = OwnershipTracker.init(allocator),
            .null_safety_tracker = null_safety.NullSafetyTracker.init(allocator),
            .bounds_tracker = bounds_checking.BoundsTracker.init(allocator),
            .overflow_tracker = overflow_detection.OverflowTracker.init(allocator),
            .drop_safety_tracker = drop_safety.DropSafetyTracker.init(allocator),
            .pattern_checker = PatternChecker.init(allocator),
            .error_handler = ErrorHandler.init(allocator),
            .source_path = null,
            .loaded_modules = std.StringHashMap(bool).init(allocator),
            .module_namespaces = std.StringHashMap(Type).init(allocator),
            .ts_imported_namespaces = std.StringHashMap(void).init(allocator),
            .ts_imported_symbols = std.StringHashMap(void).init(allocator),
            .uninitialized_vars = std.StringHashMap(ast.SourceLocation).init(allocator),
            .pointer_aliases = std.StringHashMap([]const u8).init(allocator),
            .current_function_return_type = null,
            .unsafe_depth = 0,
            .raw_pointer_types = std.AutoHashMap(*const Type, void).init(allocator),
            .trait_declarations = std.StringHashMap(*const ast.TraitDecl).init(allocator),
        };
    }

    /// Initialize with source path for import resolution
    pub fn initWithSourcePath(allocator: std.mem.Allocator, program: *const ast.Program, source_path: []const u8) TypeChecker {
        var checker = init(allocator, program);
        checker.source_path = source_path;
        return checker;
    }

    /// Initialize with comptime support
    pub fn initWithComptime(allocator: std.mem.Allocator, program: *const ast.Program, comptime_store: *ComptimeValueStore) TypeChecker {
        var checker = init(allocator, program);
        checker.comptime_store = comptime_store;
        return checker;
    }

    fn freeErrorInfo(self: *TypeChecker, err_info: TypeErrorInfo) void {
        self.allocator.free(err_info.message);
        if (err_info.expected) |expected| self.allocator.free(expected);
        if (err_info.actual) |actual| self.allocator.free(actual);
        if (err_info.suggestion) |suggestion| self.allocator.free(suggestion);
        if (err_info.context) |context| self.allocator.free(context);
    }

    fn allocType(self: *TypeChecker, value: Type) TypeError!*Type {
        const ptr = try self.allocator.create(Type);
        errdefer self.allocator.destroy(ptr);
        ptr.* = value;
        try self.allocated_types.append(self.allocator, ptr);
        return ptr;
    }

    fn allocTypeSlice(self: *TypeChecker, values: []const Type) TypeError![]Type {
        const slice = try self.allocator.alloc(Type, values.len);
        errdefer self.allocator.free(slice);
        @memcpy(slice, values);
        try self.allocated_slices.append(self.allocator, slice);
        return slice;
    }

    pub fn deinit(self: *TypeChecker) void {
        self.env.deinit();
        for (self.errors.items) |err_info| {
            self.freeErrorInfo(err_info);
        }
        self.errors.deinit(self.allocator);

        // Free all allocated types
        for (self.allocated_types.items) |typ| {
            self.allocator.destroy(typ);
        }
        self.allocated_types.deinit(self.allocator);

        // Free all allocated slices
        for (self.allocated_slices.items) |slice| {
            self.allocator.free(slice);
        }
        self.allocated_slices.deinit(self.allocator);

        for (self.allocated_field_slices.items) |slice| {
            self.allocator.free(slice);
        }
        self.allocated_field_slices.deinit(self.allocator);

        for (self.owned_strings.items) |string| self.allocator.free(string);
        self.owned_strings.deinit(self.allocator);

        self.ownership_tracker.deinit();
        self.null_safety_tracker.deinit();
        self.bounds_tracker.deinit();
        self.overflow_tracker.deinit();
        self.drop_safety_tracker.deinit();
        self.pattern_checker.deinit();
        self.error_handler.deinit();
        var loaded_it = self.loaded_modules.iterator();
        while (loaded_it.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.loaded_modules.deinit();
        self.module_namespaces.deinit();
        self.ts_imported_namespaces.deinit();
        self.ts_imported_symbols.deinit();
        self.uninitialized_vars.deinit();
        self.pointer_aliases.deinit();
        self.raw_pointer_types.deinit();
        self.trait_declarations.deinit();
    }

    pub fn check(self: *TypeChecker) !bool {
        // Register built-in types
        try self.registerBuiltins();
        try drop_safety.BuiltinDropBehaviors.register(&self.drop_safety_tracker);

        // Evaluate comptime expressions if store provided
        if (self.comptime_store) |store| {
            if (ComptimeIntegration.init(self.allocator, store)) |integration_value| {
                var integration = integration_value;
                defer integration.deinit();
                // Process all comptime expressions in the program
                integration.processProgram(@constCast(self.program)) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    const message = try std.fmt.allocPrint(self.allocator, "Comptime evaluation failed: {s}", .{@errorName(err)});
                    defer self.allocator.free(message);
                    try self.addError(message, .{ .line = 0, .column = 0 });
                };
            } else |err| {
                return err;
            }
        }

        // First pass (phase 0): resolve imports and type aliases before
        // function/struct signatures so forward-referenced `type Alias = ...`
        // declarations are visible regardless of source order.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .ImportDecl => |import_decl| {
                    // Process the module and bind its namespace to the explicit
                    // alias, or to the final path segment for a bare import.
                    const namespace = self.processImport(import_decl) catch |err| blk: {
                        if (err == error.OutOfMemory) return err;
                        try self.addImportError(import_decl, err);
                        break :blk null;
                    };
                    if (namespace) |module_type| {
                        const namespace_name: ?[]const u8 = if (import_decl.alias) |alias_name|
                            alias_name
                        else if (import_decl.path.len > 0)
                            import_decl.path[import_decl.path.len - 1]
                        else
                            null;
                        if (namespace_name) |name| {
                            try self.env.define(name, module_type);
                            try self.module_namespaces.put(name, module_type);
                        }
                    }
                },
                .TypeAliasDecl => |alias_decl| {
                    const alias_type = try self.parseTypeName(alias_decl.target_type);
                    if (alias_type != .Unknown) {
                        try self.env.define(alias_decl.name, alias_type);
                    }
                },
                .LetDecl => |decl| {
                    // Zig-style primitive type aliases: `pub const AudioSample = i16;`
                    if (decl.type_name == null) {
                        if (decl.value) |value| {
                            if (value.* == .Identifier and isPrimitiveTypeName(value.Identifier.name)) {
                                const alias_type = try self.parseTypeName(value.Identifier.name);
                                if (alias_type != .Unknown) {
                                    try self.env.define(decl.name, alias_type);
                                }
                            }
                        }
                    }
                },
                else => {},
            }
        }

        // First pass (phase 1a): pre-register struct/enum names and traits so
        // forward-referenced and mutually recursive struct/enum fields resolve
        // cleanly regardless of declaration order.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |struct_decl| {
                    try self.env.define(struct_decl.name, Type{ .Struct = .{
                        .name = struct_decl.name,
                        .fields = &.{},
                    } });
                },
                .EnumDecl => |enum_decl| {
                    try self.env.define(enum_decl.name, Type{ .Enum = .{
                        .name = enum_decl.name,
                        .variants = &.{},
                    } });
                },
                .UnionDecl => |union_decl| {
                    try self.env.define(union_decl.name, Type{ .Union = .{
                        .name = union_decl.name,
                        .variants = &.{},
                    } });
                },
                .TraitDecl => |trait_decl| try self.trait_declarations.put(trait_decl.name, trait_decl),
                else => {},
            }
        }

        // Resolve type aliases that point to structs/enums/unions (including
        // nested `Outer.Inner` aliases hoisted from struct bodies) before
        // populating struct fields so cross-struct references like
        // `DeviceTrigger.Comparison` resolve during Phase 1b.
        for (self.program.statements) |stmt| {
            if (stmt == .TypeAliasDecl) {
                const alias_decl = stmt.TypeAliasDecl;
                if (self.env.get(alias_decl.name) == null) {
                    const alias_type = try self.parseTypeName(alias_decl.target_type);
                    if (alias_type != .Unknown) {
                        try self.env.define(alias_decl.name, alias_type);
                    }
                }
            }
        }

        // First pass (phase 1b): populate full struct and enum layouts/methods
        // before collecting function signatures and module-level bindings.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |struct_decl| {
                    // Pre-register struct type
                    var fields = std.ArrayList(Type.StructType.Field).empty;
                    defer fields.deinit(self.allocator);
                    for (struct_decl.fields) |field| {
                        const field_type = try self.parseTypeName(field.type_name);
                        try fields.append(self.allocator, .{
                            .name = field.name,
                            .type = field_type,
                            .has_default = field.default_value != null,
                        });
                    }
                    const fields_slice = try fields.toOwnedSlice(self.allocator);
                    // Track the allocated slice so it is freed at deinit;
                    // the second pass may rebind this name, orphaning the
                    // slice in env.bindings but the tracker keeps the
                    // pointer reachable for cleanup.
                    try self.env.trackAllocation(fields_slice);
                    const base_struct_type = Type{
                        .Struct = .{
                            .name = struct_decl.name,
                            .fields = fields_slice,
                        },
                    };
                    var methods = std.ArrayList(Type.StructType.Field).empty;
                    defer methods.deinit(self.allocator);
                    for (struct_decl.methods) |method| {
                        try methods.append(self.allocator, .{
                            .name = method.name,
                            .type = try self.methodTypeFromDecl(method, base_struct_type, false),
                        });
                    }
                    const methods_slice = try methods.toOwnedSlice(self.allocator);
                    try self.env.trackAllocation(methods_slice);
                    const struct_type = Type{ .Struct = .{
                        .name = struct_decl.name,
                        .fields = fields_slice,
                        .methods = methods_slice,
                    } };
                    try self.env.define(struct_decl.name, struct_type);
                },
                .EnumDecl => |enum_decl| {
                    // Pre-register enum type
                    var variants = std.ArrayList(Type.EnumType.Variant).empty;
                    defer variants.deinit(self.allocator);
                    for (enum_decl.variants) |variant| {
                        var data_type_val: ?Type = null;
                        if (variant.data_type) |type_name| {
                            data_type_val = try self.parseTypeName(type_name);
                        }
                        try variants.append(self.allocator, .{
                            .name = variant.name,
                            .data_type = data_type_val,
                        });
                    }
                    const variants_slice = try variants.toOwnedSlice(self.allocator);
                    // Track the allocated slice so it is freed at deinit;
                    // the second pass may rebind this name, orphaning the
                    // slice in env.bindings but the tracker keeps the
                    // pointer reachable for cleanup.
                    try self.env.trackAllocation(variants_slice);
                    const base_enum_type = Type{
                        .Enum = .{
                            .name = enum_decl.name,
                            .variants = variants_slice,
                        },
                    };
                    var methods = std.ArrayList(Type.StructType.Field).empty;
                    defer methods.deinit(self.allocator);
                    for (enum_decl.methods) |method| {
                        try methods.append(self.allocator, .{
                            .name = method.name,
                            .type = try self.methodTypeFromDecl(method, base_enum_type, false),
                        });
                    }
                    const methods_slice = try methods.toOwnedSlice(self.allocator);
                    try self.env.trackAllocation(methods_slice);
                    const enum_type = Type{
                        .Enum = .{
                            .name = enum_decl.name,
                            .variants = variants_slice,
                            .methods = methods_slice,
                        },
                    };
                    try self.env.define(enum_decl.name, enum_type);
                },
                .UnionDecl => |union_decl| {
                    var variants = std.ArrayList(Type.UnionType.Variant).empty;
                    defer variants.deinit(self.allocator);
                    for (union_decl.variants) |variant| {
                        var data_type: ?Type = null;
                        if (variant.type_name) |type_name| {
                            data_type = try self.parseTypeName(type_name);
                        }
                        try variants.append(self.allocator, .{
                            .name = variant.name,
                            .data_type = data_type,
                        });
                    }
                    const variants_slice = try variants.toOwnedSlice(self.allocator);
                    try self.env.trackAllocation(variants_slice);
                    try self.env.define(union_decl.name, Type{ .Union = .{
                        .name = union_decl.name,
                        .variants = variants_slice,
                    } });
                },
                else => {},
            }
        }

        // Refresh type aliases pointing to structs/enums/unions now that full
        // layouts, variants, and methods are populated.
        for (self.program.statements) |stmt| {
            if (stmt == .TypeAliasDecl) {
                const alias_decl = stmt.TypeAliasDecl;
                const alias_type = try self.parseTypeName(alias_decl.target_type);
                if (alias_type != .Unknown) {
                    try self.env.define(alias_decl.name, alias_type);
                }
            }
        }

        // First pass (phase 1c): collect function signatures and module-level bindings
        // now that all imports, aliases, structs, and enums are registered.
        for (self.program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| {
                    try self.collectFunctionSignature(fn_decl);
                },
                .LetDecl => |decl| {
                    if (decl.type_name == null) {
                        if (decl.value) |value| {
                            if (value.* == .Identifier and isPrimitiveTypeName(value.Identifier.name)) {
                                continue;
                            }
                        }
                    }
                    // Module-level let declaration - register in environment
                    if (decl.value) |value| {
                        const err_count_before = self.errors.items.len;
                        const value_type = if (decl.type_name) |type_name|
                            try self.parseTypeName(type_name)
                        else
                            self.inferExpression(value) catch |err| blk: {
                                if (err == error.OutOfMemory) return err;
                                // Discard speculative Pass-1 errors; Pass 2 reports them once with full diagnostics.
                                while (self.errors.items.len > err_count_before) {
                                    self.freeErrorInfo(self.errors.pop().?);
                                }
                                break :blk Type.Unknown;
                            };
                        try self.env.define(decl.name, value_type);
                    } else if (decl.type_name) |type_name| {
                        const var_type = try self.parseTypeName(type_name);
                        try self.env.define(decl.name, var_type);
                    }
                },
                else => {},
            }
        }

        // Struct declarations are now registered, so implementation and
        // extension methods can be merged into their nominal targets without
        // depending on source order. The checking pass below rebuilds these
        // signatures with declared-type diagnostics enabled.
        for (self.program.statements) |stmt| switch (stmt) {
            .ImplDecl => |impl_decl| _ = self.attachStructMethods(impl_decl.for_type, impl_decl.methods, false) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk Type.Unknown;
            },
            .ExtendDecl => |extend_decl| _ = self.attachStructMethods(extend_decl.target_type, extend_decl.methods, false) catch |err| blk: {
                if (err == error.OutOfMemory) return err;
                break :blk Type.Unknown;
            },
            else => {},
        };

        // Second pass: type check all statements
        for (self.program.statements) |stmt| {
            self.checkStatement(stmt) catch |err| {
                // Only fail on allocation errors, not type errors
                // Continue checking to find more errors for type-related errors
                switch (err) {
                    error.OutOfMemory => return err,
                    else => {}, // Continue checking to find more errors
                }
            };
        }

        // Collect ownership errors into main error list
        for (self.ownership_tracker.errors.items) |err_info| {
            const msg = try self.allocator.dupe(u8, err_info.message);
            try self.errors.append(self.allocator, .{ .message = msg, .loc = err_info.loc });
        }
        for (self.null_safety_tracker.errorItems()) |err_info| {
            try self.addError(err_info.message, err_info.location);
        }
        for (self.bounds_tracker.errorItems()) |err_info| {
            try self.addError(err_info.message, err_info.location);
        }
        for (self.overflow_tracker.errorItems()) |err_info| {
            try self.addError(err_info.message, err_info.location);
        }
        for (self.drop_safety_tracker.errorItems()) |err_info| {
            try self.addError(err_info.message, err_info.location);
        }

        return self.errors.items.len == 0;
    }

    fn registerBuiltins(self: *TypeChecker) !void {
        // Create static Void type for return types
        const void_type = try self.allocType(Type.Void);

        // Output builtins are variadic, but every argument is still inferred
        // at the call site so diagnostics inside those expressions are not
        // suppressed.
        const output_type = Type{
            .Function = .{
                .params = &[_]Type{}, // Variadic, we'll handle specially
                .return_type = void_type,
            },
        };
        try self.env.define("print", output_type);
        try self.env.define("println", output_type);

        // assert: fn(bool) -> void
        const assert_params = try self.allocTypeSlice(&.{Type.Bool});
        const assert_type = Type{
            .Function = .{
                .params = assert_params,
                .return_type = void_type,
            },
        };
        try self.env.define("assert", assert_type);

        // panic: fn(string) -> never. `never` is the bottom type, so a panic
        // expression may occupy any value-producing branch while still
        // requiring its diagnostic message to be a string.
        const never_type = try self.allocType(Type.Never);

        const panic_params = try self.allocTypeSlice(&.{Type.String});
        const panic_type = Type{
            .Function = .{
                .params = panic_params,
                .return_type = never_type,
            },
        };
        try self.env.define("panic", panic_type);

        // User-space atomic intrinsics (#807)
        try self.registerAtomicBuiltins();
    }

    fn registerAtomicBuiltin(
        self: *TypeChecker,
        name: []const u8,
        param_slice: []const Type,
        required_params: usize,
        ret_type: Type,
    ) !void {
        const params = try self.allocTypeSlice(param_slice);
        const ret_ptr = try self.allocType(ret_type);

        try self.env.define(name, Type{
            .Function = .{
                .params = params,
                .return_type = ret_ptr,
                .required_params = required_params,
            },
        });
    }

    fn registerAtomicBuiltins(self: *TypeChecker) !void {
        const widths = [_]struct { suffix: []const u8, elem: Type }{
            .{ .suffix = "", .elem = Type.U64 },
            .{ .suffix = "64", .elem = Type.U64 },
            .{ .suffix = "32", .elem = Type.U32 },
            .{ .suffix = "8", .elem = Type.U8 },
        };
        var name_buf: [64]u8 = undefined;
        for (widths) |w| {
            const elem_ptr = try self.allocType(w.elem);
            const ptr_ty = Type{ .Reference = elem_ptr };

            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_load{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, Type.String },
                1,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_store{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                Type.Void,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_swap{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_cas{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, w.elem, Type.String },
                3,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_fetch_add{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_fetch_sub{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_fetch_and{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                w.elem,
            );
            try self.registerAtomicBuiltin(
                std.fmt.bufPrint(&name_buf, "atomic_fetch_or{s}", .{w.suffix}) catch unreachable,
                &.{ ptr_ty, w.elem, Type.String },
                2,
                w.elem,
            );
        }
        try self.registerAtomicBuiltin("atomic_fence", &.{Type.String}, 0, Type.Void);
    }

    fn collectFunctionSignature(self: *TypeChecker, fn_decl: *const ast.FnDecl) !void {
        try self.env.define(fn_decl.name, try self.functionTypeFromDecl(fn_decl));
    }

    fn functionTypeFromDecl(self: *TypeChecker, fn_decl: *const ast.FnDecl) !Type {
        var param_types = try self.allocator.alloc(Type, fn_decl.params.len);
        var param_types_tracked = false;
        errdefer if (!param_types_tracked) self.allocator.free(param_types);

        // Count required parameters (those without default values)
        var required_params: usize = 0;
        for (fn_decl.params, 0..) |param, i| {
            param_types[i] = try self.parseTypeName(param.type_name);
            if (param.default_value == null) {
                required_params += 1;
            }
        }

        const return_type = try self.allocator.create(Type);
        var return_type_tracked = false;
        errdefer if (!return_type_tracked) self.allocator.destroy(return_type);
        if (fn_decl.return_type) |rt| {
            return_type.* = try self.parseTypeName(rt);
        } else {
            return_type.* = Type.Void;
        }
        try self.allocated_types.append(self.allocator, return_type);
        return_type_tracked = true;
        try self.allocated_slices.append(self.allocator, param_types);
        param_types_tracked = true;

        return Type{
            .Function = .{
                .params = param_types,
                .return_type = return_type,
                .required_params = required_params,
                .requires_unsafe = fn_decl.is_unsafe or fn_decl.is_extern,
                .is_async = fn_decl.is_async,
            },
        };
    }

    fn methodTypeFromDecl(
        self: *TypeChecker,
        fn_decl: *const ast.FnDecl,
        owner: Type,
        validate: bool,
    ) !Type {
        const first_param = if (fn_decl.params.len > 0 and std.mem.eql(u8, fn_decl.params[0].name, "self"))
            @as(usize, 1)
        else
            0;
        const param_types = try self.allocator.alloc(Type, fn_decl.params.len - first_param);
        var param_types_tracked = false;
        errdefer if (!param_types_tracked) self.allocator.free(param_types);

        var required_params: usize = 0;
        for (fn_decl.params[first_param..], 0..) |param, index| {
            param_types[index] = if (std.mem.eql(u8, param.type_name, "Self"))
                owner
            else if (validate)
                try self.parseDeclaredType(param.type_name, param.loc)
            else
                try self.parseTypeName(param.type_name);
            if (param.default_value == null) required_params += 1;
        }

        const return_type = try self.allocator.create(Type);
        var return_type_tracked = false;
        errdefer if (!return_type_tracked) self.allocator.destroy(return_type);
        return_type.* = if (fn_decl.return_type) |name|
            if (std.mem.eql(u8, name, "Self"))
                owner
            else if (validate)
                try self.parseDeclaredType(name, fn_decl.node.loc)
            else
                try self.parseTypeName(name)
        else
            Type.Void;
        try self.allocated_types.append(self.allocator, return_type);
        return_type_tracked = true;
        try self.allocated_slices.append(self.allocator, param_types);
        param_types_tracked = true;

        return Type{ .Function = .{
            .params = param_types,
            .return_type = return_type,
            .required_params = required_params,
            .requires_unsafe = fn_decl.is_unsafe or fn_decl.is_extern,
            .is_async = fn_decl.is_async,
        } };
    }

    fn methodTargetName(type_expr: *const ast.TypeExpr) ?[]const u8 {
        return switch (type_expr.*) {
            .Named => |name| name,
            .Generic => |generic| generic.base,
            .Reference => |reference| methodTargetName(reference.inner),
            .Pointer => |pointer| methodTargetName(pointer.inner),
            .Nullable => |inner| methodTargetName(inner),
            else => null,
        };
    }

    fn resolveMethodOwner(
        self: *TypeChecker,
        type_expr: *const ast.TypeExpr,
        loc: ast.SourceLocation,
        validate: bool,
    ) !Type {
        const name = methodTargetName(type_expr) orelse return Type.Unknown;
        if (self.env.get(name)) |known| return known;
        return if (validate)
            try self.parseDeclaredType(name, loc)
        else
            try self.parseTypeName(name);
    }

    fn attachStructMethods(
        self: *TypeChecker,
        target_expr: *const ast.TypeExpr,
        declarations: []const *ast.FnDecl,
        validate: bool,
    ) !Type {
        const loc = if (declarations.len > 0) declarations[0].node.loc else ast.SourceLocation{ .line = 0, .column = 0 };
        const owner = try self.resolveMethodOwner(target_expr, loc, validate);
        if (owner != .Struct or declarations.len == 0) return owner;

        var methods = std.ArrayList(Type.StructType.Field).empty;
        defer methods.deinit(self.allocator);
        try methods.appendSlice(self.allocator, owner.Struct.methods);
        for (declarations) |declaration| {
            const method_type = try self.methodTypeFromDecl(declaration, owner, validate);
            var replaced = false;
            for (methods.items) |*method| {
                if (!std.mem.eql(u8, method.name, declaration.name)) continue;
                method.type = method_type;
                replaced = true;
                break;
            }
            if (!replaced) {
                try methods.append(self.allocator, .{
                    .name = declaration.name,
                    .type = method_type,
                });
            }
        }

        const methods_slice = try methods.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(methods_slice);
        const updated = Type{ .Struct = .{
            .name = owner.Struct.name,
            .fields = owner.Struct.fields,
            .methods = methods_slice,
        } };
        try self.env.define(owner.Struct.name, updated);
        return updated;
    }

    fn checkFunctionDecl(self: *TypeChecker, fn_decl: *const ast.FnDecl, owner: ?Type) TypeError!void {
        self.ownership_tracker.clearFlowFacts();
        self.null_safety_tracker.clearFlowFacts();
        self.bounds_tracker.clearFlowFacts();
        self.overflow_tracker.clearFlowFacts();
        self.drop_safety_tracker.clearFlowFacts();
        self.uninitialized_vars.clearRetainingCapacity();
        self.pointer_aliases.clearRetainingCapacity();
        self.ownership_tracker.enterScope();
        var ownership_scope_active = true;
        defer if (ownership_scope_active) self.ownership_tracker.exitScope();
        try self.drop_safety_tracker.enterScope();
        var drop_scope_exited = false;
        defer if (!drop_scope_exited) {
            self.drop_safety_tracker.exitScope(fn_decl.node.loc) catch {};
        };

        const previous_unsafe_depth = self.unsafe_depth;
        if (fn_decl.is_unsafe) self.unsafe_depth += 1;
        defer self.unsafe_depth = previous_unsafe_depth;

        const previous_return_type = self.current_function_return_type;
        self.current_function_return_type = if (fn_decl.return_type) |return_type|
            if (owner != null and std.mem.eql(u8, return_type, "Self"))
                owner.?
            else
                try self.parseDeclaredType(return_type, fn_decl.node.loc)
        else
            Type.Void;
        defer self.current_function_return_type = previous_return_type;

        const saved_env_ptr = try self.allocator.create(TypeEnvironment);
        var env_installed = false;
        errdefer if (!env_installed) self.allocator.destroy(saved_env_ptr);
        saved_env_ptr.* = self.env;
        var func_env = TypeEnvironment.init(self.allocator);
        errdefer if (!env_installed) func_env.deinit();
        func_env.parent = saved_env_ptr;

        for (fn_decl.params) |param| {
            // Skip C-style variadic sentinel (`...`) which carries no local variable type.
            if (std.mem.eql(u8, param.type_name, "...")) continue;
            const param_type = if (owner != null and
                (std.mem.eql(u8, param.name, "self") or std.mem.eql(u8, param.type_name, "Self")))
                owner.?
            else
                try self.parseDeclaredType(param.type_name, param.loc);
            try func_env.define(param.name, param_type);
            try self.ownership_tracker.define(param.name, param_type, fn_decl.node.loc);
            try self.null_safety_tracker.setNullability(param.name, nullabilityForType(param_type));
            try self.registerDropVariable(param.name, param_type);
        }

        self.env = func_env;
        env_installed = true;
        defer {
            self.env.deinit();
            self.env = saved_env_ptr.*;
            self.allocator.destroy(saved_env_ptr);
            if (ownership_scope_active) {
                ownership_scope_active = false;
                self.ownership_tracker.exitScope();
            }
        }

        try self.checkFunctionContracts(fn_decl);
        try self.seedTrackersFromContracts(fn_decl);

        for (fn_decl.body.statements) |body_stmt| {
            self.checkStatement(body_stmt) catch |err| {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
            };
        }
        drop_scope_exited = true;
        try self.drop_safety_tracker.exitScope(fn_decl.node.loc);
    }

    fn isImpureContractBuiltin(name: []const u8) bool {
        const impure = [_][]const u8{
            "print",
            "println",
            "eprint",
            "eprintln",
            "panic",
            "exit",
            "sleep",
            "spawn",
            "write_file",
            "delete_file",
            "arch_mmio_write8",
            "arch_mmio_write16",
            "arch_mmio_write32",
            "arch_mmio_write64",
            "barrier_full",
        };
        for (impure) |builtin_name| {
            if (std.mem.eql(u8, name, builtin_name)) return true;
        }
        return false;
    }

    fn checkContractPurity(
        self: *TypeChecker,
        expr: *const ast.Expr,
        clause_kind: []const u8,
        fallback_loc: ast.SourceLocation,
    ) TypeError!void {
        const expr_loc = expr.getLocation();
        const loc = if (expr_loc.line > 0) expr_loc else fallback_loc;
        switch (expr.*) {
            .AssignmentExpr => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Contract '{s}' must be pure: assignments are not allowed",
                    .{clause_kind},
                );
                defer self.allocator.free(msg);
                try self.addError(msg, loc);
            },
            .InlineAsm => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Contract '{s}' must be pure: inline assembly is not allowed",
                    .{clause_kind},
                );
                defer self.allocator.free(msg);
                try self.addError(msg, loc);
            },
            .SpawnExpr, .AwaitExpr => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Contract '{s}' must be pure: async/spawn operations are not allowed",
                    .{clause_kind},
                );
                defer self.allocator.free(msg);
                try self.addError(msg, loc);
            },
            .ReturnExpr => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Contract '{s}' must be pure: return expressions are not allowed",
                    .{clause_kind},
                );
                defer self.allocator.free(msg);
                try self.addError(msg, loc);
            },
            .BlockExpr => |block| {
                if (block.is_unsafe) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Contract '{s}' must be pure: unsafe blocks are not allowed",
                        .{clause_kind},
                    );
                    defer self.allocator.free(msg);
                    try self.addError(msg, loc);
                    return;
                }
                for (block.statements) |stmt| {
                    switch (stmt) {
                        .ExprStmt => |inner| try self.checkContractPurity(inner, clause_kind, loc),
                        .LetDecl => |decl| {
                            if (decl.value) |val| try self.checkContractPurity(val, clause_kind, loc);
                        },
                        .BlockStmt => |inner_block| {
                            if (inner_block.is_unsafe) {
                                const msg = try std.fmt.allocPrint(
                                    self.allocator,
                                    "Contract '{s}' must be pure: unsafe blocks are not allowed",
                                    .{clause_kind},
                                );
                                defer self.allocator.free(msg);
                                try self.addError(msg, inner_block.node.loc);
                            }
                            for (inner_block.statements) |nested_stmt| {
                                switch (nested_stmt) {
                                    .ExprStmt => |inner_e| try self.checkContractPurity(inner_e, clause_kind, loc),
                                    .LetDecl => |decl| {
                                        if (decl.value) |val| try self.checkContractPurity(val, clause_kind, loc);
                                    },
                                    else => {
                                        const msg = try std.fmt.allocPrint(
                                            self.allocator,
                                            "Contract '{s}' must be pure: statement kind '{s}' is not allowed",
                                            .{ clause_kind, @tagName(nested_stmt) },
                                        );
                                        defer self.allocator.free(msg);
                                        try self.addError(msg, loc);
                                    },
                                }
                            }
                        },
                        else => {
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "Contract '{s}' must be pure: statement kind '{s}' is not allowed",
                                .{ clause_kind, @tagName(stmt) },
                            );
                            defer self.allocator.free(msg);
                            try self.addError(msg, loc);
                        },
                    }
                }
            },
            .CallExpr => |call| {
                if (call.callee.* == .Identifier) {
                    const callee_name = call.callee.Identifier.name;
                    if (isImpureContractBuiltin(callee_name)) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Contract '{s}' must be pure: cannot call impure function '{s}'",
                            .{ clause_kind, callee_name },
                        );
                        defer self.allocator.free(msg);
                        try self.addError(msg, loc);
                    } else if (self.env.get(callee_name)) |callee_type| {
                        if (callee_type == .Function and callee_type.Function.requires_unsafe) {
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "Contract '{s}' must be pure: cannot call unsafe or extern function '{s}'",
                                .{ clause_kind, callee_name },
                            );
                            defer self.allocator.free(msg);
                            try self.addError(msg, loc);
                        }
                    }
                } else {
                    // Check method / indirect callee for `requires_unsafe`.
                    const callee_ty = self.inferExpression(call.callee) catch |err| blk: {
                        if (err == error.OutOfMemory) return err;
                        break :blk Type.Unknown;
                    };
                    if (callee_ty == .Function and callee_ty.Function.requires_unsafe) {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Contract '{s}' must be pure: cannot call unsafe or extern function",
                            .{clause_kind},
                        );
                        defer self.allocator.free(msg);
                        try self.addError(msg, loc);
                    }
                }
                try self.checkContractPurity(call.callee, clause_kind, loc);
                for (call.args) |arg| try self.checkContractPurity(arg, clause_kind, loc);
                for (call.named_args) |named_arg| try self.checkContractPurity(named_arg.value, clause_kind, loc);
            },
            .StaticCallExpr => |scall| {
                if (self.env.get(scall.type_name)) |owner_ty| {
                    const methods: []const Type.StructType.Field = switch (owner_ty) {
                        .Struct => |s| s.methods,
                        .Enum => |e| e.methods,
                        else => &.{},
                    };
                    for (methods) |m| {
                        if (std.mem.eql(u8, m.name, scall.method_name) and m.type == .Function and m.type.Function.requires_unsafe) {
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "Contract '{s}' must be pure: cannot call unsafe or extern method '{s}.{s}'",
                                .{ clause_kind, scall.type_name, scall.method_name },
                            );
                            defer self.allocator.free(msg);
                            try self.addError(msg, loc);
                            break;
                        }
                    }
                }
                for (scall.args) |arg| try self.checkContractPurity(arg, clause_kind, loc);
                for (scall.named_args) |named_arg| try self.checkContractPurity(named_arg.value, clause_kind, loc);
            },
            .ReflectExpr => |reflect| {
                switch (reflect.kind) {
                    .MemSet, .MemCpy, .PtrFromInt, .PtrCast => {
                        const msg = try std.fmt.allocPrint(
                            self.allocator,
                            "Contract '{s}' must be pure: unsafe/mutating reflection builtin '{s}' is not allowed",
                            .{ clause_kind, @tagName(reflect.kind) },
                        );
                        defer self.allocator.free(msg);
                        try self.addError(msg, loc);
                    },
                    else => {
                        try self.checkContractPurity(reflect.target, clause_kind, loc);
                        if (reflect.second_arg) |a| try self.checkContractPurity(a, clause_kind, loc);
                        if (reflect.third_arg) |ea| try self.checkContractPurity(ea, clause_kind, loc);
                    },
                }
            },
            .ClosureExpr => |closure| {
                switch (closure.body) {
                    .Expression => |body_expr| try self.checkContractPurity(body_expr, clause_kind, loc),
                    .Block => |body_block| {
                        if (body_block.is_unsafe) {
                            const msg = try std.fmt.allocPrint(
                                self.allocator,
                                "Contract '{s}' must be pure: unsafe closure block is not allowed",
                                .{clause_kind},
                            );
                            defer self.allocator.free(msg);
                            try self.addError(msg, body_block.node.loc);
                        } else {
                            for (body_block.statements) |s| {
                                switch (s) {
                                    .ExprStmt => |inner| try self.checkContractPurity(inner, clause_kind, loc),
                                    .ReturnStmt => |ret| if (ret.value) |v| try self.checkContractPurity(v, clause_kind, loc),
                                    .LetDecl => |decl| if (decl.value) |v| try self.checkContractPurity(v, clause_kind, loc),
                                    else => {
                                        const msg = try std.fmt.allocPrint(
                                            self.allocator,
                                            "Contract '{s}' must be pure: statement kind '{s}' is not allowed inside closure",
                                            .{ clause_kind, @tagName(s) },
                                        );
                                        defer self.allocator.free(msg);
                                        try self.addError(msg, loc);
                                    },
                                }
                            }
                        }
                    },
                }
            },
            .ComptimeExpr => |ce| try self.checkContractPurity(ce.expression, clause_kind, loc),
            .TryExpr => |te| try self.checkContractPurity(te.operand, clause_kind, loc),
            .InterpolatedString => |is| {
                for (is.expressions) |*part_expr| try self.checkContractPurity(part_expr, clause_kind, loc);
            },
            .ArrayRepeat => |rep| {
                try self.checkContractPurity(rep.value, clause_kind, loc);
                if (rep.count_expr) |c| try self.checkContractPurity(c, clause_kind, loc);
            },
            .MapLiteral => |ml| {
                for (ml.entries) |entry| {
                    try self.checkContractPurity(entry.key, clause_kind, loc);
                    try self.checkContractPurity(entry.value, clause_kind, loc);
                }
            },
            .SpreadExpr => |sp| try self.checkContractPurity(sp.operand, clause_kind, loc),
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |f| try self.checkContractPurity(f, clause_kind, loc);
            },
            .AnonymousStruct => |as| {
                for (as.fields) |f| try self.checkContractPurity(f.value, clause_kind, loc);
            },
            .BinaryExpr => |bin| {
                try self.checkContractPurity(bin.left, clause_kind, loc);
                try self.checkContractPurity(bin.right, clause_kind, loc);
            },
            .UnaryExpr => |un| try self.checkContractPurity(un.operand, clause_kind, loc),
            .IndexExpr => |idx| {
                try self.checkContractPurity(idx.array, clause_kind, loc);
                try self.checkContractPurity(idx.index, clause_kind, loc);
            },
            .MemberExpr => |mem| try self.checkContractPurity(mem.object, clause_kind, loc),
            .SliceExpr => |sl| {
                try self.checkContractPurity(sl.array, clause_kind, loc);
                if (sl.start) |s| try self.checkContractPurity(s, clause_kind, loc);
                if (sl.end) |e| try self.checkContractPurity(e, clause_kind, loc);
            },
            .TernaryExpr => |tern| {
                try self.checkContractPurity(tern.condition, clause_kind, loc);
                try self.checkContractPurity(tern.true_val, clause_kind, loc);
                try self.checkContractPurity(tern.false_val, clause_kind, loc);
            },
            .PipeExpr => |pipe| {
                try self.checkContractPurity(pipe.left, clause_kind, loc);
                try self.checkContractPurity(pipe.right, clause_kind, loc);
            },
            .NullCoalesceExpr => |nc| {
                try self.checkContractPurity(nc.left, clause_kind, loc);
                try self.checkContractPurity(nc.right, clause_kind, loc);
            },
            .SafeNavExpr => |sn| try self.checkContractPurity(sn.object, clause_kind, loc),
            .ElvisExpr => |elvis| {
                try self.checkContractPurity(elvis.left, clause_kind, loc);
                try self.checkContractPurity(elvis.right, clause_kind, loc);
            },
            .SafeIndexExpr => |si| {
                try self.checkContractPurity(si.object, clause_kind, loc);
                try self.checkContractPurity(si.index, clause_kind, loc);
            },
            .IfExpr => |if_expr| {
                try self.checkContractPurity(if_expr.condition, clause_kind, loc);
                try self.checkContractPurity(if_expr.then_branch, clause_kind, loc);
                try self.checkContractPurity(if_expr.else_branch, clause_kind, loc);
            },
            .IsExpr => |is_expr| try self.checkContractPurity(is_expr.value, clause_kind, loc),
            .TypeCastExpr => |cast_expr| try self.checkContractPurity(cast_expr.value, clause_kind, loc),
            .RangeExpr => |range_expr| {
                try self.checkContractPurity(range_expr.start, clause_kind, loc);
                try self.checkContractPurity(range_expr.end, clause_kind, loc);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.checkContractPurity(el, clause_kind, loc);
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.checkContractPurity(el, clause_kind, loc);
            },
            .StructLiteral => |slit| {
                for (slit.fields) |field| try self.checkContractPurity(field.value, clause_kind, loc);
            },
            .MatchExpr => |m| {
                try self.checkContractPurity(m.value, clause_kind, loc);
                for (m.arms) |arm| {
                    if (arm.guard) |g| try self.checkContractPurity(g, clause_kind, loc);
                    try self.checkContractPurity(arm.body, clause_kind, loc);
                }
            },
            .IntegerLiteral,
            .FloatLiteral,
            .StringLiteral,
            .CharLiteral,
            .BooleanLiteral,
            .NullLiteral,
            .Identifier,
            .GenericTypeExpr,
            => {},
            else => {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Contract '{s}' must be pure: expression kind '{s}' is not allowed",
                    .{ clause_kind, @tagName(expr.*) },
                );
                defer self.allocator.free(msg);
                try self.addError(msg, loc);
            },
        }
    }

    fn checkFunctionContracts(self: *TypeChecker, fn_decl: *const ast.FnDecl) TypeError!void {
        if (fn_decl.requires_clauses.len == 0 and fn_decl.ensures_clauses.len == 0) return;

        // Contracts are always checked outside `unsafe` contexts so even an
        // `unsafe fn` cannot place unsafe operations inside its specification.
        const saved_unsafe_depth = self.unsafe_depth;
        self.unsafe_depth = 0;
        defer self.unsafe_depth = saved_unsafe_depth;

        for (fn_decl.requires_clauses) |clause| {
            const clause_loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();
            const errors_before = self.errors.items.len;
            try self.checkContractPurity(clause.condition, "requires", clause_loc);
            if (self.errors.items.len > errors_before) continue;

            const cond_type = self.synthesizeExpression(clause.condition) catch |err| blk: {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
                break :blk Type.Unknown;
            };
            if (cond_type != .Bool and cond_type != .Unknown) {
                try self.addError("Contract 'requires' condition must have type bool", clause_loc);
            }
        }

        const return_type = self.current_function_return_type orelse Type.Void;
        for (fn_decl.ensures_clauses) |clause| {
            const clause_loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();

            const outer_env_ptr = try self.allocator.create(TypeEnvironment);
            var ensures_env_installed = false;
            errdefer if (!ensures_env_installed) self.allocator.destroy(outer_env_ptr);
            outer_env_ptr.* = self.env;
            var ensures_env = TypeEnvironment.init(self.allocator);
            errdefer if (!ensures_env_installed) ensures_env.deinit();
            ensures_env.parent = outer_env_ptr;

            if (clause.result_binding) |binding_name| {
                try ensures_env.define(binding_name, return_type);
            } else if (outer_env_ptr.get("result") == null) {
                try ensures_env.define("result", return_type);
            }

            self.env = ensures_env;
            ensures_env_installed = true;
            defer {
                self.env.deinit();
                self.env = outer_env_ptr.*;
                self.allocator.destroy(outer_env_ptr);
            }

            const errors_before = self.errors.items.len;
            try self.checkContractPurity(clause.condition, "ensures", clause_loc);
            if (self.errors.items.len > errors_before) continue;

            const cond_type = self.synthesizeExpression(clause.condition) catch |err| blk: {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
                break :blk Type.Unknown;
            };
            if (cond_type != .Bool and cond_type != .Unknown) {
                try self.addError("Contract 'ensures' condition must have type bool", clause_loc);
            }
        }
    }

    /// Seed the intra-procedural overflow, null-safety, and bounds trackers with
    /// sound facts stated in `requires` clauses (RFC 0002 Phase 2).
    fn seedTrackersFromContracts(self: *TypeChecker, fn_decl: *const ast.FnDecl) TypeError!void {
        if (fn_decl.requires_clauses.len == 0) return;

        var interner = contract_verifier.KeyInterner.init(self.allocator);
        defer interner.deinit();

        var state = contract_verifier.FactState.init(self.allocator, &interner);
        defer state.deinit();

        for (fn_decl.params) |param| {
            if (contract_verifier.intervalForTypeName(param.type_name)) |iv| {
                try state.tightenInterval(param.name, iv);
            }
        }

        for (fn_decl.requires_clauses) |clause| {
            try state.assumeCondition(clause.condition, false);
        }

        if (state.unreachable_path) return;

        // Propagate tightened integer intervals into `overflow_tracker` and
        // non-null proofs into `null_safety_tracker`.
        for (fn_decl.params) |param| {
            if (state.intervals.get(param.name)) |iv| {
                // Only seed when the contract actually tightened the parameter's
                // natural machine range (avoiding spurious full-width range errors
                // on unconstrained parameters).
                const natural = contract_verifier.intervalForTypeName(param.type_name);
                const tightened = if (natural) |nat|
                    (iv.min > nat.min or iv.max < nat.max)
                else
                    (iv.min > contract_verifier.Interval.min_bound or iv.max < contract_verifier.Interval.max_bound);
                if (tightened) {
                    try self.overflow_tracker.setRange(param.name, overflow_detection.ValueRange.init(iv.min, iv.max));
                }
            }
            if (state.non_null.contains(param.name)) {
                try self.null_safety_tracker.setNullability(param.name, .NonNull);
            }
            const len_key = try interner.internLen(param.name);
            if (state.intervals.get(len_key)) |len_iv| {
                if (len_iv.min == len_iv.max and len_iv.min >= 0 and len_iv.min <= std.math.maxInt(usize)) {
                    try self.bounds_tracker.setBounds(param.name, bounds_checking.BoundsInfo.constant(@intCast(len_iv.min)));
                } else if (len_iv.min > 0 and len_iv.min <= std.math.maxInt(usize)) {
                    var binfo = bounds_checking.BoundsInfo.unknown();
                    binfo.min_length = @intCast(len_iv.min);
                    if (len_iv.max >= len_iv.min and len_iv.max <= std.math.maxInt(usize)) {
                        binfo.max_length = @intCast(len_iv.max);
                    }
                    try self.bounds_tracker.setBounds(param.name, binfo);
                }
            }
        }
    }

    fn checkTestDecl(self: *TypeChecker, test_decl: *const ast.ItTestDecl) TypeError!void {
        self.ownership_tracker.clearFlowFacts();
        self.null_safety_tracker.clearFlowFacts();
        self.bounds_tracker.clearFlowFacts();
        self.overflow_tracker.clearFlowFacts();
        self.drop_safety_tracker.clearFlowFacts();
        self.uninitialized_vars.clearRetainingCapacity();
        self.pointer_aliases.clearRetainingCapacity();
        self.ownership_tracker.enterScope();
        var ownership_scope_active = true;
        defer if (ownership_scope_active) self.ownership_tracker.exitScope();
        try self.drop_safety_tracker.enterScope();
        var drop_scope_exited = false;
        defer if (!drop_scope_exited) {
            self.drop_safety_tracker.exitScope(test_decl.node.loc) catch {};
        };

        const saved_env_ptr = try self.allocator.create(TypeEnvironment);
        saved_env_ptr.* = self.env;
        var test_env = TypeEnvironment.init(self.allocator);
        test_env.parent = saved_env_ptr;
        self.env = test_env;
        defer {
            self.env.deinit();
            self.env = saved_env_ptr.*;
            self.allocator.destroy(saved_env_ptr);
            if (ownership_scope_active) {
                ownership_scope_active = false;
                self.ownership_tracker.exitScope();
            }
        }

        try self.checkBlock(test_decl.body);
        drop_scope_exited = true;
        try self.drop_safety_tracker.exitScope(test_decl.node.loc);
    }

    /// Process an import declaration by loading and parsing the imported module
    /// and registering the imported types/functions in the current environment
    fn processImport(self: *TypeChecker, import_decl: *const ast.ImportDecl) !?Type {
        // Build module path key for caching
        var path_key = std.ArrayList(u8).empty;
        defer path_key.deinit(self.allocator);
        for (import_decl.path, 0..) |segment, i| {
            if (i > 0) try path_key.append(self.allocator, '/');
            try path_key.appendSlice(self.allocator, segment);
        }

        // Resolve module file path
        const file_path = try self.resolveModulePath(import_decl.path);
        defer self.allocator.free(file_path);

        if (!self.loaded_modules.contains(path_key.items)) {
            const key_copy = try self.allocator.dupe(u8, path_key.items);
            errdefer self.allocator.free(key_copy);
            try self.loaded_modules.put(key_copy, true);
        }

        // Read the module source file
        const io_val = self.io orelse return error.IoNotInitialized;
        const source = try Io.Dir.cwd().readFileAlloc(io_val, file_path, self.allocator, .unlimited);
        defer self.allocator.free(source);

        // Cross-frontend TypeScript / `.d.ts` import via `d_ts.Loader`.
        if (isTypeScriptImportPath(file_path)) {
            return try self.processTypeScriptImport(import_decl, file_path, source);
        }

        // Tokenize
        var lexer = Lexer.init(self.allocator, source);
        var tokens = try lexer.tokenize();
        defer tokens.deinit(self.allocator);

        // Parse
        var parser = try Parser.init(self.allocator, tokens.items);
        defer parser.deinit();

        // Set source root for module resolution based on the imported file path
        parser.module_resolver.setSourceRoot(file_path) catch {};

        const program = try parser.parse();
        defer program.deinit(self.allocator);

        var namespace_fields = std.ArrayList(Type.StructType.Field).empty;
        defer namespace_fields.deinit(self.allocator);

        // Pre-register the imported module's own structs, enums, and type
        // aliases in a temporary local table so exported signatures (e.g., an
        // `export struct` containing a module-private helper struct field)
        // resolve without leaking private names into the caller's scope.
        var local_types = std.StringHashMap(Type).init(self.allocator);
        defer local_types.deinit();
        for (program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |struct_decl| {
                    try local_types.put(struct_decl.name, Type{ .Struct = .{
                        .name = try self.ownString(struct_decl.name),
                        .fields = &.{},
                    } });
                },
                .EnumDecl => |enum_decl| {
                    try local_types.put(enum_decl.name, Type{ .Enum = .{
                        .name = try self.ownString(enum_decl.name),
                        .variants = &.{},
                    } });
                },
                else => {},
            }
        }
        const prev_local_types = self.module_local_types;
        self.module_local_types = &local_types;
        defer self.module_local_types = prev_local_types;

        for (program.statements) |stmt| {
            if (stmt == .TypeAliasDecl) {
                const alias_decl = stmt.TypeAliasDecl;
                const resolved_alias = try self.parseTypeName(alias_decl.target_type);
                if (resolved_alias != .Unknown) {
                    try local_types.put(alias_decl.name, resolved_alias);
                }
            }
        }

        // Populate full field/variant layouts for every module-local struct and
        // enum (including non-public helper types referenced by exported structs)
        // before building the public namespace so exported structs never embed
        // empty stub helper types with zero fields.
        for (program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |struct_decl| {
                    const resolved = try self.importedStructType(struct_decl);
                    try local_types.put(struct_decl.name, resolved);
                },
                .EnumDecl => |enum_decl| {
                    const resolved = try self.importedEnumType(enum_decl);
                    try local_types.put(enum_decl.name, resolved);
                },
                else => {},
            }
        }

        // Build a typed namespace from public declarations. Selective imports
        // additionally bind their requested names directly in the caller.
        for (program.statements) |stmt| {
            switch (stmt) {
                .StructDecl => |struct_decl| {
                    if (!struct_decl.is_public) continue;
                    const exported_type = try self.importedStructType(struct_decl);
                    try local_types.put(struct_decl.name, exported_type);
                    try namespace_fields.append(self.allocator, .{
                        .name = try self.ownString(struct_decl.name),
                        .type = exported_type,
                    });
                    if (importRequested(import_decl.imports, struct_decl.name))
                        try self.env.define(struct_decl.name, exported_type);
                },
                .EnumDecl => |enum_decl| {
                    if (!enum_decl.is_public) continue;
                    const exported_type = try self.importedEnumType(enum_decl);
                    try local_types.put(enum_decl.name, exported_type);
                    try namespace_fields.append(self.allocator, .{
                        .name = try self.ownString(enum_decl.name),
                        .type = exported_type,
                    });
                    if (importRequested(import_decl.imports, enum_decl.name))
                        try self.env.define(enum_decl.name, exported_type);
                },
                .TypeAliasDecl => |alias_decl| {
                    if (!alias_decl.is_public) continue;
                    const exported_type = try self.parseDeclaredType(alias_decl.target_type, alias_decl.node.loc);
                    try local_types.put(alias_decl.name, exported_type);
                    try namespace_fields.append(self.allocator, .{
                        .name = try self.ownString(alias_decl.name),
                        .type = exported_type,
                    });
                    if (importRequested(import_decl.imports, alias_decl.name))
                        try self.env.define(alias_decl.name, exported_type);
                },
                .FnDecl => |fn_decl| {
                    if (!fn_decl.is_public and !fn_decl.is_exported) continue;
                    const exported_type = try self.functionTypeFromDecl(fn_decl);
                    try namespace_fields.append(self.allocator, .{
                        .name = try self.ownString(fn_decl.name),
                        .type = exported_type,
                    });
                    if (importRequested(import_decl.imports, fn_decl.name))
                        try self.env.define(fn_decl.name, exported_type);
                },
                .LetDecl => |let_decl| {
                    if (!let_decl.is_public) continue;
                    const exported_type = if (let_decl.type_name) |type_name|
                        try self.parseDeclaredType(type_name, let_decl.node.loc)
                    else
                        Type.Unknown;
                    try namespace_fields.append(self.allocator, .{
                        .name = try self.ownString(let_decl.name),
                        .type = exported_type,
                    });
                    if (importRequested(import_decl.imports, let_decl.name))
                        try self.env.define(let_decl.name, exported_type);
                },
                else => {},
            }
        }

        const fields = try namespace_fields.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(fields);
        const namespace_name = import_decl.alias orelse
            if (import_decl.path.len > 0) import_decl.path[import_decl.path.len - 1] else "module";
        return Type{ .Struct = .{ .name = namespace_name, .fields = fields } };
    }

    fn isTypeScriptImportPath(file_path: []const u8) bool {
        return std.mem.endsWith(u8, file_path, ".d.ts") or
            std.mem.endsWith(u8, file_path, ".ts") or
            std.mem.endsWith(u8, file_path, ".mts") or
            std.mem.endsWith(u8, file_path, ".cts") or
            std.mem.endsWith(u8, file_path, ".d.mts") or
            std.mem.endsWith(u8, file_path, ".d.cts");
    }

    fn processTypeScriptImport(
        self: *TypeChecker,
        import_decl: *const ast.ImportDecl,
        file_path: []const u8,
        source: []const u8,
    ) !Type {
        var loader = d_ts.Loader.init();
        defer loader.deinit(self.allocator);

        const loaded = try loader.loadSource(self.allocator, file_path, source);

        var namespace_fields = std.ArrayList(Type.StructType.Field).empty;
        defer namespace_fields.deinit(self.allocator);

        for (loaded.exports) |ex| {
            const exported_type: Type = switch (ex.kind) {
                .function => blk: {
                    var params = try self.allocator.alloc(Type, ex.params.len);
                    var params_tracked = false;
                    errdefer if (!params_tracked) self.allocator.free(params);
                    var required: usize = 0;
                    for (ex.params, 0..) |p, idx| {
                        params[idx] = try self.parseTypeName(p.home_type);
                        if (!p.optional) required += 1;
                    }
                    const ret_ptr = try self.allocator.create(Type);
                    var ret_tracked = false;
                    errdefer if (!ret_tracked) self.allocator.destroy(ret_ptr);
                    ret_ptr.* = try self.parseTypeName(ex.return_type);
                    try self.allocated_types.append(self.allocator, ret_ptr);
                    ret_tracked = true;
                    try self.allocated_slices.append(self.allocator, params);
                    params_tracked = true;
                    break :blk Type{
                        .Function = .{
                            .params = params,
                            .return_type = ret_ptr,
                            .required_params = required,
                        },
                    };
                },
                .variable, .type_alias => try self.parseTypeName(ex.return_type),
                .struct_type => blk: {
                    var fields_list = std.ArrayList(Type.StructType.Field).empty;
                    defer fields_list.deinit(self.allocator);
                    for (ex.fields) |f| {
                        try fields_list.append(self.allocator, .{
                            .name = try self.ownString(f.name),
                            .type = try self.parseTypeName(f.home_type),
                        });
                    }
                    const owned_fields = try fields_list.toOwnedSlice(self.allocator);
                    try self.env.trackAllocation(owned_fields);
                    break :blk Type{
                        .Struct = .{
                            .name = try self.ownString(ex.name),
                            .fields = owned_fields,
                        },
                    };
                },
                .enum_type => blk: {
                    var variants_list = std.ArrayList(Type.EnumType.Variant).empty;
                    defer variants_list.deinit(self.allocator);
                    for (ex.variants) |v| {
                        try variants_list.append(self.allocator, .{
                            .name = try self.ownString(v),
                            .data_type = null,
                        });
                    }
                    const owned_variants = try variants_list.toOwnedSlice(self.allocator);
                    try self.env.trackAllocation(owned_variants);
                    break :blk Type{
                        .Enum = .{
                            .name = try self.ownString(ex.name),
                            .variants = owned_variants,
                        },
                    };
                },
            };

            const owned_export_name = try self.ownString(ex.name);
            try namespace_fields.append(self.allocator, .{
                .name = owned_export_name,
                .type = exported_type,
            });
            if (importRequested(import_decl.imports, ex.name)) {
                try self.env.define(ex.name, exported_type);
                try self.ts_imported_symbols.put(owned_export_name, {});
            }
        }

        const fields = try namespace_fields.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(fields);
        const raw_ns = import_decl.alias orelse
            if (import_decl.path.len > 0) import_decl.path[import_decl.path.len - 1] else "module";
        const owned_ns = try self.ownString(raw_ns);
        try self.ts_imported_namespaces.put(owned_ns, {});
        return Type{ .Struct = .{ .name = owned_ns, .fields = fields } };
    }

    fn ownString(self: *TypeChecker, value: []const u8) ![]const u8 {
        const copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(copy);
        try self.owned_strings.append(self.allocator, copy);
        return copy;
    }

    fn importRequested(imports: ?[]const []const u8, name: []const u8) bool {
        const requested = imports orelse return false;
        for (requested) |candidate| {
            if (std.mem.eql(u8, candidate, name)) return true;
        }
        return false;
    }

    fn importedStructType(self: *TypeChecker, declaration: *const ast.StructDecl) !Type {
        var fields = std.ArrayList(Type.StructType.Field).empty;
        defer fields.deinit(self.allocator);
        for (declaration.fields) |field| {
            try fields.append(self.allocator, .{
                .name = try self.ownString(field.name),
                .type = try self.parseDeclaredType(field.type_name, field.loc),
            });
        }
        const owned_fields = try fields.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(owned_fields);
        const owned_name = try self.ownString(declaration.name);
        const base_struct_type = Type{ .Struct = .{
            .name = owned_name,
            .fields = owned_fields,
        } };
        var methods = std.ArrayList(Type.StructType.Field).empty;
        defer methods.deinit(self.allocator);
        for (declaration.methods) |method| {
            if (!method.is_public and !method.is_exported) continue;
            try methods.append(self.allocator, .{
                .name = try self.ownString(method.name),
                .type = try self.methodTypeFromDecl(method, base_struct_type, true),
            });
        }
        const owned_methods = try methods.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(owned_methods);
        return Type{ .Struct = .{
            .name = owned_name,
            .fields = owned_fields,
            .methods = owned_methods,
        } };
    }

    fn importedEnumType(self: *TypeChecker, declaration: *const ast.EnumDecl) !Type {
        var variants = std.ArrayList(Type.EnumType.Variant).empty;
        defer variants.deinit(self.allocator);
        for (declaration.variants) |variant| {
            try variants.append(self.allocator, .{
                .name = try self.ownString(variant.name),
                .data_type = if (variant.data_type) |type_name|
                    try self.parseDeclaredType(type_name, declaration.node.loc)
                else
                    null,
            });
        }
        const owned_variants = try variants.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(owned_variants);
        const owned_name = try self.ownString(declaration.name);
        const base_enum_type = Type{ .Enum = .{
            .name = owned_name,
            .variants = owned_variants,
        } };
        var methods = std.ArrayList(Type.StructType.Field).empty;
        defer methods.deinit(self.allocator);
        for (declaration.methods) |method| {
            if (!method.is_public and !method.is_exported) continue;
            try methods.append(self.allocator, .{
                .name = try self.ownString(method.name),
                .type = try self.methodTypeFromDecl(method, base_enum_type, true),
            });
        }
        const owned_methods = try methods.toOwnedSlice(self.allocator);
        try self.env.trackAllocation(owned_methods);
        return Type{ .Enum = .{
            .name = owned_name,
            .variants = owned_variants,
            .methods = owned_methods,
        } };
    }

    /// Resolve module path to file path
    fn resolveModulePath(self: *TypeChecker, path_segments: []const []const u8) ![]const u8 {
        var resolver = try ModuleResolver.init(self.allocator, self.io);
        defer resolver.deinit();

        if (self.source_path) |source_path| {
            try resolver.setSourceRoot(source_path);
        }

        const resolved = resolver.resolve(path_segments) catch |err| switch (err) {
            error.ModuleNotFound => return error.FileNotFound,
            else => return err,
        };
        return self.allocator.dupe(u8, resolved.file_path);
    }

    fn checkStatement(self: *TypeChecker, stmt: ast.Stmt) TypeError!void {
        switch (stmt) {
            .LetDecl => |decl| {
                if (decl.value) |value| {
                    // BIDIRECTIONAL CHECKING: If type annotation exists, CHECK the value
                    // Otherwise, SYNTHESIZE the type from the value
                    // A binding is entered into scope even when its
                    // initializer cannot be typed. Previously a failure here
                    // propagated out of this arm and `env.define` below never
                    // ran, so the name simply did not exist — and every later
                    // use of it reported "Undefined variable", pointing at the
                    // use rather than at the initializer that actually failed.
                    // One un-inferable `let` produced fifteen errors in
                    // home-os's vmm.home, none of them at the real cause.
                    //
                    // Failed synthesis binds Unknown after the primary
                    // diagnostic so later uses do not cascade. Void remains
                    // the real unit type and is never an error placeholder.
                    const value_type = if (decl.type_name) |type_name| blk: {
                        const declared_type = try self.parseDeclaredType(type_name, decl.node.loc);
                        // CHECK mode: propagate the declared type as a
                        // hint into the initializer so numeric literals
                        // and array literals adopt the destination
                        // element type instead of their isolated
                        // default. The synthesized value type is then
                        // validated against the declared type the same
                        // way `checkExpression` did.
                        const synthesized = self.inferExpressionWithHint(value, declared_type) catch {
                            break :blk declared_type;
                        };
                        self.checkExpressionAgainst(value, declared_type, synthesized) catch {};
                        break :blk declared_type;
                    } else blk: {
                        // Zig-style primitive type alias: `pub const AudioSample = i16;`
                        if (value.* == .Identifier and isPrimitiveTypeName(value.Identifier.name)) {
                            const alias_type = try self.parseTypeName(value.Identifier.name);
                            try self.env.define(decl.name, alias_type);
                            return;
                        }
                        // SYNTHESIS mode: infer type from value.
                        break :blk self.synthesizeExpression(value) catch Type.Unknown;
                    };

                    // If the value is an identifier, mark it as moved (if movable)
                    if (value.* == .Identifier) {
                        const id_name = value.Identifier.name;
                        self.ownership_tracker.markMoved(id_name) catch |err| {
                            if (err != error.UseAfterMove and err != error.MoveWhileBorrowed) return err;
                        };
                        try self.drop_safety_tracker.markMoved(id_name);
                    }

                    // Record pointer-aliasing: `let p = &local` (or any
                    // wrapper such as `&local as *u8`,
                    // `@ptrFromInt(&local)`) makes `p` an alias of
                    // `local` for may-uninit dataflow. Subsequent
                    // initialisations through `p` (`*p = …`, `p.f =
                    // …`, `&p` handed to a callee) clear `local`'s
                    // may-uninit bit. Conservative: we only record the
                    // alias when the rhs is a clear AddressOf-of-local.
                    // `let q = p` propagates an existing alias so chains
                    // (`let q = p` after `let p = &local`) still work.
                    if (addressOfTarget(value)) |target_local| {
                        try self.pointer_aliases.put(decl.name, target_local);
                    } else if (value.* == .Identifier) {
                        if (self.pointer_aliases.get(value.Identifier.name)) |chained| {
                            try self.pointer_aliases.put(decl.name, chained);
                        }
                    }

                    try self.env.define(decl.name, value_type);
                    if (isUndefinedLiteral(value)) {
                        try self.uninitialized_vars.put(decl.name, decl.node.loc);
                    }
                    try self.null_safety_tracker.setNullability(
                        decl.name,
                        nullabilityForBinding(value_type, value),
                    );
                    if (value.* == .ArrayLiteral) {
                        try self.bounds_tracker.setBounds(
                            decl.name,
                            bounds_checking.BoundsInfo.constant(value.ArrayLiteral.elements.len),
                        );
                    } else if (value.* == .ArrayRepeat) {
                        self.bounds_tracker.forgetBounds(decl.name);
                        if (value.ArrayRepeat.count_expr) |count| {
                            if (self.knownIntegerRange(count)) |range| {
                                if (range.min == range.max) {
                                    if (std.math.cast(usize, range.min)) |length| {
                                        try self.bounds_tracker.setBounds(decl.name, bounds_checking.BoundsInfo.constant(length));
                                    }
                                }
                            }
                        }
                    } else if (value.* == .Identifier) {
                        const source_bounds = self.bounds_tracker.getBounds(value.Identifier.name);
                        if (source_bounds.known_length) |_| {
                            try self.bounds_tracker.setBounds(decl.name, source_bounds);
                        } else {
                            self.bounds_tracker.forgetBounds(decl.name);
                        }
                    } else {
                        self.bounds_tracker.forgetBounds(decl.name);
                    }
                    if (self.knownIntegerRange(value)) |range| {
                        try self.overflow_tracker.setRange(decl.name, range);
                    } else {
                        self.overflow_tracker.forgetRange(decl.name);
                    }
                    // Track ownership of the new variable
                    try self.ownership_tracker.define(decl.name, value_type, decl.node.loc);
                    try self.registerDropVariable(decl.name, value_type);
                } else if (decl.type_name) |type_name| {
                    const var_type = try self.parseDeclaredType(type_name, decl.node.loc);
                    try self.env.define(decl.name, var_type);
                    try self.null_safety_tracker.setNullability(decl.name, nullabilityForType(var_type));
                    self.bounds_tracker.forgetBounds(decl.name);
                    self.overflow_tracker.forgetRange(decl.name);
                    try self.ownership_tracker.define(decl.name, var_type, decl.node.loc);
                    try self.registerDropVariable(decl.name, var_type);
                    // Remember the declaration so a subsequent read
                    // before any assignment can surface a warning.
                    try self.uninitialized_vars.put(decl.name, decl.node.loc);
                }
            },
            .TupleDestructureDecl => |decl| {
                // Handle tuple destructuring: let (a, b, c) = tuple_expr
                const value_type = try self.inferExpression(decl.value);

                if (value_type != .Tuple) {
                    try self.addError("Tuple destructuring requires a tuple value", decl.node.loc);
                    return error.TypeMismatch;
                }
                if (value_type.Tuple.element_types.len != decl.names.len) {
                    try self.addError("Tuple destructuring binding count does not match tuple length", decl.node.loc);
                    return error.TypeMismatch;
                }

                for (decl.names, value_type.Tuple.element_types) |name, element_type| {
                    try self.env.define(name, element_type);
                    try self.ownership_tracker.define(name, element_type, decl.node.loc);
                }

                // Mark original value as moved if applicable
                if (decl.value.* == .Identifier) {
                    const id_name = decl.value.Identifier.name;
                    self.ownership_tracker.markMoved(id_name) catch |err| {
                        if (err != error.UseAfterMove and err != error.MoveWhileBorrowed) return err;
                    };
                }
            },
            .FnDecl => |fn_decl| {
                try self.checkFunctionDecl(fn_decl, null);
            },
            .ReturnStmt => |return_stmt| {
                const expected = self.current_function_return_type orelse {
                    try self.addError("Return statement outside of a function", return_stmt.node.loc);
                    return error.TypeMismatch;
                };

                if (return_stmt.value) |value| {
                    try self.checkExpression(value, expected);
                } else if (!expected.equals(Type.Void) and
                    !(expected == .Result and expected.Result.ok_type.equals(Type.Void)))
                {
                    try self.addTypeMismatchError(expected, Type.Void, return_stmt.node.loc);
                    return error.TypeMismatch;
                }
            },
            .BlockStmt => |block| {
                try self.checkBlock(block);
            },
            .AssertStmt => |assert_stmt| {
                try self.checkExpression(assert_stmt.condition, Type.Bool);
                if (assert_stmt.message) |message| {
                    _ = try self.inferExpression(message);
                }
            },
            .MatchStmt => |match_stmt| {
                try self.checkMatchStatement(match_stmt);
            },
            .TraitDecl => |trait_decl| {
                for (trait_decl.super_traits) |super_trait| {
                    if (!self.trait_declarations.contains(super_trait)) {
                        try self.addError("Undefined super trait", trait_decl.node.loc);
                    }
                }
                for (trait_decl.methods) |method| {
                    if (method.default_body) |body| try self.checkBlock(body);
                }
            },
            .ImplDecl => |impl_decl| {
                const owner = try self.attachStructMethods(impl_decl.for_type, impl_decl.methods, true);
                if (impl_decl.trait_name) |trait_name| {
                    if (self.trait_declarations.get(trait_name)) |trait_decl| {
                        try self.checkImplSignatures(impl_decl, trait_decl);
                    } else {
                        try self.addError("Implementation references an undefined trait", impl_decl.node.loc);
                    }
                }
                for (impl_decl.methods) |method| {
                    try self.checkFunctionDecl(method, owner);
                }
            },
            .ExtendDecl => |extend_decl| {
                const owner = try self.attachStructMethods(extend_decl.target_type, extend_decl.methods, true);
                for (extend_decl.methods) |method| {
                    try self.checkFunctionDecl(method, owner);
                }
            },
            .IfStmt => |if_stmt| {
                // Check condition is boolean, optional, or unknown after a
                // primary diagnostic,
                // or any integer/reference type. Kernel code uses
                // C-style `if (flag)` and `if (count)` pervasively.
                const cond_type = try self.inferExpression(if_stmt.condition);
                const cond_ok = cond_type == .Unknown or cond_type.equals(Type.Bool) or
                    cond_type == .Optional or isIntegerType(cond_type) or
                    cond_type == .Reference or cond_type == .MutableReference;
                if (!cond_ok) {
                    try self.addError("If condition must be boolean or optional", if_stmt.node.loc);
                    return error.TypeMismatch;
                }

                // Snapshot of the uninitialized set so we can merge
                // per-branch initialization effects after each branch
                // runs. Without this, an assignment in the then branch
                // would "leak out" and make the variable appear
                // unconditionally initialized after the if.
                var pre_uninit = try self.cloneUninitSet();
                defer pre_uninit.deinit();

                // Check then block in its own ownership scope so outer borrows are never wiped!
                self.ownership_tracker.enterScope();
                for (if_stmt.then_block.statements) |then_stmt| {
                    self.checkStatement(then_stmt) catch |err| {
                        if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                            self.ownership_tracker.exitScope();
                            return err;
                        }
                    };
                }
                var after_then = try self.cloneUninitSet();
                defer after_then.deinit();
                // Restore state so the else branch sees the pre-if view.
                try self.replaceUninitSet(&pre_uninit);
                // Release borrows at end of then block
                self.ownership_tracker.exitScope();

                // Check else block if present
                if (if_stmt.else_block) |else_block| {
                    self.ownership_tracker.enterScope();
                    for (else_block.statements) |else_stmt| {
                        self.checkStatement(else_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                self.ownership_tracker.exitScope();
                                return err;
                            }
                        };
                    }
                    var after_else = try self.cloneUninitSet();
                    defer after_else.deinit();
                    // After an if/else: a variable is still uninitialized
                    // iff it was uninitialized in *either* branch. This is
                    // the classic meet for may-uninitialized dataflow.
                    try self.unionUninitSets(&after_then, &after_else);
                    // Release borrows at end of else block
                    self.ownership_tracker.exitScope();
                } else {
                    // No else: assume the then branch didn't run, so the
                    // pre-if uninitialized set is still authoritative.
                    // (after_then effects are discarded.)
                }
                // Invalidate constant overflow ranges for variables assigned in either branch
                // so a branch-local assignment never leaves stale pre-branch ranges.
                self.forgetAssignedOverflowRangesInBlock(if_stmt.then_block);
                if (if_stmt.else_block) |else_block| {
                    self.forgetAssignedOverflowRangesInBlock(else_block);
                }
            },
            .IfLetStmt => |if_let_stmt| {
                // Check the value expression and derive the unwrapped payload type.
                const value_type = try self.inferExpression(if_let_stmt.value);
                const binding_type: Type = blk: {
                    switch (value_type) {
                        .Optional => |inner| break :blk inner.*,
                        .Result => |res| {
                            if (std.mem.eql(u8, if_let_stmt.pattern, "Err")) {
                                break :blk res.err_type.*;
                            }
                            break :blk res.ok_type.*;
                        },
                        .Enum => |e| {
                            for (e.variants) |v| {
                                if (std.mem.eql(u8, v.name, if_let_stmt.pattern)) {
                                    break :blk v.data_type orelse value_type;
                                }
                            }
                            break :blk Type.Unknown;
                        },
                        .Union => |u| {
                            for (u.variants) |v| {
                                if (std.mem.eql(u8, v.name, if_let_stmt.pattern)) {
                                    break :blk v.data_type orelse value_type;
                                }
                            }
                            break :blk Type.Unknown;
                        },
                        else => break :blk Type.Unknown,
                    }
                };

                // Save current env pointer for parent scope lookup
                const saved_env_ptr = try self.allocator.create(TypeEnvironment);
                var let_env_installed = false;
                errdefer if (!let_env_installed) self.allocator.destroy(saved_env_ptr);
                saved_env_ptr.* = self.env;

                // Create new scope for the binding variable with parent link
                var let_env = TypeEnvironment.init(self.allocator);
                errdefer if (!let_env_installed) let_env.deinit();
                let_env.parent = saved_env_ptr;

                // Define the binding variable with the derived payload type
                if (if_let_stmt.binding) |binding| {
                    try let_env.define(binding, binding_type);
                }

                // Check then block with binding scope (always deinit child env before restoring)
                self.env = let_env;
                let_env_installed = true;
                self.ownership_tracker.enterScope();
                {
                    defer {
                        self.ownership_tracker.exitScope();
                        self.env.deinit();
                        self.env = saved_env_ptr.*;
                        self.allocator.destroy(saved_env_ptr);
                    }
                    if (if_let_stmt.binding) |binding| {
                        try self.ownership_tracker.define(binding, binding_type, if_let_stmt.node.loc);
                        try self.null_safety_tracker.setNullability(binding, nullabilityForType(binding_type));
                    }
                    for (if_let_stmt.then_block.statements) |then_stmt| {
                        self.checkStatement(then_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                return err;
                            }
                        };
                    }
                }
                self.forgetAssignedOverflowRangesInBlock(if_let_stmt.then_block);

                // Check else block if present
                if (if_let_stmt.else_block) |else_block| {
                    for (else_block.statements) |else_stmt| {
                        self.checkStatement(else_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                return err;
                            }
                        };
                    }
                    self.forgetAssignedOverflowRangesInBlock(else_block);
                }
            },
            .WhileStmt => |while_stmt| {
                // Invalidate flow-sensitive ranges for any variable mutated inside the loop
                // so a loop counter initialized to 0 before the loop does not keep a stale [0, 0].
                self.forgetAssignedOverflowRangesInBlock(while_stmt.body);
                if (while_stmt.continue_expr) |cexpr| {
                    self.forgetAssignedOverflowRangesInExpr(cexpr);
                }
                // Check condition is boolean or optional (optionals are truthy if Some, falsy if None)
                const cond_type = try self.inferExpression(while_stmt.condition);
                if (cond_type != .Unknown and !cond_type.equals(Type.Bool) and cond_type != .Optional) {
                    try self.addError("While condition must be boolean or optional", while_stmt.node.loc);
                    return error.TypeMismatch;
                }

                // A while loop may execute 0 times, so initializations inside the
                // body cannot clear pre-loop `uninitialized_vars` after the loop.
                var pre_loop_uninit = try self.uninitialized_vars.clone();
                defer pre_loop_uninit.deinit();

                // Check body
                for (while_stmt.body.statements) |body_stmt| {
                    self.checkStatement(body_stmt) catch |err| {
                        if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                            return err;
                        }
                    };
                }

                // Type-check the optional continue-expression so any name
                // references and type errors inside it are surfaced.
                if (while_stmt.continue_expr) |cexpr| {
                    _ = self.inferExpression(cexpr) catch |err| {
                        if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                            return err;
                        }
                    };
                    self.forgetAssignedOverflowRangesInExpr(cexpr);
                }
                self.forgetAssignedOverflowRangesInBlock(while_stmt.body);

                self.uninitialized_vars.clearRetainingCapacity();
                var pre_it = pre_loop_uninit.iterator();
                while (pre_it.next()) |entry| {
                    try self.uninitialized_vars.put(entry.key_ptr.*, entry.value_ptr.*);
                }
            },
            .ForStmt => |for_stmt| {
                // Invalidate ranges for outer variables mutated inside the loop body
                self.forgetAssignedOverflowRangesInBlock(for_stmt.body);

                // Infer the type of the iterable
                const iterable_type = try self.inferExpression(for_stmt.iterable);

                // A for loop may execute 0 times, so snapshot/restore uninitialized_vars.
                var pre_loop_uninit = try self.uninitialized_vars.clone();
                defer pre_loop_uninit.deinit();

                // Save current env pointer for parent scope lookup
                const saved_env_ptr = try self.allocator.create(TypeEnvironment);
                var loop_env_installed = false;
                errdefer if (!loop_env_installed) self.allocator.destroy(saved_env_ptr);
                saved_env_ptr.* = self.env;

                // Create new scope for loop variable with parent link
                var loop_env = TypeEnvironment.init(self.allocator);
                errdefer if (!loop_env_installed) loop_env.deinit();
                loop_env.parent = saved_env_ptr;

                // Define iterator variable with appropriate type
                // For integer iterable, iterator is int
                // For array iterable, iterator is the element type
                const iterator_type = if (iterable_type == .Array)
                    iterable_type.Array.element_type.*
                else
                    Type.Int;
                // `for i, item in items` also binds `i`: for an array, string
                // or integer iterable it is the position, an int, defined
                // before the item as the interpreter does. A map binds its
                // value there, and the checker cannot type that yet, so other
                // iterables are left as they were.
                if (for_stmt.index) |index_name| {
                    if (iterable_type == .Array or iterable_type == .String or isIntegerType(iterable_type)) {
                        try loop_env.define(index_name, Type.Int);
                    }
                }
                try loop_env.define(for_stmt.iterator, iterator_type);

                // Check body with loop scope (always deinit child env before restoring)
                self.env = loop_env;
                loop_env_installed = true;
                {
                    defer {
                        self.env.deinit();
                        self.env = saved_env_ptr.*;
                        self.allocator.destroy(saved_env_ptr);
                    }
                    for (for_stmt.body.statements) |body_stmt| {
                        self.checkStatement(body_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                return err;
                            }
                        };
                    }
                }
                self.forgetAssignedOverflowRangesInBlock(for_stmt.body);

                self.uninitialized_vars.clearRetainingCapacity();
                var pre_it = pre_loop_uninit.iterator();
                while (pre_it.next()) |entry| {
                    try self.uninitialized_vars.put(entry.key_ptr.*, entry.value_ptr.*);
                }
            },
            .StructDecl => |struct_decl| {
                // Build struct type from fields
                var fields = std.ArrayList(Type.StructType.Field).empty;
                defer fields.deinit(self.allocator);

                for (struct_decl.fields) |field| {
                    const field_type = try self.parseDeclaredType(field.type_name, field.loc);
                    try fields.append(self.allocator, .{
                        .name = field.name,
                        .type = field_type,
                        .has_default = field.default_value != null,
                    });
                }

                // Validate packed struct bitfield widths against explicit
                // backing integer type (e.g. `packed struct(u64)`).
                if (struct_decl.layout == .Packed) {
                    if (struct_decl.backing_type) |backing| {
                        if (bitWidthForTypeName(backing)) |backing_bits| {
                            var total_bits: u32 = 0;
                            var all_known = true;
                            for (struct_decl.fields) |field| {
                                if (bitWidthForTypeName(field.type_name)) |field_bits| {
                                    total_bits += field_bits;
                                } else {
                                    all_known = false;
                                    break;
                                }
                            }
                            if (all_known and total_bits > backing_bits) {
                                const msg = try std.fmt.allocPrint(
                                    self.allocator,
                                    "packed struct '{s}' fields require {d} bits, exceeding backing type '{s}' ({d} bits)",
                                    .{ struct_decl.name, total_bits, backing, backing_bits },
                                );
                                defer self.allocator.free(msg);
                                try self.addError(msg, struct_decl.node.loc);
                            }
                        }
                    }
                }

                const fields_slice = try fields.toOwnedSlice(self.allocator);
                // Track the allocated slice for proper cleanup
                try self.env.trackAllocation(fields_slice);

                const base_struct_type = Type{
                    .Struct = .{
                        .name = struct_decl.name,
                        .fields = fields_slice,
                    },
                };
                var methods = std.ArrayList(Type.StructType.Field).empty;
                defer methods.deinit(self.allocator);
                for (struct_decl.methods) |method| {
                    try methods.append(self.allocator, .{
                        .name = method.name,
                        .type = try self.methodTypeFromDecl(method, base_struct_type, true),
                    });
                }
                // Preserve any `impl`/`extend` methods merged during Pass 1 so Pass 2
                // does not clobber them before checking statements that precede the impl block.
                if (self.env.get(struct_decl.name)) |existing| {
                    if (existing == .Struct) {
                        for (existing.Struct.methods) |existing_method| {
                            var already_present = false;
                            for (methods.items) |m| {
                                if (std.mem.eql(u8, m.name, existing_method.name)) {
                                    already_present = true;
                                    break;
                                }
                            }
                            if (!already_present) {
                                try methods.append(self.allocator, existing_method);
                            }
                        }
                    }
                }
                const methods_slice = try methods.toOwnedSlice(self.allocator);
                try self.env.trackAllocation(methods_slice);
                const struct_type = Type{ .Struct = .{
                    .name = struct_decl.name,
                    .fields = fields_slice,
                    .methods = methods_slice,
                } };

                // Register struct type in environment
                try self.env.define(struct_decl.name, struct_type);
                for (struct_decl.methods) |method| {
                    try self.checkFunctionDecl(method, struct_type);
                }
            },
            .EnumDecl => |enum_decl| {
                // Build enum type from variants
                var variants = std.ArrayList(Type.EnumType.Variant).empty;
                defer variants.deinit(self.allocator);

                for (enum_decl.variants) |variant| {
                    var data_type: ?Type = null;
                    if (variant.data_type) |type_name| {
                        data_type = try self.parseDeclaredType(type_name, enum_decl.node.loc);
                    }
                    try variants.append(self.allocator, .{
                        .name = variant.name,
                        .data_type = data_type,
                    });
                }

                const variants_slice = try variants.toOwnedSlice(self.allocator);
                // Track the allocated slice for proper cleanup
                try self.env.trackAllocation(variants_slice);

                const base_enum_type = Type{
                    .Enum = .{
                        .name = enum_decl.name,
                        .variants = variants_slice,
                    },
                };
                var methods = std.ArrayList(Type.StructType.Field).empty;
                defer methods.deinit(self.allocator);
                for (enum_decl.methods) |method| {
                    try methods.append(self.allocator, .{
                        .name = method.name,
                        .type = try self.methodTypeFromDecl(method, base_enum_type, true),
                    });
                }
                const methods_slice = try methods.toOwnedSlice(self.allocator);
                try self.env.trackAllocation(methods_slice);
                const enum_type = Type{
                    .Enum = .{
                        .name = enum_decl.name,
                        .variants = variants_slice,
                        .methods = methods_slice,
                    },
                };

                // Register enum type in environment and check any method bodies.
                try self.env.define(enum_decl.name, enum_type);
                for (enum_decl.methods) |method| {
                    try self.checkFunctionDecl(method, enum_type);
                }
            },
            .TypeAliasDecl => |type_alias| {
                // Resolve the target type
                const target_type = try self.parseDeclaredType(type_alias.target_type, type_alias.node.loc);

                // Register type alias in environment
                try self.env.define(type_alias.name, target_type);
            },
            .ExprStmt => |expr| {
                _ = try self.inferExpression(expr);
            },
            .DoWhileStmt => |do_while| {
                // Invalidate ranges for variables mutated across iterations
                self.forgetAssignedOverflowRangesInBlock(do_while.body);

                // Check body
                for (do_while.body.statements) |body_stmt| {
                    self.checkStatement(body_stmt) catch |err| {
                        if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                            return err;
                        }
                    };
                }

                // Check condition is boolean
                const cond_type = try self.inferExpression(do_while.condition);
                if (!cond_type.equals(Type.Bool)) {
                    try self.addError("Do-while condition must be boolean", do_while.node.loc);
                    return error.TypeMismatch;
                }
                self.forgetAssignedOverflowRangesInBlock(do_while.body);
            },
            .SwitchStmt => |switch_stmt| {
                // Infer the type of the switch value
                const value_type = try self.inferExpression(switch_stmt.value);

                // Check all case patterns and bodies
                for (switch_stmt.cases) |case_clause| {
                    // Check that each case pattern is assignable to the
                    // switch value's type. We mirror the literal-
                    // coercion rules used by `let`, function arguments,
                    // and array elements (issues #21/#22/#26): an
                    // integer literal coerces to any integer type it
                    // fits into, a char literal is fundamentally a
                    // small int and coerces to u8/u16/u32, and a
                    // string literal coerces to a byte-array switch
                    // value. This closes the regression introduced by
                    // #20, where strict type-equality broke valid
                    // kernel switches like `switch (c: u8) { '(' => …
                    // }`.
                    if (!case_clause.is_default) {
                        for (case_clause.patterns) |pattern| {
                            const pattern_type = try self.inferExpression(pattern);
                            if (!self.patternCoercesToSwitchValue(pattern, pattern_type, value_type)) {
                                try self.addError(
                                    "Case pattern type must match switch value type",
                                    case_clause.node.loc,
                                );
                                return error.TypeMismatch;
                            }
                        }
                    }

                    // Check case body statements
                    for (case_clause.body) |body_stmt| {
                        self.checkStatement(body_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                return err;
                            }
                        };
                    }
                    self.forgetAssignedOverflowRangesInStmts(case_clause.body);
                }
            },
            .TryStmt => |try_stmt| {
                // Check try block
                for (try_stmt.try_block.statements) |try_body_stmt| {
                    self.checkStatement(try_body_stmt) catch |err| {
                        if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                            return err;
                        }
                    };
                }
                self.forgetAssignedOverflowRangesInBlock(try_stmt.try_block);

                // Check catch clauses
                for (try_stmt.catch_clauses) |catch_clause| {
                    // Create new scope for error variable if present.
                    // Heap-allocate saved_env_ptr so catch_env.parent points to the
                    // saved outer env rather than self.env (which would create a
                    // self-referential cycle once self.env = catch_env).
                    if (catch_clause.error_name) |error_name| {
                        const saved_env_ptr = try self.allocator.create(TypeEnvironment);
                        saved_env_ptr.* = self.env;

                        var catch_env = TypeEnvironment.init(self.allocator);
                        catch_env.parent = saved_env_ptr;

                        catch_env.define(error_name, Type.String) catch |err| {
                            catch_env.deinit();
                            self.allocator.destroy(saved_env_ptr);
                            return err;
                        };

                        self.env = catch_env;
                        defer {
                            self.env.deinit();
                            self.env = saved_env_ptr.*;
                            self.allocator.destroy(saved_env_ptr);
                        }

                        for (catch_clause.body.statements) |catch_body_stmt| {
                            self.checkStatement(catch_body_stmt) catch |err| {
                                if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                    return err;
                                }
                            };
                        }
                    } else {
                        // No error variable, just check body
                        for (catch_clause.body.statements) |catch_body_stmt| {
                            self.checkStatement(catch_body_stmt) catch |err| {
                                if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                    return err;
                                }
                            };
                        }
                    }
                    self.forgetAssignedOverflowRangesInBlock(catch_clause.body);
                }

                // Check finally block if present
                if (try_stmt.finally_block) |finally_block| {
                    for (finally_block.statements) |finally_stmt| {
                        self.checkStatement(finally_stmt) catch |err| {
                            if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                                return err;
                            }
                        };
                    }
                }
            },
            .DeferStmt => |defer_stmt| {
                // Check the deferred expression
                _ = try self.inferExpression(defer_stmt.body);
            },
            .UnionDecl => |union_decl| {
                // Build union type from variants
                var variants = std.ArrayList(Type.UnionType.Variant).empty;
                defer variants.deinit(self.allocator);

                for (union_decl.variants) |variant| {
                    var data_type: ?Type = null;
                    if (variant.type_name) |type_name| {
                        data_type = try self.parseDeclaredType(type_name, union_decl.node.loc);
                    }
                    try variants.append(self.allocator, .{
                        .name = variant.name,
                        .data_type = data_type,
                    });
                }

                const variants_slice = try variants.toOwnedSlice(self.allocator);
                try self.env.trackAllocation(variants_slice);
                const union_type = Type{
                    .Union = .{
                        .name = union_decl.name,
                        .variants = variants_slice,
                    },
                };

                // Register union type in environment
                try self.env.define(union_decl.name, union_type);
            },
            .ItTestDecl => |test_decl| try self.checkTestDecl(test_decl),
            // These nodes are either expression-only union placeholders or
            // child nodes checked by their owning statement. Listing them
            // explicitly keeps this switch exhaustive: adding a new Stmt
            // variant now fails compilation until its semantics are chosen.
            .IntegerLiteral,
            .FloatLiteral,
            .StringLiteral,
            .CharLiteral,
            .InterpolatedString,
            .BooleanLiteral,
            .NullLiteral,
            .ArrayLiteral,
            .ArrayRepeat,
            .MapLiteral,
            .Identifier,
            .BinaryExpr,
            .UnaryExpr,
            .AssignmentExpr,
            .CallExpr,
            .StaticCallExpr,
            .TryExpr,
            .TypeCastExpr,
            .IndexExpr,
            .MemberExpr,
            .RangeExpr,
            .SliceExpr,
            .TernaryExpr,
            .PipeExpr,
            .SpreadExpr,
            .NullCoalesceExpr,
            .SafeNavExpr,
            .ElvisExpr,
            .SafeIndexExpr,
            .IfExpr,
            .IsExpr,
            .ReturnExpr,
            .MatchExpr,
            .TupleExpr,
            .GenericTypeExpr,
            .AwaitExpr,
            .SpawnExpr,
            .ComptimeExpr,
            .ReflectExpr,
            .MacroExpr,
            .InlineAsm,
            .ClosureExpr,
            .BlockExpr,
            .StructLiteral,
            .TupleStructLiteral,
            .AnonymousStruct,
            .ArrayComprehension,
            .DictComprehension,
            .SetComprehension,
            .NestedComprehension,
            .GeneratorExpr,
            .SplatExpr,
            .ArrayDestructuring,
            .ObjectDestructuring,
            .DispatchCall,
            .ImportDecl,
            .ConstDecl,
            .CaseClause,
            .MatchArm,
            .CatchClause,
            .BreakStmt,
            .ContinueStmt,
            .Program,
            => {},
        }
    }

    fn checkBlock(self: *TypeChecker, block: *const ast.BlockStmt) TypeError!void {
        const previous_unsafe_depth = self.unsafe_depth;
        if (block.is_unsafe) self.unsafe_depth += 1;
        defer self.unsafe_depth = previous_unsafe_depth;

        for (block.statements) |statement| {
            self.checkStatement(statement) catch |err| {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) {
                    return err;
                }
            };
        }
    }

    fn inferBlockExpression(
        self: *TypeChecker,
        block: *const ast.BlockExpr,
        hint: ?Type,
    ) TypeError!Type {
        const previous_unsafe_depth = self.unsafe_depth;
        if (block.is_unsafe) self.unsafe_depth += 1;
        defer self.unsafe_depth = previous_unsafe_depth;

        var result: Type = Type.Void;
        for (block.statements, 0..) |statement, index| {
            const is_tail = index + 1 == block.statements.len and statement == .ExprStmt;
            if (is_tail) {
                result = try self.inferExpressionWithHint(statement.ExprStmt, hint);
                continue;
            }
            self.checkStatement(statement) catch |err| {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
            };
        }
        return result;
    }

    fn checkMatchStatement(self: *TypeChecker, match_stmt: *const ast.MatchStmt) TypeError!void {
        const match_type = try self.inferExpression(match_stmt.value);
        var patterns = std.ArrayList(*ast.Pattern).empty;
        defer patterns.deinit(self.allocator);

        for (match_stmt.arms) |arm| {
            // A guard may reject a value after the pattern matched, so guarded
            // arms cannot prove coverage.
            if (arm.guard == null) try patterns.append(self.allocator, arm.pattern);

            const errors_before = self.pattern_checker.errors.items.len;
            const valid = try self.pattern_checker.checkPattern(arm.pattern, match_type, arm.node.loc);
            try self.copyPatternErrors(errors_before);
            if (!valid and self.pattern_checker.errors.items.len == errors_before) {
                try self.addError("Pattern does not match the matched value type", arm.node.loc);
            }

            try self.checkMatchArm(arm, match_type, valid);
        }

        const errors_before = self.pattern_checker.errors.items.len;
        const exhaustive = try self.pattern_checker.checkExhaustiveness(match_type, patterns.items, match_stmt.node.loc);
        try self.copyPatternErrorsWithCode(errors_before, ts_diagnostics.HmCodes.pattern_non_exhaustive);
        if (!exhaustive and self.pattern_checker.errors.items.len == errors_before) {
            try self.addErrorWithCode(
                "Match statement is not exhaustive",
                match_stmt.node.loc,
                ts_diagnostics.HmCodes.pattern_non_exhaustive,
            );
        }
    }

    fn checkMatchArm(self: *TypeChecker, arm: *const ast.MatchArm, match_type: Type, pattern_is_valid: bool) TypeError!void {
        const saved_env = try self.allocator.create(TypeEnvironment);
        saved_env.* = self.env;

        var arm_env = TypeEnvironment.init(self.allocator);
        arm_env.parent = saved_env;
        self.env = arm_env;
        defer {
            self.env.deinit();
            self.env = saved_env.*;
            self.allocator.destroy(saved_env);
        }

        if (pattern_is_valid) try self.definePatternBindings(arm.pattern, match_type);

        if (arm.guard) |guard| {
            self.checkExpression(guard, Type.Bool) catch |err| {
                if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
            };
        }
        _ = self.inferExpression(arm.body) catch |err| {
            if (err != error.TypeMismatch and err != error.UndefinedVariable) return err;
        };
    }

    fn definePatternBindings(self: *TypeChecker, pattern: *const ast.Pattern, matched_type: Type) TypeError!void {
        switch (pattern.*) {
            .Identifier => |name| try self.env.define(name, matched_type),
            .Tuple => |elements| if (matched_type == .Tuple) {
                for (elements, matched_type.Tuple.element_types) |element, element_type| {
                    try self.definePatternBindings(element, element_type);
                }
            },
            .Array => |array| if (matched_type == .Array) {
                for (array.elements) |element| {
                    try self.definePatternBindings(element, matched_type.Array.element_type.*);
                }
                if (array.rest) |name| try self.env.define(name, matched_type);
            },
            .Struct => |struct_pattern| if (matched_type == .Struct) {
                for (struct_pattern.fields) |field_pattern| {
                    for (matched_type.Struct.fields) |field| {
                        if (std.mem.eql(u8, field.name, field_pattern.name)) {
                            try self.definePatternBindings(field_pattern.pattern, field.type);
                            break;
                        }
                    }
                }
            },
            .EnumVariant => |variant_pattern| if (variant_pattern.payload) |payload| {
                if (matched_type == .Enum) {
                    for (matched_type.Enum.variants) |variant| {
                        if (std.mem.eql(u8, variant.name, variant_pattern.variant)) {
                            try self.definePatternBindings(payload, variant.data_type orelse Type.Void);
                            break;
                        }
                    }
                }
            },
            .As => |as_pattern| {
                try self.definePatternBindings(as_pattern.pattern, matched_type);
                try self.env.define(as_pattern.identifier, matched_type);
            },
            else => {},
        }
    }

    fn copyPatternErrors(self: *TypeChecker, start: usize) TypeError!void {
        for (self.pattern_checker.errors.items[start..]) |pattern_error| {
            try self.addError(pattern_error.message, pattern_error.loc);
        }
    }

    fn copyPatternErrorsWithCode(self: *TypeChecker, start: usize, code: u32) TypeError!void {
        for (self.pattern_checker.errors.items[start..]) |pattern_error| {
            try self.addErrorWithCode(pattern_error.message, pattern_error.loc, code);
        }
    }

    fn checkImplSignatures(
        self: *TypeChecker,
        impl_decl: *const ast.ImplDecl,
        trait_decl: *const ast.TraitDecl,
    ) TypeError!void {
        for (trait_decl.methods) |trait_method| {
            var implementation: ?*const ast.FnDecl = null;
            for (impl_decl.methods) |method| {
                if (std.mem.eql(u8, method.name, trait_method.name)) {
                    implementation = method;
                    break;
                }
            }

            const method = implementation orelse {
                if (!trait_method.has_default_impl) {
                    try self.addError("Missing required trait method", impl_decl.node.loc);
                }
                continue;
            };

            if (method.params.len != trait_method.params.len or method.is_async != trait_method.is_async) {
                try self.addError("Trait method signature mismatch", method.node.loc);
                continue;
            }

            const self_type_name: ?[]const u8 = switch (impl_decl.for_type.*) {
                .Named => |n| n,
                .Generic => |g| g.base,
                else => null,
            };

            var matches = true;
            for (method.params, trait_method.params) |impl_param, trait_param| {
                if (!traitTypeMatchesName(trait_param.type_expr, impl_param.type_name, self_type_name)) {
                    matches = false;
                    break;
                }
            }
            const impl_return = method.return_type orelse "void";
            if (trait_method.return_type) |trait_return| {
                matches = matches and traitTypeMatchesName(trait_return, impl_return, self_type_name);
            } else {
                matches = matches and std.mem.eql(u8, impl_return, "void");
            }
            if (!matches) try self.addError("Trait method signature mismatch", method.node.loc);
        }

        for (impl_decl.methods) |method| {
            var declared = false;
            for (trait_decl.methods) |trait_method| {
                if (std.mem.eql(u8, method.name, trait_method.name)) {
                    declared = true;
                    break;
                }
            }
            if (!declared) try self.addError("Implementation method is not declared by the trait", method.node.loc);
        }
    }

    fn traitTypeMatchesName(type_expr: *const ast.TypeExpr, name: []const u8, self_type_name: ?[]const u8) bool {
        return switch (type_expr.*) {
            .Named => |expected| std.mem.eql(u8, expected, name),
            .SelfType => std.mem.eql(u8, name, "Self") or (if (self_type_name) |sn| std.mem.eql(u8, name, sn) else false),
            .Reference => |reference| blk: {
                const prefix = if (reference.is_mut) "&mut " else "&";
                if (!std.mem.startsWith(u8, name, prefix)) break :blk false;
                break :blk traitTypeMatchesName(reference.inner, name[prefix.len..], self_type_name);
            },
            .Pointer => |pointer| blk: {
                const prefix = if (pointer.is_mut) "*mut " else "*";
                if (!std.mem.startsWith(u8, name, prefix)) break :blk false;
                break :blk traitTypeMatchesName(pointer.inner, name[prefix.len..], self_type_name);
            },
            .Nullable => |inner| name.len > 1 and name[0] == '?' and traitTypeMatchesName(inner, name[1..], self_type_name),
            else => false,
        };
    }

    // ============================================================================
    // BIDIRECTIONAL TYPE CHECKING
    // ============================================================================

    /// Check mode: Verify that an expression has the expected type
    fn checkExpression(self: *TypeChecker, expr: *const ast.Expr, expected: Type) TypeError!void {
        if (isUndefinedLiteral(expr)) return;
        const actual = try self.inferExpressionWithHint(expr, expected);
        try self.checkExpressionAgainst(expr, expected, actual);
    }

    /// Compare an already-synthesized actual type against an expected
    /// type, emitting the same diagnostics as `checkExpression`. This
    /// is split out so the LetDecl path can synthesize *with* a hint
    /// and still reuse the same coercion / error-emission policy.
    fn checkExpressionAgainst(
        self: *TypeChecker,
        expr: *const ast.Expr,
        expected: Type,
        actual: Type,
    ) TypeError!void {
        // Unknown suppresses follow-on mismatches only after the declaration
        // or lookup that produced it has emitted the primary diagnostic.
        // Void is the real unit type and must not act as a wildcard.
        if (actual == .Unknown or expected == .Unknown) {
            return;
        }

        if (isIntegerType(expected)) {
            _ = try self.analyzeIntegerRange(expr, expected);
        }

        // `null` is a value only for optional destinations. `undefined` is
        // different: it requests storage of the contextual destination type
        // without initializing it, and the dataflow tracker rejects reads
        // until a proven write clears the binding's may-uninit bit.
        if (isUndefinedLiteral(expr)) return;
        if (isNullLiteral(expr) and (expected == .Optional or self.isRawPointerType(expected))) {
            return;
        }

        // Special case: integer literals can be coerced to any integer
        // type *that they fit into*. We reject `let x: u8 = 1000` and
        // `let x: u8 = -1` here so the existing overflow / signedness
        // diagnostic still surfaces.
        if (expr.* == .IntegerLiteral) {
            if (isIntegerType(expected)) {
                if (integerLiteralFits(expr.IntegerLiteral.value, expected)) {
                    return; // Valid integer literal coercion
                }
                try self.addError("integer literal does not fit in destination type", expr.getLocation());
                return error.TypeMismatch;
            }
            // Float destination: integer literal promotes to float
            // (e.g. `let x: f64 = 0`).
            if (isFloatType(expected)) {
                return;
            }
            // Integer literal `0` is valid as a null raw pointer `*T` only in
            // kernel mode or inside an explicit `unsafe` block; safe `&T`/`&mut T`
            // references must never be forged from `0`.
            if (expr.IntegerLiteral.value == 0) {
                if ((self.kernel_mode or self.unsafe_depth > 0) and self.isRawPointerType(expected)) {
                    return;
                }
            }
        }

        // `-N` for an integer literal N: parsed as UnaryExpr(Negate,
        // IntegerLiteral). Apply the same fits-check with the sign
        // flipped — this catches `let x: u8 = -1`.
        if (expr.* == .UnaryExpr) {
            const u = expr.UnaryExpr;
            if (u.op == .Neg and u.operand.* == .IntegerLiteral) {
                if (isIntegerType(expected)) {
                    const v: i128 = -u.operand.IntegerLiteral.value;
                    if (integerLiteralFits(v, expected)) {
                        return;
                    }
                    try self.addError(
                        "integer literal does not fit in destination type",
                        expr.getLocation(),
                    );
                    return error.TypeMismatch;
                }
                if (isFloatType(expected)) {
                    return;
                }
            }
        }

        // Special case: float literals can be coerced to any float type
        if (expr.* == .FloatLiteral) {
            if (isFloatType(expected)) {
                return; // Valid float literal coercion
            }
        }

        // Special case: empty array literals can be coerced to any array type
        if (expr.* == .ArrayLiteral) {
            if (expr.ArrayLiteral.elements.len == 0 and expected == .Array) {
                return; // Valid empty array coercion to expected array type
            }
        }

        // Special case: string literals coerce to raw pointers (`*u8`, `[*]u8`)
        // or u64/i64 addresses only in kernel mode or inside `unsafe`.
        if (expr.* == .StringLiteral) {
            if ((self.kernel_mode or self.unsafe_depth > 0) and
                (self.isRawPointerType(expected) or expected == .U64 or expected == .I64))
            {
                return;
            }
            // String literal → fixed-size byte array: `[u8; N]` /
            // `[N]u8`. The literal's byte length must be ≤ N (the
            // remainder is zero-padded by codegen). The type system
            // models both syntaxes uniformly as `Array(U8)` — the
            // fixed size is enforced by codegen / bounds checks, not
            // here, so any `Array(u8/integer-family)` destination is
            // accepted.
            if (expected == .Array) {
                const elem = expected.Array.element_type.*;
                if (elem == .U8 or elem == .I8 or elem == .Int) {
                    return;
                }
            }
        }

        // Compare actual type with expected type
        if (!actual.equals(expected) and !self.canCoerce(actual, expected)) {
            try self.addTypeMismatchError(expected, actual, expr.getLocation());
            return error.TypeMismatch;
        }
    }

    /// Check if a type is an integer type (any size)
    fn isIntegerType(t: Type) bool {
        return switch (t) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128 => true,
            else => false,
        };
    }

    /// Check if a type is a float type
    fn isFloatType(t: Type) bool {
        return switch (t) {
            .Float, .F32, .F64 => true,
            else => false,
        };
    }

    /// Does the integer literal `value` fit into the destination integer
    /// type `dest`? Used by the context-propagation path: when a numeric
    /// literal appears in a position with a known destination type, we
    /// adopt that type instead of the literal's intrinsic `Int`. We must
    /// reject overflow (e.g. `let x: u8 = 1000`) and signed-to-unsigned
    /// loss (e.g. `let x: u8 = -1`), so the existing diagnostic still
    /// fires for those cases.
    ///
    /// `value` is i128 so the full unsigned 64-bit range is representable
    /// positively — `let x: u64 = 0xFFFFFFFFFFFFFFFF` arrives here as
    /// `value = 18446744073709551615` and is accepted, instead of being
    /// sign-extended to a negative i64 and rejected as out-of-range.
    fn integerLiteralFits(value: i128, dest: Type) bool {
        return switch (dest) {
            .Int, .I64 => value >= std.math.minInt(i64) and value <= std.math.maxInt(i64),
            .I8 => value >= std.math.minInt(i8) and value <= std.math.maxInt(i8),
            .I16 => value >= std.math.minInt(i16) and value <= std.math.maxInt(i16),
            .I32 => value >= std.math.minInt(i32) and value <= std.math.maxInt(i32),
            .I128 => true, // any i128 fits in i128
            .U8 => value >= 0 and value <= std.math.maxInt(u8),
            .U16 => value >= 0 and value <= std.math.maxInt(u16),
            .U32 => value >= 0 and value <= std.math.maxInt(u32),
            .U64 => value >= 0 and value <= std.math.maxInt(u64),
            .U128 => value >= 0,
            else => false,
        };
    }

    /// Does a switch case pattern coerce to the switch value's type?
    /// Mirrors the literal-coercion rules from `checkExpressionAgainst`
    /// (issues #21/#22/#26) but applied to the case-pattern → value
    /// direction. Returns `true` if the pattern is acceptable (either
    /// because the inferred types already match, or because a literal
    /// in the pattern can be retyped to the switch value's type).
    ///
    /// The handled coercions are:
    ///   - integer literal (or `-N` of an int literal) that fits in
    ///     the switch value's integer type
    ///   - char literal against u8/u16/u32 (a char is a small int)
    ///   - string literal against `[]u8` (or any byte-family Array),
    ///     same as the StringLiteral → Array(U8) rule used elsewhere
    ///
    /// Closes the home #20 regression where strict type-equality broke
    /// otherwise valid kernel switches.
    fn patternCoercesToSwitchValue(
        self: *const TypeChecker,
        pattern: *const ast.Expr,
        pattern_type: Type,
        value_type: Type,
    ) bool {
        // Suppress follow-on pattern errors only for the dedicated Unknown
        // type after its primary diagnostic. Unit values are not patterns for
        // arbitrary matched values.
        if (value_type == .Unknown or pattern_type == .Unknown) return true;

        // Fast path: types already match.
        if (pattern_type.equals(value_type)) return true;

        // Integer literal → any integer type it fits into.
        if (pattern.* == .IntegerLiteral) {
            if (isIntegerType(value_type)) {
                return integerLiteralFits(pattern.IntegerLiteral.value, value_type);
            }
        }

        // `-N` for an integer literal N: parsed as
        // `UnaryExpr(Negate, IntegerLiteral)`. Apply the same fits-
        // check with the sign flipped so `-1 => …` still works
        // against a signed switch value.
        if (pattern.* == .UnaryExpr) {
            const u = pattern.UnaryExpr;
            if (u.op == .Neg and u.operand.* == .IntegerLiteral) {
                if (isIntegerType(value_type)) {
                    const v: i128 = -u.operand.IntegerLiteral.value;
                    return integerLiteralFits(v, value_type);
                }
            }
        }

        // Char literal → small integer. A Home char literal is at
        // most a 21-bit code point, so it always fits in u32 / i32 /
        // larger; for u8 / u16 / i8 / i16 we trust the user (codegen
        // truncates as needed — same policy as integer literals).
        if (pattern.* == .CharLiteral) {
            if (isIntegerType(value_type)) return true;
        }

        // String literal → byte-family Array. Mirrors the
        // `StringLiteral → Array(u8/i8/Int)` coercion used by `let`
        // and function arguments (issue #22).
        if (pattern.* == .StringLiteral) {
            if (value_type == .Array) {
                const elem = value_type.Array.element_type.*;
                if (elem == .U8 or elem == .I8 or elem == .Int) {
                    return true;
                }
            }
        }

        // Fallback: existing coercion rules (subtyping, etc.).
        return self.canCoerce(pattern_type, value_type);
    }

    /// Does the float literal `value` fit into `dest`? f64 values
    /// always fit f64; for f32 we accept all literals (parser already
    /// represents them as f64) — codegen handles the narrowing. The
    /// purpose here is mostly to *reject* float-to-integer (covered by
    /// the caller checking `isFloatType(dest)` first).
    fn floatLiteralFits(value: f64, dest: Type) bool {
        _ = value;
        return switch (dest) {
            .Float, .F32, .F64 => true,
            else => false,
        };
    }

    /// Strip a single Optional or error-union (`!T`) wrapper from a
    /// destination-type hint so a literal `0` in a `?u32` or `!u32`
    /// context still picks up `u32`.
    fn unwrapHint(t: Type) Type {
        return switch (t) {
            .Optional => |inner| inner.*,
            .Result => |res| if (res.err_type.* == .Struct and
                std.mem.eql(u8, res.err_type.Struct.name, "AnyError"))
                res.ok_type.*
            else
                t,
            else => t,
        };
    }

    /// Check if a type is a pointer-like type (any reference). The
    /// type system collapses C-style raw pointers (`*T`, `[*]T`,
    /// `*const T`, `*volatile T`) into Reference / MutableReference,
    /// so a single test covers them all.
    fn isPointerLike(t: Type) bool {
        return t == .Reference or t == .MutableReference;
    }

    fn markRawPointerType(self: *TypeChecker, inner: *const Type) TypeError!void {
        try self.raw_pointer_types.put(inner, {});
    }

    fn isRawPointerType(self: *const TypeChecker, t: Type) bool {
        return switch (t) {
            .Reference => |inner| self.raw_pointer_types.contains(inner),
            .MutableReference => |inner| self.raw_pointer_types.contains(inner),
            else => false,
        };
    }

    fn isRawPointerOperand(self: *const TypeChecker, expr: *const ast.Expr, t: Type) bool {
        if (self.isRawPointerType(t)) return true;
        return switch (expr.*) {
            // These builtins manufacture or reinterpret raw addresses even
            // when contextual typing cannot recover an explicit pointee type.
            .ReflectExpr => |reflect| switch (reflect.kind) {
                .PtrFromInt, .PtrCast => true,
                else => false,
            },
            else => false,
        };
    }

    fn requireUnsafe(self: *TypeChecker, operation: []const u8, loc: ast.SourceLocation) TypeError!void {
        if (self.unsafe_depth > 0) return;
        const message = try std.fmt.allocPrint(
            self.allocator,
            "{s} requires an unsafe block",
            .{operation},
        );
        defer self.allocator.free(message);
        try self.addError(message, loc);
        return error.TypeMismatch;
    }

    fn isLosslessIntWidening(from: Type, to: Type) bool {
        if (to == .Int) return isIntegerType(from);
        return switch (from) {
            .I8 => to == .I16 or to == .I32 or to == .I64 or to == .I128,
            .I16 => to == .I32 or to == .I64 or to == .I128,
            .I32 => to == .I64 or to == .I128,
            .I64 => to == .I128,
            .U8 => to == .U16 or to == .U32 or to == .U64 or to == .U128 or to == .I16 or to == .I32 or to == .I64 or to == .I128,
            .U16 => to == .U32 or to == .U64 or to == .U128 or to == .I32 or to == .I64 or to == .I128,
            .U32 => to == .U64 or to == .U128 or to == .I64 or to == .I128,
            .U64 => to == .U128 or to == .I128,
            else => false,
        };
    }

    /// Check if a type can be coerced to another type
    fn canCoerce(self: *const TypeChecker, from: Type, to: Type) bool {
        // `never` is the bottom type: a diverging expression produces no
        // value, so it is valid in every value context.
        if (from == .Never) return true;

        // Value can be coerced to Optional of that type (T -> ?T), and
        // Optional<A> -> Optional<B> (including None = Optional<Unknown>).
        // This must be checked first to handle Int -> ?i32 coercion
        if (to == .Optional) {
            const inner_type = to.Optional.*;
            if (from == .Optional) {
                const from_inner = from.Optional.*;
                if (from_inner == .Unknown or from_inner.equals(inner_type) or self.canCoerce(from_inner, inner_type)) {
                    return true;
                }
                return false;
            }
            // Check if from type matches or can coerce to the inner type
            if (from.equals(inner_type)) {
                return true;
            }
            // Also check if from can coerce to inner type
            return self.canCoerce(from, inner_type);
        }
        // Result<A, B> -> Result<C, D> (supports Ok(v) and Err(e) constructors).
        if (to == .Result and from == .Result) {
            const ok_match = from.Result.ok_type.* == .Unknown or
                from.Result.ok_type.equals(to.Result.ok_type.*) or
                self.canCoerce(from.Result.ok_type.*, to.Result.ok_type.*);
            const err_match = from.Result.err_type.* == .Unknown or
                from.Result.err_type.equals(to.Result.err_type.*) or
                self.canCoerce(from.Result.err_type.*, to.Result.err_type.*);
            if (ok_match and err_match) return true;
        }
        // Error-union sugar (`!T` desugars to `Result<T, AnyError>`):
        // allow both ok-values (`T`) and `error.Variant` (`AnyError`) to flow into `!T`.
        if (to == .Result and to.Result.err_type.* == .Struct and
            std.mem.eql(u8, to.Result.err_type.Struct.name, "AnyError"))
        {
            if (from == .Struct and std.mem.eql(u8, from.Struct.name, "AnyError")) {
                return true;
            }
            const ok_type = to.Result.ok_type.*;
            if (from.equals(ok_type) or self.canCoerce(from, ok_type)) {
                return true;
            }
        }
        const from_is_ref = from == .Reference or from == .MutableReference;
        const to_is_ref = to == .Reference or to == .MutableReference;
        const allow_unsafe_ptr = self.kernel_mode or self.unsafe_depth > 0;
        if (from_is_ref and to_is_ref) {
            const from_inner = if (from == .Reference) from.Reference.* else from.MutableReference.*;
            const to_inner = if (to == .Reference) to.Reference.* else to.MutableReference.*;
            if (from_inner == .Array and to_inner == .Array) {
                if (to == .MutableReference) {
                    return from == .MutableReference and from_inner.Array.element_type.equals(to_inner.Array.element_type.*);
                }
                return from_inner.Array.element_type.isSubtype(to_inner.Array.element_type.*);
            }
            if (allow_unsafe_ptr) return true;
            // Safe references: `&mut T -> &T` is valid, `&T -> &mut T` is unsound; pointees must match.
            if (to == .MutableReference and from != .MutableReference) return false;
            return from_inner.equals(to_inner) or (to == .Reference and from_inner.isSubtype(to_inner));
        }
        // Integer ↔ Reference is only permitted in kernel mode or inside `unsafe`.
        if (allow_unsafe_ptr and ((from == .U64 or from == .I64 or from == .Int) and to_is_ref)) {
            return true;
        }
        if (allow_unsafe_ptr and (from_is_ref and (to == .U64 or to == .I64 or to == .Int))) {
            return true;
        }
        // Integer type coercion: in safe mode, `Int` (64-bit signed) only
        // widens losslessly (`Int`, `I64`, `I128`). Narrowing integer literals
        // is handled exclusively by literal-aware `integerLiteralFits` checks.
        if (from == .Int) {
            return self.kernel_mode or to == .Int or to == .I64 or to == .I128;
        }
        // Sized integers: allow lossless widening in safe mode; arbitrary integer coercions only in kernel mode.
        if (isIntegerType(from) and isIntegerType(to)) {
            return self.kernel_mode or isLosslessIntWidening(from, to);
        }
        // Float type coercion: `Float` (64-bit) only widens losslessly (`Float`, `F64`);
        // safe widening is f32 -> f64.
        if (from == .Float) {
            return self.kernel_mode or to == .Float or to == .F64;
        }
        if (isFloatType(from) and isFloatType(to)) {
            return self.kernel_mode or (from == .F32 and (to == .F64 or to == .Float)) or (from == .F64 and to == .Float);
        }
        // Tuple element-wise coercion (e.g. `(Int, Int)` -> `(u64, u64)`).
        if (from == .Tuple and to == .Tuple and
            from.Tuple.element_types.len == to.Tuple.element_types.len)
        {
            for (from.Tuple.element_types, to.Tuple.element_types) |fe, te| {
                if (!fe.equals(te) and !self.canCoerce(fe, te)) return false;
            }
            return true;
        }
        // Struct name-based coercion: structs with the same name are compatible
        // This handles cases where the same struct is defined in multiple files or imported
        if (from == .Struct and to == .Struct) {
            if (std.mem.eql(u8, from.Struct.name, to.Struct.name)) {
                return true;
            }
        }
        // Mutable arrays are invariant. Array literals receive the expected
        // element type through inferExpressionWithHint before this point, so
        // exact equality retains literal initialization without allowing an
        // existing `[Sub]` value to masquerade as mutable `[Super]` storage.
        if (from == .Array and to == .Array) {
            const from_elem = from.Array.element_type.*;
            const to_elem = to.Array.element_type.*;
            return from_elem.equals(to_elem);
        }
        // String literal → byte-array slice (`[]u8`, `[]const u8`).
        // Kernel string-handling helpers declare their input as a u8
        // slice, not the opaque `String` type. A bare string literal at
        // the call site still types as `String`, so without this
        // coercion every `copy_string("foo", buf, len)` site fails
        // even though the runtime layout is identical.
        if (from == .String and to == .Array) {
            const to_elem = to.Array.element_type.*;
            if (to_elem == .U8 or to_elem == .I8 or to_elem == .Unknown) return true;
        }
        return false;
    }

    fn inferReflectExpression(
        self: *TypeChecker,
        reflect: *const ast.ReflectExpr,
        hint: ?Type,
    ) TypeError!Type {
        const is_type_only = switch (reflect.kind) {
            .SizeOf, .AlignOf, .TypeOf, .TypeInfo, .OpaqueBuiltin => true,
            else => false,
        };

        const explicit_type: ?Type = if (reflect.target_type) |name|
            try self.parseDeclaredType(name, reflect.node.loc)
        else
            null;
        const result_hint = explicit_type orelse hint;
        const operand_hint: ?Type = switch (reflect.kind) {
            .As, .BitCast, .IntCast, .FloatCast, .PtrCast, .Truncate => result_hint,
            .PtrFromInt => Type.U64,
            else => null,
        };

        // Pointer-flavoured reflection builtins hand writable storage to
        // their consumer. Preserve the existing may-uninit dataflow before
        // visiting the operand.
        const writes_through_target = switch (reflect.kind) {
            .PtrFromInt, .PtrCast, .BitCast, .As, .IntFromPtr, .PtrToInt,
            .MemSet, .MemCpy, .VaStart,
            => true,
            else => false,
        };
        if (writes_through_target) {
            if (addressOfTarget(reflect.target)) |target_local| {
                _ = self.uninitialized_vars.remove(target_local);
            } else if (reflect.target.* == .Identifier) {
                const arg_name = reflect.target.Identifier.name;
                if (self.pointer_aliases.get(arg_name)) |target_local| {
                    _ = self.uninitialized_vars.remove(target_local);
                } else if (self.env.get(arg_name)) |arg_local_type| {
                    const decays = arg_local_type == .Array or
                        arg_local_type == .Struct or
                        arg_local_type == .Reference or
                        arg_local_type == .MutableReference;
                    if (decays) _ = self.uninitialized_vars.remove(arg_name);
                }
            }
        }

        const names_primitive = reflect.target.* == .Identifier and
            isPrimitiveTypeName(reflect.target.Identifier.name);
        const operand_type = if ((is_type_only and (reflect.target_type != null or names_primitive)) or
            reflect.kind == .OpaqueBuiltin or
            (reflect.kind == .VaStart and reflect.target.* == .NullLiteral))
            Type.Unknown
        else
            try self.inferExpressionWithHint(reflect.target, operand_hint);
        if (reflect.second_arg) |arg| _ = try self.inferExpression(arg);
        if (reflect.third_arg) |arg| _ = try self.inferExpression(arg);

        return switch (reflect.kind) {
            .TargetIs => Type.Bool,
            // Here the explicit type is what is measured, not what comes back.
            .SizeOf, .AlignOf, .OffsetOf => Type.U64,
            .IntFromPtr, .PtrToInt, .EnumToInt => explicit_type orelse Type.U64,
            .FieldName => Type.String,
            .MemSet, .MemCpy, .VaEnd, .VaCopy => Type.Void,
            .VaStart => Type{ .Struct = .{ .name = "va_list", .fields = &.{} } },
            .VaArg => explicit_type orelse Type.Unknown,
            .TypeOf, .TypeInfo, .FieldType, .OpaqueBuiltin => Type.Unknown,
            .PtrFromInt, .PtrCast, .IntToEnum => result_hint orelse Type.Unknown,
            .IntToFloat => result_hint orelse Type.Float,
            .FloatToInt => result_hint orelse Type.Int,
            .As, .BitCast, .IntCast, .FloatCast, .Truncate => result_hint orelse operand_type,
            .Sqrt, .Sin, .Cos, .Tan, .Acos, .Asin, .Atan, .Atan2, .Abs,
            .Min, .Max, .Floor, .Ceil, .Pow, .Exp, .Log,
            => operand_type,
        };
    }

    /// Synthesis mode: Infer the type of an expression
    fn synthesizeExpression(self: *TypeChecker, expr: *const ast.Expr) TypeError!Type {
        return try self.inferExpression(expr);
    }

    /// Infer an expression's type, optionally biased by a contextual
    /// destination type ("hint"). The hint comes from the surrounding
    /// syntactic context — e.g. the declared type of a `let`, the
    /// element type of a typed array literal, the parameter type at
    /// a call site, or the sibling branch of an if-expression.
    ///
    /// When the hint is non-null and matches the expression's natural
    /// type family (integer/float for literals, Array(T) for array
    /// literals, the same hint for if-branches), we propagate it so a
    /// bare literal like `1000` in a `u32` context types as `u32`
    /// instead of the default `int`. When there's no hint, behavior is
    /// identical to plain `inferExpression`.
    ///
    /// This is the single seam used by issue #21 to fix the
    /// "literal types in isolation" bug across:
    ///   1. RHS of typed `let`/`const`/`var`
    ///   2. element of a `[N]T` array literal
    ///   3. branches of an if-expression in a typed context
    ///   4. argument of a function call
    fn inferExpressionWithHint(
        self: *TypeChecker,
        expr: *const ast.Expr,
        hint: ?Type,
    ) TypeError!Type {
        // Unwrap one level of Optional from the hint so a literal `0`
        // in a `?u32` context still picks up `u32`.
        const eff_hint: ?Type = if (hint) |h| unwrapHint(h) else null;

        return switch (expr.*) {
            .IntegerLiteral => |lit| blk: {
                if (eff_hint) |dest| {
                    if (isIntegerType(dest) and integerLiteralFits(lit.value, dest)) {
                        break :blk dest;
                    }
                    // Float destination, integer literal: accept by
                    // promoting to the float type. Only do this when
                    // the literal value is exactly representable
                    // (always true for any i64 in f64 within safe
                    // range; we accept all here and let codegen warn
                    // on precision loss).
                    if (isFloatType(dest)) break :blk dest;
                }
                break :blk Type.Int;
            },
            .FloatLiteral => |lit| blk: {
                if (eff_hint) |dest| {
                    if (isFloatType(dest) and floatLiteralFits(lit.value, dest)) {
                        break :blk dest;
                    }
                }
                break :blk Type.Float;
            },
            .CharLiteral => if (eff_hint) |dest|
                (if (literalFits(expr, dest)) dest else Type.Int)
            else
                Type.Int,
            .NullLiteral => |literal| switch (literal.kind) {
                .null_value => Type.Void,
                .undefined_value => eff_hint orelse Type.Unknown,
            },
            .ArrayLiteral => |array| try self.inferArrayLiteralWithHint(array, eff_hint),
            .ArrayRepeat => |rep| try self.inferArrayRepeat(rep, eff_hint),
            .IfExpr => |ie| try self.inferIfExprWithHint(ie, eff_hint),
            .MatchExpr => |me| try self.inferMatchExprWithHint(me, eff_hint),
            .ClosureExpr => |closure| try self.inferClosureExprWithHint(closure, eff_hint),
            .BlockExpr => |block| try self.inferBlockExpression(block, eff_hint),
            .UnaryExpr => |unary| try self.inferUnaryExprWithHint(unary, eff_hint),
            .ReflectExpr => |reflect| try self.inferReflectExpression(reflect, eff_hint),
            .MemberExpr => |member| try self.inferMemberExpressionWithHint(member, eff_hint),
            .StructLiteral => |struct_lit| try self.inferStructLiteralWithHint(struct_lit, eff_hint),
            .TupleExpr => |tuple| try self.inferTupleExpressionWithHint(tuple, eff_hint),
            .CallExpr => |call| try self.inferCallExpressionWithHint(call, hint),
            // The value is already computed, so it takes the type it is
            // wanted as when it fits, like a literal.
            .ComptimeExpr => |comptime_expr| blk: {
                const inferred = try self.inferExpression(comptime_expr.expression);
                const dest = eff_hint orelse break :blk inferred;
                const store = self.comptime_store orelse break :blk inferred;
                const value = store.get(comptime_expr.expression) orelse break :blk inferred;
                break :blk switch (value) {
                    .int => |int| if (inferred == .Int and integerLiteralFits(int, dest)) dest else inferred,
                    .float => |float| if (inferred == .Float and isFloatType(dest) and floatLiteralFits(float, dest)) dest else inferred,
                    else => inferred,
                };
            },
            .Identifier => |id| blk: {
                if (std.mem.eql(u8, id.name, "None") and self.env.get("None") == null) {
                    if (hint) |raw_h| {
                        if (raw_h == .Optional) break :blk raw_h;
                    }
                    const unk = try self.allocator.create(Type);
                    errdefer self.allocator.destroy(unk);
                    unk.* = Type.Unknown;
                    try self.allocated_types.append(self.allocator, unk);
                    break :blk Type{ .Optional = unk };
                }
                break :blk try self.inferExpression(expr);
            },
            else => try self.inferExpression(expr),
        };
    }

    fn inferArrayRepeat(self: *TypeChecker, rep: *const ast.ArrayRepeat, hint: ?Type) TypeError!Type {
        if (rep.count_expr) |count| {
            const count_type = try self.inferExpression(count);
            if (count_type != .Unknown and !isIntegerType(count_type)) {
                try self.addError("Array repeat count must be an integer", rep.node.loc);
                return error.TypeMismatch;
            }
            if (self.knownIntegerRange(count)) |range| {
                if (range.max < 0) {
                    try self.addError("Array repeat count cannot be negative", rep.node.loc);
                    return error.TypeMismatch;
                }
            }
        }

        // Repetition evaluates its initializer once, even for large counts.
        const element_hint: ?Type = if (hint != null and hint.? == .Array) hint.?.Array.element_type.* else null;
        const element = try self.inferExpressionWithHint(rep.value, element_hint);
        if (element_hint) |expected| {
            try self.checkExpressionAgainst(rep.value, expected, element);
        }
        const ptr = try self.allocator.create(Type);
        errdefer self.allocator.destroy(ptr);
        ptr.* = element_hint orelse element;
        try self.allocated_types.append(self.allocator, ptr);
        return Type{ .Array = .{ .element_type = ptr } };
    }

    /// Hint-aware array literal inference. If the hint is `Array(T)`,
    /// every element is checked against T (so literal `0` in a
    /// `[2]u64` literal is typed `u64`, not `int`). Otherwise this
    /// degrades to the old element-homogeneity check.
    fn inferArrayLiteralWithHint(
        self: *TypeChecker,
        array: *const ast.ArrayLiteral,
        hint: ?Type,
    ) TypeError!Type {
        // Extract the element-type hint, if the destination is itself an
        // array type. Otherwise fall through to the no-hint path.
        const elem_hint: ?Type = if (hint) |h|
            (if (h == .Array) h.Array.element_type.* else null)
        else
            null;

        if (elem_hint == null) {
            return try self.inferArrayLiteral(array);
        }

        if (array.elements.len == 0) {
            // Empty array with a known element type: adopt it directly
            // instead of defaulting to `int`.
            const elem_type = try self.allocator.create(Type);
            errdefer self.allocator.destroy(elem_type);
            elem_type.* = elem_hint.?;
            try self.allocated_types.append(self.allocator, elem_type);
            return Type{ .Array = .{ .element_type = elem_type } };
        }

        // Type each element against the hint. We collect a
        // representative element type — the hint itself, since every
        // element either coerces to it or generates an error.
        for (array.elements) |elem| {
            const elem_t = try self.inferExpressionWithHint(elem, elem_hint);
            if (elem_t == .Unknown or elem_t.equals(elem_hint.?) or
                self.canCoerce(elem_t, elem_hint.?))
            {
                continue;
            }
            // String → pointer-like coercion: `[*u8]` initialized
            // with string literals (kernel C-string tables).
            if (elem_t == .String and (elem_hint.? == .Reference or
                elem_hint.? == .MutableReference))
            {
                continue;
            }
            try self.addError(
                "Array elements must all have the same type",
                array.node.loc,
            );
            return error.TypeMismatch;
        }

        const elem_type = try self.allocator.create(Type);
        errdefer self.allocator.destroy(elem_type);
        elem_type.* = elem_hint.?;
        try self.allocated_types.append(self.allocator, elem_type);
        return Type{ .Array = .{ .element_type = elem_type } };
    }

    /// Hint-aware if-expression inference. Both branches are checked
    /// with the same destination hint, so `if cond { 1000 } else { x }`
    /// in a `u32` context types both branches as `u32`. With no hint,
    /// we still try to find a "sibling type" — if one branch has a
    /// concrete numeric type and the other is a bare literal, the
    /// literal adopts the sibling type.
    fn inferIfExprWithHint(
        self: *TypeChecker,
        ie: *const ast.IfExpr,
        hint: ?Type,
    ) TypeError!Type {
        const cond_type = try self.inferExpression(ie.condition);
        if (cond_type != .Unknown and !cond_type.equals(Type.Bool) and cond_type != .Optional) {
            try self.addError("If condition must be boolean or optional", ie.condition.getLocation());
            return error.TypeMismatch;
        }

        if (hint) |dest| {
            const then_t = try self.inferExpressionWithHint(ie.then_branch, dest);
            const else_t = self.inferExpressionWithHint(ie.else_branch, dest) catch {
                return then_t;
            };
            if (!then_t.equals(else_t) and then_t != .Unknown and else_t != .Unknown and
                !self.canCoerce(then_t, else_t) and !self.canCoerce(else_t, then_t))
            {
                try self.addError("if-expression branches have different types", ie.node.loc);
            }
            // A number that does not fit the wanted type keeps its own type, so
            // the caller reports it exactly as it would without the `if`.
            for ([_]Type{ then_t, else_t }) |branch| {
                if (isNumericType(branch) and isNumericType(dest) and
                    !branch.equals(dest) and !self.canCoerce(branch, dest)) return branch;
            }
            return dest;
        }

        // No outer hint: do a two-pass sibling-type inference. First
        // synthesize each branch in isolation; if exactly one branch is
        // a bare literal default-typed to Int/Float, re-synthesize it
        // using the *other* branch's type as a hint.
        const then_raw = try self.inferExpression(ie.then_branch);
        const else_raw = self.inferExpression(ie.else_branch) catch {
            return then_raw;
        };

        const then_is_default = isDefaultLiteralType(ie.then_branch, then_raw);
        const else_is_default = isDefaultLiteralType(ie.else_branch, else_raw);

        if (then_is_default and !else_is_default and isNumericType(else_raw)) {
            const then_t = try self.inferExpressionWithHint(ie.then_branch, else_raw);
            if (!then_t.equals(else_raw) and !self.canCoerce(then_t, else_raw)) {
                try self.addError("if-expression branches have different types", ie.node.loc);
            }
            return else_raw;
        }
        if (else_is_default and !then_is_default and isNumericType(then_raw)) {
            const else_t = try self.inferExpressionWithHint(ie.else_branch, then_raw);
            if (!else_t.equals(then_raw) and !self.canCoerce(else_t, then_raw)) {
                try self.addError("if-expression branches have different types", ie.node.loc);
            }
            return then_raw;
        }

        if (!then_raw.equals(else_raw) and then_raw != .Unknown and else_raw != .Unknown and
            !self.canCoerce(then_raw, else_raw) and !self.canCoerce(else_raw, then_raw))
        {
            try self.addError("if-expression branches have different types", ie.node.loc);
        }
        return then_raw;
    }

    /// Infer every arm of a match expression. Each arm gets its own lexical
    /// scope so a binding pattern can be used by both its guard and body but
    /// cannot escape into a sibling arm or the enclosing scope.
    fn inferMatchExprWithHint(
        self: *TypeChecker,
        match_expr: *const ast.MatchExpr,
        hint: ?Type,
    ) TypeError!Type {
        const matched_type = try self.inferExpression(match_expr.value);
        if (match_expr.arms.len == 0) {
            try self.addError("Match expression must have at least one arm", match_expr.node.loc);
            return error.TypeMismatch;
        }

        const exhaustiveness_errors_before = self.pattern_checker.errors.items.len;
        _ = try self.pattern_checker.checkExpressionExhaustiveness(
            matched_type,
            match_expr.arms,
            match_expr.node.loc,
        );
        try self.copyPatternErrorsWithCode(
            exhaustiveness_errors_before,
            ts_diagnostics.HmCodes.pattern_non_exhaustive,
        );

        var result_type: ?Type = null;
        for (match_expr.arms) |arm| {
            const saved_env = try self.allocator.create(TypeEnvironment);
            saved_env.* = self.env;

            var arm_env = TypeEnvironment.init(self.allocator);
            arm_env.parent = saved_env;
            self.env = arm_env;
            defer {
                self.env.deinit();
                self.env = saved_env.*;
                self.allocator.destroy(saved_env);
            }

            try self.checkMatchExprPattern(arm.pattern, matched_type);
            try self.defineMatchExprPatternBindings(arm.pattern, matched_type);

            if (arm.guard) |guard| {
                try self.checkExpression(guard, Type.Bool);
            }

            const arm_hint = hint orelse result_type;
            const arm_type = try self.inferExpressionWithHint(arm.body, arm_hint);
            if (arm_type == .Never) continue;

            if (hint) |expected| {
                if (arm_type != .Unknown and !arm_type.equals(expected) and !self.canCoerce(arm_type, expected)) {
                    try self.addError("Match expression arm does not match the expected type", arm.body.getLocation());
                    return error.TypeMismatch;
                }
                result_type = expected;
                continue;
            }

            if (result_type) |current| {
                if (current == .Unknown or arm_type == .Unknown) {
                    result_type = Type.Unknown;
                } else if (!current.equals(arm_type) and
                    !self.canCoerce(arm_type, current) and !self.canCoerce(current, arm_type))
                {
                    try self.addError("Match expression arms have different types", arm.body.getLocation());
                    return error.TypeMismatch;
                } else if (self.canCoerce(current, arm_type) and !self.canCoerce(arm_type, current)) {
                    result_type = arm_type;
                }
            } else {
                result_type = arm_type;
            }
        }

        return result_type orelse Type.Never;
    }

    fn checkMatchExprPattern(self: *TypeChecker, pattern: *const ast.Expr, matched_type: Type) TypeError!void {
        switch (pattern.*) {
            .Identifier => {}, // wildcard, enum variant, or whole-value binding
            .IntegerLiteral,
            .FloatLiteral,
            .StringLiteral,
            .CharLiteral,
            .BooleanLiteral,
            .UnaryExpr,
            => {
                const pattern_type = try self.inferExpression(pattern);
                if (!self.patternCoercesToSwitchValue(pattern, pattern_type, matched_type)) {
                    try self.addError("Match pattern type must match the matched value type", pattern.getLocation());
                    return error.TypeMismatch;
                }
            },
            .RangeExpr => |range| {
                try self.checkMatchExprPattern(range.start, matched_type);
                try self.checkMatchExprPattern(range.end, matched_type);
            },
            .TupleExpr => |tuple| {
                if (matched_type != .Tuple or tuple.elements.len != matched_type.Tuple.element_types.len) {
                    try self.addError("Tuple pattern does not match the matched value type", pattern.getLocation());
                    return error.TypeMismatch;
                }
                for (tuple.elements, matched_type.Tuple.element_types) |element, element_type| {
                    try self.checkMatchExprPattern(element, element_type);
                }
            },
            else => {},
        }
    }

    fn defineMatchExprPatternBindings(self: *TypeChecker, pattern: *const ast.Expr, matched_type: Type) TypeError!void {
        switch (pattern.*) {
            .Identifier => |identifier| {
                if (std.mem.eql(u8, identifier.name, "_")) return;
                if (matched_type == .Enum) {
                    for (matched_type.Enum.variants) |variant| {
                        if (std.mem.eql(u8, variant.name, identifier.name)) return;
                    }
                }
                try self.env.define(identifier.name, matched_type);
            },
            .TupleExpr => |tuple| if (matched_type == .Tuple and tuple.elements.len == matched_type.Tuple.element_types.len) {
                for (tuple.elements, matched_type.Tuple.element_types) |element, element_type| {
                    try self.defineMatchExprPatternBindings(element, element_type);
                }
            },
            else => {},
        }
    }

    fn inferClosureExprWithHint(
        self: *TypeChecker,
        closure: *const ast.ClosureExpr,
        hint: ?Type,
    ) TypeError!Type {
        const expected_function: ?Type.FunctionType = if (hint) |expected|
            (if (expected == .Function) expected.Function else null)
        else
            null;

        if (expected_function) |expected| {
            if (expected.params.len != closure.params.len) {
                try self.addError("Closure parameter count does not match the expected function type", closure.node.loc);
                return error.TypeMismatch;
            }
        }

        const param_types = try self.allocator.alloc(Type, closure.params.len);
        var param_types_tracked = false;
        errdefer if (!param_types_tracked) self.allocator.free(param_types);

        const saved_env = try self.allocator.create(TypeEnvironment);
        saved_env.* = self.env;
        var closure_env = TypeEnvironment.init(self.allocator);
        closure_env.parent = saved_env;
        self.env = closure_env;
        defer {
            self.env.deinit();
            self.env = saved_env.*;
            self.allocator.destroy(saved_env);
        }

        for (closure.params, 0..) |param, index| {
            const param_type = if (param.type_annotation) |annotation|
                try self.parseClosureTypeExpr(annotation, closure.node.loc)
            else if (expected_function) |expected|
                expected.params[index]
            else blk: {
                try self.addError("Cannot infer closure parameter type without context", closure.node.loc);
                break :blk Type.Unknown;
            };
            param_types[index] = param_type;
            try self.env.define(param.name, param_type);
        }

        const annotated_return = if (closure.return_type) |annotation|
            try self.parseClosureTypeExpr(annotation, closure.node.loc)
        else
            null;
        const expected_return = annotated_return orelse if (expected_function) |expected|
            expected.return_type.*
        else
            null;

        const return_type = switch (closure.body) {
            .Expression => |body| blk: {
                const inferred = try self.inferExpressionWithHint(body, expected_return);
                if (expected_return) |expected| {
                    try self.checkExpressionAgainst(body, expected, inferred);
                    break :blk expected;
                }
                break :blk inferred;
            },
            .Block => |body| blk: {
                const block_return = expected_return orelse try self.inferClosureBlockReturnType(body);
                const previous_return_type = self.current_function_return_type;
                self.current_function_return_type = block_return;
                defer self.current_function_return_type = previous_return_type;
                try self.checkBlock(body);
                break :blk block_return;
            },
        };

        const return_ptr = try self.allocType(return_type);
        try self.allocated_slices.append(self.allocator, param_types);
        param_types_tracked = true;

        return Type{ .Function = .{
            .params = param_types,
            .return_type = return_ptr,
            .required_params = param_types.len,
        } };
    }

    fn inferClosureBlockReturnType(self: *TypeChecker, block: *const ast.BlockStmt) TypeError!Type {
        var inferred: ?Type = null;
        for (block.statements) |statement| {
            if (statement != .ReturnStmt) continue;
            const return_type = if (statement.ReturnStmt.value) |value|
                try self.inferExpression(value)
            else
                Type.Void;

            if (inferred) |current| {
                if (current == .Unknown or return_type == .Unknown) {
                    inferred = Type.Unknown;
                } else if (!current.equals(return_type) and
                    !self.canCoerce(return_type, current) and !self.canCoerce(current, return_type))
                {
                    try self.addError("Closure return expressions have different types", statement.ReturnStmt.node.loc);
                    return error.TypeMismatch;
                }
            } else {
                inferred = return_type;
            }
        }
        return inferred orelse Type.Void;
    }

    fn parseClosureTypeExpr(
        self: *TypeChecker,
        type_expr: *const ast.closure_nodes.TypeExpr,
        loc: ast.SourceLocation,
    ) TypeError!Type {
        return switch (type_expr.*) {
            .Named => |name| try self.parseDeclaredType(name, loc),
            .Reference => |reference| blk: {
                const inner = try self.allocType(try self.parseClosureTypeExpr(reference.inner, loc));
                break :blk if (reference.is_mut)
                    Type{ .MutableReference = inner }
                else
                    Type{ .Reference = inner };
            },
            .Pointer => |pointer| blk: {
                const inner = try self.allocType(try self.parseClosureTypeExpr(pointer.inner, loc));
                try self.markRawPointerType(inner);
                break :blk if (pointer.is_mut)
                    Type{ .MutableReference = inner }
                else
                    Type{ .Reference = inner };
            },
            .Function => |function| try self.parseClosureFunctionType(function.params, function.return_type, loc),
            .Closure => |function| try self.parseClosureFunctionType(function.params, function.return_type, loc),
            .Generic => |generic| try self.parseClosureGenericType(generic.base, generic.args, loc),
        };
    }

    fn parseClosureFunctionType(
        self: *TypeChecker,
        params: []const *ast.closure_nodes.TypeExpr,
        return_expr: ?*ast.closure_nodes.TypeExpr,
        loc: ast.SourceLocation,
    ) TypeError!Type {
        const param_types = try self.allocator.alloc(Type, params.len);
        var param_types_tracked = false;
        errdefer if (!param_types_tracked) self.allocator.free(param_types);
        for (params, 0..) |param, index| {
            param_types[index] = try self.parseClosureTypeExpr(param, loc);
        }

        const ret_val = if (return_expr) |expr|
            try self.parseClosureTypeExpr(expr, loc)
        else
            Type.Void;
        const return_type = try self.allocType(ret_val);
        try self.allocated_slices.append(self.allocator, param_types);
        param_types_tracked = true;

        return Type{ .Function = .{
            .params = param_types,
            .return_type = return_type,
            .required_params = param_types.len,
        } };
    }

    fn parseClosureGenericType(
        self: *TypeChecker,
        base: []const u8,
        args: []const *ast.closure_nodes.TypeExpr,
        loc: ast.SourceLocation,
    ) TypeError!Type {
        if ((std.mem.eql(u8, base, "Vec") or std.mem.eql(u8, base, "Array") or
            std.mem.eql(u8, base, "List")) and args.len == 1)
        {
            const element_type = try self.allocType(try self.parseClosureTypeExpr(args[0], loc));
            return Type{ .Array = .{ .element_type = element_type } };
        }
        if (std.mem.eql(u8, base, "Option") and args.len == 1) {
            const inner_type = try self.allocType(try self.parseClosureTypeExpr(args[0], loc));
            return Type{ .Optional = inner_type };
        }
        if (std.mem.eql(u8, base, "Result") and args.len == 2) {
            const ok_type = try self.allocType(try self.parseClosureTypeExpr(args[0], loc));
            const err_type = try self.allocType(try self.parseClosureTypeExpr(args[1], loc));
            return Type{ .Result = .{ .ok_type = ok_type, .err_type = err_type } };
        }

        const message = try std.fmt.allocPrint(self.allocator, "Unknown closure type '{s}'", .{base});
        defer self.allocator.free(message);
        try self.addError(message, loc);
        return Type.Unknown;
    }

    /// Hint-aware unary expression inference. The hint passes through
    /// negation so `let x: i32 = -1` types `1` as `i32` and the
    /// surrounding `-` produces `i32` as well. For `&expr` we must
    /// wrap the operand type in a Reference so a call-site hint of
    /// `*T` actually produces `*T` instead of leaking out the inner
    /// `T` (regression seen in #25 where `&arr[i]` and `&s.field`
    /// were typed as the element/field value at the call site).
    fn inferUnaryExprWithHint(
        self: *TypeChecker,
        unary: *const ast.UnaryExpr,
        hint: ?Type,
    ) TypeError!Type {
        // For address-of the hint applies to `*T` (the result type),
        // so unwrap one Reference layer before propagating into the
        // operand. Then re-wrap in a Reference on return so the
        // surrounding context sees the pointer type it expects.
        if (unary.op == .AddressOf) {
            // Taking `&local` (or `&local.field`, `&local[i]`) hands a
            // writable alias to whatever consumes it. Conservatively
            // treat that as a potential write to the root local before
            // we evaluate the operand, so the operand itself doesn't
            // trigger the "use of possibly uninitialized variable"
            // warning and downstream reads are accepted.
            if (self.aliasedRootIdent(unary.operand)) |root| {
                _ = self.uninitialized_vars.remove(root);
            }
            const operand_hint: ?Type = if (hint) |h|
                (switch (h) {
                    .Reference => |inner| inner.*,
                    .MutableReference => |inner| inner.*,
                    else => h,
                })
            else
                null;
            const operand_t = try self.inferExpressionWithHint(unary.operand, operand_hint);
            const inner_ptr = try self.allocType(operand_t);
            return Type{ .Reference = inner_ptr };
        }
        // Dereference (`*ptr`) must strip one Reference layer before the
        // hint comparison happens. Without this, `let ch: u8 = *p` (where
        // `p: *u8`) reports a spurious "expected u8, found &u8" because
        // the operand type — `&u8` — flowed through unchanged. The
        // non-hint path in `inferUnaryExpression` already does this; the
        // hint variant must mirror it. The hint can't propagate into the
        // operand here (the operand's type is `&T`, not `T`), so we drop
        // it deliberately.
        if (unary.op == .Deref) {
            const operand_t = try self.inferExpressionWithHint(unary.operand, null);
            if (self.isRawPointerOperand(unary.operand, operand_t)) {
                try self.requireUnsafe("raw pointer dereference", unary.node.loc);
            }
            if (operand_t == .Reference) return operand_t.Reference.*;
            if (operand_t == .MutableReference) return operand_t.MutableReference.*;
            return operand_t;
        }
        // Other unary ops: hint flows straight through to the operand
        // and the result type is the operand's type (matches the
        // existing Neg/Not/BitNot behaviour in `inferUnaryExpression`).
        const operand_t = try self.inferExpressionWithHint(unary.operand, hint);
        return operand_t;
    }

    fn isNumericType(t: Type) bool {
        return isIntegerType(t) or isFloatType(t);
    }

    /// True when `expr_type` is the *default* literal type that the
    /// type-checker assigns to a bare numeric literal in the absence
    /// of context. We use this to decide whether to retroactively
    /// re-type a literal once we discover its sibling expression has
    /// a more specific numeric type.
    fn isDefaultLiteralType(expr: *const ast.Expr, expr_type: Type) bool {
        return switch (expr.*) {
            .IntegerLiteral, .CharLiteral => expr_type == .Int,
            .FloatLiteral => expr_type == .Float,
            // Allow `-1` etc. — a UnaryExpr wrapping a literal is
            // morally the same default-typed literal.
            .UnaryExpr => |u| switch (u.operand.*) {
                .IntegerLiteral => expr_type == .Int,
                .FloatLiteral => expr_type == .Float,
                else => false,
            },
            else => false,
        };
    }

    /// Is `expr` a constant made of literals, all of which `dest` can hold?
    fn literalFits(expr: *const ast.Expr, dest: Type) bool {
        if (!isIntegerType(dest)) return false;
        return switch (expr.*) {
            .IntegerLiteral => |lit| integerLiteralFits(lit.value, dest),
            .CharLiteral => |lit| integerLiteralFits(ast.CharLiteral.decode(lit.value), dest),
            .UnaryExpr => |unary| unary.op == .Neg and unary.operand.* == .IntegerLiteral and
                integerLiteralFits(-unary.operand.IntegerLiteral.value, dest),
            .IfExpr => |ie| literalFits(ie.then_branch, dest) and literalFits(ie.else_branch, dest),
            else => false,
        };
    }

    /// Literal operands take the type of the other operand: `x + 1`, `c - '0'`.
    fn takesOperandType(expr: *const ast.Expr, other: Type) bool {
        return expr.* == .IntegerLiteral or literalFits(expr, other);
    }

    /// Legacy inference method (will gradually migrate to synthesizeExpression)
    fn inferExpression(self: *TypeChecker, expr: *const ast.Expr) TypeError!Type {
        return switch (expr.*) {
            .IntegerLiteral => Type.Int,
            .FloatLiteral => Type.Float,
            .StringLiteral => Type.String,
            .BooleanLiteral => Type.Bool,
            .NullLiteral => |literal| blk: {
                if (literal.kind == .undefined_value) {
                    try self.addError(
                        "cannot infer the type of undefined without a destination type",
                        literal.node.loc,
                    );
                    return error.CannotInferType;
                }
                break :blk Type.Void;
            },
            .ArrayLiteral => |array| try self.inferArrayLiteral(array),
            .ArrayRepeat => |rep| try self.inferArrayRepeat(rep, null),
            .Identifier => |id| {
                // Check ownership before use
                self.ownership_tracker.checkUse(id.name, id.node.loc) catch |err| {
                    if (err != error.UseAfterMove and err != error.UseWhileMutablyBorrowed) return err;
                    // Error already added to ownership tracker, continue type checking
                };
                try self.drop_safety_tracker.checkAccessDuringDrop(id.name, id.node.loc);

                // Use-before-def: if this identifier was declared with a
                // type annotation but never assigned, warn about reading
                // an uninitialized value. We warn once per read site and
                // keep the entry in the map so multiple bad reads each
                // generate their own warning.
                if (self.uninitialized_vars.contains(id.name)) {
                    try self.addError("use of possibly uninitialized variable", id.node.loc);
                }

                return self.env.get(id.name) orelse blk: {
                    if (std.mem.eql(u8, id.name, "None")) {
                        const unk = try self.allocator.create(Type);
                        errdefer self.allocator.destroy(unk);
                        unk.* = Type.Unknown;
                        try self.allocated_types.append(self.allocator, unk);
                        break :blk Type{ .Optional = unk };
                    }
                    try self.addError("Undefined variable", id.node.loc);
                    return error.UndefinedVariable;
                };
            },
            .BinaryExpr => |binary| try self.inferBinaryExpression(binary),
            .CallExpr => |call| try self.inferCallExpression(call),
            .StaticCallExpr => |static_call| try self.inferStaticCallExpression(static_call),
            .IndexExpr => |index| try self.inferIndexExpression(index),
            .SliceExpr => |slice| try self.inferSliceExpression(slice),
            .MemberExpr => |member| try self.inferMemberExpression(member),
            .TryExpr => |try_expr| try self.inferTryExpression(try_expr),
            .TernaryExpr => |ternary| try self.inferTernaryExpression(ternary),
            .NullCoalesceExpr => |null_coalesce| try self.inferNullCoalesceExpression(null_coalesce),
            .PipeExpr => |pipe| try self.inferPipeExpression(pipe),
            .SafeNavExpr => |safe_nav| try self.inferSafeNavExpression(safe_nav),
            .SpreadExpr => |spread| try self.inferSpreadExpression(spread),
            .TupleExpr => |tuple| try self.inferTupleExpression(tuple),
            .StructLiteral => |struct_lit| try self.inferStructLiteral(struct_lit),
            .UnaryExpr => |unary| try self.inferUnaryExpression(unary),
            .AssignmentExpr => |assign| blk: {
                const target_type = try self.inferAssignmentTarget(assign.target);
                const val_hint: ?Type = if (target_type != .Unknown) target_type else null;
                const val_type = try self.inferExpressionWithHint(assign.value, val_hint);
                if (target_type != .Unknown and val_type != .Unknown) {
                    try self.checkExpressionAgainst(assign.value, target_type, val_type);
                }
                // Clear the may-uninit bit for the root local: this covers
                // direct `x = …`, sub-component writes like `x.f = …` and
                // `x[i] = …`, and writes through a pointer alias such as
                // `*x = …` or `x.f = …` where `x` is itself a `let p =
                // &local` alias of a local. `aliasedRootIdent` follows
                // one alias edge so a write through the alias clears the
                // underlying local's may-uninit bit.
                if (self.aliasedRootIdent(assign.target)) |root| {
                    _ = self.uninitialized_vars.remove(root);
                    self.overflow_tracker.forgetRange(root);
                    if (assign.target.* == .Identifier) {
                        try self.null_safety_tracker.setNullability(root, nullabilityForBinding(target_type, assign.value));
                    }
                }
                break :blk if (target_type != .Unknown) target_type else val_type;
            },
            // Type-rewrap expressions are pass-throughs for dataflow:
            // recurse into the inner expression so any `&local` hidden
            // inside `&local as *u8` or `@ptrFromInt(&local)` still
            // triggers the may-uninit init-tracking. Without this, the
            // outer expression returned `Void` without ever visiting
            // the operand, masking initialisation through casts.
            .TypeCastExpr => |cast| blk: {
                // `&local as *u8` is a write-through-pointer pattern:
                // clear the may-uninit bit on the underlying local
                // before evaluating the operand, so the identifier
                // read inside doesn't surface a spurious warning.
                if (addressOfTarget(cast.value)) |target_local| {
                    _ = self.uninitialized_vars.remove(target_local);
                } else if (cast.value.* == .Identifier) {
                    const arg_name = cast.value.Identifier.name;
                    if (self.pointer_aliases.get(arg_name)) |target_local| {
                        _ = self.uninitialized_vars.remove(target_local);
                    }
                }
                _ = try self.inferExpression(cast.value);
                // Preserve the cast target in the semantic type. In
                // particular, `value as *T` records a raw pointer rather than
                // degrading to unit, so the following dereference or pointer
                // arithmetic can enforce its unsafe boundary.
                break :blk try self.parseDeclaredType(cast.target_type, cast.node.loc);
            },
            .ReflectExpr => |reflect| try self.inferReflectExpression(reflect, null),
            // Expression types whose inference is known but was previously
            // falling through to Void.
            .CharLiteral => Type.Int,
            .IsExpr => |is_expr| blk: {
                _ = try self.inferExpression(is_expr.value);
                break :blk Type.Bool;
            },
            .InterpolatedString => Type.String,
            .MatchExpr => |me| try self.inferMatchExprWithHint(me, null),
            .IfExpr => |ie| try self.inferIfExprWithHint(ie, null),
            .ClosureExpr => |closure| try self.inferClosureExprWithHint(closure, null),
            .BlockExpr => |block| try self.inferBlockExpression(block, null),
            .ComptimeExpr => |comptime_expr| try self.inferExpression(comptime_expr.expression),
            .AwaitExpr => |await_expr| try self.inferAwaitExpression(await_expr),
            .InlineAsm => |ia| blk: {
                try self.requireUnsafe("inline assembly", ia.node.loc);
                for (ia.inputs) |inp| {
                    _ = try self.inferExpression(inp.expr);
                }
                for (ia.outputs) |out| {
                    _ = try self.inferAssignmentTarget(out.expr);
                    if (self.aliasedRootIdent(out.expr)) |root| {
                        _ = self.uninitialized_vars.remove(root);
                        self.overflow_tracker.forgetRange(root);
                    }
                }
                break :blk Type.Void;
            },
            .SpawnExpr => |spawn_expr| try self.inferSpawnExpression(spawn_expr),
            else => Type.Void,
        };
    }

    fn inferAssignmentTarget(self: *TypeChecker, target: *const ast.Expr) TypeError!Type {
        switch (target.*) {
            .Identifier => |id| {
                try self.drop_safety_tracker.checkAccessDuringDrop(id.name, id.node.loc);
                return self.env.get(id.name) orelse {
                    try self.addError("Undefined variable", id.node.loc);
                    return error.UndefinedVariable;
                };
            },
            .MemberExpr => |member| {
                const object_type = if (member.object.* == .Identifier or member.object.* == .MemberExpr or member.object.* == .IndexExpr)
                    try self.inferAssignmentTarget(member.object)
                else
                    try self.inferExpression(member.object);
                if (object_type == .Unknown) return Type.Unknown;
                if (self.isRawPointerOperand(member.object, object_type)) {
                    try self.requireUnsafe("raw pointer dereference", member.node.loc);
                }
                var resolved = object_type;
                if (resolved == .Reference) {
                    resolved = resolved.Reference.*;
                } else if (resolved == .MutableReference) {
                    resolved = resolved.MutableReference.*;
                } else if (resolved == .Optional) {
                    resolved = resolved.Optional.*;
                }
                if (resolved == .Unknown) return Type.Unknown;
                if (resolved == .Struct) {
                    for (resolved.Struct.fields) |field| {
                        if (std.mem.eql(u8, field.name, member.member)) {
                            if (field.readonly) {
                                const msg = try std.fmt.allocPrint(
                                    self.allocator,
                                    "Cannot assign to readonly field '{s}' of struct '{s}'",
                                    .{ field.name, resolved.Struct.name },
                                );
                                defer self.allocator.free(msg);
                                try self.addError(msg, member.node.loc);
                                return error.TypeMismatch;
                            }
                            return field.type;
                        }
                    }
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Struct '{s}' has no field '{s}'",
                        .{ resolved.Struct.name, member.member },
                    );
                    defer self.allocator.free(msg);
                    try self.addError(msg, member.node.loc);
                    return error.TypeMismatch;
                }
                return try self.inferMemberExpression(member);
            },
            .IndexExpr => |index| {
                const array_type = if (index.array.* == .Identifier)
                    try self.inferAssignmentTarget(index.array)
                else
                    try self.inferExpression(index.array);
                const index_type = try self.inferExpression(index.index);
                if (!isIntegerType(index_type) and index_type != .Unknown) {
                    try self.addError("Array index must be an integer", index.node.loc);
                    return error.TypeMismatch;
                }
                if (array_type == .Unknown or index_type == .Unknown) return Type.Unknown;
                if (self.isRawPointerOperand(index.array, array_type)) {
                    try self.requireUnsafe("raw pointer dereference", index.node.loc);
                }
                if (array_type == .Reference) {
                    const pointee = array_type.Reference.*;
                    if (pointee == .Array) return pointee.Array.element_type.*;
                    return pointee;
                }
                if (array_type == .MutableReference) {
                    const pointee = array_type.MutableReference.*;
                    if (pointee == .Array) return pointee.Array.element_type.*;
                    return pointee;
                }
                if (array_type == .Array) return array_type.Array.element_type.*;
                if (array_type == .Map) return array_type.Map.value_type.*;
                try self.addError("Cannot index non-array type", index.node.loc);
                return error.TypeMismatch;
            },
            .UnaryExpr => |unary| {
                if (unary.op == .Deref) {
                    const operand_type = try self.inferExpression(unary.operand);
                    if (operand_type == .Unknown) return Type.Unknown;
                    if (self.isRawPointerOperand(unary.operand, operand_type)) {
                        try self.requireUnsafe("raw pointer dereference", unary.node.loc);
                    }
                    if (operand_type == .Reference) return operand_type.Reference.*;
                    if (operand_type == .MutableReference) return operand_type.MutableReference.*;
                    return operand_type;
                }
                return try self.inferExpression(target);
            },
            else => return try self.inferExpression(target),
        }
    }

    fn callResultType(function: Type.FunctionType) Type {
        return if (function.is_async)
            Type{ .Future = function.return_type }
        else
            function.return_type.*;
    }

    fn inferAwaitExpression(self: *TypeChecker, await_expr: *const ast.AwaitExpr) TypeError!Type {
        const operand_type = try self.inferExpression(await_expr.expression);
        if (operand_type == .Unknown) return Type.Unknown;
        if (operand_type == .Future) {
            return operand_type.Future.*;
        }
        if (operand_type == .Struct and std.mem.eql(u8, operand_type.Struct.name, "JoinHandle")) {
            for (operand_type.Struct.methods) |m| {
                if (std.mem.eql(u8, m.name, "join") and m.type == .Function) {
                    return m.type.Function.return_type.*;
                }
            }
            return Type.Void;
        }
        try self.addError("await requires an async value", await_expr.node.loc);
        return error.TypeMismatch;
    }

    fn inferSpawnExpression(self: *TypeChecker, spawn_expr: *const ast.SpawnExpr) TypeError!Type {
        const operand_type = try self.inferExpression(spawn_expr.expression);
        const result_type: Type = switch (operand_type) {
            .Future => |inner| inner.*,
            .Function => |func| func.return_type.*,
            else => operand_type,
        };

        const inner_ptr = try self.allocType(result_type);
        const void_ptr = try self.allocType(Type.Void);
        const empty_params = try self.allocTypeSlice(&.{});

        const methods = try self.allocator.alloc(Type.StructType.Field, 2);
        errdefer self.allocator.free(methods);
        methods[0] = .{ .name = "join", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
        methods[1] = .{ .name = "detach", .type = .{ .Function = .{ .params = empty_params, .return_type = void_ptr, .required_params = 0 } } };
        try self.allocated_field_slices.append(self.allocator, methods);

        return Type{ .Struct = .{
            .name = "JoinHandle",
            .fields = &.{},
            .methods = methods,
        } };
    }

    fn isLeadingDotEnumLiteral(expr: *const ast.Expr) bool {
        if (expr.* != .MemberExpr) return false;
        const obj = expr.MemberExpr.object;
        return obj.* == .Identifier and obj.Identifier.name.len == 0;
    }

    fn findEnumWithVariantInEnv(self: *const TypeChecker, variant_name: []const u8) ?Type {
        var cur: ?*const TypeEnvironment = &self.env;
        while (cur) |env| : (cur = env.parent) {
            var it = env.bindings.valueIterator();
            while (it.next()) |ty| {
                if (ty.* == .Enum) {
                    for (ty.Enum.variants) |v| {
                        if (std.mem.eql(u8, v.name, variant_name)) return ty.*;
                    }
                }
            }
        }
        return null;
    }

    fn inferBinaryExpression(self: *TypeChecker, binary: *const ast.BinaryExpr) TypeError!Type {
        const left_is_dot = (binary.op == .Equal or binary.op == .NotEqual) and isLeadingDotEnumLiteral(binary.left);
        const right_is_dot = (binary.op == .Equal or binary.op == .NotEqual) and isLeadingDotEnumLiteral(binary.right);

        var left_type: Type = undefined;
        var right_type: Type = undefined;
        if (left_is_dot and !right_is_dot) {
            right_type = try self.inferExpression(binary.right);
            left_type = try self.inferExpressionWithHint(binary.left, right_type);
        } else if (right_is_dot and !left_is_dot) {
            left_type = try self.inferExpression(binary.left);
            right_type = try self.inferExpressionWithHint(binary.right, left_type);
        } else {
            left_type = try self.inferExpression(binary.left);
            right_type = try self.inferExpression(binary.right);
        }
        if (left_type == .Unknown or right_type == .Unknown) return Type.Unknown;

        return switch (binary.op) {
            .Add => {
                // String concatenation requires two strings. Accepting either
                // operand as a string silently converted mixed tuples such as
                // `(1, "s")` after destructuring.
                if (left_type.equals(Type.String) and right_type.equals(Type.String)) {
                    return Type.String;
                }
                // Pointer + integer = pointer (C/Zig pointer arithmetic).
                // Kernel code routinely advances raw pointers by an
                // integer offset: `let p2 = data + i` where `data: *u8`.
                // Accept either argument order, but reject pointer +
                // pointer (no implicit address arithmetic).
                if (isPointerLike(left_type) and isIntegerType(right_type)) {
                    if (!self.isRawPointerType(left_type)) {
                        try self.addError("Pointer arithmetic requires a raw pointer", binary.node.loc);
                        return error.TypeMismatch;
                    }
                    try self.requireUnsafe("raw pointer arithmetic", binary.node.loc);
                    return left_type;
                }
                if (isIntegerType(left_type) and isPointerLike(right_type)) {
                    if (!self.isRawPointerType(right_type)) {
                        try self.addError("Pointer arithmetic requires a raw pointer", binary.node.loc);
                        return error.TypeMismatch;
                    }
                    try self.requireUnsafe("raw pointer arithmetic", binary.node.loc);
                    return right_type;
                }
                // Numeric addition
                if (isIntegerType(left_type) and isIntegerType(right_type)) {
                    if (left_type.equals(right_type)) return left_type;
                    if (left_type == .Int and takesOperandType(binary.left, right_type)) return right_type;
                    if (right_type == .Int and takesOperandType(binary.right, left_type)) return left_type;
                    return Type.Int;
                } else if ((isFloatType(left_type) or isIntegerType(left_type)) and
                    (isFloatType(right_type) or isIntegerType(right_type)))
                {
                    if (left_type.equals(right_type)) return left_type;
                    return Type.Float;
                } else {
                    try self.addError("Addition requires numeric or string types", binary.node.loc);
                    return error.TypeMismatch;
                }
            },
            .Sub, .Mul, .Div, .Mod, .IntDiv, .CheckedAdd, .CheckedSub, .CheckedMul, .CheckedDiv => {
                // Check for division by zero at compile time
                if (binary.op == .Div or binary.op == .Mod or binary.op == .IntDiv or binary.op == .CheckedDiv) {
                    if (binary.right.* == .IntegerLiteral and binary.right.IntegerLiteral.value == 0) {
                        try self.addError("Division by zero", binary.node.loc);
                        return error.DivisionByZero;
                    } else if (binary.right.* == .FloatLiteral and binary.right.FloatLiteral.value == 0.0) {
                        try self.addError("Division by zero", binary.node.loc);
                        return error.DivisionByZero;
                    }
                }

                // Pointer - integer = pointer. Pointer - pointer is not
                // supported (would require a ptrdiff type — out of scope).
                if (binary.op == .Sub and isPointerLike(left_type) and isIntegerType(right_type)) {
                    if (!self.isRawPointerType(left_type)) {
                        try self.addError("Pointer arithmetic requires a raw pointer", binary.node.loc);
                        return error.TypeMismatch;
                    }
                    try self.requireUnsafe("raw pointer arithmetic", binary.node.loc);
                    return left_type;
                }

                if (isIntegerType(left_type) and isIntegerType(right_type)) {
                    if (left_type.equals(right_type)) return left_type;
                    if (left_type == .Int and takesOperandType(binary.left, right_type)) return right_type;
                    if (right_type == .Int and takesOperandType(binary.right, left_type)) return left_type;
                    return Type.Int;
                } else if ((isFloatType(left_type) or isIntegerType(left_type)) and
                    (isFloatType(right_type) or isIntegerType(right_type)))
                {
                    if (left_type.equals(right_type)) return left_type;
                    return Type.Float;
                } else {
                    try self.addError("Arithmetic operation requires numeric types", binary.node.loc);
                    return error.TypeMismatch;
                }
            },
            .Equal, .NotEqual => {
                const left_null = binary.left.* == .NullLiteral;
                const right_null = binary.right.* == .NullLiteral;
                const compatible = left_type.equals(right_type) or
                    self.canCoerce(left_type, right_type) or
                    self.canCoerce(right_type, left_type) or
                    (isIntegerType(left_type) and isIntegerType(right_type)) or
                    ((isIntegerType(left_type) or isFloatType(left_type)) and (isIntegerType(right_type) or isFloatType(right_type))) or
                    (left_type == .Optional and (right_null or right_type == .Void or right_type == .Optional)) or
                    (right_type == .Optional and (left_null or left_type == .Void or left_type == .Optional)) or
                    (isPointerLike(left_type) and (isPointerLike(right_type) or right_null or (binary.right.* == .IntegerLiteral and binary.right.IntegerLiteral.value == 0))) or
                    (isPointerLike(right_type) and (left_null or (binary.left.* == .IntegerLiteral and binary.left.IntegerLiteral.value == 0)));
                if (!compatible) {
                    try self.addError("Equality comparison requires compatible types", binary.node.loc);
                    return error.TypeMismatch;
                }
                return Type.Bool;
            },
            .Less, .LessEq, .Greater, .GreaterEq => {
                const both_numeric = (isIntegerType(left_type) or isFloatType(left_type)) and
                    (isIntegerType(right_type) or isFloatType(right_type));
                const both_string = left_type.equals(Type.String) and right_type.equals(Type.String);
                const both_ptr = isPointerLike(left_type) and isPointerLike(right_type);
                if (!both_numeric and !both_string and !both_ptr) {
                    try self.addError("Relational comparison requires compatible ordered types", binary.node.loc);
                    return error.TypeMismatch;
                }
                return Type.Bool;
            },
            .And, .Or => {
                if (!left_type.equals(Type.Bool) or !right_type.equals(Type.Bool)) {
                    try self.addError("Logical operation requires boolean types", binary.node.loc);
                    return error.TypeMismatch;
                }
                return Type.Bool;
            },
            .BitAnd, .BitOr, .BitXor, .LeftShift, .RightShift => {
                // Use isIntegerType to support sized integers (i32, u32, etc.)
                if (!isIntegerType(left_type) or !isIntegerType(right_type)) {
                    try self.addError("Bitwise operation requires integer types", binary.node.loc);
                    return error.TypeMismatch;
                }
                if (left_type.equals(right_type)) return left_type;
                if (left_type == .Int and binary.left.* == .IntegerLiteral) return right_type;
                if (right_type == .Int and binary.right.* == .IntegerLiteral) return left_type;
                return Type.Int;
            },
            else => Type.Void,
        };
    }

    fn forgetAssignedOverflowRangesInBlock(self: *TypeChecker, block: *const ast.BlockStmt) void {
        self.forgetAssignedOverflowRangesInStmts(block.statements);
    }

    fn forgetAssignedOverflowRangesInStmts(self: *TypeChecker, stmts: []const ast.Stmt) void {
        for (stmts) |stmt| {
            switch (stmt) {
                .BlockStmt => |b| self.forgetAssignedOverflowRangesInBlock(b),
                .IfStmt => |is| {
                    self.forgetAssignedOverflowRangesInExpr(is.condition);
                    self.forgetAssignedOverflowRangesInBlock(is.then_block);
                    if (is.else_block) |eb| self.forgetAssignedOverflowRangesInBlock(eb);
                },
                .IfLetStmt => |il| {
                    self.forgetAssignedOverflowRangesInExpr(il.value);
                    self.forgetAssignedOverflowRangesInBlock(il.then_block);
                    if (il.else_block) |eb| self.forgetAssignedOverflowRangesInBlock(eb);
                },
                .WhileStmt => |w| {
                    self.forgetAssignedOverflowRangesInExpr(w.condition);
                    self.forgetAssignedOverflowRangesInBlock(w.body);
                    if (w.continue_expr) |ce| self.forgetAssignedOverflowRangesInExpr(ce);
                },
                .DoWhileStmt => |dw| {
                    self.forgetAssignedOverflowRangesInBlock(dw.body);
                    self.forgetAssignedOverflowRangesInExpr(dw.condition);
                },
                .ForStmt => |f| {
                    self.forgetAssignedOverflowRangesInExpr(f.iterable);
                    self.forgetAssignedOverflowRangesInBlock(f.body);
                },
                .SwitchStmt => |sw| {
                    self.forgetAssignedOverflowRangesInExpr(sw.value);
                    for (sw.cases) |cc| self.forgetAssignedOverflowRangesInStmts(cc.body);
                },
                .TryStmt => |ts| {
                    self.forgetAssignedOverflowRangesInBlock(ts.try_block);
                    for (ts.catch_clauses) |cc| self.forgetAssignedOverflowRangesInBlock(cc.body);
                    if (ts.finally_block) |fb| self.forgetAssignedOverflowRangesInBlock(fb);
                },
                .DeferStmt => |ds| self.forgetAssignedOverflowRangesInExpr(ds.body),
                .ReturnStmt => |rs| if (rs.value) |v| self.forgetAssignedOverflowRangesInExpr(v),
                .ExprStmt => |e| self.forgetAssignedOverflowRangesInExpr(e),
                .LetDecl => |ld| if (ld.value) |v| self.forgetAssignedOverflowRangesInExpr(v),
                else => {},
            }
        }
    }

    fn forgetAssignedOverflowRangesInExpr(self: *TypeChecker, expr: *const ast.Expr) void {
        switch (expr.*) {
            .AssignmentExpr => |a| {
                if (self.aliasedRootIdent(a.target)) |root| {
                    self.overflow_tracker.forgetRange(root);
                }
                self.forgetAssignedOverflowRangesInExpr(a.target);
                self.forgetAssignedOverflowRangesInExpr(a.value);
            },
            .BinaryExpr => |b| {
                self.forgetAssignedOverflowRangesInExpr(b.left);
                self.forgetAssignedOverflowRangesInExpr(b.right);
            },
            .UnaryExpr => |u| self.forgetAssignedOverflowRangesInExpr(u.operand),
            .IfExpr => |ie| {
                self.forgetAssignedOverflowRangesInExpr(ie.condition);
                self.forgetAssignedOverflowRangesInExpr(ie.then_branch);
                self.forgetAssignedOverflowRangesInExpr(ie.else_branch);
            },
            .TernaryExpr => |te| {
                self.forgetAssignedOverflowRangesInExpr(te.condition);
                self.forgetAssignedOverflowRangesInExpr(te.true_val);
                self.forgetAssignedOverflowRangesInExpr(te.false_val);
            },
            .CallExpr => |ce| {
                self.forgetAssignedOverflowRangesInExpr(ce.callee);
                for (ce.args) |arg| self.forgetAssignedOverflowRangesInExpr(arg);
                for (ce.named_args) |na| self.forgetAssignedOverflowRangesInExpr(na.value);
            },
            .IndexExpr => |ie| {
                self.forgetAssignedOverflowRangesInExpr(ie.array);
                self.forgetAssignedOverflowRangesInExpr(ie.index);
            },
            .MemberExpr => |me| self.forgetAssignedOverflowRangesInExpr(me.object),
            .TypeCastExpr => |tc| self.forgetAssignedOverflowRangesInExpr(tc.value),
            .InlineAsm => |ia| {
                for (ia.outputs) |out| {
                    if (self.aliasedRootIdent(out.expr)) |root| {
                        self.overflow_tracker.forgetRange(root);
                    }
                }
            },
            .BlockExpr => |be| self.forgetAssignedOverflowRangesInStmts(be.statements),
            else => {},
        }
    }

    fn knownIntegerRange(self: *TypeChecker, expr: *const ast.Expr) ?overflow_detection.ValueRange {
        return switch (expr.*) {
            .IntegerLiteral => |literal| overflow_detection.ValueRange.fromConstant(literal.value),
            .UnaryExpr => |unary| blk: {
                if (unary.op != .Neg or unary.operand.* != .IntegerLiteral) break :blk null;
                const value = std.math.sub(i128, 0, unary.operand.IntegerLiteral.value) catch break :blk null;
                break :blk overflow_detection.ValueRange.fromConstant(value);
            },
            .Identifier => |identifier| self.overflow_tracker.getRange(identifier.name),
            else => null,
        };
    }

    /// Evaluate the statically known range of an integer expression and route
    /// each arithmetic operation through OverflowTracker. Unknown operands do
    /// not produce speculative diagnostics; runtime overflow checks remain
    /// responsible for those paths.
    fn analyzeIntegerRange(
        self: *TypeChecker,
        expr: *const ast.Expr,
        result_type: Type,
    ) TypeError!?overflow_detection.ValueRange {
        if (self.knownIntegerRange(expr)) |range| return range;
        if (expr.* != .BinaryExpr) return null;

        const binary = expr.BinaryExpr;
        const left = (try self.analyzeIntegerRange(binary.left, result_type)) orelse return null;
        const right = (try self.analyzeIntegerRange(binary.right, result_type)) orelse return null;
        return switch (binary.op) {
            .Add => try self.overflow_tracker.checkAdd(left, right, result_type, binary.node.loc),
            .Sub => try self.overflow_tracker.checkSub(left, right, result_type, binary.node.loc),
            .Mul => try self.overflow_tracker.checkMul(left, right, result_type, binary.node.loc),
            .Div, .Mod => blk: {
                try self.overflow_tracker.checkDivForType(left, right, result_type, binary.node.loc);
                break :blk null;
            },
            else => null,
        };
    }

    fn inferCallExpression(self: *TypeChecker, call: *const ast.CallExpr) TypeError!Type {
        return try self.inferCallExpressionWithHint(call, null);
    }

    fn inferCallExpressionWithHint(self: *TypeChecker, call: *const ast.CallExpr, hint: ?Type) TypeError!Type {
        if (call.callee.* == .Identifier) {
            const func_name = call.callee.Identifier.name;
            const declared_type = self.env.get(func_name);
            // Built-in Option/Result constructors when not shadowed by user declarations.
            if (declared_type == null and call.args.len == 1 and call.named_args.len == 0) {
                if (std.mem.eql(u8, func_name, "Some")) {
                    const inner_hint: ?Type = if (hint != null and hint.? == .Optional) hint.?.Optional.* else null;
                    const inner_ty = try self.inferExpressionWithHint(call.args[0], inner_hint);
                    const inner_ptr = try self.allocType(inner_ty);
                    return Type{ .Optional = inner_ptr };
                }
                if (std.mem.eql(u8, func_name, "Ok")) {
                    const ok_hint: ?Type = if (hint != null and hint.? == .Result) hint.?.Result.ok_type.* else null;
                    const ok_ty = try self.inferExpressionWithHint(call.args[0], ok_hint);
                    const ok_ptr = try self.allocType(ok_ty);
                    const err_ptr = try self.allocType(if (hint != null and hint.? == .Result) hint.?.Result.err_type.* else Type.Unknown);
                    return Type{ .Result = .{ .ok_type = ok_ptr, .err_type = err_ptr } };
                }
                if (std.mem.eql(u8, func_name, "Err")) {
                    const err_hint: ?Type = if (hint != null and hint.? == .Result) hint.?.Result.err_type.* else null;
                    const err_ty = try self.inferExpressionWithHint(call.args[0], err_hint);
                    const ok_ptr = try self.allocType(if (hint != null and hint.? == .Result) hint.?.Result.ok_type.* else Type.Unknown);
                    const err_ptr = try self.allocType(err_ty);
                    return Type{ .Result = .{ .ok_type = ok_ptr, .err_type = err_ptr } };
                }
            }
            const intrinsic_type = if (self.kernel_mode and declared_type == null)
                kernel_intrinsic_types.get(func_name)
            else
                null;
            if (intrinsic_type != null and call.named_args.len != 0) {
                try self.addError("Kernel intrinsics require positional arguments", call.node.loc);
                return error.TypeMismatch;
            }
            const func_type = declared_type orelse intrinsic_type orelse {
                // Function may be from an imported module — we don't
                // know its parameter types, so we walk arguments for
                // init-tracking side effects in the obvious cases:
                //   - `&local` (or wrapped in casts/`@ptrFromInt`)
                //   - a let-bound alias of a local
                // Without this, an imported `fill(&buf)` would never
                // visit `&buf` and the may-uninit bit would persist.
                // We clear the bit BEFORE evaluating the arg so the
                // identifier read inside the arg doesn't surface a
                // spurious warning. Bare-integer arguments are NOT
                // cleared here — only pointer-shaped expressions —
                // so a `var x: u32` passed by value still warns.
                for (call.args) |arg| {
                    if (addressOfTarget(arg)) |target_local| {
                        _ = self.uninitialized_vars.remove(target_local);
                    } else if (arg.* == .Identifier) {
                        const arg_name = arg.Identifier.name;
                        if (self.pointer_aliases.get(arg_name)) |target_local| {
                            _ = self.uninitialized_vars.remove(target_local);
                        } else if (self.env.get(arg_name)) |arg_local_type| {
                            // Bare array/struct local decays to a
                            // pointer at the call boundary; treat as
                            // a potential init through the callee.
                            const decays = arg_local_type == .Array or
                                arg_local_type == .Struct or
                                arg_local_type == .Reference or
                                arg_local_type == .MutableReference;
                            if (decays) {
                                _ = self.uninitialized_vars.remove(arg_name);
                            }
                        }
                    }
                    _ = self.inferExpression(arg) catch {};
                }
                for (call.named_args) |named_arg| {
                    _ = self.inferExpression(named_arg.value) catch {};
                }
                const message = try std.fmt.allocPrint(self.allocator, "Undefined function '{s}'", .{func_name});
                defer self.allocator.free(message);
                try self.addError(message, call.node.loc);
                return Type.Unknown;
            };

            if (func_type == .Function) {
                if (func_type.Function.requires_unsafe) {
                    try self.requireUnsafe("call to unsafe or external function", call.node.loc);
                }
                // Check argument types
                const expected_params = func_type.Function.params;

                const is_variadic_output = std.mem.eql(u8, func_name, "print") or
                    std.mem.eql(u8, func_name, "println");
                if (is_variadic_output) {
                    for (call.args) |arg| {
                        _ = try self.inferExpression(arg);
                    }
                    for (call.named_args) |named_arg| {
                        _ = try self.inferExpression(named_arg.value);
                    }
                } else {
                    // Get required params count (if not set, all params are required)
                    const required_params = func_type.Function.required_params orelse expected_params.len;

                    // Total provided arguments = positional + named
                    const total_provided = call.args.len + call.named_args.len;

                    // Check: args >= required_params AND args <= total_params
                    if (total_provided < required_params or total_provided > expected_params.len) {
                        try self.addError("Wrong number of arguments", call.node.loc);
                        return error.WrongNumberOfArguments;
                    }

                    // Type check positional arguments. Pass each
                    // parameter's declared type as a hint so a bare
                    // numeric literal at a call site (`f(1000)` where
                    // the param is `u32`) is typed as the parameter
                    // type instead of the default `int`.
                    for (call.args, 0..) |arg, i| {
                        const param_hint: ?Type = if (i < expected_params.len) expected_params[i] else null;
                        // When the parameter is pointer-like (`*T`,
                        // `&mut T`, or a raw integer pointer like `u64`
                        // used kernel-style) and the argument is one
                        // of: an `&local` (possibly through casts), a
                        // let-bound alias of a local, or a bare array
                        // / struct local variable (decaying to a
                        // pointer at the call site), the callee may
                        // write through that pointer. Conservatively
                        // clear the local's may-uninit bit BEFORE
                        // evaluating the operand so the identifier
                        // read inside the arg doesn't surface a
                        // spurious "use of possibly uninitialized
                        // variable" warning. Bare numeric locals
                        // passed by value are intentionally excluded
                        // so genuinely uninitialised reads still warn.
                        if (i < expected_params.len) {
                            const expected = expected_params[i];
                            // `Array` covers kernel-style signatures
                            // like `fn copy_str(buf: [u8; N], …)` where
                            // the buffer decays to a write-through
                            // pointer at the call boundary.
                            const is_pointer_like = expected == .Reference or
                                expected == .MutableReference or
                                expected == .U64 or expected == .I64 or
                                expected == .Array;
                            if (is_pointer_like) {
                                if (addressOfTarget(arg)) |target_local| {
                                    _ = self.uninitialized_vars.remove(target_local);
                                } else if (arg.* == .Identifier) {
                                    const arg_name = arg.Identifier.name;
                                    if (self.pointer_aliases.get(arg_name)) |target_local| {
                                        _ = self.uninitialized_vars.remove(target_local);
                                    } else {
                                        // Bare local identifier of a
                                        // non-numeric kind — most
                                        // likely an array/struct whose
                                        // address is being taken
                                        // implicitly at the call
                                        // boundary. Clear its bit too;
                                        // the type-mismatch path below
                                        // will still flag genuinely
                                        // wrong calls.
                                        if (self.env.get(arg_name)) |arg_local_type| {
                                            const decays = arg_local_type == .Array or
                                                arg_local_type == .Struct or
                                                arg_local_type == .Reference or
                                                arg_local_type == .MutableReference;
                                            if (decays) {
                                                _ = self.uninitialized_vars.remove(arg_name);
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        const arg_type = try self.inferExpressionWithHint(arg, param_hint);
                        // Unknown suppresses a follow-on mismatch after its
                        // primary diagnostic. Void is a concrete unit value.
                        // String → raw-pointer/address coercion is only permitted in
                        // kernel mode or inside `unsafe`.
                        const is_string_to_pointer_like =
                            (self.kernel_mode or self.unsafe_depth > 0) and
                            arg_type == .String and
                            (expected_params[i] == .U64 or expected_params[i] == .I64 or
                                self.isRawPointerType(expected_params[i]));
                        const is_integer_literal_slack = blk_lit: {
                            if (!isIntegerType(expected_params[i])) break :blk_lit false;
                            if (arg.* == .IntegerLiteral) {
                                break :blk_lit integerLiteralFits(arg.IntegerLiteral.value, expected_params[i]);
                            }
                            if (arg.* == .UnaryExpr and arg.UnaryExpr.op == .Neg and arg.UnaryExpr.operand.* == .IntegerLiteral) {
                                break :blk_lit integerLiteralFits(-arg.UnaryExpr.operand.IntegerLiteral.value, expected_params[i]);
                            }
                            break :blk_lit false;
                        };
                        const is_null_raw_ptr =
                            (self.kernel_mode or self.unsafe_depth > 0) and
                            arg.* == .IntegerLiteral and arg.IntegerLiteral.value == 0 and
                            self.isRawPointerType(expected_params[i]);
                        const is_cross_ts_call = self.ts_imported_symbols.contains(func_name);
                        const is_ts_number_int = is_cross_ts_call and isIntegerType(arg_type) and expected_params[i] == .F64;
                        if (arg_type != .Unknown and expected_params[i] != .Unknown and
                            !arg_type.equals(expected_params[i]) and !self.canCoerce(arg_type, expected_params[i]) and
                            !is_string_to_pointer_like and !is_integer_literal_slack and !is_null_raw_ptr and !is_ts_number_int)
                        {
                            if (is_cross_ts_call) {
                                try self.addErrorWithCode(
                                    "Cross-frontend argument type mismatch calling TypeScript export",
                                    call.node.loc,
                                    ts_diagnostics.HmCodes.cross_frontend_type_mismatch,
                                );
                            } else {
                                try self.addError("Argument type mismatch", call.node.loc);
                            }
                            return error.TypeMismatch;
                        }
                    }

                    // Type check named arguments (we'd need parameter names to do full validation)
                    // For now, just type check the expressions
                    for (call.named_args) |named_arg| {
                        _ = try self.inferExpression(named_arg.value);
                    }
                }

                return callResultType(func_type.Function);
            }

            const message = try std.fmt.allocPrint(self.allocator, "Value '{s}' is not callable", .{func_name});
            defer self.allocator.free(message);
            try self.addError(message, call.node.loc);
            return Type.Unknown;
        }

        // Handle method calls on objects (string methods, struct methods, etc.)
        if (call.callee.* == .MemberExpr) {
            const member = call.callee.*.MemberExpr;

            // First, infer the type of the object being called on
            const object_type = try self.inferExpression(member.object);
            const method_name = member.member;

            // External/opaque namespaces (`basics`, `std`, unresolved imports)
            // bind Type.Unknown; walk arguments for init-tracking and return
            // Type.Unknown instead of falling through to Void heuristics.
            if (object_type == .Unknown) {
                for (call.args) |arg| {
                    if (addressOfTarget(arg)) |target_local| {
                        _ = self.uninitialized_vars.remove(target_local);
                    } else if (arg.* == .Identifier) {
                        const arg_name = arg.Identifier.name;
                        if (self.pointer_aliases.get(arg_name)) |target_local| {
                            _ = self.uninitialized_vars.remove(target_local);
                        } else if (self.env.get(arg_name)) |arg_local_type| {
                            const decays = arg_local_type == .Array or
                                arg_local_type == .Struct or
                                arg_local_type == .Reference or
                                arg_local_type == .MutableReference;
                            if (decays) _ = self.uninitialized_vars.remove(arg_name);
                        } else if (isPrimitiveTypeName(arg_name)) {
                            // Comptime primitive type argument passed to an opaque namespace function (e.g. `std.mem.eql(u8, a, b)`).
                            continue;
                        }
                    }
                    _ = self.inferExpression(arg) catch {};
                }
                for (call.named_args) |named_arg| {
                    _ = self.inferExpression(named_arg.value) catch {};
                }
                return Type.Unknown;
            }

            // Imported namespaces are represented as typed structs whose
            // fields are their public exports. If the selected export is a
            // function, apply the same arity and argument checks as a direct
            // function call and preserve its return type.
            if (object_type == .Struct) {
                for (object_type.Struct.fields) |field| {
                    if (!std.mem.eql(u8, field.name, method_name) or field.type != .Function) continue;
                    const function = field.type.Function;
                    if (function.requires_unsafe) {
                        try self.requireUnsafe("call to unsafe or external function", call.node.loc);
                    }
                    const required = function.required_params orelse function.params.len;
                    const provided = call.args.len + call.named_args.len;
                    const is_cross_ts_ns = member.object.* == .Identifier and
                        self.ts_imported_namespaces.contains(member.object.Identifier.name);
                    if (provided < required or provided > function.params.len) {
                        if (is_cross_ts_ns) {
                            try self.addErrorWithCode(
                                "Cross-frontend argument count mismatch calling TypeScript export",
                                call.node.loc,
                                ts_diagnostics.HmCodes.cross_frontend_type_mismatch,
                            );
                        } else {
                            try self.addError("Wrong number of arguments", call.node.loc);
                        }
                        return error.WrongNumberOfArguments;
                    }
                    for (call.args, 0..) |argument, index| {
                        const actual = try self.inferExpressionWithHint(argument, function.params[index]);
                        if (is_cross_ts_ns and isIntegerType(actual) and function.params[index] == .F64) {
                            continue;
                        }
                        const errs_before = self.errors.items.len;
                        self.checkExpressionAgainst(argument, function.params[index], actual) catch |err| {
                            if (is_cross_ts_ns) {
                                if (self.errors.items.len > errs_before) {
                                    self.errors.items[self.errors.items.len - 1].code = ts_diagnostics.HmCodes.cross_frontend_type_mismatch;
                                } else {
                                    try self.addErrorWithCode(
                                        "Cross-frontend argument type mismatch calling TypeScript export",
                                        call.node.loc,
                                        ts_diagnostics.HmCodes.cross_frontend_type_mismatch,
                                    );
                                }
                            }
                            return err;
                        };
                    }
                    for (call.named_args) |named_argument| {
                        _ = try self.inferExpression(named_argument.value);
                    }
                    return callResultType(function);
                }
                for (object_type.Struct.methods) |method| {
                    if (!std.mem.eql(u8, method.name, method_name)) continue;
                    const function = method.type.Function;
                    if (function.requires_unsafe) {
                        try self.requireUnsafe("call to unsafe or external function", call.node.loc);
                    }
                    const required = function.required_params orelse function.params.len;
                    const provided = call.args.len + call.named_args.len;
                    const is_cross_ts_ns = member.object.* == .Identifier and
                        self.ts_imported_namespaces.contains(member.object.Identifier.name);
                    if (provided < required or provided > function.params.len) {
                        if (is_cross_ts_ns) {
                            try self.addErrorWithCode(
                                "Cross-frontend argument count mismatch calling TypeScript export",
                                call.node.loc,
                                ts_diagnostics.HmCodes.cross_frontend_type_mismatch,
                            );
                        } else {
                            try self.addError("Wrong number of arguments", call.node.loc);
                        }
                        return error.WrongNumberOfArguments;
                    }
                    for (call.args, 0..) |argument, index| {
                        const actual = try self.inferExpressionWithHint(argument, function.params[index]);
                        if (is_cross_ts_ns and isIntegerType(actual) and function.params[index] == .F64) {
                            continue;
                        }
                        const errs_before = self.errors.items.len;
                        self.checkExpressionAgainst(argument, function.params[index], actual) catch |err| {
                            if (is_cross_ts_ns) {
                                if (self.errors.items.len > errs_before) {
                                    self.errors.items[self.errors.items.len - 1].code = ts_diagnostics.HmCodes.cross_frontend_type_mismatch;
                                } else {
                                    try self.addErrorWithCode(
                                        "Cross-frontend argument type mismatch calling TypeScript export",
                                        call.node.loc,
                                        ts_diagnostics.HmCodes.cross_frontend_type_mismatch,
                                    );
                                }
                            }
                            return err;
                        };
                    }
                    for (call.named_args) |named_argument| {
                        _ = try self.inferExpression(named_argument.value);
                    }
                    return callResultType(function);
                }

                if (member.object.* == .Identifier) {
                    const namespace_name = member.object.Identifier.name;
                    if (self.isModuleNamespaceBinding(namespace_name, object_type)) {
                        // A module namespace is closed over its public exports.
                        // Do not let an absent export fall through to the loose
                        // object-method heuristics below, where it used to
                        // synthesize `void` and trigger a misleading mismatch
                        // at the enclosing assignment or return statement.
                        for (call.args) |arg| {
                            if (addressOfTarget(arg)) |target_local| {
                                _ = self.uninitialized_vars.remove(target_local);
                            } else if (arg.* == .Identifier) {
                                const arg_name = arg.Identifier.name;
                                if (self.pointer_aliases.get(arg_name)) |target_local| {
                                    _ = self.uninitialized_vars.remove(target_local);
                                } else if (self.env.get(arg_name)) |arg_local_type| {
                                    const decays = arg_local_type == .Array or
                                        arg_local_type == .Struct or
                                        arg_local_type == .Reference or
                                        arg_local_type == .MutableReference;
                                    if (decays) {
                                        _ = self.uninitialized_vars.remove(arg_name);
                                    }
                                }
                            }
                            _ = self.inferExpression(arg) catch {};
                        }
                        for (call.named_args) |named_arg| {
                            _ = self.inferExpression(named_arg.value) catch {};
                        }
                        const message = try std.fmt.allocPrint(
                            self.allocator,
                            "Module '{s}' has no exported member '{s}'",
                            .{ namespace_name, method_name },
                        );
                        defer self.allocator.free(message);
                        try self.addError(message, member.node.loc);
                        return Type.Unknown;
                    }
                }
            }

            // Handle Enum methods (`enum Foo { ... fn bar(self) ... }`)
            const enum_receiver: ?Type.EnumType = switch (object_type) {
                .Enum => |e| e,
                .Reference => |r| if (r.* == .Enum) r.Enum else null,
                .MutableReference => |r| if (r.* == .Enum) r.Enum else null,
                else => null,
            };
            if (enum_receiver) |enum_ty| {
                for (enum_ty.methods) |method| {
                    if (!std.mem.eql(u8, method.name, method_name)) continue;
                    const function = method.type.Function;
                    if (function.requires_unsafe) {
                        try self.requireUnsafe("call to unsafe or external function", call.node.loc);
                    }
                    const required = function.required_params orelse function.params.len;
                    const provided = call.args.len + call.named_args.len;
                    if (provided < required or provided > function.params.len) {
                        try self.addError("Wrong number of arguments", call.node.loc);
                        return error.WrongNumberOfArguments;
                    }
                    for (call.args, 0..) |argument, index| {
                        const actual = try self.inferExpressionWithHint(argument, function.params[index]);
                        try self.checkExpressionAgainst(argument, function.params[index], actual);
                    }
                    for (call.named_args) |named_argument| {
                        _ = try self.inferExpression(named_argument.value);
                    }
                    return callResultType(function);
                }
            }

            // Handle Option<T> (?T) built-in methods
            if (object_type == .Optional) {
                if (std.mem.eql(u8, method_name, "is_some") or std.mem.eql(u8, method_name, "is_none")) {
                    return Type.Bool;
                }
                if (std.mem.eql(u8, method_name, "unwrap") or std.mem.eql(u8, method_name, "expect")) {
                    for (call.args) |arg| _ = try self.inferExpression(arg);
                    return object_type.Optional.*;
                }
                if (std.mem.eql(u8, method_name, "unwrap_or")) {
                    if (call.args.len >= 1) {
                        const actual = try self.inferExpressionWithHint(call.args[0], object_type.Optional.*);
                        try self.checkExpressionAgainst(call.args[0], object_type.Optional.*, actual);
                    }
                    return object_type.Optional.*;
                }
            }

            // Handle Result<T, E> built-in methods
            if (object_type == .Result) {
                if (std.mem.eql(u8, method_name, "is_ok") or std.mem.eql(u8, method_name, "is_err")) {
                    return Type.Bool;
                }
                if (std.mem.eql(u8, method_name, "unwrap") or std.mem.eql(u8, method_name, "expect")) {
                    for (call.args) |arg| _ = try self.inferExpression(arg);
                    return object_type.Result.ok_type.*;
                }
                if (std.mem.eql(u8, method_name, "unwrap_or")) {
                    if (call.args.len >= 1) {
                        const actual = try self.inferExpressionWithHint(call.args[0], object_type.Result.ok_type.*);
                        try self.checkExpressionAgainst(call.args[0], object_type.Result.ok_type.*, actual);
                    }
                    return object_type.Result.ok_type.*;
                }
                if (std.mem.eql(u8, method_name, "unwrap_err")) {
                    return object_type.Result.err_type.*;
                }
            }

            // Handle String methods
            if (object_type == .String) {
                if (std.mem.eql(u8, method_name, "is_empty")) {
                    if (call.args.len != 0) {
                        try self.addError("String.is_empty takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.Bool;
                }
                if (std.mem.eql(u8, method_name, "len")) {
                    if (call.args.len != 0) {
                        try self.addError("String.len takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.Int;
                }
                if (std.mem.eql(u8, method_name, "contains") or
                    std.mem.eql(u8, method_name, "starts_with") or
                    std.mem.eql(u8, method_name, "ends_with"))
                {
                    if (call.args.len != 1) {
                        try self.addError("String predicate method requires 1 string argument", call.node.loc);
                        return error.TypeMismatch;
                    }
                    const a0 = try self.inferExpressionWithHint(call.args[0], Type.String);
                    try self.checkExpressionAgainst(call.args[0], Type.String, a0);
                    return Type.Bool;
                }
                if (std.mem.eql(u8, method_name, "find") or
                    std.mem.eql(u8, method_name, "rfind"))
                {
                    if (call.args.len != 1) {
                        try self.addError("String search method requires 1 string argument", call.node.loc);
                        return error.TypeMismatch;
                    }
                    const a0 = try self.inferExpressionWithHint(call.args[0], Type.String);
                    try self.checkExpressionAgainst(call.args[0], Type.String, a0);
                    return Type.Int;
                }
                if (std.mem.eql(u8, method_name, "to_lowercase") or
                    std.mem.eql(u8, method_name, "to_uppercase") or
                    std.mem.eql(u8, method_name, "trim") or
                    std.mem.eql(u8, method_name, "clone") or
                    std.mem.eql(u8, method_name, "copy"))
                {
                    if (call.args.len != 0) {
                        try self.addError("String method takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.String;
                }
                if (std.mem.eql(u8, method_name, "substr")) {
                    if (call.args.len < 1 or call.args.len > 2) {
                        try self.addError("String.substr requires 1 or 2 integer arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    for (call.args) |arg| {
                        const at = try self.inferExpression(arg);
                        if (at != .Unknown and !isIntegerType(at)) {
                            try self.addError("String.substr arguments must be integers", arg.getLocation());
                            return error.TypeMismatch;
                        }
                    }
                    return Type.String;
                }
                if (std.mem.eql(u8, method_name, "replace")) {
                    if (call.args.len != 2) {
                        try self.addError("String.replace requires 2 string arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    for (call.args) |arg| {
                        const at = try self.inferExpressionWithHint(arg, Type.String);
                        try self.checkExpressionAgainst(arg, Type.String, at);
                    }
                    return Type.String;
                }
                const message = try std.fmt.allocPrint(self.allocator, "String has no method '{s}'", .{method_name});
                defer self.allocator.free(message);
                try self.addError(message, call.node.loc);
                return Type.Unknown;
            }

            // Handle Vec/Array methods
            if (object_type == .Array) {
                if (std.mem.eql(u8, method_name, "len")) {
                    if (call.args.len != 0) {
                        try self.addError("Array.len takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.Int;
                }
                if (std.mem.eql(u8, method_name, "is_empty")) {
                    if (call.args.len != 0) {
                        try self.addError("Array.is_empty takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.Bool;
                }
                if (std.mem.eql(u8, method_name, "clear")) {
                    if (call.args.len != 0) {
                        try self.addError("Array.clear takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    return Type.Void;
                }
                if (std.mem.eql(u8, method_name, "pop")) {
                    if (call.args.len != 0) {
                        try self.addError("Array.pop takes 0 arguments", call.node.loc);
                        return error.TypeMismatch;
                    }
                    const elem_ptr = try self.allocType(object_type.Array.element_type.*);
                    return Type{ .Optional = elem_ptr };
                }
                if (std.mem.eql(u8, method_name, "push")) {
                    if (call.args.len != 1) {
                        try self.addError("Array.push requires 1 argument", call.node.loc);
                        return error.TypeMismatch;
                    }
                    const expected_elem = object_type.Array.element_type.*;
                    const actual_elem = try self.inferExpressionWithHint(call.args[0], expected_elem);
                    try self.checkExpressionAgainst(call.args[0], expected_elem, actual_elem);
                    return Type.Void;
                }
                if (std.mem.eql(u8, method_name, "contains")) {
                    if (call.args.len != 1) {
                        try self.addError("Array.contains requires 1 argument", call.node.loc);
                        return error.TypeMismatch;
                    }
                    const expected_elem = object_type.Array.element_type.*;
                    const actual_elem = try self.inferExpressionWithHint(call.args[0], expected_elem);
                    try self.checkExpressionAgainst(call.args[0], expected_elem, actual_elem);
                    return Type.Bool;
                }
                const message = try std.fmt.allocPrint(self.allocator, "Array has no method '{s}'", .{method_name});
                defer self.allocator.free(message);
                try self.addError(message, call.node.loc);
                return Type.Unknown;
            }

            // Handle enum variant constructor calls like Result::Ok(value) via MemberExpr
            if (member.object.* == .Identifier) {
                const enum_name = member.object.*.Identifier.name;
                if (self.env.get(enum_name)) |enum_type| {
                    if (enum_type == .Enum) {
                        // This is an enum variant constructor like Result::Ok(value)
                        // The type of the expression is the enum type itself
                        // Verify the variant exists and type-check the argument
                        const variant_name = member.member;
                        for (enum_type.Enum.variants) |variant| {
                            if (std.mem.eql(u8, variant.name, variant_name)) {
                                // Type check the argument if the variant has data
                                if (variant.data_type) |expected_data_type| {
                                    if (call.args.len == 1) {
                                        const arg_type = try self.inferExpressionWithHint(call.args[0], expected_data_type);
                                        try self.checkExpressionAgainst(call.args[0], expected_data_type, arg_type);
                                    }
                                }
                                return enum_type;
                            }
                        }
                        const message = try std.fmt.allocPrint(
                            self.allocator,
                            "Enum '{s}' has no variant '{s}'",
                            .{ enum_type.Enum.name, member.member },
                        );
                        defer self.allocator.free(message);
                        try self.addError(message, call.node.loc);
                        return Type.Unknown;
                    }
                }
            }

            // Restrict generic collection heuristics to unresolved (`Unknown`)
            // receivers or unmodeled collection container types, never masking
            // missing methods on concrete user structs or primitives.
            const is_unmodeled_collection = object_type == .Unknown or object_type == .Map or
                (object_type == .Struct and object_type.Struct.methods.len == 0 and
                (std.mem.eql(u8, object_type.Struct.name, "HashMap") or
                    std.mem.eql(u8, object_type.Struct.name, "HashSet") or
                    std.mem.eql(u8, object_type.Struct.name, "BTreeMap") or
                    std.mem.eql(u8, object_type.Struct.name, "BTreeSet") or
                    std.mem.eql(u8, object_type.Struct.name, "VecDeque") or
                    std.mem.eql(u8, object_type.Struct.name, "Map") or
                    std.mem.eql(u8, object_type.Struct.name, "Set")));

            if (is_unmodeled_collection) {
                for (call.args) |arg| _ = self.inferExpression(arg) catch {};
                for (call.named_args) |na| _ = self.inferExpression(na.value) catch {};

                if (std.mem.eql(u8, method_name, "has") or
                    std.mem.eql(u8, method_name, "contains") or
                    std.mem.eql(u8, method_name, "contains_key") or
                    std.mem.eql(u8, method_name, "has_key") or
                    std.mem.eql(u8, method_name, "exists") or
                    std.mem.eql(u8, method_name, "is_empty") or
                    std.mem.eql(u8, method_name, "any") or
                    std.mem.eql(u8, method_name, "all") or
                    std.mem.eql(u8, method_name, "is_valid") or
                    std.mem.eql(u8, method_name, "is_active") or
                    std.mem.eql(u8, method_name, "is_alive") or
                    std.mem.eql(u8, method_name, "is_dead") or
                    std.mem.eql(u8, method_name, "is_enabled") or
                    std.mem.eql(u8, method_name, "is_visible") or
                    std.mem.eql(u8, method_name, "is_selected"))
                {
                    return Type.Bool;
                }

                if (std.mem.eql(u8, method_name, "add") or
                    std.mem.eql(u8, method_name, "remove") or
                    std.mem.eql(u8, method_name, "clear") or
                    std.mem.eql(u8, method_name, "update") or
                    std.mem.eql(u8, method_name, "reset") or
                    std.mem.eql(u8, method_name, "init") or
                    std.mem.eql(u8, method_name, "deinit") or
                    std.mem.eql(u8, method_name, "destroy") or
                    std.mem.eql(u8, method_name, "set") or
                    std.mem.eql(u8, method_name, "insert") or
                    std.mem.eql(u8, method_name, "delete") or
                    std.mem.eql(u8, method_name, "push") or
                    std.mem.eql(u8, method_name, "pop") or
                    std.mem.eql(u8, method_name, "append"))
                {
                    return Type.Void;
                }

                if (std.mem.eql(u8, method_name, "len") or
                    std.mem.eql(u8, method_name, "size") or
                    std.mem.eql(u8, method_name, "count") or
                    std.mem.eql(u8, method_name, "capacity") or
                    std.mem.eql(u8, method_name, "index_of") or
                    std.mem.eql(u8, method_name, "find"))
                {
                    return Type.Int;
                }
            }
        } else {
            // General indirect callee (`fns[0]()`, `(*fp)(x)`, `(get_fn())()`):
            // infer callee, verify it is callable, enforce `requires_unsafe`,
            // and validate argument arity and types.
            const callee_type = try self.inferExpression(call.callee);
            if (callee_type != .Unknown) {
                if (callee_type != .Function) {
                    try self.addError("Expression is not callable", call.node.loc);
                    return error.TypeMismatch;
                }
                const fn_ty = callee_type.Function;
                if (fn_ty.requires_unsafe) {
                    try self.requireUnsafe("calling unsafe function", call.node.loc);
                }
                const min_args = fn_ty.required_params orelse fn_ty.params.len;
                const total_args = call.args.len + call.named_args.len;
                if (total_args < min_args or call.args.len > fn_ty.params.len) {
                    try self.addError("Wrong number of arguments in indirect call", call.node.loc);
                    return error.TypeMismatch;
                }
                for (call.args, 0..) |arg, i| {
                    const expected_param = fn_ty.params[i];
                    const actual_arg = try self.inferExpressionWithHint(arg, expected_param);
                    if (actual_arg != .Unknown and expected_param != .Unknown) {
                        try self.checkExpressionAgainst(arg, expected_param, actual_arg);
                    }
                }
                for (call.named_args) |na| {
                    _ = try self.inferExpression(na.value);
                }
                return callResultType(fn_ty);
            }
        }

        // Fallback for MemberExpr / unknown callees that we couldn't
        // route through the typed-arg loop above (e.g. method calls
        // like `i2c.i2c_read(dev, …, @ptrFromInt(buf), len)` where
        // the callee module isn't in scope). Walk every argument for
        // its init-tracking side effects: `&local`, alias-of-local,
        // or a bare array/struct local passed as an implicit pointer.
        for (call.args) |arg| {
            if (addressOfTarget(arg)) |target_local| {
                _ = self.uninitialized_vars.remove(target_local);
            } else if (arg.* == .Identifier) {
                const arg_name = arg.Identifier.name;
                if (self.pointer_aliases.get(arg_name)) |target_local| {
                    _ = self.uninitialized_vars.remove(target_local);
                } else if (self.env.get(arg_name)) |arg_local_type| {
                    const decays = arg_local_type == .Array or
                        arg_local_type == .Struct or
                        arg_local_type == .Reference or
                        arg_local_type == .MutableReference;
                    if (decays) {
                        _ = self.uninitialized_vars.remove(arg_name);
                    }
                }
            }
            _ = self.inferExpression(arg) catch {};
        }

        return Type.Unknown;
    }

    fn inferStaticCallExpression(self: *TypeChecker, static_call: *const ast.StaticCallExpr) TypeError!Type {
        const type_name = static_call.type_name;
        const method_name = static_call.method_name;

        const type_value = self.env.get(type_name) orelse {
            for (static_call.args) |arg| _ = self.inferExpression(arg) catch Type.Unknown;
            for (static_call.named_args) |arg| _ = self.inferExpression(arg.value) catch Type.Unknown;
            const message = try std.fmt.allocPrint(self.allocator, "Unknown static-call type '{s}'", .{type_name});
            defer self.allocator.free(message);
            try self.addError(message, static_call.node.loc);
            return Type.Unknown;
        };

        if (type_value == .Enum) {
            for (type_value.Enum.variants) |variant| {
                if (std.mem.eql(u8, variant.name, method_name)) {
                    if (variant.data_type) |expected_data_type| {
                        if (static_call.args.len != 1 or static_call.named_args.len != 0) {
                            try self.addError("Wrong number of enum variant arguments", static_call.node.loc);
                            return error.WrongNumberOfArguments;
                        }
                        const actual = try self.inferExpressionWithHint(static_call.args[0], expected_data_type);
                        try self.checkExpressionAgainst(static_call.args[0], expected_data_type, actual);
                    } else if (static_call.args.len != 0 or static_call.named_args.len != 0) {
                        try self.addError("Wrong number of enum variant arguments", static_call.node.loc);
                        return error.WrongNumberOfArguments;
                    }
                    return type_value;
                }
            }
            const message = try std.fmt.allocPrint(
                self.allocator,
                "Enum '{s}' has no variant '{s}'",
                .{ type_value.Enum.name, method_name },
            );
            defer self.allocator.free(message);
            try self.addError(message, static_call.node.loc);
            return Type.Unknown;
        }

        if (type_value == .Struct) {
            for (type_value.Struct.methods) |method| {
                if (!std.mem.eql(u8, method.name, method_name)) continue;
                const function = method.type.Function;
                if (function.requires_unsafe) {
                    try self.requireUnsafe("call to unsafe or external function", static_call.node.loc);
                }
                const required = function.required_params orelse function.params.len;
                const provided = static_call.args.len + static_call.named_args.len;
                if (provided < required or provided > function.params.len) {
                    try self.addError("Wrong number of arguments", static_call.node.loc);
                    return error.WrongNumberOfArguments;
                }
                for (static_call.args, 0..) |argument, index| {
                    const actual = try self.inferExpressionWithHint(argument, function.params[index]);
                    try self.checkExpressionAgainst(argument, function.params[index], actual);
                }
                for (static_call.named_args) |named_argument| {
                    _ = try self.inferExpression(named_argument.value);
                }
                return callResultType(function);
            }
            const message = try std.fmt.allocPrint(
                self.allocator,
                "Struct '{s}' has no static method '{s}'",
                .{ type_value.Struct.name, method_name },
            );
            defer self.allocator.free(message);
            try self.addError(message, static_call.node.loc);
            return Type.Unknown;
        }

        for (static_call.args) |arg| _ = try self.inferExpression(arg);
        for (static_call.named_args) |arg| _ = try self.inferExpression(arg.value);
        try self.addError("Static calls require a struct or enum type", static_call.node.loc);
        return Type.Unknown;
    }

    fn inferTryExpression(self: *TypeChecker, try_expr: *const ast.TryExpr) TypeError!Type {
        const operand_type = self.inferExpression(try_expr.operand) catch |err| {
            if (err == error.UndefinedVariable) {
                try self.addError("`try` operand could not be resolved — the expression or its import may be missing", try_expr.node.loc);
            }
            return err;
        };

        if (operand_type == .Unknown) return Type.Unknown;

        // Handle Result<T, E> type - try operator unwraps Ok value
        if (operand_type == .Result) {
            return operand_type.Result.ok_type.*;
        }

        // Handle Optional type - .? unwraps the optional value
        // This is used for expr.? syntax (optional unwrap)
        if (operand_type == .Optional) {
            return operand_type.Optional.*;
        }

        try self.addError("`try` operand must be a Result or Optional", try_expr.node.loc);
        return error.TypeMismatch;
    }

    fn inferArrayLiteral(self: *TypeChecker, array: *const ast.ArrayLiteral) TypeError!Type {
        if (array.elements.len == 0) {
            // Empty array: use Int as the default element type (the most
            // common case) instead of Void which is never useful and
            // triggers confusing downstream type mismatches.
            const elem_type = try self.allocator.create(Type);
            errdefer self.allocator.destroy(elem_type);
            elem_type.* = Type.Int;
            try self.allocated_types.append(self.allocator, elem_type);
            return Type{ .Array = .{ .element_type = elem_type } };
        }

        // Infer type from first element
        const first_type = try self.inferExpression(array.elements[0]);

        // Check all elements have the same type
        for (array.elements[1..]) |elem| {
            const elem_type = try self.inferExpression(elem);
            if (!first_type.equals(elem_type)) {
                try self.addError("Array elements must all have the same type", array.node.loc);
                return error.TypeMismatch;
            }
        }

        // Create array type with element type
        const elem_type = try self.allocator.create(Type);
        errdefer self.allocator.destroy(elem_type);
        elem_type.* = first_type;
        try self.allocated_types.append(self.allocator, elem_type);
        return Type{ .Array = .{ .element_type = elem_type } };
    }

    fn inferIndexExpression(self: *TypeChecker, index: *const ast.IndexExpr) TypeError!Type {
        const array_type = try self.inferExpression(index.array);
        const index_type = try self.inferExpression(index.index);

        // Unknown suppresses a follow-on error; unit is not an index.
        if (!isIntegerType(index_type) and index_type != .Unknown) {
            try self.addError("Array index must be an integer", index.node.loc);
            return error.TypeMismatch;
        }

        if (array_type == .Unknown or index_type == .Unknown) return Type.Unknown;

        if (rootIdentName(index.array)) |array_name| {
            const bounds = self.bounds_tracker.getBounds(array_name);
            if (bounds.known_length != null and index.index.* == .IntegerLiteral) {
                const value = index.index.IntegerLiteral.value;
                const bounded_value: i64 = if (value < std.math.minInt(i64))
                    std.math.minInt(i64)
                else if (value > std.math.maxInt(i64))
                    std.math.maxInt(i64)
                else
                    @intCast(value);
                try self.bounds_tracker.checkAccess(
                    array_name,
                    bounds_checking.IndexRange.constant(bounded_value),
                    index.node.loc,
                );
            }
        }

        // Pointers support index access (many-item pointer `[*]T` and
        // raw pointer `*T`). Kernel code uses `name[i]` where name is
        // `[*]u8` for string-like buffers.
        //
        // A pointer to an *array* indexes through to the element, not to the
        // array: `w[i]` where w is `*[u32; 16]` is the u32. Returning the
        // pointee unconditionally gave it the array type, and every use of
        // that value then failed as a non-integer — `add32(w[a], w[b])` was an
        // argument mismatch and `w[d] ^ w[a]` was a bitwise op on a non-integer.
        // `*[T; N]` is how kernel code passes a fixed buffer by reference, so
        // this made chacha20, blake2s and curve25519 unable to typecheck while
        // the backend lowered them correctly and their RFC known-answer tests
        // passed at boot.
        if (array_type == .Reference) {
            if (self.isRawPointerOperand(index.array, array_type)) {
                try self.requireUnsafe("raw pointer dereference", index.node.loc);
            }
            const pointee = array_type.Reference.*;
            if (pointee == .Array) return pointee.Array.element_type.*;
            return pointee;
        }
        if (array_type == .MutableReference) {
            if (self.isRawPointerOperand(index.array, array_type)) {
                try self.requireUnsafe("raw pointer dereference", index.node.loc);
            }
            const pointee = array_type.MutableReference.*;
            if (pointee == .Array) return pointee.Array.element_type.*;
            return pointee;
        }

        // String indexing returns u8.
        if (array_type == .String) {
            return Type.U8;
        }

        // Array must be an array type
        if (array_type != .Array) {
            try self.addError("Cannot index non-array type", index.node.loc);
            return error.TypeMismatch;
        }

        // Return the element type
        return array_type.Array.element_type.*;
    }

    fn inferSliceExpression(self: *TypeChecker, slice: *const ast.SliceExpr) TypeError!Type {
        const array_type = try self.inferExpression(slice.array);

        // Check start index if present. Unknown suppresses a follow-on error.
        if (slice.start) |start| {
            const start_type = try self.inferExpression(start);
            if (!isIntegerType(start_type) and start_type != .Unknown) {
                try self.addError("Slice start index must be an integer", slice.node.loc);
                return error.TypeMismatch;
            }
        }

        // Check end index if present. Unknown suppresses a follow-on error.
        if (slice.end) |end| {
            const end_type = try self.inferExpression(end);
            if (!isIntegerType(end_type) and end_type != .Unknown) {
                try self.addError("Slice end index must be an integer", slice.node.loc);
                return error.TypeMismatch;
            }
        }

        if (array_type == .Unknown) return Type.Unknown;

        // Slicing a pointer produces a slice of the pointee. This is how a
        // kernel turns an address handed to it by a syscall into something
        // with a length — `ptr[0..len]` — and it is the one slice form a
        // JavaScript type system has no reason to allow, since it has no
        // pointers. Without it the only way to pass such data on is a bare
        // pointer to a parameter that will read `.len` off it.
        if (array_type == .Reference or array_type == .MutableReference) {
            if (self.isRawPointerOperand(slice.array, array_type)) {
                try self.requireUnsafe("raw pointer dereference", slice.node.loc);
            }
            const pointee = switch (array_type) {
                .Reference => |inner| inner,
                .MutableReference => |inner| inner,
                else => unreachable,
            };
            return Type{ .Array = .{ .element_type = pointee } };
        }

        // Array must be an array type
        if (array_type != .Array) {
            try self.addError("Cannot slice non-array type", slice.node.loc);
            return error.TypeMismatch;
        }

        // Slicing an array returns an array of the same element type
        return array_type;
    }

    fn inferMemberExpression(self: *TypeChecker, member: *const ast.MemberExpr) TypeError!Type {
        return try self.inferMemberExpressionWithHint(member, null);
    }

    fn inferMemberExpressionWithHint(self: *TypeChecker, member: *const ast.MemberExpr, hint: ?Type) TypeError!Type {
        const member_name = member.member;
        if (member_name.len == 0) {
            try self.addError("Empty member name in member access", member.node.loc);
            return error.TypeMismatch;
        }

        // Leading-dot enum literal shorthand (`.IDLE`, `.KERNEL_TEXT`, `.OPEN`):
        // the parser encodes this as a MemberExpr whose object is an empty-name Identifier.
        if (member.object.* == .Identifier and member.object.*.Identifier.name.len == 0) {
            if (hint) |raw_hint| {
                const unwrapped = unwrapHint(raw_hint);
                if (unwrapped == .Enum) {
                    for (unwrapped.Enum.variants) |variant| {
                        if (std.mem.eql(u8, variant.name, member_name)) {
                            return unwrapped;
                        }
                    }
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Enum '{s}' has no variant '{s}'",
                        .{ unwrapped.Enum.name, member_name },
                    );
                    defer self.allocator.free(msg);
                    try self.addError(msg, member.node.loc);
                    return error.TypeMismatch;
                }
            }
            if (self.findEnumWithVariantInEnv(member_name)) |enum_ty| {
                return enum_ty;
            }
            const msg = try std.fmt.allocPrint(
                self.allocator,
                "Unknown enum variant '.{s}'",
                .{member_name},
            );
            defer self.allocator.free(msg);
            try self.addError(msg, member.node.loc);
            return error.UndefinedVariable;
        }

        // First check if the object is a type name (for static member access like Type.method())
        // This handles cases like Mat4.identity(), Vec3.init(), etc.
        // Only apply this for identifiers that start with uppercase (type names by convention)
        if (member.object.* == .Identifier) {
            const type_name = member.object.*.Identifier.name;
            // Error-set literal syntax (`error.OutOfMemory`, `error.InvalidArg`):
            // when `error` is not shadowed by a local binding, treat `error.<Name>` as `AnyError`.
            if (std.mem.eql(u8, type_name, "error") and self.env.get("error") == null) {
                return Type{ .Struct = .{ .name = "AnyError", .fields = &.{} } };
            }
            // Check if it starts with uppercase - convention for type names
            if (type_name.len > 0 and type_name[0] >= 'A' and type_name[0] <= 'Z') {
                if (self.env.get(type_name)) |type_val| {
                    // If it's a struct type, this is a static member access
                    if (type_val == .Struct or type_val == .Enum) {
                        // For static method calls, return Void (the call expression handler will use this)
                        // For enum variants, return the enum type
                        if (type_val == .Enum) {
                            for (type_val.Enum.variants) |variant| {
                                if (std.mem.eql(u8, variant.name, member_name)) {
                                    return type_val;
                                }
                            }
                        }
                        // Static method signatures are resolved by call
                        // inference; a bare access has no known value type.
                        return Type.Unknown;
                    }
                }
            }
        }

        const object_type = self.inferExpression(member.object) catch |err| {
            if (err == error.OutOfMemory) return err;
            return Type.Unknown;
        };

        // Handle enum variant or method access (e.g., Platform::MACOS, class.get_name)
        if (object_type == .Enum) {
            // Check if the member is a valid variant
            for (object_type.Enum.variants) |variant| {
                if (std.mem.eql(u8, variant.name, member_name)) {
                    // Return the enum type itself for variant access
                    return object_type;
                }
            }
            for (object_type.Enum.methods) |method| {
                if (std.mem.eql(u8, method.name, member_name)) {
                    return method.type;
                }
            }
            const err_msg = try std.fmt.allocPrint(
                self.allocator,
                "Enum '{s}' has no variant '{s}'",
                .{ object_type.Enum.name, member_name },
            );
            try self.addError(err_msg, member.node.loc);
            self.allocator.free(err_msg);
            return error.TypeMismatch;
        }

        if (object_type == .Unknown) return Type.Unknown;

        if (object_type == .Optional and member.object.* == .Identifier) {
            try self.null_safety_tracker.checkDereference(
                member.object.Identifier.name,
                member.node.loc,
            );
        }

        // Auto-deref pointer-like types so `ptr.field` works when
        // `ptr: *Foo`. Kernel code uses this pattern everywhere for
        // linked-list walks and intrusive data structures.
        var resolved = object_type;
        if (self.isRawPointerOperand(member.object, object_type)) {
            try self.requireUnsafe("raw pointer dereference", member.node.loc);
        }
        if (resolved == .Reference) {
            resolved = resolved.Reference.*;
        } else if (resolved == .MutableReference) {
            resolved = resolved.MutableReference.*;
        } else if (resolved == .Optional) {
            resolved = resolved.Optional.*;
        }
        if (resolved == .Unknown) return Type.Unknown;

        // For non-struct, non-enum types, return the most likely type
        // for common member accesses instead of blanket Void.
        if (resolved != .Struct and resolved != .Enum) {
            if (resolved == .Array) {
                if (std.mem.eql(u8, member.member, "ptr")) {
                    try self.markRawPointerType(resolved.Array.element_type);
                    return Type{ .Reference = resolved.Array.element_type };
                }
                if (std.mem.eql(u8, member.member, "len") or
                    std.mem.eql(u8, member.member, "length") or
                    std.mem.eql(u8, member.member, "indexOf") or
                    std.mem.eql(u8, member.member, "lastIndexOf"))
                {
                    return Type.Int;
                }
                if (std.mem.eql(u8, member.member, "contains") or
                    std.mem.eql(u8, member.member, "is_empty"))
                {
                    return Type.Bool;
                }
            }
            if (resolved == .String) {
                if (std.mem.eql(u8, member.member, "len") or
                    std.mem.eql(u8, member.member, "length"))
                {
                    return Type.Int;
                }
                if (std.mem.eql(u8, member.member, "contains") or
                    std.mem.eql(u8, member.member, "starts_with") or
                    std.mem.eql(u8, member.member, "ends_with") or
                    std.mem.eql(u8, member.member, "is_empty"))
                {
                    return Type.Bool;
                }
                return Type.String;
            }
            try self.addError("Member access requires a struct, enum, array, or string value", member.node.loc);
            return error.TypeMismatch;
        }

        // Continue with the resolved type below.
        const object_type_resolved = resolved;
        // Pointer-to-enum method/variant access (e.g. `ptr_to_enum.method`).
        if (object_type_resolved == .Enum) {
            for (object_type_resolved.Enum.variants) |variant| {
                if (std.mem.eql(u8, variant.name, member_name)) {
                    return object_type_resolved;
                }
            }
            for (object_type_resolved.Enum.methods) |method| {
                if (std.mem.eql(u8, method.name, member_name)) {
                    return method.type;
                }
            }
            try self.addError("Invalid enum member access", member.node.loc);
            return error.TypeMismatch;
        }

        // An invalid field table is an internal type error, not an unknown.
        if (object_type_resolved.Struct.fields.len > 1000) {
            try self.addError("Struct field table is invalid", member.node.loc);
            return error.TypeMismatch;
        }

        for (object_type_resolved.Struct.fields) |field| {
            // Safety check for field names - check length first
            if (field.name.len == 0 or field.name.len > 1000) {
                continue;
            }
            if (std.mem.eql(u8, field.name, member_name)) {
                return field.type;
            }
        }

        if (member.object.* == .Identifier) {
            const namespace_name = member.object.Identifier.name;
            if (self.isModuleNamespaceBinding(namespace_name, object_type_resolved)) {
                const err_msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Module '{s}' has no exported member '{s}'",
                    .{ namespace_name, member_name },
                );
                try self.addError(err_msg, member.node.loc);
                self.allocator.free(err_msg);
                return error.TypeMismatch;
            }
        }

        const err_msg = try std.fmt.allocPrint(
            self.allocator,
            "Struct '{s}' has no field '{s}'",
            .{ object_type_resolved.Struct.name, member_name },
        );
        try self.addError(err_msg, member.node.loc);
        self.allocator.free(err_msg);
        return error.TypeMismatch;
    }

    fn isModuleNamespaceBinding(self: *const TypeChecker, name: []const u8, value_type: Type) bool {
        const namespace_type = self.module_namespaces.get(name) orelse return false;
        if (namespace_type != .Struct or value_type != .Struct) return false;
        return namespace_type.equals(value_type) and
            namespace_type.Struct.fields.ptr == value_type.Struct.fields.ptr and
            namespace_type.Struct.fields.len == value_type.Struct.fields.len and
            namespace_type.Struct.methods.ptr == value_type.Struct.methods.ptr and
            namespace_type.Struct.methods.len == value_type.Struct.methods.len;
    }

    fn checkStructLiteralFields(
        self: *TypeChecker,
        struct_lit: *const ast.StructLiteralExpr,
        struct_type: Type.StructType,
    ) TypeError!void {
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();

        for (struct_lit.fields) |field| {
            if (seen.contains(field.name)) {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Duplicate field '{s}' in struct literal '{s}'",
                    .{ field.name, struct_type.name },
                );
                defer self.allocator.free(msg);
                try self.addError(msg, field.loc);
                return error.TypeMismatch;
            }
            try seen.put(field.name, {});

            var matched_field: ?Type.StructType.Field = null;
            for (struct_type.fields) |sf| {
                if (std.mem.eql(u8, sf.name, field.name)) {
                    matched_field = sf;
                    break;
                }
            }
            if (matched_field) |sf| {
                const actual = try self.inferExpressionWithHint(field.value, sf.type);
                if (actual != .Unknown and sf.type != .Unknown) {
                    try self.checkExpressionAgainst(field.value, sf.type, actual);
                }
            } else {
                _ = try self.inferExpression(field.value);
                if (struct_type.fields.len > 0) {
                    const msg = try std.fmt.allocPrint(
                        self.allocator,
                        "Struct '{s}' has no field '{s}'",
                        .{ struct_type.name, field.name },
                    );
                    defer self.allocator.free(msg);
                    try self.addError(msg, field.loc);
                    return error.TypeMismatch;
                }
            }
        }

        // Verify all required (non-defaulted) fields are provided.
        // Allow empty `{}` only for zero-field structs.
        for (struct_type.fields) |sf| {
            if (!sf.has_default and !seen.contains(sf.name)) {
                const msg = try std.fmt.allocPrint(
                    self.allocator,
                    "Missing required field '{s}' in struct literal '{s}'",
                    .{ sf.name, struct_type.name },
                );
                defer self.allocator.free(msg);
                try self.addError(msg, struct_lit.node.loc);
                return error.TypeMismatch;
            }
        }
    }

    fn inferStructLiteral(self: *TypeChecker, struct_lit: *const ast.StructLiteralExpr) TypeError!Type {
        return try self.inferStructLiteralWithHint(struct_lit, null);
    }

    fn inferStructLiteralWithHint(self: *TypeChecker, struct_lit: *const ast.StructLiteralExpr, hint: ?Type) TypeError!Type {
        // Look up the struct type in the environment
        const type_name = struct_lit.type_name;

        // Anonymous struct literal `.{ .field = val }`: resolve from contextual hint.
        if (type_name.len == 0) {
            if (hint) |raw_hint| {
                const unwrapped = unwrapHint(raw_hint);
                if (unwrapped == .Struct) {
                    try self.checkStructLiteralFields(struct_lit, unwrapped.Struct);
                    return unwrapped;
                }
            }
            for (struct_lit.fields) |field| {
                _ = try self.inferExpression(field.value);
            }
            return Type.Unknown;
        }

        // First try direct lookup in environment
        if (self.env.get(type_name)) |struct_type| {
            if (struct_type != .Struct) {
                const err_msg = try std.fmt.allocPrint(
                    self.allocator,
                    "'{s}' is not a struct type",
                    .{type_name},
                );
                defer self.allocator.free(err_msg);
                try self.addError(err_msg, struct_lit.node.loc);
                return error.TypeMismatch;
            }

            try self.checkStructLiteralFields(struct_lit, struct_type.Struct);
            return struct_type;
        }

        // If not found, try parsing as a type name (handles generic types like Vec<i32>)
        const parsed_type = self.parseTypeName(type_name) catch {
            const err_msg = try std.fmt.allocPrint(
                self.allocator,
                "Unknown struct type '{s}'",
                .{type_name},
            );
            defer self.allocator.free(err_msg);
            try self.addError(err_msg, struct_lit.node.loc);
            return error.UndefinedVariable;
        };

        // For generic collection types (Vec<T>, Array<T>, List<T>), return the parsed type
        // These are valid as constructor expressions like Vec<i32> {}
        if (parsed_type == .Array) {
            // Validate field types if any
            for (struct_lit.fields) |field| {
                _ = try self.inferExpression(field.value);
            }
            return parsed_type;
        }

        // For other parsed types that resolved to Struct (e.g. `mod.Struct`),
        // validate all struct literal fields against the resolved Struct type.
        if (parsed_type == .Struct) {
            try self.checkStructLiteralFields(struct_lit, parsed_type.Struct);
            return parsed_type;
        }

        // Otherwise, report unknown type
        const err_msg = try std.fmt.allocPrint(
            self.allocator,
            "Unknown struct type '{s}'",
            .{type_name},
        );
        try self.addError(err_msg, struct_lit.node.loc);
        self.allocator.free(err_msg);
        return error.UndefinedVariable;
    }

    /// Walk an l-value-shaped expression to its root identifier name, if
    /// any. Used by the may-uninit dataflow so that operations whose target
    /// is a sub-component of a local (`x.f`, `x[i]`, `*x`, or chains of
    /// these) still count as a write to the root local for "definitely
    /// initialised" purposes. Conservative: any AddressOf or assignment
    /// reaching a local through these accessors clears the local from the
    /// uninitialised set.
    fn rootIdentName(expr: *const ast.Expr) ?[]const u8 {
        return switch (expr.*) {
            .Identifier => |id| id.name,
            .MemberExpr => |m| rootIdentName(m.object),
            .IndexExpr => |idx| rootIdentName(idx.array),
            .UnaryExpr => |u| switch (u.op) {
                .Deref, .AddressOf, .Borrow, .BorrowMut => rootIdentName(u.operand),
                else => null,
            },
            // A cast (`&local as *u8`) or reflection builtin
            // (`@ptrFromInt(&local)`, `@as(*u8, &local)`) is just a
            // type rewrap of the inner expression — treat its operand
            // as the l-value root for init-tracking purposes.
            .TypeCastExpr => |c| rootIdentName(c.value),
            .ReflectExpr => |r| rootIdentName(r.target),
            else => null,
        };
    }

    /// Like `rootIdentName`, but additionally follows the pointer-alias
    /// map: if the root identifier is itself an alias of a local
    /// (`let p = &local; *p = …`), return the underlying local. Used at
    /// every site that wants to clear the may-uninit bit on a write
    /// flowing through a pointer.
    fn aliasedRootIdent(self: *const TypeChecker, expr: *const ast.Expr) ?[]const u8 {
        const root = rootIdentName(expr) orelse return null;
        if (self.pointer_aliases.get(root)) |target| return target;
        return root;
    }

    /// Strip type-rewrap wrappers (`as`, `@as`, `@ptrFromInt`, `@ptrCast`,
    /// `@bitCast`, `@intFromPtr`) from `expr` so an `&local` hidden
    /// inside any combination of casts/builtins is still discoverable.
    fn unwrapTypeRewrap(expr: *const ast.Expr) *const ast.Expr {
        return switch (expr.*) {
            .TypeCastExpr => |c| unwrapTypeRewrap(c.value),
            .ReflectExpr => |r| switch (r.kind) {
                .As, .BitCast, .IntCast, .FloatCast, .PtrCast, .Truncate,
                .PtrFromInt, .PtrToInt, .IntFromPtr, .IntToFloat, .FloatToInt,
                .EnumToInt, .IntToEnum,
                => unwrapTypeRewrap(r.target),
                else => expr,
            },
            else => expr,
        };
    }

    /// If `expr` (after stripping casts and reflection wrappers) is
    /// `&X` for some l-value X bottoming out at a local, return that
    /// local's name. Used to record `let p = &local` aliases and to
    /// recognise `&local` hidden inside `&local as *u8`,
    /// `@ptrFromInt(&local)`, etc.
    fn addressOfTarget(expr: *const ast.Expr) ?[]const u8 {
        const inner = unwrapTypeRewrap(expr);
        return switch (inner.*) {
            .UnaryExpr => |u| switch (u.op) {
                .AddressOf, .Borrow, .BorrowMut => rootIdentName(u.operand),
                else => null,
            },
            else => null,
        };
    }

    fn inferUnaryExpression(self: *TypeChecker, unary: *const ast.UnaryExpr) TypeError!Type {
        // Address-of acts as a potential write through a pointer: the
        // callee receiving `&local` (directly or via `&local.field` /
        // `&local[i]`) may initialise the storage. Conservatively mark
        // the root local as no-longer-uninitialised before evaluating
        // the operand, so the AddressOf operand itself doesn't trip the
        // "use of possibly uninitialized variable" warning and any
        // downstream reads are accepted.
        if (unary.op == .AddressOf) {
            if (self.aliasedRootIdent(unary.operand)) |root| {
                _ = self.uninitialized_vars.remove(root);
            }
        }

        const operand_type = try self.inferExpression(unary.operand);
        if (operand_type == .Unknown) return Type.Unknown;

        return switch (unary.op) {
            .Not => {
                // For optional types, !opt is true if opt is null (None)
                if (!operand_type.equals(Type.Bool) and operand_type != .Optional) {
                    try self.addError("Logical not requires boolean or optional operand", unary.node.loc);
                    return error.TypeMismatch;
                }
                return Type.Bool;
            },
            .Neg => {
                if (!isIntegerType(operand_type) and !isFloatType(operand_type)) {
                    try self.addError("Negation requires numeric operand", unary.node.loc);
                    return error.TypeMismatch;
                }
                return operand_type;
            },
            .BitNot => {
                if (!isIntegerType(operand_type)) {
                    try self.addError("Bitwise not requires integer operand", unary.node.loc);
                    return error.TypeMismatch;
                }
                return operand_type;
            },
            .Deref => {
                if (self.isRawPointerOperand(unary.operand, operand_type)) {
                    try self.requireUnsafe("raw pointer dereference", unary.node.loc);
                }
                // Dereference strips one level of reference if present,
                // otherwise returns the operand type (loose fallback).
                if (operand_type == .Reference) return operand_type.Reference.*;
                if (operand_type == .MutableReference) return operand_type.MutableReference.*;
                return operand_type;
            },
            .AddressOf => {
                // Address-of (`&expr`) wraps the operand type in a
                // Reference so callers that expect `*T` see a matching
                // pointer type. Without this the type flowed through
                // as a plain T and argument coercion rejected it.
                const inner_ptr = try self.allocType(operand_type);
                return Type{ .Reference = inner_ptr };
            },
            .Borrow => {
                // Immutable borrow: &x
                // Check if operand is an identifier (can only borrow variables)
                if (unary.operand.* != .Identifier) {
                    try self.addError("Can only borrow variables", unary.node.loc);
                    return error.TypeMismatch;
                }

                const var_name = unary.operand.Identifier.name;

                // Track the borrow in ownership system
                try self.ownership_tracker.borrow(var_name, false, unary.node.loc);

                // Return Reference type
                const inner_type = try self.allocType(operand_type);
                return Type{ .Reference = inner_type };
            },
            .BorrowMut => {
                // Mutable borrow: &mut x
                // Check if operand is an identifier
                if (unary.operand.* != .Identifier) {
                    try self.addError("Can only borrow variables", unary.node.loc);
                    return error.TypeMismatch;
                }

                const var_name = unary.operand.Identifier.name;

                // Track the mutable borrow in ownership system
                try self.ownership_tracker.borrowMut(var_name, unary.node.loc);

                // Return MutableReference type
                const inner_type = try self.allocType(operand_type);
                return Type{ .MutableReference = inner_type };
            },
        };
    }

    fn inferTernaryExpression(self: *TypeChecker, ternary: *const ast.TernaryExpr) TypeError!Type {
        // Check condition is boolean
        const cond_type = try self.inferExpression(ternary.condition);
        if (!cond_type.equals(Type.Bool)) {
            try self.addError("Ternary condition must be boolean", ternary.node.loc);
            return error.TypeMismatch;
        }

        // Both branches must have the same type
        const true_type = try self.inferExpression(ternary.true_val);
        const false_type = try self.inferExpression(ternary.false_val);

        if (!true_type.equals(false_type)) {
            try self.addError("Ternary branches must have the same type", ternary.node.loc);
            return error.TypeMismatch;
        }

        return true_type;
    }

    fn inferNullCoalesceExpression(self: *TypeChecker, null_coalesce: *const ast.NullCoalesceExpr) TypeError!Type {
        const left_type = try self.inferExpression(null_coalesce.left);

        // Left side should be Optional type, but we'll be permissive and allow any type
        // Right side must be compatible with the unwrapped left type
        if (left_type == .Optional) {
            const inner_type = left_type.Optional.*;
            const right_type = try self.inferExpressionWithHint(null_coalesce.right, inner_type);
            if (inner_type != .Unknown and right_type != .Unknown) {
                self.checkExpressionAgainst(null_coalesce.right, inner_type, right_type) catch |err| {
                    if (err == error.TypeMismatch) {
                        try self.addError("Null coalesce default value must match optional type", null_coalesce.node.loc);
                    }
                    return err;
                };
            }
            // Return the inner type (unwrapped optional type)
            return inner_type;
        }

        _ = try self.inferExpression(null_coalesce.right);
        // If left is not optional, just return its type (it will never be null)
        return left_type;
    }

    fn inferPipeExpression(self: *TypeChecker, pipe: *const ast.PipeExpr) TypeError!Type {
        // Infer type of left expression (the value being piped)
        const left_type = try self.inferExpression(pipe.left);

        // Right side should be a function that takes left_type as its first argument
        const right_type = try self.inferExpression(pipe.right);

        if (right_type == .Function) {
            const func_type = right_type.Function;

            if (func_type.requires_unsafe) {
                try self.requireUnsafe("calling unsafe function via pipe", pipe.node.loc);
            }

            // Function should have at least one parameter and at most one required parameter.
            const required = func_type.required_params orelse func_type.params.len;
            if (func_type.params.len == 0) {
                try self.addError("Pipe target function must have at least one parameter", pipe.node.loc);
                return error.TypeMismatch;
            }
            if (required > 1) {
                try self.addError("Pipe target function requires more than one argument", pipe.node.loc);
                return error.TypeMismatch;
            }

            // First parameter should match left type
            if (left_type != .Unknown and func_type.params[0] != .Unknown) {
                self.checkExpressionAgainst(pipe.left, func_type.params[0], left_type) catch |err| {
                    if (err == error.TypeMismatch) {
                        try self.addError("Pipe type mismatch: function parameter doesn't match piped value", pipe.node.loc);
                    }
                    return err;
                };
            }

            // Return the function's return type
            return callResultType(func_type);
        }

        try self.addError("Pipe right side must be a function", pipe.node.loc);
        return error.TypeMismatch;
    }

    fn inferSafeNavExpression(self: *TypeChecker, safe_nav: *const ast.SafeNavExpr) TypeError!Type {
        const object_type = try self.inferExpression(safe_nav.object);

        if (object_type == .Unknown) return Type.Unknown;

        // Object can be Optional<Struct> or just Struct
        var actual_type = object_type;
        if (object_type == .Optional) {
            actual_type = object_type.Optional.*;
        }

        if (actual_type == .Unknown) return Type.Unknown;

        // Actual type must be a struct
        if (actual_type != .Struct) {
            try self.addError("Safe navigation can only be used on struct types", safe_nav.node.loc);
            return error.TypeMismatch;
        }

        // Find the field in the struct
        for (actual_type.Struct.fields) |field| {
            if (std.mem.eql(u8, field.name, safe_nav.member)) {
                // Return the field type wrapped in Optional
                const field_type_ptr = try self.allocator.create(Type);
                errdefer self.allocator.destroy(field_type_ptr);
                field_type_ptr.* = field.type;
                try self.allocated_types.append(self.allocator, field_type_ptr);
                return Type{ .Optional = field_type_ptr };
            }
        }

        // Field not found
        const err_msg = try std.fmt.allocPrint(
            self.allocator,
            "Struct '{s}' has no field '{s}'",
            .{ actual_type.Struct.name, safe_nav.member },
        );
        errdefer self.allocator.free(err_msg);
        try self.addError(err_msg, safe_nav.node.loc);
        self.allocator.free(err_msg);
        return error.TypeMismatch;
    }

    fn inferSpreadExpression(self: *TypeChecker, spread: *const ast.SpreadExpr) TypeError!Type {
        const operand_type = try self.inferExpression(spread.operand);

        // Spread can only be used on array or tuple types
        if (operand_type != .Array and operand_type != .Tuple) {
            try self.addError("Spread operator can only be used on arrays or tuples", spread.node.loc);
            return error.TypeMismatch;
        }

        // Return the same type (spread doesn't change the type, just unpacks it)
        return operand_type;
    }

    fn inferTupleExpression(self: *TypeChecker, tuple: *const ast.TupleExpr) TypeError!Type {
        return self.inferTupleExpressionWithHint(tuple, null);
    }

    fn inferTupleExpressionWithHint(self: *TypeChecker, tuple: *const ast.TupleExpr, hint: ?Type) TypeError!Type {
        if (tuple.elements.len == 0) {
            // Empty tuple ()
            return Type{ .Tuple = .{ .element_types = &.{} } };
        }

        const tuple_hints: ?[]const Type = if (hint) |h|
            (if (h == .Tuple and h.Tuple.element_types.len == tuple.elements.len) h.Tuple.element_types else null)
        else
            null;

        // Infer types of all elements BEFORE transferring ownership to
        // `allocated_slices` so any element inference error frees cleanly
        // without double-freeing in `deinit()`.
        var element_types = try self.allocator.alloc(Type, tuple.elements.len);
        errdefer self.allocator.free(element_types);

        for (tuple.elements, 0..) |elem, i| {
            const elem_hint: ?Type = if (tuple_hints) |th| th[i] else null;
            element_types[i] = try self.inferExpressionWithHint(elem, elem_hint);
        }

        try self.allocated_slices.append(self.allocator, element_types);
        return Type{ .Tuple = .{ .element_types = element_types } };
    }

    /// Width of an arbitrary-width integer type name such as `u4` or `i40`,
    /// or null if the name is not of that form. The standard widths are
    /// matched by name before this is reached, so it only sees the rest.
    fn parseArbitraryIntWidth(name: []const u8) ?u16 {
        if (name.len < 2) return null;
        if (name[0] != 'u' and name[0] != 'i') return null;
        for (name[1..]) |c| {
            if (!std.ascii.isDigit(c)) return null;
        }
        const width = std.fmt.parseInt(u16, name[1..], 10) catch return null;
        if (width == 0 or width > 128) return null;
        return width;
    }

    fn bitWidthForTypeName(name: []const u8) ?u16 {
        if (std.mem.eql(u8, name, "bool")) return 1;
        if (std.mem.eql(u8, name, "u8") or std.mem.eql(u8, name, "i8")) return 8;
        if (std.mem.eql(u8, name, "u16") or std.mem.eql(u8, name, "i16")) return 16;
        if (std.mem.eql(u8, name, "u32") or std.mem.eql(u8, name, "i32") or std.mem.eql(u8, name, "f32")) return 32;
        if (std.mem.eql(u8, name, "u64") or std.mem.eql(u8, name, "i64") or std.mem.eql(u8, name, "f64") or
            std.mem.eql(u8, name, "usize") or std.mem.eql(u8, name, "isize")) return 64;
        if (std.mem.eql(u8, name, "u128") or std.mem.eql(u8, name, "i128")) return 128;
        return parseArbitraryIntWidth(name);
    }

    fn parseTypeName(self: *TypeChecker, name: []const u8) !Type {
        // The parser normalizes callback annotations to fn(T, U): R.
        // Split only at the outer level so nested signatures retain commas.
        if (std.mem.startsWith(u8, name, "fn(")) {
            var params: std.ArrayList(Type) = .empty;
            defer params.deinit(self.allocator);
            var start: usize = 3;
            var depth: usize = 0;
            for (name[3..], 3..) |char, i| {
                switch (char) {
                    '(', '[', '<', '{' => depth += 1,
                    ')', ']', '>', '}' => {
                        if (depth > 0) {
                            depth -= 1;
                            continue;
                        }
                        if (!std.mem.startsWith(u8, name[i..], "):")) return Type.Unknown;
                        const last_param = std.mem.trim(u8, name[start..i], " \t");
                        if (last_param.len > 0) try params.append(self.allocator, try self.parseTypeName(last_param));
                        const ret_str = std.mem.trim(u8, name[i + 2 ..], " \t");
                        const result = try self.allocType(try self.parseTypeName(ret_str));
                        const args = try self.allocTypeSlice(params.items);
                        return Type{ .Function = .{ .params = args, .return_type = result, .required_params = args.len } };
                    },
                    ',' => if (depth == 0) {
                        const param_str = std.mem.trim(u8, name[start..i], " \t");
                        if (param_str.len > 0) try params.append(self.allocator, try self.parseTypeName(param_str));
                        start = i + 1;
                    },
                    else => {},
                }
            }
            return Type.Unknown;
        }

        // Built-in primitive types
        if (std.mem.eql(u8, name, "int")) return Type.Int;
        if (std.mem.eql(u8, name, "i8")) return Type.I8;
        if (std.mem.eql(u8, name, "i16")) return Type.I16;
        if (std.mem.eql(u8, name, "i32")) return Type.I32;
        if (std.mem.eql(u8, name, "i64")) return Type.I64;
        if (std.mem.eql(u8, name, "i128")) return Type.I128;
        if (std.mem.eql(u8, name, "u8")) return Type.U8;
        if (std.mem.eql(u8, name, "u16")) return Type.U16;
        if (std.mem.eql(u8, name, "u32")) return Type.U32;
        if (std.mem.eql(u8, name, "u64")) return Type.U64;
        if (std.mem.eql(u8, name, "u128")) return Type.U128;
        // `usize` / `isize` are platform-pointer-width integers. The
        // compiler currently runs on 64-bit hosts and home-os targets
        // 64-bit kernels, so model them as U64 / I64. This is a type
        // identity, not a coercion — `usize` and `u64` interoperate
        // freely under `canCoerce` between same-family integers anyway.
        if (std.mem.eql(u8, name, "usize")) return Type.U64;
        if (std.mem.eql(u8, name, "isize")) return Type.I64;
        if (std.mem.eql(u8, name, "float")) return Type.Float;
        if (std.mem.eql(u8, name, "f32")) return Type.F32;
        if (std.mem.eql(u8, name, "f64")) return Type.F64;
        if (std.mem.eql(u8, name, "bool")) return Type.Bool;
        if (std.mem.eql(u8, name, "string")) return Type.String;
        if (std.mem.eql(u8, name, "str")) return Type.String; // Allow both string and str
        if (std.mem.eql(u8, name, "String")) return Type.String; // Allow String (capitalized) as well
        if (std.mem.eql(u8, name, "void") or std.mem.eql(u8, name, "()")) return Type.Void;
        if (std.mem.eql(u8, name, "never") or std.mem.eql(u8, name, "noreturn")) return Type.Never;
        if (std.mem.eql(u8, name, "AnyError") or std.mem.eql(u8, name, "anyerror")) {
            return Type{ .Struct = .{ .name = "AnyError", .fields = &.{} } };
        }
        if (std.mem.eql(u8, name, "@va_list") or std.mem.eql(u8, name, "va_list")) {
            return Type{ .Struct = .{ .name = "va_list", .fields = &.{} } };
        }
        if (std.mem.eql(u8, name, "anyopaque")) return Type.Void;
        if (std.mem.eql(u8, name, "anytype") or std.mem.eql(u8, name, "type")) {
            return Type{ .Struct = .{ .name = name, .fields = &.{} } };
        }
        if (std.mem.eql(u8, name, "comptime_int")) return Type.Int;
        if (std.mem.eql(u8, name, "comptime_float")) return Type.Float;
        // Allow capitalized versions for Rust-like style
        if (std.mem.eql(u8, name, "Int")) return Type.Int;
        if (std.mem.eql(u8, name, "Float")) return Type.Float;
        if (std.mem.eql(u8, name, "Bool")) return Type.Bool;

        // Arbitrary-width integers: `u4`, `u6`, `u12`, `u40`, `u63`, and so
        // on. These are what a systems language needs and what a JavaScript
        // type system has no concept of — a page table entry is a `u40`
        // address beside a `u3` of available bits, and an interrupt gate is
        // a `u128` of fields that are not byte-aligned.
        //
        // They are modelled as the smallest standard-width integer that holds
        // them, which keeps signedness and storage class exact and loses only
        // range precision. Without this, a binding declared `let n: u4` did
        // not resolve to a type at all, so the binding was never entered into
        // scope and every later use of it was reported as an undefined
        // variable — an error a long way from its cause.
        if (parseArbitraryIntWidth(name)) |width| {
            const unsigned = name[0] == 'u';
            if (width <= 8) return if (unsigned) Type.U8 else Type.I8;
            if (width <= 16) return if (unsigned) Type.U16 else Type.I16;
            if (width <= 32) return if (unsigned) Type.U32 else Type.I32;
            if (width <= 64) return if (unsigned) Type.U64 else Type.I64;
            if (width <= 128) return if (unsigned) Type.U128 else Type.I128;
        }

        // Check if it's a mutable/readonly/const type modifier
        if (std.mem.startsWith(u8, name, "mut ")) {
            return try self.parseTypeName(name[4..]);
        }
        if (std.mem.startsWith(u8, name, "readonly ")) {
            return try self.parseTypeName(name[9..]);
        }
        if (std.mem.startsWith(u8, name, "const ")) {
            return try self.parseTypeName(name[6..]);
        }

        // Tuple types: `(T1, T2, ...)`
        if (name.len > 2 and name[0] == '(' and name[name.len - 1] == ')') {
            const inner = name[1 .. name.len - 1];
            var elem_types = std.ArrayList(Type).empty;
            defer elem_types.deinit(self.allocator);
            var start: usize = 0;
            var depth: usize = 0;
            var matched = true;
            for (inner, 0..) |ch, i| {
                switch (ch) {
                    '(', '[', '<', '{' => depth += 1,
                    ')', ']', '>', '}' => {
                        if (depth == 0) {
                            matched = false;
                            break;
                        }
                        depth -= 1;
                    },
                    ',' => if (depth == 0) {
                        const part = std.mem.trim(u8, inner[start..i], " \t");
                        if (part.len > 0) {
                            try elem_types.append(self.allocator, try self.parseTypeName(part));
                        }
                        start = i + 1;
                    },
                    else => {},
                }
            }
            if (matched and depth == 0) {
                const last_part = std.mem.trim(u8, inner[start..], " \t");
                if (last_part.len > 0) {
                    try elem_types.append(self.allocator, try self.parseTypeName(last_part));
                }
                if (elem_types.items.len > 0) {
                    const owned_elems = try elem_types.toOwnedSlice(self.allocator);
                    try self.allocated_slices.append(self.allocator, owned_elems);
                    return Type{ .Tuple = .{ .element_types = owned_elems } };
                }
            }
        }

        // Anonymous struct types: `struct { f1: T1, f2: T2 }`
        if (std.mem.startsWith(u8, name, "struct {") and name[name.len - 1] == '}') {
            const inner = std.mem.trim(u8, name["struct {".len .. name.len - 1], " \t");
            var fields = std.ArrayList(Type.StructType.Field).empty;
            defer fields.deinit(self.allocator);
            if (inner.len > 0) {
                var start: usize = 0;
                var depth: usize = 0;
                var i: usize = 0;
                while (i <= inner.len) : (i += 1) {
                    const at_end = i == inner.len;
                    const ch: u8 = if (at_end) ',' else inner[i];
                    if (!at_end) {
                        switch (ch) {
                            '(', '[', '<', '{' => depth += 1,
                            ')', ']', '>', '}' => if (depth > 0) {
                                depth -= 1;
                            },
                            else => {},
                        }
                    }
                    if ((at_end or ch == ',') and depth == 0) {
                        const entry = std.mem.trim(u8, inner[start..i], " \t");
                        if (entry.len > 0) {
                            if (std.mem.indexOfScalar(u8, entry, ':')) |colon| {
                                const fname = std.mem.trim(u8, entry[0..colon], " \t");
                                const ftype_str = std.mem.trim(u8, entry[colon + 1 ..], " \t");
                                const ftype = try self.parseTypeName(ftype_str);
                                try fields.append(self.allocator, .{
                                    .name = try self.ownString(fname),
                                    .type = ftype,
                                });
                            }
                        }
                        start = i + 1;
                    }
                }
            }
            const owned_fields = try fields.toOwnedSlice(self.allocator);
            try self.allocated_field_slices.append(self.allocator, owned_fields);
            return Type{ .Struct = .{
                .name = "struct",
                .fields = owned_fields,
            } };
        }

        // Check if it's a reference type
        if (std.mem.startsWith(u8, name, "&mut ")) {
            const inner_type_name = name[5..];
            const inner_type = try self.parseTypeName(inner_type_name);
            const inner_ptr = try self.allocator.create(Type);
            errdefer self.allocator.destroy(inner_ptr);
            inner_ptr.* = inner_type;
            try self.allocated_types.append(self.allocator, inner_ptr);
            return Type{ .MutableReference = inner_ptr };
        }

        if (std.mem.startsWith(u8, name, "&")) {
            const inner_type_name = name[1..];
            const inner_type = try self.parseTypeName(inner_type_name);
            const inner_ptr = try self.allocator.create(Type);
            errdefer self.allocator.destroy(inner_ptr);
            inner_ptr.* = inner_type;
            try self.allocated_types.append(self.allocator, inner_ptr);
            return Type{ .Reference = inner_ptr };
        }

        // C-style raw pointer: `*T`, `*const T`, `*volatile T`,
        // `*const volatile T`, `[*]T`. Modeled as Reference to avoid
        // introducing a new variant — kernel code mostly uses these
        // interchangeably with references.
        if (std.mem.startsWith(u8, name, "*") or std.mem.startsWith(u8, name, "[*]")) {
            var rest: []const u8 = undefined;
            if (std.mem.startsWith(u8, name, "[*]")) {
                rest = name[3..];
            } else {
                rest = name[1..];
            }
            // Strip leading `const ` / `volatile ` qualifiers.
            while (true) {
                if (std.mem.startsWith(u8, rest, "const ")) {
                    rest = rest[6..];
                } else if (std.mem.startsWith(u8, rest, "volatile ")) {
                    rest = rest[9..];
                } else {
                    break;
                }
            }
            const inner_type = try self.parseTypeName(rest);
            const inner_ptr = try self.allocator.create(Type);
            errdefer self.allocator.destroy(inner_ptr);
            inner_ptr.* = inner_type;
            try self.allocated_types.append(self.allocator, inner_ptr);
            try self.markRawPointerType(inner_ptr);
            return Type{ .Reference = inner_ptr };
        }

        // Check if it's an optional type (?T)
        if (name.len > 1 and name[0] == '?') {
            const inner_type_name = name[1..];
            const inner_type = try self.parseTypeName(inner_type_name);
            const inner_ptr = try self.allocator.create(Type);
            errdefer self.allocator.destroy(inner_ptr);
            inner_ptr.* = inner_type;
            try self.allocated_types.append(self.allocator, inner_ptr);
            return Type{ .Optional = inner_ptr };
        }

        // Check if it's an array type [T], [T; N], or [N]T BEFORE generic `<`
        // so arrays of generic types like `[Option<fn(u8): ()>; MAX_GPIO_PINS]`
        // or `[N]Result<T, E>` parse as arrays rather than matching `<` inside.
        if (name.len > 2 and name[0] == '[') {
            var depth: usize = 0;
            var close_idx_opt: ?usize = null;
            for (name, 0..) |ch, idx| {
                if (ch == '[') {
                    depth += 1;
                } else if (ch == ']') {
                    if (depth == 0) break;
                    depth -= 1;
                    if (depth == 0) {
                        close_idx_opt = idx;
                        break;
                    }
                }
            }
            if (close_idx_opt) |close_idx| {
                if (close_idx < name.len - 1) {
                    const elem_type_name = std.mem.trim(u8, name[close_idx + 1 ..], " ");
                    const elem_type = try self.allocator.create(Type);
                    errdefer self.allocator.destroy(elem_type);
                    elem_type.* = try self.parseTypeName(elem_type_name);
                    try self.allocated_types.append(self.allocator, elem_type);

                    return Type{ .Array = .{
                        .element_type = elem_type,
                    } };
                }

                var end_pos = close_idx;
                var semi_depth: usize = 0;
                for (name[1..close_idx], 1..) |ch, idx| {
                    if (ch == '[' or ch == '(' or ch == '<' or ch == '{') {
                        semi_depth += 1;
                    } else if (ch == ']' or ch == ')' or ch == '>' or ch == '}') {
                        if (semi_depth > 0) semi_depth -= 1;
                    } else if (ch == ';' and semi_depth == 0) {
                        end_pos = idx;
                    }
                }

                const elem_type_name = std.mem.trim(u8, name[1..end_pos], " ");
                const elem_type = try self.allocator.create(Type);
                errdefer self.allocator.destroy(elem_type);
                elem_type.* = try self.parseTypeName(elem_type_name);
                try self.allocated_types.append(self.allocator, elem_type);

                return Type{ .Array = .{
                    .element_type = elem_type,
                } };
            }
        }

        // Check if it's a generic type (e.g., "Result<T, E>", "Vec<T>", "Option<T>")
        if (std.mem.indexOf(u8, name, "<")) |angle_start| {
            const base_name = name[0..angle_start];

            // Find the closing angle bracket and guard against reversed `>...<`
            const angle_end = std.mem.lastIndexOf(u8, name, ">") orelse name.len;
            if (angle_end <= angle_start) return Type.Unknown;
            const type_params = name[angle_start + 1 .. angle_end];

            if (std.mem.eql(u8, base_name, "Result")) {
                // Parse Result<T, E> splitting at the top-level comma so nested
                // tuples/generics like `Result<(u64, u64), AnyError>` parse cleanly.
                var ok_type_name: []const u8 = "void";
                var err_type_name: []const u8 = "void";

                if (findTopLevelComma(type_params)) |comma_pos| {
                    ok_type_name = std.mem.trim(u8, type_params[0..comma_pos], " \t\n");
                    err_type_name = std.mem.trim(u8, type_params[comma_pos + 1 ..], " \t\n");
                } else {
                    ok_type_name = std.mem.trim(u8, type_params, " \t\n");
                }

                const ok_type = try self.allocType(try self.parseTypeName(ok_type_name));
                const err_type = try self.allocType(try self.parseTypeName(err_type_name));

                return Type{ .Result = .{
                    .ok_type = ok_type,
                    .err_type = err_type,
                } };
            }

            if (std.mem.eql(u8, base_name, "Option")) {
                // Parse Option<T> - treat as nullable/optional type
                const inner_type_name = std.mem.trim(u8, type_params, " ");
                const inner_type = try self.allocType(try self.parseTypeName(inner_type_name));
                return Type{ .Optional = inner_type };
            }

            if (std.mem.eql(u8, base_name, "Vec") or std.mem.eql(u8, base_name, "Array") or std.mem.eql(u8, base_name, "List")) {
                // Parse Vec<T>, Array<T>, List<T> - all treated as array types
                const elem_type_name = std.mem.trim(u8, type_params, " ");
                const elem_type = try self.allocType(try self.parseTypeName(elem_type_name));
                return Type{ .Array = .{
                    .element_type = elem_type,
                } };
            }

            if (std.mem.eql(u8, base_name, "HashMap") or std.mem.eql(u8, base_name, "Map") or std.mem.eql(u8, base_name, "Dict")) {
                // Parse Map<K, V> syntax splitting at the top-level comma.
                const comma_pos = findTopLevelComma(type_params) orelse {
                    // No comma found - invalid generic syntax.
                    return Type.Unknown;
                };

                // Extract key type (before comma)
                const key_type_name = std.mem.trim(u8, type_params[0..comma_pos], " \t\n");
                // Extract value type (after comma)
                const value_type_name = std.mem.trim(u8, type_params[comma_pos + 1..], " \t\n");

                // Parse both types
                const key_type = try self.allocType(try self.parseTypeName(key_type_name));
                const value_type = try self.allocType(try self.parseTypeName(value_type_name));

                return Type{ .Map = .{
                    .key_type = key_type,
                    .value_type = value_type,
                } };
            }

            if (std.mem.eql(u8, base_name, "Atomic")) {
                const elem_name = std.mem.trim(u8, type_params, " \t\n");
                const elem_type = try self.parseTypeName(elem_name);
                const valid_atomic_elem = isIntegerType(elem_type) or
                    elem_type == .Bool or
                    elem_type == .Reference or
                    elem_type == .MutableReference;
                if (!valid_atomic_elem) return Type.Unknown;

                const ret_elem = try self.allocType(elem_type);
                const ret_void = try self.allocType(Type.Void);
                const p_ord = try self.allocTypeSlice(&.{Type.String});
                const p_val_ord = try self.allocTypeSlice(&.{ elem_type, Type.String });
                const p_cas_ord = try self.allocTypeSlice(&.{ elem_type, elem_type, Type.String });

                const methods = try self.allocator.alloc(Type.StructType.Field, 8);
                errdefer self.allocator.free(methods);
                methods[0] = .{ .name = "load", .type = .{ .Function = .{ .params = p_ord, .return_type = ret_elem, .required_params = 0 } } };
                methods[1] = .{ .name = "store", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_void, .required_params = 1 } } };
                methods[2] = .{ .name = "swap", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_elem, .required_params = 1 } } };
                methods[3] = .{ .name = "cas", .type = .{ .Function = .{ .params = p_cas_ord, .return_type = ret_elem, .required_params = 2 } } };
                methods[4] = .{ .name = "fetch_add", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_elem, .required_params = 1 } } };
                methods[5] = .{ .name = "fetch_sub", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_elem, .required_params = 1 } } };
                methods[6] = .{ .name = "fetch_and", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_elem, .required_params = 1 } } };
                methods[7] = .{ .name = "fetch_or", .type = .{ .Function = .{ .params = p_val_ord, .return_type = ret_elem, .required_params = 1 } } };
                try self.allocated_field_slices.append(self.allocator, methods);

                return Type{ .Struct = .{
                    .name = "Atomic",
                    .fields = &.{},
                    .methods = methods,
                } };
            }

            if (std.mem.eql(u8, base_name, "Arc") or
                std.mem.eql(u8, base_name, "Mutex") or
                std.mem.eql(u8, base_name, "RwLock") or
                std.mem.eql(u8, base_name, "Rc") or
                std.mem.eql(u8, base_name, "Cell") or
                std.mem.eql(u8, base_name, "RefCell") or
                std.mem.eql(u8, base_name, "JoinHandle"))
            {
                const inner_name = std.mem.trim(u8, type_params, " \t\n");
                const inner_type = try self.parseTypeName(inner_name);
                if (inner_type == .Unknown) return Type.Unknown;
                const inner_ptr = try self.allocType(inner_type);
                const empty_params = try self.allocTypeSlice(&.{});

                const methods = try self.allocator.alloc(Type.StructType.Field, 2);
                errdefer self.allocator.free(methods);
                if (std.mem.eql(u8, base_name, "Mutex") or std.mem.eql(u8, base_name, "RwLock")) {
                    methods[0] = .{ .name = "lock", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                    methods[1] = .{ .name = "unlock", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                } else if (std.mem.eql(u8, base_name, "JoinHandle")) {
                    methods[0] = .{ .name = "join", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                    methods[1] = .{ .name = "detach", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                } else {
                    methods[0] = .{ .name = "clone", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                    methods[1] = .{ .name = "get", .type = .{ .Function = .{ .params = empty_params, .return_type = inner_ptr, .required_params = 0 } } };
                }
                try self.allocated_field_slices.append(self.allocator, methods);

                const owned_base = try self.ownString(base_name);
                return Type{ .Struct = .{
                    .name = owned_base,
                    .fields = &.{},
                    .methods = methods,
                } };
            }

            return Type.Unknown;
        }

        // Handle Zig stdlib types (std.fs.File, std.mem.Allocator, etc.)
        // These are treated as opaque pointer types for FFI compatibility
        if (std.mem.startsWith(u8, name, "std.")) {
            // Create an opaque struct type for the stdlib type
            return Type{ .Struct = .{
                .name = name,
                .fields = &.{}, // Opaque - no accessible fields
            } };
        }

        // Handle module::Type paths (e.g., "thing::Thing", "player::Player")
        if (std.mem.indexOf(u8, name, "::")) |sep_pos| {
            // Extract the type name after the module path
            const type_name = name[sep_pos + 2 ..];
            // Try to look up just the type name in environment
            if (self.env.get(type_name)) |user_type| {
                return user_type;
            }
            // Also try the full path as-is
            if (self.env.get(name)) |user_type| {
                return user_type;
            }
        }

        // Handle module.Type paths (e.g., "rsa.RsaPublicKey", "spinlock.Spinlock")
        if (std.mem.indexOfScalar(u8, name, '.')) |dot_pos| {
            const mod_name = name[0..dot_pos];
            const type_name = name[dot_pos + 1 ..];
            if (self.module_namespaces.get(mod_name)) |mod_type| {
                if (mod_type == .Struct) {
                    for (mod_type.Struct.fields) |field| {
                        if (std.mem.eql(u8, field.name, type_name)) {
                            return field.type;
                        }
                    }
                }
            }
        }

        // Try to look up user-defined types from environment (type aliases, structs, enums)
        if (self.env.get(name)) |user_type| {
            return user_type;
        }

        // Fallback to module-private helper types while resolving an imported module.
        if (self.module_local_types) |locals| {
            if (locals.get(name)) |local_type| {
                return local_type;
            }
        }

        return Type.Unknown;
    }

    fn containsUnknownType(t: Type) bool {
        return switch (t) {
            .Unknown => true,
            .Array => |array| containsUnknownType(array.element_type.*),
            .Map => |map| containsUnknownType(map.key_type.*) or containsUnknownType(map.value_type.*),
            .Function => |function| blk: {
                for (function.params) |param| {
                    if (containsUnknownType(param)) break :blk true;
                }
                break :blk containsUnknownType(function.return_type.*);
            },
            .Generic => |generic| blk: {
                for (generic.bounds) |bound| {
                    if (containsUnknownType(bound)) break :blk true;
                }
                break :blk false;
            },
            .Result => |result| containsUnknownType(result.ok_type.*) or containsUnknownType(result.err_type.*),
            .Tuple => |tuple| blk: {
                for (tuple.element_types) |element| {
                    if (containsUnknownType(element)) break :blk true;
                }
                break :blk false;
            },
            .Union => |union_type| blk: {
                for (union_type.variants) |variant| {
                    if (variant.data_type) |data_type| {
                        if (containsUnknownType(data_type)) break :blk true;
                    }
                }
                break :blk false;
            },
            .Future, .Optional, .Reference, .MutableReference, .Keyof => |inner| containsUnknownType(inner.*),
            .Intersection => |intersection| blk: {
                for (intersection.types) |part| {
                    if (containsUnknownType(part.*)) break :blk true;
                }
                break :blk false;
            },
            .Conditional => |conditional| containsUnknownType(conditional.check_type.*) or
                containsUnknownType(conditional.extends_type.*) or
                containsUnknownType(conditional.true_type.*) or
                containsUnknownType(conditional.false_type.*),
            .Mapped => |mapped| containsUnknownType(mapped.source_type.*) or containsUnknownType(mapped.value_type.*),
            .Typeof => |typeof_type| if (typeof_type.resolved_type) |resolved| containsUnknownType(resolved.*) else false,
            .Infer => |inferred| if (inferred.constraint) |constraint| containsUnknownType(constraint.*) else false,
            .TemplateLiteral => |template| blk: {
                for (template.parts) |part| switch (part) {
                    .literal => {},
                    .type_placeholder => |placeholder| if (containsUnknownType(placeholder.*)) break :blk true,
                };
                break :blk false;
            },
            .Branded => |branded| containsUnknownType(branded.base_type.*),
            .IndexAccess => |access| containsUnknownType(access.object_type.*) or containsUnknownType(access.index_type.*),
            // Named structs and enums are validated at their declarations.
            // Treating them as leaves also avoids cycles in recursive types.
            else => false,
        };
    }

    fn parseDeclaredType(self: *TypeChecker, name: []const u8, loc: ast.SourceLocation) TypeError!Type {
        const resolved = try self.parseTypeName(name);
        if (!containsUnknownType(resolved)) return resolved;

        const message = try std.fmt.allocPrint(self.allocator, "Unknown type '{s}'", .{name});
        defer self.allocator.free(message);
        try self.addError(message, loc);
        return Type.Unknown;
    }

    /// Clone the current uninitialized-variables map so a branch can
    /// work on a snapshot without disturbing the parent scope.
    fn cloneUninitSet(self: *TypeChecker) !std.StringHashMap(ast.SourceLocation) {
        var out = std.StringHashMap(ast.SourceLocation).init(self.allocator);
        var it = self.uninitialized_vars.iterator();
        while (it.next()) |entry| {
            try out.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        return out;
    }

    /// Replace the current uninit set with the contents of `src`.
    fn replaceUninitSet(self: *TypeChecker, src: *const std.StringHashMap(ast.SourceLocation)) !void {
        self.uninitialized_vars.clearRetainingCapacity();
        var it = src.iterator();
        while (it.next()) |entry| {
            try self.uninitialized_vars.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    /// After `if/else`: merge both branches' views. A name stays marked
    /// uninitialized only if it is uninitialized in *either* branch (may
    /// analysis). We start from `a`, then add anything still uninit in
    /// `b`, into `uninitialized_vars`.
    fn unionUninitSets(
        self: *TypeChecker,
        a: *const std.StringHashMap(ast.SourceLocation),
        b: *const std.StringHashMap(ast.SourceLocation),
    ) !void {
        self.uninitialized_vars.clearRetainingCapacity();
        var ait = a.iterator();
        while (ait.next()) |entry| {
            try self.uninitialized_vars.put(entry.key_ptr.*, entry.value_ptr.*);
        }
        var bit = b.iterator();
        while (bit.next()) |entry| {
            try self.uninitialized_vars.put(entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    fn addError(self: *TypeChecker, message: []const u8, loc: ast.SourceLocation) !void {
        const msg = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc });
    }

    fn nullabilityForType(typ: Type) null_safety.Nullability {
        return if (typ == .Optional) .Nullable else .NonNull;
    }

    fn isNullLiteral(value: *const ast.Expr) bool {
        return switch (value.*) {
            .NullLiteral => |literal| literal.kind == .null_value,
            else => false,
        };
    }

    fn isUndefinedLiteral(value: *const ast.Expr) bool {
        return switch (value.*) {
            .NullLiteral => |literal| literal.kind == .undefined_value,
            else => false,
        };
    }

    fn nullabilityForBinding(typ: Type, value: *const ast.Expr) null_safety.Nullability {
        if (isNullLiteral(value)) return .Null;
        if (typ == .Optional) return .NonNull;
        return nullabilityForType(typ);
    }

    fn registerDropVariable(self: *TypeChecker, name: []const u8, typ: Type) !void {
        if (!needsDropTracking(typ)) return;
        const type_name = if (typ == .Struct) typ.Struct.name else @tagName(typ);
        try self.drop_safety_tracker.registerVariable(name, type_name);
    }

    fn needsDropTracking(typ: Type) bool {
        return switch (typ) {
            .String, .Array, .Map, .Struct, .Future, .Result, .Tuple, .Optional, .Enum, .Generic => true,
            else => false,
        };
    }

    fn addImportError(self: *TypeChecker, import_decl: *const ast.ImportDecl, import_error: anyerror) !void {
        var path = std.ArrayList(u8).empty;
        defer path.deinit(self.allocator);
        for (import_decl.path, 0..) |segment, index| {
            if (index > 0) try path.append(self.allocator, '/');
            try path.appendSlice(self.allocator, segment);
        }

        const message = try std.fmt.allocPrint(
            self.allocator,
            "Cannot resolve import '{s}': {s}",
            .{ path.items, @errorName(import_error) },
        );
        errdefer self.allocator.free(message);
        try self.errors.append(self.allocator, .{ .message = message, .loc = import_decl.node.loc });
    }

    fn addErrorWithCode(self: *TypeChecker, message: []const u8, loc: ast.SourceLocation, code: u32) !void {
        const msg = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(msg);
        try self.errors.append(self.allocator, .{ .message = msg, .loc = loc, .code = code });
    }

    /// Add a type mismatch error with expected and actual types
    fn addTypeMismatchError(
        self: *TypeChecker,
        expected: Type,
        actual: Type,
        loc: ast.SourceLocation,
    ) !void {
        const expected_str = try self.typeToString(expected);
        errdefer self.allocator.free(expected_str);
        const actual_str = try self.typeToString(actual);
        errdefer self.allocator.free(actual_str);

        const msg = try std.fmt.allocPrint(
            self.allocator,
            "Type mismatch",
            .{},
        );
        errdefer self.allocator.free(msg);

        const suggestion = try self.suggestTypeFix(expected, actual);
        errdefer if (suggestion) |s| self.allocator.free(s);

        try self.errors.append(self.allocator, .{
            .message = msg,
            .loc = loc,
            .expected = expected_str,
            .actual = actual_str,
            .suggestion = suggestion,
        });
    }

    /// Convert a type to a readable string
    fn typeToString(self: *TypeChecker, typ: Type) ![]const u8 {
        return switch (typ) {
            .Int => try self.allocator.dupe(u8, "int"),
            .I8 => try self.allocator.dupe(u8, "i8"),
            .I16 => try self.allocator.dupe(u8, "i16"),
            .I32 => try self.allocator.dupe(u8, "i32"),
            .I64 => try self.allocator.dupe(u8, "i64"),
            .I128 => try self.allocator.dupe(u8, "i128"),
            .U8 => try self.allocator.dupe(u8, "u8"),
            .U16 => try self.allocator.dupe(u8, "u16"),
            .U32 => try self.allocator.dupe(u8, "u32"),
            .U64 => try self.allocator.dupe(u8, "u64"),
            .U128 => try self.allocator.dupe(u8, "u128"),
            .Float => try self.allocator.dupe(u8, "float"),
            .F32 => try self.allocator.dupe(u8, "f32"),
            .F64 => try self.allocator.dupe(u8, "f64"),
            .Bool => try self.allocator.dupe(u8, "bool"),
            .String => try self.allocator.dupe(u8, "string"),
            .Void => try self.allocator.dupe(u8, "void"),
            .Never => try self.allocator.dupe(u8, "never"),
            .Unknown => try self.allocator.dupe(u8, "unknown"),
            .Struct => |s| try self.allocator.dupe(u8, s.name),
            .Enum => |e| try self.allocator.dupe(u8, e.name),
            .Optional => |inner| {
                const inner_str = try self.typeToString(inner.*);
                defer self.allocator.free(inner_str);
                return try std.fmt.allocPrint(self.allocator, "?{s}", .{inner_str});
            },
            .Result => |res| {
                const ok_str = try self.typeToString(res.ok_type.*);
                defer self.allocator.free(ok_str);
                const err_str = try self.typeToString(res.err_type.*);
                defer self.allocator.free(err_str);
                return try std.fmt.allocPrint(self.allocator, "Result<{s}, {s}>", .{ ok_str, err_str });
            },
            .Map => |m| {
                const key_str = try self.typeToString(m.key_type.*);
                defer self.allocator.free(key_str);
                const val_str = try self.typeToString(m.value_type.*);
                defer self.allocator.free(val_str);
                return try std.fmt.allocPrint(self.allocator, "Map<{s}, {s}>", .{ key_str, val_str });
            },
            .Tuple => |tup| {
                var out = std.ArrayList(u8).empty;
                defer out.deinit(self.allocator);
                try out.append(self.allocator, '(');
                for (tup.element_types, 0..) |elem, i| {
                    if (i > 0) try out.appendSlice(self.allocator, ", ");
                    const elem_str = try self.typeToString(elem);
                    defer self.allocator.free(elem_str);
                    try out.appendSlice(self.allocator, elem_str);
                }
                try out.append(self.allocator, ')');
                return try self.allocator.dupe(u8, out.items);
            },
            .Array => |arr| {
                const elem_str = try self.typeToString(arr.element_type.*);
                defer self.allocator.free(elem_str);
                return try std.fmt.allocPrint(self.allocator, "[{s}]", .{elem_str});
            },
            .Function => |func| {
                // Build parameter list
                var params_str = std.ArrayList(u8).empty;
                defer params_str.deinit(self.allocator);

                try params_str.appendSlice(self.allocator,"fn(");
                for (func.params, 0..) |param, i| {
                    if (i > 0) try params_str.appendSlice(self.allocator, ", ");
                    const param_str = try self.typeToString(param);
                    defer self.allocator.free(param_str);
                    try params_str.appendSlice(self.allocator,param_str);
                }
                try params_str.appendSlice(self.allocator,") -> ");

                const ret_str = try self.typeToString(func.return_type.*);
                defer self.allocator.free(ret_str);
                try params_str.appendSlice(self.allocator,ret_str);

                return try self.allocator.dupe(u8, params_str.items);
            },
            .Future => |inner| {
                const inner_str = try self.typeToString(inner.*);
                defer self.allocator.free(inner_str);
                return try std.fmt.allocPrint(self.allocator, "Future<{s}>", .{inner_str});
            },
            .Reference => |ref| {
                const inner_str = try self.typeToString(ref.*);
                defer self.allocator.free(inner_str);
                if (self.isRawPointerType(typ)) {
                    return try std.fmt.allocPrint(self.allocator, "*{s}", .{inner_str});
                }
                return try std.fmt.allocPrint(self.allocator, "&{s}", .{inner_str});
            },
            .MutableReference => |ref| {
                const inner_str = try self.typeToString(ref.*);
                defer self.allocator.free(inner_str);
                return try std.fmt.allocPrint(self.allocator, "&mut {s}", .{inner_str});
            },
            else => try std.fmt.allocPrint(self.allocator, "{any}", .{typ}),
        };
    }

    /// Suggest a fix for a type mismatch
    fn suggestTypeFix(self: *TypeChecker, expected: Type, actual: Type) !?[]const u8 {
        // Int <-> Float conversion
        if (expected == .Int and actual == .Float) {
            return try self.allocator.dupe(u8, "use .int() to convert float to int");
        }
        if (expected == .Float and actual == .Int) {
            return try self.allocator.dupe(u8, "use .float() to convert int to float");
        }

        // Bool <-> Int
        if (expected == .Bool and actual == .Int) {
            return try self.allocator.dupe(u8, "use comparison operators (==, !=, <, >) instead of int");
        }

        // String suggestions
        if (expected == .String and actual == .Int) {
            return try self.allocator.dupe(u8, "use .toString() to convert int to string");
        }

        return null;
    }
};

/// Tracked allocation info for proper cleanup
const TrackedAlloc = struct {
    ptr: *anyopaque,
    len: usize,
    alignment: u8,
    elem_size: usize,
};

pub const TypeEnvironment = struct {
    bindings: std.StringHashMap(Type),
    parent: ?*TypeEnvironment,
    allocator: std.mem.Allocator,
    /// Track allocated slices for proper cleanup (avoids double-free)
    allocated_slices: std.ArrayList(TrackedAlloc),

    pub fn init(allocator: std.mem.Allocator) TypeEnvironment {
        return .{
            .bindings = std.StringHashMap(Type).init(allocator),
            .parent = null,
            .allocator = allocator,
            .allocated_slices = std.ArrayList(TrackedAlloc).empty,
        };
    }

    pub fn deinit(self: *TypeEnvironment) void {
        // Free tracked slices (struct fields, enum variants)
        for (self.allocated_slices.items) |alloc| {
            // Skip zero-length allocations to avoid integer overflow in rawFree
            if (alloc.len == 0) continue;
            const byte_ptr: [*]u8 = @ptrCast(alloc.ptr);
            const byte_slice = byte_ptr[0 .. alloc.len * alloc.elem_size];
            self.allocator.rawFree(byte_slice, @enumFromInt(alloc.alignment), @returnAddress());
        }
        self.allocated_slices.deinit(self.allocator);

        // Free the keys
        var it = self.bindings.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.bindings.deinit();
    }

    /// Track an allocated slice for cleanup in deinit
    pub fn trackAllocation(self: *TypeEnvironment, slice: anytype) !void {
        const T = @TypeOf(slice[0]);
        try self.allocated_slices.append(self.allocator, .{
            .ptr = @ptrCast(@constCast(slice.ptr)),
            .len = slice.len,
            .alignment = std.math.log2(@as(u8, @alignOf(T))),
            .elem_size = @sizeOf(T),
        });
    }

    pub fn define(self: *TypeEnvironment, name: []const u8, typ: Type) !void {
        if (self.bindings.getPtr(name)) |existing| {
            existing.* = typ;
            return;
        }
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.bindings.put(name_copy, typ);
    }

    pub fn get(self: *TypeEnvironment, name: []const u8) ?Type {
        if (self.bindings.get(name)) |typ| {
            return typ;
        }
        if (self.parent) |parent| {
            return parent.get(name);
        }
        return null;
    }
};

/// Lifetime tracker — re-exports the real implementation from
/// `lifetime_analysis.zig` so the rest of the type system can use it through
/// the same name. Previously this was a no-op stub, which meant lifetime
/// constraints were silently ignored.
pub const LifetimeTracker = @import("lifetime_analysis.zig").LifetimeTracker;

/// Move tracker — re-exports the real implementation from
/// `move_detection.zig`. The previous stub silently allowed double-moves and
/// use-after-move because it had no state. The real tracker enforces:
///   * `MoveSemantics.Copy` types are implicitly copied (no-op move).
///   * `MoveSemantics.Move` types are invalidated on move; later use is an error.
///   * Partial moves of struct fields are tracked individually.
pub const MoveTracker = @import("move_detection.zig").MoveTracker;

/// Verification axiom audit ledger (RFC 0002 Phase 1) — collects and formats
/// `unsafe`, `extern`, inline-asm, and unproved contract boundaries.
pub const axioms = @import("axioms.zig");

/// Static contract obligation verifier and check-elimination analyzer (RFC 0002 Phase 2).
pub const contract_verifier = @import("contract_verifier.zig");

/// Small-TCB zero-search witness replay oracle, VerifiedUnit gate, @budget, and refinements (RFC 0003).
pub const witness_oracle = @import("witness_oracle.zig");

/// Zero-cost static capability/effect resolution (`needs`/`provide`, `service`/`layer`, RFC 0003).
pub const static_capabilities = @import("static_capabilities.zig");

/// Static transitive call-graph heap-allocation auditor for `@budget` (RFC 0003 Wave 2).
pub const budget_audit = @import("budget_audit.zig");

// =============================================================================
// Tests
// =============================================================================

test "type: primitive type equality" {
    const testing = std.testing;

    const int_type: Type = .Int;
    const bool_type: Type = .Bool;
    const string_type: Type = .String;
    const void_type: Type = .Void;
    const f32_type: Type = .F32;
    const f64_type: Type = .F64;
    const i32_type: Type = .I32;
    const i64_type: Type = .I64;
    const u8_type: Type = .U8;
    const u16_type: Type = .U16;
    const u32_type: Type = .U32;
    const u64_type: Type = .U64;

    try testing.expect(int_type.equals(.Int));
    try testing.expect(bool_type.equals(.Bool));
    try testing.expect(string_type.equals(.String));
    try testing.expect(void_type.equals(.Void));
    try testing.expect(f32_type.equals(.F32));
    try testing.expect(f64_type.equals(.F64));
    try testing.expect(i32_type.equals(.I32));
    try testing.expect(i64_type.equals(.I64));
    try testing.expect(u8_type.equals(.U8));
    try testing.expect(u16_type.equals(.U16));
    try testing.expect(u32_type.equals(.U32));
    try testing.expect(u64_type.equals(.U64));
}

test "type: primitive type inequality" {
    const testing = std.testing;

    const int_type: Type = .Int;
    const float_type: Type = .Float;
    const bool_type: Type = .Bool;
    const string_type: Type = .String;
    const i32_type: Type = .I32;
    const i64_type: Type = .I64;
    const f32_type: Type = .F32;
    const f64_type: Type = .F64;
    const u8_type: Type = .U8;
    const i8_type: Type = .I8;

    try testing.expect(!int_type.equals(float_type));
    try testing.expect(!bool_type.equals(string_type));
    try testing.expect(!i32_type.equals(i64_type));
    try testing.expect(!f32_type.equals(f64_type));
    try testing.expect(!u8_type.equals(i8_type));
}

test "type: resolveDefault" {
    const testing = std.testing;

    const int_type: Type = .Int;
    const float_type: Type = .Float;
    const bool_type: Type = .Bool;
    const string_type: Type = .String;
    const i32_type: Type = .I32;

    // Int resolves to I64
    try testing.expect(int_type.resolveDefault().equals(.I64));
    // Float resolves to F64
    try testing.expect(float_type.resolveDefault().equals(.F64));
    // Other types stay the same
    try testing.expect(bool_type.resolveDefault().equals(.Bool));
    try testing.expect(string_type.resolveDefault().equals(.String));
    try testing.expect(i32_type.resolveDefault().equals(.I32));
}

test "type: isDefaultType" {
    const testing = std.testing;

    const int_type: Type = .Int;
    const float_type: Type = .Float;
    const i32_type: Type = .I32;
    const f64_type: Type = .F64;
    const bool_type: Type = .Bool;
    const string_type: Type = .String;

    try testing.expect(int_type.isDefaultType());
    try testing.expect(float_type.isDefaultType());
    try testing.expect(!i32_type.isDefaultType());
    try testing.expect(!f64_type.isDefaultType());
    try testing.expect(!bool_type.isDefaultType());
    try testing.expect(!string_type.isDefaultType());
}

test "type: TypeVar equality" {
    const testing = std.testing;

    const tv1 = Type{ .TypeVar = .{ .id = 1, .name = "T" } };
    const tv2 = Type{ .TypeVar = .{ .id = 1, .name = "T" } };
    const tv3 = Type{ .TypeVar = .{ .id = 2, .name = "U" } };

    try testing.expect(tv1.equals(tv2));
    try testing.expect(!tv1.equals(tv3));
}

test "type: TypeEnvironment define and get" {
    const testing = std.testing;

    var env = TypeEnvironment.init(testing.allocator);
    defer env.deinit();

    // Define a variable
    try env.define("x", .Int);
    try env.define("name", .String);

    // Get defined variables
    const x_type = env.get("x");
    try testing.expect(x_type != null);
    try testing.expect(x_type.?.equals(.Int));

    const name_type = env.get("name");
    try testing.expect(name_type != null);
    try testing.expect(name_type.?.equals(.String));

    // Undefined variable returns null
    try testing.expect(env.get("undefined") == null);
}

test "type: LifetimeTracker init/deinit" {
    const testing = std.testing;

    var tracker = LifetimeTracker.init(testing.allocator);
    defer tracker.deinit();
    // Just verify no crash - stub implementation
}

test "type: MoveTracker init/deinit" {
    const testing = std.testing;

    var tracker = MoveTracker.init(testing.allocator);
    defer tracker.deinit();
    // Just verify no crash - stub implementation
}

test "type: parseTypeName handles unit (), module.Type, and readable typeToString" {
    const testing = std.testing;

    var lexer = Lexer.init(testing.allocator, "export struct Key { bits: u32 }\n");
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    // `export struct` sets is_public so cross-module imports see the type.
    try testing.expect(program.statements.len == 1);
    try testing.expect(program.statements[0] == .StructDecl);
    try testing.expect(program.statements[0].StructDecl.is_public);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();

    // Unit return type `()` inside function pointer signatures.
    const cb_type = try checker.parseTypeName("fn(u32, u64): ()");
    try testing.expect(cb_type == .Function);
    try testing.expect(cb_type.Function.params.len == 2);
    try testing.expect(cb_type.Function.return_type.* == .Void);

    // Module-qualified type resolution (`rsa.Key`).
    const key_fields = try testing.allocator.alloc(Type.StructType.Field, 1);
    key_fields[0] = .{ .name = "bits", .type = .U32 };
    try checker.env.trackAllocation(key_fields);
    const key_struct = Type{ .Struct = .{ .name = "Key", .fields = key_fields } };
    const mod_fields = try testing.allocator.alloc(Type.StructType.Field, 1);
    mod_fields[0] = .{ .name = "Key", .type = key_struct };
    try checker.env.trackAllocation(mod_fields);
    try checker.module_namespaces.put("rsa", Type{ .Struct = .{ .name = "rsa", .fields = mod_fields } });

    const qualified = try checker.parseTypeName("rsa.Key");
    try testing.expect(qualified == .Struct);
    try testing.expectEqualStrings("Key", qualified.Struct.name);

    // Readable typeToString formatting for sized integers and structs.
    const u8_str = try checker.typeToString(.U8);
    defer testing.allocator.free(u8_str);
    try testing.expectEqualStrings("u8", u8_str);

    const key_str = try checker.typeToString(key_struct);
    defer testing.allocator.free(key_str);
    try testing.expectEqualStrings("Key", key_str);
}

fn isPrimitiveTypeName(name: []const u8) bool {
    const primitives = [_][]const u8{
        "int",         "i8",          "i16",           "i32",            "i64",
        "i128",        "u8",          "u16",           "u32",            "u64",
        "u128",        "usize",       "isize",         "float",          "f32",
        "f64",         "bool",        "string",        "str",            "void",
        "never",       "noreturn",    "anyopaque",     "anytype",        "comptime_int",
        "comptime_float", "AnyError", "anyerror",
    };
    for (primitives) |p| {
        if (std.mem.eql(u8, name, p)) return true;
    }
    return TypeChecker.parseArbitraryIntWidth(name) != null;
}

fn findTopLevelComma(s: []const u8) ?usize {
    var depth: usize = 0;
    for (s, 0..) |ch, i| {
        switch (ch) {
            '(', '[', '<', '{' => depth += 1,
            ')', ']', '>', '}' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) return i,
            else => {},
        }
    }
    return null;
}

test "type: packed struct bitfield width overflow is diagnosed" {
    const testing = std.testing;

    const src =
        \\packed struct TooWide: u8 {
        \\  a: u5,
        \\  b: u4,
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(!ok);
    try testing.expect(checker.errors.items.len >= 1);
    try testing.expect(std.mem.indexOf(u8, checker.errors.items[0].message, "exceeding backing type") != null);
}

test "type: error unions (!T), tuples, anonymous structs, nested arrays, and forward type aliases" {
    const testing = std.testing;

    const src =
        \\fn make_pair(): (u64, u64) {
        \\  return (1, 2)
        \\}
        \\fn may_fail(flag: bool): !u32 {
        \\  if (flag) { return error.InvalidArg }
        \\  return 42
        \\}
        \\fn void_fail(flag: bool): !void {
        \\  if (flag) { return error.Busy }
        \\  let x: u32 = try may_fail(false)
        \\  let _ = x
        \\  return
        \\}
        \\fn make_ts(): struct { tv_sec: i64, tv_nsec: i64 } {
        \\  return undefined
        \\}
        \\fn use_alias(x: MyAlias): u32 { return x }
        \\type MyAlias = u32
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();

    // Nested `[T; N]` array type parses cleanly without splitting at inner `]`.
    const nested = try checker.parseTypeName("[[u8; 64]; 64]");
    try testing.expect(nested == .Array);
    try testing.expect(nested.Array.element_type.* == .Array);
    try testing.expect(nested.Array.element_type.*.Array.element_type.* == .U8);

    // Result with tuple payload splits at top-level comma.
    const res_tup = try checker.parseTypeName("Result<(u64, u64), AnyError>");
    try testing.expect(res_tup == .Result);
    try testing.expect(res_tup.Result.ok_type.* == .Tuple);
    try testing.expectEqual(@as(usize, 2), res_tup.Result.ok_type.*.Tuple.element_types.len);

    // Full program with !T, error.Variant, try, tuples, anon struct, and forward type alias checks cleanly.
    const ok = try checker.check();
    if (!ok) {
        for (checker.errors.items) |e| {
            std.debug.print("unexpected type error ({d}:{d}): {s}\n", .{ e.loc.line, e.loc.column, e.message });
        }
    }
    try testing.expect(ok);
}

test "type: pass-1 top-level let inference error produces diagnostic instead of aborting check" {
    const testing = std.testing;

    const src = "const BAD = missing_symbol\n";
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();

    // Must return `false` with a recorded diagnostic rather than returning `error.UndefinedVariable`.
    const ok = try checker.check();
    try testing.expect(!ok);
    try testing.expect(checker.errors.items.len >= 1);
}

test "type: overflow_tracker forgets stale constant range after reassignment and while loop" {
    const testing = std.testing;

    const src =
        \\fn suffix_offset(limit: u32): u32 {
        \\  var len: u32 = 0
        \\  while (len < limit) {
        \\    len = len + 1
        \\  }
        \\  if (len < 4) { return 0 }
        \\  return len - 4
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: pass-1 invalid impl target produces diagnostic instead of aborting check" {
    const testing = std.testing;

    const src =
        \\impl MissingStruct {
        \\  fn foo(self): void {}
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();

    const ok = try checker.check();
    try testing.expect(!ok);
    try testing.expect(checker.errors.items.len >= 1);
}

test "type: @va_list / @va_start / @va_arg / @va_end and let self" {
    const testing = std.testing;

    const src =
        \\fn consume(ap: @va_list): i32 {
        \\    let a: i32 = @va_arg(ap, i32)
        \\    let p: *const u8 = @va_arg(ap, *const u8)
        \\    @va_end(ap)
        \\    let self: i32 = a
        \\    if p == null { return self }
        \\    return self
        \\}
        \\export fn printf_like(fmt: *const u8, ...): i32 {
        \\    if fmt == null { return -1 }
        \\    return consume(@va_start())
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: leading-dot enum shorthand resolves from context and environment" {
    const testing = std.testing;

    const src =
        \\enum Mode {
        \\    IDLE,
        \\    RUNNING,
        \\    STOPPED,
        \\}
        \\struct Device {
        \\    mode: Mode,
        \\}
        \\fn accept_mode(m: Mode): Mode {
        \\    if m == .IDLE or .STOPPED == m {
        \\        return .RUNNING
        \\    }
        \\    return m
        \\}
        \\unsafe fn drive(d: *Device): Mode {
        \\    d.mode = .IDLE
        \\    return accept_mode(.STOPPED)
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: built-in Some/None/Ok/Err constructors and hint-aware struct literals" {
    const testing = std.testing;

    const src =
        \\enum State { READY, BUSY }
        \\struct Config {
        \\    state: State,
        \\    tag: ?u32,
        \\    buf: [4]u8,
        \\}
        \\fn make_opt(flag: bool): ?u8 {
        \\    if flag { return Some(42) }
        \\    return None
        \\}
        \\fn make_res(flag: bool): Result<u32, i32> {
        \\    if flag { return Ok(7) }
        \\    return Err(-1)
        \\}
        \\fn make_cfg(): Config {
        \\    return Config {
        \\        state: .READY,
        \\        tag: None,
        \\        buf: undefined,
        \\    }
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: enum methods, Option/Result methods, anyopaque/anytype, and sibling drop-safety" {
    const testing = std.testing;

    const src =
        \\enum SoundClass {
        \\    ALARM,
        \\    SPEECH,
        \\    fn is_safety_critical(self): bool {
        \\        return self == .ALARM
        \\    }
        \\}
        \\fn use_all(sc: SoundClass, opt: ?u32, res: Result<u32, i32>, ctx: *anyopaque): u32 {
        \\    let _ = ctx
        \\    if sc.is_safety_critical() and opt.is_some() {
        \\        let msg: string = "alarm"
        \\        let _ = msg
        \\        return opt.unwrap()
        \\    } else {
        \\        let msg: string = "normal"
        \\        let _ = msg
        \\    }
        \\    if res.is_ok() {
        \\        return res.unwrap_or(0)
        \\    }
        \\    return opt.unwrap_or(1)
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: forward-referenced structs, primitive const aliases, and @intToPtr operand hint" {
    const testing = std.testing;

    const src =
        \\pub const AudioSample = i16
        \\pub const NULL_PTR: *void = @intToPtr(*void, 0)
        \\fn make_node(next: *Node): Node {
        \\    return Node { .sample = 0, .next = next }
        \\}
        \\struct Node {
        \\    sample: AudioSample,
        \\    next: *Node,
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: opaque @import/builtins, unknown namespace calls, and slice .ptr" {
    const testing = std.testing;

    const src =
        \\const std = @import("std")
        \\const basics = @import("basics")
        \\fn libc_like(buf: []u8, sz: u32, v: u32): *void {
        \\    let p: *u8 = buf.ptr
        \\    let _ = p
        \\    let swapped: u32 = @byteSwap(v)
        \\    let _ = swapped
        \\    if std.mem.eql(u8, buf, buf) {
        \\        return basics.malloc(sz)
        \\    }
        \\    return basics.malloc(0)
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}

test "type: nested struct type declarations and forward-referenced unions" {
    const testing = std.testing;

    const src =
        \\pub const DeviceTrigger = struct {
        \\    comparison: Comparison,
        \\    pub const Comparison = enum {
        \\        Equals,
        \\        GreaterThan,
        \\    };
        \\};
        \\pub const SensorTrigger = struct {
        \\    comparison: DeviceTrigger.Comparison,
        \\    payload: Payload,
        \\};
        \\pub const Payload = union {
        \\    num: u32,
        \\    flag: bool,
        \\};
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}


test "type: typed fn(x: T) R { ... } lambda-as-expression preserves param and return types" {
    const testing = std.testing;

    const src =
        \\fn test_lambda(x: f32): f32 {
        \\    const double = fn(v: f32) f32 {
        \\        return v + v
        \\    }
        \\    return double(x)
        \\}
    ;
    var lexer = Lexer.init(testing.allocator, src);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(testing.allocator);

    var parser = try Parser.init(testing.allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(testing.allocator);

    var checker = TypeChecker.init(testing.allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    try testing.expect(ok);
}
