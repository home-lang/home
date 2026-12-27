const std = @import("std");
const ast = @import("ast");
const traits_mod = @import("traits");
const TraitSystem = traits_mod.TraitSystem;

/// Trait type checker
/// Verifies trait implementations and bounds during type checking
pub const TraitChecker = struct {
    allocator: std.mem.Allocator,
    trait_system: *TraitSystem,
    errors: std.ArrayList(TraitError),

    pub fn init(allocator: std.mem.Allocator, trait_system: *TraitSystem) TraitChecker {
        return .{
            .allocator = allocator,
            .trait_system = trait_system,
            .errors = std.ArrayList(TraitError).empty,
        };
    }

    pub fn deinit(self: *TraitChecker) void {
        for (self.errors.items) |*err| {
            err.deinit(self.allocator);
        }
        self.errors.deinit(self.allocator);
    }

    /// Check a trait declaration for validity
    pub fn checkTraitDecl(self: *TraitChecker, trait_decl: *ast.TraitDecl) !void {
        // Verify super traits exist
        for (trait_decl.super_traits) |super_trait| {
            if (self.trait_system.traits.get(super_trait) == null) {
                try self.addError(.{
                    .kind = .UndefinedSuperTrait,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Super trait '{s}' is not defined",
                        .{super_trait},
                    ),
                    .location = trait_decl.node.loc,
                });
            }
        }

        // Check for circular trait inheritance
        try self.checkCircularInheritance(trait_decl.name, trait_decl.super_traits);

        // Verify method signatures are valid
        for (trait_decl.methods) |method| {
            try self.checkTraitMethod(trait_decl.name, method);
        }

        // Verify associated types
        for (trait_decl.associated_types) |assoc_type| {
            for (assoc_type.bounds) |bound| {
                if (self.trait_system.traits.get(bound) == null) {
                    try self.addError(.{
                        .kind = .UndefinedTrait,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "Trait bound '{s}' on associated type '{s}' is not defined",
                            .{ bound, assoc_type.name },
                        ),
                        .location = trait_decl.node.loc,
                    });
                }
            }
        }
    }

    /// Check an impl declaration for validity
    pub fn checkImplDecl(self: *TraitChecker, impl_decl: *ast.ImplDecl) !void {
        // If this is a trait impl, verify the trait exists
        if (impl_decl.trait_name) |trait_name| {
            const trait_def = self.trait_system.traits.get(trait_name) orelse {
                try self.addError(.{
                    .kind = .UndefinedTrait,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Trait '{s}' is not defined",
                        .{trait_name},
                    ),
                    .location = impl_decl.node.loc,
                });
                return;
            };

            // Verify all required methods are implemented
            try self.checkRequiredMethods(impl_decl, trait_def);

            // Verify method signatures match trait definition
            try self.checkMethodSignatures(impl_decl, trait_def);

            // Verify associated type bindings
            try self.checkAssociatedTypes(impl_decl, trait_def);

            // Check super trait requirements
            try self.checkSuperTraitRequirements(impl_decl, trait_def);
        }

        // Check where clause bounds
        if (impl_decl.where_clause) |where_clause| {
            try self.checkWhereClause(where_clause);
        }
    }

    /// Verify all required trait methods are implemented
    fn checkRequiredMethods(
        self: *TraitChecker,
        impl_decl: *ast.ImplDecl,
        trait_def: TraitSystem.TraitDef,
    ) !void {
        for (trait_def.methods) |trait_method| {
            if (!trait_method.is_required) continue;

            var found = false;
            for (impl_decl.methods) |impl_method| {
                if (std.mem.eql(u8, impl_method.name, trait_method.name)) {
                    found = true;
                    break;
                }
            }

            if (!found) {
                try self.addError(.{
                    .kind = .MissingRequiredMethod,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Missing required method '{s}' from trait '{s}'",
                        .{ trait_method.name, trait_def.name },
                    ),
                    .location = impl_decl.node.loc,
                });
            }
        }
    }

    /// Verify method signatures match trait definition
    fn checkMethodSignatures(
        self: *TraitChecker,
        impl_decl: *ast.ImplDecl,
        trait_def: TraitSystem.TraitDef,
    ) !void {
        const self_type_name = try self.typeExprToString(impl_decl.for_type);
        defer self.allocator.free(self_type_name);

        for (impl_decl.methods) |impl_method| {
            // Find corresponding trait method
            var trait_method: ?TraitSystem.TraitDef.MethodSignature = null;
            for (trait_def.methods) |tm| {
                if (std.mem.eql(u8, tm.name, impl_method.name)) {
                    trait_method = tm;
                    break;
                }
            }

            if (trait_method == null) {
                try self.addError(.{
                    .kind = .ExtraMethod,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Method '{s}' is not part of trait '{s}'",
                        .{ impl_method.name, trait_def.name },
                    ),
                    .location = impl_decl.node.loc,
                });
                continue;
            }

            // Verify parameter types, return type, and async qualifier match
            try self.verifyMethodSignature(impl_method, trait_method.?, trait_def.name, self_type_name);
        }
    }

    fn typeNameMatchesWithSelf(impl_type: []const u8, trait_type: []const u8, self_type_name: []const u8) bool {
        if (std.mem.eql(u8, impl_type, trait_type)) return true;
        if (std.mem.eql(u8, trait_type, "Self") and std.mem.eql(u8, impl_type, self_type_name)) return true;
        if (std.mem.eql(u8, impl_type, "Self") and std.mem.eql(u8, trait_type, self_type_name)) return true;
        if (std.mem.startsWith(u8, trait_type, "&mut ") and std.mem.startsWith(u8, impl_type, "&mut ")) {
            return typeNameMatchesWithSelf(impl_type[5..], trait_type[5..], self_type_name);
        }
        if (std.mem.startsWith(u8, trait_type, "&") and std.mem.startsWith(u8, impl_type, "&")) {
            return typeNameMatchesWithSelf(impl_type[1..], trait_type[1..], self_type_name);
        }
        return false;
    }

    /// Verify that implementation method signature matches trait method signature
    fn verifyMethodSignature(
        self: *TraitChecker,
        impl_method: *ast.FnDecl,
        trait_method: TraitSystem.TraitDef.MethodSignature,
        trait_name: []const u8,
        self_type_name: []const u8,
    ) !void {
        if (impl_method.is_async != trait_method.is_async) {
            try self.addError(.{
                .kind = .MethodSignatureMismatch,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Method '{s}' async qualifier mismatch in trait '{s}'",
                    .{ impl_method.name, trait_name },
                ),
                .location = impl_method.node.loc,
            });
        }

        // Check parameter count
        if (impl_method.params.len != trait_method.params.len) {
            try self.addError(.{
                .kind = .MethodSignatureMismatch,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Method '{s}' parameter count mismatch: trait expects {d}, impl has {d}",
                    .{ impl_method.name, trait_method.params.len, impl_method.params.len },
                ),
                .location = impl_method.node.loc,
            });
            return;
        }

        // Check each parameter type (substituting Self -> self_type_name)
        for (impl_method.params, trait_method.params) |impl_param, trait_param| {
            if (!typeNameMatchesWithSelf(impl_param.type_name, trait_param.type_name, self_type_name)) {
                try self.addError(.{
                    .kind = .MethodSignatureMismatch,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Method '{s}' parameter '{s}' type mismatch in trait '{s}': expected '{s}', found '{s}'",
                        .{ impl_method.name, impl_param.name, trait_name, trait_param.type_name, impl_param.type_name },
                    ),
                    .location = impl_method.node.loc,
                });
            }
        }

        // Check return type
        const impl_ret = impl_method.return_type orelse "void";
        const trait_ret = trait_method.return_type orelse "void";
        if (!typeNameMatchesWithSelf(impl_ret, trait_ret, self_type_name)) {
            try self.addError(.{
                .kind = .MethodSignatureMismatch,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Method '{s}' return type mismatch in trait '{s}': expected '{s}', found '{s}'",
                    .{ impl_method.name, trait_name, trait_ret, impl_ret },
                ),
                .location = impl_method.node.loc,
            });
        }
    }

    /// Verify associated type bindings
    fn checkAssociatedTypes(
        self: *TraitChecker,
        impl_decl: *ast.ImplDecl,
        trait_def: TraitSystem.TraitDef,
    ) !void {
        // Check that all required associated types are provided
        for (trait_def.associated_types) |assoc_type| {
            if (impl_decl.associated_type_bindings.get(assoc_type.name) == null) {
                try self.addError(.{
                    .kind = .MissingAssociatedType,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Missing associated type '{s}' in impl of trait '{s}'",
                        .{ assoc_type.name, trait_def.name },
                    ),
                    .location = impl_decl.node.loc,
                });
            }
        }

        // Check that provided associated types are valid
        var it = impl_decl.associated_type_bindings.iterator();
        while (it.next()) |entry| {
            var found = false;
            for (trait_def.associated_types) |assoc_type| {
                if (std.mem.eql(u8, assoc_type.name, entry.key_ptr.*)) {
                    found = true;
                    // Verify the type satisfies bounds
                    if (assoc_type.bounds.len > 0) {
                        try self.verifyTypeBounds(entry.value_ptr.*, assoc_type.bounds, trait_def.name);
                    }
                    break;
                }
            }

            if (!found) {
                try self.addError(.{
                    .kind = .ExtraAssociatedType,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Associated type '{s}' is not part of trait '{s}'",
                        .{ entry.key_ptr.*, trait_def.name },
                    ),
                    .location = impl_decl.node.loc,
                });
            }
        }
    }

    /// Check super trait requirements transitively across the trait hierarchy.
    fn checkSuperTraitRequirements(
        self: *TraitChecker,
        impl_decl: *ast.ImplDecl,
        trait_def: TraitSystem.TraitDef,
    ) !void {
        const type_name = try self.typeExprToString(impl_decl.for_type);
        defer self.allocator.free(type_name);

        var visited = std.StringHashMap(void).init(self.allocator);
        defer visited.deinit();
        try visited.put(trait_def.name, {});

        try self.checkSuperTraitRequirementsRec(type_name, trait_def.name, trait_def.super_traits, impl_decl.node.loc, &visited);
    }

    fn checkSuperTraitRequirementsRec(
        self: *TraitChecker,
        type_name: []const u8,
        root_trait_name: []const u8,
        super_traits: []const []const u8,
        loc: ast.SourceLocation,
        visited: *std.StringHashMap(void),
    ) !void {
        for (super_traits) |super_trait| {
            if (visited.contains(super_trait)) continue;
            try visited.put(super_trait, {});

            if (!self.trait_system.implementsTrait(type_name, super_trait)) {
                try self.addError(.{
                    .kind = .MissingSuperTraitImpl,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Type '{s}' must implement super trait '{s}' before implementing '{s}'",
                        .{ type_name, super_trait, root_trait_name },
                    ),
                    .location = loc,
                });
            }
            if (self.trait_system.traits.get(super_trait)) |super_def| {
                try self.checkSuperTraitRequirementsRec(type_name, root_trait_name, super_def.super_traits, loc, visited);
            }
        }
    }

    /// Verify that a type satisfies trait bounds
    fn verifyTypeBounds(
        self: *TraitChecker,
        type_expr: *ast.TypeExpr,
        bounds: []const []const u8,
        context: []const u8,
    ) !void {
        // Convert type expression to string for checking
        const type_name = try self.typeExprToString(type_expr);
        defer self.allocator.free(type_name);

        // Check each bound
        for (bounds) |bound_trait| {
            // Check if trait exists
            if (self.trait_system.traits.get(bound_trait) == null) {
                try self.addError(.{
                    .kind = .UndefinedTrait,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Trait bound '{s}' is not defined in context '{s}'",
                        .{ bound_trait, context },
                    ),
                    .location = .{ .line = 0, .column = 0 },
                });
                continue;
            }

            // Check if type implements the trait
            if (!self.trait_system.implementsTrait(type_name, bound_trait)) {
                try self.addError(.{
                    .kind = .TraitBoundNotSatisfied,
                    .message = try std.fmt.allocPrint(
                        self.allocator,
                        "Type '{s}' does not satisfy trait bound '{s}' in context '{s}'",
                        .{ type_name, bound_trait, context },
                    ),
                    .location = .{ .line = 0, .column = 0 },
                });
            }
        }
    }

    /// Check where clause bounds
    fn checkWhereClause(self: *TraitChecker, where_clause: *ast.WhereClause) !void {
        for (where_clause.bounds) |bound| {
            for (bound.trait_bounds) |trait_name| {
                if (self.trait_system.traits.get(trait_name) == null) {
                    try self.addError(.{
                        .kind = .UndefinedTrait,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "Trait '{s}' in where clause is not defined",
                            .{trait_name},
                        ),
                        .location = .{ .line = 0, .column = 0 },
                    });
                }
            }
        }
    }

    /// Check for circular trait inheritance
    fn checkCircularInheritance(
        self: *TraitChecker,
        trait_name: []const u8,
        super_traits: []const []const u8,
    ) !void {
        var visited = std.StringHashMap(void).init(self.allocator);
        defer visited.deinit();

        var completed = std.StringHashMap(void).init(self.allocator);
        defer completed.deinit();

        // Seed with the trait currently being checked so self-cycles and
        // cycles involving unregistered traits are detected immediately.
        try visited.put(trait_name, {});
        for (super_traits) |super_trait| {
            try self.checkCircularInheritanceHelper(super_trait, &visited, &completed);
        }
    }

    fn checkCircularInheritanceHelper(
        self: *TraitChecker,
        trait_name: []const u8,
        visited: *std.StringHashMap(void),
        completed: *std.StringHashMap(void),
    ) !void {
        if (completed.contains(trait_name)) return;
        if (visited.contains(trait_name)) {
            try self.addError(.{
                .kind = .CircularInheritance,
                .message = try std.fmt.allocPrint(
                    self.allocator,
                    "Circular trait inheritance detected involving '{s}'",
                    .{trait_name},
                ),
                .location = .{ .line = 0, .column = 0 },
            });
            return;
        }

        try visited.put(trait_name, {});
        defer _ = visited.remove(trait_name);

        if (self.trait_system.traits.get(trait_name)) |trait_def| {
            for (trait_def.super_traits) |super_trait| {
                try self.checkCircularInheritanceHelper(super_trait, visited, completed);
            }
        }

        try completed.put(trait_name, {});
    }

    /// Check a trait method for validity
    fn checkTraitMethod(
        self: *TraitChecker,
        trait_name: []const u8,
        method: ast.TraitMethod,
    ) !void {
        // Check parameter types exist
        for (method.params) |param| {
            if (param.type_expr) |type_expr| {
                try self.validateTypeExpr(type_expr, trait_name);
            }
        }

        // Check return type exists
        if (method.return_type) |return_type| {
            try self.validateTypeExpr(return_type, trait_name);
        }

        // Self type is always valid within trait methods
    }

    /// Validate that a type expression refers to valid types
    fn validateTypeExpr(
        self: *TraitChecker,
        type_expr: *ast.TypeExpr,
        context: []const u8,
    ) !void {
        switch (type_expr.*) {
            .Named => |name| {
                // Check if type is a primitive or a known type
                const primitives = [_][]const u8{
                    "i8", "i16", "i32", "i64", "i128",
                    "u8", "u16", "u32", "u64", "u128",
                    "f32", "f64", "bool", "char", "str",
                    "void", "never", "usize", "isize",
                };
                for (primitives) |prim| {
                    if (std.mem.eql(u8, name, prim)) return;
                }
                // Non-primitive types are assumed valid (checked elsewhere)
            },
            .SelfType => {
                // Self is always valid in trait context
            },
            .Generic => |gen| {
                // Recursively validate generic base
                try self.validateTypeExpr(gen.base, context);
                for (gen.args) |arg| {
                    try self.validateTypeExpr(arg, context);
                }
            },
            .Reference => |ref| {
                try self.validateTypeExpr(ref.inner, context);
            },
            .TraitObject => |obj| {
                // Verify trait exists
                if (self.trait_system.traits.get(obj.trait_name) == null) {
                    try self.addError(.{
                        .kind = .UndefinedTrait,
                        .message = try std.fmt.allocPrint(
                            self.allocator,
                            "Trait '{s}' in type expression is not defined (context: {s})",
                            .{ obj.trait_name, context },
                        ),
                        .location = .{ .line = 0, .column = 0 },
                    });
                }
            },
            else => {},
        }
    }

    /// Convert TypeExpr to string for error messages
    fn typeExprToString(self: *TraitChecker, type_expr: *ast.TypeExpr) ![]const u8 {
        return switch (type_expr.*) {
            .Named => |name| try self.allocator.dupe(u8, name),
            .SelfType => try self.allocator.dupe(u8, "Self"),
            .Generic => |gen| {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(self.allocator);
                const base = try self.typeExprToString(gen.base);
                defer self.allocator.free(base);
                try buf.appendSlice(self.allocator, base);
                try buf.append(self.allocator, '<');
                for (gen.args, 0..) |arg, idx| {
                    if (idx > 0) try buf.appendSlice(self.allocator, ", ");
                    const arg_str = try self.typeExprToString(arg);
                    defer self.allocator.free(arg_str);
                    try buf.appendSlice(self.allocator, arg_str);
                }
                try buf.append(self.allocator, '>');
                return try buf.toOwnedSlice(self.allocator);
            },
            .Reference => |ref| {
                const inner = try self.typeExprToString(ref.inner);
                defer self.allocator.free(inner);
                return try std.fmt.allocPrint(
                    self.allocator,
                    "&{s}{s}",
                    .{ if (ref.is_mut) "mut " else "", inner },
                );
            },
            .TraitObject => |obj| try std.fmt.allocPrint(
                self.allocator,
                "dyn {s}",
                .{obj.trait_name},
            ),
            else => try self.allocator.dupe(u8, "<unknown>"),
        };
    }

    fn addError(self: *TraitChecker, err: TraitError) !void {
        errdefer self.allocator.free(err.message);
        try self.errors.append(self.allocator, err);
    }

    pub fn hasErrors(self: *const TraitChecker) bool {
        return self.errors.items.len > 0;
    }

    pub fn getErrors(self: *const TraitChecker) []const TraitError {
        return self.errors.items;
    }
};

