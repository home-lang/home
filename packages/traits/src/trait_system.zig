const std = @import("std");
const ast = @import("../ast/ast.zig");
const types = @import("../types/type_system.zig");

/// Trait definition - similar to Rust traits or TypeScript interfaces
pub const Trait = struct {
    name: []const u8,
    methods: []TraitMethod,
    associated_types: []AssociatedType,
    super_traits: [][]const u8, // Trait inheritance
    loc: ast.SourceLocation,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, loc: ast.SourceLocation) !*Trait {
        const trait = try allocator.create(Trait);
        errdefer allocator.destroy(trait);
        trait.* = .{
            .name = name,
            .methods = &[_]TraitMethod{},
            .associated_types = &[_]AssociatedType{},
            .super_traits = &[_][]const u8{},
            .loc = loc,
            .allocator = allocator,
        };
        return trait;
    }

    pub fn deinit(self: *Trait) void {
        for (self.methods) |*method| {
            method.deinit();
        }
        self.allocator.free(self.methods);
        for (self.associated_types) |assoc| {
            if (assoc.bounds.len > 0) self.allocator.free(assoc.bounds);
        }
        self.allocator.free(self.associated_types);
        self.allocator.free(self.super_traits);
        self.allocator.destroy(self);
    }
};

/// Method signature within a trait
pub const TraitMethod = struct {
    name: []const u8,
    params: []types.Type,
    return_type: types.Type,
    has_default_impl: bool,
    is_async: bool,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *TraitMethod) void {
        self.allocator.free(self.params);
    }
};

/// Associated type in a trait (like Rust's associated types)
pub const AssociatedType = struct {
    name: []const u8,
    bounds: [][]const u8, // Trait bounds
};

/// Trait implementation for a concrete type
pub const TraitImpl = struct {
    trait_name: []const u8,
    for_type: types.Type,
    methods: std.StringHashMap(TraitMethodImpl),
    associated_types: std.StringHashMap(types.Type),
    loc: ast.SourceLocation,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, trait_name: []const u8, for_type: types.Type, loc: ast.SourceLocation) TraitImpl {
        return .{
            .trait_name = trait_name,
            .for_type = for_type,
            .methods = std.StringHashMap(TraitMethodImpl).init(allocator),
            .associated_types = std.StringHashMap(types.Type).init(allocator),
            .loc = loc,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *TraitImpl) void {
        var method_iter = self.methods.iterator();
        while (method_iter.next()) |entry| {
            entry.value_ptr.deinit();
        }
        self.methods.deinit();
        self.associated_types.deinit();
    }
};

/// Concrete implementation of a trait method
pub const TraitMethodImpl = struct {
    name: []const u8,
    function_node: *ast.FunctionDecl,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *TraitMethodImpl) void {
        _ = self;
    }
};

/// Trait bound for generic types (e.g., T: Display + Clone)
pub const TraitBound = struct {
    type_param: []const u8,
    required_traits: [][]const u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, type_param: []const u8) TraitBound {
        return .{
            .type_param = type_param,
            .required_traits = &[_][]const u8{},
            .allocator = allocator,
        };
    }

    pub fn addTrait(self: *TraitBound, trait_name: []const u8) !void {
        const new_slice = try self.allocator.alloc([]const u8, self.required_traits.len + 1);
        @memcpy(new_slice[0..self.required_traits.len], self.required_traits);
        new_slice[self.required_traits.len] = trait_name;
        if (self.required_traits.len > 0) {
            self.allocator.free(self.required_traits);
        }
        self.required_traits = new_slice;
    }

    pub fn deinit(self: *TraitBound) void {
        if (self.required_traits.len > 0) {
            self.allocator.free(self.required_traits);
        }
    }
};

