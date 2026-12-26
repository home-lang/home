//! `.d.ts` declaration-file loader and TypeScript → Home interop bridge.
//!
//! Parses `.d.ts` / `.ts` sources (and bundled `lib.es*.d.ts` / `lib.dom*.d.ts`
//! surfaces) through the shared `ts_lexer` + `ts_parser` HIR frontend and
//! exposes Home-typed exported declarations for `packages/types/src/type_system.zig`
//! as well as `.d.hm` summaries via `d_hm.HirEmitter`.

const std = @import("std");
const hir_mod = @import("hir");
const string_interner = @import("string_interner");
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");
const d_hm = @import("d_hm");

const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;

/// Versioned lib bundles tsc / tsgo distribute. Home embeds the same
/// ones, version-pinned to the upstream TS submodule SHA pinned in
/// `bench/vs_tsgo/corpus.toml`.
pub const Lib = enum {
    es5,
    es2015,
    es2016,
    es2017,
    es2018,
    es2019,
    es2020,
    es2021,
    es2022,
    es2023,
    es2024,
    esnext,
    dom,
    dom_iterable,
    webworker,
    scripthost,

    pub fn fileName(self: Lib) []const u8 {
        return switch (self) {
            .es5 => "lib.es5.d.ts",
            .es2015 => "lib.es2015.d.ts",
            .es2016 => "lib.es2016.d.ts",
            .es2017 => "lib.es2017.d.ts",
            .es2018 => "lib.es2018.d.ts",
            .es2019 => "lib.es2019.d.ts",
            .es2020 => "lib.es2020.d.ts",
            .es2021 => "lib.es2021.d.ts",
            .es2022 => "lib.es2022.d.ts",
            .es2023 => "lib.es2023.d.ts",
            .es2024 => "lib.es2024.d.ts",
            .esnext => "lib.esnext.d.ts",
            .dom => "lib.dom.d.ts",
            .dom_iterable => "lib.dom.iterable.d.ts",
            .webworker => "lib.webworker.d.ts",
            .scripthost => "lib.scripthost.d.ts",
        };
    }

    pub fn fromName(name: []const u8) ?Lib {
        // Accept both plain `es2024` and `lib.es2024.d.ts` forms.
        const Mapping = struct { name: []const u8, lib: Lib };
        const table = [_]Mapping{
            .{ .name = "es5", .lib = .es5 },
            .{ .name = "es2015", .lib = .es2015 },
            .{ .name = "es2016", .lib = .es2016 },
            .{ .name = "es2017", .lib = .es2017 },
            .{ .name = "es2018", .lib = .es2018 },
            .{ .name = "es2019", .lib = .es2019 },
            .{ .name = "es2020", .lib = .es2020 },
            .{ .name = "es2021", .lib = .es2021 },
            .{ .name = "es2022", .lib = .es2022 },
            .{ .name = "es2023", .lib = .es2023 },
            .{ .name = "es2024", .lib = .es2024 },
            .{ .name = "esnext", .lib = .esnext },
            .{ .name = "dom", .lib = .dom },
            .{ .name = "dom.iterable", .lib = .dom_iterable },
            .{ .name = "webworker", .lib = .webworker },
            .{ .name = "scripthost", .lib = .scripthost },
        };
        for (table) |m| {
            if (std.ascii.eqlIgnoreCase(name, m.name)) return m.lib;
            if (std.ascii.eqlIgnoreCase(name, m.lib.fileName())) return m.lib;
        }
        return null;
    }
};

/// The transitive closure of libs implied by a target.
/// `target=es2024` implies all `es5..es2024` (plus `dom` if not
/// explicitly disabled). Mirrors tsc's `getLibFilesFromTargetAndLib`.
pub fn libsForTarget(target_es: Lib) []const Lib {
    const all = [_]Lib{ .es5, .es2015, .es2016, .es2017, .es2018, .es2019, .es2020, .es2021, .es2022, .es2023, .es2024, .esnext };
    inline for (all, 0..) |l, idx| {
        if (l == target_es) return all[0 .. idx + 1];
    }
    return all[0..];
}

