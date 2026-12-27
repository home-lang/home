//! Compares the written types of repeated global variables.
//!
//! Type packages that must also work beside `lib.dom` declare a global as
//! "whatever `globalThis` already has, otherwise this shape":
//!
//!     declare var X: UseLibDomIfAvailable<"X", { new (): X }>;
//!
//! where the alias is a conditional over `typeof globalThis`. The checker
//! does not model `typeof globalThis` with every global of the Program, but
//! the binder knows all of them, so such a type is reduced here from its
//! syntax. Every answer is conservative: what cannot be decided is left to
//! the type relation.
const std = @import("std");
const hir = @import("hir");
const binder = @import("binder");
const ts_driver = @import("ts_driver");
const program = @import("ts_program.zig");

const BoundGlobals = program.BoundGlobals;
const File = program.File;
const Compilation = ts_driver.Compilation;

pub const TypeNode = struct {
    file: *const File,
    node: hir.NodeId,

    fn compilation(self: TypeNode) *const Compilation {
        return self.file.compilation.?;
    }

    fn text(self: TypeNode) []const u8 {
        const span = self.compilation().hir.spanOf(self.node);
        return std.mem.trim(u8, self.file.source[span.start..span.end], " \t\r\n");
    }
};

const Reduced = union(enum) {
    /// The type is what this node spells.
    node: TypeNode,
    /// The type is the declared type of this global.
    global: hir.StringId,
    unknown,
};

const Binding = struct { name: hir.StringId, value: Reduced };
const max_depth = 16;

