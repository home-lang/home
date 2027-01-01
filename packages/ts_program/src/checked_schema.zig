//! Project a checked owner type into the source-owned program schema.
//!
//! Unlike the declaration/HIR projector, this starts from the checker's final
//! TypeId. Inferred fields, reassignment unions and literal widening therefore
//! come from checked semantics rather than source-expression guesses.

const std = @import("std");
const hir = @import("hir");
const driver = @import("ts_driver");
const jsdoc_types = @import("jsdoc_types.zig");

const schema = driver.ProgramClassSchema;
/// Names the checker gives to shapes of its own that a program without
/// library files has no declaration for.
const modelled_only_names = std.StaticStringMap(void).initComptime(.{
    .{"Function"}, .{"Object"}, .{"String"}, .{"Symbol"}, .{"IArguments"}, .{"Window & typeof globalThis"},
});

const builtin_object_type_name_set = blk: {
    var entries: [schema.builtin_object_type_names.len]struct { []const u8 } = undefined;
    for (schema.builtin_object_type_names, 0..) |name, i| entries[i] = .{name};
    break :blk std.StaticStringMap(void).initComptime(entries);
};
const TypeId = driver.TypeId;
const Primitive = driver.Primitive;

/// Lower one final checked owner type into a caller-owned schema arena.
/// Unlike the HIR projector, this retains inferred parameter and return
/// types even when a JavaScript function has only a partial JSDoc signature.
pub fn lowerTypeInArena(
    arena: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    typ: TypeId,
    declared: ?*const Declared,
) !*const schema.Expression {
    var builder: Builder = .{
        .arena = arena,
        .path = path,
        .compilation = compilation,
        .declared = declared,
    };
    return builder.lower(typ);
}

/// Project the public call signatures of an owner-checked overload set.
/// The implementation signature is deliberately excluded: it checks the
/// JavaScript body but is not a callable overload in an importing module.
pub fn lowerVisibleOverloadsInArena(
    arena: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    signatures: []const TypeId,
    declared: ?*const Declared,
) !*const schema.Expression {
    if (signatures.len == 0) {
        var builder: Builder = .{ .arena = arena, .path = path, .compilation = compilation };
        return builder.unsupported();
    }
    if (signatures.len == 1) return lowerVisibleSignatureInArena(arena, path, compilation, signatures[0], declared);
    const members = try arena.alloc(*const schema.Expression, signatures.len);
    for (signatures, members) |signature, *member| {
        member.* = try lowerVisibleSignatureInArena(arena, path, compilation, signature, declared);
    }
    const expression = try arena.create(schema.Expression);
    expression.* = .{ .intersection = members };
    return expression;
}

/// Where a declaration starts, which identifies it across the program.
pub const DeclarationPlace = struct {
    path: []const u8,
    position: u32,

    pub const Context = struct {
        pub fn hash(_: Context, place: DeclarationPlace) u64 {
            return std.hash.Wyhash.hash(place.position, place.path);
        }
        pub fn eql(_: Context, a: DeclarationPlace, b: DeclarationPlace) bool {
            return a.position == b.position and std.mem.eql(u8, a.path, b.path);
        }
    };
};
pub const DeclarationIndex = std.HashMapUnmanaged(DeclarationPlace, *const schema.Declaration, DeclarationPlace.Context, 80);

/// What one file's checked types can refer to.
pub const Declared = struct {
    /// Every type and class the program publishes.
    index: *const DeclarationIndex,
    /// This file's interfaces and aliases inside namespaces, by type. The
    /// checker does not record a name for them.
    namespaced: std.AutoHashMapUnmanaged(TypeId, hir.NodeId) = .empty,
};

/// The place in the checker's `decl:<length>:<path>:<position>`.
fn placeOfOrigin(origin: []const u8) ?DeclarationPlace {
    const prefix = "decl:";
    if (!std.mem.startsWith(u8, origin, prefix)) return null;
    const length_end = std.mem.indexOfScalarPos(u8, origin, prefix.len, ':') orelse return null;
    const length = std.fmt.parseInt(usize, origin[prefix.len..length_end], 10) catch return null;
    const path_end = length_end + 1 + length;
    if (path_end >= origin.len or origin[path_end] != ':') return null;
    return .{
        .path = origin[length_end + 1 .. path_end],
        .position = std.fmt.parseInt(u32, origin[path_end + 1 ..], 10) catch return null,
    };
}

fn lowerVisibleSignatureInArena(
    arena: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    signature: TypeId,
    declared: ?*const Declared,
) !*const schema.Expression {
    var builder: Builder = .{ .arena = arena, .path = path, .compilation = compilation, .declared = declared };
    const source_parameters = compilation.checked_types.generic_signature_params.get(signature) orelse return builder.lower(signature);
    if (source_parameters.len == 0) return builder.lower(signature);
    const parameters = try arena.alloc(schema.Parameter, source_parameters.len);
    for (source_parameters, parameters) |source, *parameter| {
        if (source < Primitive.first_dynamic or source >= compilation.type_interner.pool.typeCount() or
            !compilation.type_interner.pool.flagsOf(source).is_type_parameter) return builder.unsupported();
        const payload = compilation.type_interner.pool.type_parameter_payloads.items[compilation.type_interner.pool.payloadOf(source)];
        parameter.* = .{
            .name = compilation.interner.get(payload.name),
            .variance = @backingInt(payload.variance),
            .is_const = payload.is_const,
        };
    }
    builder.generic_signature = signature;
    builder.generic_type_ids = source_parameters;
    builder.generic_parameters = parameters;
    builder.emit_function_type_parameters = true;
    for (source_parameters, parameters) |source, *parameter| {
        const payload = compilation.type_interner.pool.type_parameter_payloads.items[compilation.type_interner.pool.payloadOf(source)];
        if (payload.constraint != Primitive.none and payload.constraint != Primitive.unknown)
            parameter.constraint = try builder.lower(payload.constraint);
        if (payload.default != Primitive.none) parameter.default = try builder.lower(payload.default);
    }
    return builder.lower(signature);
}

/// Lower a checked generic function against the declaration projected from
/// that same owner. Type parameters are matched by source identity and name;
/// an unmatched graph stays unsupported instead of becoming an unbound `any`.
pub fn lowerGenericSignatureInArena(
    arena: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    typ: TypeId,
    declaration: *const schema.Declaration,
    declared: ?*const Declared,
) !*const schema.Expression {
    var builder: Builder = .{
        .arena = arena,
        .path = path,
        .compilation = compilation,
        .declared = declared,
    };
    const generic_types = compilation.checked_types.generic_signature_params.get(typ) orelse return builder.unsupported();
    if (generic_types.len == 0 or generic_types.len != declaration.parameters.len) return builder.unsupported();
    for (generic_types, declaration.parameters) |source_type, parameter| {
        const source_name = compilation.type_interner.typeParameterName(source_type) orelse return builder.unsupported();
        if (!std.mem.eql(u8, compilation.interner.get(source_name), parameter.name)) return builder.unsupported();
    }
    builder.generic_signature = typ;
    builder.generic_type_ids = generic_types;
    builder.generic_parameters = declaration.parameters;
    return builder.lower(typ);
}