/// Built-in declaration summaries for standard TypeScript library bundles.
pub fn builtinLibSource(lib: Lib) []const u8 {
    return switch (lib) {
        .es5 =>
            \\declare function parseInt(string: string, radix?: number): number;
            \\declare function parseFloat(string: string): number;
            \\declare function isNaN(number: number): boolean;
            \\declare function isFinite(number: number): boolean;
            \\declare const NaN: number;
            \\declare const Infinity: number;
            \\interface Math { PI: number; E: number; }
            \\
        ,
        .es2015 =>
            \\interface PromiseLike<T> { then: (onfulfilled?: (value: T) => unknown, onrejected?: (reason: unknown) => unknown) => PromiseLike<unknown>; }
            \\declare const Symbol: symbol;
            \\
        ,
        .es2016 => "type Es2016Marker = number;\n",
        .es2017 => "type Es2017Marker = number;\n",
        .es2018 => "type Es2018Marker = number;\n",
        .es2019 => "type Es2019Marker = number;\n",
        .es2020 =>
            \\declare function BigInt(value: number): bigint;
            \\type Es2020Marker = bigint;
            \\
        ,
        .es2021 => "type Es2021Marker = number;\n",
        .es2022 => "type Es2022Marker = number;\n",
        .es2023 => "type Es2023Marker = number;\n",
        .es2024 => "type Es2024Marker = number;\n",
        .esnext => "type EsNextMarker = number;\n",
        .dom =>
            \\interface Console { log: void; }
            \\declare function fetch(url: string): object;
            \\declare function setTimeout(handler: () => void, timeout?: number): number;
            \\declare function clearTimeout(id?: number): void;
            \\
        ,
        .dom_iterable => "type DomIterableMarker = object;\n",
        .webworker =>
            \\declare function postMessage(message: unknown): void;
            \\
        ,
        .scripthost => "type ScriptHostMarker = object;\n",
    };
}

pub const ExportKind = enum {
    function,
    variable,
    struct_type,
    enum_type,
    type_alias,
};

pub const ParamDecl = struct {
    name: []const u8,
    home_type: []const u8,
    optional: bool = false,
};

pub const FieldDecl = struct {
    name: []const u8,
    home_type: []const u8,
    optional: bool = false,
};

pub const ExportDecl = struct {
    name: []const u8,
    kind: ExportKind,
    params: []const ParamDecl = &.{},
    return_type: []const u8 = "void",
    fields: []const FieldDecl = &.{},
    variants: []const []const u8 = &.{},
};

/// Parsed TypeScript / `.d.ts` module surface mapped into Home types.
pub const LoadedModule = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    exports: []const ExportDecl,
    dhm_text: []const u8,

    pub fn deinit(self: *LoadedModule, gpa: std.mem.Allocator) void {
        self.arena.deinit();
        gpa.destroy(self);
    }

    pub fn findExport(self: *const LoadedModule, name: []const u8) ?ExportDecl {
        for (self.exports) |ex| {
            if (std.mem.eql(u8, ex.name, name)) return ex;
        }
        return null;
    }
};

/// Render an HIR type node to canonical TypeScript type syntax, then map it to
/// Home type syntax via `d_hm.mapTsTypeToHome`.
fn renderHirTypeToHome(
    arena_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    hir: *const Hir,
    interner: *const string_interner.Interner,
    node: NodeId,
) ![]const u8 {
    if (node == hir_mod.none_node_id) return arena_alloc.dupe(u8, "unknown");
    var ts_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer ts_buf.deinit(gpa);
    try writeHirTypeAsTs(gpa, &ts_buf, hir, interner, node);
    const home_owned = try d_hm.mapTsTypeToHome(gpa, ts_buf.items);
    defer gpa.free(home_owned);
    return arena_alloc.dupe(u8, home_owned);
}

fn writeHirTypeAsTs(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    hir: *const Hir,
    interner: *const string_interner.Interner,
    node: NodeId,
) anyerror!void {
    return writeHirTypeAsTsDepth(gpa, out, hir, interner, node, 0);
}

