//! Finds the imports a TypeScript file only needs for its types. Such modules
//! may not even exist at run time, so they must not be loaded. As in Bun,
//! `verbatimModuleSyntax` makes no difference.
const std = @import("std");
const hir_mod = @import("hir");
const js_emit = @import("js_emit.zig");

const NodeId = hir_mod.NodeId;
const StringId = hir_mod.StringId;
const none = hir_mod.none_node_id;

/// Import names, and whether something needs their value.
pub const Uses = std.AutoHashMapUnmanaged(StringId, bool);

/// Marks statements that import or re-export nothing but types as type-only,
/// which leaves nothing of them in the output.
pub fn dropTypes(hir: *hir_mod.Hir, root: NodeId) void {
    if (root == none) return;
    for (hir_mod.blockStmts(hir, root)) |statement| switch (hir.kindOf(statement)) {
        .import_decl => {
            const payload = &hir.import_payloads.items[hir.payloads.items[statement]];
            if (payload.default_binding != none or payload.namespace_binding != none) continue;
            if (onlyTypes(hir, hir_mod.importNamed(hir, statement))) payload.is_type_only = true;
        },
        .export_decl => {
            const payload = &hir.export_payloads.items[hir.payloads.items[statement]];
            if (payload.decl != none or payload.is_namespace) continue;
            if (onlyTypes(hir, hir_mod.exportNamed(hir, statement))) payload.is_type_only = true;
        },
        else => {},
    };
}

fn onlyTypes(hir: *const hir_mod.Hir, specifiers: []const NodeId) bool {
    for (specifiers) |node| if (!hir_mod.importSpecifierOf(hir, node).is_type_only) return false;
    return specifiers.len > 0;
}

/// Takes out imported names without a use, and every import statement that is
/// left without names by that. `import {} from 'a'` and `import 'a'` stay.
pub fn dropUnused(
    gpa: std.mem.Allocator,
    hir: *hir_mod.Hir,
    interner: anytype,
    root: NodeId,
    options: js_emit.Options,
) !void {
    if (root == none) return;
    var uses: Uses = .empty;
    defer uses.deinit(gpa);
    const statements = hir_mod.blockStmts(hir, root);
    for (statements) |statement| {
        const payload = importWithNames(hir, statement) orelse continue;
        for ([_]NodeId{ payload.default_binding, payload.namespace_binding }) |binding| {
            if (nameOf(hir, binding)) |name| try uses.put(gpa, name, false);
        }
        for (hir_mod.importNamed(hir, statement)) |node| {
            const specifier = hir_mod.importSpecifierOf(hir, node);
            if (!specifier.is_type_only) try uses.put(gpa, specifier.local, false);
        }
    }
    if (uses.count() == 0) return;
    try countUses(gpa, hir, interner, root, options, &uses);

    for (statements) |statement| {
        const payload = importWithNames(hir, statement) orelse continue;
        var left = false;
        for ([_]*NodeId{ &payload.default_binding, &payload.namespace_binding }) |binding| {
            const name = nameOf(hir, binding.*) orelse continue;
            if (uses.get(name).?) left = true else binding.* = none;
        }
        for (hir_mod.importNamed(hir, statement)) |node| {
            const specifier = &hir.import_specifier_payloads.items[hir.payloads.items[node]];
            if (specifier.is_type_only) continue;
            if (uses.get(specifier.local).?) left = true else specifier.is_type_only = true;
        }
        if (!left) payload.is_type_only = true;
    }
}

fn importWithNames(hir: *hir_mod.Hir, statement: NodeId) ?*hir_mod.ImportPayload {
    if (hir.kindOf(statement) != .import_decl) return null;
    const payload = &hir.import_payloads.items[hir.payloads.items[statement]];
    if (payload.is_type_only or payload.is_require_equals or payload.import_equals != none) return null;
    if (payload.default_binding == none and payload.namespace_binding == none and payload.named_len == 0) return null;
    return payload;
}

fn nameOf(hir: *const hir_mod.Hir, node: NodeId) ?StringId {
    if (node == none or hir.kindOf(node) != .identifier) return null;
    return hir_mod.identifierOf(hir, node).name;
}

