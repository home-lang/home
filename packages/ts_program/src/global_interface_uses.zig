//! The global interfaces a file meets through its imports.
//!
//! A file receives the program's type for each global name it spells out. A
//! class it imports can mention others: `box: HTMLDivElement` is read by a
//! file that never writes that name. Without a binding the importer would
//! rebuild the interface from its description, as a second, unequal type.

const std = @import("std");
const ts_driver = @import("ts_driver");
const schema = ts_driver.ProgramClassSchema;

pub const GlobalInterfaceUses = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    /// What each file publishes, by its path.
    roots: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(*const schema.Declaration)) = .empty,
    /// Filled as importers ask, by when the files they import are checked and
    /// the types those left to inference are known. Whoever asks earlier must
    /// `forget` the answers.
    uses: std.AutoHashMapUnmanaged(*const schema.Declaration, Uses) = .empty,
    /// Declarations whose transitive closure is known to reference zero global
    /// interface names and zero global value names.
    empty_transitive: std.AutoHashMapUnmanaged(*const schema.Declaration, void) = .empty,

    const Uses = struct {
        names: []const []const u8,
        values: []const []const u8,
        declarations: []const *const schema.Declaration,
    };

    pub const Names = std.StringArrayHashMapUnmanaged(void);

    pub fn init(gpa: std.mem.Allocator, options: *const ts_driver.CompileOptions) !GlobalInterfaceUses {
        var self: GlobalInterfaceUses = .{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer self.deinit();
        for (options.program_exported_classes) |class| {
            if (class.schema) |class_schema| try self.addRoot(class.target_path, class_schema.declaration);
        }
        for (options.program_exported_values) |value| {
            if (value.declaration) |declaration| try self.addRoot(value.target_path, declaration);
        }
        for (options.program_exported_types) |exported| try self.addRoot(exported.target_path, exported.declaration);
        return self;
    }

    pub fn deinit(self: *GlobalInterfaceUses) void {
        self.arena.deinit();
    }

    /// Drop the answers so far, once more types are known.
    pub fn forget(self: *GlobalInterfaceUses) void {
        self.uses.clearRetainingCapacity();
        self.empty_transitive.clearRetainingCapacity();
    }

    fn addRoot(self: *GlobalInterfaceUses, path: []const u8, declaration: *const schema.Declaration) !void {
        const arena = self.arena.allocator();
        const entry = try self.roots.getOrPut(arena, path);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, declaration);
    }

    /// Add the names that the declarations published at `path` lead to.
    /// `values` are those of variables, read with `typeof`.
    /// `visited` is shared between the imports of one file.
    pub fn collect(
        self: *GlobalInterfaceUses,
        path: []const u8,
        visited: *std.AutoHashMapUnmanaged(*const schema.Declaration, void),
        names: *Names,
        values: *Names,
    ) !void {
        const roots = self.roots.get(path) orelse return;
        var found_none = true;
        var pending: std.ArrayListUnmanaged(*const schema.Declaration) = .empty;
        defer pending.deinit(self.gpa);
        var newly_visited: std.AutoArrayHashMapUnmanaged(*const schema.Declaration, void) = .empty;
        defer newly_visited.deinit(self.gpa);
        for (roots.items) |declaration| {
            if (!self.empty_transitive.contains(declaration)) {
                try pending.append(self.gpa, declaration);
            }
        }
        if (pending.items.len == 0) return;
        while (pending.pop()) |declaration| {
            if (self.empty_transitive.contains(declaration)) continue;
            if ((try visited.getOrPut(self.gpa, declaration)).found_existing) {
                // Seen through another import, whose names are already added.
                if (!newly_visited.contains(declaration)) found_none = false;
                continue;
            }
            try newly_visited.put(self.gpa, declaration, {});
            const found = try self.usesOf(declaration);
            if (found.names.len != 0 or found.values.len != 0) found_none = false;
            for (found.names) |name| try names.put(self.gpa, name, {});
            for (found.values) |name| try values.put(self.gpa, name, {});
            for (found.declarations) |dep| {
                if (!self.empty_transitive.contains(dep)) {
                    try pending.append(self.gpa, dep);
                }
            }
        }
        if (found_none) {
            const arena = self.arena.allocator();
            for (newly_visited.keys()) |declaration| {
                try self.empty_transitive.put(arena, declaration, {});
            }
        }
    }

    fn usesOf(self: *GlobalInterfaceUses, declaration: *const schema.Declaration) !Uses {
        if (self.uses.get(declaration)) |known| return known;
        var walk: Walk = .{ .gpa = self.gpa };
        defer walk.deinit();
        try walk.optional(declaration.body);
        try walk.optional(declaration.interface_own_body);
        try walk.optional(declaration.constructors);
        try walk.parameters(declaration.parameters);
        while (walk.pending.pop()) |expression| {
            if ((try walk.visited.getOrPut(self.gpa, expression)).found_existing) continue;
            try walk.expression(expression);
        }
        const arena = self.arena.allocator();
        const result: Uses = .{
            .names = try arena.dupe([]const u8, walk.names.keys()),
            .values = try arena.dupe([]const u8, walk.values.keys()),
            .declarations = try arena.dupe(*const schema.Declaration, walk.declarations.keys()),
        };
        try self.uses.put(arena, declaration, result);
        return result;
    }
};