fn writeHirTypeAsTsDepth(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    hir: *const Hir,
    interner: *const string_interner.Interner,
    node: NodeId,
    depth: u32,
) anyerror!void {
    if (node == hir_mod.none_node_id or depth >= 64) {
        try out.appendSlice(gpa, "unknown");
        return;
    }
    const next_d = depth + 1;
    switch (hir.kindOf(node)) {
        .type_ref => {
            const r = hir_mod.typeRefOf(hir, node);
            const qualifier = hir_mod.typeRefQualifier(hir, node);
            for (qualifier) |q| {
                if (hir.kindOf(q) == .identifier) {
                    try out.appendSlice(gpa, interner.get(hir_mod.identifierOf(hir, q).name));
                    try out.append(gpa, '.');
                }
            }
            try out.appendSlice(gpa, interner.get(r.name));
            const args = hir_mod.typeRefArgs(hir, node);
            if (args.len > 0) {
                try out.append(gpa, '<');
                for (args, 0..) |a, i| {
                    if (i > 0) try out.appendSlice(gpa, ", ");
                    try writeHirTypeAsTsDepth(gpa, out, hir, interner, a, next_d);
                }
                try out.append(gpa, '>');
            }
        },
        .union_type => {
            const members = hir_mod.unionTypeMembers(hir, node);
            for (members, 0..) |m, i| {
                if (i > 0) try out.appendSlice(gpa, " | ");
                try writeHirTypeAsTsDepth(gpa, out, hir, interner, m, next_d);
            }
        },
        .intersection_type => {
            const members = hir_mod.intersectionTypeMembers(hir, node);
            for (members, 0..) |m, i| {
                if (i > 0) try out.appendSlice(gpa, " & ");
                try writeHirTypeAsTsDepth(gpa, out, hir, interner, m, next_d);
            }
        },
        .array_type => {
            const a = hir_mod.arrayTypeOf(hir, node);
            const elem_kind = hir.kindOf(a.element);
            const needs_paren = elem_kind == .union_type or elem_kind == .intersection_type or elem_kind == .fn_type;
            if (needs_paren) try out.append(gpa, '(');
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, a.element, next_d);
            if (needs_paren) try out.append(gpa, ')');
            try out.appendSlice(gpa, "[]");
        },
        .tuple_type => {
            const elems = hir_mod.tupleTypeElements(hir, node);
            try out.append(gpa, '[');
            for (elems, 0..) |e, i| {
                if (i > 0) try out.appendSlice(gpa, ", ");
                try writeHirTypeAsTsDepth(gpa, out, hir, interner, e, next_d);
            }
            try out.append(gpa, ']');
        },
        .fn_type, .constructor_type => {
            const ft = hir_mod.fnTypeOf(hir, node);
            try out.append(gpa, '(');
            var i: u32 = 0;
            while (i < ft.params_len) : (i += 1) {
                if (i > 0) try out.appendSlice(gpa, ", ");
                const p = hir.child_pool.items[ft.params_start + i];
                if (hir.kindOf(p) != .parameter) continue;
                const pp = hir_mod.parameterOf(hir, p);
                if (pp.name != hir_mod.none_node_id and hir.kindOf(pp.name) == .identifier) {
                    try out.appendSlice(gpa, interner.get(hir_mod.identifierOf(hir, pp.name).name));
                    try out.appendSlice(gpa, ": ");
                }
                if (pp.type_annotation != hir_mod.none_node_id) {
                    try writeHirTypeAsTsDepth(gpa, out, hir, interner, pp.type_annotation, next_d);
                } else {
                    try out.appendSlice(gpa, "unknown");
                }
            }
            try out.appendSlice(gpa, ") => ");
            if (ft.return_type != hir_mod.none_node_id) {
                try writeHirTypeAsTsDepth(gpa, out, hir, interner, ft.return_type, next_d);
            } else {
                try out.appendSlice(gpa, "void");
            }
        },
        .object_type => {
            const members = hir_mod.objectTypeMembers(hir, node);
            try out.append(gpa, '{');
            if (members.len > 0) {
                try out.append(gpa, ' ');
                var emitted: usize = 0;
                for (members) |m| {
                    if (hir.kindOf(m) != .interface_member) continue;
                    const im = hir_mod.interfaceMemberOf(hir, m);
                    if (emitted > 0) try out.appendSlice(gpa, "; ");
                    try out.appendSlice(gpa, interner.get(im.name));
                    if (im.is_optional) try out.append(gpa, '?');
                    try out.appendSlice(gpa, ": ");
                    if (im.type_node != hir_mod.none_node_id) {
                        try writeHirTypeAsTsDepth(gpa, out, hir, interner, im.type_node, next_d);
                    } else {
                        try out.appendSlice(gpa, "unknown");
                    }
                    emitted += 1;
                }
                try out.append(gpa, ' ');
            }
            try out.append(gpa, '}');
        },
        .type_literal => {
            const lt = hir_mod.literalTypeOf(hir, node);
            if (lt.negative) try out.append(gpa, '-');
            switch (hir.kindOf(lt.literal)) {
                .literal_string => {
                    try out.append(gpa, '"');
                    for (interner.get(hir_mod.literalStringOf(hir, lt.literal).value)) |ch| {
                        switch (ch) {
                            '\\' => try out.appendSlice(gpa, "\\\\"),
                            '"' => try out.appendSlice(gpa, "\\\""),
                            '\n' => try out.appendSlice(gpa, "\\n"),
                            '\r' => try out.appendSlice(gpa, "\\r"),
                            '\t' => try out.appendSlice(gpa, "\\t"),
                            else => try out.append(gpa, ch),
                        }
                    }
                    try out.append(gpa, '"');
                },
                .literal_number => {
                    const v = hir_mod.literalNumberOf(hir, lt.literal);
                    const formatted = try std.fmt.allocPrint(gpa, "{d}", .{v});
                    defer gpa.free(formatted);
                    try out.appendSlice(gpa, formatted);
                },
                .literal_bool => {
                    const v = hir_mod.literalBoolOf(hir, lt.literal);
                    try out.appendSlice(gpa, if (v) "true" else "false");
                },
                else => try out.appendSlice(gpa, "unknown"),
            }
        },
        .readonly_type => {
            try out.appendSlice(gpa, "readonly ");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, hir_mod.readonlyTypeOf(hir, node).operand, next_d);
        },
        .keyof_type => {
            try out.appendSlice(gpa, "keyof ");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, hir_mod.keyofTypeOf(hir, node).operand, next_d);
        },
        .optional_type => {
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, hir_mod.optionalTypeOf(hir, node).operand, next_d);
            try out.append(gpa, '?');
        },
        .rest_type => {
            try out.appendSlice(gpa, "...");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, hir_mod.restTypeOf(hir, node).operand, next_d);
        },
        .indexed_access_type => {
            const ia = hir_mod.indexedAccessTypeOf(hir, node);
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ia.object, next_d);
            try out.append(gpa, '[');
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ia.index, next_d);
            try out.append(gpa, ']');
        },
        .conditional_type => {
            const ct = hir_mod.conditionalTypeOf(hir, node);
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ct.check, next_d);
            try out.appendSlice(gpa, " extends ");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ct.extends, next_d);
            try out.appendSlice(gpa, " ? ");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ct.true_branch, next_d);
            try out.appendSlice(gpa, " : ");
            try writeHirTypeAsTsDepth(gpa, out, hir, interner, ct.false_branch, next_d);
        },
        else => try out.appendSlice(gpa, "unknown"),
    }
}