/// Replace the types a file's classes left to inference with the checked ones.
/// A type that cannot be transferred becomes `any`.
pub fn supplyInferredTypes(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    sites: []const schema.InferredSite,
    declared: *const Declared,
    supported: *const schema.SupportCache,
) !void {
    var plain: Builder = .{ .arena = arena, .path = path, .compilation = compilation, .declared = declared };
    for (sites) |site| {
        site.expression.* = .{ .primitive = Primitive.any };
        const typ = inferredSiteType(compilation, site) orelse continue;
        if (typ == Primitive.none or typ == Primitive.any) continue;
        const lowered = if (site.parameters.len == 0)
            try plain.lower(typ)
        else generic: {
            const scope = try gpa.alloc(TypeId, site.parameters.len);
            defer gpa.free(scope);
            for (site.parameter_nodes, scope) |node, *parameter| parameter.* = compilation.hir.typeOf(node);
            var builder: Builder = .{
                .arena = arena,
                .path = path,
                .compilation = compilation,
                .declared = declared,
                .scope_types = scope,
                .scope_parameters = site.parameters,
            };
            break :generic try builder.lower(typ);
        };
        if (try schema.Schema.expressionSupportedWithCache(lowered, gpa, supported)) site.expression.* = lowered.*;
    }
}

/// The checked type of something without a written one, as the declaration
/// emitter picks it.
fn inferredSiteType(compilation: *const driver.Compilation, site: schema.InferredSite) ?TypeId {
    const tree = &compilation.hir;
    const interner = &compilation.type_interner;
    if (site.node >= tree.nodeCount() or tree.spanOf(site.node).start != site.position) return null;
    const typ = tree.typeOf(site.node);
    switch (site.kind) {
        .result => {
            if (typ == Primitive.none or !interner.isSignature(typ)) return null;
            return widenedLiteral(compilation, interner.signatureReturn(typ) orelse return null);
        },
        .value => {
            if (tree.kindOf(site.node) != .object_property) return null;
            const property = hir.objectPropertyOf(tree, site.node);
            var value = if (typ != Primitive.none) typ else tree.typeOf(property.key);
            if (value == Primitive.none and !property.is_static and tree.kindOf(property.key) == .identifier) {
                const instance = tree.typeOf(site.class);
                if (instance >= Primitive.first_dynamic and interner.pool.flagsOf(instance).is_object_type)
                    value = interner.objectMember(instance, hir.identifierOf(tree, property.key).name) orelse Primitive.none;
            }
            if (value == Primitive.none and property.value != hir.none_node_id) value = tree.typeOf(property.value);
            return if (property.is_readonly) value else widenedLiteral(compilation, value);
        },
        .parameter => {
            if (tree.kindOf(site.node) != .parameter) return null;
            const parameter = hir.parameterOf(tree, site.node);
            for ([_]TypeId{ typ, tree.typeOf(parameter.name) }) |known| {
                if (known != Primitive.none and known != Primitive.any and known != Primitive.unknown) return widenedLiteral(compilation, known);
            }
            return if (parameter.default_value == hir.none_node_id) null else widenedLiteral(compilation, tree.typeOf(parameter.default_value));
        },
    }
}

fn widenedLiteral(compilation: *const driver.Compilation, typ: TypeId) TypeId {
    if (typ == Primitive.true_lit or typ == Primitive.false_lit) return Primitive.boolean_t;
    if (typ < Primitive.first_dynamic or typ >= compilation.type_interner.pool.typeCount()) return typ;
    const flags = compilation.type_interner.pool.flagsOf(typ);
    if (!flags.is_literal or flags.is_union or flags.is_intersection) return typ;
    return switch (compilation.type_interner.literalOfOrNull(typ) orelse return typ) {
        .string_lit => Primitive.string_t,
        .number_lit => Primitive.number_t,
        .boolean_lit => Primitive.boolean_t,
        .bigint_lit => Primitive.bigint_t,
        .symbol_lit => typ,
    };
}

pub fn wholeExportTypes(
    gpa: std.mem.Allocator,
    compilation: *const driver.Compilation,
) ![]const TypeId {
    var result: std.ArrayListUnmanaged(TypeId) = .empty;
    errdefer result.deinit(gpa);
    if (compilation.hir.kindOf(compilation.root) != .block_stmt) return result.toOwnedSlice(gpa);
    for (hir.blockStmts(&compilation.hir, compilation.root)) |statement| {
        if (compilation.hir.kindOf(statement) == .export_decl) {
            const exported = hir.exportOf(&compilation.hir, statement);
            if (exported.is_export_equals and exported.decl != hir.none_node_id) {
                const typ = compilation.hir.typeOf(exported.decl);
                if (typ != Primitive.none and std.mem.indexOfScalar(TypeId, result.items, typ) == null)
                    try result.append(gpa, typ);
            }
            continue;
        }
        if (compilation.hir.kindOf(statement) != .assignment) continue;
        var current = statement;
        var assignment = hir.assignmentOf(&compilation.hir, current);
        while (true) {
            if (wholeExportTarget(compilation, assignment.target)) {
                const typ = compilation.checked_types.commonjs_whole_export_declared_types.get(current) orelse
                    compilation.hir.typeOf(assignment.value);
                if (typ != Primitive.none and std.mem.indexOfScalar(TypeId, result.items, typ) == null)
                    try result.append(gpa, typ);
            }
            if (assignment.value == hir.none_node_id or compilation.hir.kindOf(assignment.value) != .assignment) break;
            current = assignment.value;
            assignment = hir.assignmentOf(&compilation.hir, assignment.value);
            if (assignment.op != null) break;
        }
    }
    return result.toOwnedSlice(gpa);
}

