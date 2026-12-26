const std = @import("std");
const ast = @import("ast");
const types = @import("types");
const traits = @import("traits");

/// Generic parameter definition
pub const GenericParam = struct {
    name: []const u8,
    bounds: []traits.TraitBound,
    default_type: ?types.Type,
    loc: ast.SourceLocation,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, loc: ast.SourceLocation) !*GenericParam {
        const param = try allocator.create(GenericParam);
        errdefer allocator.destroy(param);

        param.* = .{
            .name = name,
            .bounds = &[_]traits.TraitBound{},
            .default_type = null,
            .loc = loc,
            .allocator = allocator,
        };
        return param;
    }

    pub fn deinit(self: *GenericParam) void {
        for (self.bounds) |*bound| {
            bound.deinit();
        }
        if (self.bounds.len > 0) {
            self.allocator.free(self.bounds);
        }
        self.allocator.destroy(self);
    }

    pub fn addBound(self: *GenericParam, bound: traits.TraitBound) !void {
        const new_bounds = try self.allocator.alloc(traits.TraitBound, self.bounds.len + 1);
        if (self.bounds.len > 0) {
            @memcpy(new_bounds[0..self.bounds.len], self.bounds);
            self.allocator.free(self.bounds);
        }
        new_bounds[self.bounds.len] = bound;
        self.bounds = new_bounds;
    }
};

/// Generic function or struct declaration
pub const GenericDecl = struct {
    name: []const u8,
    params: []*GenericParam,
    where_clauses: []WhereClause,
    loc: ast.SourceLocation,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, loc: ast.SourceLocation) !*GenericDecl {
        const decl = try allocator.create(GenericDecl);
        errdefer allocator.destroy(decl);

        decl.* = .{
            .name = name,
            .params = &[_]*GenericParam{},
            .where_clauses = &[_]WhereClause{},
            .loc = loc,
            .allocator = allocator,
        };
        return decl;
    }

    pub fn deinit(self: *GenericDecl) void {
        for (self.params) |param| {
            param.deinit();
        }
        if (self.params.len > 0) {
            self.allocator.free(self.params);
        }

        for (self.where_clauses) |*clause| {
            clause.deinit();
        }
        if (self.where_clauses.len > 0) {
            self.allocator.free(self.where_clauses);
        }

        self.allocator.destroy(self);
    }

    pub fn addParam(self: *GenericDecl, param: *GenericParam) !void {
        const new_params = try self.allocator.alloc(*GenericParam, self.params.len + 1);
        if (self.params.len > 0) {
            @memcpy(new_params[0..self.params.len], self.params);
            self.allocator.free(self.params);
        }
        new_params[self.params.len] = param;
        self.params = new_params;
    }

    pub fn addWhereClause(self: *GenericDecl, clause: WhereClause) !void {
        const new_clauses = try self.allocator.alloc(WhereClause, self.where_clauses.len + 1);
        if (self.where_clauses.len > 0) {
            @memcpy(new_clauses[0..self.where_clauses.len], self.where_clauses);
            self.allocator.free(self.where_clauses);
        }
        new_clauses[self.where_clauses.len] = clause;
        self.where_clauses = new_clauses;
    }
};

/// Where clause for complex trait bounds
pub const WhereClause = struct {
    type_expr: types.Type,
    bounds: [][]const u8, // Trait names
    allocator: std.mem.Allocator,

    pub fn deinit(self: *WhereClause) void {
        if (self.bounds.len > 0) {
            self.allocator.free(self.bounds);
        }
    }
};