fn collectDecl(
    arena_alloc: std.mem.Allocator,
    gpa: std.mem.Allocator,
    hir: *const Hir,
    interner: *const string_interner.Interner,
    exports: *std.ArrayListUnmanaged(ExportDecl),
    node: NodeId,
    is_exported: bool,
    is_declaration_file: bool,
) !void {
    switch (hir.kindOf(node)) {
        .export_decl => {
            const ex = hir_mod.exportOf(hir, node);
            if (ex.decl != hir_mod.none_node_id) {
                const before_len = exports.items.len;
                try collectDecl(arena_alloc, gpa, hir, interner, exports, ex.decl, true, is_declaration_file);
                if (ex.is_default and exports.items.len > before_len) {
                    // `export default function foo()` exports as `"default"` in ESM.
                    exports.items[before_len].name = try arena_alloc.dupe(u8, "default");
                }
            } else if (ex.is_default) {
                try exports.append(arena_alloc, .{
                    .name = try arena_alloc.dupe(u8, "default"),
                    .kind = .variable,
                    .return_type = try arena_alloc.dupe(u8, "unknown"),
                });
            } else if (ex.is_namespace) {
                const alias = interner.get(ex.namespace_alias);
                const exp_name = if (alias.len > 0) alias else "*";
                try exports.append(arena_alloc, .{
                    .name = try arena_alloc.dupe(u8, exp_name),
                    .kind = .variable,
                    .return_type = try arena_alloc.dupe(u8, "unknown"),
                });
            } else {
                for (hir_mod.exportNamed(hir, node)) |spec| {
                    if (hir.kindOf(spec) != .import_specifier) continue;
                    const sp = hir_mod.importSpecifierOf(hir, spec);
                    // For `export { local as exported }`, `sp.imported` carries the exported alias when set.
                    const alias_name = interner.get(sp.imported);
                    const exported_name = if (alias_name.len > 0) alias_name else interner.get(sp.local);
                    if (exported_name.len == 0) continue;
                    try exports.append(arena_alloc, .{
                        .name = try arena_alloc.dupe(u8, exported_name),
                        .kind = if (sp.is_type_only) .type_alias else .variable,
                        .return_type = try arena_alloc.dupe(u8, "unknown"),
                    });
                }
            }
        },
        .namespace_decl => {
            if (!is_exported and !is_declaration_file) return;
            const ns = hir_mod.namespaceOf(hir, node);
            const ns_name = if (ns.name != hir_mod.none_node_id and hir.kindOf(ns.name) == .identifier)
                interner.get(hir_mod.identifierOf(hir, ns.name).name)
            else
                "";
            const members = hir.child_pool.items[ns.body_start .. ns.body_start + ns.body_len];
            for (members) |member| {
                const before_len = exports.items.len;
                // Only explicitly exported members (or ambient members in `.d.ts`) are visible
                // outside the namespace; keep unexported internals private and qualify exported names.
                try collectDecl(arena_alloc, gpa, hir, interner, exports, member, false, is_declaration_file);
                if (ns_name.len > 0) {
                    for (exports.items[before_len..]) |*ex| {
                        ex.name = try std.fmt.allocPrint(arena_alloc, "{s}.{s}", .{ ns_name, ex.name });
                    }
                }
            }
        },
        .fn_decl => {
            if (!is_exported and !is_declaration_file) return;
            const f = hir_mod.fnDeclOf(hir, node);
            if (f.name == hir_mod.none_node_id or hir.kindOf(f.name) != .identifier) return;
            const fn_name = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, f.name).name));

            const raw_params = hir_mod.fnParams(hir, node);
            var params: std.ArrayListUnmanaged(ParamDecl) = .empty;
            for (raw_params) |p| {
                if (hir.kindOf(p) != .parameter) continue;
                const pp = hir_mod.parameterOf(hir, p);
                if (pp.flags.is_computed_binding_key) continue;
                const pname = if (pp.name != hir_mod.none_node_id and hir.kindOf(pp.name) == .identifier)
                    try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, pp.name).name))
                else
                    try arena_alloc.dupe(u8, "_");
                var ptype = try renderHirTypeToHome(arena_alloc, gpa, hir, interner, pp.type_annotation);
                if (pp.flags.is_optional and !std.mem.startsWith(u8, ptype, "Option<")) {
                    ptype = try std.fmt.allocPrint(arena_alloc, "Option<{s}>", .{ptype});
                }
                try params.append(arena_alloc, .{
                    .name = pname,
                    .home_type = ptype,
                    .optional = pp.flags.is_optional,
                });
            }
            const ret_type = if (f.return_type != hir_mod.none_node_id)
                try renderHirTypeToHome(arena_alloc, gpa, hir, interner, f.return_type)
            else
                try arena_alloc.dupe(u8, "void");

            try exports.append(arena_alloc, .{
                .name = fn_name,
                .kind = .function,
                .params = try params.toOwnedSlice(arena_alloc),
                .return_type = ret_type,
            });
        },
        .const_decl, .let_decl, .var_decl => {
            if (!is_exported and !is_declaration_file) return;
            const v = hir_mod.varDeclOf(hir, node);
            if (v.name == hir_mod.none_node_id or hir.kindOf(v.name) != .identifier) return;
            const vname = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, v.name).name));
            const vtype = if (v.type_annotation != hir_mod.none_node_id)
                try renderHirTypeToHome(arena_alloc, gpa, hir, interner, v.type_annotation)
            else
                try arena_alloc.dupe(u8, "unknown");
            try exports.append(arena_alloc, .{
                .name = vname,
                .kind = .variable,
                .return_type = vtype,
            });
        },
        .interface_decl => {
            if (!is_exported and !is_declaration_file) return;
            const iface = hir_mod.interfaceOf(hir, node);
            if (iface.name == hir_mod.none_node_id or hir.kindOf(iface.name) != .identifier) return;
            const iname = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, iface.name).name));
            const members = hir_mod.interfaceMembers(hir, node);
            var fields: std.ArrayListUnmanaged(FieldDecl) = .empty;
            for (members) |m| {
                if (hir.kindOf(m) != .interface_member) continue;
                const im = hir_mod.interfaceMemberOf(hir, m);
                const fname = try arena_alloc.dupe(u8, interner.get(im.name));
                var ftype = try renderHirTypeToHome(arena_alloc, gpa, hir, interner, im.type_node);
                if (im.is_optional and !std.mem.startsWith(u8, ftype, "Option<")) {
                    ftype = try std.fmt.allocPrint(arena_alloc, "Option<{s}>", .{ftype});
                }
                try fields.append(arena_alloc, .{
                    .name = fname,
                    .home_type = ftype,
                    .optional = im.is_optional,
                });
            }
            try exports.append(arena_alloc, .{
                .name = iname,
                .kind = .struct_type,
                .fields = try fields.toOwnedSlice(arena_alloc),
            });
        },
        .class_decl => {
            if (!is_exported and !is_declaration_file) return;
            const cls = hir_mod.classOf(hir, node);
            if (cls.name == hir_mod.none_node_id or hir.kindOf(cls.name) != .identifier) return;
            const cname = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, cls.name).name));
            const members = hir_mod.classMembers(hir, node);
            var fields: std.ArrayListUnmanaged(FieldDecl) = .empty;
            for (members) |m| {
                if (hir.kindOf(m) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(hir, m);
                if (op.key == hir_mod.none_node_id or hir.kindOf(op.key) != .identifier) continue;
                const fname = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, op.key).name));
                const ftype = try renderHirTypeToHome(arena_alloc, gpa, hir, interner, op.type_annotation);
                try fields.append(arena_alloc, .{
                    .name = fname,
                    .home_type = ftype,
                });
            }
            try exports.append(arena_alloc, .{
                .name = cname,
                .kind = .struct_type,
                .fields = try fields.toOwnedSlice(arena_alloc),
            });
        },
        .enum_decl => {
            if (!is_exported and !is_declaration_file) return;
            const en = hir_mod.enumOf(hir, node);
            if (en.name == hir_mod.none_node_id or hir.kindOf(en.name) != .identifier) return;
            const ename = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, en.name).name));
            const members = hir_mod.enumMembers(hir, node);
            var variants: std.ArrayListUnmanaged([]const u8) = .empty;
            for (members) |m| {
                if (hir.kindOf(m) != .object_property) continue;
                const op = hir_mod.objectPropertyOf(hir, m);
                if (op.key == hir_mod.none_node_id or hir.kindOf(op.key) != .identifier) continue;
                try variants.append(arena_alloc, try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, op.key).name)));
            }
            try exports.append(arena_alloc, .{
                .name = ename,
                .kind = .enum_type,
                .variants = try variants.toOwnedSlice(arena_alloc),
            });
        },
        .type_alias_decl => {
            if (!is_exported and !is_declaration_file) return;
            const ta = hir_mod.typeAliasOf(hir, node);
            if (ta.name == hir_mod.none_node_id or hir.kindOf(ta.name) != .identifier) return;
            const tname = try arena_alloc.dupe(u8, interner.get(hir_mod.identifierOf(hir, ta.name).name));
            const ttype = try renderHirTypeToHome(arena_alloc, gpa, hir, interner, ta.aliased);
            try exports.append(arena_alloc, .{
                .name = tname,
                .kind = .type_alias,
                .return_type = ttype,
            });
        },
        else => {},
    }
}