pub fn namedExportTypes(
    gpa: std.mem.Allocator,
    compilation: *driver.Compilation,
    name: []const u8,
) ![]const TypeId {
    var result: std.ArrayListUnmanaged(TypeId) = .empty;
    errdefer result.deinit(gpa);
    if (compilation.hir.kindOf(compilation.root) != .block_stmt) return result.toOwnedSlice(gpa);
    var current_object: ?usize = null;
    var current_initial_type: TypeId = Primitive.none;
    for (hir.blockStmts(&compilation.hir, compilation.root)) |statement| {
        if (compilation.hir.kindOf(statement) != .assignment) continue;
        var assignment = hir.assignmentOf(&compilation.hir, statement);
        while (true) {
            if (namedExportTarget(compilation, assignment.target)) |target_name| {
                if (std.mem.eql(u8, target_name, name)) {
                    // The checked flow table retains the fresh assignment
                    // constraint on a CommonJS module object's mutable
                    // property. Importing checkers regularize this for reads
                    // (`number` for `exports.value = 1`) while retaining the
                    // fresh `1` for writes such as
                    // `require("./owner").value = 2`.
                    const typ = namedExportFlowType(compilation, assignment.target) orelse
                        (try directAssignmentLiteralType(compilation, assignment.value)) orelse
                        compilation.hir.typeOf(assignment.value);
                    current_object = null;
                    current_initial_type = Primitive.none;
                    if (typ != Primitive.none) {
                        try result.append(gpa, typ);
                        if (compilation.hir.kindOf(assignment.value) == .object_literal) {
                            const declared = try jsdoc_types.declarationType(gpa, compilation, statement);
                            defer if (declared) |type_expression| type_expression.deinit(gpa);
                            const inline_declared = try jsdoc_types.declarationType(gpa, compilation, assignment.value);
                            defer if (inline_declared) |type_expression| type_expression.deinit(gpa);
                            if (declared == null and inline_declared == null) {
                                current_object = result.items.len - 1;
                                current_initial_type = typ;
                            }
                        }
                    }
                }
            } else if (current_object) |index| {
                // The schema is a source-order snapshot of the named export.
                // A later `exports.n.K = value` extends an inferred object
                // literal, while a JSDoc-declared receiver stays closed.
                const receiver = propertyAccessObject(compilation, assignment.target);
                if (receiver) |object| {
                    if (namedExportTarget(compilation, object)) |target_name| {
                        if (std.mem.eql(u8, target_name, name)) {
                            if (propertyAccessName(compilation, assignment.target)) |member_name| {
                                const member_type = compilation.hir.typeOf(assignment.value);
                                if (member_type != Primitive.none) {
                                    result.items[index] = try namedExportTypeWithMember(
                                        gpa,
                                        compilation,
                                        result.items[index],
                                        current_initial_type,
                                        member_name,
                                        member_type,
                                    );
                                }
                            }
                        }
                    }
                }
            }
            if (assignment.value == hir.none_node_id or compilation.hir.kindOf(assignment.value) != .assignment) break;
            assignment = hir.assignmentOf(&compilation.hir, assignment.value);
            if (assignment.op != null) break;
        }
    }
    // Distinct source snapshots can converge on the same checked type.
    var write: usize = 0;
    for (result.items) |typ| {
        if (std.mem.indexOfScalar(TypeId, result.items[0..write], typ) != null) continue;
        result.items[write] = typ;
        write += 1;
    }
    result.items.len = write;
    return result.toOwnedSlice(gpa);
}

fn namedExportTypeWithMember(
    gpa: std.mem.Allocator,
    compilation: *driver.Compilation,
    base: TypeId,
    initial: TypeId,
    name: hir.StringId,
    typ: TypeId,
) !TypeId {
    if (base >= compilation.type_interner.pool.typeCount() or
        !compilation.type_interner.pool.flagsOf(base).is_object_type) return base;
    const original = compilation.type_interner.objectMembers(base);
    var members: std.ArrayListUnmanaged(@TypeOf(original[0])) = .empty;
    defer members.deinit(gpa);
    try members.appendSlice(gpa, original);
    for (members.items) |*member| {
        if (member.name != name) continue;
        // Object-literal fields are declared by the initializer, so later
        // incompatible writes are errors rather than new export types.
        if (initial < compilation.type_interner.pool.typeCount() and
            compilation.type_interner.pool.flagsOf(initial).is_object_type)
        {
            for (compilation.type_interner.objectMembers(initial)) |declared_member| {
                if (declared_member.name == name) return base;
            }
        }
        // A member introduced by a later expando write collects all of its
        // source-order value types, as in `K = 1; K = "s"` -> number|string.
        member.type = try compilation.type_interner.internUnion(&.{ member.type, typ });
        return compilation.type_interner.internObjectTypeWithIndexAndSymbol(
            members.items,
            compilation.type_interner.objectStringIndex(base),
            compilation.type_interner.objectNumberIndex(base),
            compilation.type_interner.objectSymbolIndex(base),
        );
    }
    try members.append(gpa, .{
        .name = name,
        .type = typ,
        .is_optional = false,
        .is_readonly = false,
        .is_method = false,
    });
    return compilation.type_interner.internObjectTypeWithIndexAndSymbol(
        members.items,
        compilation.type_interner.objectStringIndex(base),
        compilation.type_interner.objectNumberIndex(base),
        compilation.type_interner.objectSymbolIndex(base),
    );
}

/// Unchecked JavaScript still exports the fresh type of a direct literal
/// property assignment. Its checker flow table is empty when checkJs is off,
/// but widening the HIR value here would also widen the importer's write
/// constraint (for example, `exports.value = 2` must reject a string against
/// `2`, not against `number`).
fn directAssignmentLiteralType(compilation: *driver.Compilation, value: hir.NodeId) !?TypeId {
    return switch (compilation.hir.kindOf(value)) {
        .literal_string => try compilation.type_interner.internStringLiteral(
            hir.literalStringOf(&compilation.hir, value).value,
        ),
        .literal_number => try compilation.type_interner.internNumberLiteral(
            hir.literalNumberOf(&compilation.hir, value),
        ),
        .literal_bool => if (hir.literalBoolOf(&compilation.hir, value)) Primitive.true_lit else Primitive.false_lit,
        .literal_null => Primitive.null_t,
        .literal_undefined => Primitive.undefined_t,
        else => null,
    };
}

fn namedExportFlowType(compilation: *const driver.Compilation, target: hir.NodeId) ?TypeId {
    const prop_name = propertyAccessName(compilation, target) orelse return null;
    const object = propertyAccessObject(compilation, target) orelse return null;
    const object_name = if (compilation.hir.kindOf(object) == .identifier) blk: {
        const identifier = hir.identifierOf(&compilation.hir, object);
        if (!std.mem.eql(u8, compilation.interner.get(identifier.name), "exports")) return null;
        break :blk identifier.name;
    } else if (wholeExportTarget(compilation, object))
        compilation.interner.lookup("module.exports") orelse return null
    else
        return null;
    return compilation.checked_types.commonjs_export_narrows.get(.{
        .obj_name = object_name,
        .prop_name = prop_name,
    });
}

fn wholeExportTarget(compilation: *const driver.Compilation, target: hir.NodeId) bool {
    const member = switch (compilation.hir.kindOf(target)) {
        .member_access => hir.memberOf(&compilation.hir, target),
        .element_access => blk: {
            const element = hir.elementOf(&compilation.hir, target);
            if (compilation.hir.kindOf(element.index) != .literal_string) return false;
            break :blk hir.MemberPayload{
                .object = element.object,
                .name = hir.literalStringOf(&compilation.hir, element.index).value,
                .optional = false,
            };
        },
        else => return false,
    };
    return compilation.hir.kindOf(member.object) == .identifier and
        std.mem.eql(u8, compilation.interner.get(hir.identifierOf(&compilation.hir, member.object).name), "module") and
        std.mem.eql(u8, compilation.interner.get(member.name), "exports");
}