/// Concrete instantiation of a generic
pub const GenericInstantiation = struct {
    generic_name: []const u8,
    type_args: []types.Type,
    monomorphized: bool,
    loc: ast.SourceLocation,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, generic_name: []const u8, type_args: []const types.Type, loc: ast.SourceLocation) !*GenericInstantiation {
        const owned_args = if (type_args.len > 0) try allocator.dupe(types.Type, type_args) else &[_]types.Type{};
        errdefer if (owned_args.len > 0) allocator.free(owned_args);
        const inst = try allocator.create(GenericInstantiation);
        inst.* = .{
            .generic_name = generic_name,
            .type_args = owned_args,
            .monomorphized = false,
            .loc = loc,
            .allocator = allocator,
        };
        return inst;
    }

    pub fn deinit(self: *GenericInstantiation) void {
        if (self.type_args.len > 0) {
            self.allocator.free(self.type_args);
        }
        self.allocator.destroy(self);
    }

    /// Generate a unique deterministic name for this instantiation (for monomorphization).
    pub fn getMonomorphizedName(self: *GenericInstantiation) ![]const u8 {
        var name = std.ArrayList(u8).empty;
        errdefer name.deinit(self.allocator);
        try name.appendSlice(self.allocator, self.generic_name);
        try name.append(self.allocator, '_');

        for (self.type_args, 0..) |arg, i| {
            if (i > 0) try name.append(self.allocator, '_');
            try self.appendTypeName(&name, arg, 0);
        }

        return name.toOwnedSlice(self.allocator);
    }

    fn appendTypeName(self: *GenericInstantiation, out: *std.ArrayList(u8), typ: types.Type, depth: usize) !void {
        if (depth > 32) {
            try out.appendSlice(self.allocator, "rec");
            return;
        }
        switch (typ) {
            .Int => try out.appendSlice(self.allocator, "int"),
            .I8 => try out.appendSlice(self.allocator, "i8"),
            .I16 => try out.appendSlice(self.allocator, "i16"),
            .I32 => try out.appendSlice(self.allocator, "i32"),
            .I64 => try out.appendSlice(self.allocator, "i64"),
            .I128 => try out.appendSlice(self.allocator, "i128"),
            .U8 => try out.appendSlice(self.allocator, "u8"),
            .U16 => try out.appendSlice(self.allocator, "u16"),
            .U32 => try out.appendSlice(self.allocator, "u32"),
            .U64 => try out.appendSlice(self.allocator, "u64"),
            .U128 => try out.appendSlice(self.allocator, "u128"),
            .Float => try out.appendSlice(self.allocator, "float"),
            .F32 => try out.appendSlice(self.allocator, "f32"),
            .F64 => try out.appendSlice(self.allocator, "f64"),
            .Bool => try out.appendSlice(self.allocator, "bool"),
            .String => try out.appendSlice(self.allocator, "string"),
            .Void => try out.appendSlice(self.allocator, "void"),
            .Never => try out.appendSlice(self.allocator, "never"),
            .Unknown => try out.appendSlice(self.allocator, "unknown"),
            .TypeVar => |tv| {
                const piece = try std.fmt.allocPrint(self.allocator, "tv{d}", .{tv.id});
                defer self.allocator.free(piece);
                try out.appendSlice(self.allocator, piece);
            },
            .Struct => |st| {
                try out.appendSlice(self.allocator, "struct_");
                try out.appendSlice(self.allocator, st.name);
            },
            .Enum => |en| {
                try out.appendSlice(self.allocator, "enum_");
                try out.appendSlice(self.allocator, en.name);
            },
            .Generic => |gen| {
                try out.appendSlice(self.allocator, "gen_");
                try out.appendSlice(self.allocator, gen.name);
            },
            .Array => |arr| {
                try out.appendSlice(self.allocator, "arr_");
                try self.appendTypeName(out, arr.element_type.*, depth + 1);
            },
            .Map => |m| {
                try out.appendSlice(self.allocator, "map_");
                try self.appendTypeName(out, m.key_type.*, depth + 1);
                try out.append(self.allocator, '_');
                try self.appendTypeName(out, m.value_type.*, depth + 1);
            },
            .Optional => |inner| {
                try out.appendSlice(self.allocator, "opt_");
                try self.appendTypeName(out, inner.*, depth + 1);
            },
            .Reference => |inner| {
                try out.appendSlice(self.allocator, "ref_");
                try self.appendTypeName(out, inner.*, depth + 1);
            },
            .MutableReference => |inner| {
                try out.appendSlice(self.allocator, "mutref_");
                try self.appendTypeName(out, inner.*, depth + 1);
            },
            .Future => |inner| {
                try out.appendSlice(self.allocator, "fut_");
                try self.appendTypeName(out, inner.*, depth + 1);
            },
            .Result => |res| {
                try out.appendSlice(self.allocator, "res_");
                try self.appendTypeName(out, res.ok_type.*, depth + 1);
                try out.append(self.allocator, '_');
                try self.appendTypeName(out, res.err_type.*, depth + 1);
            },
            .Tuple => |tup| {
                try out.appendSlice(self.allocator, "tup");
                for (tup.element_types) |et| {
                    try out.append(self.allocator, '_');
                    try self.appendTypeName(out, et, depth + 1);
                }
            },
            .Function => |func| {
                try out.appendSlice(self.allocator, "fn");
                for (func.params) |p| {
                    try out.append(self.allocator, '_');
                    try self.appendTypeName(out, p, depth + 1);
                }
                try out.appendSlice(self.allocator, "_ret_");
                try self.appendTypeName(out, func.return_type.*, depth + 1);
            },
            else => {
                try out.appendSlice(self.allocator, @tagName(typ));
            },
        }
    }
};