/// One declaration's own expressions, up to the declarations they refer to.
const Walk = struct {
    gpa: std.mem.Allocator,
    pending: std.ArrayListUnmanaged(*const schema.Expression) = .empty,
    visited: std.AutoHashMapUnmanaged(*const schema.Expression, void) = .empty,
    names: GlobalInterfaceUses.Names = .empty,
    values: GlobalInterfaceUses.Names = .empty,
    declarations: std.AutoArrayHashMapUnmanaged(*const schema.Declaration, void) = .empty,

    fn deinit(self: *Walk) void {
        self.pending.deinit(self.gpa);
        self.visited.deinit(self.gpa);
        self.names.deinit(self.gpa);
        self.values.deinit(self.gpa);
        self.declarations.deinit(self.gpa);
    }

    fn add(self: *Walk, expression_: *const schema.Expression) !void {
        try self.pending.append(self.gpa, expression_);
    }

    fn optional(self: *Walk, value: ?*const schema.Expression) !void {
        if (value) |present| try self.add(present);
    }

    fn parameters(self: *Walk, values: []const schema.Parameter) !void {
        for (values) |parameter| {
            try self.optional(parameter.constraint);
            try self.optional(parameter.default);
        }
    }

    fn members(self: *Walk, values: []const schema.Member) !void {
        for (values) |member| {
            try self.optional(member.key);
            try self.add(member.type);
            try self.optional(member.write_type);
        }
    }

    fn reference(self: *Walk, declaration: *const schema.Declaration) !void {
        // The program's type stands in for a global interface as a whole. Its
        // members come with it.
        if (declaration.is_global) {
            try self.global(declaration.name);
        } else try self.declarations.put(self.gpa, declaration, {});
    }

    fn global(self: *Walk, name: []const u8) !void {
        // The checker builds `Map`, `Promise` and the like itself.
        for (schema.builtin_generic_type_names) |known| if (std.mem.eql(u8, known, name)) return;
        try self.names.put(self.gpa, name, {});
    }

    fn expression(self: *Walk, value: *const schema.Expression) !void {
        switch (value.*) {
            .builtin_object => |name| try self.global(name),
            .primitive, .opaque_leaf, .parameter, .string, .number, .bigint, .boolean, .unique_symbol, .polymorphic_this, .unsupported => {},
            .builtin_reference => |builtin| {
                try self.global(builtin.name);
                try self.pending.appendSlice(self.gpa, builtin.arguments);
            },
            .array, .readonly_array, .keyof, .this_type => |element| try self.add(element),
            .object => |own| try self.members(own),
            .class_value => |class| try self.members(class.members),
            .indexed_object => |object| {
                try self.members(object.members);
                for (object.indices) |index| {
                    try self.add(index.key);
                    try self.add(index.value);
                }
            },
            .record => |record| {
                try self.add(record.key);
                try self.add(record.value);
            },
            .utility => |utility| {
                try self.add(utility.source);
                try self.optional(utility.keys);
            },
            .tuple, .readonly_tuple => |elements| for (elements) |element| try self.add(element.type),
            .union_type, .intersection => |parts| try self.pending.appendSlice(self.gpa, parts),
            .function => |function| {
                try self.parameters(function.type_parameters);
                for (function.parameters) |parameter| try self.add(parameter.type);
                try self.add(function.result);
                try self.optional(function.this_type);
                if (function.predicate) |predicate| try self.add(predicate.target);
            },
            .reference, .inherited_constructors => |target| {
                try self.reference(target.declaration);
                try self.pending.appendSlice(self.gpa, target.arguments);
            },
            .typeof_class => |declaration| try self.reference(declaration),
            .global_value => |name| try self.values.put(self.gpa, name, {}),
            .indexed_access => |indexed| {
                try self.add(indexed.object);
                try self.add(indexed.index);
            },
            .conditional => |conditional| {
                try self.add(conditional.check);
                try self.add(conditional.extends_type);
                try self.add(conditional.true_branch);
                try self.add(conditional.false_branch);
            },
            .mapped => |mapped| {
                try self.add(mapped.constraint);
                try self.add(mapped.template);
            },
            .infer => |parameter| try self.optional(parameter.constraint),
        }
    }
};