fn namedExportTarget(compilation: *const driver.Compilation, target: hir.NodeId) ?[]const u8 {
    const name = propertyAccessName(compilation, target) orelse return null;
    const object = propertyAccessObject(compilation, target) orelse return null;
    if (compilation.hir.kindOf(object) == .identifier and
        std.mem.eql(u8, compilation.interner.get(hir.identifierOf(&compilation.hir, object).name), "exports"))
    {
        return compilation.interner.get(name);
    }
    const exports_name = propertyAccessName(compilation, object) orelse return null;
    if (!std.mem.eql(u8, compilation.interner.get(exports_name), "exports")) return null;
    const module_object = propertyAccessObject(compilation, object) orelse return null;
    if (compilation.hir.kindOf(module_object) != .identifier or
        !std.mem.eql(u8, compilation.interner.get(hir.identifierOf(&compilation.hir, module_object).name), "module"))
    {
        return null;
    }
    return compilation.interner.get(name);
}

fn propertyAccessName(compilation: *const driver.Compilation, node: hir.NodeId) ?hir.StringId {
    return switch (compilation.hir.kindOf(node)) {
        .member_access => hir.memberOf(&compilation.hir, node).name,
        .element_access => blk: {
            const index = hir.elementOf(&compilation.hir, node).index;
            if (compilation.hir.kindOf(index) != .literal_string) break :blk null;
            break :blk hir.literalStringOf(&compilation.hir, index).value;
        },
        else => null,
    };
}

fn propertyAccessObject(compilation: *const driver.Compilation, node: hir.NodeId) ?hir.NodeId {
    return switch (compilation.hir.kindOf(node)) {
        .member_access => hir.memberOf(&compilation.hir, node).object,
        .element_access => hir.elementOf(&compilation.hir, node).object,
        else => null,
    };
}

pub fn collect(
    gpa: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    root_types: []const TypeId,
    position: u32,
) !*const schema.Schema {
    const result = try gpa.create(schema.Schema);
    result.* = .{ .arena = std.heap.ArenaAllocator.init(gpa), .declaration = undefined };
    errdefer result.deinit(gpa);
    var builder: Builder = .{
        .arena = result.arena.allocator(),
        .path = path,
        .compilation = compilation,
    };
    const root_declaration = if (root_types.len == 1)
        try builder.classDeclaration(root_types[0])
    else
        null;
    if (root_declaration) |declaration| {
        result.declaration = declaration;
    } else {
        const declaration = try builder.arena.create(schema.Declaration);
        const body = if (root_types.len == 1)
            try builder.lower(root_types[0])
        else
            try builder.typeList(root_types, true);
        declaration.* = .{
            .path = path,
            .position = position,
            .name = "",
            .body = body,
        };
        result.declaration = declaration;
    }
    return result;
}

