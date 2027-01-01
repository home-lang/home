//! Project the currently supported imported-class facts from their bound owners.
//! Export bindings and declaration coordinates are deliberately separate. This
//! is not checked-type transfer; complex member types and heritage still need
//! the source-owned semantic environment.

const std = @import("std");
const hir = @import("hir");
const driver = @import("ts_driver");
const resolver_mod = @import("ts_resolver");
const origins = @import("export_origins.zig");
const class_schema = @import("class_schema.zig");
const jsdoc_types = @import("jsdoc_types.zig");

pub const Source = class_schema.Source;
const Binding = struct { source: usize, name: []const u8 };
const BindingContext = struct {
    pub fn hash(_: BindingContext, key: Binding) u64 {
        return std.hash.Wyhash.hash(@intCast(key.source), key.name);
    }
    pub fn eql(_: BindingContext, a: Binding, b: Binding) bool {
        return a.source == b.source and std.mem.eql(u8, a.name, b.name);
    }
};
const Declaration = struct { source: usize, position: u32 };

pub fn free(gpa: std.mem.Allocator, classes: []const driver.ProgramExportedClass) void {
    for (classes) |class| freeClass(gpa, class);
    gpa.free(classes);
}

fn freeClass(gpa: std.mem.Allocator, class: driver.ProgramExportedClass) void {
    if (class.schema) |schema| @constCast(schema).deinit(gpa);
    gpa.free(class.type_parameter_names);
    gpa.free(class.members);
    gpa.free(class.static_members);
}