/// Generic system managing monomorphization and constraint checking
pub const GenericSystem = struct {
    allocator: std.mem.Allocator,
    declarations: std.StringHashMap(*GenericDecl),
    instantiations: std.ArrayList(*GenericInstantiation),
    trait_system: *traits.TraitSystem,
    errors: std.ArrayList(GenericError),

    pub fn init(allocator: std.mem.Allocator, trait_system: *traits.TraitSystem) GenericSystem {
        return .{
            .allocator = allocator,
            .declarations = std.StringHashMap(*GenericDecl).init(allocator),
            .instantiations = .empty,
            .trait_system = trait_system,
            .errors = .empty,
        };
    }

    pub fn deinit(self: *GenericSystem) void {
        var decl_iter = self.declarations.iterator();
        while (decl_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.declarations.deinit();

        for (self.instantiations.items) |inst| {
            inst.deinit();
        }
        self.instantiations.deinit(self.allocator);

        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
    }

    /// Register a generic declaration
    pub fn registerGeneric(self: *GenericSystem, decl: *GenericDecl) !void {
        if (self.declarations.contains(decl.name)) {
            try self.addError(.{
                .kind = .DuplicateGeneric,
                .message = try std.fmt.allocPrint(self.allocator, "generic '{s}' is already defined", .{decl.name}),
                .loc = decl.loc,
            });
            return error.DuplicateGeneric;
        }
        try self.declarations.put(decl.name, decl);
    }

    /// Instantiate a generic with concrete types
    pub fn instantiate(self: *GenericSystem, generic_name: []const u8, type_args: []types.Type, loc: ast.SourceLocation) !*GenericInstantiation {
        const decl = self.declarations.get(generic_name) orelse {
            try self.addError(.{
                .kind = .UnknownGeneric,
                .message = try std.fmt.allocPrint(self.allocator, "generic '{s}' is not defined", .{generic_name}),
                .loc = loc,
            });
            return error.UnknownGeneric;
        };

        // Check parameter count
        if (type_args.len != decl.params.len) {
            try self.addError(.{
                .kind = .WrongNumberOfTypeArgs,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "expected {d} type arguments, got {d}",
                    .{ decl.params.len, type_args.len },
                ),
                .loc = loc,
            });
            return error.WrongNumberOfTypeArgs;
        }

        // Check trait bounds for each type argument
        for (decl.params, 0..) |param, i| {
            const type_arg = type_args[i];

            for (param.bounds) |*bound| {
                if (!try self.trait_system.checkTraitBounds(type_arg, &[_]traits.TraitBound{bound.*})) {
                    try self.addError(.{
                        .kind = .UnsatisfiedBound,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "type argument does not satisfy bounds for parameter '{s}'",
                            .{param.name},
                        ),
                        .loc = loc,
                    });
                    return error.UnsatisfiedBound;
                }
            }
        }

        // Check where clauses
        for (decl.where_clauses) |*clause| {
            // Substitute generic parameters with concrete types
            const concrete_type = try self.substituteType(clause.type_expr, decl.params, type_args);

            // Check if the substituted type satisfies the bounds
            for (clause.bounds) |trait_name| {
                if (!self.trait_system.implementsTrait(concrete_type, trait_name)) {
                    try self.addError(.{
                        .kind = .UnsatisfiedWhereClause,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "where clause not satisfied: type does not implement '{s}'",
                            .{trait_name},
                        ),
                        .loc = loc,
                    });
                    return error.UnsatisfiedWhereClause;
                }
            }
        }

        // Check if this instantiation already exists
        for (self.instantiations.items) |inst| {
            if (std.mem.eql(u8, inst.generic_name, generic_name) and
                self.typeArgsEqual(inst.type_args, type_args))
            {
                return inst; // Return existing instantiation
            }
        }

        // Create new instantiation (owns its cloned copy of `type_args`)
        const inst = try GenericInstantiation.init(self.allocator, generic_name, type_args, loc);
        errdefer inst.deinit();
        try self.instantiations.append(self.allocator, inst);

        return inst;
    }

    /// Monomorphize all generic instantiations
    pub fn monomorphizeAll(self: *GenericSystem) ![]MonomorphizedFunction {
        var result = std.ArrayList(MonomorphizedFunction).empty;
        errdefer {
            for (result.items) |m| self.allocator.free(m.name);
            result.deinit(self.allocator);
        }

        for (self.instantiations.items) |inst| {
            if (!inst.monomorphized) {
                const mono = try self.monomorphize(inst);
                errdefer self.allocator.free(mono.name);
                try result.append(self.allocator, mono);
                inst.monomorphized = true;
            }
        }

        return result.toOwnedSlice(self.allocator);
    }

    /// Monomorphize a single instantiation
    fn monomorphize(self: *GenericSystem, inst: *GenericInstantiation) !MonomorphizedFunction {
        _ = self;
        const name = try inst.getMonomorphizedName();

        return MonomorphizedFunction{
            .name = name,
            .original_generic = inst.generic_name,
            .type_args = inst.type_args,
            .loc = inst.loc,
        };
    }

    /// Substitute generic type parameters recursively with concrete types.
    /// Uses a caller-provided arena when nested allocations are required.
    fn substituteType(self: *GenericSystem, typ: types.Type, params: []*GenericParam, args: []types.Type) !types.Type {
        return self.substituteTypeDepth(typ, params, args, 0);
    }

    fn substituteTypeDepth(self: *GenericSystem, typ: types.Type, params: []*GenericParam, args: []types.Type, depth: usize) !types.Type {
        if (depth > 32) return typ;
        switch (typ) {
            .Generic => |gen| {
                for (params, 0..) |param, i| {
                    if (std.mem.eql(u8, param.name, gen.name)) {
                        return args[i];
                    }
                }
                return typ;
            },
            .Optional => |inner| {
                const sub = try self.substituteTypeDepth(inner.*, params, args, depth + 1);
                if (typesStructurallyEqual(sub, inner.*, 0)) return typ;
                const box = try self.allocator.create(types.Type);
                box.* = sub;
                return .{ .Optional = box };
            },
            .Reference => |inner| {
                const sub = try self.substituteTypeDepth(inner.*, params, args, depth + 1);
                if (typesStructurallyEqual(sub, inner.*, 0)) return typ;
                const box = try self.allocator.create(types.Type);
                box.* = sub;
                return .{ .Reference = box };
            },
            .MutableReference => |inner| {
                const sub = try self.substituteTypeDepth(inner.*, params, args, depth + 1);
                if (typesStructurallyEqual(sub, inner.*, 0)) return typ;
                const box = try self.allocator.create(types.Type);
                box.* = sub;
                return .{ .MutableReference = box };
            },
            .Array => |arr| {
                const sub = try self.substituteTypeDepth(arr.element_type.*, params, args, depth + 1);
                if (typesStructurallyEqual(sub, arr.element_type.*, 0)) return typ;
                const box = try self.allocator.create(types.Type);
                box.* = sub;
                return .{ .Array = .{ .element_type = box } };
            },
            else => return typ,
        }
    }

    /// Structural equality for `types.Type` (follows pointers & slice contents instead of raw pointer identity).
    pub fn typesStructurallyEqual(a: types.Type, b: types.Type, depth: usize) bool {
        if (depth > 32) return false;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool, .String, .Void, .Never, .Unknown => true,
            .TypeVar => |tv| tv.id == b.TypeVar.id,
            .Struct => |s| std.mem.eql(u8, s.name, b.Struct.name),
            .Enum => |e| std.mem.eql(u8, e.name, b.Enum.name),
            .Generic => |g| std.mem.eql(u8, g.name, b.Generic.name),
            .Array => |arr| typesStructurallyEqual(arr.element_type.*, b.Array.element_type.*, depth + 1),
            .Map => |m| typesStructurallyEqual(m.key_type.*, b.Map.key_type.*, depth + 1) and
                typesStructurallyEqual(m.value_type.*, b.Map.value_type.*, depth + 1),
            .Optional => |inner| typesStructurallyEqual(inner.*, b.Optional.*, depth + 1),
            .Reference => |inner| typesStructurallyEqual(inner.*, b.Reference.*, depth + 1),
            .MutableReference => |inner| typesStructurallyEqual(inner.*, b.MutableReference.*, depth + 1),
            .Future => |inner| typesStructurallyEqual(inner.*, b.Future.*, depth + 1),
            .Result => |r| typesStructurallyEqual(r.ok_type.*, b.Result.ok_type.*, depth + 1) and
                typesStructurallyEqual(r.err_type.*, b.Result.err_type.*, depth + 1),
            .Tuple => |t| blk: {
                if (t.element_types.len != b.Tuple.element_types.len) break :blk false;
                for (t.element_types, b.Tuple.element_types) |ea, eb| {
                    if (!typesStructurallyEqual(ea, eb, depth + 1)) break :blk false;
                }
                break :blk true;
            },
            .Function => |f| blk: {
                if (f.params.len != b.Function.params.len) break :blk false;
                for (f.params, b.Function.params) |pa, pb| {
                    if (!typesStructurallyEqual(pa, pb, depth + 1)) break :blk false;
                }
                break :blk typesStructurallyEqual(f.return_type.*, b.Function.return_type.*, depth + 1);
            },
            else => std.meta.eql(a, b),
        };
    }

    /// Check if two type argument lists are structurally equal
    fn typeArgsEqual(self: *GenericSystem, a: []types.Type, b: []types.Type) bool {
        _ = self;
        if (a.len != b.len) return false;

        for (a, 0..) |type_a, i| {
            const type_b = b[i];
            if (!typesStructurallyEqual(type_a, type_b, 0)) return false;
        }

        return true;
    }

    fn addError(self: *GenericSystem, err: GenericError) !void {
        try self.errors.append(self.allocator, err);
    }
};