const Builder = struct {
    arena: std.mem.Allocator,
    path: []const u8,
    compilation: *const driver.Compilation,
    expressions: std.AutoHashMapUnmanaged(TypeId, *const schema.Expression) = .empty,
    active: std.AutoHashMapUnmanaged(TypeId, void) = .empty,
    declarations: std.AutoHashMapUnmanaged(TypeId, *schema.Declaration) = .empty,
    /// The program's own declarations. A type that comes from one of them
    /// refers to it, type arguments included, instead of copying its members.
    declared: ?*const Declared = null,
    generic_signature: ?TypeId = null,
    generic_type_ids: []const TypeId = &.{},
    generic_parameters: []schema.Parameter = &.{},
    emit_function_type_parameters: bool = false,
    /// The type parameters around the type being lowered, and what they are
    /// called in the schema.
    scope_types: []const TypeId = &.{},
    scope_parameters: []const *const schema.Parameter = &.{},
    depth: u32 = 0,

    /// Deeper types are left out of the schema instead of using up the stack.
    const max_depth: u32 = 256;

    fn expression(self: *Builder, value: schema.Expression) error{OutOfMemory}!*const schema.Expression {
        const result = try self.arena.create(schema.Expression);
        result.* = value;
        return result;
    }

    fn unsupported(self: *Builder) error{OutOfMemory}!*const schema.Expression {
        return self.expression(.unsupported);
    }

    fn classDeclaration(self: *Builder, typ: TypeId) error{OutOfMemory}!?*schema.Declaration {
        if (self.declarations.get(typ)) |existing| return existing;
        const node = self.compilation.checked_types.class_decl_by_instance.get(typ) orelse return null;
        if (node == hir.none_node_id or node >= self.compilation.hir.nodeCount()) return null;
        const declaration = try self.arena.create(schema.Declaration);
        declaration.* = .{
            .path = self.path,
            .position = self.compilation.hir.spanOf(node).start,
            .name = if (self.compilation.checked_types.class_name_by_instance.get(typ)) |name|
                self.compilation.interner.get(name)
            else
                "",
            .is_class = true,
        };
        try self.declarations.put(self.arena, typ, declaration);
        declaration.body = try self.objectBody(typ, declaration);
        return declaration;
    }

    fn localNamedDeclaration(self: *Builder, typ: TypeId) error{OutOfMemory}!?*schema.Declaration {
        if (self.declarations.get(typ)) |existing| return existing;
        const node = self.compilation.checked_types.local_named_type_decl_by_id.get(typ) orelse return null;
        if (node == hir.none_node_id or node >= self.compilation.hir.nodeCount()) return null;
        const kind = self.compilation.hir.kindOf(node);
        const name_node = switch (kind) {
            .interface_decl => hir.interfaceOf(&self.compilation.hir, node).name,
            .type_alias_decl => hir.typeAliasOf(&self.compilation.hir, node).name,
            else => return null,
        };
        if (name_node == hir.none_node_id or self.compilation.hir.kindOf(name_node) != .identifier) return null;
        const name_id = hir.identifierOf(&self.compilation.hir, name_node).name;
        const declaration = try self.arena.create(schema.Declaration);
        declaration.* = .{
            .path = self.path,
            .position = self.compilation.hir.spanOf(node).start,
            .name = self.compilation.interner.get(name_id),
            .is_interface = kind == .interface_decl,
            .is_type_alias = kind == .type_alias_decl,
        };
        // Install the declaration before lowering its body so a recursive
        // member can refer back to the same declaration.
        try self.declarations.put(self.arena, typ, declaration);
        declaration.body = try self.lowerUncached(typ);
        return declaration;
    }

    fn lower(self: *Builder, typ: TypeId) error{OutOfMemory}!*const schema.Expression {
        if (self.depth >= max_depth) return self.unsupported();
        self.depth += 1;
        defer self.depth -= 1;
        if (typ == Primitive.true_lit) return self.expression(.{ .boolean = true });
        if (typ == Primitive.false_lit) return self.expression(.{ .boolean = false });
        if (typ > Primitive.none and typ < Primitive.first_dynamic) return self.expression(.{ .primitive = typ });
        if (typ < Primitive.first_dynamic or typ >= self.compilation.type_interner.pool.typeCount()) return self.unsupported();

        if (try self.declaredReference(typ)) |reference| return reference;
        if (self.compilation.checked_types.class_decl_by_instance.get(typ) != null) {
            const declaration = (try self.classDeclaration(typ)) orelse return self.unsupported();
            return self.expression(.{ .reference = .{ .declaration = declaration, .arguments = &.{} } });
        }
        if (self.compilation.checked_types.local_named_type_decl_by_id.contains(typ)) {
            const declaration = (try self.localNamedDeclaration(typ)) orelse return self.unsupported();
            return self.expression(.{ .reference = .{ .declaration = declaration, .arguments = &.{} } });
        }
        if (self.expressions.get(typ)) |existing| return existing;
        if (self.active.contains(typ)) return self.unsupported();
        try self.active.put(self.arena, typ, {});
        defer _ = self.active.remove(typ);

        const value = try self.lowerUncached(typ);
        try self.expressions.put(self.arena, typ, value);
        return value;
    }

    /// `Box<string>` as a reference to the declaration of `Box`. Null when the
    /// program does not publish that declaration or its arguments are unknown.
    fn declaredReference(self: *Builder, typ: TypeId) error{OutOfMemory}!?*const schema.Expression {
        const declared = self.declared orelse return null;
        if (self.expressions.get(typ)) |existing| return if (existing.* == .reference) existing else null;
        if (self.active.contains(typ)) return null;
        const checked = &self.compilation.checked_types;
        const pool = &self.compilation.type_interner.pool;
        const flags = pool.flagsOf(typ);
        var name: ?hir.StringId = null;
        var arguments: []const TypeId = &.{};
        const place: DeclarationPlace = place: {
            // A union or intersection of instantiations has the flag as well.
            if (flags.is_instantiation and !flags.is_union and !flags.is_intersection) {
                const payload = pool.instantiation_payloads.items[pool.payloadOf(typ)];
                arguments = pool.type_arg_pool.items[payload.args_start..][0..payload.args_len];
                break :place self.definitionPlace(payload.origin) orelse return null;
            }
            if (!flags.is_object_type or flags.is_union or flags.is_intersection or
                checked.builtin_generic_kinds.contains(typ)) return null;
            if (checked.substituted_interface_display_args.get(typ)) |known| {
                name = checked.substituted_interface_display_names.get(typ);
                arguments = known;
            } else if (checked.alias_type_args.get(typ)) |known| {
                name = checked.class_name_by_instance.get(typ);
                arguments = known;
            }
            if (checked.generic_instance_origins.get(typ)) |definition| {
                if (self.definitionPlace(definition)) |known| break :place known;
            }
            for ([_]?hir.NodeId{ checked.class_decl_by_instance.get(typ), checked.generic_interface_decl_by_instance.get(typ), declared.namespaced.get(typ) }) |maybe| {
                const node = maybe orelse continue;
                if (node == hir.none_node_id or node >= self.compilation.hir.nodeCount()) continue;
                break :place .{ .path = self.path, .position = self.compilation.hir.spanOf(node).start };
            }
            break :place placeOfOrigin(self.compilation.interner.get(checked.synthetic_program_class_origins.get(typ) orelse return null)) orelse return null;
        };
        const own_class = checked.class_decl_by_instance.get(typ);
        // The rest of this file's own plain types already cross by name.
        if (arguments.len == 0 and own_class == null and checked.local_named_type_decl_by_id.contains(typ) and
            !declared.namespaced.contains(typ) and std.mem.eql(u8, place.path, self.path)) return null;
        const declaration = declared.index.get(place) orelse return null;
        var own_parameters: std.ArrayListUnmanaged(TypeId) = .empty;
        if (arguments.len == 0 and declaration.parameters.len != 0) if (own_class) |node| {
            // A generic class inside itself, with its own parameters.
            const class = hir.classOf(&self.compilation.hir, node);
            for (self.compilation.hir.child_pool.items[class.type_params_start..][0..class.type_params_len]) |parameter|
                try own_parameters.append(self.arena, self.compilation.hir.typeOf(parameter));
            arguments = own_parameters.items;
            name = checked.class_name_by_instance.get(typ);
        };
        if (arguments.len > declaration.parameters.len) return null;
        for (declaration.parameters[arguments.len..]) |parameter| if (parameter.default == null) return null;
        if (arguments.len > 0 and !flags.is_instantiation) {
            // The arguments may belong to an alias of this type instead.
            const known = name orelse return null;
            if (!std.mem.eql(u8, self.compilation.interner.get(known), declaration.name)) return null;
        }
        try self.active.put(self.arena, typ, {});
        defer _ = self.active.remove(typ);
        const lowered = try self.arena.alloc(*const schema.Expression, arguments.len);
        for (arguments, lowered) |argument, *out| {
            out.* = try self.lower(argument);
            if (out.*.* == .unsupported) return null;
        }
        const reference = try self.expression(.{ .reference = .{ .declaration = declaration, .arguments = lowered } });
        try self.expressions.put(self.arena, typ, reference);
        return reference;
    }

    fn definitionPlace(self: *const Builder, definition: TypeId) ?DeclarationPlace {
        const checked = &self.compilation.checked_types;
        if (checked.program_definition_names.get(definition)) |known| return placeOfOrigin(self.compilation.interner.get(known.origin));
        const node = checked.local_alias_origins.get(definition) orelse return null;
        if (node == hir.none_node_id or node >= self.compilation.hir.nodeCount()) return null;
        return .{ .path = self.path, .position = self.compilation.hir.spanOf(node).start };
    }

    fn lowerUncached(self: *Builder, typ: TypeId) error{OutOfMemory}!*const schema.Expression {
        const interner = &self.compilation.type_interner;
        const flags = interner.pool.flagsOf(typ);
        if (self.classValueName(typ)) |name| {
            const body = try self.objectBody(typ, null);
            if (body.* != .object) return body;
            return self.expression(.{ .class_value = .{ .name = name, .members = body.object } });
        }
        if (self.compilation.checked_types.builtin_generic_kinds.get(typ)) |kind| {
            const source = self.compilation.checked_types.alias_type_args.get(typ) orelse return self.unsupported();
            const arguments = try self.arena.alloc(*const schema.Expression, source.len);
            for (source, arguments) |argument, *out| out.* = try self.lower(argument);
            return self.expression(.{ .builtin_reference = .{ .name = kind.name(), .arguments = arguments } });
        }
        if (self.compilation.checked_types.generator_type_info.get(typ)) |info| {
            const checked = &self.compilation.checked_types;
            const display = checked.alias_display_names.get(typ) orelse
                if (checked.substituted_interface_display_names.get(typ)) |name| self.compilation.interner.get(name) else "";
            const known = display[0 .. std.mem.indexOfScalar(u8, display, '<') orelse display.len];
            for ([_][]const u8{ "Generator", "AsyncGenerator" }) |name| {
                if (!std.mem.eql(u8, known, name)) continue;
                const arguments = try self.arena.alloc(*const schema.Expression, 3);
                for ([_]TypeId{ info.yield_type, info.return_type, info.next_type }, arguments) |argument, *out| out.* = try self.lower(argument);
                return self.expression(.{ .builtin_reference = .{ .name = name, .arguments = arguments } });
            }
        }
        // A standard-library object type (`Date`, `RegExp`, `Error`) crosses by
        // name; the consumer owns its shape, as for a syntactic reference.
        // A memberless type may share a TypeId with an unrelated `{}`.
        if (flags.is_object_type and !flags.is_union and !flags.is_intersection and
            interner.objectMembers(typ).len != 0)
        {
            if (self.compilation.checked_types.builtin_object_names.get(typ)) |held| {
                // The description can outlive this file's checked types.
                const name = try self.arena.dupe(u8, held);
                const checked = &self.compilation.checked_types;
                if (checked.substituted_interface_display_args.get(typ) orelse checked.alias_type_args.get(typ)) |source| {
                    // `ReadableStream<string>`
                    const arguments = try self.arena.alloc(*const schema.Expression, source.len);
                    for (source, arguments) |argument, *out| out.* = try self.lower(argument);
                    if (arguments.len != 0) return self.expression(.{ .builtin_reference = .{ .name = name, .arguments = arguments } });
                }
                if (builtin_object_type_name_set.has(name) or !modelled_only_names.has(name)) return self.expression(.{ .builtin_object = name });
            }
        }
        if (flags.is_union) return self.typeList(interner.unionMembers(typ), true);
        if (flags.is_intersection) return self.typeList(interner.intersectionMembers(typ), false);
        if (flags.is_instantiation) {
            // No published declaration to refer to, so copy its members.
            const payload = interner.pool.instantiation_payloads.items[interner.pool.payloadOf(typ)];
            const definition = interner.genericDefinition(payload.origin) orelse return self.unsupported();
            return if (payload.args_len == 0) self.lower(definition.body) else self.unsupported();
        }
        if (flags.is_literal) {
            const literal = interner.literalOfOrNull(typ) orelse return self.unsupported();
            return switch (literal) {
                .string_lit => |name| self.expression(.{ .string = self.compilation.interner.get(name) }),
                .number_lit => |bits| self.expression(.{ .number = @bitCast(bits) }),
                .boolean_lit => |value| self.expression(.{ .boolean = value }),
                .symbol_lit => |identity| self.expression(.{ .unique_symbol = try self.arena.dupe(u8, self.compilation.interner.get(identity.name)) }),
                .bigint_lit => |digits| self.expression(.{ .bigint = self.compilation.interner.get(digits) }),
            };
        }
        if (flags.is_type_parameter) {
            for (self.generic_type_ids, self.generic_parameters) |source_type, *parameter| {
                if (source_type == typ) return self.expression(.{ .parameter = parameter });
            }
            for (self.scope_types, self.scope_parameters) |source_type, parameter| {
                if (source_type == typ) return self.expression(.{ .parameter = parameter });
            }
            const name = interner.typeParameterName(typ) orelse return self.unsupported();
            if (std.mem.eql(u8, self.compilation.interner.get(name), "this"))
                return self.expression(.polymorphic_this);
            return self.unsupported();
        }
        if (flags.is_tuple) {
            const payload = interner.pool.tuple_payloads.items[interner.pool.payloadOf(typ)];
            const source = interner.pool.tuple_element_pool.items[payload.elements_start..][0..payload.elements_len];
            const elements = try self.arena.alloc(schema.Element, source.len);
            for (source, elements) |item, *out| out.* = .{
                .type = try self.lower(item.type),
                .optional = item.is_optional,
                .rest = item.is_rest,
            };
            return self.expression(.{ .tuple = elements });
        }
        if (interner.isSignature(typ)) return self.signature(typ);
        if (flags.is_object_type) {
            if (self.compilation.checked_types.tuple_origin_types.contains(typ)) return self.checkedTuple(typ);
            const payload = interner.pool.object_type_payloads.items[interner.pool.payloadOf(typ)];
            if ((self.compilation.checked_types.array_origin_types.contains(typ) or interner.objectIsArrayType(typ)) and
                payload.number_index_type != Primitive.none)
            {
                const element = try self.lower(payload.number_index_type);
                return self.expression(if (self.compilation.checked_types.readonly_index_types.contains(typ))
                    .{ .readonly_array = element }
                else
                    .{ .array = element });
            }
            if (payload.call_sig != 0 or payload.construct_sig != 0 or
                payload.string_index_type != Primitive.none or payload.number_index_type != Primitive.none or
                payload.symbol_index_type != Primitive.none) return self.unsupported();
            return self.objectBody(typ, null);
        }
        return self.unsupported();
    }

    /// A tuple the checker built, as an object with positional members
    /// `0`..`n-1` and a literal `length`. It is readonly when every element
    /// is, as for an `as const` array literal (#1016). A rest or variadic tail
    /// has no fixed length, so that tuple stays opaque.
    fn checkedTuple(self: *Builder, typ: TypeId) error{OutOfMemory}!*const schema.Expression {
        const checked = &self.compilation.checked_types;
        if (checked.tuple_trailing_rest_types.contains(typ) or checked.tuple_trailing_variadic_types.contains(typ)) return self.unsupported();
        const interner = &self.compilation.type_interner;
        const length_name = self.compilation.interner.lookup("length") orelse return self.unsupported();
        const length_t = interner.objectMember(typ, length_name) orelse return self.unsupported();
        const count: usize = switch (interner.literalOfOrNull(length_t) orelse return self.unsupported()) {
            .number_lit => |bits| blk: {
                const value: f64 = @bitCast(bits);
                if (value < 0 or value != @floor(value) or value > 4096) return self.unsupported();
                break :blk @intFromFloat(value);
            },
            else => return self.unsupported(),
        };
        const elements = try self.arena.alloc(schema.Element, count);
        var readonly = if (count == 0) checked.readonly_index_types.contains(typ) else true;
        for (elements, 0..) |*element, index| {
            var buf: [16]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "{d}", .{index}) catch return self.unsupported();
            const name = self.compilation.interner.lookup(text) orelse return self.unsupported();
            const member = interner.objectMemberInfo(typ, name) orelse return self.unsupported();
            readonly = readonly and member.is_readonly;
            element.* = .{ .type = try self.lower(member.type), .optional = member.is_optional };
        }
        return self.expression(if (readonly) .{ .readonly_tuple = elements } else .{ .tuple = elements });
    }

    fn typeList(self: *Builder, source: []const TypeId, union_type: bool) error{OutOfMemory}!*const schema.Expression {
        const values = try self.arena.alloc(*const schema.Expression, source.len);
        for (source, values) |typ, *out| out.* = try self.lower(typ);
        return self.expression(if (union_type) .{ .union_type = values } else .{ .intersection = values });
    }

    fn objectBody(self: *Builder, typ: TypeId, declaration: ?*const schema.Declaration) error{OutOfMemory}!*const schema.Expression {
        const source = self.compilation.type_interner.objectMembers(typ);
        // A JavaScript function constructor keeps its template parameters on
        // each invocation. The function value's `prototype` is `any` in
        // TypeScript even when constructed instances have inferred members.
        const function_constructor = jsdoc_types.isJavaScriptPath(self.path) and blk: {
            var has_call = false;
            var has_construct = false;
            for (source) |member| {
                const name = self.compilation.interner.get(member.name);
                has_call = has_call or std.mem.eql(u8, name, "__call");
                has_construct = has_construct or std.mem.eql(u8, name, "__construct");
            }
            break :blk has_call and has_construct;
        };
        const generic_constructor = for (source) |member| {
            if (std.mem.eql(u8, self.compilation.interner.get(member.name), "__construct") and
                self.compilation.checked_types.generic_signature_params.contains(member.type)) break true;
        } else false;
        const members = try self.arena.alloc(schema.Member, source.len);
        for (source, members) |member, *out| {
            if (member.visibility != .public and declaration == null) return self.unsupported();
            const name = self.compilation.interner.get(member.name);
            const member_type = if (generic_constructor and
                self.compilation.checked_types.generic_signature_params.contains(member.type))
                try lowerVisibleSignatureInArena(self.arena, self.path, self.compilation, member.type, self.declared)
            else if (function_constructor and std.mem.eql(u8, name, "prototype"))
                try self.expression(.{ .primitive = Primitive.any })
            else
                try self.lower(member.type);
            out.* = .{
                .name = name,
                .key = if (member.key_type != Primitive.none) try self.lower(member.key_type) else null,
                .type = member_type,
                .optional = member.is_optional,
                .readonly = member.is_readonly,
                .method = member.is_method,
                .visibility = member.visibility,
            };
        }
        return self.expression(.{ .object = members });
    }

    fn classValueName(self: *Builder, typ: TypeId) ?[]const u8 {
        const key = self.compilation.checked_types.class_name_by_static.get(typ) orelse return null;
        const raw = self.compilation.interner.get(key);
        if (!std.mem.startsWith(u8, raw, "(anonymous:") or !std.mem.endsWith(u8, raw, ")")) return raw;
        const class_node = std.fmt.parseInt(hir.NodeId, raw["(anonymous:".len .. raw.len - 1], 10) catch return null;
        if (class_node >= self.compilation.hir.nodeCount()) return null;
        var child = class_node;
        var parent = self.compilation.hir.parentOf(child);
        while (parent != hir.none_node_id) : ({
            child = parent;
            parent = self.compilation.hir.parentOf(parent);
        }) {
            switch (self.compilation.hir.kindOf(parent)) {
                .var_decl, .let_decl, .const_decl => {
                    const variable = hir.varDeclOf(&self.compilation.hir, parent);
                    if (variable.init != child or variable.name == hir.none_node_id or
                        self.compilation.hir.kindOf(variable.name) != .identifier) return null;
                    return self.compilation.interner.get(hir.identifierOf(&self.compilation.hir, variable.name).name);
                },
                .assignment => {
                    const assignment = hir.assignmentOf(&self.compilation.hir, parent);
                    if (assignment.value != child or assignment.target == hir.none_node_id or
                        self.compilation.hir.kindOf(assignment.target) != .identifier) return null;
                    return self.compilation.interner.get(hir.identifierOf(&self.compilation.hir, assignment.target).name);
                },
                .object_property => {
                    const property = hir.objectPropertyOf(&self.compilation.hir, parent);
                    if (property.value != child or property.key == hir.none_node_id or
                        self.compilation.hir.kindOf(property.key) != .identifier) return null;
                    return self.compilation.interner.get(hir.identifierOf(&self.compilation.hir, property.key).name);
                },
                .class_decl, .class_expr, .fn_decl, .fn_expr, .arrow_fn => return null,
                else => {},
            }
        }
        return null;
    }

    fn signature(self: *Builder, typ: TypeId) error{OutOfMemory}!*const schema.Expression {
        if (self.compilation.checked_types.generic_signature_params.contains(typ) and
            (self.generic_signature == null or self.generic_signature.? != typ)) return self.unsupported();
        const interner = &self.compilation.type_interner;
        const payload = interner.pool.signature_payloads.items[interner.pool.payloadOf(typ)];
        const source = interner.signatureParams(typ);
        const parameters = try self.arena.alloc(schema.Element, source.len);
        const minimum = self.compilation.checked_types.signature_min_args.get(typ) orelse source.len;
        const is_rest = self.compilation.checked_types.rest_signatures.contains(typ);
        const names = self.compilation.checked_types.signature_param_names.get(typ);
        for (source, parameters, 0..) |param, *out, index| out.* = .{
            .type = try self.lower(param),
            .name = if (names) |signature_names|
                if (index < signature_names.len) self.compilation.interner.get(signature_names[index]) else null
            else
                null,
            .optional = index >= minimum,
            .rest = is_rest and index + 1 == source.len,
        };
        return self.expression(.{ .function = .{
            .type_parameters = if (self.emit_function_type_parameters and self.generic_signature != null and self.generic_signature.? == typ)
                self.generic_parameters
            else
                &.{},
            .parameters = parameters,
            .result = try self.lower(payload.return_type),
            .this_type = if (payload.has_this_type) try self.lower(payload.this_type) else null,
            .is_construct = payload.is_construct,
            .has_literal_types = payload.has_literal_types,
            .is_method = payload.is_method,
        } });
    }
};