pub const Comparison = struct {
    globals: *const BoundGlobals,
    files: []const *File,

    /// Whether `current` certainly repeats the type `prior` gave global `name`.
    pub fn repeats(self: Comparison, name: hir.StringId, prior: TypeNode, current: TypeNode) bool {
        return switch (self.reduce(current, &.{}, 0)) {
            .global => |global| global == name,
            .node => |node| prior.node != hir.none_node_id and switch (self.reduce(prior, &.{}, 0)) {
                .node => |prior_node| self.sameType(prior_node, node, 0),
                .global, .unknown => false,
            },
            .unknown => false,
        };
    }

    fn reduce(self: Comparison, type_node: TypeNode, bindings: []const Binding, depth: u8) Reduced {
        if (depth >= max_depth) return .unknown;
        const c = type_node.compilation();
        switch (c.hir.kindOf(type_node.node)) {
            .type_ref => {
                const reference = hir.typeRefOf(&c.hir, type_node.node);
                if (reference.import_module != null) return .unknown;
                if (boundValue(c, type_node.node, bindings)) |value| return value;
                const alias = self.aliasDeclaration(type_node) orelse
                    return if (bindings.len == 0) .{ .node = type_node } else .unknown;
                const alias_c = alias.compilation();
                const payload = hir.typeAliasOf(&alias_c.hir, alias.node);
                const parameters = alias_c.hir.childSlice(payload.type_params_start, payload.type_params_len);
                const arguments = hir.typeRefArgs(&c.hir, type_node.node);
                var next: [8]Binding = undefined;
                if (parameters.len != arguments.len or parameters.len > next.len) return .unknown;
                for (parameters, arguments, next[0..parameters.len]) |parameter, argument, *binding| {
                    if (alias_c.hir.kindOf(parameter) != .type_parameter) return .unknown;
                    const value = boundValue(c, argument, bindings) orelse
                        if (bindings.len == 0) Reduced{ .node = .{ .file = type_node.file, .node = argument } } else return .unknown;
                    binding.* = .{ .name = hir.typeParameterOf(&alias_c.hir, parameter).name, .value = value };
                }
                return self.reduce(.{ .file = alias.file, .node = payload.aliased }, next[0..parameters.len], depth + 1);
            },
            .conditional_type => {
                const conditional = hir.conditionalTypeOf(&c.hir, type_node.node);
                var next: [16]Binding = undefined;
                if (bindings.len >= next.len) return .unknown;
                @memcpy(next[0..bindings.len], bindings);
                var count = bindings.len;
                const holds = self.conditionHolds(type_node.file, conditional, bindings, &next, &count, depth) orelse return .unknown;
                const branch = if (holds) conditional.true_branch else conditional.false_branch;
                const visible = if (holds) next[0..count] else bindings;
                return self.reduce(.{ .file = type_node.file, .node = branch }, visible, depth + 1);
            },
            else => return if (bindings.len == 0 or booleanText(type_node) != null) .{ .node = type_node } else .unknown,
        }
    }

    fn conditionHolds(
        self: Comparison,
        file: *const File,
        conditional: hir.ConditionalTypePayload,
        bindings: []const Binding,
        out: *[16]Binding,
        count: *usize,
        depth: u8,
    ) ?bool {
        const c = file.compilation.?;
        if (!namesGlobalThis(c, conditional.check)) {
            const check = switch (self.reduce(.{ .file = file, .node = conditional.check }, bindings, depth + 1)) {
                .node => |node| booleanText(node) orelse return null,
                .global, .unknown => return null,
            };
            return check == (booleanText(.{ .file = file, .node = conditional.extends }) orelse return null);
        }
        switch (c.hir.kindOf(conditional.extends)) {
            .object_type => {
                for (hir.objectTypeMembers(&c.hir, conditional.extends)) |raw| {
                    if (c.hir.kindOf(raw) != .interface_member) return null;
                    const member = hir.interfaceMemberOf(&c.hir, raw);
                    if (member.is_method or member.type_node == hir.none_node_id) return null;
                    if (!self.bindMember(c, member.type_node, member.name, out, count)) return null;
                }
                for (hir.objectTypeMembers(&c.hir, conditional.extends)) |raw| {
                    const member = hir.interfaceMemberOf(&c.hir, raw);
                    if (!member.is_optional and !self.globalThisHas(member.name)) return false;
                }
                return true;
            },
            .mapped_type => {
                const mapped = hir.mappedTypeOf(&c.hir, conditional.extends);
                if (mapped.remap != hir.none_node_id or mapped.optional != 0 or mapped.value == hir.none_node_id) return null;
                const key = boundValue(c, mapped.constraint, bindings) orelse
                    Reduced{ .node = .{ .file = file, .node = mapped.constraint } };
                if (key != .node or key.node.compilation().hir.kindOf(key.node.node) != .type_literal) return null;
                const quoted = key.node.text();
                if (quoted.len < 2 or (quoted[0] != '"' and quoted[0] != '\'') or std.mem.indexOfScalar(u8, quoted, '\\') != null) return null;
                const name = c.interner.lookup(quoted[1 .. quoted.len - 1]) orelse return false;
                if (!self.bindMember(c, mapped.value, name, out, count)) return null;
                return self.globalThisHas(name);
            },
            else => return null,
        }
    }

    /// A member of the pattern asks for nothing (`any`) or infers the
    /// property's own type.
    fn bindMember(self: Comparison, c: *const Compilation, node: hir.NodeId, name: hir.StringId, out: *[16]Binding, count: *usize) bool {
        _ = self;
        switch (c.hir.kindOf(node)) {
            .infer_type => {
                const inferred = hir.inferTypeOf(&c.hir, node);
                if (inferred.constraint != hir.none_node_id or count.* >= out.len) return false;
                for (out[0..count.*]) |known| if (known.name == inferred.name) return false;
                out[count.*] = .{ .name = inferred.name, .value = .{ .global = name } };
                count.* += 1;
                return true;
            },
            .type_ref => {
                const reference = hir.typeRefOf(&c.hir, node);
                return reference.qualifier_len == 0 and std.mem.eql(u8, c.interner.get(reference.name), "any");
            },
            else => return false,
        }
    }

    fn globalThisHas(self: Comparison, name: hir.StringId) bool {
        for (self.globals.lookup(name, .value)) |owner| {
            const c = owner.file.compilation orelse continue;
            for (owner.symbol.decls.items) |node| switch (c.hir.kindOf(node)) {
                .var_decl, .fn_decl => return true,
                else => {},
            };
        }
        return false;
    }

    /// Whether two written types are the same type: equal syntax whose names
    /// are the same globals. Members compare by name, in any order.
    fn sameType(self: Comparison, a: TypeNode, b: TypeNode, depth: u8) bool {
        if (depth >= max_depth) return false;
        if (a.node == hir.none_node_id or b.node == hir.none_node_id) return a.node == b.node;
        const ac = a.compilation();
        const bc = b.compilation();
        const kind = ac.hir.kindOf(a.node);
        if (kind != bc.hir.kindOf(b.node)) return false;
        switch (kind) {
            .type_ref => {
                const ar = hir.typeRefOf(&ac.hir, a.node);
                const br = hir.typeRefOf(&bc.hir, b.node);
                if (ar.import_module != null or br.import_module != null) return false;
                if (!self.sameTypes(a.file, hir.typeRefArgs(&ac.hir, a.node), b.file, hir.typeRefArgs(&bc.hir, b.node), depth)) return false;
                if (ar.name == br.name and ar.qualifier_len == 0 and br.qualifier_len == 0) {
                    const left = typeParameterPosition(ac, a.node, ar.name);
                    const right = typeParameterPosition(bc, b.node, br.name);
                    if (left != null or right != null) return left != null and right != null and std.meta.eql(left.?, right.?);
                    if (isPrimitiveName(ac.interner.get(ar.name))) return true;
                    if (self.namesGlobalType(ac, a.node, ar.name) and self.namesGlobalType(bc, b.node, br.name)) return true;
                }
                return self.sameInterface(a, b, depth);
            },
            .type_literal => return std.mem.eql(u8, a.text(), b.text()),
            .array_type => return self.sameType(
                .{ .file = a.file, .node = hir.arrayTypeOf(&ac.hir, a.node).element },
                .{ .file = b.file, .node = hir.arrayTypeOf(&bc.hir, b.node).element },
                depth + 1,
            ),
            .union_type => return self.sameTypes(a.file, hir.unionTypeMembers(&ac.hir, a.node), b.file, hir.unionTypeMembers(&bc.hir, b.node), depth),
            .fn_type, .constructor_type => {
                const af = hir.fnTypeOf(&ac.hir, a.node);
                const bf = hir.fnTypeOf(&bc.hir, b.node);
                if (!self.sameTypeParameters(
                    a.file,
                    ac.hir.childSlice(af.type_params_start, af.type_params_len),
                    b.file,
                    bc.hir.childSlice(bf.type_params_start, bf.type_params_len),
                    depth,
                )) return false;
                if (af.params_len != bf.params_len or af.is_constructor != bf.is_constructor or af.is_abstract_constructor != bf.is_abstract_constructor) return false;
                for (ac.hir.childSlice(af.params_start, af.params_len), bc.hir.childSlice(bf.params_start, bf.params_len)) |ap, bp| {
                    if (ac.hir.kindOf(ap) != .parameter or bc.hir.kindOf(bp) != .parameter) return false;
                    const left = hir.parameterOf(&ac.hir, ap);
                    const right = hir.parameterOf(&bc.hir, bp);
                    if (left.flags.is_optional != right.flags.is_optional or left.flags.is_rest != right.flags.is_rest or
                        !self.sameType(.{ .file = a.file, .node = left.type_annotation }, .{ .file = b.file, .node = right.type_annotation }, depth + 1)) return false;
                }
                return self.sameType(.{ .file = a.file, .node = af.return_type }, .{ .file = b.file, .node = bf.return_type }, depth + 1);
            },
            .object_type => return self.sameMembers(
                a.file,
                hir.objectTypeMembers(&ac.hir, a.node),
                b.file,
                hir.objectTypeMembers(&bc.hir, b.node),
                depth,
            ),
            else => return false,
        }
    }

    fn sameMembers(self: Comparison, a_file: *const File, left: []const hir.NodeId, b_file: *const File, right: []const hir.NodeId, depth: u8) bool {
        const ac = a_file.compilation.?;
        const bc = b_file.compilation.?;
        if (left.len != right.len) return false;
        for (left, 0..) |member, index| {
            if (ac.hir.kindOf(member) != .interface_member) return false;
            const am = hir.interfaceMemberOf(&ac.hir, member);
            // Overloads keep their order, so match the same occurrence.
            var occurrence: usize = 0;
            for (left[0..index]) |earlier| {
                if (hir.interfaceMemberOf(&ac.hir, earlier).name == am.name) occurrence += 1;
            }
            const other = for (right) |candidate| {
                if (bc.hir.kindOf(candidate) != .interface_member) return false;
                if (hir.interfaceMemberOf(&bc.hir, candidate).name != am.name) continue;
                if (occurrence == 0) break hir.interfaceMemberOf(&bc.hir, candidate);
                occurrence -= 1;
            } else return false;
            if (am.is_optional != other.is_optional or am.is_readonly != other.is_readonly or am.is_method != other.is_method or
                !self.sameType(.{ .file = a_file, .node = am.type_node }, .{ .file = b_file, .node = other.type_node }, depth + 1)) return false;
        }
        return true;
    }

    /// Two different interfaces are the same type when their members and the
    /// interfaces they extend are.
    fn sameInterface(self: Comparison, a: TypeNode, b: TypeNode, depth: u8) bool {
        const left = self.interfaceDeclaration(a, depth) orelse return false;
        const right = self.interfaceDeclaration(b, depth) orelse return false;
        const ac = left.compilation();
        const bc = right.compilation();
        const ai = hir.interfaceOf(&ac.hir, left.node);
        const bi = hir.interfaceOf(&bc.hir, right.node);
        return self.sameTypeParameters(
            left.file,
            ac.hir.childSlice(ai.type_params_start, ai.type_params_len),
            right.file,
            bc.hir.childSlice(bi.type_params_start, bi.type_params_len),
            depth,
        ) and self.sameTypes(
            left.file,
            ac.hir.childSlice(ai.extends_start, ai.extends_len),
            right.file,
            bc.hir.childSlice(bi.extends_start, bi.extends_len),
            depth,
        ) and self.sameMembers(
            left.file,
            ac.hir.childSlice(ai.members_start, ai.members_len),
            right.file,
            bc.hir.childSlice(bi.members_start, bi.members_len),
            depth,
        );
    }

    /// The interface a reference names, when all of its declarations agree
    /// and every type argument is written out.
    fn interfaceDeclaration(self: Comparison, reference: TypeNode, depth: u8) ?TypeNode {
        const c = reference.compilation();
        const payload = hir.typeRefOf(&c.hir, reference.node);
        var found: ?TypeNode = null;
        if (payload.qualifier_len == 0 and self.namesGlobalType(c, reference.node, payload.name)) {
            for (self.globals.lookup(payload.name, .type)) |owner| {
                const declaration = onlyDeclaration(owner.file, owner.symbol, .interface_decl) orelse return null;
                // A merged interface has the members of each declaration.
                // Only repeated declarations are the same as one of them.
                if (found) |known| {
                    if (depth + 1 >= max_depth or !self.sameDeclaredMembers(known, declaration, depth + 1)) return null;
                } else found = declaration;
            }
        } else found = self.typeDeclaration(reference, .interface_decl);
        const declaration = found orelse return null;
        const declared = hir.interfaceOf(&declaration.compilation().hir, declaration.node);
        return if (declared.type_params_len == payload.args_len) declaration else null;
    }

    fn sameDeclaredMembers(self: Comparison, a: TypeNode, b: TypeNode, depth: u8) bool {
        const ac = a.compilation();
        const bc = b.compilation();
        const ai = hir.interfaceOf(&ac.hir, a.node);
        const bi = hir.interfaceOf(&bc.hir, b.node);
        return self.sameTypes(a.file, ac.hir.childSlice(ai.extends_start, ai.extends_len), b.file, bc.hir.childSlice(bi.extends_start, bi.extends_len), depth) and
            self.sameMembers(a.file, ac.hir.childSlice(ai.members_start, ai.members_len), b.file, bc.hir.childSlice(bi.members_start, bi.members_len), depth);
    }

    fn sameTypeParameters(self: Comparison, a_file: *const File, a: []const hir.NodeId, b_file: *const File, b: []const hir.NodeId, depth: u8) bool {
        const ac = a_file.compilation.?;
        const bc = b_file.compilation.?;
        if (a.len != b.len) return false;
        for (a, b) |left, right| {
            if (ac.hir.kindOf(left) != .type_parameter or bc.hir.kindOf(right) != .type_parameter) return false;
            const ap = hir.typeParameterOf(&ac.hir, left);
            const bp = hir.typeParameterOf(&bc.hir, right);
            if (ap.name != bp.name or
                !self.sameType(.{ .file = a_file, .node = ap.constraint }, .{ .file = b_file, .node = bp.constraint }, depth + 1) or
                !self.sameType(.{ .file = a_file, .node = ap.default }, .{ .file = b_file, .node = bp.default }, depth + 1)) return false;
        }
        return true;
    }

    fn sameTypes(self: Comparison, a_file: *const File, a: []const hir.NodeId, b_file: *const File, b: []const hir.NodeId, depth: u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| {
            if (!self.sameType(.{ .file = a_file, .node = left }, .{ .file = b_file, .node = right }, depth + 1)) return false;
        }
        return true;
    }

    /// Whether an unqualified type name written at `node` means the global.
    pub fn namesGlobalType(self: Comparison, c: *const Compilation, node: hir.NodeId, name: hir.StringId) bool {
        if (self.globals.lookup(name, .type).len == 0) return false;
        var scope: ?*const binder.Scope = enclosingScope(c, node);
        while (scope) |candidate| : (scope = candidate.parent) {
            const is_global = if (candidate == c.module.root)
                !program.Program.boundSourceIsExternalModule(c)
            else
                program.Program.boundScopeIsGlobalAugmentation(c, candidate);
            if (is_global and candidate.types.contains(name)) return true;
            if (!is_global and (candidate.types.contains(name) or
                (if (candidate.values.get(name)) |symbol| symbol.flags.is_import else false))) return false;
        }
        return true;
    }

    fn aliasDeclaration(self: Comparison, reference: TypeNode) ?TypeNode {
        return self.typeDeclaration(reference, .type_alias_decl);
    }

    /// The one declaration of `kind` a reference names. Null for any other type.
    fn typeDeclaration(self: Comparison, reference_node: TypeNode, kind: hir.NodeKind) ?TypeNode {
        const c = reference_node.compilation();
        const reference = hir.typeRefOf(&c.hir, reference_node.node);
        const qualifiers = hir.typeRefQualifier(&c.hir, reference_node.node);
        if (qualifiers.len == 0) {
            var scope: ?*const binder.Scope = enclosingScope(c, reference_node.node);
            while (scope) |candidate| : (scope = candidate.parent) {
                if (candidate.types.get(reference.name)) |symbol| return onlyDeclaration(reference_node.file, symbol, kind);
            }
            const owners = self.globals.lookup(reference.name, .type);
            return if (owners.len == 1) onlyDeclaration(owners[0].file, owners[0].symbol, kind) else null;
        }
        for (qualifiers) |qualifier| if (c.hir.kindOf(qualifier) != .identifier) return null;
        const root = hir.identifierOf(&c.hir, qualifiers[0]).name;
        const specifier = self.globalModuleAlias(root) orelse return null;
        // `declare module "m"` blocks in any file contribute to the module.
        var found: ?TypeNode = null;
        for (self.files) |file| {
            if (!file.present or file.redirect_target != null) continue;
            const module_c = file.compilation orelse continue;
            for (module_c.module.scopes.items) |module_scope| {
                if (module_scope.kind != .namespace or module_c.hir.kindOf(module_scope.introducing_node) != .namespace_decl) continue;
                const namespace = hir.namespaceOf(&module_c.hir, module_scope.introducing_node);
                if (!namespace.is_string_named or namespace.name == hir.none_node_id) continue;
                const name_span = module_c.hir.spanOf(namespace.name);
                if (!std.mem.eql(u8, std.mem.trim(u8, file.source[name_span.start..name_span.end], "\"' \t\r\n"), specifier)) continue;
                const symbol = memberType(module_c, module_scope, c, qualifiers[1..], reference.name) orelse continue;
                if (found != null) return null;
                found = onlyDeclaration(file, symbol, kind) orelse return null;
            }
        }
        return found;
    }

    /// The type `A.B.Name` below a module block, following every fragment of
    /// each namespace. Null when none or several fragments declare it.
    fn memberType(
        c: *const Compilation,
        scope: *const binder.Scope,
        path_c: *const Compilation,
        path: []const hir.NodeId,
        name: hir.StringId,
    ) ?*const binder.Symbol {
        if (path.len == 0) return scope.types.get(name);
        const symbol = scope.namespaces.get(hir.identifierOf(&path_c.hir, path[0]).name) orelse return null;
        var found: ?*const binder.Symbol = null;
        for (symbol.decls.items) |declaration| {
            for (c.module.scopes.items) |candidate| {
                if (candidate.introducing_node != declaration) continue;
                const member = memberType(c, candidate, path_c, path[1..], name) orelse continue;
                if (found != null and found.? != member) return null;
                found = member;
            }
        }
        return found;
    }

    /// The module a global stands for:
    /// `import * as M from "m"; declare global { export import Name = M; }`.
    fn globalModuleAlias(self: Comparison, name: hir.StringId) ?[]const u8 {
        for (self.files) |file| {
            if (!file.present or file.redirect_target != null) continue;
            const c = file.compilation orelse continue;
            if (c.hir.kindOf(c.root) != .block_stmt) continue;
            for (c.module.scopes.items) |scope| {
                if (!program.Program.boundScopeIsGlobalAugmentation(c, scope)) continue;
                for (hir.namespaceBody(&c.hir, scope.introducing_node)) |raw| {
                    const node = if (c.hir.kindOf(raw) == .export_decl) hir.exportOf(&c.hir, raw).decl else raw;
                    if (node == hir.none_node_id or c.hir.kindOf(node) != .import_decl) continue;
                    const alias = hir.importOf(&c.hir, node);
                    if (alias.default_binding == hir.none_node_id or c.hir.kindOf(alias.default_binding) != .identifier or
                        hir.identifierOf(&c.hir, alias.default_binding).name != name) continue;
                    if (alias.import_equals == hir.none_node_id or c.hir.kindOf(alias.import_equals) != .type_ref) return null;
                    const target = hir.typeRefOf(&c.hir, alias.import_equals);
                    if (target.qualifier_len != 0) return null;
                    for (hir.blockStmts(&c.hir, c.root)) |statement| {
                        if (c.hir.kindOf(statement) != .import_decl) continue;
                        const import = hir.importOf(&c.hir, statement);
                        const binding = if (import.is_require_equals) import.default_binding else import.namespace_binding;
                        if (binding != hir.none_node_id and c.hir.kindOf(binding) == .identifier and
                            hir.identifierOf(&c.hir, binding).name == target.name) return c.interner.get(import.module);
                    }
                    return null;
                }
            }
        }
        return null;
    }
};