pub fn collect(gpa: std.mem.Allocator, resolver: *resolver_mod.Resolver, sources: []const Source) ![]const driver.ProgramExportedClass {
    var schemas = try class_schema.Collection.init(gpa, resolver, sources);
    defer schemas.deinit();
    var query = origins.Query.init(gpa, resolver);
    defer query.deinit();
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_path.deinit(gpa);
    var declarations: std.AutoHashMapUnmanaged(Declaration, hir.NodeId) = .empty;
    defer declarations.deinit(gpa);
    var pending: std.ArrayListUnmanaged(Binding) = .empty;
    defer pending.deinit(gpa);
    var visited: std.HashMapUnmanaged(Binding, void, BindingContext, 80) = .empty;
    defer visited.deinit(gpa);
    const importers = try gpa.alloc(std.ArrayListUnmanaged(usize), sources.len);
    @memset(importers, .empty);
    defer {
        for (importers) |*list| list.deinit(gpa);
        gpa.free(importers);
    }
    var out: std.ArrayListUnmanaged(driver.ProgramExportedClass) = .empty;
    errdefer {
        for (out.items) |class| freeClass(gpa, class);
        out.deinit(gpa);
    }
    for (sources, 0..) |source, index| {
        try query.borrow(source.path, source.compilation);
        try by_path.put(gpa, source.path, index);
        const c = source.compilation;
        for (c.hir.kinds.items, 0..) |kind, node| {
            if (kind != .class_decl and kind != .class_expr) continue;
            try declarations.put(gpa, .{ .source = index, .position = c.hir.spanOf(@intCast(node)).start }, @intCast(node));
            // The type is found at its first declaration, which can be an
            // interface the class merges with.
            const fragments = class_schema.Builder.classFragments(c, @intCast(node));
            if (fragments.len != 0)
                try declarations.put(gpa, .{ .source = index, .position = c.hir.spanOf(fragments[0]).start }, @intCast(node));
        }
    }
    for (sources, 0..) |source, index| {
        const c = source.compilation;
        if (c.root == 0 or c.hir.kindOf(c.root) != .block_stmt) continue;
        const statements = hir.blockStmts(&c.hir, c.root);
        try collectAmbient(gpa, &schemas, source, statements, &out);
        for (statements) |statement| {
            if (c.hir.kindOf(statement) != .export_decl) continue;
            const ex = hir.exportOf(&c.hir, statement);
            if (ex.is_default) try pending.append(gpa, .{ .source = index, .name = "default" });
            if (ex.decl != 0 and c.hir.kindOf(ex.decl) == .class_decl) {
                if (nodeName(c, hir.classOf(&c.hir, ex.decl).name)) |name|
                    if (!ex.is_default) try pending.append(gpa, .{ .source = index, .name = name });
            }
            for (hir.exportNamed(&c.hir, statement)) |spec_node| {
                const spec = hir.importSpecifierOf(&c.hir, spec_node);
                try pending.append(gpa, .{ .source = index, .name = c.interner.get(spec.local) });
            }
            if (!ex.is_namespace or c.interner.get(ex.namespace_alias).len != 0) continue;
            const specifier = c.interner.get(ex.module);
            if (specifier.len == 0) continue;
            const target = resolver.resolve(specifier, source.path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (by_path.get(target.path)) |target_index| try importers[target_index].append(gpa, index);
        }
    }
    var cursor: usize = 0;
    while (cursor < pending.items.len) : (cursor += 1) {
        const binding = pending.items[cursor];
        const entry = try visited.getOrPut(gpa, binding);
        if (entry.found_existing) continue;
        // Candidate propagation is independent of successful resolution: an
        // explicit non-class declaration may shadow a same-named star export.
        if (!std.mem.eql(u8, binding.name, "default")) {
            for (importers[binding.source].items) |index|
                try pending.append(gpa, .{ .source = index, .name = binding.name });
        }
        const resolved = try query.resolve(sources[binding.source].path, binding.name);
        if (!resolved.complete or resolved.ambiguous) continue;
        const origin = resolved.type orelse continue;
        const owner = by_path.get(origin.path) orelse continue;
        const node = declarations.get(.{ .source = owner, .position = origin.position }) orelse continue;
        var class = try classFacts(gpa, &schemas, sources[owner], node);
        errdefer freeClass(gpa, class);
        class.target_path = sources[binding.source].path;
        class.export_name = binding.name;
        class.is_default = std.mem.eql(u8, binding.name, "default");
        try out.append(gpa, class);
    }
    // `export = C` gives a module the static members of `C`.
    for (sources) |source| {
        const c = source.compilation;
        if (c.root == 0 or c.hir.kindOf(c.root) != .block_stmt) continue;
        for (hir.blockStmts(&c.hir, c.root)) |statement| {
            if (c.hir.kindOf(statement) != .export_decl) continue;
            const ex = hir.exportOf(&c.hir, statement);
            if (!ex.is_export_equals) continue;
            const name = nodeName(c, ex.decl) orelse break;
            const target = try query.resolveLocal(source.path, name);
            if (!target.complete or target.ambiguous) break;
            const origin = target.type orelse break;
            const owner = by_path.get(origin.path) orelse break;
            const node = declarations.get(.{ .source = owner, .position = origin.position }) orelse break;
            var class = try classFacts(gpa, &schemas, sources[owner], node);
            errdefer freeClass(gpa, class);
            class.target_path = source.path;
            class.export_name = driver.export_assignment_route;
            class.is_export_assignment_target = true;
            try out.append(gpa, class);
            break;
        }
    }
    // Use the same declaration-owned generic graph for local references.
    // Export visibility is separate metadata; adding a local declaration here
    // must not make it available through a module import or namespace value.
    var represented_classes: std.AutoHashMapUnmanaged(Declaration, void) = .empty;
    defer represented_classes.deinit(gpa);
    for (out.items) |class| {
        if (class.declaration_pos) |position| {
            if (by_path.get(class.declaration_path)) |owner| try represented_classes.put(gpa, .{ .source = owner, .position = position }, {});
        }
    }
    for (sources, 0..) |source, source_index| {
        const c = source.compilation;
        for (c.hir.kinds.items, 0..) |kind, index| {
            if (kind != .class_decl) continue;
            const node: hir.NodeId = @intCast(index);
            if (hir.classOf(&c.hir, node).type_params_len == 0 and !nestedInAmbientModule(c, node)) continue;
            const position = c.hir.spanOf(node).start;
            if (represented_classes.contains(.{ .source = source_index, .position = position })) continue;
            var class = try classFacts(gpa, &schemas, source, node);
            errdefer freeClass(gpa, class);
            class.local_only = true;
            if (nestedInAmbientModule(c, node)) class.static_schema_members = try schemas.staticMembers(source, node);
            try out.append(gpa, class);
        }
    }
    schemas.graph.inferred = schemas.builder.inferred;
    return out.toOwnedSlice(gpa);
}

fn nodeName(c: *const driver.Compilation, node: hir.NodeId) ?[]const u8 {
    if (node == 0) return null;
    return switch (c.hir.kindOf(node)) {
        .identifier => c.interner.get(hir.identifierOf(&c.hir, node).name),
        .literal_string => c.interner.get(hir.literalStringOf(&c.hir, node).value),
        else => null,
    };
}

fn unwrap(c: *const driver.Compilation, node: hir.NodeId) hir.NodeId {
    return if (c.hir.kindOf(node) == .export_decl) hir.exportOf(&c.hir, node).decl else node;
}

fn classFacts(gpa: std.mem.Allocator, schemas: *class_schema.Collection, source: Source, node: hir.NodeId) !driver.ProgramExportedClass {
    const c = source.compilation;
    const class = hir.classOf(&c.hir, node);
    var members: std.ArrayListUnmanaged(driver.ProgramExportedClassMember) = .empty;
    defer members.deinit(gpa);
    var statics: std.ArrayListUnmanaged(driver.ProgramExportedClassMember) = .empty;
    defer statics.deinit(gpa);
    var requires_schema_members = false;
    var has_jsdoc_static_field = false;
    for (hir.classMembers(&c.hir, node)) |member_node| {
        switch (c.hir.kindOf(member_node)) {
            .object_property => {
                const property = hir.objectPropertyOf(&c.hir, member_node);
                if (property.is_computed and c.hir.kindOf(property.key) != .literal_string) continue;
                const name = nodeName(c, property.key) orelse continue;
                const list = if (property.is_static) &statics else &members;
                if (jsdoc_types.isJavaScriptPath(source.path)) {
                    if (try jsdoc_types.declarationType(gpa, c, member_node)) |declared_type| {
                        defer declared_type.deinit(gpa);
                        if (declared_type.transferable()) {
                            if (property.is_static)
                                has_jsdoc_static_field = true
                            else
                                requires_schema_members = true;
                        }
                    }
                }
                try list.append(gpa, .{
                    .name = name,
                    .type_name = simpleTypeName(c, property.type_annotation, property.value),
                    .visibility = switch (property.visibility) {
                        .public => .public,
                        .private => .private,
                        .protected => .protected,
                    },
                });
            },
            .fn_decl, .fn_expr, .arrow_fn => {
                const function = hir.fnDeclOf(&c.hir, member_node);
                if (function.flags.is_constructor) {
                    for (hir.fnParams(&c.hir, member_node)) |param_node| {
                        const param = hir.parameterOf(&c.hir, param_node);
                        if (!param.flags.is_parameter_property) continue;
                        const param_name = nodeName(c, param.name) orelse continue;
                        if (hasMember(members.items, param_name)) continue;
                        try members.append(gpa, .{
                            .name = param_name,
                            .type_name = simpleTypeName(c, param.type_annotation, param.default_value),
                            .visibility = if (param.flags.is_private) .private else if (param.flags.is_protected) .protected else .public,
                        });
                    }
                    continue;
                }
                const name = nodeName(c, function.name) orelse continue;
                const list = if (function.flags.is_static) &statics else &members;
                if (function.flags.is_getter or function.flags.is_setter) {
                    // A getter and its setter are one property.
                    if (hasMember(list.items, name)) continue;
                } else if (class_schema.Builder.isOverloadImplementation(c, node, member_node)) continue;
                try list.append(gpa, .{
                    .name = name,
                    // Function signatures still require source-owned checked
                    // metadata; retain the legacy projection's explicit limit.
                    .type_name = "any",
                    .is_method = !function.flags.is_getter and !function.flags.is_setter,
                    .visibility = if (function.flags.is_private) .private else if (function.flags.is_protected) .protected else .public,
                });
            },
            // Only the schema can represent an index signature.
            .index_signature => requires_schema_members = true,
            else => {},
        }
    }
    if (jsdoc_types.isJavaScriptPath(source.path)) {
        for (hir.classMembers(&c.hir, node)) |member_node| {
            switch (c.hir.kindOf(member_node)) {
                .fn_decl, .fn_expr, .arrow_fn => {
                    const function = hir.fnDeclOf(&c.hir, member_node);
                    if (!function.flags.is_constructor) continue;
                    const fields = try jsdoc_types.constructorAssignedFields(gpa, c, member_node, &.{});
                    defer jsdoc_types.deinitAssignedFields(gpa, fields);
                    for (fields) |field| {
                        if (hasMember(members.items, field.name)) continue;
                        const primitive = field.type_expression.barePrimitive();
                        requires_schema_members = requires_schema_members or primitive == null;
                        // The legacy name-only projection cannot represent
                        // containers or unions. The exact source-owned schema carries
                        // those types; keep this fallback conservative.
                        const type_name = if (primitive) |value|
                            jsdoc_types.typeName(value)
                        else
                            "any";
                        try members.append(gpa, .{ .name = field.name, .type_name = type_name });
                    }
                },
                else => {},
            }
        }
    }
    for (class_schema.Builder.classFragments(c, node)) |fragment| {
        if (c.hir.kindOf(fragment) != .interface_decl) continue;
        // Only the schema knows the interface's bases and exact types.
        requires_schema_members = true;
        for (hir.interfaceMembers(&c.hir, fragment)) |member_node| {
            if (c.hir.kindOf(member_node) != .interface_member) continue;
            const member = hir.interfaceMemberOf(&c.hir, member_node);
            const member_name = c.interner.get(member.name);
            // Same-named methods are overloads; any other repeat is the same property.
            if (member.name == 0 or (!member.is_method and hasMember(members.items, member_name))) continue;
            try members.append(gpa, .{ .name = member_name, .type_name = simpleTypeName(c, member.type_node, 0), .is_method = member.is_method });
        }
    }
    const name = nodeName(c, class.name) orelse "default";
    const parent = c.hir.parentOf(node);
    const container = if (parent != 0 and c.hir.kindOf(parent) == .export_decl) c.hir.parentOf(parent) else parent;
    const siblings = if (container != 0 and c.hir.kindOf(container) == .namespace_decl)
        hir.namespaceBody(&c.hir, container)
    else if (c.root != 0 and c.hir.kindOf(c.root) == .block_stmt)
        hir.blockStmts(&c.hir, c.root)
    else
        &.{};
    try namespaceStatics(gpa, c, siblings, name, &statics);
    const source_schema = try schemas.collect(source, node);
    errdefer @constCast(source_schema).deinit(gpa);
    const static_schema_members = if (has_jsdoc_static_field)
        (try schemas.staticMembers(source, node)) orelse try schemas.staticJSDocFieldMembers(source, node)
    else
        null;
    const owned_params = try gpa.alloc([]const u8, source_schema.declaration.parameters.len);
    errdefer gpa.free(owned_params);
    for (source_schema.declaration.parameters, owned_params) |parameter, *out_name| out_name.* = parameter.name;
    const owned_members = try members.toOwnedSlice(gpa);
    errdefer gpa.free(owned_members);
    const owned_statics = try statics.toOwnedSlice(gpa);
    errdefer gpa.free(owned_statics);
    return .{
        .target_path = source.path,
        .declaration_path = source.path,
        .declaration_pos = c.hir.spanOf(node).start,
        .class_name = name,
        .type_parameter_names = owned_params,
        // Every exported class can supply exact member contracts to an
        // importer. Keeping schemas only for generic/derived classes made a
        // plain class fall back to name-only `any` methods, so callbacks lost
        // their contextual parameter types across an otherwise ordinary
        // module boundary.
        .schema = source_schema,
        .static_schema_members = static_schema_members,
        .static_projection_members = try schemas.staticMemberProjection(source, node),
        .schema_member_projection_only = owned_params.len == 0 and class.extends == 0 and !requires_schema_members,
        .members = owned_members,
        .static_members = owned_statics,
    };
}

fn hasMember(members: []const driver.ProgramExportedClassMember, name: []const u8) bool {
    for (members) |member| if (std.mem.eql(u8, member.name, name)) return true;
    return false;
}

fn simpleTypeName(c: *const driver.Compilation, annotation: hir.NodeId, initializer: hir.NodeId) []const u8 {
    if (annotation != 0 and c.hir.kindOf(annotation) == .type_ref) return c.interner.get(hir.typeRefOf(&c.hir, annotation).name);
    if (initializer != 0) return switch (c.hir.kindOf(initializer)) {
        .literal_string, .template_literal => "string",
        .literal_number => "number",
        .literal_bool => "boolean",
        .literal_null => "null",
        else => "any",
    };
    return "any";
}

fn namespaceStatics(gpa: std.mem.Allocator, c: *const driver.Compilation, statements: []const hir.NodeId, class_name: []const u8, out: *std.ArrayListUnmanaged(driver.ProgramExportedClassMember)) !void {
    for (statements) |statement| {
        const node = unwrap(c, statement);
        if (node == 0 or c.hir.kindOf(node) != .namespace_decl) continue;
        const namespace = hir.namespaceOf(&c.hir, node);
        if (namespace.is_string_named) continue;
        const name = nodeName(c, namespace.name) orelse continue;
        if (!std.mem.eql(u8, name, class_name)) continue;
        const body = hir.namespaceBody(&c.hir, node);
        const implicit_exports = (namespace.is_ambient or c.is_declaration_file) and !hasExplicitExports(c, body);
        for (body) |child| {
            if (!implicit_exports and c.hir.kindOf(child) != .export_decl) continue;
            const declaration = unwrap(c, child);
            if (declaration == 0) continue;
            switch (c.hir.kindOf(declaration)) {
                .var_decl, .let_decl, .const_decl => {
                    const variable = hir.varDeclOf(&c.hir, declaration);
                    const member_name = nodeName(c, variable.name) orelse continue;
                    try out.append(gpa, .{ .name = member_name, .type_name = simpleTypeName(c, variable.type_annotation, variable.init) });
                },
                else => {},
            }
        }
    }
}

fn hasExplicitExports(c: *const driver.Compilation, statements: []const hir.NodeId) bool {
    for (statements) |statement| if (c.hir.kindOf(statement) == .export_decl) return true;
    return false;
}

fn nestedInAmbientModule(c: *const driver.Compilation, node: hir.NodeId) bool {
    var parent = c.hir.parentOf(node);
    var nested = false;
    while (parent != 0) : (parent = c.hir.parentOf(parent)) {
        if (c.hir.kindOf(parent) != .namespace_decl) continue;
        const namespace = hir.namespaceOf(&c.hir, parent);
        if (namespace.is_string_named) return nested and (namespace.is_ambient or c.is_declaration_file);
        nested = true;
    }
    return false;
}

fn collectAmbient(gpa: std.mem.Allocator, schemas: *class_schema.Collection, source: Source, statements: []const hir.NodeId, out: *std.ArrayListUnmanaged(driver.ProgramExportedClass)) !void {
    const c = source.compilation;
    for (statements) |statement| {
        const node = unwrap(c, statement);
        if (node == 0 or c.hir.kindOf(node) != .namespace_decl) continue;
        const namespace = hir.namespaceOf(&c.hir, node);
        const module_name = namespace.name;
        if (!namespace.is_string_named) continue;
        const specifier = nodeName(c, module_name) orelse continue;
        if (std.mem.startsWith(u8, specifier, ".")) continue;
        const body = hir.namespaceBody(&c.hir, node);
        const explicit_exports = hasExplicitExports(c, body);
        var assignment: ?[]const u8 = null;
        for (body) |child| {
            if (c.hir.kindOf(child) != .export_decl) continue;
            const ex = hir.exportOf(&c.hir, child);
            if (ex.is_export_equals) assignment = nodeName(c, ex.decl);
        }
        for (body) |child| {
            const declaration = unwrap(c, child);
            if (declaration == 0 or c.hir.kindOf(declaration) != .class_decl) continue;
            if (explicit_exports and c.hir.kindOf(child) != .export_decl) {
                const name = nodeName(c, hir.classOf(&c.hir, declaration).name) orelse continue;
                if (assignment == null or !std.mem.eql(u8, assignment.?, name)) continue;
            }
            var class = try classFacts(gpa, schemas, source, declaration);
            errdefer freeClass(gpa, class);
            class.ambient_module_name = specifier;
            class.is_export_assignment_target = if (assignment) |name| std.mem.eql(u8, name, class.class_name) else false;
            try out.append(gpa, class);
        }
    }
}