const T = std.testing;

test "checked schema: CommonJS object preserves an inline class constructor" {
    const compilation = try driver.compileSource(T.allocator, "module.exports = { Baz: class {} };", .{
        .allow_js = true,
        .check_js = true,
        .no_emit = true,
        .importer_path = "/owner.js",
    });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    const export_types = try wholeExportTypes(T.allocator, compilation);
    defer T.allocator.free(export_types);
    try T.expectEqual(@as(usize, 1), export_types.len);
    const result = try collect(T.allocator, "/owner.js", compilation, export_types, 0);
    defer @constCast(result).deinit(T.allocator);
    try T.expect(try result.isSupported(T.allocator));
    const body = result.declaration.body orelse return error.TestUnexpectedResult;
    try T.expect(body.* == .object);
    try T.expectEqualStrings("Baz", body.object[0].name);
    try T.expect(body.object[0].type.* == .class_value);
    try T.expectEqualStrings("Baz", body.object[0].type.class_value.name);
    var saw_constructor = false;
    for (body.object[0].type.class_value.members) |member| {
        if (!std.mem.eql(u8, member.name, "__construct")) continue;
        try T.expect(member.type.* == .function);
        try T.expect(member.type.function.is_construct);
        saw_constructor = true;
    }
    try T.expect(saw_constructor);
}