fn boundValue(c: *const Compilation, node: hir.NodeId, bindings: []const Binding) ?Reduced {
    if (c.hir.kindOf(node) != .type_ref) return null;
    const reference = hir.typeRefOf(&c.hir, node);
    if (reference.qualifier_len != 0 or reference.args_len != 0) return null;
    var index = bindings.len;
    while (index > 0) {
        index -= 1;
        if (bindings[index].name == reference.name) return bindings[index].value;
    }
    return null;
}

fn onlyDeclaration(file: *const File, symbol: *const binder.Symbol, kind: hir.NodeKind) ?TypeNode {
    const c = file.compilation.?;
    if (symbol.decls.items.len != 1 or c.hir.kindOf(symbol.decls.items[0]) != kind) return null;
    return .{ .file = file, .node = symbol.decls.items[0] };
}

/// Where the type parameter `name` seen from `node` is declared: how many
/// generic declarations out, and its index there.
fn typeParameterPosition(c: *const Compilation, node: hir.NodeId, name: hir.StringId) ?struct { level: usize, index: usize } {
    var level: usize = 0;
    var current = c.hir.parentOf(node);
    while (current != hir.none_node_id) : (current = c.hir.parentOf(current)) {
        const parameters = switch (c.hir.kindOf(current)) {
            .fn_type, .constructor_type => blk: {
                const function = hir.fnTypeOf(&c.hir, current);
                break :blk c.hir.childSlice(function.type_params_start, function.type_params_len);
            },
            .interface_decl => blk: {
                const interface = hir.interfaceOf(&c.hir, current);
                break :blk c.hir.childSlice(interface.type_params_start, interface.type_params_len);
            },
            else => continue,
        };
        if (parameters.len == 0) continue;
        for (parameters, 0..) |parameter, index| {
            if (c.hir.kindOf(parameter) == .type_parameter and hir.typeParameterOf(&c.hir, parameter).name == name)
                return .{ .level = level, .index = index };
        }
        level += 1;
    }
    return null;
}