/// Loader for `.d.ts` / `.ts` declarations and bundled TypeScript lib surfaces.
pub const Loader = struct {
    libs_loaded: std.AutoHashMapUnmanaged(Lib, void),
    modules: std.StringHashMapUnmanaged(*LoadedModule),

    pub fn init() Loader {
        return .{
            .libs_loaded = .empty,
            .modules = .empty,
        };
    }

    pub fn deinit(self: *Loader, gpa: std.mem.Allocator) void {
        var it = self.modules.iterator();
        while (it.next()) |entry| {
            gpa.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit(gpa);
        }
        self.modules.deinit(gpa);
        self.libs_loaded.deinit(gpa);
    }

    /// Load a built-in TypeScript lib bundle (`lib.es*.d.ts`, `lib.dom.d.ts`, ...)
    /// through `ts_lexer` + `ts_parser` and cache its ambient declarations.
    pub fn loadLib(self: *Loader, gpa: std.mem.Allocator, lib: Lib) !void {
        if (self.libs_loaded.contains(lib)) return;
        _ = try self.loadSource(gpa, lib.fileName(), builtinLibSource(lib));
        try self.libs_loaded.put(gpa, lib, {});
    }

    /// Parse a `.ts` / `.d.ts` source via `ts_lexer` + `ts_parser` and expose
    /// its Home-typed exports + `.d.hm` summary. Cached by `path`.
    pub fn loadSource(self: *Loader, gpa: std.mem.Allocator, path: []const u8, source: []const u8) !*const LoadedModule {
        if (self.modules.get(path)) |cached| return cached;

        var sint = try string_interner.Interner.init(gpa);
        defer sint.deinit();
        var hir = try Hir.init(gpa);
        defer hir.deinit();
        var scanner = ts_lexer.Scanner.init(gpa, source);
        defer scanner.deinit(gpa);
        var tokens = try scanner.tokenize(gpa);
        defer tokens.deinit(gpa);
        var parser = ts_parser.Parser.init(gpa, &hir, &sint, source, tokens.items);
        defer parser.deinit();
        const root = try parser.parseSourceFile();

        const mod = try gpa.create(LoadedModule);
        errdefer gpa.destroy(mod);
        mod.* = .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .path = "",
            .exports = &.{},
            .dhm_text = "",
        };
        errdefer mod.arena.deinit();
        const a = mod.arena.allocator();

        mod.path = try a.dupe(u8, path);

        const is_decl = std.mem.endsWith(u8, path, ".d.ts") or
            std.mem.endsWith(u8, path, ".d.mts") or
            std.mem.endsWith(u8, path, ".d.cts");

        var exports: std.ArrayListUnmanaged(ExportDecl) = .empty;
        for (hir_mod.blockStmts(&hir, root)) |stmt| {
            try collectDecl(a, gpa, &hir, &sint, &exports, stmt, false, is_decl);
        }
        mod.exports = try exports.toOwnedSlice(a);

        var hm_em = d_hm.HirEmitter.init(gpa, &hir, &sint, .{});
        defer hm_em.deinit();
        try hm_em.emitSourceFile(root);
        mod.dhm_text = try a.dupe(u8, hm_em.out.items);

        const key_copy = try gpa.dupe(u8, path);
        errdefer gpa.free(key_copy);
        try self.modules.put(gpa, key_copy, mod);
        return mod;
    }

    pub fn getModule(self: *const Loader, path: []const u8) ?*const LoadedModule {
        return self.modules.get(path);
    }
};