test "checked schema: whole CommonJS export retains inferred class fields and reassignment unions" {
    const source =
        \\class Service { value = 'text'; }
        \\class Other { value = 1; }
        \\module.exports = new Service();
        \\module.exports = new Other();
    ;
    const compilation = try driver.compileSource(T.allocator, source, .{
        .allow_js = true,
        .check_js = true,
        .no_emit = true,
        .importer_path = "/owner.js",
    });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    const types = try wholeExportTypes(T.allocator, compilation);
    defer T.allocator.free(types);
    try T.expectEqual(@as(usize, 2), types.len);
    const result = try collect(T.allocator, "/owner.js", compilation, types, 65);
    defer @constCast(result).deinit(T.allocator);
    try T.expect(try result.isSupported(T.allocator));
    const body = result.declaration.body orelse return error.TestUnexpectedResult;
    try T.expect(body.* == .union_type);
    try T.expectEqual(@as(usize, 2), body.union_type.len);
    for (body.union_type) |member| {
        try T.expect(member.* == .reference);
        const class_body = member.reference.declaration.body orelse return error.TestUnexpectedResult;
        try T.expect(class_body.* == .object);
        try T.expectEqualStrings("value", class_body.object[0].name);
        try T.expect(class_body.object[0].type.* == .primitive);
    }
}