/// Trait checking error
pub const TraitError = struct {
    kind: ErrorKind,
    message: []const u8,
    location: ast.SourceLocation,

    pub const ErrorKind = enum {
        UndefinedTrait,
        UndefinedSuperTrait,
        MissingRequiredMethod,
        MissingAssociatedType,
        MissingSuperTraitImpl,
        ExtraMethod,
        ExtraAssociatedType,
        CircularInheritance,
        InvalidMethodSignature,
        MethodSignatureMismatch,
        TraitBoundNotSatisfied,
        InvalidTypeParameter,
    };

    pub fn deinit(self: *TraitError, allocator: std.mem.Allocator) void {
        allocator.free(self.message);
    }
};

/// Check if a type satisfies trait bounds
pub fn checkTraitBounds(
    trait_system: *TraitSystem,
    type_name: []const u8,
    bounds: []const []const u8,
) bool {
    return trait_system.checkBounds(type_name, bounds);
}

/// Resolve associated type from a trait implementation
pub fn resolveAssociatedType(
    trait_system: *TraitSystem,
    type_name: []const u8,
    trait_name: []const u8,
    assoc_type_name: []const u8,
) ?[]const u8 {
    const impl = trait_system.getImplementation(type_name, trait_name) orelse return null;
    return impl.associated_types.get(assoc_type_name);
}