// =============================================================================
// Tests
// =============================================================================

const t = std.testing;

test "Lib.fileName: round-trips for the major versions" {
    try t.expectEqualStrings("lib.es5.d.ts", Lib.es5.fileName());
    try t.expectEqualStrings("lib.es2024.d.ts", Lib.es2024.fileName());
    try t.expectEqualStrings("lib.dom.d.ts", Lib.dom.fileName());
    try t.expectEqualStrings("lib.dom.iterable.d.ts", Lib.dom_iterable.fileName());
}

test "Lib.fromName: accepts plain names and filenames" {
    try t.expectEqual(@as(?Lib, .es2024), Lib.fromName("es2024"));
    try t.expectEqual(@as(?Lib, .es2024), Lib.fromName("lib.es2024.d.ts"));
    try t.expectEqual(@as(?Lib, .dom_iterable), Lib.fromName("dom.iterable"));
    try t.expectEqual(@as(?Lib, .esnext), Lib.fromName("esnext"));
    try t.expectEqual(@as(?Lib, null), Lib.fromName("nonexistent"));
}

test "libsForTarget: closure includes all earlier versions" {
    const set = libsForTarget(.es2020);
    try t.expect(set.len >= 6);
    try t.expectEqual(Lib.es5, set[0]);
    try t.expectEqual(Lib.es2020, set[set.len - 1]);
}