/// What the nodes of a file say about its import names. A name that is also
/// declared somewhere else needs its scopes looked at, which printing does.
const Survey = struct {
    hir: *const hir_mod.Hir,
    uses: *Uses,
    /// Identifiers that are not references to a value.
    names: std.DynamicBitSetUnmanaged,
    redeclared: bool = false,
    /// The module of `export { a }`, which names none.
    no_module: StringId,

    fn use(self: *Survey, name: StringId) void {
        if (self.uses.getPtr(name)) |used| used.* = true;
    }

    fn ignore(self: *Survey, node: NodeId) void {
        if (node != none) self.names.set(node);
    }

    fn declare(self: *Survey, node: NodeId) void {
        const name = nameOf(self.hir, node) orelse return;
        self.ignore(node);
        if (self.uses.contains(name)) self.redeclared = true;
    }

    /// `a` in `a.b.c`
    fn ignoreStart(self: *Survey, node: NodeId) void {
        var start = node;
        while (start != none and self.hir.kindOf(start) == .member_access) start = hir_mod.memberOf(self.hir, start).object;
        self.ignore(start);
    }

    fn visit(self: *Survey, node: NodeId) void {
        const hir = self.hir;
        switch (hir.kindOf(node)) {
            .import_decl => {
                const import = hir_mod.importOf(hir, node);
                self.ignore(import.default_binding);
                self.ignore(import.namespace_binding);
            },
            .export_decl => {
                const statement = hir_mod.exportOf(hir, node);
                if (statement.is_type_only or statement.module != self.no_module) return;
                for (hir_mod.exportNamed(hir, node)) |specifier| {
                    const names = hir_mod.importSpecifierOf(hir, specifier);
                    if (!names.is_type_only) self.use(names.imported);
                }
            },
            .var_decl, .let_decl, .const_decl => self.declare(hir_mod.varDeclOf(hir, node).name),
            .parameter => self.declare(hir_mod.parameterOf(hir, node).name),
            .fn_decl, .fn_expr, .arrow_fn => self.declare(hir_mod.fnDeclOf(hir, node).name),
            .class_decl, .class_expr => {
                const class = hir_mod.classOf(hir, node);
                self.declare(class.name);
                for (hir.childSlice(class.implements_start, class.implements_len)) |interface| self.ignoreStart(interface);
                if (class.extends == none or hir.kindOf(class.extends) != .type_ref) return;
                const qualifier = hir_mod.typeRefQualifier(hir, class.extends);
                if (qualifier.len == 0) {
                    self.use(hir_mod.typeRefOf(hir, class.extends).name);
                } else if (nameOf(hir, qualifier[0])) |name| self.use(name);
            },
            .enum_decl => {
                self.declare(hir_mod.enumOf(hir, node).name);
                for (hir_mod.enumMembers(hir, node)) |member| {
                    if (hir.kindOf(member) == .object_property) self.declare(hir_mod.objectPropertyOf(hir, member).key);
                }
            },
            .namespace_decl => self.declare(hir_mod.namespaceOf(hir, node).name),
            .type_alias_decl => self.ignore(hir_mod.typeAliasOf(hir, node).name),
            .interface_decl => {
                self.ignore(hir_mod.interfaceOf(hir, node).name);
                for (hir_mod.interfaceExtends(hir, node)) |interface| self.ignoreStart(interface);
            },
            .type_ref => for (hir_mod.typeRefQualifier(hir, node)) |part| self.ignore(part),
            .typeof_type => self.ignoreStart(hir_mod.typeofTypeOf(hir, node).operand),
            .object_property => {
                const property = hir_mod.objectPropertyOf(hir, node);
                if (!property.is_computed and !property.is_shorthand) self.ignore(property.key);
            },
            else => {},
        }
    }
};

fn countUses(
    gpa: std.mem.Allocator,
    hir: *const hir_mod.Hir,
    interner: anytype,
    root: NodeId,
    options: js_emit.Options,
    uses: *Uses,
) !void {
    var survey: Survey = .{ .hir = hir, .uses = uses, .names = try .initEmpty(gpa, hir.kinds.items.len), .no_module = interner.lookup("").? };
    defer survey.names.deinit(gpa);
    // Zero is no node.
    for (1..hir.kinds.items.len) |node| survey.visit(@intCast(node));
    var has_jsx = false;
    for (hir.kinds.items, 0..) |kind, index| switch (kind) {
        .identifier => if (!survey.names.isSet(index)) survey.use(hir_mod.identifierOf(hir, @intCast(index)).name),
        .jsx_element, .jsx_self_closing, .jsx_fragment => has_jsx = true,
        else => {},
    };
    if (survey.redeclared) {
        var values = uses.valueIterator();
        while (values.next()) |used| used.* = false;
        try js_emit.countImportUses(gpa, hir, interner, root, options, uses);
    }
    // These are not in the tree. The printer may write its own helpers instead.
    if (has_jsx and options.jsx_runtime == .classic) {
        for ([_][]const u8{ options.jsx_factory, options.jsx_fragment_factory }) |factory| {
            const start = factory[0 .. std.mem.indexOfScalar(u8, factory, '.') orelse factory.len];
            if (interner.lookup(start)) |name| survey.use(name);
        }
    }
}