fn enclosingScope(c: *const Compilation, node: hir.NodeId) *const binder.Scope {
    var current = c.hir.parentOf(node);
    while (current != hir.none_node_id) : (current = c.hir.parentOf(current)) {
        for (c.module.scopes.items) |scope| if (scope.introducing_node == current) return scope;
    }
    return c.module.root;
}

fn namesGlobalThis(c: *const Compilation, node: hir.NodeId) bool {
    if (c.hir.kindOf(node) != .typeof_type) return false;
    const operand = hir.typeofTypeOf(&c.hir, node).operand;
    const name = switch (c.hir.kindOf(operand)) {
        .identifier => hir.identifierOf(&c.hir, operand).name,
        .type_ref => blk: {
            const reference = hir.typeRefOf(&c.hir, operand);
            if (reference.qualifier_len != 0 or reference.args_len != 0) return false;
            break :blk reference.name;
        },
        else => return false,
    };
    return std.mem.eql(u8, c.interner.get(name), "globalThis");
}

fn booleanText(node: TypeNode) ?bool {
    const text = node.text();
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return null;
}

fn isPrimitiveName(name: []const u8) bool {
    const names = std.StaticStringMap(void).initComptime(.{
        .{"any"},    .{"unknown"}, .{"never"},     .{"string"}, .{"number"}, .{"boolean"},
        .{"bigint"}, .{"symbol"},  .{"undefined"}, .{"null"},   .{"void"},   .{"object"},
    });
    return names.has(name);
}