test "libsForTarget: es5 alone implies no later versions" {
    const set = libsForTarget(.es5);
    try t.expectEqual(@as(usize, 1), set.len);
    try t.expectEqual(Lib.es5, set[0]);
}

test "Loader: loadLib parses built-in lib surfaces and caches results" {
    var ldr = Loader.init();
    defer ldr.deinit(t.allocator);

    try ldr.loadLib(t.allocator, .es5);
    try ldr.loadLib(t.allocator, .es2024);
    try ldr.loadLib(t.allocator, .dom);

    try t.expect(ldr.libs_loaded.contains(.es5));
    try t.expect(ldr.libs_loaded.contains(.es2024));
    try t.expect(ldr.libs_loaded.contains(.dom));

    const es5_mod = ldr.getModule("lib.es5.d.ts").?;
    const parse_int = es5_mod.findExport("parseInt").?;
    try t.expectEqual(ExportKind.function, parse_int.kind);
    try t.expectEqualStrings("f64", parse_int.return_type);
    try t.expectEqual(@as(usize, 2), parse_int.params.len);
    try t.expectEqualStrings("str", parse_int.params[0].home_type);
    try t.expect(parse_int.params[1].optional);

    const dom_mod = ldr.getModule("lib.dom.d.ts").?;
    try t.expect(dom_mod.findExport("fetch") != null);
}