test "checked schema: named CommonJS export retains its fresh checked assignment type" {
    const source = "exports.value = 1;";
    const compilation = try driver.compileSource(T.allocator, source, .{
        .allow_js = true,
        .check_js = true,
        .no_emit = true,
        .importer_path = "/owner.js",
    });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    const export_types = try namedExportTypes(T.allocator, compilation, "value");
    defer T.allocator.free(export_types);
    try T.expectEqual(@as(usize, 1), export_types.len);
    const result = try collect(T.allocator, "/owner.js", compilation, export_types, 0);
    defer @constCast(result).deinit(T.allocator);
    try T.expect(try result.isSupported(T.allocator));
    const body = result.declaration.body orelse return error.TestUnexpectedResult;
    try T.expect(body.* == .number);
    try T.expectEqual(@as(f64, 1), body.number);
}

test "checked schema: named CommonJS function constructor retains its construct signature" {
    const source = "module.exports.Sub = function () { this.t = 1; };";
    const compilation = try driver.compileSource(T.allocator, source, .{
        .allow_js = true,
        .check_js = true,
        .no_emit = true,
        .importer_path = "/owner.js",
    });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    const export_types = try namedExportTypes(T.allocator, compilation, "Sub");
    defer T.allocator.free(export_types);
    try T.expectEqual(@as(usize, 1), export_types.len);
    const result = try collect(T.allocator, "/owner.js", compilation, export_types, 0);
    defer @constCast(result).deinit(T.allocator);
    try T.expect(try result.isSupported(T.allocator));
    const body = result.declaration.body orelse return error.TestUnexpectedResult;
    try T.expect(body.* == .object);
    var saw_construct = false;
    for (body.object) |member| {
        if (!std.mem.eql(u8, member.name, "__construct")) continue;
        try T.expect(member.type.* == .function);
        try T.expect(member.type.function.is_construct);
        saw_construct = true;
    }
    try T.expect(saw_construct);
}

test "checked schema: a type nested without end is unsupported instead of a crash" {
    const compilation = try driver.compileSource(T.allocator, "export {};", .{ .no_emit = true, .importer_path = "/owner.ts" });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    var arena: std.heap.ArenaAllocator = .init(T.allocator);
    defer arena.deinit();
    var deep = Primitive.string_t;
    for (0..64) |_| deep = try compilation.type_interner.internSignature(&.{}, deep, false);
    const shallow = try lowerTypeInArena(arena.allocator(), "/owner.ts", compilation, deep, null);
    var end = shallow;
    while (end.* == .function) end = end.function.result;
    try T.expect(end.* == .primitive);

    for (0..100_000) |_| deep = try compilation.type_interner.internSignature(&.{}, deep, false);
    end = try lowerTypeInArena(arena.allocator(), "/owner.ts", compilation, deep, null);
    while (end.* == .function) end = end.function.result;
    try T.expect(end.* == .unsupported);
}

test "checked schema: unchecked JavaScript CommonJS literal export stays fresh" {
    const compilation = try driver.compileSource(T.allocator, "module.exports = {}; module.exports.extra = 2;", .{
        .allow_js = true,
        .no_emit = true,
        .suppress_js_check_diagnostics = true,
        .importer_path = "/owner.js",
    });
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }
    const export_types = try namedExportTypes(T.allocator, compilation, "extra");
    defer T.allocator.free(export_types);
    try T.expectEqual(@as(usize, 1), export_types.len);
    const result = try collect(T.allocator, "/owner.js", compilation, export_types, 0);
    defer @constCast(result).deinit(T.allocator);
    try T.expect(try result.isSupported(T.allocator));
    const body = result.declaration.body orelse return error.TestUnexpectedResult;
    try T.expect(body.* == .number);
    try T.expectEqual(@as(f64, 2), body.number);
}

test "checked schema: projected callable retains declared literal priority" {
    for ([_][]const u8{ "\"ok\"", "(\"ok\")", "Alias" }, [_]bool{ true, false, false }) |annotation, literal| {
        const source = try std.fmt.allocPrint(T.allocator, "type Alias='ok';declare const module:{{exports:any}};function pick(value:{s}):'yes'{{return 'yes'}}module.exports=pick;", .{annotation});
        defer T.allocator.free(source);
        const compilation = try driver.compileSource(T.allocator, source, .{ .no_emit = true, .importer_path = "/owner.cts" });
        defer {
            compilation.deinit();
            T.allocator.destroy(compilation);
        }
        try T.expect(!compilation.has_errors);
        const signatures = try wholeExportTypes(T.allocator, compilation);
        defer T.allocator.free(signatures);
        try T.expectEqual(@as(usize, 1), signatures.len);
        const result = try collect(T.allocator, "/owner.cts", compilation, signatures, 0);
        defer @constCast(result).deinit(T.allocator);
        try T.expect(try result.isSupported(T.allocator));
        const body = result.declaration.body orelse return error.TestUnexpectedResult;
        try T.expect(body.* == .function);
        try T.expectEqual(literal, body.function.has_literal_types);
    }
}