/// The trait system manages all traits and implementations
pub const TraitSystem = struct {
    allocator: std.mem.Allocator,
    traits: std.StringHashMap(*Trait),
    implementations: std.ArrayList(TraitImpl),
    builtin_traits: std.StringHashMap(BuiltinTraitInfo),
    errors: std.ArrayList(TraitError),

    pub fn init(allocator: std.mem.Allocator) TraitSystem {
        var system = TraitSystem{
            .allocator = allocator,
            .traits = std.StringHashMap(*Trait).init(allocator),
            .implementations = .empty,
            .builtin_traits = std.StringHashMap(BuiltinTraitInfo).init(allocator),
            .errors = .empty,
        };

        // Initialize built-in traits
        system.initBuiltinTraits() catch {};

        return system;
    }

    pub fn deinit(self: *TraitSystem) void {
        var trait_iter = self.traits.iterator();
        while (trait_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.traits.deinit();

        for (self.implementations.items) |*impl| {
            impl.deinit();
        }
        self.implementations.deinit(self.allocator);

        self.builtin_traits.deinit();
        for (self.errors.items) |err| {
            self.allocator.free(err.message);
        }
        self.errors.deinit(self.allocator);
    }

    /// Initialize built-in traits like Copy, Clone, Display, Debug
    fn initBuiltinTraits(self: *TraitSystem) !void {
        try self.builtin_traits.put("Copy", .{
            .name = "Copy",
            .auto_derive = true,
            .marker_trait = true,
        });

        try self.builtin_traits.put("Clone", .{
            .name = "Clone",
            .auto_derive = false,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Display", .{
            .name = "Display",
            .auto_derive = false,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Debug", .{
            .name = "Debug",
            .auto_derive = true,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Default", .{
            .name = "Default",
            .auto_derive = true,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Eq", .{
            .name = "Eq",
            .auto_derive = true,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Ord", .{
            .name = "Ord",
            .auto_derive = true,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Hash", .{
            .name = "Hash",
            .auto_derive = true,
            .marker_trait = false,
        });

        try self.builtin_traits.put("Send", .{
            .name = "Send",
            .auto_derive = true,
            .marker_trait = true,
        });

        try self.builtin_traits.put("Sync", .{
            .name = "Sync",
            .auto_derive = true,
            .marker_trait = true,
        });
    }

    /// Register a new trait definition
    pub fn registerTrait(self: *TraitSystem, trait: *Trait) !void {
        if (self.traits.contains(trait.name)) {
            try self.addError(.{
                .kind = .DuplicateTrait,
                .message = try std.fmt.allocPrint(self.allocator, "trait '{s}' is already defined", .{trait.name}),
                .loc = trait.loc,
            });
            return error.DuplicateTrait;
        }
        try self.traits.put(trait.name, trait);
    }

    /// Register a trait implementation
    pub fn registerImpl(self: *TraitSystem, impl: TraitImpl) !void {
        // Verify trait exists
        if (!self.traits.contains(impl.trait_name)) {
            try self.addError(.{
                .kind = .UnknownTrait,
                .message = try std.fmt.allocPrint(self.allocator, "trait '{s}' is not defined", .{impl.trait_name}),
                .loc = impl.loc,
            });
            return error.UnknownTrait;
        }

        // Check for duplicate implementations
        for (self.implementations.items) |*existing| {
            if (std.mem.eql(u8, existing.trait_name, impl.trait_name) and
                self.typesEqual(existing.for_type, impl.for_type))
            {
                try self.addError(.{
                    .kind = .DuplicateImpl,
                    .message = try std.fmt.allocPrint(self.allocator, "trait '{s}' is already implemented for this type", .{impl.trait_name}),
                    .loc = impl.loc,
                });
                return error.DuplicateImpl;
            }
        }

        try self.implementations.append(self.allocator, impl);
    }

    /// Check if `sub_trait` transitively extends `target_trait` with cycle detection.
    fn isSubTraitOf(self: *const TraitSystem, sub_trait: []const u8, target_trait: []const u8, visited: *[64][]const u8, visited_len: *usize) bool {
        if (std.mem.eql(u8, sub_trait, target_trait)) return true;
        for (visited[0..visited_len.*]) |v| {
            if (std.mem.eql(u8, v, sub_trait)) return false;
        }
        if (visited_len.* >= visited.len) return false;
        visited[visited_len.*] = sub_trait;
        visited_len.* += 1;

        if (self.traits.get(sub_trait)) |trait_def| {
            for (trait_def.super_traits) |super_name| {
                if (self.isSubTraitOf(super_name, target_trait, visited, visited_len)) {
                    return true;
                }
            }
        }
        return false;
    }

    /// Check if a type implements a trait.
    /// Also returns true if the type implements a sub-trait that transitively extends `trait_name`.
    pub fn implementsTrait(self: *TraitSystem, typ: types.Type, trait_name: []const u8) bool {
        // Check for explicit implementation
        for (self.implementations.items) |*impl| {
            if (std.mem.eql(u8, impl.trait_name, trait_name) and
                self.typesEqual(impl.for_type, typ))
            {
                return true;
            }
        }

        // Check for automatic trait implementation (like Copy for primitives).
        // Only return early on `true` so explicit sub-trait impls (e.g. `impl Ord for S`
        // implying `Eq`) still resolve through the super-trait check below.
        if (self.builtin_traits.get(trait_name)) |info| {
            if (info.auto_derive and self.canAutoDeriveBuiltin(typ, trait_name)) {
                return true;
            }
        }

        // Check if the type implements a sub-trait whose transitive super_traits include
        // the requested trait (e.g. Ord -> PartialOrd -> PartialEq) with cycle protection.
        for (self.implementations.items) |*impl| {
            if (self.typesEqual(impl.for_type, typ)) {
                var visited: [64][]const u8 = undefined;
                var visited_len: usize = 0;
                if (self.isSubTraitOf(impl.trait_name, trait_name, &visited, &visited_len)) {
                    return true;
                }
            }
        }

        return false;
    }

    /// Verify that a trait implementation satisfies super-traits, required methods,
    /// method signatures, and associated type bounds.
    pub fn verifyImpl(self: *TraitSystem, impl: *TraitImpl) !bool {
        const trait = self.traits.get(impl.trait_name) orelse return false;

        // Verify all direct super-traits are implemented for `impl.for_type`.
        for (trait.super_traits) |super_name| {
            if (!self.implementsTrait(impl.for_type, super_name)) {
                try self.addError(.{
                    .kind = .UnsatisfiedTraitBound,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "trait '{s}' requires super-trait '{s}' to be implemented",
                        .{ trait.name, super_name },
                    ),
                    .loc = impl.loc,
                });
                return false;
            }
        }

        // Check that all required methods are implemented and every implemented
        // method matches its trait method signature (arity & async-ness).
        for (trait.methods) |*method| {
            if (impl.methods.get(method.name)) |impl_method| {
                if (impl_method.function_node.params.len != method.params.len) {
                    try self.addError(.{
                        .kind = .InvalidTraitBound,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "method '{s}' in impl for trait '{s}' has {d} parameters, expected {d}",
                            .{ method.name, trait.name, impl_method.function_node.params.len, method.params.len },
                        ),
                        .loc = impl.loc,
                    });
                    return false;
                }
                if (impl_method.function_node.is_async != method.is_async) {
                    try self.addError(.{
                        .kind = .InvalidTraitBound,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "method '{s}' in impl for trait '{s}' has mismatched async qualifier",
                            .{ method.name, trait.name },
                        ),
                        .loc = impl.loc,
                    });
                    return false;
                }
            } else if (!method.has_default_impl) {
                try self.addError(.{
                    .kind = .MissingTraitMethod,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "missing required method '{s}' for trait '{s}'",
                        .{ method.name, trait.name },
                    ),
                    .loc = impl.loc,
                });
                return false;
            }
        }

        // Check that all associated types are provided and satisfy their trait bounds.
        for (trait.associated_types) |*assoc_type| {
            const concrete_ty = impl.associated_types.get(assoc_type.name) orelse {
                try self.addError(.{
                    .kind = .MissingAssociatedType,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "missing associated type '{s}' for trait '{s}'",
                        .{ assoc_type.name, trait.name },
                    ),
                    .loc = impl.loc,
                });
                return false;
            };
            for (assoc_type.bounds) |bound_trait| {
                if (!self.implementsTrait(concrete_ty, bound_trait)) {
                    try self.addError(.{
                        .kind = .UnsatisfiedTraitBound,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "associated type '{s}' for trait '{s}' does not implement bound '{s}'",
                            .{ assoc_type.name, trait.name, bound_trait },
                        ),
                        .loc = impl.loc,
                    });
                    return false;
                }
            }
        }

        return true;
    }

    /// Check if trait bounds are satisfied for a generic type
    pub fn checkTraitBounds(self: *TraitSystem, typ: types.Type, bounds: []TraitBound) !bool {
        for (bounds) |*bound| {
            for (bound.required_traits) |trait_name| {
                if (!self.implementsTrait(typ, trait_name)) {
                    try self.addError(.{
                        .kind = .UnsatisfiedTraitBound,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "type does not implement required trait '{s}'",
                            .{trait_name},
                        ),
                        .loc = ast.SourceLocation{ .line = 0, .column = 0 },
                    });
                    return false;
                }
            }
        }
        return true;
    }

    /// Find the implementation of a trait method for a given type.
    /// If not found in the direct trait, searches super traits recursively with cycle detection.
    pub fn findMethod(self: *TraitSystem, typ: types.Type, trait_name: []const u8, method_name: []const u8) ?*TraitMethodImpl {
        var visited: [64][]const u8 = undefined;
        var visited_len: usize = 0;
        return self.findMethodVisited(typ, trait_name, method_name, &visited, &visited_len);
    }

    fn findMethodVisited(
        self: *TraitSystem,
        typ: types.Type,
        trait_name: []const u8,
        method_name: []const u8,
        visited: *[64][]const u8,
        visited_len: *usize,
    ) ?*TraitMethodImpl {
        for (visited[0..visited_len.*]) |v| {
            if (std.mem.eql(u8, v, trait_name)) return null;
        }
        if (visited_len.* >= visited.len) return null;
        visited[visited_len.*] = trait_name;
        visited_len.* += 1;

        // Direct lookup in implementations of this trait
        for (self.implementations.items) |*impl| {
            if (std.mem.eql(u8, impl.trait_name, trait_name) and
                self.typesEqual(impl.for_type, typ))
            {
                if (impl.methods.getPtr(method_name)) |method| {
                    return method;
                }
            }
        }

        // Method not found — search super traits.
        if (self.traits.get(trait_name)) |trait_def| {
            for (trait_def.super_traits) |super_name| {
                if (self.findMethodVisited(typ, super_name, method_name, visited, visited_len)) |method| {
                    return method;
                }
            }
        }

        return null;
    }

    /// Check if a type can automatically derive a builtin trait
    fn canAutoDeriveBuiltin(self: *TraitSystem, typ: types.Type, trait_name: []const u8) bool {
        _ = self;

        if (std.mem.eql(u8, trait_name, "Send") or std.mem.eql(u8, trait_name, "Sync")) {
            return switch (typ) {
                .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool, .String, .Void, .Never => true,
                else => false,
            };
        }

        // Primitives (including all sized integer and float types) can derive Copy, Debug, Eq, Ord, Hash, Default
        switch (typ) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool => {
                return std.mem.eql(u8, trait_name, "Copy") or
                    std.mem.eql(u8, trait_name, "Debug") or
                    std.mem.eql(u8, trait_name, "Eq") or
                    std.mem.eql(u8, trait_name, "Ord") or
                    std.mem.eql(u8, trait_name, "Hash") or
                    std.mem.eql(u8, trait_name, "Default");
            },
            .String => {
                return std.mem.eql(u8, trait_name, "Debug") or
                    std.mem.eql(u8, trait_name, "Eq") or
                    std.mem.eql(u8, trait_name, "Hash");
            },
            else => return false,
        }
    }

    fn typesEqual(self: *TraitSystem, a: types.Type, b: types.Type) bool {
        return self.typesEqualDepth(a, b, 0);
    }

    fn typesEqualDepth(self: *TraitSystem, a: types.Type, b: types.Type, depth: usize) bool {
        if (depth > 32) return false;
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .Int, .I8, .I16, .I32, .I64, .I128, .U8, .U16, .U32, .U64, .U128, .Float, .F32, .F64, .Bool, .String, .Void, .Never, .Unknown => true,
            .TypeVar => |tv| tv.id == b.TypeVar.id,
            .Struct => |s| std.mem.eql(u8, s.name, b.Struct.name),
            .Enum => |e| std.mem.eql(u8, e.name, b.Enum.name),
            .Generic => |g| std.mem.eql(u8, g.name, b.Generic.name),
            .Array => |arr| self.typesEqualDepth(arr.element_type.*, b.Array.element_type.*, depth + 1),
            .Map => |m| self.typesEqualDepth(m.key_type.*, b.Map.key_type.*, depth + 1) and
                self.typesEqualDepth(m.value_type.*, b.Map.value_type.*, depth + 1),
            .Optional => |inner| self.typesEqualDepth(inner.*, b.Optional.*, depth + 1),
            .Reference => |inner| self.typesEqualDepth(inner.*, b.Reference.*, depth + 1),
            .MutableReference => |inner| self.typesEqualDepth(inner.*, b.MutableReference.*, depth + 1),
            .Future => |inner| self.typesEqualDepth(inner.*, b.Future.*, depth + 1),
            .Result => |r| self.typesEqualDepth(r.ok_type.*, b.Result.ok_type.*, depth + 1) and
                self.typesEqualDepth(r.err_type.*, b.Result.err_type.*, depth + 1),
            .Tuple => |t| blk: {
                if (t.element_types.len != b.Tuple.element_types.len) break :blk false;
                for (t.element_types, b.Tuple.element_types) |ea, eb| {
                    if (!self.typesEqualDepth(ea, eb, depth + 1)) break :blk false;
                }
                break :blk true;
            },
            .Function => |f| blk: {
                if (f.params.len != b.Function.params.len) break :blk false;
                for (f.params, b.Function.params) |pa, pb| {
                    if (!self.typesEqualDepth(pa, pb, depth + 1)) break :blk false;
                }
                break :blk self.typesEqualDepth(f.return_type.*, b.Function.return_type.*, depth + 1);
            },
            else => std.meta.eql(a, b),
        };
    }

    fn addError(self: *TraitSystem, err: TraitError) !void {
        try self.errors.append(self.allocator, err);
    }
};

/// Information about built-in traits
pub const BuiltinTraitInfo = struct {
    name: []const u8,
    auto_derive: bool,
    marker_trait: bool,
};

/// Errors related to traits
pub const TraitError = struct {
    kind: TraitErrorKind,
    message: []const u8,
    loc: ast.SourceLocation,
};

pub const TraitErrorKind = enum {
    DuplicateTrait,
    UnknownTrait,
    DuplicateImpl,
    MissingTraitMethod,
    MissingAssociatedType,
    UnsatisfiedTraitBound,
    InvalidTraitBound,
};