/// Monomorphized (concrete) function from generic
pub const MonomorphizedFunction = struct {
    name: []const u8,
    original_generic: []const u8,
    type_args: []types.Type,
    loc: ast.SourceLocation,
};

/// Generic system errors
pub const GenericError = struct {
    kind: GenericErrorKind,
    message: []const u8,
    loc: ast.SourceLocation,
};

pub const GenericErrorKind = enum {
    DuplicateGeneric,
    UnknownGeneric,
    WrongNumberOfTypeArgs,
    UnsatisfiedBound,
    UnsatisfiedWhereClause,
    InvalidTypeArg,
    RecursiveInstantiation,
};

/// Higher-Kinded Types (HKT) support for advanced generics
pub const HigherKindedType = struct {
    name: []const u8,
    kind: TypeKind,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, kind: TypeKind) !*HigherKindedType {
        const hkt = try allocator.create(HigherKindedType);
        hkt.* = .{
            .name = name,
            .kind = kind,
            .allocator = allocator,
        };
        return hkt;
    }

    pub fn deinit(self: *HigherKindedType) void {
        self.allocator.destroy(self);
    }
};

/// Type kinds for HKT (like * -> * for container types)
pub const TypeKind = union(enum) {
    Star: void, // * (concrete type)
    Arrow: struct { // * -> *  (type constructor)
        from: *TypeKind,
        to: *TypeKind,
    },
};

/// Variance annotations for generics
pub const Variance = enum {
    Covariant, // +T (can substitute with subtypes)
    Contravariant, // -T (can substitute with supertypes)
    Invariant, // T (no substitution)
    Bivariant, // +/- T (can substitute either way)
};