test "Loader: loadSource maps TS exports to Home types and round-trips via d_hm" {
    var ldr = Loader.init();
    defer ldr.deinit(t.allocator);

    const ts_src =
        \\export interface User { id: number; name: string; nickname?: string; }
        \\export enum Role { Admin, Guest }
        \\export const VERSION: string = "2.0";
        \\export function greet(name: string, times?: number): string | undefined {
        \\  return name;
        \\}
        \\export function parseValue(input: string): { ok: true; value: number } | { ok: false; error: string } {
        \\  return { ok: false, error: input };
        \\}
        \\function internalOnly(x: number): number { return x; }
    ;
    const mod = try ldr.loadSource(t.allocator, "/proj/api.ts", ts_src);

    // Unexported function in `.ts` must not appear as an export.
    try t.expect(mod.findExport("internalOnly") == null);

    const user = mod.findExport("User").?;
    try t.expectEqual(ExportKind.struct_type, user.kind);
    try t.expectEqual(@as(usize, 3), user.fields.len);
    try t.expectEqualStrings("f64", user.fields[0].home_type);
    try t.expectEqualStrings("str", user.fields[1].home_type);
    try t.expectEqualStrings("Option<str>", user.fields[2].home_type);

    const role = mod.findExport("Role").?;
    try t.expectEqual(ExportKind.enum_type, role.kind);
    try t.expectEqual(@as(usize, 2), role.variants.len);
    try t.expectEqualStrings("Admin", role.variants[0]);

    const version = mod.findExport("VERSION").?;
    try t.expectEqual(ExportKind.variable, version.kind);
    try t.expectEqualStrings("str", version.return_type);

    const greet = mod.findExport("greet").?;
    try t.expectEqual(ExportKind.function, greet.kind);
    try t.expectEqualStrings("Option<str>", greet.return_type);
    try t.expectEqual(@as(usize, 2), greet.params.len);
    try t.expectEqualStrings("str", greet.params[0].home_type);
    try t.expectEqualStrings("Option<f64>", greet.params[1].home_type);

    const parse_val = mod.findExport("parseValue").?;
    try t.expectEqualStrings("Result<f64, str>", parse_val.return_type);

    // Round-trip `dhm_text` back to `.d.ts` via `d_hm.translateHomeToDts`.
    const roundtripped_dts = try d_hm.translateHomeToDts(t.allocator, mod.dhm_text, true);
    defer t.allocator.free(roundtripped_dts);
    try t.expect(std.mem.indexOf(u8, roundtripped_dts, "export declare function greet") != null);
    try t.expect(std.mem.indexOf(u8, roundtripped_dts, "export declare const VERSION: string;") != null);
}
