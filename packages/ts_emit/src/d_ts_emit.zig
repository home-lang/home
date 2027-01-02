//! `.d.ts` declaration emitter — Phase 4 of TS_PARITY_PLAN.
//!
//! Symbol-driven track: walks the bound module and emits a
//! declaration-only TypeScript file matching tsc's behavior.
//! All implementation details (function bodies, statement-level
//! code, internal types) are stripped; only the public type
//! surface remains.
//!
//! Phase 4 ships the emit foundations. The fast track (Phase 4
//! follow-up) will integrate `zig-dtsx` (vendored as a submodule)
//! for the `isolatedDeclarations` cases where re-printing from
//! the symbol table is unnecessary.
//!
//! Coverage today:
//!   - `function name(p: T): U;` — body stripped, signature kept
//!   - `class Name { … }` — body stripped to declared properties +
//!     method signatures (no implementations)
//!   - `interface Name { … }` — pass-through (already declarations)
//!   - `type Alias = T;` — pass-through
//!   - `enum Name { … }` — pass-through (declarations are
//!     identical in .d.ts and .ts)
//!   - `namespace Name { … }` — recursively walk body, emit
//!     declarations
//!   - `let/const/var x: T;` — annotation kept, initializer dropped
//!   - imports/exports passed through (modulo runtime side effects)

const std = @import("std");
const hir_mod = @import("hir");
const string_interner = @import("string_interner");
const ts_checker = @import("ts_checker");
const js_emit = @import("js_emit.zig");
const SourceMap = @import("source_map.zig").SourceMap;

pub const NodeId = hir_mod.NodeId;
pub const Hir = hir_mod.Hir;

/// How this file refers to a type that another file declares.
pub const ImportedName = struct {
    /// The specifier in `import("…")`. Empty for a global or an own import.
    module: []const u8,
    /// `path` starts with a name this file imports.
    is_local: bool = false,
    /// `Name`, `default` or `NS.Name`.
    path: []const u8,
    /// How many type arguments it takes.
    least_arguments: usize = 0,
    most_arguments: usize = 0,

    pub fn setParameters(self: *ImportedName, hir: *const Hir, declaration: NodeId) void {
        const parameters = typeParametersOf(hir, declaration);
        self.most_arguments = parameters.len;
        self.least_arguments = 0;
        for (parameters) |node| {
            if (hir_mod.typeParameterOf(hir, node).default == hir_mod.none_node_id) self.least_arguments += 1;
        }
    }
};

/// Finds names for types this file does not import. Null when there is none.
pub const ImportedNames = struct {
    context: *anyopaque,
    /// The type declared at a byte position of another file.
    declaredAt: *const fn (context: *anyopaque, path: []const u8, position: u32) error{OutOfMemory}!?ImportedName,
    /// An enum, by its name and the block that declares it when known.
    enumNamed: *const fn (context: *anyopaque, name: []const u8, container: ?u32) error{OutOfMemory}!?ImportedName,
};

fn typeParametersOf(hir: *const Hir, node: NodeId) []const NodeId {
    return switch (hir.kindOf(node)) {
        .class_decl => blk: {
            const c = hir_mod.classOf(hir, node);
            break :blk hir.childSlice(c.type_params_start, c.type_params_len);
        },
        .interface_decl => blk: {
            const i = hir_mod.interfaceOf(hir, node);
            break :blk hir.childSlice(i.type_params_start, i.type_params_len);
        },
        .type_alias_decl => blk: {
            const a = hir_mod.typeAliasOf(hir, node);
            break :blk hir.childSlice(a.type_params_start, a.type_params_len);
        },
        else => &.{},
    };
}

pub const Options = struct {
    source_map: ?*SourceMap = null,
    source_map_src_idx: u32 = 0,
    indent: []const u8 = "  ",
    newline: []const u8 = "\n",
    multiline_object_types: bool = false,
    strip_internal: bool = false,
    force_module_emit: bool = false,
    is_js_source: bool = false,
    max_inferred_type_serialization_len: usize = 1_000_000,
    external_const_enums: ?*const std.StringHashMapUnmanaged(js_emit.ConstEnumTable) = null,
    /// What the checker recorded about each type: names, type arguments,
    /// parameter names and tuple layouts. Types print by structure without it.
    checked_types: ?*const ts_checker.CheckedTypes = null,
    strict_null_checks: bool = true,
    /// The checker's path for this file, to recognize its own declarations.
    source_path: []const u8 = "",
    /// Names for types from files this one does not import by name. Without
    /// it they print by structure.
    imported_names: ?ImportedNames = null,
};

pub const Diagnostic = struct {
    node: NodeId,
    code: u32,
    message: []const u8,
};

pub const EmitError = error{
    OutOfMemory,
    UnsupportedNode,
    NestingTooDeep,
};

const MAX_RECURSION_DEPTH: u32 = 1024;

pub const Emitter = struct {
    gpa: std.mem.Allocator,
    hir: *const Hir,
    interner: *const string_interner.Interner,
    /// Optional type interner — when set, the emitter renders
    /// inferred types (e.g. a function's checker-derived return
    /// type when no annotation was supplied) into the .d.ts output.
    /// Without it the emitter falls back to skipping unannotated
    /// types, matching the old behavior.
    type_interner: ?*const ts_checker.Interner = null,
    out: std.ArrayListUnmanaged(u8),
    diagnostics: std.ArrayListUnmanaged(Diagnostic),
    options: Options,
    depth: u32,
    namespace_depth: u32,
    recursion_depth: u32 = 0,
    source: ?[]const u8 = null,
    import_uses: std.StringHashMapUnmanaged(void) = .empty,
    type_names: std.AutoHashMapUnmanaged(ts_checker.TypeId, []const u8) = .empty,
    /// Type → the declaration it is the declared type of.
    type_decls: std.AutoHashMapUnmanaged(ts_checker.TypeId, NodeId) = .empty,
    /// Names the file's top level gives a type, with the declaration, or
    /// `none_node_id` for an import or a namespace.
    file_types: std.StringHashMapUnmanaged(NodeId) = .empty,
    /// Exported name → the name this file imports it as.
    imported_types: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Type declaration in a namespace → `N.` or `N.M.`.
    qualifiers: std.AutoHashMapUnmanaged(NodeId, []const u8) = .empty,
    owned_qualifiers: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The namespaces being printed, outermost first.
    namespace_path: std.ArrayListUnmanaged([]const u8) = .empty,
    kept_locals: std.AutoHashMapUnmanaged(NodeId, void) = .empty,
    /// Members of namespace bodies that belong in the output.
    kept_namespace_members: std.AutoHashMapUnmanaged(NodeId, void) = .empty,
    local_const_enums: std.StringHashMapUnmanaged(js_emit.ConstEnumTable) = .empty,
    collect_import_uses: bool = false,
    filter_imports: bool = false,
    filter_locals: bool = false,
    preserve_imports: bool = false,
    in_export_default: bool = false,
    /// Set in a namespace body that prints without `export` modifiers.
    strip_namespace_exports: bool = false,
    in_ambient_namespace: bool = false,
    current_fn_jsdoc: ?[]const u8 = null,
    /// Signature type → the function that declares it, or `none_node_id` when
    /// several functions with different parameter names share the type.
    signature_decls: ?std.AutoHashMapUnmanaged(ts_checker.TypeId, NodeId) = null,

    pub fn init(
        gpa: std.mem.Allocator,
        hir: *const Hir,
        interner: *const string_interner.Interner,
        options: Options,
    ) Emitter {
        return .{
            .gpa = gpa,
            .hir = hir,
            .interner = interner,
            .type_interner = null,
            .out = .empty,
            .diagnostics = .empty,
            .options = options,
            .depth = 0,
            .namespace_depth = 0,
        };
    }

    /// Constructor variant that also wires the type interner so
    /// inferred return types can be rendered.
    pub fn initWithTypes(
        gpa: std.mem.Allocator,
        hir: *const Hir,
        interner: *const string_interner.Interner,
        type_interner: *const ts_checker.Interner,
        options: Options,
    ) Emitter {
        return .{
            .gpa = gpa,
            .hir = hir,
            .interner = interner,
            .type_interner = type_interner,
            .out = .empty,
            .diagnostics = .empty,
            .options = options,
            .depth = 0,
            .namespace_depth = 0,
        };
    }

    pub fn deinit(self: *Emitter) void {
        self.import_uses.deinit(self.gpa);
        self.type_names.deinit(self.gpa);
        self.type_decls.deinit(self.gpa);
        self.file_types.deinit(self.gpa);
        self.imported_types.deinit(self.gpa);
        self.namespace_path.deinit(self.gpa);
        self.qualifiers.deinit(self.gpa);
        for (self.owned_qualifiers.items) |text| self.gpa.free(text);
        self.owned_qualifiers.deinit(self.gpa);
        self.kept_locals.deinit(self.gpa);
        self.kept_namespace_members.deinit(self.gpa);
        if (self.signature_decls) |*decls| decls.deinit(self.gpa);
        js_emit.deinitConstEnumMap(self.gpa, &self.local_const_enums);
        for (self.diagnostics.items) |d| self.gpa.free(d.message);
        self.diagnostics.deinit(self.gpa);
        self.out.deinit(self.gpa);
    }

    pub fn toOwnedSlice(self: *Emitter) ![]u8 {
        return self.out.toOwnedSlice(self.gpa);
    }

    pub fn setSource(self: *Emitter, source: []const u8) void {
        self.source = source;
    }

    fn mapAt(self: *Emitter, position: u32) !void {
        const map = self.options.source_map orelse return;
        const source = self.source orelse return;
        try map.addSourcePosition(self.out.items, source, position, self.options.source_map_src_idx);
    }

    fn write(self: *Emitter, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    const SPACES64 = "                                                                ";

    fn indent(self: *Emitter) !void {
        if (self.depth == 0) return;
        if (std.mem.eql(u8, self.options.indent, "  ")) {
            var rem: usize = @as(usize, self.depth) * 2;
            while (rem > 0) {
                const n = @min(rem, SPACES64.len);
                try self.out.appendSlice(self.gpa, SPACES64[0..n]);
                rem -= n;
            }
            return;
        }
        var i: u32 = 0;
        while (i < self.depth) : (i += 1) try self.write(self.options.indent);
    }

    fn isAsciiIdentByte(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b == '$';
    }

    fn skipSourceTrivia(self: *const Emitter, start: u32, limit: u32) u32 {
        const src = self.source orelse return start;
        const end = @min(@as(usize, limit), src.len);
        var i = @min(@as(usize, start), end);
        while (i < end) {
            const c = src[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < end and src[i + 1] == '/') {
                i += 2;
                while (i < end and src[i] != '\n' and src[i] != '\r') : (i += 1) {}
                continue;
            }
            if (c == '/' and i + 1 < end and src[i + 1] == '*') {
                i += 2;
                while (i + 1 < end and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
                i = @min(i + 2, end);
                continue;
            }
            break;
        }
        return @intCast(i);
    }

    fn findCharInSource(self: *const Emitter, start: u32, limit: u32, target: u8) ?u32 {
        const src = self.source orelse return null;
        const end = @min(@as(usize, limit), src.len);
        var i = @min(@as(usize, start), end);
        while (i < end) {
            i = self.skipSourceTrivia(@intCast(i), @intCast(end));
            if (i >= end) break;
            const c = src[i];
            if (c == target) return @intCast(i);
            if (c == '"' or c == '\'') {
                i += 1;
                while (i < end) : (i += 1) {
                    if (src[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (src[i] == c) {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
            i += 1;
        }
        return null;
    }

    fn findKeywordInSource(self: *const Emitter, start: u32, limit: u32, kw: []const u8) ?u32 {
        const src = self.source orelse return null;
        const end = @min(@as(usize, limit), src.len);
        var i = @min(@as(usize, start), end);
        while (i + kw.len <= end) {
            i = self.skipSourceTrivia(@intCast(i), @intCast(end));
            if (i + kw.len > end) break;
            const c = src[i];
            if (c == '"' or c == '\'') {
                i += 1;
                while (i < end) : (i += 1) {
                    if (src[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (src[i] == c) {
                        i += 1;
                        break;
                    }
                }
                continue;
            }
            const prev_ok = i == 0 or !isAsciiIdentByte(src[i - 1]);
            const next_ok = i + kw.len == end or !isAsciiIdentByte(src[i + kw.len]);
            if (prev_ok and next_ok and std.mem.eql(u8, src[i .. i + kw.len], kw)) {
                return @intCast(i);
            }
            i += 1;
        }
        return null;
    }

    const ModuleStringSpan = struct { start: u32, end: u32, quote: u8 };

    fn scanStringAt(src: []const u8, quote_pos: usize, limit: usize) ?ModuleStringSpan {
        if (quote_pos >= limit or quote_pos >= src.len) return null;
        const q = src[quote_pos];
        if (q != '"' and q != '\'') return null;
        var i = quote_pos + 1;
        const end = @min(limit, src.len);
        while (i < end) : (i += 1) {
            if (src[i] == '\\') {
                i += 1;
                continue;
            }
            if (src[i] == q) {
                return .{ .start = @intCast(quote_pos), .end = @intCast(i + 1), .quote = q };
            }
        }
        return null;
    }

    fn moduleStringSpan(self: *const Emitter, pos_hint: ?u32, search_from: u32, limit: u32) ?ModuleStringSpan {
        const src = self.source orelse return null;
        if (pos_hint) |pos| {
            if (scanStringAt(src, pos, limit)) |s| return s;
        }
        if (self.findKeywordInSource(search_from, limit, "from")) |from_pos| {
            const q_pos = self.skipSourceTrivia(from_pos + 4, limit);
            if (scanStringAt(src, q_pos, limit)) |s| return s;
        }
        const direct_pos = self.skipSourceTrivia(search_from, limit);
        return scanStringAt(src, direct_pos, limit);
    }

    fn specifierImportedEnd(self: *const Emitter, sp: hir_mod.ImportSpecifierPayload, spec_end: u32) u32 {
        if (sp.imported == sp.local) return spec_end;
        if (self.source) |src| {
            if (scanStringAt(src, sp.imported_pos, spec_end)) |s| return s.end;
        }
        return @min(spec_end, sp.imported_pos + @as(u32, @intCast(self.interner.get(sp.imported).len)));
    }

    fn interfaceMemberEnd(self: *const Emitter, after_type: u32) u32 {
        const src = self.source orelse return after_type;
        var i = @min(@as(usize, after_type), src.len);
        while (i < src.len and (src[i] == ' ' or src[i] == '\t')) : (i += 1) {}
        if (i < src.len and (src[i] == ';' or src[i] == ',')) return @intCast(i + 1);
        return after_type;
    }

    fn registerTypeName(self: *Emitter, type_id: ts_checker.TypeId, name: []const u8) !void {
        if (type_id < ts_checker.types.Primitive.first_dynamic or name.len == 0) return;
        const ti = self.type_interner orelse return;
        if (type_id >= ti.pool.typeCount()) return;
        const flags = ti.pool.flagsOf(type_id);
        if (!flags.is_object_type and !flags.is_union and !flags.is_intersection and !flags.is_tuple) return;
        if (ti.objectIsArrayType(type_id)) return;
        if (!self.type_names.contains(type_id)) {
            try self.type_names.put(self.gpa, type_id, name);
        }
    }

    /// Record what `stmts` declare for `renderNamedTypeInto`, namespaces included.
    fn indexTypeDeclarations(self: *Emitter, stmts: []const NodeId, top_level: bool, qualifier: []const u8) error{OutOfMemory}!void {
        for (stmts) |raw| {
            const node = if (self.hir.kindOf(raw) == .export_decl) blk: {
                const decl = hir_mod.exportOf(self.hir, raw).decl;
                break :blk if (decl == hir_mod.none_node_id) continue else decl;
            } else raw;
            switch (self.hir.kindOf(node)) {
                .class_decl, .interface_decl, .type_alias_decl, .enum_decl => {
                    const name_node = self.typeDeclarationName(node) orelse continue;
                    if (top_level) try self.file_types.put(self.gpa, self.identifierText(name_node), node);
                    if (qualifier.len > 0) try self.qualifiers.put(self.gpa, node, qualifier);
                    for ([_]ts_checker.TypeId{ self.hir.typeOf(node), self.hir.typeOf(name_node) }) |t| {
                        if (t < ts_checker.types.Primitive.first_dynamic or t >= self.type_interner.?.pool.typeCount()) continue;
                        const flags = self.type_interner.?.pool.flagsOf(t);
                        // `type F = () => void` names its signature; `type F = typeof f` does not.
                        const names_signature = flags.is_signature and self.hir.kindOf(node) == .type_alias_decl and
                            self.isFunctionTypeNode(hir_mod.typeAliasOf(self.hir, node).aliased);
                        if (!flags.is_object_type and !flags.is_union and !flags.is_intersection and !names_signature) continue;
                        const entry = try self.type_decls.getOrPut(self.gpa, t);
                        if (!entry.found_existing) entry.value_ptr.* = node;
                    }
                },
                .namespace_decl => {
                    const n = hir_mod.namespaceOf(self.hir, node);
                    if (top_level and !self.isAmbientModuleBlock(node) and self.hir.kindOf(n.name) == .identifier) {
                        const entry = try self.file_types.getOrPut(self.gpa, self.identifierText(n.name));
                        if (!entry.found_existing) entry.value_ptr.* = hir_mod.none_node_id;
                    }
                    if (n.is_string_named or self.hir.kindOf(n.name) != .identifier) continue;
                    var inner = qualifier;
                    if (!self.isGlobalAugmentation(node)) {
                        inner = try std.fmt.allocPrint(self.gpa, "{s}{s}.", .{ qualifier, self.identifierText(n.name) });
                        errdefer self.gpa.free(inner);
                        try self.owned_qualifiers.append(self.gpa, inner);
                    }
                    try self.indexTypeDeclarations(hir_mod.namespaceBody(self.hir, node), false, inner);
                },
                .import_decl => if (top_level) {
                    const imp = hir_mod.importOf(self.hir, node);
                    if (imp.default_binding != hir_mod.none_node_id and self.hir.kindOf(imp.default_binding) == .identifier) {
                        try self.file_types.put(self.gpa, self.identifierText(imp.default_binding), hir_mod.none_node_id);
                    }
                    for (hir_mod.importNamed(self.hir, node)) |spec| {
                        if (self.hir.kindOf(spec) != .import_specifier) continue;
                        const sp = hir_mod.importSpecifierOf(self.hir, spec);
                        try self.file_types.put(self.gpa, self.interner.get(sp.local), hir_mod.none_node_id);
                        try self.imported_types.put(self.gpa, self.interner.get(sp.imported), self.interner.get(sp.local));
                    }
                },
                else => {},
            }
        }
    }

    fn identifierText(self: *const Emitter, node: NodeId) []const u8 {
        return self.interner.get(hir_mod.identifierOf(self.hir, node).name);
    }

    fn isFunctionTypeNode(self: *const Emitter, node: NodeId) bool {
        if (node == hir_mod.none_node_id) return false;
        const kind = self.hir.kindOf(node);
        return kind == .fn_type or kind == .constructor_type;
    }

    fn typeDeclarationName(self: *const Emitter, node: NodeId) ?NodeId {
        const name = switch (self.hir.kindOf(node)) {
            .class_decl => hir_mod.classOf(self.hir, node).name,
            .interface_decl => hir_mod.interfaceOf(self.hir, node).name,
            .type_alias_decl => hir_mod.typeAliasOf(self.hir, node).name,
            .enum_decl => hir_mod.enumOf(self.hir, node).name,
            else => return null,
        };
        if (name == hir_mod.none_node_id or self.hir.kindOf(name) != .identifier) return null;
        return name;
    }

    fn typeDeclarationParameters(self: *const Emitter, node: NodeId) []const NodeId {
        return typeParametersOf(self.hir, node);
    }

    fn populateTypeNames(self: *Emitter, stmts: []const NodeId) !void {
        if (self.type_interner == null) return;
        for (stmts) |raw| {
            const node = if (self.hir.kindOf(raw) == .export_decl) blk: {
                const ex = hir_mod.exportOf(self.hir, raw);
                break :blk if (ex.decl != hir_mod.none_node_id) ex.decl else raw;
            } else raw;
            switch (self.hir.kindOf(node)) {
                .class_decl => {
                    const c = hir_mod.classOf(self.hir, node);
                    if (c.name != hir_mod.none_node_id and self.hir.kindOf(c.name) == .identifier) {
                        const nm = self.interner.get(hir_mod.identifierOf(self.hir, c.name).name);
                        try self.registerTypeName(self.hir.typeOf(node), nm);
                        try self.registerTypeName(self.hir.typeOf(c.name), nm);
                    }
                },
                .interface_decl => {
                    const iface = hir_mod.interfaceOf(self.hir, node);
                    if (iface.name != hir_mod.none_node_id and self.hir.kindOf(iface.name) == .identifier) {
                        const nm = self.interner.get(hir_mod.identifierOf(self.hir, iface.name).name);
                        try self.registerTypeName(self.hir.typeOf(node), nm);
                        try self.registerTypeName(self.hir.typeOf(iface.name), nm);
                    }
                },
                .type_alias_decl => {
                    const ta = hir_mod.typeAliasOf(self.hir, node);
                    if (ta.name != hir_mod.none_node_id and self.hir.kindOf(ta.name) == .identifier) {
                        const nm = self.interner.get(hir_mod.identifierOf(self.hir, ta.name).name);
                        try self.registerTypeName(self.hir.typeOf(node), nm);
                        try self.registerTypeName(self.hir.typeOf(ta.name), nm);
                    }
                },
                .enum_decl => {
                    const e = hir_mod.enumOf(self.hir, node);
                    if (e.name != hir_mod.none_node_id and self.hir.kindOf(e.name) == .identifier) {
                        const nm = self.interner.get(hir_mod.identifierOf(self.hir, e.name).name);
                        try self.registerTypeName(self.hir.typeOf(node), nm);
                        try self.registerTypeName(self.hir.typeOf(e.name), nm);
                    }
                },
                .import_decl => {
                    const imp = hir_mod.importOf(self.hir, node);
                    if (imp.default_binding != hir_mod.none_node_id and self.hir.kindOf(imp.default_binding) == .identifier) {
                        const nm = self.interner.get(hir_mod.identifierOf(self.hir, imp.default_binding).name);
                        try self.registerTypeName(self.hir.typeOf(imp.default_binding), nm);
                    }
                    for (hir_mod.importNamed(self.hir, node)) |spec| {
                        if (self.hir.kindOf(spec) != .import_specifier) continue;
                        const sp = hir_mod.importSpecifierOf(self.hir, spec);
                        const nm = self.interner.get(sp.local);
                        try self.registerTypeName(self.hir.typeOf(spec), nm);
                    }
                },
                else => {},
            }
        }
    }

    /// `global { }` has no keyword before its name.
    fn isGlobalAugmentation(self: *const Emitter, node: NodeId) bool {
        if (self.hir.kindOf(node) != .namespace_decl) return false;
        const name = hir_mod.namespaceOf(self.hir, node).name;
        return name != hir_mod.none_node_id and self.hir.spanOf(name).start == self.hir.spanOf(node).start;
    }

    /// `declare module "m"` or `declare global`. These declare no name in the
    /// file that writes them and always belong in the output.
    fn isAmbientModuleBlock(self: *const Emitter, node: NodeId) bool {
        if (self.hir.kindOf(node) != .namespace_decl) return false;
        return hir_mod.namespaceOf(self.hir, node).is_string_named or self.isGlobalAugmentation(node);
    }

    /// `export ...`, including `export import X = N`.
    fn isExport(self: *const Emitter, node: NodeId) bool {
        return switch (self.hir.kindOf(node)) {
            .export_decl => true,
            .import_decl => hir_mod.importOf(self.hir, node).is_export,
            else => false,
        };
    }

    /// Whether a top-level statement makes its file a module. The alias
    /// `import X = N` does not, unless it is exported.
    fn isModuleSyntax(self: *const Emitter, node: NodeId) bool {
        if (self.hir.kindOf(node) != .import_decl) return self.isExport(node);
        const imp = hir_mod.importOf(self.hir, node);
        return imp.is_export or imp.import_equals == hir_mod.none_node_id;
    }

    /// `import X = N` or `import X = require("m")`, not an ES import.
    fn isImportAlias(self: *const Emitter, node: NodeId) bool {
        if (self.hir.kindOf(node) != .import_decl) return false;
        const imp = hir_mod.importOf(self.hir, node);
        return imp.import_equals != hir_mod.none_node_id or imp.is_require_equals;
    }

    fn declaredNameOf(self: *const Emitter, node: NodeId) ?[]const u8 {
        if (self.isAmbientModuleBlock(node)) return null;
        const name_node: NodeId = switch (self.hir.kindOf(node)) {
            .fn_decl => hir_mod.fnDeclOf(self.hir, node).name,
            .class_decl => hir_mod.classOf(self.hir, node).name,
            .interface_decl => hir_mod.interfaceOf(self.hir, node).name,
            .type_alias_decl => hir_mod.typeAliasOf(self.hir, node).name,
            .enum_decl => hir_mod.enumOf(self.hir, node).name,
            .namespace_decl => hir_mod.namespaceOf(self.hir, node).name,
            .var_decl, .let_decl, .const_decl => hir_mod.varDeclOf(self.hir, node).name,
            else => return null,
        };
        if (name_node == hir_mod.none_node_id or self.hir.kindOf(name_node) != .identifier) return null;
        const name = self.interner.get(hir_mod.identifierOf(self.hir, name_node).name);
        // `namespace A.B` declares `A`.
        if (self.hir.kindOf(node) == .namespace_decl) {
            return name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        }
        return name;
    }

    pub fn emitSourceFile(self: *Emitter, root: NodeId) !void {
        const stmts = hir_mod.blockStmts(self.hir, root);
        {
            var it = self.local_const_enums.valueIterator();
            while (it.next()) |tbl| tbl.deinit(self.gpa);
            self.local_const_enums.clearRetainingCapacity();
        }
        try js_emit.collectConstEnums(self.gpa, self.hir, self.interner, root, &self.local_const_enums, self.options.external_const_enums, false);
        try self.populateTypeNames(stmts);
        if (self.type_interner != null) try self.indexTypeDeclarations(stmts, true, "");
        var has_import = false;
        var is_module = self.options.force_module_emit;
        var has_namespace = false;
        for (stmts) |node| {
            has_namespace = has_namespace or self.hir.kindOf(node) == .namespace_decl;
            has_import = has_import or self.hir.kindOf(node) == .import_decl;
            is_module = is_module or self.isModuleSyntax(node);
        }
        if ((is_module or has_namespace) and !self.collect_import_uses) {
            // Visit the exported declaration surface (and transitively any
            // referenced local declarations) through the same HIR emitter so
            // unused imports and unreferenced non-exported module locals are
            // omitted from `.d.ts`.
            var options = self.options;
            options.source_map = null;
            var collector = Emitter.init(self.gpa, self.hir, self.interner, options);
            defer collector.deinit();
            collector.type_interner = self.type_interner;
            collector.source = self.source;
            collector.collect_import_uses = true;
            try js_emit.collectConstEnums(self.gpa, self.hir, self.interner, root, &collector.local_const_enums, self.options.external_const_enums, false);
            try collector.populateTypeNames(stmts);
            if (self.type_interner != null) try collector.indexTypeDeclarations(stmts, true, "");
            for (stmts) |node| {
                // Without a module marker every top-level declaration is public.
                if (!self.isExport(node) and !self.isAmbientModuleBlock(node) and
                    (is_module or self.declaredNameOf(node) == null)) continue;
                if (self.options.strip_internal and self.isInternalDecl(node)) continue;
                try collector.emitDeclaration(node);
            }
            var visited_locals: std.AutoHashMapUnmanaged(NodeId, void) = .empty;
            defer visited_locals.deinit(self.gpa);
            var changed = true;
            while (is_module and changed) {
                changed = false;
                for (stmts) |node| {
                    if (self.isExport(node) or visited_locals.contains(node)) continue;
                    // An alias reaches the namespace it names; an ES import reaches nothing here.
                    if (self.hir.kindOf(node) == .import_decl and !self.isImportAlias(node)) continue;
                    const nm = self.memberNameOf(node) orelse continue;
                    if (!collector.import_uses.contains(nm)) continue;
                    try visited_locals.put(self.gpa, node, {});
                    try collector.emitDeclaration(node);
                    changed = true;
                }
            }
            self.kept_namespace_members.deinit(self.gpa);
            self.kept_namespace_members = collector.kept_namespace_members;
            collector.kept_namespace_members = .empty;
            if (is_module) {
                self.import_uses.deinit(self.gpa);
                self.import_uses = collector.import_uses;
                collector.import_uses = .empty;
                // Transfer ownership of collector's qualifier strings so keys
                // referenced by `self.import_uses` remain alive after `collector.deinit()`.
                try self.owned_qualifiers.appendSlice(self.gpa, collector.owned_qualifiers.items);
                collector.owned_qualifiers.clearRetainingCapacity();
                self.kept_locals.deinit(self.gpa);
                self.kept_locals = visited_locals;
                visited_locals = .empty;
                self.filter_imports = has_import and !collector.preserve_imports;
                self.filter_locals = true;
            }
        }
        var first = true;
        var emitted_local = false;
        var emitted_module_syntax = false;
        var has_explicit_module_export = false;
        if (self.options.is_js_source and !self.collect_import_uses) {
            if (try self.emitJsTopLevelTypedefs(is_module)) {
                first = false;
                emitted_module_syntax = true;
            }
        }
        for (stmts) |s| {
            if (!self.shouldEmit(s)) continue;
            const k = self.hir.kindOf(s);
            if (k == .export_decl or k == .import_decl) {
                emitted_module_syntax = true;
            } else if (!self.isAmbientModuleBlock(s)) {
                emitted_local = true;
            }
            if (k == .export_decl) {
                const ex = hir_mod.exportOf(self.hir, s);
                if (ex.is_default or ex.is_export_equals or ex.decl == hir_mod.none_node_id) {
                    has_explicit_module_export = true;
                }
            }
            if (!first) try self.write(self.options.newline);
            first = false;
            if (self.options.is_js_source and !self.collect_import_uses) {
                try self.emitLeadingJsDocComments(s);
            }
            try self.emitDeclaration(s);
        }
        // The marker keeps the output a module, and its locals unexported.
        if (is_module and (!emitted_module_syntax or (emitted_local and !has_explicit_module_export))) {
            if (!first) try self.write(self.options.newline);
            first = false;
            try self.write("export {};");
        }
        if (!first) try self.write(self.options.newline);
    }

    fn isModifierKeyword(word: []const u8) bool {
        const keywords = [_][]const u8{
            "export", "default",  "declare",  "abstract",
            "async",  "public",   "private",  "protected",
            "static", "readonly", "override", "const",
            "get",    "set",      "accessor",
        };
        for (keywords) |kw| {
            if (std.mem.eql(u8, word, kw)) return true;
        }
        return false;
    }

    fn walkBackModifiers(src: []const u8, start_pos: usize) usize {
        var pos = @min(start_pos, src.len);
        while (pos > 0) {
            var ws = pos;
            while (ws > 0 and (src[ws - 1] == ' ' or src[ws - 1] == '\t' or src[ws - 1] == '\r' or src[ws - 1] == '\n')) : (ws -= 1) {}
            if (ws == 0) break;
            var word_start = ws;
            while (word_start > 0 and isAsciiIdentByte(src[word_start - 1])) : (word_start -= 1) {}
            if (word_start == ws) break;
            if (!isModifierKeyword(src[word_start..ws])) break;
            pos = word_start;
        }
        return pos;
    }

    fn hasLeadingInternalCommentAt(self: *const Emitter, pos_u32: u32) bool {
        const src = self.source orelse return false;
        var pos = walkBackModifiers(src, @as(usize, pos_u32));
        while (pos > 0) {
            var crossed_newline = false;
            while (pos > 0) {
                const c = src[pos - 1];
                if (c == '\n' or c == '\r') {
                    crossed_newline = true;
                    pos -= 1;
                } else if (c == ' ' or c == '\t') {
                    pos -= 1;
                } else {
                    break;
                }
            }
            if (pos == 0) return false;
            // Block comment immediately ending at `pos` (`/* ... */` or `/** ... */`).
            if (pos >= 2 and src[pos - 1] == '/' and src[pos - 2] == '*') {
                var open = pos - 2;
                var found = false;
                while (open >= 2) : (open -= 1) {
                    if (src[open - 2] == '/' and src[open - 1] == '*') {
                        open -= 2;
                        found = true;
                        break;
                    }
                }
                if (!found) return false;
                if (std.mem.indexOf(u8, src[open..pos], "@internal") != null) return true;
                pos = open;
                continue;
            }
            // Preceding line comment (`// ...`) if we crossed a line boundary.
            if (crossed_newline) {
                var line_start = pos;
                while (line_start > 0 and src[line_start - 1] != '\n') : (line_start -= 1) {}
                // Scan forward on this line to verify only whitespace/comments precede `//`.
                var scan = line_start;
                var line_comment_start: ?usize = null;
                while (scan < pos) {
                    const b = src[scan];
                    if (b == ' ' or b == '\t' or b == '\r') {
                        scan += 1;
                    } else if (scan + 1 < pos and b == '/' and src[scan + 1] == '/') {
                        line_comment_start = scan;
                        break;
                    } else if (scan + 1 < pos and b == '/' and src[scan + 1] == '*') {
                        scan += 2;
                        while (scan + 1 < pos and !(src[scan] == '*' and src[scan + 1] == '/')) : (scan += 1) {}
                        if (scan + 1 < pos) {
                            scan += 2;
                        } else {
                            break;
                        }
                    } else {
                        break;
                    }
                }
                if (line_comment_start) |lc| {
                    if (std.mem.indexOf(u8, src[lc..pos], "@internal") != null) return true;
                    pos = lc;
                    continue;
                }
            }
            break;
        }
        return false;
    }

    fn isInternalDecl(self: *const Emitter, node: NodeId) bool {
        if (self.hasLeadingInternalCommentAt(self.hir.spanOf(node).start)) return true;
        if (self.hir.kindOf(node) == .export_decl) {
            const ex = hir_mod.exportOf(self.hir, node);
            if (ex.decl != hir_mod.none_node_id and self.hasLeadingInternalCommentAt(self.hir.spanOf(ex.decl).start)) {
                return true;
            }
        }
        return false;
    }

    fn shouldEmit(self: *const Emitter, node: NodeId) bool {
        if (self.options.strip_internal and self.isInternalDecl(node)) return false;
        return switch (self.hir.kindOf(node)) {
            .fn_decl,
            .class_decl,
            .interface_decl,
            .type_alias_decl,
            .enum_decl,
            .namespace_decl,
            .var_decl,
            .let_decl,
            .const_decl,
            => !self.filter_locals or self.kept_locals.contains(node) or self.isAmbientModuleBlock(node),
            .export_decl => true,
            .import_decl => self.importHasUsedBinding(node),
            else => false,
        };
    }

    fn noteImportUse(self: *Emitter, name: []const u8) !void {
        if (self.collect_import_uses) try self.import_uses.put(self.gpa, name, {});
    }

    fn importNameUsed(self: *const Emitter, name: []const u8) bool {
        return !self.filter_imports or self.import_uses.contains(name);
    }

    fn importBindingUsed(self: *const Emitter, binding: NodeId) bool {
        return binding != hir_mod.none_node_id and self.importNameUsed(self.interner.get(hir_mod.identifierOf(self.hir, binding).name));
    }

    fn importHasUsedBinding(self: *const Emitter, node: NodeId) bool {
        const imp = hir_mod.importOf(self.hir, node);
        if (imp.is_export) return true;
        const named = hir_mod.importNamed(self.hir, node);
        if (imp.default_binding == hir_mod.none_node_id and imp.namespace_binding == hir_mod.none_node_id and named.len == 0) return true;
        if (self.importBindingUsed(imp.default_binding) or self.importBindingUsed(imp.namespace_binding)) return true;
        for (named) |specifier| {
            if (self.hir.kindOf(specifier) != .import_specifier) continue;
            if (self.importNameUsed(self.interner.get(hir_mod.importSpecifierOf(self.hir, specifier).local))) return true;
        }
        return false;
    }

    fn emitDeclaration(self: *Emitter, node: NodeId) anyerror!void {
        if (self.recursion_depth >= MAX_RECURSION_DEPTH) return error.NestingTooDeep;
        self.recursion_depth += 1;
        defer self.recursion_depth -= 1;
        try self.indent();
        const skip_outer_map = self.hir.kindOf(node) == .export_decl and blk: {
            const ex = hir_mod.exportOf(self.hir, node);
            break :blk ex.is_default and ex.decl != hir_mod.none_node_id and self.hir.kindOf(ex.decl) == .identifier;
        };
        if (!skip_outer_map) {
            var outer_start = self.hir.spanOf(node).start;
            if (self.hir.kindOf(node) == .enum_decl and hir_mod.enumOf(self.hir, node).is_const) {
                if (self.source) |src| outer_start = @intCast(walkBackModifiers(src, outer_start));
            }
            try self.mapAt(outer_start);
        }
        switch (self.hir.kindOf(node)) {
            .fn_decl => try self.emitFn(node, true),
            .class_decl => try self.emitClass(node),
            .interface_decl => try self.emitInterface(node),
            .type_alias_decl => try self.emitTypeAlias(node),
            .enum_decl => try self.emitEnum(node),
            .namespace_decl => try self.emitNamespace(node),
            .var_decl, .let_decl, .const_decl => try self.emitVarDecl(node),
            .import_decl => try self.emitImport(node),
            .export_decl => try self.emitExport(node),
            else => {},
        }
    }

    fn emitFn(self: *Emitter, node: NodeId, top_level: bool) !void {
        const f = hir_mod.fnDeclOf(self.hir, node);
        if (self.collect_import_uses and self.type_interner == null and f.return_type == hir_mod.none_node_id) {
            self.preserve_imports = true;
        }
        if (!top_level) {
            if (f.flags.is_private) {
                try self.emitMappedModifierBefore(node, "private");
                if (f.flags.is_static) try self.emitMappedModifierBefore(node, "static");
                if (f.flags.is_getter) try self.write("get ");
                if (f.flags.is_setter) try self.write("set ");
                if (f.flags.is_constructor) {
                    try self.write("constructor");
                } else {
                    try self.emitPropertyKey(f.name, f.flags.is_computed_name);
                    if (f.flags.is_optional) try self.write("?");
                }
                if (f.flags.is_constructor or f.flags.is_getter) try self.write("()");
                if (f.flags.is_setter) try self.write("(value)");
                try self.write(";");
                try self.mapAt(self.hir.spanOf(node).end);
                return;
            }
            if (f.flags.is_protected) try self.emitMappedModifierBefore(node, "protected");
            if (f.flags.is_static) try self.emitMappedModifierBefore(node, "static");
            if (f.flags.is_abstract) try self.emitMappedModifierBefore(node, "abstract");
            if (f.flags.is_getter) try self.write("get ");
            if (f.flags.is_setter) try self.write("set ");
        } else {
            if (self.namespace_depth == 0 and !self.in_export_default) try self.write("declare ");
            try self.write("function ");
        }
        if (f.flags.is_constructor) {
            try self.write("constructor");
        } else if (!top_level) {
            try self.emitPropertyKey(f.name, f.flags.is_computed_name);
        } else if (f.name != hir_mod.none_node_id) {
            try self.emitIdentifier(f.name);
        }
        if (!top_level and f.flags.is_optional) try self.write("?");
        try self.emitFnSignature(node);
        try self.write(";");
        try self.mapAt(self.hir.spanOf(node).end);
    }

    /// Emit a function's type parameters, parameters and return type.
    fn emitFnSignature(self: *Emitter, node: NodeId) !void {
        const f = hir_mod.fnDeclOf(self.hir, node);
        try self.emitTypeParameters(hir_mod.fnTypeParams(self.hir, node));
        const saved_fn_jsdoc = self.current_fn_jsdoc;
        defer self.current_fn_jsdoc = saved_fn_jsdoc;
        if (self.options.is_js_source) {
            if (self.source) |src| {
                self.current_fn_jsdoc = leadingJsDocBlockBody(src, self.hir.spanOf(node).start);
            }
        }
        try self.write("(");
        const params = hir_mod.fnParams(self.hir, node);
        for (params, 0..) |p, i| {
            if (i > 0) try self.write(", ");
            try self.emitParameter(p, self.parameterForm(params[i..]));
        }
        try self.write(")");
        if (!f.flags.is_constructor and !f.flags.is_setter) {
            if (f.return_type != hir_mod.none_node_id) {
                try self.write(": ");
                try self.emitTypeNode(f.return_type);
            } else if (self.options.is_js_source and self.current_fn_jsdoc != null and extractJsDocReturnsType(self.current_fn_jsdoc.?) != null) {
                try self.write(": ");
                try self.write(extractJsDocReturnsType(self.current_fn_jsdoc.?).?);
            } else if (try self.renderInferredReturn(node, f.name)) |rendered| {
                defer self.gpa.free(rendered);
                try self.write(": ");
                try self.write(rendered);
            }
        }
    }

    fn isFunctionExpr(self: *const Emitter, node: NodeId) bool {
        if (node == hir_mod.none_node_id) return false;
        const kind = self.hir.kindOf(node);
        return kind == .arrow_fn or kind == .fn_expr;
    }

    fn isFunctionNode(self: *const Emitter, node: NodeId) bool {
        return self.isFunctionExpr(node) or (node != hir_mod.none_node_id and self.hir.kindOf(node) == .fn_decl);
    }

    fn isAsConstExpr(self: *const Emitter, node: NodeId) bool {
        if (node == hir_mod.none_node_id) return false;
        const k = self.hir.kindOf(node);
        if (k != .as_expr and k != .type_assertion) return false;
        const a = hir_mod.asExpressionOf(self.hir, node);
        if (a.type_node == hir_mod.none_node_id or self.hir.kindOf(a.type_node) != .type_ref) return false;
        const r = hir_mod.typeRefOf(self.hir, a.type_node);
        return std.mem.eql(u8, self.interner.get(r.name), "const");
    }

    fn widenLiteralType(ti: *const ts_checker.Interner, id: ts_checker.TypeId) ts_checker.TypeId {
        if (id == 0 or id >= ti.pool.typeCount()) return id;
        const flags = ti.pool.flagsOf(id);
        if (flags.is_union or flags.is_intersection or !flags.is_literal or flags.is_enum_literal or flags.is_unique_symbol) {
            return id;
        }
        return switch (ti.literalOf(id)) {
            .string_lit => ts_checker.types.Primitive.string_t,
            .number_lit => ts_checker.types.Primitive.number_t,
            .boolean_lit => ts_checker.types.Primitive.boolean_t,
            .bigint_lit => ts_checker.types.Primitive.bigint_t,
            .symbol_lit => id,
        };
    }

    fn appendEscapedRawHirString(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, raw: []const u8) !void {
        const needs_decode = std.mem.indexOfScalar(u8, raw, '\\') != null or
            std.mem.indexOfScalar(u8, raw, '\r') != null;
        if (needs_decode) {
            var cooked: std.ArrayListUnmanaged(u8) = .empty;
            defer cooked.deinit(gpa);
            try ts_checker.string_literal.appendCookedStringText(gpa, raw, &cooked);
            try appendEscapedDoubleQuoted(buf, gpa, cooked.items);
        } else {
            try appendEscapedDoubleQuoted(buf, gpa, raw);
        }
    }

    fn appendEscapedDoubleQuoted(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, s: []const u8) !void {
        try buf.append(gpa, '"');
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            switch (c) {
                '\\' => {
                    try buf.appendSlice(gpa, "\\\\");
                    i += 1;
                },
                '\n' => {
                    try buf.appendSlice(gpa, "\\n");
                    i += 1;
                },
                '\r' => {
                    try buf.appendSlice(gpa, "\\r");
                    i += 1;
                },
                '\t' => {
                    try buf.appendSlice(gpa, "\\t");
                    i += 1;
                },
                8 => {
                    try buf.appendSlice(gpa, "\\b");
                    i += 1;
                },
                12 => {
                    try buf.appendSlice(gpa, "\\f");
                    i += 1;
                },
                11 => {
                    try buf.appendSlice(gpa, "\\v");
                    i += 1;
                },
                0 => {
                    // `\0` in front of a digit would read as an octal escape.
                    const digit_follows = i + 1 < s.len and std.ascii.isDigit(s[i + 1]);
                    try buf.appendSlice(gpa, if (digit_follows) "\\x00" else "\\0");
                    i += 1;
                },
                '"' => {
                    try buf.appendSlice(gpa, "\\\"");
                    i += 1;
                },
                else => {
                    if (c < 0x20) {
                        var hex_buf: [6]u8 = undefined;
                        const esc = std.fmt.bufPrint(&hex_buf, "\\u{X:0>4}", .{@as(u16, c)}) catch unreachable;
                        try buf.appendSlice(gpa, esc);
                        i += 1;
                        continue;
                    }
                    if (c >= 0x80) {
                        const seq_len = std.unicode.utf8ByteSequenceLength(c) catch 0;
                        if (seq_len > 0 and i + seq_len <= s.len) {
                            if (std.unicode.wtf8Decode(s[i .. i + seq_len])) |cp| {
                                var hex_buf: [12]u8 = undefined;
                                if (cp <= 0xFFFF) {
                                    const esc = std.fmt.bufPrint(&hex_buf, "\\u{X:0>4}", .{cp}) catch unreachable;
                                    try buf.appendSlice(gpa, esc);
                                } else {
                                    const adj = cp - 0x10000;
                                    const hi: u16 = @intCast(0xD800 + (adj >> 10));
                                    const lo: u16 = @intCast(0xDC00 + (adj & 0x3FF));
                                    const esc = std.fmt.bufPrint(&hex_buf, "\\u{X:0>4}\\u{X:0>4}", .{ hi, lo }) catch unreachable;
                                    try buf.appendSlice(gpa, esc);
                                }
                                i += seq_len;
                                continue;
                            } else |_| {}
                        }
                    }
                    try buf.append(gpa, c);
                    i += 1;
                },
            }
        }
        try buf.append(gpa, '"');
    }

    fn appendIndentDepth(self: *const Emitter, buf: *std.ArrayListUnmanaged(u8), depth: u32) !void {
        var i: u32 = 0;
        while (i < depth) : (i += 1) try buf.appendSlice(self.gpa, self.options.indent);
    }

    fn appendNormalizedBigIntLiteral(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, digits: []const u8, negative: bool) !void {
        const cleaned = try gpa.alloc(u8, digits.len);
        defer gpa.free(cleaned);
        var len: usize = 0;
        for (digits) |c| {
            if (c == '_') continue;
            cleaned[len] = std.ascii.toLower(c);
            len += 1;
        }
        const plain = cleaned[0..len];
        const base: u8 = if (std.mem.startsWith(u8, plain, "0b"))
            2
        else if (std.mem.startsWith(u8, plain, "0o"))
            8
        else if (std.mem.startsWith(u8, plain, "0x"))
            16
        else
            10;
        const body = if (base == 10) plain else plain[2..];
        var value = try std.math.big.int.Managed.init(gpa);
        defer value.deinit();
        if (value.setString(base, body)) |_| {
            const is_zero = value.eqlZero();
            if (negative and !is_zero) try buf.append(gpa, '-');
            const decimal = try value.toString(gpa, 10, .lower);
            defer gpa.free(decimal);
            try buf.appendSlice(gpa, decimal);
            try buf.append(gpa, 'n');
        } else |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (negative) try buf.append(gpa, '-');
            try buf.appendSlice(gpa, plain);
            try buf.append(gpa, 'n');
        }
    }

    fn emitSimpleLiteralInitializer(self: *Emitter, init_node: NodeId) !bool {
        if (init_node == hir_mod.none_node_id) return false;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.gpa);
        switch (self.hir.kindOf(init_node)) {
            .literal_string => {
                const s = hir_mod.literalStringOf(self.hir, init_node);
                try appendEscapedRawHirString(&buf, self.gpa, self.interner.get(s.value));
            },
            .literal_number => {
                var nbuf: [64]u8 = undefined;
                const raw_v = hir_mod.literalNumberOf(self.hir, init_node);
                const v = if (raw_v == 0.0) 0.0 else raw_v;
                const formatted = ts_checker.number_literal.format(&nbuf, v) catch return false;
                try buf.appendSlice(self.gpa, formatted);
            },
            .literal_bool => {
                try buf.appendSlice(self.gpa, if (hir_mod.literalBoolOf(self.hir, init_node)) "true" else "false");
            },
            .literal_bigint => {
                const b = hir_mod.literalBigIntOf(self.hir, init_node);
                try appendNormalizedBigIntLiteral(&buf, self.gpa, self.interner.get(b.digits), false);
            },
            .unary_op => {
                const u = hir_mod.unaryOf(self.hir, init_node);
                if (u.op != .neg) return false;
                switch (self.hir.kindOf(u.operand)) {
                    .literal_number => {
                        var nbuf: [64]u8 = undefined;
                        const neg = -hir_mod.literalNumberOf(self.hir, u.operand);
                        const norm = if (neg == 0.0) 0.0 else neg;
                        const formatted = ts_checker.number_literal.format(&nbuf, norm) catch return false;
                        try buf.appendSlice(self.gpa, formatted);
                    },
                    .literal_bigint => {
                        const b = hir_mod.literalBigIntOf(self.hir, u.operand);
                        try appendNormalizedBigIntLiteral(&buf, self.gpa, self.interner.get(b.digits), true);
                    },
                    else => return false,
                }
            },
            else => return false,
        }
        try self.write(" = ");
        try self.write(buf.items);
        return true;
    }

    fn isSimpleJsIdentifier(name: []const u8) bool {
        if (name.len == 0) return false;
        const c0 = name[0];
        if (!(std.ascii.isAlphabetic(c0) or c0 == '_' or c0 == '$')) return false;
        for (name[1..]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '$')) return false;
        }
        return true;
    }

    fn lookupConstEnumTable(self: *const Emitter, name: []const u8) ?*const js_emit.ConstEnumTable {
        if (self.local_const_enums.getPtr(name)) |tbl| return tbl;
        if (self.options.external_const_enums) |ext| {
            if (ext.getPtr(name)) |tbl| return tbl;
        }
        return null;
    }

    fn emitConstEnumInitializer(self: *Emitter, init_node: NodeId) !bool {
        if (init_node == hir_mod.none_node_id) return false;
        var enum_name: []const u8 = "";
        var member_name: []const u8 = "";
        switch (self.hir.kindOf(init_node)) {
            .member_access => {
                const m = hir_mod.memberOf(self.hir, init_node);
                if (m.optional or self.hir.kindOf(m.object) != .identifier) return false;
                enum_name = self.interner.get(hir_mod.identifierOf(self.hir, m.object).name);
                member_name = self.interner.get(m.name);
            },
            .element_access => {
                const el = hir_mod.elementOf(self.hir, init_node);
                if (el.optional or self.hir.kindOf(el.object) != .identifier or self.hir.kindOf(el.index) != .literal_string) return false;
                enum_name = self.interner.get(hir_mod.identifierOf(self.hir, el.object).name);
                member_name = self.interner.get(hir_mod.literalStringOf(self.hir, el.index).value);
            },
            else => return false,
        }
        const tbl = self.lookupConstEnumTable(enum_name) orelse return false;
        const val = tbl.get(member_name) orelse return false;
        const canonical = tbl.firstMemberNameForValue(val) orelse member_name;
        if (self.collect_import_uses) try self.import_uses.put(self.gpa, enum_name, {});
        try self.write(" = ");
        try self.write(enum_name);
        if (isSimpleJsIdentifier(canonical)) {
            try self.write(".");
            try self.write(canonical);
        } else {
            var qbuf: std.ArrayListUnmanaged(u8) = .empty;
            defer qbuf.deinit(self.gpa);
            try appendEscapedRawHirString(&qbuf, self.gpa, canonical);
            try self.write("[");
            try self.write(qbuf.items);
            try self.write("]");
        }
        try self.mapAt(self.hir.spanOf(init_node).end);
        return true;
    }

    const TypeRenderErr = error{ OutOfMemory, CyclicStructure };

    fn nominalNameOf(self: *const Emitter, ti: *const ts_checker.Interner, id: ts_checker.TypeId) ?[]const u8 {
        if (self.type_names.get(id)) |nominal| return nominal;
        const flags = ti.pool.flagsOf(id);
        if (!flags.is_object_type or flags.is_union or flags.is_intersection or ti.objectIsArrayType(id)) return null;
        for (ti.objectMembers(id)) |m| {
            if (m.decl_node == hir_mod.none_node_id or m.decl_node >= self.hir.nodeCount()) continue;
            var cur = self.hir.parentOf(m.decl_node);
            var hops: u32 = 0;
            while (cur != hir_mod.none_node_id and hops < 4) : ({
                cur = self.hir.parentOf(cur);
                hops += 1;
            }) {
                switch (self.hir.kindOf(cur)) {
                    .class_decl => {
                        const c = hir_mod.classOf(self.hir, cur);
                        if (c.name != hir_mod.none_node_id and self.hir.kindOf(c.name) == .identifier) {
                            return self.interner.get(hir_mod.identifierOf(self.hir, c.name).name);
                        }
                        return null;
                    },
                    .interface_decl => {
                        const iface = hir_mod.interfaceOf(self.hir, cur);
                        if (iface.name != hir_mod.none_node_id and self.hir.kindOf(iface.name) == .identifier) {
                            return self.interner.get(hir_mod.identifierOf(self.hir, iface.name).name);
                        }
                        return null;
                    },
                    .object_literal => return null,
                    else => {},
                }
            }
        }
        return null;
    }

    fn renderTypeIdInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        raw_id: ts_checker.TypeId,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
        widen_single_literal: bool,
        strip_undefined: bool,
        readonly_tuple: bool,
    ) TypeRenderErr!void {
        // `stack` stops cycles; these stop a type that keeps growing.
        if (rec_depth > 32 or (rec_depth > 8 and buf.items.len > 64 * 1024)) {
            try buf.appendSlice(self.gpa, "any");
            return;
        }
        const id = if (widen_single_literal) widenLiteralType(ti, raw_id) else raw_id;
        if (id == 0 or id >= ti.pool.typeCount()) {
            try buf.appendSlice(self.gpa, "any");
            return;
        }
        const flags = ti.pool.flagsOf(id);
        if (self.options.checked_types) |checked| {
            if (try self.renderNamedTypeInto(buf, ti, checked, id, rec_depth, indent_depth, stack)) return;
        } else if (self.nominalNameOf(ti, id)) |nominal| {
            try self.noteImportUse(nominal);
            try buf.appendSlice(self.gpa, nominal);
            return;
        }
        const tracks = flags.is_object_type or flags.is_signature or flags.is_union or flags.is_intersection or flags.is_tuple;
        if (tracks) {
            for (stack.items) |seen| {
                if (seen == id) return error.CyclicStructure;
            }
            try stack.append(self.gpa, id);
        }
        defer {
            if (tracks) _ = stack.pop();
        }
        // Dispatch compound union/intersection types BEFORE checking `is_literal`,
        // `is_tuple`, `is_object_type`, `is_signature`, or primitive flags because
        // compound headers OR-merge constituent flags while owning union/intersection payloads!
        if (flags.is_union) {
            const members = ti.unionMembers(id);
            var has_true = false;
            var has_false = false;
            for (members) |m| {
                const mf = ti.pool.flagsOf(m);
                if (mf.is_literal and !mf.is_enum_literal and !mf.is_union and !mf.is_intersection) {
                    if (ti.literalOfOrNull(m)) |lit| {
                        switch (lit) {
                            .boolean_lit => |bv| if (bv) {
                                has_true = true;
                            } else {
                                has_false = true;
                            },
                            else => {},
                        }
                    }
                }
            }
            const collapse_bool = has_true and has_false;
            var emitted_bool = false;
            var first = true;
            var has_null = false;
            var has_undefined = false;
            for (members) |m| {
                const mf = ti.pool.flagsOf(m);
                if (mf.is_null and !mf.is_union and !mf.is_intersection) {
                    has_null = true;
                    continue;
                }
                if (mf.is_undefined and !mf.is_union and !mf.is_intersection) {
                    has_undefined = true;
                    continue;
                }
                if (collapse_bool and mf.is_literal and !mf.is_enum_literal and !mf.is_union and !mf.is_intersection) {
                    if (ti.literalOfOrNull(m)) |lit| {
                        if (lit == .boolean_lit) {
                            if (!emitted_bool) {
                                if (!first) try buf.appendSlice(self.gpa, " | ");
                                try buf.appendSlice(self.gpa, "boolean");
                                first = false;
                                emitted_bool = true;
                            }
                            continue;
                        }
                    }
                }
                if (!first) try buf.appendSlice(self.gpa, " | ");
                const start = buf.items.len;
                try self.renderTypeIdInto(buf, ti, m, rec_depth + 1, indent_depth, stack, false, false, false);
                if (mf.is_signature and !mf.is_union and !mf.is_intersection) try self.wrapCompound(buf, start);
                first = false;
            }
            if (has_null) {
                if (!first) try buf.appendSlice(self.gpa, " | ");
                try buf.appendSlice(self.gpa, "null");
                first = false;
            }
            if (has_undefined and (!strip_undefined or first)) {
                if (!first) try buf.appendSlice(self.gpa, " | ");
                try buf.appendSlice(self.gpa, "undefined");
            }
            return;
        }
        if (flags.is_intersection) {
            const members = ti.intersectionMembers(id);
            for (members, 0..) |m, idx| {
                if (idx > 0) try buf.appendSlice(self.gpa, " & ");
                const mf = ti.pool.flagsOf(m);
                const start = buf.items.len;
                try self.renderTypeIdInto(buf, ti, m, rec_depth + 1, indent_depth, stack, false, false, false);
                if (mf.is_union or (mf.is_signature and !mf.is_intersection)) try self.wrapCompound(buf, start);
            }
            return;
        }
        if (flags.is_any) return buf.appendSlice(self.gpa, "any");
        if (flags.is_unknown) return buf.appendSlice(self.gpa, "unknown");
        if (flags.is_never) return buf.appendSlice(self.gpa, "never");
        if (flags.is_void) return buf.appendSlice(self.gpa, "void");
        if (flags.is_null) return buf.appendSlice(self.gpa, "null");
        if (flags.is_undefined) return buf.appendSlice(self.gpa, "undefined");
        if (flags.is_literal) {
            if (flags.is_enum_literal) {
                if (ti.enumLiteralInfo(id)) |info| {
                    const enum_name = self.interner.get(info.enum_name);
                    const foreign: ?ImportedName = if (self.file_types.contains(enum_name)) null else if (self.options.imported_names) |names|
                        try names.enumNamed(names.context, enum_name, null)
                    else
                        null;
                    if (self.imported_types.get(enum_name)) |local| {
                        try self.noteImportUse(local);
                        try buf.appendSlice(self.gpa, local);
                    } else if (foreign) |name| {
                        if (name.module.len > 0) try self.appendImportType(buf, name.module);
                        try buf.appendSlice(self.gpa, name.path);
                    } else {
                        try self.noteImportUse(enum_name);
                        try buf.appendSlice(self.gpa, enum_name);
                    }
                    try buf.append(self.gpa, '.');
                    try buf.appendSlice(self.gpa, self.interner.get(info.member_name));
                    return;
                }
            }
            switch (ti.literalOf(id)) {
                .string_lit => |sid| try appendEscapedRawHirString(buf, self.gpa, self.interner.get(sid)),
                .number_lit => |bits| {
                    const v: f64 = @bitCast(bits);
                    var nbuf: [64]u8 = undefined;
                    const formatted = ts_checker.number_literal.format(&nbuf, v) catch "NaN";
                    try buf.appendSlice(self.gpa, formatted);
                },
                .boolean_lit => |b| try buf.appendSlice(self.gpa, if (b) "true" else "false"),
                .symbol_lit => try buf.appendSlice(self.gpa, "unique symbol"),
                .bigint_lit => |sid| {
                    try buf.appendSlice(self.gpa, self.interner.get(sid));
                    try buf.append(self.gpa, 'n');
                },
            }
            return;
        }
        if (flags.is_tuple) {
            const payload = ti.pool.tuple_payloads.items[ti.pool.payloadOf(id)];
            const elems = ti.pool.tuple_element_pool.items[payload.elements_start .. payload.elements_start + payload.elements_len];
            if (readonly_tuple) try buf.appendSlice(self.gpa, "readonly ");
            try buf.append(self.gpa, '[');
            for (elems, 0..) |el, idx| {
                if (idx > 0) try buf.appendSlice(self.gpa, ", ");
                if (el.is_rest) try buf.appendSlice(self.gpa, "...");
                try self.renderTypeIdInto(buf, ti, el.type, rec_depth + 1, indent_depth, stack, false, false, false);
                if (el.is_optional) try buf.append(self.gpa, '?');
            }
            try buf.append(self.gpa, ']');
            return;
        }
        if (flags.is_object_type and !flags.is_union and !flags.is_intersection) {
            if (self.options.checked_types) |checked| {
                if (try self.renderCheckedTupleInto(buf, ti, checked, id, rec_depth, indent_depth, stack)) return;
            }
            if (ti.objectIsArrayType(id) or self.isReadonlyArray(ti, id)) {
                const members = ti.objectMembers(id);
                var is_ro = false;
                for (members) |m| {
                    if (std.mem.eql(u8, self.interner.get(m.name), "length") and m.is_readonly) {
                        is_ro = true;
                        break;
                    }
                }
                if (is_ro) try buf.appendSlice(self.gpa, "readonly ");
                const elem = ti.objectNumberIndex(id);
                const start = buf.items.len;
                try self.renderTypeIdInto(buf, ti, elem, rec_depth + 1, indent_depth, stack, false, false, false);
                try self.wrapCompound(buf, start);
                try buf.appendSlice(self.gpa, "[]");
                return;
            }
            const members = ti.objectMembers(id);
            for (members) |m| {
                // The checker's own shape for `Promise<T>` records `T` here.
                if (!std.mem.eql(u8, self.interner.get(m.name), "__home_promise_value")) continue;
                try buf.appendSlice(self.gpa, "Promise<");
                try self.renderTypeIdInto(buf, ti, m.type, rec_depth + 1, indent_depth, stack, false, false, false);
                return buf.append(self.gpa, '>');
            }
            if (readonly_tuple) {
                var tuple_count: usize = 0;
                var all_tuple = true;
                var has_length = false;
                for (members) |m| {
                    const nm = self.interner.get(m.name);
                    if (std.mem.eql(u8, nm, "length")) {
                        has_length = true;
                        continue;
                    }
                    const parsed = std.fmt.parseInt(usize, nm, 10) catch {
                        all_tuple = false;
                        break;
                    };
                    if (parsed != tuple_count) {
                        all_tuple = false;
                        break;
                    }
                    tuple_count += 1;
                }
                if (all_tuple and has_length and tuple_count > 0) {
                    try buf.appendSlice(self.gpa, "readonly [");
                    var idx: usize = 0;
                    for (members) |m| {
                        const nm = self.interner.get(m.name);
                        if (std.mem.eql(u8, nm, "length")) continue;
                        if (idx > 0) try buf.appendSlice(self.gpa, ", ");
                        try self.renderTypeIdInto(buf, ti, m.type, rec_depth + 1, indent_depth, stack, false, false, false);
                        idx += 1;
                    }
                    try buf.append(self.gpa, ']');
                    return;
                }
            }
            const str_idx = ti.objectStringIndex(id);
            const num_idx = ti.objectNumberIndex(id);
            const has_entries = members.len > 0 or str_idx != ts_checker.types.Primitive.none or num_idx != ts_checker.types.Primitive.none;
            if (!has_entries) {
                try buf.appendSlice(self.gpa, "{}");
                return;
            }
            if (self.options.multiline_object_types) {
                try buf.append(self.gpa, '{');
                for (members) |m| {
                    try buf.appendSlice(self.gpa, self.options.newline);
                    try self.appendIndentDepth(buf, indent_depth + 1);
                    try self.renderObjectMemberInto(buf, ti, m, rec_depth + 1, indent_depth + 1, stack);
                    try buf.append(self.gpa, ';');
                }
                if (str_idx != ts_checker.types.Primitive.none) {
                    try buf.appendSlice(self.gpa, self.options.newline);
                    try self.appendIndentDepth(buf, indent_depth + 1);
                    try buf.appendSlice(self.gpa, "[x: string]: ");
                    try self.renderTypeIdInto(buf, ti, str_idx, rec_depth + 1, indent_depth + 1, stack, false, false, false);
                    try buf.append(self.gpa, ';');
                }
                if (num_idx != ts_checker.types.Primitive.none) {
                    try buf.appendSlice(self.gpa, self.options.newline);
                    try self.appendIndentDepth(buf, indent_depth + 1);
                    try buf.appendSlice(self.gpa, "[x: number]: ");
                    try self.renderTypeIdInto(buf, ti, num_idx, rec_depth + 1, indent_depth + 1, stack, false, false, false);
                    try buf.append(self.gpa, ';');
                }
                try buf.appendSlice(self.gpa, self.options.newline);
                try self.appendIndentDepth(buf, indent_depth);
                try buf.append(self.gpa, '}');
            } else {
                try buf.appendSlice(self.gpa, "{ ");
                var first = true;
                for (members) |m| {
                    if (!first) try buf.appendSlice(self.gpa, "; ");
                    first = false;
                    try self.renderObjectMemberInto(buf, ti, m, rec_depth + 1, indent_depth, stack);
                }
                if (str_idx != ts_checker.types.Primitive.none) {
                    if (!first) try buf.appendSlice(self.gpa, "; ");
                    first = false;
                    try buf.appendSlice(self.gpa, "[x: string]: ");
                    try self.renderTypeIdInto(buf, ti, str_idx, rec_depth + 1, indent_depth, stack, false, false, false);
                }
                if (num_idx != ts_checker.types.Primitive.none) {
                    if (!first) try buf.appendSlice(self.gpa, "; ");
                    try buf.appendSlice(self.gpa, "[x: number]: ");
                    try self.renderTypeIdInto(buf, ti, num_idx, rec_depth + 1, indent_depth, stack, false, false, false);
                }
                try buf.appendSlice(self.gpa, " }");
            }
            return;
        }
        if (flags.is_signature) {
            const decl = try self.signatureDeclOf(ti, id);
            return self.renderSignatureInto(buf, ti, id, decl, " => ", rec_depth, indent_depth, stack);
        }
        if (flags.is_keyof) {
            const pi = ti.pool.payloadOf(id);
            if (pi < ti.pool.keyof_payloads.items.len) {
                try buf.appendSlice(self.gpa, "keyof ");
                try self.renderTypeIdInto(buf, ti, ti.pool.keyof_payloads.items[pi].operand, rec_depth + 1, indent_depth, stack, false, false, false);
                return;
            }
        }
        if (flags.is_indexed_access) {
            const pi = ti.pool.payloadOf(id);
            if (pi < ti.pool.indexed_access_payloads.items.len) {
                const ia = ti.pool.indexed_access_payloads.items[pi];
                try self.renderTypeIdInto(buf, ti, ia.object, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.append(self.gpa, '[');
                try self.renderTypeIdInto(buf, ti, ia.index, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.append(self.gpa, ']');
                return;
            }
        }
        if (flags.is_conditional) {
            if (ti.conditionalPayloadOrNull(id)) |c| {
                try self.renderTypeIdInto(buf, ti, c.check_type, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.appendSlice(self.gpa, " extends ");
                try self.renderTypeIdInto(buf, ti, c.extends_type, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.appendSlice(self.gpa, " ? ");
                try self.renderTypeIdInto(buf, ti, c.true_branch, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.appendSlice(self.gpa, " : ");
                try self.renderTypeIdInto(buf, ti, c.false_branch, rec_depth + 1, indent_depth, stack, false, false, false);
                return;
            }
        }
        if (flags.is_mapped) {
            if (ti.mappedPayloadOrNull(id)) |m| {
                try buf.appendSlice(self.gpa, "{ ");
                if (m.readonly == .add) try buf.appendSlice(self.gpa, "readonly ") else if (m.readonly == .remove) try buf.appendSlice(self.gpa, "-readonly ");
                try buf.append(self.gpa, '[');
                if (m.key_parameter != ts_checker.types.Primitive.none and ti.pool.flagsOf(m.key_parameter).is_type_parameter) {
                    const kp = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(m.key_parameter)];
                    try buf.appendSlice(self.gpa, self.interner.get(kp.name));
                } else {
                    try buf.append(self.gpa, 'K');
                }
                try buf.appendSlice(self.gpa, " in ");
                try self.renderTypeIdInto(buf, ti, m.constraint, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.append(self.gpa, ']');
                if (m.optional == .add) try buf.append(self.gpa, '?') else if (m.optional == .remove) try buf.appendSlice(self.gpa, "-?");
                try buf.appendSlice(self.gpa, ": ");
                try self.renderTypeIdInto(buf, ti, m.template, rec_depth + 1, indent_depth, stack, false, false, false);
                try buf.appendSlice(self.gpa, " }");
                return;
            }
        }
        if (flags.is_template_literal) {
            const texts = ti.templateLiteralTexts(id);
            const tys = ti.templateLiteralTypes(id);
            try buf.append(self.gpa, '`');
            for (texts, 0..) |tid, i| {
                try buf.appendSlice(self.gpa, self.interner.get(tid));
                if (i < tys.len) {
                    try buf.appendSlice(self.gpa, "${");
                    try self.renderTypeIdInto(buf, ti, tys[i], rec_depth + 1, indent_depth, stack, false, false, false);
                    try buf.append(self.gpa, '}');
                }
            }
            try buf.append(self.gpa, '`');
            return;
        }
        if (flags.is_string_mapping) {
            const sm = ti.stringMappingPayload(id);
            const name = switch (sm.kind) {
                .uppercase => "Uppercase<",
                .lowercase => "Lowercase<",
                .capitalize => "Capitalize<",
                .uncapitalize => "Uncapitalize<",
            };
            try buf.appendSlice(self.gpa, name);
            try self.renderTypeIdInto(buf, ti, sm.inner, rec_depth + 1, indent_depth, stack, false, false, false);
            try buf.append(self.gpa, '>');
            return;
        }
        if (flags.is_string) return buf.appendSlice(self.gpa, "string");
        if (flags.is_number) return buf.appendSlice(self.gpa, "number");
        if (flags.is_boolean) return buf.appendSlice(self.gpa, "boolean");
        if (flags.is_bigint) return buf.appendSlice(self.gpa, "bigint");
        if (flags.is_symbol) return buf.appendSlice(self.gpa, "symbol");
        if (flags.is_object) return buf.appendSlice(self.gpa, "object");
        if (flags.is_type_parameter) {
            const tp = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(id)];
            try buf.appendSlice(self.gpa, self.interner.get(tp.name));
            return;
        }
        try buf.appendSlice(self.gpa, "any");
    }

    /// Put parentheses around the type printed since `start`, so that `[]`,
    /// `&` or `|` can follow, unless it is one term like `Name<A>` or `{ … }`.
    fn wrapCompound(self: *Emitter, buf: *std.ArrayListUnmanaged(u8), start: usize) error{OutOfMemory}!void {
        var depth: usize = 0;
        var quote: ?u8 = null;
        for (buf.items[start..], start..) |byte, i| {
            if (quote) |open| {
                if (byte == open and buf.items[i - 1] != '\\') quote = null;
                continue;
            }
            switch (byte) {
                '"', '\'', '`' => quote = byte,
                '(', '[', '{', '<' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                '>' => if (buf.items[i - 1] != '=') {
                    depth -|= 1;
                },
                ' ' => if (depth == 0) break,
                else => {},
            }
        } else return;
        try buf.insert(self.gpa, start, '(');
        try buf.append(self.gpa, ')');
    }

    /// Another file's `readonly T[]` arrives as an object with a length and a
    /// readonly number index.
    fn isReadonlyArray(self: *const Emitter, ti: *const ts_checker.Interner, id: ts_checker.TypeId) bool {
        const checked = self.options.checked_types orelse return false;
        const members = ti.objectMembers(id);
        return members.len == 1 and members[0].is_readonly and std.mem.eql(u8, self.interner.get(members[0].name), "length") and
            checked.readonly_index_types.contains(id) and ti.objectStringIndex(id) == ts_checker.types.Primitive.none and
            ti.objectNumberIndex(id) != ts_checker.types.Primitive.none;
    }

    fn renderObjectMemberInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        m: ts_checker.types.ObjectMember,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!void {
        const member_name = self.interner.get(m.name);
        const decl = self.memberDeclOf(m);
        const is_signature = ti.isSignature(m.type);
        const is_call_sig = std.mem.eql(u8, member_name, "__call");
        const is_construct_sig = std.mem.eql(u8, member_name, "__construct");
        if ((is_call_sig or is_construct_sig) and is_signature) {
            if (is_construct_sig) try buf.appendSlice(self.gpa, "new ");
            return self.renderSignatureInto(buf, ti, m.type, decl.signature, ": ", rec_depth, indent_depth, stack);
        }
        if ((m.is_readonly and !m.is_namespace_export) or self.isGetterOnly(m.decl_node)) try buf.appendSlice(self.gpa, "readonly ");
        if (decl.written_name == null and std.mem.startsWith(u8, member_name, "Symbol.")) {
            // The checker names a `[Symbol.iterator]` member "Symbol.iterator",
            // and one keyed by a unique symbol `key` "[computed:key]".
            try buf.print(self.gpa, "[{s}]", .{member_name});
        } else if (decl.written_name == null and std.mem.startsWith(u8, member_name, computed_name_prefix)) {
            const key = member_name[computed_name_prefix.len .. member_name.len - 1];
            try self.noteImportUse(key[0 .. std.mem.indexOfScalar(u8, key, '.') orelse key.len]);
            try buf.print(self.gpa, "[{s}]", .{key});
        } else {
            try self.appendPropertyName(buf, member_name, decl.written_name);
        }
        if (m.is_optional) try buf.append(self.gpa, '?');
        if (m.is_method and is_signature) {
            return self.renderSignatureInto(buf, ti, m.type, decl.signature, ": ", rec_depth, indent_depth, stack);
        }
        try buf.appendSlice(self.gpa, ": ");
        if (is_signature and decl.signature != null) {
            if (std.mem.indexOfScalar(ts_checker.TypeId, stack.items, m.type) != null) return error.CyclicStructure;
            try stack.append(self.gpa, m.type);
            defer _ = stack.pop();
            return self.renderSignatureInto(buf, ti, m.type, decl.signature, " => ", rec_depth, indent_depth, stack);
        }
        try self.renderTypeIdInto(buf, ti, m.type, rec_depth + 1, indent_depth, stack, false, false, false);
    }

    /// Library types an inferred type may be printed as. A generic type the
    /// checker names but this file neither declares nor imports prints by
    /// structure unless it is one of these.
    const library_types = std.StaticStringMap(void).initComptime(blk: {
        const names = ts_checker.ProgramClassSchema.builtin_object_type_names ++
            ts_checker.ProgramClassSchema.builtin_generic_type_names ++ [_][]const u8{
            "WeakRef",        "MapIterator",         "SetIterator",          "ArrayIterator", "StringIterator",
            "Record",         "Partial",             "Required",             "Readonly",      "Pick",
            "Omit",           "Exclude",             "Extract",              "NonNullable",   "Awaited",
            "IteratorResult", "IteratorYieldResult", "IteratorReturnResult",
        };
        var entries: [names.len]struct { []const u8 } = undefined;
        for (names, 0..) |name, i| entries[i] = .{name};
        break :blk entries;
    });

    const TypeArguments = []const ts_checker.TypeId;

    /// Print a type the way TypeScript names it, `Name<Args>`, when the
    /// checker knows its name and the declaration file can see that name.
    /// Prints nothing and returns false otherwise.
    fn renderNamedTypeInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        checked: *const ts_checker.CheckedTypes,
        id: ts_checker.TypeId,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!bool {
        if (id < ts_checker.types.Primitive.first_dynamic) return false;
        const flags = ti.pool.flagsOf(id);
        const is_compound = flags.is_union or flags.is_intersection;
        var name: TypeReference = undefined;
        var args: TypeArguments = &.{};
        if (flags.is_instantiation and !is_compound) {
            const reference = ti.pool.instantiation_payloads.items[ti.pool.payloadOf(id)];
            args = ti.pool.type_arg_pool.items[reference.args_start..][0..reference.args_len];
            name = try self.definitionReference(checked, reference.origin, args.len) orelse {
                // It has no name here, so print what it stands for.
                const definition = ti.genericDefinition(reference.origin) orelse return false;
                if (args.len > 0 or definition.body < ts_checker.types.Primitive.first_dynamic) return false;
                try self.renderTypeIdInto(buf, ti, definition.body, rec_depth + 1, indent_depth, stack, false, false, false);
                return true;
            };
        } else if (!flags.is_object_type and !is_compound and !flags.is_signature and !flags.is_mapped and !flags.is_conditional) {
            return false;
        } else if (flags.is_object_type and !is_compound and ti.objectIsArrayType(id)) {
            return false;
        } else if (try self.enumReference(ti, id)) |found| {
            name = found;
        } else if (try self.unionAliasReference(ti, id)) |alias| {
            name = alias;
        } else if (try self.genericReference(ti, checked, id)) |generic| {
            name = generic.name;
            args = generic.args;
        } else if (checked.alias_type_args.contains(id) and !self.type_decls.contains(id)) {
            // Its name without the type arguments would be a different type.
            return false;
        } else if (try self.plainReference(ti, checked, id)) |plain| {
            name = plain;
        } else return false;

        if (name.is_value) try buf.appendSlice(self.gpa, "typeof ");
        if (name.is_shadowed) {
            try buf.appendSlice(self.gpa, "globalThis.");
        } else if (name.module.len > 0) {
            try self.appendImportType(buf, name.module);
        } else {
            const first = if (name.qualifier.len > 0) name.qualifier else name.text;
            try self.noteImportUse(first[0 .. std.mem.indexOfScalar(u8, first, '.') orelse first.len]);
        }
        try buf.appendSlice(self.gpa, name.qualifier);
        try buf.appendSlice(self.gpa, name.text);
        if (args.len == 0) {
            if (name.own_parameters.len == 0) return true;
            try buf.append(self.gpa, '<');
            for (name.own_parameters, 0..) |node, i| {
                if (i > 0) try buf.appendSlice(self.gpa, ", ");
                try buf.appendSlice(self.gpa, self.interner.get(hir_mod.typeParameterOf(self.hir, node).name));
            }
            try buf.append(self.gpa, '>');
            return true;
        }
        try buf.append(self.gpa, '<');
        for (args, 0..) |arg, i| {
            if (i > 0) try buf.appendSlice(self.gpa, ", ");
            try self.renderTypeIdInto(buf, ti, arg, rec_depth + 1, indent_depth, stack, false, false, false);
        }
        try buf.append(self.gpa, '>');
        return true;
    }

    fn appendImportType(self: *Emitter, buf: *std.ArrayListUnmanaged(u8), module: []const u8) error{OutOfMemory}!void {
        try buf.appendSlice(self.gpa, "import(");
        try appendEscapedRawHirString(buf, self.gpa, module);
        try buf.appendSlice(self.gpa, ").");
    }

    const TypeReference = struct {
        /// The module to name it through, `import("module").`.
        module: []const u8 = "",
        /// `N.` or `N.M.`, empty at the top level.
        qualifier: []const u8 = "",
        text: []const u8,
        /// The class value itself, `typeof C`.
        is_value: bool = false,
        /// A library type whose plain name means something else in this file.
        is_shadowed: bool = false,
        /// Set for a generic declaration's own type, `Box<T>` inside `Box`.
        own_parameters: []const NodeId = &.{},
    };

    /// `import("./box").Name` for a declaration of another file, given its
    /// checker origin, which ends in `path:position`.
    fn foreignReference(self: *const Emitter, origin: string_interner.StringId, arg_count: usize) error{OutOfMemory}!?TypeReference {
        const names = self.options.imported_names orelse return null;
        const place = originOf(self.interner.get(origin)) orelse return null;
        const name = try names.declaredAt(names.context, place.path, place.position) orelse return null;
        if (arg_count < name.least_arguments or arg_count > name.most_arguments) return null;
        return self.referenceTo(name);
    }

    fn referenceTo(self: *const Emitter, name: ImportedName) ?TypeReference {
        if (name.module.len > 0) return .{ .module = name.module, .text = name.path };
        // A global that a declaration of this file hides.
        const head = name.path[0 .. std.mem.indexOfScalar(u8, name.path, '.') orelse name.path.len];
        return .{ .text = name.path, .is_shadowed = !name.is_local and self.file_types.contains(head) };
    }

    /// The path and position in `decl:<length>:<path>:<position>`.
    fn originOf(text: []const u8) ?struct { path: []const u8, position: u32 } {
        const kind_end = std.mem.indexOfScalar(u8, text, ':') orelse return null;
        const length_end = std.mem.indexOfScalarPos(u8, text, kind_end + 1, ':') orelse return null;
        const length = std.fmt.parseInt(usize, text[kind_end + 1 .. length_end], 10) catch return null;
        const path_end = length_end + 1 + length;
        if (path_end >= text.len or text[path_end] != ':') return null;
        const digits = std.mem.sliceTo(text[path_end + 1 ..], ':');
        return .{ .path = text[length_end + 1 .. path_end], .position = std.fmt.parseInt(u32, digits, 10) catch return null };
    }

    /// The checker marks an enum's type with a `__enum:<block>:<Name>` member.
    fn enumReference(self: *const Emitter, ti: *const ts_checker.Interner, id: ts_checker.TypeId) error{OutOfMemory}!?TypeReference {
        if (!ti.pool.flagsOf(id).is_intersection or self.type_names.contains(id) or self.type_decls.contains(id)) return null;
        const prefix = "__enum:";
        for (ti.intersectionMembers(id)) |part| {
            if (part < ts_checker.types.Primitive.first_dynamic or !ti.pool.flagsOf(part).is_object_type) continue;
            const members = ti.objectMembers(part);
            if (members.len != 1) continue;
            const mark = self.interner.get(members[0].name);
            if (!std.mem.startsWith(u8, mark, prefix)) continue;
            const colon = std.mem.indexOfScalarPos(u8, mark, prefix.len, ':');
            const container = if (colon) |at| std.fmt.parseInt(u32, mark[prefix.len..at], 10) catch null else null;
            const text = mark[if (colon) |at| at + 1 else prefix.len..];
            if (self.imported_types.get(text)) |local| return .{ .text = local };
            if (self.options.imported_names) |names| {
                if (try names.enumNamed(names.context, text, container)) |name| return self.referenceTo(name);
            }
            // The mark is the checker's own; no file can write it.
            return .{ .text = if (self.file_types.contains(text)) text else "number" };
        }
        return null;
    }

    /// `type U = "a" | "b"` of another file, which the checker keeps on the union.
    fn unionAliasReference(self: *Emitter, ti: *const ts_checker.Interner, id: ts_checker.TypeId) error{OutOfMemory}!?TypeReference {
        if (!ti.pool.flagsOf(id).is_union or self.type_names.contains(id) or self.type_decls.contains(id)) return null;
        // Checking is over, so nothing moves the table while it is read.
        const alias = ti.union_alias_info.get(id) orelse return null;
        if (alias.origin == 0) return null;
        if (self.ownDefinitionReference(.{ .name = alias.name, .origin = alias.origin }, 0)) |own| return own;
        // The union does not record type arguments, so rule out `U<T>` first.
        return self.foreignReference(alias.origin, 0);
    }

    fn genericReference(self: *Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, id: ts_checker.TypeId) error{OutOfMemory}!?struct { name: TypeReference, args: TypeArguments } {
        if (checked.builtin_generic_kinds.get(id)) |kind| {
            const args = checked.alias_type_args.get(id) orelse checked.substituted_interface_display_args.get(id) orelse return null;
            // The checker reads a file's own `Map<K, V>` as the library's.
            const own = self.file_types.get(kind.name()) orelse hir_mod.none_node_id;
            if (own != hir_mod.none_node_id and self.argumentsFit(own, args.len)) return .{ .name = .{ .text = kind.name() }, .args = args };
            return .{ .name = self.libraryReference(kind.name()) orelse return null, .args = args };
        }
        var args = checked.alias_type_args.get(id) orelse checked.substituted_interface_display_args.get(id) orelse return null;
        if (args.len == 0) return null;
        const alias_text: ?[]const u8 = if (checked.alias_display_names.get(id)) |text| genericNameOf(text) else null;
        const text = alias_text orelse blk: {
            const name_id = checked.substituted_interface_display_names.get(id) orelse
                checked.class_name_by_instance.get(id) orelse return null;
            args = checked.substituted_interface_display_args.get(id) orelse args;
            break :blk self.interner.get(name_id);
        };
        // The Promise shape has its own rendering.
        if (std.mem.eql(u8, text, "Promise") and !self.file_types.contains("Promise")) return null;
        const decls = [_]?NodeId{
            if (checked.generic_instance_origins.get(id)) |origin| checked.local_alias_origins.get(origin) else null,
            checked.generic_interface_decl_by_instance.get(id),
            checked.class_decl_by_instance.get(id),
        };
        for (decls) |maybe| {
            const decl = maybe orelse continue;
            const reference = self.declarationReference(decl) orelse continue;
            if (std.mem.eql(u8, reference.text, text)) {
                return if (self.argumentsFit(decl, args.len)) .{ .name = reference, .args = args } else null;
            }
        }
        if (checked.generic_instance_origins.get(id)) |origin| if (checked.program_definition_names.get(origin)) |definition| {
            const reference = self.ownDefinitionReference(definition, args.len) orelse
                try self.foreignReference(definition.origin, args.len) orelse
                self.importedReference(checked, text) orelse return null;
            return .{ .name = reference, .args = args };
        };
        if (self.file_types.get(text)) |decl| {
            if (decl != hir_mod.none_node_id) {
                const reference = self.declarationReference(decl) orelse return null;
                return if (self.argumentsFit(decl, args.len)) .{ .name = reference, .args = args } else null;
            }
        }
        if (self.classOrigin(ti, checked, id)) |origin| {
            if (try self.foreignReference(origin, args.len)) |reference| return .{ .name = reference, .args = args };
        }
        if (self.importedReference(checked, text)) |reference| return .{ .name = reference, .args = args };
        // `new Renamed<A>()` is recorded under the name this file wrote.
        if (checked.class_name_by_instance.get(id)) |name| {
            if (self.importedReference(checked, self.interner.get(name))) |reference| {
                if (std.mem.eql(u8, reference.text, text)) return .{ .name = reference, .args = args };
            }
        }
        return .{ .name = self.libraryReference(text) orelse return null, .args = args };
    }

    /// The name of a type that has no type arguments of its own.
    fn plainReference(self: *Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, id: ts_checker.TypeId) error{OutOfMemory}!?TypeReference {
        if (self.type_decls.get(id)) |decl| {
            var reference = self.declarationReference(decl) orelse return null;
            reference.own_parameters = self.typeDeclarationParameters(decl);
            return reference;
        }
        // An import binding's own type, and enums.
        if (self.type_names.get(id)) |text| return .{ .text = text };
        for ([_]?NodeId{ checked.class_decl_by_instance.get(id), checked.local_named_type_decl_by_id.get(id), checked.generic_interface_decl_by_instance.get(id) }) |maybe| {
            const decl = maybe orelse continue;
            const reference = self.declarationReference(decl) orelse return null;
            return if (self.typeDeclarationParameters(decl).len == 0) reference else null;
        }
        if (checked.class_name_by_static.get(id)) |name| {
            const text = self.interner.get(name);
            const decl = self.file_types.get(text) orelse hir_mod.none_node_id;
            var reference: ?TypeReference = if (decl == hir_mod.none_node_id)
                try self.foreignClassValue(ti, checked, id) orelse self.importedReference(checked, text)
            else if (self.hir.kindOf(decl) == .class_decl) self.declarationReference(decl) else null;
            if (reference) |*r| r.is_value = true;
            return reference;
        }
        if (checked.generic_instance_origins.get(id)) |origin| if (checked.program_definition_names.contains(origin)) {
            const definition = ti.genericDefinition(origin) orelse return null;
            return if (definition.parameters_len == 0) self.definitionReference(checked, origin, 0) else null;
        };
        if (self.classOrigin(ti, checked, id)) |origin| {
            // Rules out a generic class whose arguments are not recorded.
            if (try self.foreignReference(origin, 0)) |foreign| return foreign;
        }
        for ([_]?string_interner.StringId{ checked.program_type_display_names.get(id), checked.class_name_by_instance.get(id) }) |maybe| {
            const name = maybe orelse continue;
            // A generic type whose arguments are not recorded has no short name.
            var definitions = checked.program_definition_names.iterator();
            while (definitions.next()) |entry| {
                if (entry.value_ptr.name != name) continue;
                const definition = ti.genericDefinition(entry.key_ptr.*) orelse return null;
                if (definition.parameters_len > 0) return null;
            }
            // Another file's `new C<string>()` arrives as a `C` without parameters.
            if (checked.class_name_by_instance.contains(id) and self.importedClassIsGeneric(ti, checked, name)) return null;
            return self.importedReference(checked, self.interner.get(name));
        }
        if (!ti.pool.flagsOf(id).is_object_type or ti.objectMembers(id).len == 0) return null;
        // `ReadableStream<string>` needs its arguments.
        if (checked.substituted_interface_display_args.contains(id) or checked.alias_type_args.contains(id)) return null;
        return self.libraryReference(checked.builtin_object_names.get(id) orelse return null);
    }

    fn foreignClassValue(self: *const Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, id: ts_checker.TypeId) error{OutOfMemory}!?TypeReference {
        const names = self.options.imported_names orelse return null;
        const origin = self.constructedOrigin(ti, checked, id) orelse return null;
        const place = originOf(self.interner.get(origin)) orelse return null;
        return self.referenceTo(try names.declaredAt(names.context, place.path, place.position) orelse return null);
    }

    /// Where the class of the instance type `id` was declared. An instance
    /// made here, `new C<number>()`, records only the class's name, so look
    /// for the one class value of that name.
    fn classOrigin(self: *const Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, id: ts_checker.TypeId) ?string_interner.StringId {
        if (checked.synthetic_program_class_origins.get(id)) |origin| return origin;
        const name = checked.class_name_by_instance.get(id) orelse return null;
        if (checked.class_decl_by_instance.contains(id)) return null;
        var found: ?string_interner.StringId = null;
        var statics = checked.class_name_by_static.iterator();
        while (statics.next()) |entry| {
            if (entry.value_ptr.* != name) continue;
            const origin = self.constructedOrigin(ti, checked, entry.key_ptr.*) orelse return null;
            if (found != null and found.? != origin) return null;
            found = origin;
        }
        return found;
    }

    /// Where the class whose value is `id` was declared, by what it constructs.
    fn constructedOrigin(self: *const Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, id: ts_checker.TypeId) ?string_interner.StringId {
        for (ti.objectMembers(id)) |member| {
            if (!std.mem.eql(u8, self.interner.get(member.name), "__construct") or !ti.isSignature(member.type)) continue;
            const instance = ti.signatureReturn(member.type) orelse return null;
            if (checked.synthetic_program_class_origins.get(instance)) |origin| return origin;
            const flags = ti.pool.flagsOf(instance);
            const definition = if (flags.is_instantiation and !flags.is_union and !flags.is_intersection)
                ti.pool.instantiation_payloads.items[ti.pool.payloadOf(instance)].origin
            else
                checked.generic_instance_origins.get(instance) orelse return null;
            return (checked.program_definition_names.get(definition) orelse return null).origin;
        }
        return null;
    }

    fn definitionReference(self: *Emitter, checked: *const ts_checker.CheckedTypes, origin: ts_checker.TypeId, arg_count: usize) error{OutOfMemory}!?TypeReference {
        if (checked.local_alias_origins.get(origin)) |decl| {
            return if (self.argumentsFit(decl, arg_count)) self.declarationReference(decl) else null;
        }
        const definition = checked.program_definition_names.get(origin) orelse return null;
        return self.ownDefinitionReference(definition, arg_count) orelse
            try self.foreignReference(definition.origin, arg_count) orelse
            self.importedReference(checked, self.interner.get(definition.name));
    }

    /// A declaration of this file that the checker reached through the program.
    fn ownDefinitionReference(self: *const Emitter, definition: anytype, arg_count: usize) ?TypeReference {
        const decl = self.file_types.get(self.interner.get(definition.name)) orelse return null;
        if (decl == hir_mod.none_node_id or !self.argumentsFit(decl, arg_count)) return null;
        // The origin ends in `path:position`.
        const origin = self.interner.get(definition.origin);
        const colon = std.mem.lastIndexOfScalar(u8, origin, ':') orelse return null;
        const position = std.fmt.parseInt(u32, origin[colon + 1 ..], 10) catch return null;
        if (position != self.hir.spanOf(decl).start or !std.mem.endsWith(u8, origin[0..colon], self.options.source_path)) return null;
        return self.declarationReference(decl);
    }

    /// `Name` from the checker's `Name<…>` display text.
    fn genericNameOf(text: []const u8) ?[]const u8 {
        const open = std.mem.indexOfScalar(u8, text, '<') orelse return null;
        if (open == 0 or !std.mem.endsWith(u8, text, ">")) return null;
        for (text[0..open]) |c| if (!isAsciiIdentByte(c) and c < 0x80) return null;
        return text[0..open];
    }

    fn argumentsFit(self: *const Emitter, decl: NodeId, count: usize) bool {
        const parameters = self.typeDeclarationParameters(decl);
        if (count > parameters.len) return false;
        for (parameters[count..]) |node| {
            if (hir_mod.typeParameterOf(self.hir, node).default == hir_mod.none_node_id) return false;
        }
        return true;
    }

    fn libraryReference(self: *const Emitter, text: []const u8) ?TypeReference {
        if (!library_types.has(text)) return null;
        return .{ .text = text, .is_shadowed = self.file_types.contains(text) };
    }

    /// The local name for a type another file declares as `text`. Two types of
    /// that name reached this file, so the name alone cannot tell them apart.
    fn importedReference(self: *const Emitter, checked: *const ts_checker.CheckedTypes, text: []const u8) ?TypeReference {
        const local = self.imported_types.get(text) orelse return null;
        var first: ?[]const u8 = null;
        var names = checked.program_definition_names.valueIterator();
        while (names.next()) |entry| {
            if (!std.mem.eql(u8, self.interner.get(entry.name), text)) continue;
            const key = self.interner.get(entry.origin);
            // `decl:` or `value:`, then the path and position.
            const origin = key[(std.mem.indexOfScalar(u8, key, ':') orelse return null)..];
            if (first) |known| {
                if (!std.mem.eql(u8, known, origin)) return null;
            } else first = origin;
        }
        return .{ .text = local };
    }

    /// Whether another file's class takes type arguments, going by its
    /// constructor. True when its constructor is not known here.
    fn importedClassIsGeneric(self: *const Emitter, ti: *const ts_checker.Interner, checked: *const ts_checker.CheckedTypes, name: string_interner.StringId) bool {
        var is_known = false;
        var statics = checked.class_name_by_static.iterator();
        while (statics.next()) |entry| {
            if (entry.value_ptr.* != name) continue;
            for (ti.objectMembers(entry.key_ptr.*)) |member| {
                if (!std.mem.eql(u8, self.interner.get(member.name), "__construct")) continue;
                is_known = true;
                if (checked.generic_signature_params.contains(member.type)) return true;
                if (!ti.pool.flagsOf(member.type).is_intersection) continue;
                for (ti.intersectionMembers(member.type)) |signature| {
                    if (checked.generic_signature_params.contains(signature)) return true;
                }
            }
        }
        return !is_known;
    }

    /// How code at the current position names `decl`, or null when it cannot:
    /// inside a function, an ambient module, or unexported from a namespace.
    fn declarationReference(self: *const Emitter, decl: NodeId) ?TypeReference {
        if (decl == hir_mod.none_node_id or decl >= self.hir.nodeCount()) return null;
        const name_node = self.typeDeclarationName(decl) orelse return null;
        const text = self.identifierText(name_node);
        var names: [16][]const u8 = undefined;
        var count: usize = 0;
        var exported = true;
        var child = decl;
        var cur = self.hir.parentOf(decl);
        while (cur != hir_mod.none_node_id) : ({
            child = cur;
            cur = self.hir.parentOf(cur);
        }) switch (self.hir.kindOf(cur)) {
            .export_decl => {},
            .block_stmt => if (self.hir.parentOf(cur) != hir_mod.none_node_id and self.hir.kindOf(self.hir.parentOf(cur)) != .namespace_decl) return null,
            .namespace_decl => {
                const n = hir_mod.namespaceOf(self.hir, cur);
                if (self.isGlobalAugmentation(cur)) break;
                if (n.is_string_named or count == names.len or self.hir.kindOf(n.name) != .identifier) return null;
                if (count == 0) exported = n.is_ambient or self.hir.kindOf(child) == .export_decl;
                names[count] = self.identifierText(n.name);
                count += 1;
            },
            else => return null,
        };
        if (count == 0) return .{ .text = text };
        std.mem.reverse([]const u8, names[0..count]);
        const inside = count <= self.namespace_path.items.len and for (names[0..count], self.namespace_path.items[0..count]) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (inside) return .{ .text = text };
        if (!exported) return null;
        const qualifier = self.qualifiers.get(decl) orelse return null;
        return .{ .qualifier = qualifier, .text = text };
    }

    /// `[A, B?, ...C[]]` for a tuple the checker stores as an object with
    /// positional members.
    fn renderCheckedTupleInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        checked: *const ts_checker.CheckedTypes,
        id: ts_checker.TypeId,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!bool {
        if (!checked.tuple_origin_types.contains(id)) return false;
        if (checked.symbolic_tuple_layouts.get(id)) |segments| {
            try buf.append(self.gpa, '[');
            for (segments, 0..) |segment, i| {
                if (i > 0) try buf.appendSlice(self.gpa, ", ");
                if (segment.is_variadic) try buf.appendSlice(self.gpa, "...");
                try self.renderTypeIdInto(buf, ti, segment.type, rec_depth + 1, indent_depth, stack, false, false, false);
            }
            try buf.append(self.gpa, ']');
            return true;
        }
        const members = ti.objectMembers(id);
        var count: usize = 0;
        var is_readonly = true;
        for (members) |m| {
            const index = std.fmt.parseInt(usize, self.interner.get(m.name), 10) catch continue;
            if (index != count) return false;
            count += 1;
            is_readonly = is_readonly and m.is_readonly;
        }
        if (count == 0) is_readonly = checked.readonly_index_types.contains(id);
        if (is_readonly) try buf.appendSlice(self.gpa, "readonly ");
        try buf.append(self.gpa, '[');
        var index: usize = 0;
        for (members) |m| {
            _ = std.fmt.parseInt(usize, self.interner.get(m.name), 10) catch continue;
            if (index > 0) try buf.appendSlice(self.gpa, ", ");
            index += 1;
            const start = buf.items.len;
            try self.renderTypeIdInto(buf, ti, m.type, rec_depth + 1, indent_depth, stack, false, false, false);
            if (!m.is_optional) continue;
            const flags = ti.pool.flagsOf(m.type);
            if (flags.is_signature or std.mem.indexOf(u8, buf.items[start..], " | ") != null) {
                try buf.insert(self.gpa, start, '(');
                try buf.append(self.gpa, ')');
            }
            try buf.append(self.gpa, '?');
        }
        if (checked.tuple_trailing_rest_types.get(id)) |rest| {
            if (index > 0) try buf.appendSlice(self.gpa, ", ");
            try buf.appendSlice(self.gpa, "...");
            const start = buf.items.len;
            try self.renderTypeIdInto(buf, ti, rest, rec_depth + 1, indent_depth, stack, false, false, false);
            try self.wrapCompound(buf, start);
            try buf.appendSlice(self.gpa, "[]");
        } else if (checked.tuple_trailing_variadic_types.get(id)) |rest| {
            if (index > 0) try buf.appendSlice(self.gpa, ", ");
            try buf.appendSlice(self.gpa, "...");
            try self.renderTypeIdInto(buf, ti, rest, rec_depth + 1, indent_depth, stack, false, false, false);
        }
        try buf.append(self.gpa, ']');
        return true;
    }

    const computed_name_prefix = "[computed:";

    /// The syntax a signature type was declared with. A signature type itself
    /// has no parameter names, type parameters or optional markers.
    const SignatureDecl = struct {
        type_params: []const NodeId,
        params: []const NodeId,
        return_type: NodeId,
        /// The written types are the signature's own and may be printed as is.
        /// Otherwise only the names are used.
        types_apply: bool,
        /// The syntax may name types the declaration file cannot see.
        has_local_types: bool = false,
    };

    const MemberDecl = struct {
        written_name: ?[]const u8 = null,
        signature: ?SignatureDecl = null,
    };

    fn memberDeclOf(self: *const Emitter, m: ts_checker.types.ObjectMember) MemberDecl {
        const node = m.decl_node;
        if (node == hir_mod.none_node_id or node >= self.hir.nodeCount()) return .{};
        switch (self.hir.kindOf(node)) {
            .object_property => {
                const op = hir_mod.objectPropertyOf(self.hir, node);
                return .{
                    .written_name = if (op.is_computed) null else self.writtenKey(op.key, m.name),
                    .signature = if (self.isFunctionNode(op.value) and self.hir.typeOf(op.value) == m.type) self.fnSignatureDecl(op.value) else null,
                };
            },
            .fn_decl => {
                const f = hir_mod.fnDeclOf(self.hir, node);
                return .{
                    .written_name = if (f.flags.is_computed_name) null else self.writtenKey(f.name, m.name),
                    .signature = if (self.hir.typeOf(node) == m.type) self.fnSignatureDecl(node) else null,
                };
            },
            .interface_member => {
                const im = hir_mod.interfaceMemberOf(self.hir, node);
                if (im.name != m.name) return .{};
                var decl: MemberDecl = .{};
                if (hir_mod.interfaceMemberKeyExpr(self.hir, node) == hir_mod.none_node_id) {
                    const accessor = hir_mod.interfaceMemberAccessor(self.hir, node);
                    decl.written_name = self.sourceSlice(if (accessor) |a| a.name_span else self.hir.spanOf(node));
                }
                if (im.type_node != hir_mod.none_node_id and self.hir.kindOf(im.type_node) == .fn_type) {
                    const ft = hir_mod.fnTypeOf(self.hir, im.type_node);
                    decl.signature = .{
                        .type_params = self.hir.childSlice(ft.type_params_start, ft.type_params_len),
                        .params = self.hir.childSlice(ft.params_start, ft.params_len),
                        .return_type = ft.return_type,
                        // The member may come from an instantiated generic type.
                        .types_apply = false,
                    };
                }
                return decl;
            },
            else => return .{},
        }
    }

    /// The source text of `key` when it spells the property `name`.
    fn writtenKey(self: *const Emitter, key: NodeId, name: string_interner.StringId) ?[]const u8 {
        if (key == hir_mod.none_node_id) return null;
        const spelled = switch (self.hir.kindOf(key)) {
            .identifier => hir_mod.identifierOf(self.hir, key).name,
            .literal_string => hir_mod.literalStringOf(self.hir, key).value,
            else => return null,
        };
        return if (spelled == name) self.sourceSlice(self.hir.spanOf(key)) else null;
    }

    /// Whether `node` is a getter in an object literal or class that has no
    /// setter of that name.
    fn isGetterOnly(self: *const Emitter, node: NodeId) bool {
        const getter = self.accessorOf(node) orelse return false;
        if (!getter.flags.is_getter) return false;
        const owner = self.hir.parentOf(node);
        if (owner == hir_mod.none_node_id) return false;
        const siblings = switch (self.hir.kindOf(owner)) {
            .object_literal => hir_mod.objectLiteralProps(self.hir, owner),
            .class_decl, .class_expr => hir_mod.classMembers(self.hir, owner),
            else => return false,
        };
        for (siblings) |sibling| {
            const other = self.accessorOf(sibling) orelse continue;
            if (other.flags.is_setter and other.flags.is_static == getter.flags.is_static and self.sameKey(other.name, getter.name)) return false;
        }
        return true;
    }

    /// The getter or setter function `member` declares.
    fn accessorOf(self: *const Emitter, member: NodeId) ?hir_mod.FnDeclPayload {
        if (member == hir_mod.none_node_id or member >= self.hir.nodeCount()) return null;
        const node = switch (self.hir.kindOf(member)) {
            .fn_decl, .fn_expr, .arrow_fn => member,
            .object_property => hir_mod.objectPropertyOf(self.hir, member).value,
            else => return null,
        };
        if (!self.isFunctionNode(node)) return null;
        const f = hir_mod.fnDeclOf(self.hir, node);
        return if (f.flags.is_getter or f.flags.is_setter) f else null;
    }

    fn fnSignatureDecl(self: *const Emitter, node: NodeId) SignatureDecl {
        const has_local_types = self.isBesideLocalTypes(node);
        return .{
            .type_params = hir_mod.fnTypeParams(self.hir, node),
            .params = hir_mod.fnParams(self.hir, node),
            .return_type = hir_mod.fnDeclOf(self.hir, node).return_type,
            .types_apply = !has_local_types,
            .has_local_types = has_local_types,
        };
    }

    /// Whether `node` is inside a block that declares types. Those names mean
    /// nothing in the declaration file.
    fn isBesideLocalTypes(self: *const Emitter, node: NodeId) bool {
        var cur = self.hir.parentOf(node);
        while (cur != hir_mod.none_node_id) : (cur = self.hir.parentOf(cur)) {
            if (self.hir.kindOf(cur) != .block_stmt or self.hir.parentOf(cur) == hir_mod.none_node_id) continue;
            for (hir_mod.blockStmts(self.hir, cur)) |stmt| switch (self.hir.kindOf(stmt)) {
                .type_alias_decl, .interface_decl, .class_decl, .enum_decl => return true,
                else => {},
            };
        }
        return false;
    }

    /// The function a bare signature type comes from. Signature types are
    /// shared by structure, so only its names are certain to fit.
    fn signatureDeclOf(self: *Emitter, ti: *const ts_checker.Interner, id: ts_checker.TypeId) error{OutOfMemory}!?SignatureDecl {
        if (self.signature_decls == null) {
            self.signature_decls = .empty;
            const decls = &self.signature_decls.?;
            for (0..self.hir.nodeCount()) |index| {
                const node: NodeId = @intCast(index);
                if (node == hir_mod.none_node_id or !self.isFunctionNode(node)) continue;
                const t = self.hir.typeOf(node);
                if (t == 0 or !ti.isSignature(t)) continue;
                const entry = try decls.getOrPut(self.gpa, t);
                if (!entry.found_existing) {
                    entry.value_ptr.* = node;
                } else if (entry.value_ptr.* != hir_mod.none_node_id and !self.sameParameterNames(entry.value_ptr.*, node)) {
                    entry.value_ptr.* = hir_mod.none_node_id;
                }
            }
        }
        const node = self.signature_decls.?.get(id) orelse self.checkedSignatureNode(id);
        if (node == hir_mod.none_node_id) return null;
        var decl = if (self.isFunctionNode(node)) self.fnSignatureDecl(node) else self.fnTypeSignatureDecl(node);
        decl.types_apply = false;
        return decl;
    }

    /// The function or function type the checker built this signature from.
    fn checkedSignatureNode(self: *const Emitter, id: ts_checker.TypeId) NodeId {
        const checked = self.options.checked_types orelse return hir_mod.none_node_id;
        var node = checked.signature_decl_nodes.get(id) orelse hir_mod.none_node_id;
        if (node == hir_mod.none_node_id) if (checked.signature_param_nodes.get(id)) |params| {
            if (params.len > 0 and params[0] < self.hir.nodeCount()) node = self.hir.parentOf(params[0]);
        };
        if (node == hir_mod.none_node_id or node >= self.hir.nodeCount()) return hir_mod.none_node_id;
        return if (self.isFunctionNode(node) or self.isFunctionTypeNode(node)) node else hir_mod.none_node_id;
    }

    fn fnTypeSignatureDecl(self: *const Emitter, node: NodeId) SignatureDecl {
        const ft = hir_mod.fnTypeOf(self.hir, node);
        return .{
            .type_params = self.hir.childSlice(ft.type_params_start, ft.type_params_len),
            .params = self.hir.childSlice(ft.params_start, ft.params_len),
            .return_type = ft.return_type,
            // It may come from an instantiated generic type.
            .types_apply = false,
            .has_local_types = self.isBesideLocalTypes(node),
        };
    }

    /// `x is T` for a type guard, whose checked return type is only `boolean`.
    fn renderPredicateInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        signature: ts_checker.TypeId,
        decl: ?SignatureDecl,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!bool {
        const checked = self.options.checked_types orelse return false;
        const predicate = checked.signature_predicates.get(signature) orelse return false;
        var name: []const u8 = "this";
        if (predicate.param_index != 0xFFFF) {
            name = blk: {
                if (decl) |d| {
                    var index: usize = 0;
                    for (d.params) |node| {
                        const p = hir_mod.parameterOf(self.hir, node);
                        if (self.isThisParameter(p)) continue;
                        if (index == predicate.param_index and p.name != hir_mod.none_node_id and self.hir.kindOf(p.name) == .identifier) break :blk self.identifierText(p.name);
                        index += 1;
                    }
                } else if (checked.signature_param_names.get(signature)) |names| {
                    if (predicate.param_index < names.len) break :blk self.interner.get(names[predicate.param_index]);
                }
                return false;
            };
        }
        const has_target = predicate.target_type != ts_checker.types.Primitive.none;
        if (!has_target and !predicate.is_asserts) return false;
        if (predicate.is_asserts) try buf.appendSlice(self.gpa, "asserts ");
        try buf.appendSlice(self.gpa, name);
        if (has_target) {
            try buf.appendSlice(self.gpa, " is ");
            try self.renderTypeIdInto(buf, ti, predicate.target_type, rec_depth + 1, indent_depth, stack, false, false, false);
        }
        return true;
    }

    fn sameParameterNames(self: *const Emitter, a: NodeId, b: NodeId) bool {
        const a_params = hir_mod.fnParams(self.hir, a);
        const b_params = hir_mod.fnParams(self.hir, b);
        if (a_params.len != b_params.len) return false;
        for (a_params, b_params) |a_node, b_node| {
            const x = hir_mod.parameterOf(self.hir, a_node);
            const y = hir_mod.parameterOf(self.hir, b_node);
            if (self.parameterIsOptional(x) != self.parameterIsOptional(y)) return false;
            if (self.hir.kindOf(x.name) != .identifier or self.hir.kindOf(y.name) != .identifier) return false;
            if (hir_mod.identifierOf(self.hir, x.name).name != hir_mod.identifierOf(self.hir, y.name).name) return false;
        }
        return true;
    }

    fn parameterIsOptional(_: *const Emitter, p: hir_mod.ParameterPayload) bool {
        return (p.flags.is_optional or p.default_value != hir_mod.none_node_id) and !p.flags.is_rest;
    }

    fn isThisParameter(self: *const Emitter, p: hir_mod.ParameterPayload) bool {
        return p.name != hir_mod.none_node_id and self.hir.kindOf(p.name) == .identifier and
            std.mem.eql(u8, self.interner.get(hir_mod.identifierOf(self.hir, p.name).name), "this");
    }

    /// Render `<T>(x: T)`, `separator` and the return type.
    fn renderSignatureInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        signature: ts_checker.TypeId,
        declared: ?SignatureDecl,
        separator: []const u8,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!void {
        const param_types = ti.signatureParams(signature);
        const decl: ?SignatureDecl = if (declared) |d| blk: {
            var count: usize = 0;
            for (d.params) |node| {
                if (!self.isThisParameter(hir_mod.parameterOf(self.hir, node))) count += 1;
            }
            break :blk if (count == param_types.len) d else null;
        } else null;
        const payload = ti.pool.signature_payloads.items[ti.pool.payloadOf(signature)];
        // A construct signature member has already printed its `new`.
        if (std.mem.eql(u8, separator, " => ")) {
            if (payload.is_abstract_construct) try buf.appendSlice(self.gpa, "abstract ");
            if (payload.is_construct) try buf.appendSlice(self.gpa, "new ");
        }
        // An instantiated signature keeps its declaration but not its type parameters.
        const is_generic = if (self.options.checked_types) |checked| checked.generic_signature_params.contains(signature) else true;
        if (decl) |d| if (is_generic) {
            if (d.has_local_types) {
                try self.renderTypeParametersInto(buf, ti, d.type_params, rec_depth, indent_depth, stack);
            } else {
                try self.appendEmitted(buf, indent_depth, emitTypeParameters, d.type_params);
            }
        };
        try buf.append(self.gpa, '(');
        if (decl) |d| {
            var index: usize = 0;
            for (d.params, 0..) |node, i| {
                if (i > 0) try buf.appendSlice(self.gpa, ", ");
                const p = hir_mod.parameterOf(self.hir, node);
                const is_this = self.isThisParameter(p);
                const form = self.parameterForm(d.params[i..]);
                const is_optional = form.is_optional;
                if (p.flags.is_rest) try buf.appendSlice(self.gpa, "...");
                if (p.name != hir_mod.none_node_id) try self.appendEmitted(buf, indent_depth, emitBindingName, p.name);
                try buf.appendSlice(self.gpa, if (is_optional) "?: " else ": ");
                const type_start = buf.items.len;
                if (is_this and !d.types_apply and payload.has_this_type) {
                    try self.renderTypeIdInto(buf, ti, payload.this_type, rec_depth + 1, indent_depth, stack, false, false, false);
                } else if (p.type_annotation != hir_mod.none_node_id and (d.types_apply or is_this)) {
                    try self.appendEmitted(buf, indent_depth, emitTypeNode, p.type_annotation);
                } else if (is_this) {
                    try buf.appendSlice(self.gpa, "any");
                } else {
                    try self.renderTypeIdInto(buf, ti, param_types[index], rec_depth + 1, indent_depth, stack, false, is_optional, false);
                }
                if (form.adds_undefined) try self.appendUndefined(buf, type_start);
                if (!is_this) index += 1;
            }
        } else {
            if (payload.has_this_type) {
                try buf.appendSlice(self.gpa, "this: ");
                try self.renderTypeIdInto(buf, ti, payload.this_type, rec_depth + 1, indent_depth, stack, false, false, false);
            }
            const checked = self.options.checked_types;
            const names: []const string_interner.StringId = if (checked) |c| c.signature_param_names.get(signature) orelse &.{} else &.{};
            const minimum = if (checked) |c| c.signature_min_args.get(signature) orelse param_types.len else param_types.len;
            const has_rest = if (checked) |c| c.rest_signatures.contains(signature) else false;
            for (param_types, 0..) |p, i| {
                if (i > 0 or payload.has_this_type) try buf.appendSlice(self.gpa, ", ");
                const is_rest = has_rest and i + 1 == param_types.len;
                const is_optional = i >= minimum and !is_rest;
                if (is_rest) try buf.appendSlice(self.gpa, "...");
                if (names.len == param_types.len) {
                    try buf.appendSlice(self.gpa, self.interner.get(names[i]));
                } else {
                    try buf.print(self.gpa, "arg{d}", .{i});
                }
                try buf.appendSlice(self.gpa, if (is_optional) "?: " else ": ");
                try self.renderTypeIdInto(buf, ti, p, rec_depth + 1, indent_depth, stack, false, is_optional, false);
            }
        }
        try buf.append(self.gpa, ')');
        try buf.appendSlice(self.gpa, separator);
        if (decl) |d| {
            if (d.types_apply and d.return_type != hir_mod.none_node_id) {
                return self.appendEmitted(buf, indent_depth, emitTypeNode, d.return_type);
            }
        }
        if (try self.renderPredicateInto(buf, ti, signature, decl, rec_depth, indent_depth, stack)) return;
        const ret = ti.signatureReturn(signature) orelse return buf.appendSlice(self.gpa, "void");
        try self.renderTypeIdInto(buf, ti, ret, rec_depth + 1, indent_depth, stack, false, false, false);
    }

    /// Render type parameters from their checked types rather than their syntax.
    fn renderTypeParametersInto(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        ti: *const ts_checker.Interner,
        parameters: []const NodeId,
        rec_depth: u32,
        indent_depth: u32,
        stack: *std.ArrayListUnmanaged(ts_checker.TypeId),
    ) TypeRenderErr!void {
        if (parameters.len == 0) return;
        try buf.append(self.gpa, '<');
        for (parameters, 0..) |node, i| {
            if (i > 0) try buf.appendSlice(self.gpa, ", ");
            const parameter = hir_mod.typeParameterOf(self.hir, node);
            if (parameter.is_const) try buf.appendSlice(self.gpa, "const ");
            try buf.appendSlice(self.gpa, self.interner.get(parameter.name));
            const t = self.hir.typeOf(node);
            if (t == 0 or t >= ti.pool.typeCount() or !ti.pool.flagsOf(t).is_type_parameter) continue;
            const checked = ti.pool.type_parameter_payloads.items[ti.pool.payloadOf(t)];
            if (parameter.constraint != hir_mod.none_node_id) {
                try buf.appendSlice(self.gpa, " extends ");
                try self.renderTypeIdInto(buf, ti, checked.constraint, rec_depth + 1, indent_depth, stack, false, false, false);
            }
            if (parameter.default != hir_mod.none_node_id) {
                try buf.appendSlice(self.gpa, " = ");
                try self.renderTypeIdInto(buf, ti, checked.default, rec_depth + 1, indent_depth, stack, false, false, false);
            }
        }
        try buf.append(self.gpa, '>');
    }

    /// Run one of the syntax emitters with `buf` as its output.
    fn appendEmitted(
        self: *Emitter,
        buf: *std.ArrayListUnmanaged(u8),
        indent_depth: u32,
        comptime emit: anytype,
        arg: anytype,
    ) error{OutOfMemory}!void {
        const out = self.out;
        const depth = self.depth;
        const source_map = self.options.source_map;
        self.out = buf.*;
        self.depth = indent_depth;
        self.options.source_map = null;
        defer {
            buf.* = self.out;
            self.out = out;
            self.depth = depth;
            self.options.source_map = source_map;
        }
        emit(self, arg) catch return error.OutOfMemory;
    }

    fn renderInferredType(
        self: *Emitter,
        node: NodeId,
        name_node: NodeId,
        type_id: ts_checker.TypeId,
        widen_single_literal: bool,
        strip_undefined: bool,
        readonly_tuple: bool,
    ) !?[]u8 {
        const ti = self.type_interner orelse return null;
        if (type_id == 0) return null;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        errdefer buf.deinit(self.gpa);
        var stack: std.ArrayListUnmanaged(ts_checker.TypeId) = .empty;
        defer stack.deinit(self.gpa);
        self.renderTypeIdInto(&buf, ti, type_id, 0, self.depth, &stack, widen_single_literal, strip_undefined, readonly_tuple) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CyclicStructure => {
                buf.deinit(self.gpa);
                try self.reportCyclicStructure(node, name_node);
                return null;
            },
        };
        if (buf.items.len > self.options.max_inferred_type_serialization_len) {
            try self.reportInferredTypeTooLong(node);
            buf.deinit(self.gpa);
            return null;
        }
        return try buf.toOwnedSlice(self.gpa);
    }

    /// Print the type of a function expression. TypeScript rebuilds it from the
    /// signature, so a declaration map records the written types but no names.
    fn emitInferredFunctionExprType(self: *Emitter, fn_node: NodeId) !void {
        const f = hir_mod.fnDeclOf(self.hir, fn_node);
        try self.emitTypeParameters(hir_mod.fnTypeParams(self.hir, fn_node));
        try self.write("(");
        const params = hir_mod.fnParams(self.hir, fn_node);
        for (params, 0..) |p_node, i| {
            if (i > 0) try self.write(", ");
            const p = hir_mod.parameterOf(self.hir, p_node);
            if (p.flags.is_computed_binding_key) continue;
            if (p.flags.is_rest) try self.write("...");
            if (p.name != hir_mod.none_node_id) {
                const source_map = self.options.source_map;
                defer self.options.source_map = source_map;
                self.options.source_map = null;
                try self.emitBindingName(p.name);
            }
            const form = self.parameterForm(params[i..]);
            if (form.is_optional) try self.write("?");
            var type_start = self.out.items.len;
            if (p.type_annotation != hir_mod.none_node_id) {
                try self.write(": ");
                type_start = self.out.items.len;
                try self.emitTypeNode(p.type_annotation);
            } else if (p.default_value != hir_mod.none_node_id and self.type_interner != null) {
                const param_t = self.inferredParameterTypeId(p_node, p);
                if (try self.renderInferredType(p_node, p.name, param_t, true, true, false)) |rendered| {
                    defer self.gpa.free(rendered);
                    try self.write(": ");
                    type_start = self.out.items.len;
                    try self.write(rendered);
                }
            } else if (self.type_interner != null and !self.options.is_js_source) {
                try self.write(if (p.flags.is_rest) ": any[]" else ": any");
            }
            if (form.adds_undefined and self.out.items.len > type_start + 2) try self.appendUndefined(&self.out, type_start);
        }
        try self.write(") => ");
        if (f.return_type != hir_mod.none_node_id) {
            try self.emitTypeNode(f.return_type);
        } else if (try self.renderInferredReturn(fn_node, f.name)) |rendered| {
            defer self.gpa.free(rendered);
            try self.write(rendered);
        } else {
            try self.write("any");
        }
    }

    /// If a type interner is available and the function's HIR node
    /// has a checker-assigned signature TypeId, render its return
    /// type. Returns null when the type interner is absent or the
    /// node lacks a usable signature.
    fn renderInferredReturn(self: *Emitter, node: NodeId, name_node: NodeId) !?[]u8 {
        const ti = self.type_interner orelse return null;
        const t = self.hir.typeOf(node);
        if (t == 0) return null;
        if (!ti.pool.flagsOf(t).is_signature) return null;
        const ret = ti.signatureReturn(t) orelse return null;
        return self.renderInferredType(node, name_node, ret, true, false, false);
    }

    fn reportCyclicStructure(self: *Emitter, node: NodeId, name_node: NodeId) !void {
        const name = if (name_node != hir_mod.none_node_id and self.hir.kindOf(name_node) == .identifier)
            self.interner.get(hir_mod.identifierOf(self.hir, name_node).name)
        else
            "(Missing)";
        const message = try std.fmt.allocPrint(
            self.gpa,
            "The inferred type of '{s}' references a type with a cyclic structure which cannot be trivially serialized. A type annotation is necessary.",
            .{name},
        );
        errdefer self.gpa.free(message);
        try self.diagnostics.append(self.gpa, .{
            .node = node,
            .code = 5088,
            .message = message,
        });
    }

    fn reportInferredTypeTooLong(self: *Emitter, node: NodeId) !void {
        const message = try self.gpa.dupe(u8, "The inferred type of this node exceeds the maximum length the compiler will serialize. An explicit type annotation is needed.");
        errdefer self.gpa.free(message);
        try self.diagnostics.append(self.gpa, .{
            .node = node,
            .code = 7056,
            .message = message,
        });
    }

    fn inferredParameterTypeId(self: *const Emitter, node: NodeId, p: hir_mod.ParameterPayload) ts_checker.TypeId {
        const default_t = if (p.default_value != hir_mod.none_node_id) self.hir.typeOf(p.default_value) else 0;
        const node_t = self.hir.typeOf(node);
        if (node_t != 0 and !ts_checker.types.Primitive.isAnyLike(node_t) and node_t != ts_checker.types.Primitive.unknown) return node_t;
        const name_t = if (p.name != hir_mod.none_node_id) self.hir.typeOf(p.name) else 0;
        if (name_t != 0 and !ts_checker.types.Primitive.isAnyLike(name_t) and name_t != ts_checker.types.Primitive.unknown) return name_t;
        if (default_t != 0) return default_t;
        return if (node_t != 0) node_t else name_t;
    }

    const ParameterForm = struct {
        is_optional: bool,
        /// The caller may pass `undefined`, but not leave the argument out.
        adds_undefined: bool,
    };

    /// How the first of `params` is declared, given the ones after it. A
    /// default value makes a parameter optional only when no required
    /// parameter follows.
    fn parameterForm(self: *const Emitter, params: []const NodeId) ParameterForm {
        const p = hir_mod.parameterOf(self.hir, params[0]);
        if (p.flags.is_rest) return .{ .is_optional = false, .adds_undefined = false };
        const strict = self.options.strict_null_checks;
        if (p.default_value == hir_mod.none_node_id) return .{
            .is_optional = p.flags.is_optional,
            // `constructor(private y?: T)` also assigns `undefined` to `y`.
            .adds_undefined = strict and p.flags.is_optional and p.flags.is_parameter_property and p.type_annotation != hir_mod.none_node_id,
        };
        for (params[1..]) |node| {
            const next = hir_mod.parameterOf(self.hir, node);
            if (next.flags.is_computed_binding_key or next.flags.is_rest) continue;
            if (!next.flags.is_optional and next.default_value == hir_mod.none_node_id) {
                return .{ .is_optional = false, .adds_undefined = strict };
            }
        }
        return .{ .is_optional = true, .adds_undefined = false };
    }

    /// Add `| undefined` to the type printed since `start`, unless it has it.
    fn appendUndefined(self: *Emitter, buf: *std.ArrayListUnmanaged(u8), start: usize) error{OutOfMemory}!void {
        var depth: usize = 0;
        var word = start;
        var quote: ?u8 = null;
        var is_function = false;
        var i = start;
        while (i <= buf.items.len) : (i += 1) {
            const c = if (i < buf.items.len) buf.items[i] else '|';
            if (quote) |q| {
                if (c == '\\') i += 1 else if (c == q) quote = null;
                continue;
            }
            switch (c) {
                '"', '\'', '`' => quote = c,
                '(', '[', '{', '<' => depth += 1,
                ')', ']', '}' => depth -|= 1,
                '>' => if (i > start and buf.items[i - 1] == '=') {
                    if (depth == 0) is_function = true;
                } else {
                    depth -|= 1;
                },
                '|' => if (depth == 0) {
                    const part = std.mem.trim(u8, buf.items[word..i], " ");
                    for ([_][]const u8{ "undefined", "any", "unknown" }) |covered| {
                        if (!is_function and std.mem.eql(u8, part, covered)) return;
                    }
                    word = i + 1;
                },
                else => {},
            }
        }
        if (is_function) {
            try buf.insert(self.gpa, start, '(');
            try buf.append(self.gpa, ')');
        }
        try buf.appendSlice(self.gpa, " | undefined");
    }

    fn emitParameter(self: *Emitter, node: NodeId, form: ParameterForm) !void {
        const p = hir_mod.parameterOf(self.hir, node);
        if (p.flags.is_computed_binding_key) return;
        const span = self.hir.spanOf(node);
        if (!p.flags.is_parameter_property) try self.mapAt(span.start);
        if (p.flags.is_rest) try self.write("...");
        if (p.name != hir_mod.none_node_id) try self.emitBindingName(p.name);
        const jsdoc_param = if (self.options.is_js_source and p.type_annotation == hir_mod.none_node_id and self.current_fn_jsdoc != null and p.name != hir_mod.none_node_id and self.hir.kindOf(p.name) == .identifier)
            extractJsDocParam(self.current_fn_jsdoc.?, self.interner.get(hir_mod.identifierOf(self.hir, p.name).name))
        else
            null;
        const jsdoc_optional = if (jsdoc_param) |jp| jp.optional else false;
        if (form.is_optional or (jsdoc_optional and !p.flags.is_rest)) try self.write("?");
        var type_start = self.out.items.len;
        if (p.type_annotation != hir_mod.none_node_id) {
            try self.write(": ");
            type_start = self.out.items.len;
            try self.emitTypeNode(p.type_annotation);
        } else if (jsdoc_param != null and jsdoc_param.?.type_text.len > 0) {
            try self.write(": ");
            try self.write(jsdoc_param.?.type_text);
        } else if (p.default_value != hir_mod.none_node_id and self.type_interner != null) {
            const param_t = self.inferredParameterTypeId(node, p);
            if (try self.renderInferredType(node, p.name, param_t, true, true, false)) |rendered| {
                defer self.gpa.free(rendered);
                try self.write(": ");
                type_start = self.out.items.len;
                try self.write(rendered);
            }
        } else if (p.default_value == hir_mod.none_node_id and !self.options.is_js_source) {
            try self.write(if (p.flags.is_rest) ": any[]" else ": any");
        }
        if (form.adds_undefined and self.out.items.len > type_start + 2) try self.appendUndefined(&self.out, type_start);
        try self.mapAt(span.end);
    }

    /// Emit a parameter's name: an identifier, or a destructuring pattern
    /// without its default values.
    fn emitBindingName(self: *Emitter, node: NodeId) anyerror!void {
        const span = self.hir.spanOf(node);
        switch (self.hir.kindOf(node)) {
            .identifier => {
                try self.mapAt(span.start);
                try self.write(self.interner.get(hir_mod.identifierOf(self.hir, node).name));
                try self.mapAt(span.end);
            },
            .object_pattern => {
                const elements = hir_mod.patternElements(self.hir, node);
                try self.write(if (elements.len == 0) "{" else "{ ");
                var after_key = true;
                for (elements) |element| {
                    const p = hir_mod.parameterOf(self.hir, element);
                    if (!after_key) try self.write(", ");
                    after_key = p.flags.is_computed_binding_key or p.flags.is_rename_binding_key;
                    if (after_key) {
                        // The key of `key: target`; the target is the next element.
                        try self.emitPropertyKey(p.default_value, p.flags.is_computed_binding_key);
                        try self.write(": ");
                        continue;
                    }
                    if (p.flags.is_rest) try self.write("...");
                    if (p.name != hir_mod.none_node_id) try self.emitBindingName(p.name);
                }
                try self.write(if (elements.len == 0) "}" else " }");
            },
            .array_pattern => {
                try self.write("[");
                const elements = hir_mod.patternElements(self.hir, node);
                for (elements, 0..) |element, i| {
                    if (i > 0) try self.write(", ");
                    const p = hir_mod.parameterOf(self.hir, element);
                    if (p.flags.is_rest) try self.write("...");
                    if (p.name != hir_mod.none_node_id) {
                        try self.emitBindingName(p.name);
                    } else if (i + 1 == elements.len) {
                        // A trailing hole needs its own comma: `[a, ,]`.
                        try self.write(",");
                    }
                }
                try self.write("]");
            },
            else => {},
        }
    }

    /// Emit a member's key the way the source spells it: `a`, `"a-b"`, `[a.b]`.
    fn emitPropertyKey(self: *Emitter, key: NodeId, is_computed: bool) anyerror!void {
        if (key == hir_mod.none_node_id) return;
        const span = self.hir.spanOf(key);
        if (is_computed) {
            try self.write("[");
            switch (self.hir.kindOf(key)) {
                .identifier, .member_access => try self.emitExpressionAsRef(key),
                else => try self.write(self.sourceSlice(span) orelse "unknown"),
            }
            try self.write("]");
            return;
        }
        if (self.hir.kindOf(key) != .identifier) return;
        try self.mapAt(span.start);
        try self.appendPropertyName(&self.out, self.interner.get(hir_mod.identifierOf(self.hir, key).name), self.sourceSlice(span));
        try self.mapAt(span.end);
    }

    /// Whether a computed key can name a declared member: `[a.b]` or a literal.
    fn isDeclarableKey(self: *const Emitter, key: NodeId) bool {
        return switch (self.hir.kindOf(key)) {
            .identifier, .literal_string, .literal_number => true,
            .member_access => self.isDeclarableKey(hir_mod.memberOf(self.hir, key).object),
            .unary_op => self.hir.kindOf(hir_mod.unaryOf(self.hir, key).operand) == .literal_number,
            else => false,
        };
    }

    /// Append a non-computed property name. `written` is its source text, kept
    /// for quoted and numeric names; a name without one is quoted when needed.
    fn appendPropertyName(self: *Emitter, buf: *std.ArrayListUnmanaged(u8), name: []const u8, written: ?[]const u8) !void {
        if (written) |text| {
            const literal = text[0] == '"' or text[0] == '\'' or text[0] == '.' or std.ascii.isDigit(text[0]);
            return buf.appendSlice(self.gpa, if (literal) text else name);
        }
        const numeric = name.len > 0 and for (name) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        if (numeric or isSimpleJsIdentifier(name) or std.mem.startsWith(u8, name, "#")) return buf.appendSlice(self.gpa, name);
        try appendEscapedRawHirString(buf, self.gpa, name);
    }

    fn findModifierBefore(self: *const Emitter, before_pos: u32, keyword: []const u8) ?u32 {
        const src = self.source orelse return null;
        const limit = @min(@as(usize, before_pos), src.len);
        const start = if (limit > 96) limit - 96 else 0;
        var cur = limit;
        while (cur >= start + keyword.len) {
            const idx = std.mem.lastIndexOf(u8, src[start..cur], keyword) orelse return null;
            const pos = start + idx;
            const before_ok = pos == 0 or !(std.ascii.isAlphanumeric(src[pos - 1]) or src[pos - 1] == '_' or src[pos - 1] == '$');
            const after_ok = pos + keyword.len >= src.len or !(std.ascii.isAlphanumeric(src[pos + keyword.len]) or src[pos + keyword.len] == '_' or src[pos + keyword.len] == '$');
            if (before_ok and after_ok) {
                // Ensure only modifier tokens / whitespace sit between keyword and before_pos.
                const between = src[pos + keyword.len .. limit];
                if (std.mem.indexOfAny(u8, between, ";{}\n") == null) return @intCast(pos);
                return null;
            }
            if (idx == 0) return null;
            cur = pos;
        }
        return null;
    }

    fn emitMappedModifierBefore(self: *Emitter, node: NodeId, keyword: []const u8) !void {
        const span = self.hir.spanOf(node);
        const pos = self.findModifierBefore(span.start, keyword) orelse
            self.findKeywordInSource(span.start, span.end, keyword);
        if (pos) |p| {
            try self.mapAt(p);
            try self.write(keyword);
            try self.mapAt(p + @as(u32, @intCast(keyword.len)));
            try self.write(" ");
        } else {
            try self.write(keyword);
            try self.write(" ");
        }
    }

    /// Whether TypeScript leaves this class member out of the declaration.
    fn omitsClassMember(self: *const Emitter, node: NodeId) bool {
        const kind = self.hir.kindOf(node);
        if (kind == .decorator) return true;
        if (self.options.strip_internal and self.isInternalDecl(node)) return true;
        if (self.isPrivateName(node)) return true;
        if (self.isFunctionNode(node)) return self.isCoveredByOverload(node);
        if (kind != .object_property) return false;
        const op = hir_mod.objectPropertyOf(self.hir, node);
        return op.is_computed and !self.isDeclarableKey(op.key);
    }

    /// Whether this class member is written `#name`.
    fn isPrivateName(self: *const Emitter, member: NodeId) bool {
        const key = switch (self.hir.kindOf(member)) {
            .fn_decl, .fn_expr, .arrow_fn => blk: {
                const f = hir_mod.fnDeclOf(self.hir, member);
                break :blk if (f.flags.is_computed_name) return false else f.name;
            },
            .object_property => blk: {
                const op = hir_mod.objectPropertyOf(self.hir, member);
                break :blk if (op.is_computed) return false else op.key;
            },
            else => return false,
        };
        // A quoted "#name" is an ordinary property.
        const written = if (key == hir_mod.none_node_id) return false else self.sourceSlice(self.hir.spanOf(key)) orelse return false;
        return written.len > 0 and written[0] == '#';
    }

    /// Whether another member already stands for this method or constructor:
    /// an implementation is hidden by its overloads, and a private one prints
    /// without a signature, so only its first declaration counts.
    fn isCoveredByOverload(self: *const Emitter, node: NodeId) bool {
        const f = hir_mod.fnDeclOf(self.hir, node);
        if (f.flags.is_getter or f.flags.is_setter or f.flags.is_computed_name) return false;
        const class = self.hir.parentOf(node);
        if (class == hir_mod.none_node_id) return false;
        const kind = self.hir.kindOf(class);
        if (kind != .class_decl and kind != .class_expr) return false;
        if (f.body == hir_mod.none_node_id and !f.flags.is_private) return false;
        for (hir_mod.classMembers(self.hir, class)) |member| {
            if (member == node) return false;
            if (!self.isFunctionNode(member)) continue;
            const other = hir_mod.fnDeclOf(self.hir, member);
            if (other.flags.is_getter or other.flags.is_setter or other.flags.is_computed_name) continue;
            if (other.flags.is_static != f.flags.is_static or other.flags.is_constructor != f.flags.is_constructor) continue;
            if (f.flags.is_constructor or self.sameKey(other.name, f.name)) return true;
        }
        return false;
    }

    fn sameKey(self: *const Emitter, a: NodeId, b: NodeId) bool {
        if (a == hir_mod.none_node_id or b == hir_mod.none_node_id) return false;
        if (self.hir.kindOf(a) != .identifier or self.hir.kindOf(b) != .identifier) return false;
        return hir_mod.identifierOf(self.hir, a).name == hir_mod.identifierOf(self.hir, b).name;
    }

    fn emitClass(self: *Emitter, node: NodeId) !void {
        const c = hir_mod.classOf(self.hir, node);
        const class_span = self.hir.spanOf(node);
        const members = hir_mod.classMembers(self.hir, node);
        const class_instance_t = self.hir.typeOf(node);
        if (self.collect_import_uses and self.type_interner == null) {
            for (members) |m| {
                switch (self.hir.kindOf(m)) {
                    .fn_decl, .fn_expr, .arrow_fn => {
                        const fd = hir_mod.fnDeclOf(self.hir, m);
                        if (!fd.flags.is_constructor and fd.return_type == hir_mod.none_node_id) {
                            self.preserve_imports = true;
                            break;
                        }
                    },
                    .object_property => {
                        if (hir_mod.objectPropertyOf(self.hir, m).type_annotation == hir_mod.none_node_id) {
                            self.preserve_imports = true;
                            break;
                        }
                    },
                    else => {},
                }
            }
        }
        if (self.namespace_depth == 0 and !self.in_export_default) try self.write("declare ");
        if (c.is_abstract) try self.write("abstract ");
        try self.write("class ");
        if (c.name != hir_mod.none_node_id) try self.emitIdentifier(c.name);
        const tparams = self.hir.childSlice(c.type_params_start, c.type_params_len);
        try self.emitTypeParameters(tparams);
        var after_header: u32 = if (tparams.len > 0)
            self.hir.spanOf(tparams[tparams.len - 1]).end
        else if (c.name != hir_mod.none_node_id)
            self.hir.spanOf(c.name).end
        else
            class_span.start + 5;
        if (c.extends != hir_mod.none_node_id) {
            if (self.findKeywordInSource(after_header, self.hir.spanOf(c.extends).start, "extends")) |ext_pos| {
                try self.mapAt(ext_pos);
            }
            try self.write(" extends ");
            try self.emitExpressionAsRef(c.extends);
            after_header = self.hir.spanOf(c.extends).end;
        }
        const implements_list = self.hir.childSlice(c.implements_start, c.implements_len);
        if (implements_list.len > 0) {
            if (self.findKeywordInSource(after_header, self.hir.spanOf(implements_list[0]).start, "implements")) |imp_pos| {
                try self.mapAt(imp_pos);
            }
            try self.write(" implements ");
            for (implements_list, 0..) |imp_type, idx| {
                if (idx > 0) try self.write(", ");
                try self.emitTypeNode(imp_type);
            }
        }
        try self.write(" {");
        var has_any_member = false;
        for (members) |m| {
            if (self.omitsClassMember(m)) continue;
            has_any_member = true;
            break;
        }
        const has_private_names = for (members) |m| {
            if (self.isPrivateName(m)) break true;
        } else false;
        if (!has_any_member and !has_private_names) {
            try self.write("}");
            try self.mapAt(class_span.end);
            return;
        }
        self.depth += 1;
        if (has_private_names) {
            // One marker keeps the class nominal, whatever its `#names` are.
            try self.write(self.options.newline);
            try self.indent();
            try self.write("#private;");
        }
        // Emit constructor parameter properties first, matching tsc declaration order.
        for (members) |m| {
            if (self.options.strip_internal and self.isInternalDecl(m)) continue;
            switch (self.hir.kindOf(m)) {
                .fn_decl, .fn_expr, .arrow_fn => {
                    const fd = hir_mod.fnDeclOf(self.hir, m);
                    if (!fd.flags.is_constructor) continue;
                    for (hir_mod.fnParams(self.hir, m)) |param_node| {
                        const p = hir_mod.parameterOf(self.hir, param_node);
                        if (!p.flags.is_parameter_property) continue;
                        if (p.name == hir_mod.none_node_id or self.hir.kindOf(p.name) != .identifier) continue;
                        if (self.options.strip_internal and self.hasLeadingInternalCommentAt(self.hir.spanOf(param_node).start)) continue;
                        try self.write(self.options.newline);
                        try self.indent();
                        if (p.flags.is_private) {
                            try self.write("private ");
                        } else if (p.flags.is_protected) {
                            try self.write("protected ");
                        }
                        if (p.flags.is_readonly) try self.write("readonly ");
                        if (p.name != hir_mod.none_node_id) try self.emitIdentifier(p.name);
                        if (p.flags.is_optional) try self.write("?");
                        if (!p.flags.is_private) {
                            if (p.type_annotation != hir_mod.none_node_id) {
                                try self.write(": ");
                                try self.emitTypeNode(p.type_annotation);
                            } else if (p.default_value != hir_mod.none_node_id and self.type_interner != null) {
                                const pt = self.inferredParameterTypeId(param_node, p);
                                if (try self.renderInferredType(param_node, p.name, pt, true, true, false)) |rendered| {
                                    defer self.gpa.free(rendered);
                                    try self.write(": ");
                                    try self.write(rendered);
                                }
                            }
                        }
                        try self.write(";");
                    }
                },
                else => {},
            }
        }
        for (members) |m| {
            if (self.omitsClassMember(m)) continue;
            try self.write(self.options.newline);
            try self.indent();
            switch (self.hir.kindOf(m)) {
                .fn_decl, .fn_expr, .arrow_fn => {
                    const fd_m = hir_mod.fnDeclOf(self.hir, m);
                    if (!fd_m.flags.is_private and !fd_m.flags.is_protected and !fd_m.flags.is_static and !fd_m.flags.is_abstract) {
                        try self.mapAt(self.hir.spanOf(m).start);
                    }
                    try self.emitFn(m, false);
                },
                .object_property => {
                    const op = hir_mod.objectPropertyOf(self.hir, m);
                    const has_mod = op.visibility != .public or op.is_static or op.is_abstract or op.is_readonly;
                    if (!has_mod) try self.mapAt(self.hir.spanOf(m).start);
                    switch (op.visibility) {
                        .private => try self.emitMappedModifierBefore(m, "private"),
                        .protected => try self.emitMappedModifierBefore(m, "protected"),
                        .public => {},
                    }
                    if (op.is_abstract) try self.emitMappedModifierBefore(m, "abstract");
                    if (op.is_static) try self.emitMappedModifierBefore(m, "static");
                    if (op.is_readonly) try self.emitMappedModifierBefore(m, "readonly");
                    if (op.is_accessor) try self.write("accessor ");
                    try self.emitPropertyKey(op.key, op.is_computed);
                    if (op.is_optional) try self.write("?");
                    if (op.visibility == .private) {
                        // TypeScript omits types and initializers for private fields in .d.ts.
                    } else if (op.is_method and self.isFunctionNode(op.value)) {
                        // HIR stores `[key]() {}` as a property holding the function.
                        try self.emitFnSignature(op.value);
                    } else if (op.type_annotation != hir_mod.none_node_id) {
                        try self.write(": ");
                        try self.emitTypeNode(op.type_annotation);
                    } else if (op.is_readonly and try self.emitSimpleLiteralInitializer(op.value)) {
                        // Readonly literal property emitted as `readonly tag = "counter";`.
                    } else if (self.type_interner != null and !self.options.is_js_source and self.isFunctionExpr(op.value)) {
                        // Print the written signature: a type guard's checked type is only `boolean`.
                        try self.write(": ");
                        try self.emitInferredFunctionExprType(op.value);
                    } else if (self.type_interner) |ti| {
                        var prop_t: ts_checker.TypeId = self.hir.typeOf(m);
                        if (prop_t == 0 and !op.is_computed and op.key != hir_mod.none_node_id) prop_t = self.hir.typeOf(op.key);
                        if (prop_t == 0 and !op.is_static and class_instance_t != 0 and op.key != hir_mod.none_node_id and self.hir.kindOf(op.key) == .identifier) {
                            const key_id = hir_mod.identifierOf(self.hir, op.key).name;
                            if (ti.objectMember(class_instance_t, key_id)) |mt| prop_t = mt;
                        }
                        if (prop_t == 0 and op.value != hir_mod.none_node_id) prop_t = self.hir.typeOf(op.value);
                        if (prop_t != 0) {
                            if (try self.renderInferredType(m, op.key, prop_t, !op.is_readonly, false, self.isAsConstExpr(op.value))) |rendered| {
                                defer self.gpa.free(rendered);
                                try self.write(": ");
                                try self.write(rendered);
                            }
                        }
                    }
                    try self.write(";");
                    try self.mapAt(self.hir.spanOf(m).end);
                },
                .index_signature => try self.emitIndexSignature(m),
                else => {},
            }
        }
        self.depth -= 1;
        try self.write(self.options.newline);
        try self.indent();
        try self.write("}");
        try self.mapAt(class_span.end);
    }

    fn emitInterface(self: *Emitter, node: NodeId) !void {
        const i = hir_mod.interfaceOf(self.hir, node);
        const iface_span = self.hir.spanOf(node);
        try self.write("interface ");
        try self.emitIdentifier(i.name);
        const tparams = self.hir.childSlice(i.type_params_start, i.type_params_len);
        try self.emitTypeParameters(tparams);
        const bases = hir_mod.interfaceExtends(self.hir, node);
        if (bases.len != 0) {
            const after_name = if (tparams.len > 0) self.hir.spanOf(tparams[tparams.len - 1]).end else self.hir.spanOf(i.name).end;
            if (self.findKeywordInSource(after_name, self.hir.spanOf(bases[0]).start, "extends")) |ext_pos| {
                try self.mapAt(ext_pos);
            }
            try self.write(" extends ");
            for (bases, 0..) |base, index| {
                if (index != 0) try self.write(", ");
                try self.emitTypeNode(base);
            }
        }
        try self.write(" {");
        const members = hir_mod.interfaceMembers(self.hir, node);
        var has_iface_member = false;
        for (members) |m| {
            if (self.options.strip_internal and self.isInternalDecl(m)) continue;
            has_iface_member = true;
            break;
        }
        if (!has_iface_member) {
            try self.write("}");
            try self.mapAt(iface_span.end);
            return;
        }
        self.depth += 1;
        for (members) |m| {
            if (self.options.strip_internal and self.isInternalDecl(m)) continue;
            try self.write(self.options.newline);
            try self.indent();
            try self.emitInterfaceMember(m);
        }
        self.depth -= 1;
        try self.write(self.options.newline);
        try self.indent();
        try self.write("}");
        try self.mapAt(iface_span.end);
    }

    fn emitIndexSignature(self: *Emitter, node: NodeId) !void {
        const idx = hir_mod.indexSignatureOf(self.hir, node);
        const span = self.hir.spanOf(node);
        if (idx.is_static) try self.write("static ");
        if (idx.is_readonly) try self.write("readonly ");
        try self.mapAt(span.start);
        try self.write("[");
        const key_name = if (idx.key_name != 0) self.interner.get(idx.key_name) else "x";
        try self.write(key_name);
        try self.write(": ");
        if (idx.key_type != hir_mod.none_node_id) {
            try self.emitTypeNode(idx.key_type);
        } else {
            try self.write("string");
        }
        try self.write("]: ");
        if (idx.value_type != hir_mod.none_node_id) {
            try self.emitTypeNode(idx.value_type);
        } else {
            try self.write("any");
        }
        try self.write(";");
        try self.mapAt(span.end);
    }

    fn emitInterfaceMember(self: *Emitter, node: NodeId) !void {
        if (self.hir.kindOf(node) == .index_signature) {
            try self.emitIndexSignature(node);
            return;
        }
        if (self.hir.kindOf(node) != .interface_member) return;
        const m = hir_mod.interfaceMemberOf(self.hir, node);
        const name_span = self.hir.spanOf(node);
        if (hir_mod.interfaceMemberAccessor(self.hir, node)) |accessor| {
            try self.mapAt(name_span.start);
            try self.write(if (accessor.is_getter) "get " else "set ");
            try self.mapAt(accessor.name_span.start);
            try self.emitInterfaceMemberName(node, accessor.name_span);
            try self.mapAt(accessor.name_span.end);
            try self.write("(");
            if (accessor.param != hir_mod.none_node_id) try self.emitParameter(accessor.param, self.parameterForm(&.{accessor.param}));
            try self.write(")");
            if (accessor.is_getter) {
                try self.write(": ");
                if (m.type_node != hir_mod.none_node_id) try self.emitTypeNode(m.type_node) else try self.write("any");
            }
            try self.write(";");
            try self.mapAt(name_span.end);
            return;
        }
        if (m.is_method and self.hir.spanOf(m.type_node).end == name_span.end) {
            // A call or construct signature: the member has no name of its own.
            try self.mapAt(name_span.start);
            if (hir_mod.fnTypeOf(self.hir, m.type_node).is_constructor) try self.write("new ");
            try self.emitMemberSignature(m.type_node);
            try self.write(";");
            try self.mapAt(self.interfaceMemberEnd(name_span.end));
            return;
        }
        if (m.is_readonly) {
            if (self.source) |src| {
                var pos = @min(@as(usize, name_span.start), src.len);
                while (pos > 0 and (src[pos - 1] == ' ' or src[pos - 1] == '\t' or src[pos - 1] == '\r' or src[pos - 1] == '\n')) : (pos -= 1) {}
                if (pos >= 8 and std.mem.eql(u8, src[pos - 8 .. pos], "readonly")) {
                    try self.mapAt(@intCast(pos - 8));
                    try self.write("readonly");
                    try self.mapAt(@intCast(pos));
                    try self.write(" ");
                } else {
                    try self.write("readonly ");
                }
            } else {
                try self.write("readonly ");
            }
        }
        try self.mapAt(name_span.start);
        try self.emitInterfaceMemberName(node, name_span);
        try self.mapAt(name_span.end);
        if (m.is_optional) {
            try self.write("?");
            try self.mapAt(name_span.end + 1);
        }
        var after_type = name_span.end + @as(u32, if (m.is_optional) 1 else 0);
        if (m.type_node == hir_mod.none_node_id) {
            try self.write(": any");
        } else {
            if (m.is_method) {
                try self.emitMemberSignature(m.type_node);
            } else {
                try self.write(": ");
                try self.emitTypeNode(m.type_node);
            }
            after_type = self.hir.spanOf(m.type_node).end;
        }
        try self.write(";");
        try self.mapAt(self.interfaceMemberEnd(after_type));
    }

    fn emitInterfaceMemberName(self: *Emitter, node: NodeId, name_span: hir_mod.Span) !void {
        const key = hir_mod.interfaceMemberKeyExpr(self.hir, node);
        if (key != hir_mod.none_node_id) return self.emitPropertyKey(key, true);
        const name = self.interner.get(hir_mod.interfaceMemberOf(self.hir, node).name);
        try self.appendPropertyName(&self.out, name, self.sourceSlice(name_span));
    }

    /// Emit a method, call or construct signature: `<T>(x: T): T`.
    fn emitMemberSignature(self: *Emitter, node: NodeId) !void {
        const ft = hir_mod.fnTypeOf(self.hir, node);
        try self.emitTypeParameters(self.hir.childSlice(ft.type_params_start, ft.type_params_len));
        try self.write("(");
        const params = self.hir.childSlice(ft.params_start, ft.params_len);
        for (params, 0..) |p, i| {
            if (i > 0) try self.write(", ");
            try self.emitParameter(p, self.parameterForm(params[i..]));
        }
        try self.write("): ");
        if (ft.return_type != hir_mod.none_node_id) try self.emitTypeNode(ft.return_type) else try self.write("any");
    }

    fn emitTypeAlias(self: *Emitter, node: NodeId) !void {
        const t = hir_mod.typeAliasOf(self.hir, node);
        try self.write("type ");
        try self.emitIdentifier(t.name);
        try self.emitTypeParameters(self.hir.childSlice(t.type_params_start, t.type_params_len));
        try self.write(" = ");
        if (t.aliased != hir_mod.none_node_id) {
            try self.emitTypeNode(t.aliased);
        } else {
            try self.write("unknown");
        }
        try self.write(";");
        try self.mapAt(self.hir.spanOf(node).end);
    }

    fn emitEnum(self: *Emitter, node: NodeId) !void {
        const e = hir_mod.enumOf(self.hir, node);
        const enum_span = self.hir.spanOf(node);
        if (self.namespace_depth == 0) try self.write("declare ");
        if (e.is_const) try self.write("const ");
        try self.write("enum ");
        try self.emitIdentifier(e.name);
        try self.write(" {");
        const members = hir_mod.enumMembers(self.hir, node);
        if (members.len == 0) {
            try self.write("}");
            try self.mapAt(enum_span.end);
            return;
        }
        // The shared table holds the module's own `const enum`s only.
        var own_table: js_emit.ConstEnumTable = .{};
        defer own_table.deinit(self.gpa);
        const shared_table = if (e.is_const and self.namespace_depth == 0 and self.hir.kindOf(e.name) == .identifier)
            self.local_const_enums.getPtr(self.interner.get(hir_mod.identifierOf(self.hir, e.name).name))
        else
            null;
        if (shared_table == null) {
            try js_emit.populateEnumTable(self.gpa, self.hir, self.interner, node, &own_table, &self.local_const_enums, self.options.external_const_enums);
        }
        const values: *const js_emit.ConstEnumTable = shared_table orelse &own_table;
        // A member of an ambient enum has no known value unless it is written.
        const has_auto_values = e.is_const or !(self.in_ambient_namespace or self.isDeclaredAmbient(node));
        self.depth += 1;
        for (members, 0..) |m, idx| {
            try self.write(self.options.newline);
            try self.indent();
            if (self.hir.kindOf(m) == .object_property) {
                const op = hir_mod.objectPropertyOf(self.hir, m);
                const key_span = self.hir.spanOf(op.key);
                try self.mapAt(key_span.start);
                const key_kind = self.hir.kindOf(op.key);
                if (key_kind == .literal_string) {
                    var qbuf: std.ArrayListUnmanaged(u8) = .empty;
                    defer qbuf.deinit(self.gpa);
                    try appendEscapedRawHirString(&qbuf, self.gpa, self.interner.get(hir_mod.literalStringOf(self.hir, op.key).value));
                    try self.write(qbuf.items);
                    try self.mapAt(key_span.end);
                } else if (key_kind == .identifier and !isSimpleJsIdentifier(self.interner.get(hir_mod.identifierOf(self.hir, op.key).name))) {
                    var qbuf: std.ArrayListUnmanaged(u8) = .empty;
                    defer qbuf.deinit(self.gpa);
                    try appendEscapedRawHirString(&qbuf, self.gpa, self.interner.get(hir_mod.identifierOf(self.hir, op.key).name));
                    try self.write(qbuf.items);
                    try self.mapAt(key_span.end);
                } else {
                    try self.emitIdentifier(op.key);
                }
                const key_name: ?[]const u8 = switch (self.hir.kindOf(op.key)) {
                    .identifier => self.interner.get(hir_mod.identifierOf(self.hir, op.key).name),
                    .literal_string => self.interner.get(hir_mod.literalStringOf(self.hir, op.key).value),
                    else => null,
                };
                const value = if (op.value != hir_mod.none_node_id or has_auto_values) values.get(key_name orelse "") else null;
                if (value) |val| {
                    try self.write(" = ");
                    switch (val) {
                        .number => |n| {
                            var nbuf: [64]u8 = undefined;
                            try self.write(js_emit.formatConstEnumNumber(&nbuf, n));
                        },
                        .string => |s| {
                            var sbuf: std.ArrayListUnmanaged(u8) = .empty;
                            defer sbuf.deinit(self.gpa);
                            try appendEscapedRawHirString(&sbuf, self.gpa, s);
                            try self.write(sbuf.items);
                        },
                    }
                    try self.mapAt(if (op.value != hir_mod.none_node_id) self.hir.spanOf(op.value).end else key_span.end);
                } else if (op.value != hir_mod.none_node_id) {
                    _ = try self.emitSimpleLiteralInitializer(op.value);
                    try self.mapAt(self.hir.spanOf(op.value).end);
                }
                if (idx + 1 < members.len) try self.write(",");
            }
        }
        self.depth -= 1;
        try self.write(self.options.newline);
        try self.indent();
        try self.write("}");
        try self.mapAt(enum_span.end);
    }

    /// Whether `declare` is among the modifiers written before `node`.
    fn isDeclaredAmbient(self: *const Emitter, node: NodeId) bool {
        const src = self.source orelse return false;
        const end = @min(@as(usize, self.hir.spanOf(node).start), src.len);
        var words = std.mem.tokenizeAny(u8, src[walkBackModifiers(src, end)..end], " \t\r\n");
        while (words.next()) |word| if (std.mem.eql(u8, word, "declare")) return true;
        return false;
    }

    fn emitNamespace(self: *Emitter, node: NodeId) anyerror!void {
        const n = hir_mod.namespaceOf(self.hir, node);
        const ns_span = self.hir.spanOf(node);
        const is_global = self.isGlobalAugmentation(node);
        if (self.namespace_depth == 0) try self.write("declare ");
        if (n.is_string_named) {
            try self.write("module ");
            try self.emitAmbientModuleName(n);
        } else {
            if (!is_global) try self.write("namespace ");
            try self.emitIdentifier(n.name);
        }
        if (n.is_bodyless) {
            try self.write(";");
            try self.mapAt(ns_span.end);
            return;
        }
        try self.write(" {");
        const body = hir_mod.namespaceBody(self.hir, node);
        const outer_path = self.namespace_path.items.len;
        defer self.namespace_path.shrinkRetainingCapacity(outer_path);
        if (!n.is_string_named and !is_global and self.hir.kindOf(n.name) == .identifier) {
            try self.namespace_path.append(self.gpa, self.identifierText(n.name));
        }
        const is_ambient = n.is_ambient or is_global;
        const saved_ambient = self.in_ambient_namespace;
        defer self.in_ambient_namespace = saved_ambient;
        self.in_ambient_namespace = is_ambient;
        self.depth += 1;
        self.namespace_depth += 1;
        defer self.namespace_depth -= 1;
        const saved_strip = self.strip_namespace_exports;
        defer self.strip_namespace_exports = saved_strip;
        self.strip_namespace_exports = false;
        if (self.collect_import_uses) {
            try self.collectNamespaceMembers(body, is_ambient);
            self.depth -= 1;
            return;
        }
        // The collector chose this body's members, imports included.
        const saved_filter = self.filter_imports;
        defer self.filter_imports = saved_filter;
        self.filter_imports = false;

        // In an ambient body everything is exported unless it has a scope
        // marker (`export {}`), so `export` is printed only when a member that
        // is not exported needs telling apart, and then a marker is added.
        var has_marker = false;
        var needs_marker = false;
        for (body, 0..) |s, i| {
            if (!self.kept_namespace_members.contains(s)) continue;
            if (self.hir.kindOf(s) == .export_decl) {
                const ex = hir_mod.exportOf(self.hir, s);
                if (ex.is_export_equals or ex.decl == hir_mod.none_node_id or
                    (ex.is_default and self.declaredNameOf(ex.decl) == null)) has_marker = true;
            } else if (!is_ambient and self.hir.kindOf(s) != .import_decl and !self.isExportedDeclaratorTail(body, i)) {
                needs_marker = true;
            }
        }
        self.strip_namespace_exports = !is_global and !has_marker and !needs_marker;

        var emitted = false;
        for (body, 0..) |s, i| {
            if (!self.kept_namespace_members.contains(s)) continue;
            emitted = true;
            try self.write(self.options.newline);
            if (!self.strip_namespace_exports and self.isExportedDeclaratorTail(body, i)) {
                try self.indent();
                try self.write("export ");
                try self.emitDeclarationInline(s);
            } else try self.emitDeclaration(s);
        }
        if (needs_marker and !has_marker) {
            try self.write(self.options.newline);
            try self.indent();
            try self.write("export {};");
        }
        self.depth -= 1;
        if (emitted) {
            try self.write(self.options.newline);
            try self.indent();
        } else try self.write(" ");
        try self.write("}");
        try self.mapAt(ns_span.end);
    }

    /// The name of `declare module "m"`, in the quotes it was written with.
    fn emitAmbientModuleName(self: *Emitter, n: hir_mod.NamespacePayload) !void {
        const span = self.hir.spanOf(n.name);
        const written = if (self.source) |src| scanStringAt(src, span.start, src.len) else null;
        const quote: u8 = if (written) |w| w.quote else '"';
        try self.mapAt(span.start);
        try self.write(&.{quote});
        try self.write(self.interner.get(n.raw_name orelse hir_mod.identifierOf(self.hir, n.name).name));
        try self.write(&.{quote});
        try self.mapAt(span.end);
    }

    /// Record which members of a namespace body belong in the output: the
    /// exported ones, and those an exported one reaches. In an ambient body
    /// every declaration is exported. Names the body does not declare are
    /// passed on to the enclosing scope.
    fn collectNamespaceMembers(self: *Emitter, body: []const NodeId, is_ambient: bool) anyerror!void {
        var enclosing_uses = self.import_uses;
        self.import_uses = .empty;
        defer {
            self.import_uses.deinit(self.gpa);
            self.import_uses = enclosing_uses;
        }
        for (body, 0..) |s, i| {
            const exported = switch (self.hir.kindOf(s)) {
                .export_decl => true,
                // Only an alias (`import X = Y`) is dropped when unused.
                .import_decl => self.isExport(s) or !self.isImportAlias(s),
                else => is_ambient or self.isExportedDeclaratorTail(body, i),
            };
            if (exported) try self.collectNamespaceMember(s);
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (body) |s| {
                if (self.kept_namespace_members.contains(s)) continue;
                const name = self.memberNameOf(s) orelse continue;
                if (!self.import_uses.contains(name)) continue;
                try self.collectNamespaceMember(s);
                changed = changed or self.kept_namespace_members.contains(s);
            }
        }
        for (body) |s| {
            if (self.memberNameOf(s)) |name| _ = self.import_uses.remove(name);
        }
        var names = self.import_uses.keyIterator();
        while (names.next()) |name| try enclosing_uses.put(self.gpa, name.*, {});
    }

    fn collectNamespaceMember(self: *Emitter, node: NodeId) !void {
        switch (self.hir.kindOf(node)) {
            .import_decl => {},
            else => if (!self.shouldEmit(node)) return,
        }
        try self.kept_namespace_members.put(self.gpa, node, {});
        try self.emitDeclaration(node);
    }

    /// The name a namespace member declares, seen through `export`.
    fn memberNameOf(self: *const Emitter, node: NodeId) ?[]const u8 {
        switch (self.hir.kindOf(node)) {
            .export_decl => {
                const decl = hir_mod.exportOf(self.hir, node).decl;
                return if (decl == hir_mod.none_node_id) null else self.declaredNameOf(decl);
            },
            .import_decl => {
                const binding = hir_mod.importOf(self.hir, node).default_binding;
                if (binding == hir_mod.none_node_id or self.hir.kindOf(binding) != .identifier) return null;
                return self.interner.get(hir_mod.identifierOf(self.hir, binding).name);
            },
            else => return self.declaredNameOf(node),
        }
    }

    /// The parser lists `b` of `export const a = 1, b = 2` as a separate
    /// statement after the export. It has no keyword before its name.
    fn isExportedDeclaratorTail(self: *const Emitter, body: []const NodeId, index: usize) bool {
        var i = index;
        while (i > 0) : (i -= 1) {
            switch (self.hir.kindOf(body[i])) {
                .var_decl, .let_decl, .const_decl => {},
                else => return false,
            }
            const name = hir_mod.varDeclOf(self.hir, body[i]).name;
            if (name == hir_mod.none_node_id or self.hir.spanOf(name).start != self.hir.spanOf(body[i]).start) return false;
            if (self.hir.kindOf(body[i - 1]) != .export_decl) continue;
            const decl = hir_mod.exportOf(self.hir, body[i - 1]).decl;
            if (decl == hir_mod.none_node_id) return false;
            return switch (self.hir.kindOf(decl)) {
                .var_decl, .let_decl, .const_decl => true,
                else => false,
            };
        }
        return false;
    }

    fn emitVarDecl(self: *Emitter, node: NodeId) !void {
        const v = hir_mod.varDeclOf(self.hir, node);
        const kind = self.hir.kindOf(node);
        if (self.collect_import_uses and self.type_interner == null and v.type_annotation == hir_mod.none_node_id) {
            self.preserve_imports = true;
        }
        const kw: []const u8 = switch (kind) {
            .var_decl => "var ",
            .let_decl => "let ",
            .const_decl => "const ",
            else => unreachable,
        };
        // Destructured variable declarations (`export const { a, b } = ...` or
        // `export const [x, y] = ...`) must emit one declaration per bound
        // identifier rather than an empty name (`export declare const : ...`).
        if (v.name != hir_mod.none_node_id and
            (self.hir.kindOf(v.name) == .object_pattern or self.hir.kindOf(v.name) == .array_pattern))
        {
            var bound_names: std.ArrayListUnmanaged(NodeId) = .empty;
            defer bound_names.deinit(self.gpa);
            try self.collectPatternIdentifiers(v.name, &bound_names);
            for (bound_names.items, 0..) |ident, bi| {
                if (bi > 0) {
                    try self.write(self.options.newline);
                    try self.indent();
                    if (self.namespace_depth == 0) try self.write("export ");
                }
                if (self.namespace_depth == 0) try self.write("declare ");
                try self.write(kw);
                try self.emitIdentifier(ident);
                if (self.type_interner != null) {
                    const bind_t = self.hir.typeOf(ident);
                    if (bind_t != 0) {
                        const widen = self.options.is_js_source or kind != .const_decl;
                        if (try self.renderInferredType(node, ident, bind_t, widen, false, self.isAsConstExpr(v.init))) |rendered| {
                            defer self.gpa.free(rendered);
                            try self.write(": ");
                            try self.write(rendered);
                        }
                    } else {
                        try self.write(": any");
                    }
                } else {
                    try self.write(": any");
                }
                try self.write(";");
            }
            return;
        }
        if (self.namespace_depth == 0) try self.write("declare ");
        try self.mapAt(self.hir.spanOf(node).start);
        try self.write(kw);
        if (v.name != hir_mod.none_node_id) {
            try self.mapAt(self.hir.spanOf(v.name).start);
            try self.emitIdentifier(v.name);
            try self.mapAt(self.hir.spanOf(v.name).end);
        }
        if (v.type_annotation != hir_mod.none_node_id) {
            try self.write(": ");
            try self.mapAt(self.hir.spanOf(v.type_annotation).start);
            try self.emitTypeNode(v.type_annotation);
        } else if (self.options.is_js_source and self.jsDocVarTypeText(node) != null) {
            try self.write(": ");
            try self.write(self.jsDocVarTypeText(node).?);
        } else if (!self.options.is_js_source and kind == .const_decl and try self.emitSimpleLiteralInitializer(v.init)) {
            // Simple const literal initializer emitted directly (`const x = 42;`).
        } else if (!self.options.is_js_source and kind == .const_decl and try self.emitConstEnumInitializer(v.init)) {
            // Const enum member initializer emitted directly (`const x = Dir.Up;`).
        } else if (self.type_interner != null) {
            const init_kind = if (v.init != hir_mod.none_node_id) self.hir.kindOf(v.init) else null;
            if (init_kind != null and (init_kind.? == .arrow_fn or init_kind.? == .fn_expr)) {
                try self.write(": ");
                try self.emitInferredFunctionExprType(v.init);
            } else {
                var var_t: ts_checker.TypeId = if (v.name != hir_mod.none_node_id) self.hir.typeOf(v.name) else 0;
                if (var_t == 0) var_t = self.hir.typeOf(node);
                if (var_t == 0 and v.init != hir_mod.none_node_id) var_t = self.hir.typeOf(v.init);
                if (var_t != 0) {
                    const widen = self.options.is_js_source or kind != .const_decl;
                    const is_const_ident_literal = !self.options.is_js_source and kind == .const_decl and
                        !self.isAsConstExpr(v.init) and
                        init_kind == .identifier and blk: {
                        const ti = self.type_interner.?;
                        const fl = ti.pool.flagsOf(var_t);
                        if (!fl.is_literal or fl.is_enum_literal or fl.is_union or fl.is_intersection) break :blk false;
                        break :blk ti.literalOf(var_t) != .symbol_lit;
                    };
                    if (try self.renderInferredType(node, v.name, var_t, widen, false, self.isAsConstExpr(v.init))) |rendered| {
                        defer self.gpa.free(rendered);
                        try self.write(if (is_const_ident_literal) " = " else ": ");
                        try self.write(rendered);
                    }
                }
            }
        }
        const end = self.hir.spanOf(node).end;
        const semicolon = if (self.source) |source| if (end > 0 and end <= source.len and source[end - 1] == ';') end - 1 else end else end;
        try self.mapAt(semicolon);
        try self.write(";");
        try self.mapAt(end);
    }

    fn jsDocVarTypeText(self: *const Emitter, node: NodeId) ?[]const u8 {
        const src = self.source orelse return null;
        const body = leadingJsDocBlockBody(src, self.hir.spanOf(node).start) orelse return null;
        return extractJsDocTypeTag(body);
    }

    fn emitLeadingJsDocComments(self: *Emitter, node: NodeId) !void {
        const src = self.source orelse return;
        const start_u32 = self.hir.spanOf(node).start;
        var pos = walkBackModifiers(src, @as(usize, start_u32));
        var blocks: std.ArrayListUnmanaged([]const u8) = .empty;
        defer blocks.deinit(self.gpa);
        while (pos > 0) {
            while (pos > 0 and (src[pos - 1] == ' ' or src[pos - 1] == '\t' or src[pos - 1] == '\r' or src[pos - 1] == '\n')) : (pos -= 1) {}
            if (pos < 5 or src[pos - 1] != '/' or src[pos - 2] != '*') break;
            var open = pos - 2;
            var found = false;
            while (open >= 2) : (open -= 1) {
                if (src[open - 2] == '/' and src[open - 1] == '*') {
                    open -= 2;
                    found = true;
                    break;
                }
            }
            if (!found) break;
            if (open + 3 <= pos - 2 and src[open + 2] == '*') {
                try blocks.append(self.gpa, src[open..pos]);
                pos = open;
                continue;
            }
            break;
        }
        var idx = blocks.items.len;
        while (idx > 0) {
            idx -= 1;
            const blk_text = blocks.items[idx];
            var line_it = std.mem.splitScalar(u8, blk_text, '\n');
            var first_line = true;
            while (line_it.next()) |raw_line| {
                const line = std.mem.trimEnd(u8, raw_line, "\r");
                if (!first_line) try self.write(self.options.newline);
                first_line = false;
                try self.write(line);
            }
            try self.write(self.options.newline);
        }
    }

    fn emitJsTopLevelTypedefs(self: *Emitter, is_module: bool) !bool {
        const src = self.source orelse return false;
        if (std.mem.indexOf(u8, src, "@typedef") == null) return false;
        var emitted_any = false;
        var i: usize = 0;
        var brace_depth: usize = 0;
        var quote: u8 = 0;
        var escaped = false;
        while (i < src.len) {
            const ch = src[i];
            if (quote != 0) {
                if (escaped) {
                    escaped = false;
                } else if (ch == '\\') {
                    escaped = true;
                } else if (ch == quote) {
                    quote = 0;
                }
                i += 1;
                continue;
            }
            if (ch == '/' and i + 1 < src.len and src[i + 1] == '/') {
                i += 2;
                while (i < src.len and src[i] != '\n') : (i += 1) {}
                continue;
            }
            if (ch == '/' and i + 1 < src.len and src[i + 1] == '*') {
                const start = i;
                const is_jsdoc = i + 2 < src.len and src[i + 2] == '*' and (i + 3 >= src.len or src[i + 3] != '/');
                i += 2;
                while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
                if (i + 1 >= src.len) break;
                const end = i;
                i += 2;
                if (is_jsdoc and brace_depth == 0) {
                    const body = src[start + 3 .. end];
                    if (try self.emitJsTypedefFromBlock(body, is_module, emitted_any)) {
                        emitted_any = true;
                    }
                }
                continue;
            }
            if (ch == '\'' or ch == '"' or ch == '`') {
                quote = ch;
                i += 1;
                continue;
            }
            if (ch == '{') {
                brace_depth += 1;
            } else if (ch == '}' and brace_depth > 0) {
                brace_depth -= 1;
            }
            i += 1;
        }
        return emitted_any;
    }

    fn emitJsTypedefFromBlock(self: *Emitter, body: []const u8, is_module: bool, need_leading_newline: bool) !bool {
        if (std.mem.indexOf(u8, body, "@typedef") == null) return false;
        var td_name: []const u8 = "";
        var td_type: []const u8 = "";
        const PropItem = struct { name: []const u8, type_text: []const u8, optional: bool };
        var props: std.ArrayListUnmanaged(PropItem) = .empty;
        defer props.deinit(self.gpa);

        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            const s = stripJsDocLineStar(raw_line);
            if (s.len == 0 or s[0] != '@') continue;
            if (std.mem.startsWith(u8, s, "@typedef") and (s.len == 8 or std.ascii.isWhitespace(s[8]) or s[8] == '{')) {
                var rest = std.mem.trimStart(u8, s[8..], " \t");
                if (rest.len > 0 and rest[0] == '{') {
                    const brace = parseBalancedBraces(rest) orelse continue;
                    td_type = std.mem.trim(u8, brace.inner, " \t");
                    rest = std.mem.trimStart(u8, rest[brace.end..], " \t");
                }
                td_name = leadingIdent(rest);
            } else if ((std.mem.startsWith(u8, s, "@property") and (s.len == 9 or std.ascii.isWhitespace(s[9]) or s[9] == '{')) or
                (std.mem.startsWith(u8, s, "@prop") and (s.len == 5 or std.ascii.isWhitespace(s[5]) or s[5] == '{')))
            {
                const skip: usize = if (std.mem.startsWith(u8, s, "@property")) 9 else 5;
                var rest = std.mem.trimStart(u8, s[skip..], " \t");
                var pt: []const u8 = "any";
                var opt = false;
                if (rest.len > 0 and rest[0] == '{') {
                    const brace = parseBalancedBraces(rest) orelse continue;
                    pt = std.mem.trim(u8, brace.inner, " \t");
                    if (pt.len > 0 and pt[pt.len - 1] == '=') {
                        opt = true;
                        pt = std.mem.trimEnd(u8, pt[0 .. pt.len - 1], " \t");
                    }
                    rest = std.mem.trimStart(u8, rest[brace.end..], " \t");
                }
                var pname: []const u8 = "";
                if (rest.len > 0 and rest[0] == '[') {
                    opt = true;
                    const close_b = std.mem.indexOfScalar(u8, rest[1..], ']') orelse continue;
                    const inner = std.mem.trim(u8, rest[1 .. 1 + close_b], " \t");
                    const eq = std.mem.indexOfScalar(u8, inner, '=');
                    pname = std.mem.trim(u8, if (eq) |e| inner[0..e] else inner, " \t");
                } else {
                    pname = leadingIdent(rest);
                }
                if (pname.len > 0) {
                    try props.append(self.gpa, .{ .name = pname, .type_text = pt, .optional = opt });
                }
            }
        }
        if (td_name.len == 0) return false;
        if (need_leading_newline) try self.write(self.options.newline);
        if (is_module) try self.write("export ");
        try self.write("type ");
        try self.write(td_name);
        try self.write(" = ");
        if (props.items.len > 0) {
            try self.write("{");
            try self.write(self.options.newline);
            for (props.items) |prop| {
                try self.write(self.options.indent);
                try self.write(prop.name);
                if (prop.optional) try self.write("?");
                try self.write(": ");
                try self.write(prop.type_text);
                try self.write(";");
                try self.write(self.options.newline);
            }
            try self.write("};");
            return true;
        }
        if (td_type.len >= 2 and td_type[0] == '{' and td_type[td_type.len - 1] == '}') {
            const inner = std.mem.trim(u8, td_type[1 .. td_type.len - 1], " \t\r\n");
            if (inner.len > 0) {
                try self.write("{");
                try self.write(self.options.newline);
                var field_start: usize = 0;
                var nested: usize = 0;
                var idx: usize = 0;
                while (idx <= inner.len) : (idx += 1) {
                    const at_end = idx == inner.len;
                    const ch: u8 = if (at_end) 0 else inner[idx];
                    if (!at_end and (ch == '{' or ch == '(' or ch == '[' or ch == '<')) {
                        nested += 1;
                        continue;
                    }
                    if (!at_end and (ch == '}' or ch == ')' or ch == ']' or ch == '>') and nested > 0) {
                        nested -= 1;
                        continue;
                    }
                    if (at_end or (nested == 0 and (ch == ',' or ch == ';'))) {
                        const field = std.mem.trim(u8, inner[field_start..idx], " \t\r\n");
                        if (field.len > 0) {
                            try self.write(self.options.indent);
                            try self.write(field);
                            try self.write(";");
                            try self.write(self.options.newline);
                        }
                        field_start = idx + 1;
                    }
                }
                try self.write("};");
                return true;
            }
        }
        if (td_type.len == 0) {
            try self.write("any;");
        } else {
            try self.write(td_type);
            try self.write(";");
        }
        return true;
    }

    fn stripJsDocLineStar(line: []const u8) []const u8 {
        var s = std.mem.trimStart(u8, line, " \t");
        if (s.len > 0 and s[0] == '*') {
            s = std.mem.trimStart(u8, s[1..], " \t");
        }
        return std.mem.trimEnd(u8, s, " \t\r");
    }

    fn parseBalancedBraces(rest: []const u8) ?struct { inner: []const u8, end: usize } {
        if (rest.len == 0 or rest[0] != '{') return null;
        var depth: usize = 0;
        for (rest, 0..) |ch, idx| {
            if (ch == '{') {
                depth += 1;
            } else if (ch == '}') {
                depth -= 1;
                if (depth == 0) {
                    return .{ .inner = rest[1..idx], .end = idx + 1 };
                }
            }
        }
        return null;
    }

    fn leadingIdent(rest: []const u8) []const u8 {
        var end: usize = 0;
        while (end < rest.len and isAsciiIdentByte(rest[end])) : (end += 1) {}
        return rest[0..end];
    }

    fn leadingJsDocBlockBody(src: []const u8, start_u32: u32) ?[]const u8 {
        var pos = walkBackModifiers(src, @as(usize, start_u32));
        while (pos > 0 and (src[pos - 1] == ' ' or src[pos - 1] == '\t' or src[pos - 1] == '\r' or src[pos - 1] == '\n')) : (pos -= 1) {}
        if (pos < 5 or src[pos - 1] != '/' or src[pos - 2] != '*') return null;
        var open = pos - 2;
        while (open >= 2) : (open -= 1) {
            if (src[open - 2] == '/' and src[open - 1] == '*') {
                open -= 2;
                if (open + 3 <= pos - 2 and src[open + 2] == '*') {
                    return src[open + 3 .. pos - 2];
                }
                return null;
            }
        }
        return null;
    }

    fn extractJsDocTypeTag(body: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            const s = stripJsDocLineStar(raw_line);
            if (!std.mem.startsWith(u8, s, "@type") or (s.len > 5 and !std.ascii.isWhitespace(s[5]) and s[5] != '{')) continue;
            const rest = std.mem.trimStart(u8, s[5..], " \t");
            if (rest.len > 0 and rest[0] == '{') {
                const brace = parseBalancedBraces(rest) orelse continue;
                const inner = std.mem.trim(u8, brace.inner, " \t");
                if (inner.len > 0) return inner;
            }
        }
        return null;
    }

    fn extractJsDocReturnsType(body: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            const s = stripJsDocLineStar(raw_line);
            var skip: usize = 0;
            if (std.mem.startsWith(u8, s, "@returns") and (s.len == 8 or std.ascii.isWhitespace(s[8]) or s[8] == '{')) {
                skip = 8;
            } else if (std.mem.startsWith(u8, s, "@return") and (s.len == 7 or std.ascii.isWhitespace(s[7]) or s[7] == '{')) {
                skip = 7;
            } else continue;
            const rest = std.mem.trimStart(u8, s[skip..], " \t");
            if (rest.len > 0 and rest[0] == '{') {
                const brace = parseBalancedBraces(rest) orelse continue;
                const inner = std.mem.trim(u8, brace.inner, " \t");
                if (inner.len > 0) return inner;
            }
        }
        return null;
    }

    fn extractJsDocParam(body: []const u8, param_name: []const u8) ?struct { type_text: []const u8, optional: bool } {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw_line| {
            const s = stripJsDocLineStar(raw_line);
            if (!std.mem.startsWith(u8, s, "@param") or (s.len > 6 and !std.ascii.isWhitespace(s[6]) and s[6] != '{')) continue;
            var rest = std.mem.trimStart(u8, s[6..], " \t");
            var type_text: []const u8 = "";
            var opt = false;
            if (rest.len > 0 and rest[0] == '{') {
                const brace = parseBalancedBraces(rest) orelse continue;
                type_text = std.mem.trim(u8, brace.inner, " \t");
                if (type_text.len > 0 and type_text[type_text.len - 1] == '=') {
                    opt = true;
                    type_text = std.mem.trimEnd(u8, type_text[0 .. type_text.len - 1], " \t");
                }
                rest = std.mem.trimStart(u8, rest[brace.end..], " \t");
            }
            if (rest.len == 0) continue;
            var name_text: []const u8 = "";
            if (rest[0] == '[') {
                opt = true;
                const close_b = std.mem.indexOfScalar(u8, rest[1..], ']') orelse continue;
                const inner = std.mem.trim(u8, rest[1 .. 1 + close_b], " \t");
                const eq = std.mem.indexOfScalar(u8, inner, '=');
                name_text = std.mem.trim(u8, if (eq) |e| inner[0..e] else inner, " \t");
            } else {
                name_text = leadingIdent(rest);
            }
            if (std.mem.eql(u8, name_text, param_name)) {
                return .{ .type_text = type_text, .optional = opt };
            }
        }
        return null;
    }

    fn emitImport(self: *Emitter, node: NodeId) !void {
        const imp = hir_mod.importOf(self.hir, node);
        const node_span = self.hir.spanOf(node);
        if (imp.import_equals != hir_mod.none_node_id or imp.is_require_equals) {
            if (imp.is_export) try self.write("export ");
            try self.write("import ");
            if (imp.is_type_only) try self.write("type ");
            try self.emitIdentifier(imp.default_binding);
            try self.write(" = ");
            if (imp.is_require_equals) {
                const name_end = self.hir.spanOf(imp.default_binding).end;
                if (self.findKeywordInSource(name_end, node_span.end, "require")) |pos| try self.mapAt(pos);
                try self.write("require(");
                const after_module = try self.emitModuleSpecifier(imp, name_end, node_span.end);
                try self.write(")");
                if (self.findCharInSource(after_module, node_span.end, ')')) |pos| try self.mapAt(pos + 1);
            } else try self.emitTypeNode(imp.import_equals);
            try self.write(";");
            try self.mapAt(node_span.end);
            return;
        }
        try self.write("import ");
        var after_clause: u32 = node_span.start + 6;
        if (imp.is_type_only) {
            if (self.findKeywordInSource(after_clause, node_span.end, "type")) |tp| {
                try self.mapAt(tp);
                after_clause = tp + 4;
            }
            try self.write("type ");
        }
        var any = false;
        if (self.importBindingUsed(imp.default_binding)) {
            try self.emitIdentifier(imp.default_binding);
            after_clause = self.hir.spanOf(imp.default_binding).end;
            any = true;
        } else if (imp.default_binding != hir_mod.none_node_id) {
            after_clause = self.hir.spanOf(imp.default_binding).end;
        }
        if (self.importBindingUsed(imp.namespace_binding)) {
            if (any) try self.write(", ");
            if (self.findCharInSource(after_clause, node_span.end, '*')) |star_pos| {
                try self.mapAt(star_pos);
            }
            try self.write("* as ");
            try self.emitIdentifier(imp.namespace_binding);
            after_clause = self.hir.spanOf(imp.namespace_binding).end;
            any = true;
        } else if (imp.namespace_binding != hir_mod.none_node_id) {
            after_clause = self.hir.spanOf(imp.namespace_binding).end;
        }
        const named = hir_mod.importNamed(self.hir, node);
        var used_named: usize = 0;
        for (named) |specifier| {
            if (self.hir.kindOf(specifier) == .import_specifier and self.importNameUsed(self.interner.get(hir_mod.importSpecifierOf(self.hir, specifier).local))) used_named += 1;
        }
        if (used_named > 0) {
            if (any) try self.write(", ");
            if (self.findCharInSource(after_clause, node_span.end, '{')) |ob| {
                try self.mapAt(ob);
            }
            try self.write("{ ");
            var emitted: usize = 0;
            for (named) |spec| {
                if (self.hir.kindOf(spec) != .import_specifier) continue;
                const sp = hir_mod.importSpecifierOf(self.hir, spec);
                if (!self.importNameUsed(self.interner.get(sp.local))) continue;
                if (emitted > 0) try self.write(", ");
                emitted += 1;
                const spec_span = self.hir.spanOf(spec);
                if (sp.is_type_only and !imp.is_type_only) {
                    try self.mapAt(spec_span.start);
                    try self.write("type ");
                }
                try self.mapAt(sp.imported_pos);
                try self.write(self.interner.get(sp.imported));
                try self.mapAt(self.specifierImportedEnd(sp, spec_span.end));
                if (sp.imported != sp.local) {
                    try self.write(" as ");
                    try self.mapAt(sp.local_pos);
                    try self.write(self.interner.get(sp.local));
                    try self.mapAt(spec_span.end);
                }
            }
            try self.write(" }");
            const last_named_end = self.hir.spanOf(named[named.len - 1]).end;
            if (self.findCharInSource(last_named_end, node_span.end, '}')) |cb| {
                try self.mapAt(cb + 1);
                after_clause = cb + 1;
            } else {
                after_clause = last_named_end;
            }
            any = true;
        } else if (named.len > 0) {
            const last_named_end = self.hir.spanOf(named[named.len - 1]).end;
            if (self.findCharInSource(last_named_end, node_span.end, '}')) |cb| {
                after_clause = cb + 1;
            } else {
                after_clause = last_named_end;
            }
        }
        if (any) try self.write(" from ");
        _ = try self.emitModuleSpecifier(imp, after_clause, node_span.end);
        try self.write(";");
        try self.mapAt(node_span.end);
    }

    /// Write the quoted module name of an import, found between `search_from`
    /// and `limit`, and return the source position after it.
    fn emitModuleSpecifier(self: *Emitter, imp: hir_mod.ImportPayload, search_from: u32, limit: u32) !u32 {
        const mod_span = self.moduleStringSpan(imp.module_specifier_pos, search_from, limit);
        if (mod_span) |ms| try self.mapAt(ms.start);
        const quote: u8 = if (mod_span) |ms| ms.quote else '"';
        try self.write(&.{quote});
        try self.write(self.interner.get(imp.raw_module orelse imp.module));
        try self.write(&.{quote});
        if (mod_span) |ms| try self.mapAt(ms.end);
        return if (mod_span) |ms| ms.end else search_from;
    }

    fn emitExport(self: *Emitter, node: NodeId) !void {
        const ex = hir_mod.exportOf(self.hir, node);
        const node_span = self.hir.spanOf(node);
        if (ex.is_export_equals) {
            try self.write("export = ");
            if (ex.decl != hir_mod.none_node_id and self.hir.kindOf(ex.decl) == .identifier) {
                const id = hir_mod.identifierOf(self.hir, ex.decl);
                const nm = self.interner.get(id.name);
                try self.noteImportUse(nm);
                try self.write(nm);
            }
            try self.write(";");
            return;
        }
        if (ex.is_default and ex.decl != hir_mod.none_node_id) {
            const dk = self.hir.kindOf(ex.decl);
            const is_decl_or_ident = switch (dk) {
                .fn_decl, .class_decl, .interface_decl, .type_alias_decl, .enum_decl, .namespace_decl, .var_decl, .let_decl, .const_decl, .identifier => true,
                else => false,
            };
            if (!is_decl_or_ident) {
                try self.write("declare const _default");
                if (try self.emitSimpleLiteralInitializer(ex.decl)) {
                    // Simple default literal (`declare const _default = 42;`).
                } else if (self.type_interner != null) {
                    if (dk == .arrow_fn or dk == .fn_expr) {
                        try self.write(": ");
                        try self.emitInferredFunctionExprType(ex.decl);
                    } else {
                        const dt = self.hir.typeOf(ex.decl);
                        if (dt != 0) {
                            if (try self.renderInferredType(ex.decl, hir_mod.none_node_id, dt, false, false, self.isAsConstExpr(ex.decl))) |rendered| {
                                defer self.gpa.free(rendered);
                                try self.write(": ");
                                try self.write(rendered);
                            }
                        }
                    }
                }
                try self.write(";");
                try self.write(self.options.newline);
                try self.indent();
                try self.write("export default _default;");
                return;
            }
        }
        if (self.strip_namespace_exports and ex.decl != hir_mod.none_node_id and !ex.is_default) {
            return self.emitDeclarationInline(ex.decl);
        }
        try self.write("export");
        if (ex.decl != hir_mod.none_node_id and !ex.is_default) {
            const dk = self.hir.kindOf(ex.decl);
            if (dk == .interface_decl or dk == .type_alias_decl) {
                try self.mapAt(node_span.start + 6);
            }
        }
        try self.write(" ");
        if (ex.is_default) try self.write("default ");
        if (ex.decl != hir_mod.none_node_id) {
            const prev_default = self.in_export_default;
            if (ex.is_default) self.in_export_default = true;
            defer self.in_export_default = prev_default;
            try self.emitDeclarationInline(ex.decl);
            if (ex.is_default and self.hir.kindOf(ex.decl) == .identifier) {
                try self.write(";");
            }
            return;
        }
        var after_export: u32 = node_span.start + 6;
        if (ex.is_type_only) {
            if (self.findKeywordInSource(after_export, node_span.end, "type")) |tp| {
                try self.mapAt(tp);
                after_export = tp + 4;
            }
            try self.write("type ");
        }
        if (ex.is_namespace) {
            const alias = self.interner.get(ex.namespace_alias);
            if (alias.len > 0) {
                if (self.findCharInSource(after_export, node_span.end, '*')) |star_pos| {
                    try self.mapAt(star_pos);
                    after_export = star_pos + 1;
                }
                try self.write("* as ");
                try self.mapAt(ex.namespace_alias_pos);
                try self.write(alias);
                const alias_end = ex.namespace_alias_pos + @as(u32, @intCast(alias.len));
                try self.mapAt(alias_end);
                after_export = alias_end;
            } else {
                try self.write("*");
            }
            try self.write(" from ");
            const mod_span = self.moduleStringSpan(null, after_export, node_span.end);
            if (mod_span) |ms| try self.mapAt(ms.start);
            const quote: u8 = if (mod_span) |ms| ms.quote else '"';
            try self.write(&.{quote});
            try self.write(self.interner.get(ex.module));
            try self.write(&.{quote});
            if (mod_span) |ms| try self.mapAt(ms.end);
            try self.write(";");
            try self.mapAt(node_span.end);
            return;
        }
        const named = hir_mod.exportNamed(self.hir, node);
        const open_brace = self.findCharInSource(after_export, node_span.end, '{');
        if (open_brace) |ob| try self.mapAt(ob);
        try self.write(if (named.len == 0) "{" else "{ ");
        for (named, 0..) |spec, i| {
            if (i > 0) try self.write(", ");
            if (self.hir.kindOf(spec) != .import_specifier) continue;
            const sp = hir_mod.importSpecifierOf(self.hir, spec);
            if (self.interner.get(ex.module).len == 0) try self.noteImportUse(self.interner.get(sp.imported));
            const spec_span = self.hir.spanOf(spec);
            if (sp.is_type_only and !ex.is_type_only) {
                try self.mapAt(spec_span.start);
                try self.write("type ");
            }
            try self.mapAt(sp.imported_pos);
            try self.write(self.interner.get(sp.imported));
            try self.mapAt(self.specifierImportedEnd(sp, spec_span.end));
            if (sp.imported != sp.local) {
                try self.write(" as ");
                try self.mapAt(sp.local_pos);
                try self.write(self.interner.get(sp.local));
                try self.mapAt(spec_span.end);
            }
        }
        try self.write(if (named.len == 0) "}" else " }");
        var after_brace: u32 = if (open_brace) |ob| ob + 1 else after_export;
        if (named.len > 0) {
            after_brace = self.hir.spanOf(named[named.len - 1]).end;
        }
        if (self.findCharInSource(after_brace, node_span.end, '}')) |cb| {
            try self.mapAt(cb + 1);
            after_brace = cb + 1;
        }
        const m = self.interner.get(ex.raw_module orelse ex.module);
        if (m.len > 0) {
            try self.write(" from ");
            const mod_span = self.moduleStringSpan(null, after_brace, node_span.end);
            if (mod_span) |ms| try self.mapAt(ms.start);
            const quote: u8 = if (mod_span) |ms| ms.quote else '"';
            try self.write(&.{quote});
            try self.write(m);
            try self.write(&.{quote});
            if (mod_span) |ms| try self.mapAt(ms.end);
        }
        try self.write(";");
        try self.mapAt(node_span.end);
    }

    /// Emit the inner declaration of an `export <decl>` form
    /// without the leading indent (the caller already wrote
    /// "export ").
    fn emitDeclarationInline(self: *Emitter, node: NodeId) !void {
        switch (self.hir.kindOf(node)) {
            .fn_decl => try self.emitFn(node, true),
            .class_decl => try self.emitClass(node),
            .interface_decl => try self.emitInterface(node),
            .type_alias_decl => try self.emitTypeAlias(node),
            .enum_decl => try self.emitEnum(node),
            .namespace_decl => try self.emitNamespace(node),
            .var_decl, .let_decl, .const_decl => try self.emitVarDecl(node),
            .identifier => try self.emitReference(node),
            else => {},
        }
    }

    fn collectPatternIdentifiers(self: *const Emitter, node: NodeId, out: *std.ArrayListUnmanaged(NodeId)) !void {
        if (node == hir_mod.none_node_id) return;
        switch (self.hir.kindOf(node)) {
            .identifier => try out.append(self.gpa, node),
            .object_pattern, .array_pattern => {
                for (hir_mod.patternElements(self.hir, node)) |el| {
                    if (self.hir.kindOf(el) != .parameter) continue;
                    try self.collectPatternIdentifiers(hir_mod.parameterOf(self.hir, el).name, out);
                }
            },
            else => {},
        }
    }

    fn emitIdentifier(self: *Emitter, node: NodeId) !void {
        if (self.hir.kindOf(node) != .identifier) return;
        const span = self.hir.spanOf(node);
        const id = hir_mod.identifierOf(self.hir, node);
        try self.mapAt(span.start);
        try self.write(self.interner.get(id.name));
        try self.mapAt(span.end);
    }

    /// Emit an identifier that refers to a declaration, which keeps that
    /// declaration in the output.
    fn emitReference(self: *Emitter, node: NodeId) !void {
        if (self.hir.kindOf(node) != .identifier) return;
        try self.noteImportUse(self.interner.get(hir_mod.identifierOf(self.hir, node).name));
        try self.emitIdentifier(node);
    }

    /// Emit an HIR type node back as TypeScript syntax.
    fn emitTypeParameters(self: *Emitter, parameters: []const NodeId) anyerror!void {
        if (parameters.len == 0) return;
        try self.write("<");
        for (parameters, 0..) |node, index| {
            if (index != 0) try self.write(", ");
            const parameter = hir_mod.typeParameterOf(self.hir, node);
            if (parameter.is_const) try self.write("const ");
            if (parameter.variance & 1 != 0) try self.write("in ");
            if (parameter.variance & 2 != 0) try self.write("out ");
            try self.write(self.interner.get(parameter.name));
            if (parameter.constraint != hir_mod.none_node_id) {
                try self.write(" extends ");
                try self.emitTypeNode(parameter.constraint);
            }
            if (parameter.default != hir_mod.none_node_id) {
                try self.write(" = ");
                try self.emitTypeNode(parameter.default);
            }
        }
        try self.write(">");
    }

    fn emitTypeNode(self: *Emitter, node: NodeId) anyerror!void {
        const parens = hir_mod.typeParensOf(self.hir, node) orelse return self.emitBareTypeNode(node);
        try self.mapAt(parens.span.start);
        for (0..parens.count) |_| try self.write("(");
        try self.emitBareTypeNode(node);
        for (0..parens.count) |_| try self.write(")");
        try self.mapAt(parens.span.end);
    }

    /// Emit a type node without the grouping parentheses written around it.
    fn emitBareTypeNode(self: *Emitter, node: NodeId) anyerror!void {
        if (self.recursion_depth >= MAX_RECURSION_DEPTH) return error.NestingTooDeep;
        self.recursion_depth += 1;
        defer self.recursion_depth -= 1;
        const span = self.hir.spanOf(node);
        try self.mapAt(span.start);
        switch (self.hir.kindOf(node)) {
            .type_ref => {
                const r = hir_mod.typeRefOf(self.hir, node);
                // HIR stores `unique symbol` as a plain reference to `symbol`.
                if (std.mem.eql(u8, self.interner.get(r.name), "symbol")) {
                    if (self.sourceSlice(span)) |text| {
                        if (std.mem.startsWith(u8, text, "unique")) try self.write("unique ");
                    }
                }
                if (r.import_module == null and hir_mod.typeRefQualifier(self.hir, node).len == 0) {
                    try self.noteImportUse(self.interner.get(r.name));
                }
                const qualifier = hir_mod.typeRefQualifier(self.hir, node);
                if (r.import_module) |module| {
                    try self.write("import(");
                    try self.write(&.{r.import_module_quote});
                    try self.write(self.interner.get(r.import_module_raw orelse module));
                    try self.write(&.{r.import_module_quote});
                    try self.write(")");
                    if (r.import_qualified) try self.write(".");
                }
                for (qualifier, 0..) |q, i| {
                    if (i == 0 and r.import_module == null) try self.emitReference(q) else try self.emitIdentifier(q);
                    try self.write(".");
                }
                if (r.import_module == null or r.import_qualified) {
                    const name_str = self.interner.get(r.name);
                    if (qualifier.len > 0) {
                        const name_start = self.hir.spanOf(qualifier[qualifier.len - 1]).end + 1;
                        try self.mapAt(name_start);
                        try self.write(name_str);
                        try self.mapAt(name_start + @as(u32, @intCast(name_str.len)));
                    } else {
                        try self.write(name_str);
                        if (hir_mod.typeRefArgs(self.hir, node).len > 0 and r.import_module == null) {
                            try self.mapAt(span.start + @as(u32, @intCast(name_str.len)));
                        }
                    }
                }
                const args = hir_mod.typeRefArgs(self.hir, node);
                if (args.len > 0) {
                    try self.write("<");
                    for (args, 0..) |a, i| {
                        if (i > 0) try self.write(", ");
                        try self.emitTypeNode(a);
                    }
                    try self.write(">");
                }
            },
            .union_type => {
                const members = hir_mod.unionTypeMembers(self.hir, node);
                for (members, 0..) |m, i| {
                    if (i > 0) try self.write(" | ");
                    try self.emitTypeNode(m);
                }
            },
            .intersection_type => {
                const members = hir_mod.intersectionTypeMembers(self.hir, node);
                for (members, 0..) |m, i| {
                    if (i > 0) try self.write(" & ");
                    try self.emitTypeNode(m);
                }
            },
            .array_type => {
                const a = hir_mod.arrayTypeOf(self.hir, node);
                try self.emitTypeNode(a.element);
                try self.write("[]");
            },
            .tuple_type => {
                const elems = hir_mod.tupleTypeElements(self.hir, node);
                const labels = hir_mod.tupleTypeLabels(self.hir, node);
                const multiline = elems.len > 0 and self.tupleSpansLines(span);
                try self.write("[");
                if (multiline) self.depth += 1;
                for (elems, 0..) |e, i| {
                    if (i > 0) try self.write(if (multiline) "," else ", ");
                    if (multiline) {
                        try self.write(self.options.newline);
                        try self.indent();
                    }
                    const label = if (i < labels.len) self.interner.get(labels[i]) else "";
                    if (label.len > 0) try self.emitNamedTupleMember(label, e) else try self.emitTypeNode(e);
                }
                if (multiline) {
                    self.depth -= 1;
                    try self.write(self.options.newline);
                    try self.indent();
                }
                try self.write("]");
            },
            .optional_type => {
                try self.emitTypeNode(hir_mod.optionalTypeOf(self.hir, node).operand);
                try self.write("?");
            },
            .rest_type => {
                try self.write("...");
                try self.emitTypeNode(hir_mod.restTypeOf(self.hir, node).operand);
            },
            .readonly_type => {
                try self.write("readonly ");
                try self.emitTypeNode(hir_mod.readonlyTypeOf(self.hir, node).operand);
            },
            .infer_type => {
                const inf = hir_mod.inferTypeOf(self.hir, node);
                try self.write("infer ");
                try self.write(self.interner.get(inf.name));
                if (inf.constraint != hir_mod.none_node_id) {
                    try self.write(" extends ");
                    try self.emitTypeNode(inf.constraint);
                }
            },
            .type_predicate_type => {
                const p = hir_mod.typePredicateOf(self.hir, node);
                if (p.is_asserts) try self.write("asserts ");
                try self.write(self.interner.get(p.param_name));
                if (p.target_type != hir_mod.none_node_id) {
                    try self.write(" is ");
                    try self.emitTypeNode(p.target_type);
                }
            },
            .template_literal_type => {
                const texts = hir_mod.templateLiteralTypeTexts(self.hir, node);
                const types = hir_mod.templateLiteralTypeTypes(self.hir, node);
                try self.write("`");
                for (texts, 0..) |text, i| {
                    // The parser stores the raw source text, escapes included.
                    try self.write(self.interner.get(hir_mod.literalStringOf(self.hir, text).value));
                    if (i < types.len) {
                        try self.write("${");
                        try self.emitTypeNode(types[i]);
                        try self.write("}");
                    }
                }
                try self.write("`");
            },
            .mapped_type => try self.emitMappedType(node),
            .keyof_type => {
                const k = hir_mod.keyofTypeOf(self.hir, node);
                try self.write("keyof ");
                try self.emitTypeNode(k.operand);
            },
            .typeof_type => {
                const t = hir_mod.typeofTypeOf(self.hir, node);
                try self.write("typeof ");
                switch (self.hir.kindOf(t.operand)) {
                    .type_ref => try self.emitTypeNode(t.operand),
                    // `typeof f<string>` or `typeof ns.f<string>`
                    .call_expr => {
                        try self.emitExpressionAsRef(hir_mod.callOf(self.hir, t.operand).callee);
                        try self.write("<");
                        for (hir_mod.callTypeArgs(self.hir, t.operand), 0..) |arg, i| {
                            if (i > 0) try self.write(", ");
                            try self.emitTypeNode(arg);
                        }
                        try self.write(">");
                    },
                    else => try self.emitExpressionAsRef(t.operand),
                }
            },
            .indexed_access_type => {
                const ia = hir_mod.indexedAccessTypeOf(self.hir, node);
                try self.emitTypeNode(ia.object);
                try self.write("[");
                try self.emitTypeNode(ia.index);
                try self.write("]");
            },
            .conditional_type => {
                const c = hir_mod.conditionalTypeOf(self.hir, node);
                try self.emitTypeNode(c.check);
                try self.write(" extends ");
                try self.emitTypeNode(c.extends);
                try self.write(" ? ");
                try self.emitTypeNode(c.true_branch);
                try self.write(" : ");
                try self.emitTypeNode(c.false_branch);
            },
            .type_literal => {
                const lt = hir_mod.literalTypeOf(self.hir, node);
                if (lt.negative) try self.write("-");
                // String and number literals keep their source spelling.
                const written = self.sourceSlice(self.hir.spanOf(lt.literal));
                switch (self.hir.kindOf(lt.literal)) {
                    .literal_string => if (written) |text| try self.write(text) else {
                        const s = hir_mod.literalStringOf(self.hir, lt.literal);
                        try appendEscapedRawHirString(&self.out, self.gpa, self.interner.get(s.value));
                    },
                    .literal_number => if (written) |text| try self.write(text) else {
                        var nbuf: [64]u8 = undefined;
                        const v = hir_mod.literalNumberOf(self.hir, lt.literal);
                        try self.write(try ts_checker.number_literal.format(&nbuf, v));
                    },
                    .literal_bigint => try self.emitBigIntDigits(self.interner.get(hir_mod.literalBigIntOf(self.hir, lt.literal).digits)),
                    .literal_bool => {
                        const v = hir_mod.literalBoolOf(self.hir, lt.literal);
                        try self.write(if (v) "true" else "false");
                    },
                    else => try self.write(written orelse "unknown"),
                }
            },
            .object_type => {
                const members = hir_mod.objectTypeMembers(self.hir, node);
                if (self.options.multiline_object_types) {
                    if (members.len == 0) {
                        try self.write("{}");
                    } else {
                        try self.write("{");
                        self.depth += 1;
                        for (members) |m| {
                            try self.write(self.options.newline);
                            try self.indent();
                            try self.emitInterfaceMember(m);
                        }
                        self.depth -= 1;
                        try self.write(self.options.newline);
                        try self.indent();
                        try self.write("}");
                    }
                } else {
                    try self.write("{ ");
                    for (members, 0..) |m, i| {
                        if (i > 0) try self.write(" ");
                        try self.emitInterfaceMember(m);
                    }
                    try self.write(" }");
                }
            },
            .fn_type, .constructor_type => {
                const ft = hir_mod.fnTypeOf(self.hir, node);
                if (ft.is_abstract_constructor) try self.write("abstract ");
                if (ft.is_constructor) try self.write("new ");
                try self.emitTypeParameters(self.hir.childSlice(ft.type_params_start, ft.type_params_len));
                try self.write("(");
                const params_start = ft.params_start;
                const params_len = ft.params_len;
                var i: u32 = 0;
                while (i < params_len) : (i += 1) {
                    if (i > 0) try self.write(", ");
                    const params = self.hir.childSlice(params_start, params_len);
                    try self.emitParameter(params[i], self.parameterForm(params[i..]));
                }
                try self.write(") => ");
                if (ft.return_type != hir_mod.none_node_id) {
                    try self.emitTypeNode(ft.return_type);
                } else {
                    try self.write("void");
                }
            },
            // Never publish `unknown` for a type the source spells out.
            else => try self.write(self.sourceSlice(span) orelse "unknown"),
        }
        try self.mapAt(span.end);
    }

    /// Write a bigint literal the way TypeScript normalizes it: separators are
    /// dropped, hexadecimal is kept, and binary and octal become decimal.
    fn emitBigIntDigits(self: *Emitter, digits: []const u8) !void {
        const text = try self.gpa.alloc(u8, digits.len);
        defer self.gpa.free(text);
        var len: usize = 0;
        for (digits) |c| {
            if (c == '_') continue;
            text[len] = std.ascii.toLower(c);
            len += 1;
        }
        const plain = text[0..len];
        const base: u8 = if (std.mem.startsWith(u8, plain, "0b")) 2 else if (std.mem.startsWith(u8, plain, "0o")) 8 else 10;
        if (base == 10) {
            try self.write(plain);
        } else {
            var value = try std.math.big.int.Managed.init(self.gpa);
            defer value.deinit();
            // Malformed digits already have a syntax error; keep them as written.
            value.setString(base, plain[2..]) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try self.write(plain);
                return self.write("n");
            };
            const decimal = try value.toString(self.gpa, 10, .lower);
            defer self.gpa.free(decimal);
            try self.write(decimal);
        }
        try self.write("n");
    }

    fn sourceSlice(self: *const Emitter, span: hir_mod.Span) ?[]const u8 {
        const src = self.source orelse return null;
        if (span.start >= span.end or span.end > src.len) return null;
        return src[span.start..span.end];
    }

    /// TypeScript prints a tuple on one line only when the source has it on
    /// one line, counting the whitespace before its `[`.
    fn tupleSpansLines(self: *const Emitter, span: hir_mod.Span) bool {
        const src = self.source orelse return false;
        if (span.end > src.len) return false;
        var start: usize = span.start;
        while (start > 0 and std.ascii.isWhitespace(src[start - 1])) start -= 1;
        return std.mem.indexOfAny(u8, src[start..span.end], "\r\n") != null;
    }

    /// `label: T`, `label?: T` or `...label: T`.
    fn emitNamedTupleMember(self: *Emitter, label: []const u8, element: NodeId) anyerror!void {
        var operand = element;
        if (self.hir.kindOf(operand) == .rest_type) {
            try self.write("...");
            operand = hir_mod.restTypeOf(self.hir, operand).operand;
        }
        try self.write(label);
        if (self.hir.kindOf(operand) == .optional_type) {
            try self.write("?");
            operand = hir_mod.optionalTypeOf(self.hir, operand).operand;
        }
        try self.write(": ");
        try self.emitTypeNode(operand);
    }

    fn emitMappedType(self: *Emitter, node: NodeId) anyerror!void {
        const m = hir_mod.mappedTypeOf(self.hir, node);
        const span = self.hir.spanOf(node);
        const key_span = self.hir.spanOf(m.type_param);
        const multiline = self.options.multiline_object_types;
        try self.write("{");
        self.depth += 1;
        if (multiline) {
            try self.write(self.options.newline);
            try self.indent();
        } else try self.write(" ");
        // HIR does not tell `+readonly` and `+?` from `readonly` and `?`.
        if (m.readonly != 0) {
            const sign = if (m.readonly == 2) "-" else if (self.findCharInSource(span.start, key_span.start, '+') != null) "+" else "";
            try self.write(sign);
            try self.write("readonly ");
        }
        try self.write("[");
        try self.mapAt(key_span.start);
        try self.write(self.interner.get(hir_mod.typeParameterOf(self.hir, m.type_param).name));
        try self.write(" in ");
        try self.emitTypeNode(m.constraint);
        var after_key = self.hir.spanOf(m.constraint).end;
        if (m.remap != hir_mod.none_node_id) {
            try self.write(" as ");
            try self.emitTypeNode(m.remap);
            after_key = self.hir.spanOf(m.remap).end;
        }
        try self.write("]");
        const value_start = if (m.value != hir_mod.none_node_id) self.hir.spanOf(m.value).start else span.end;
        if (m.optional != 0) {
            const sign = if (m.optional == 2) "-" else if (self.findCharInSource(after_key, value_start, '+') != null) "+" else "";
            try self.write(sign);
            try self.write("?");
        }
        try self.write(": ");
        // A mapped type without a template means `any`. TypeScript prints
        // nothing here, which leaves a declaration that does not parse.
        if (m.value != hir_mod.none_node_id) try self.emitTypeNode(m.value) else try self.write("any");
        try self.write(";");
        self.depth -= 1;
        if (multiline) {
            try self.write(self.options.newline);
            try self.indent();
        } else try self.write(" ");
        try self.write("}");
    }

    /// `extends` clause expression — emit as a type reference.
    fn emitExpressionAsRef(self: *Emitter, node: NodeId) anyerror!void {
        if (self.recursion_depth >= MAX_RECURSION_DEPTH) return error.NestingTooDeep;
        self.recursion_depth += 1;
        defer self.recursion_depth -= 1;
        switch (self.hir.kindOf(node)) {
            .identifier => try self.emitReference(node),
            .type_ref => try self.emitTypeNode(node),
            .member_access => {
                const m = hir_mod.memberOf(self.hir, node);
                const span = self.hir.spanOf(node);
                try self.emitExpressionAsRef(m.object);
                try self.write(".");
                const name_str = self.interner.get(m.name);
                if (span.end >= name_str.len) try self.mapAt(span.end - @as(u32, @intCast(name_str.len)));
                try self.write(name_str);
                try self.mapAt(span.end);
            },
            .call_expr => {
                const c = hir_mod.callOf(self.hir, node);
                const targs = hir_mod.callTypeArgs(self.hir, node);
                if (c.is_instantiation or targs.len > 0) {
                    try self.emitExpressionAsRef(c.callee);
                    if (targs.len > 0) {
                        try self.write("<");
                        for (targs, 0..) |arg, i| {
                            if (i > 0) try self.write(", ");
                            try self.emitTypeNode(arg);
                        }
                        try self.write(">");
                    }
                } else if (self.sourceSlice(self.hir.spanOf(node))) |text| {
                    try self.write(text);
                } else {
                    try self.emitExpressionAsRef(c.callee);
                }
            },
            else => try self.write("unknown"),
        }
    }
};

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");

const TestSetup = struct {
    sint: string_interner.Interner,
    hir: Hir,
    scanner: ts_lexer.Scanner,
    tokens: std.ArrayList(ts_lexer.Token),
    parser: ts_parser.Parser,
    root: NodeId,
};

fn newSetup(source: []const u8) !*TestSetup {
    const s = try T.allocator.create(TestSetup);
    errdefer T.allocator.destroy(s);
    s.sint = try string_interner.Interner.init(T.allocator);
    errdefer s.sint.deinit();
    s.hir = try Hir.init(T.allocator);
    errdefer s.hir.deinit();
    s.scanner = ts_lexer.Scanner.init(T.allocator, source);
    errdefer s.scanner.deinit(T.allocator);
    s.tokens = try s.scanner.tokenize(T.allocator);
    errdefer s.tokens.deinit(T.allocator);
    s.parser = ts_parser.Parser.init(T.allocator, &s.hir, &s.sint, source, s.tokens.items);
    errdefer s.parser.deinit();
    s.root = try s.parser.parseSourceFile();
    return s;
}

fn destroySetup(s: *TestSetup) void {
    s.parser.deinit();
    s.tokens.deinit(T.allocator);
    s.scanner.deinit(T.allocator);
    s.hir.deinit();
    s.sint.deinit();
    T.allocator.destroy(s);
}

fn emitTest(source: []const u8) ![]u8 {
    const s = try newSetup(source);
    defer destroySetup(s);
    var em = Emitter.init(T.allocator, &s.hir, &s.sint, .{});
    defer em.deinit();
    try em.emitSourceFile(s.root);
    return T.allocator.dupe(u8, em.out.items);
}

/// Same as `emitTest` but runs the checker first so the d.ts
/// emitter sees inferred return types via the type interner.
fn emitTestTyped(source: []const u8) ![]u8 {
    const s = try newSetup(source);
    defer destroySetup(s);
    var ti = try ts_checker.Interner.init(T.allocator);
    defer ti.deinit();
    var engine = try ts_checker.Engine.init(T.allocator, &ti);
    defer engine.deinit();
    var checker = ts_checker.Checker.init(T.allocator, &s.hir, &ti, &s.sint, &engine);
    defer checker.deinit();
    try checker.checkSourceFile(s.root);
    var em = Emitter.initWithTypes(T.allocator, &s.hir, &s.sint, &ti, .{});
    defer em.deinit();
    try em.emitSourceFile(s.root);
    return T.allocator.dupe(u8, em.out.items);
}

test "d.ts: function strips body" {
    const out = try emitTest("function add(a: number, b: number): number { return a + b; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare function add(a: number, b: number): number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "return") == null);
}

test "d.ts: var with type kept; without dropped value" {
    const out = try emitTest("let x: number = 1;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare let x: number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "= 1") == null);
}

test "d.ts: const decl" {
    const out = try emitTest("const PI: number = 3.14;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare const PI: number;") != null);
}

test "d.ts: type alias kept" {
    const out = try emitTest("type Pair = [number, number];");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "type Pair = [number, number];") != null);
}

test "d.ts: union type alias" {
    const out = try emitTest("type ID = string | number;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "type ID = string | number;") != null);
}

test "d.ts: class declaration with method" {
    const out = try emitTest("class Foo { bar(x: number): string { return \"\"; } }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare class Foo") != null);
    try T.expect(std.mem.indexOf(u8, out, "bar(x: number): string;") != null);
    try T.expect(std.mem.indexOf(u8, out, "return") == null);
}

test "d.ts: class field with annotation emits its type" {
    const out = try emitTest("class Box { value: number = 0; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare class Box") != null);
    try T.expect(std.mem.indexOf(u8, out, "value: number;") != null);
    // Initializer must not leak into the .d.ts.
    try T.expect(std.mem.indexOf(u8, out, "= 0") == null);
}

test "d.ts: enum declaration" {
    const out = try emitTest("enum Color { Red, Green, Blue }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare enum Color") != null);
    try T.expect(std.mem.indexOf(u8, out, "Red = 0,") != null);
    try T.expect(std.mem.indexOf(u8, out, "Blue = 2\n") != null);
}

test "d.ts: used imports passed through" {
    const out = try emitTest("import { useState } from \"react\"; export type S = useState;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "import { useState } from \"react\";") != null);
}

test "d.ts: export decl" {
    const out = try emitTest("export function id(x: number): number { return x; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "export declare function id(x: number): number;") != null);
}

test "d.ts: inferred return type renders when annotation is missing" {
    const out = try emitTestTyped("function add(a: number, b: number) { return a + b; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare function add(a: number, b: number): number;") != null);
}

test "d.ts: inferred cyclic return reports TS5088 instead of eliding" {
    const s = try newSetup("function foo() { return 1; }");
    defer destroySetup(s);
    var ti = try ts_checker.Interner.init(T.allocator);
    defer ti.deinit();
    var engine = try ts_checker.Engine.init(T.allocator, &ti);
    defer engine.deinit();
    var checker = ts_checker.Checker.init(T.allocator, &s.hir, &ti, &s.sint, &engine);
    defer checker.deinit();
    try checker.checkSourceFile(s.root);

    const fn_node = hir_mod.blockStmts(&s.hir, s.root)[0];
    const next_name = try s.sint.intern("next");
    const obj = try ti.internObjectType(&.{
        .{ .name = next_name, .type = ts_checker.types.Primitive.none, .is_optional = false, .is_readonly = false, .is_method = false },
    });
    const payload = ti.pool.object_type_payloads.items[ti.pool.payloadOf(obj)];
    ti.pool.object_member_pool.items[payload.members_start].type = obj;
    const sig = s.hir.typeOf(fn_node);
    const params = ti.signatureParams(sig);
    const cyclic_sig = try ti.internSignature(params, obj, false);
    s.hir.setType(fn_node, cyclic_sig);
    const f = hir_mod.fnDeclOf(&s.hir, fn_node);
    s.hir.setType(f.name, cyclic_sig);

    var em = Emitter.initWithTypes(T.allocator, &s.hir, &s.sint, &ti, .{});
    defer em.deinit();
    try em.emitSourceFile(s.root);
    try T.expectEqual(@as(usize, 1), em.diagnostics.items.len);
    try T.expectEqual(@as(u32, 5088), em.diagnostics.items[0].code);
    try T.expect(std.mem.indexOf(u8, em.diagnostics.items[0].message, "The inferred type of 'foo'") != null);
}

test "d.ts: inferred return exceeding serialization limit reports TS7056" {
    const s = try newSetup("function add(a: number, b: number) { return a + b; }");
    defer destroySetup(s);
    var ti = try ts_checker.Interner.init(T.allocator);
    defer ti.deinit();
    var engine = try ts_checker.Engine.init(T.allocator, &ti);
    defer engine.deinit();
    var checker = ts_checker.Checker.init(T.allocator, &s.hir, &ti, &s.sint, &engine);
    defer checker.deinit();
    try checker.checkSourceFile(s.root);

    var em = Emitter.initWithTypes(T.allocator, &s.hir, &s.sint, &ti, .{
        .max_inferred_type_serialization_len = 3,
    });
    defer em.deinit();
    try em.emitSourceFile(s.root);
    try T.expectEqual(@as(usize, 1), em.diagnostics.items.len);
    try T.expectEqual(@as(u32, 7056), em.diagnostics.items[0].code);
    try T.expect(std.mem.indexOf(u8, em.diagnostics.items[0].message, "exceeds the maximum length") != null);
    try T.expect(std.mem.indexOf(u8, em.out.items, "declare function add(a: number, b: number);") != null);
}

test "d.ts: inferred void return for body without returns" {
    const out = try emitTestTyped("function noop(x: number) { let y = x; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare function noop(x: number): void;") != null);
}

test "d.ts: inferred union return across branches" {
    const out = try emitTestTyped(
        \\function pick(b: boolean) {
        \\  if (b) { return 1; }
        \\  return "hi";
        \\}
    );
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare function pick(b: boolean):") != null);
    // Both branches must surface in the union; order is interner-canonical.
    try T.expect(std.mem.indexOf(u8, out, "number") != null);
    try T.expect(std.mem.indexOf(u8, out, "string") != null);
    try T.expect(std.mem.indexOf(u8, out, " | ") != null);
}

test "d.ts: interface body emits members" {
    const out = try emitTest("interface Point { x: number; y: number; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "interface Point {") != null);
    try T.expect(std.mem.indexOf(u8, out, "x: number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "y: number;") != null);
}

test "d.ts: interface readonly + optional flags" {
    const out = try emitTest("interface I { readonly id: number; name?: string; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "readonly id: number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "name?: string;") != null);
}

test "d.ts: object type literal in annotation" {
    const out = try emitTest("let p: { x: number; y: number } = null;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "{ x: number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "y: number; }") != null);
}

test "d.ts: namespace declaration" {
    const out = try emitTest("namespace Math { export let pi: number = 3.14; }");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "declare namespace Math") != null);
    try T.expect(std.mem.indexOf(u8, out, "let pi: number;") != null);
    try T.expect(std.mem.indexOf(u8, out, "declare let pi") == null);
}

test "d.ts: import type module identities survive declaration emission" {
    const out = try emitTest("export type Item = import('./owner').Inner.Token<number>; export type Module = typeof import(\"./owner\"); export type Named = import('./owner').unknown;");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "import('./owner').Inner.Token<number>") != null);
    try T.expect(std.mem.indexOf(u8, out, "typeof import(\"./owner\")") != null);
    try T.expect(std.mem.indexOf(u8, out, "import('./owner').unknown") != null);
}

test "d.ts: generic declarations keep constraints defaults modifiers and inheritance" {
    const out = try emitTest("export interface Box<out T extends string=string>{readonly value:T}export interface Child<T extends string=string> extends Box<T>{}export type Alias<T extends string=string>=Box<T>;export class Guard<T extends string=string>{get<U extends T>(value:U):U{return value;}}export function identity<const T extends string>(value:T):T{return value;}export type Callback=<T extends string>(value:T)=>T;");
    defer T.allocator.free(out);
    for ([_][]const u8{
        "interface Box<out T extends string = string>",
        "interface Child<T extends string = string> extends Box<T>",
        "type Alias<T extends string = string> = Box<T>",
        "class Guard<T extends string = string>",
        "get<U extends T>(value: U): U;",
        "function identity<const T extends string>(value: T): T;",
        "type Callback = <T extends string>(value: T) => T;",
    }) |expected| try T.expect(std.mem.indexOf(u8, out, expected) != null);
}

test "d.ts: exported nested namespaces retain declarations without repeated ambient modifiers" {
    const out = try emitTest("export namespace Outer{export namespace Inner{export interface Item<T=string>{value:T}export function take(value:string):string{return value;}export class Guard{}export const tag:string='ok';export enum Kind{One}}}");
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "export declare namespace Outer") != null);
    try T.expect(std.mem.indexOf(u8, out, "\n  namespace Inner") != null);
    try T.expect(std.mem.indexOf(u8, out, "interface Item<T = string>") != null);
    try T.expect(std.mem.indexOf(u8, out, "\n    function take(value: string): string;") != null);
    try T.expect(std.mem.indexOf(u8, out, "\n    class Guard") != null);
    try T.expect(std.mem.indexOf(u8, out, "\n    const tag: string;") != null);
    try T.expect(std.mem.indexOf(u8, out, "\n    enum Kind") != null);
    try T.expect(std.mem.indexOf(u8, out, "declare function") == null);
    try T.expect(std.mem.indexOf(u8, out, "declare class") == null);
}

test "d.ts: namespaces keep the non-exported members their exports reach" {
    // Expected text checked against TypeScript 5.9.3, apart from the indent width.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "export namespace N { interface Q { z: 1 } export type R = Q; export const v: Q = { z: 1 }; }",
            .expected = "export declare namespace N {\n  interface Q {\n    z: 1;\n  }\n  export type R = Q;\n  export const v: Q;\n  export {};\n}\n",
        },
        .{
            .source = "namespace N { type A = B; type B = 1; class C { x: number; } enum E { One } interface U { u: 1 } export type R = A; export let c: C; export let e: E; }",
            .expected = "declare namespace N {\n  type A = B;\n  type B = 1;\n  class C {\n    x: number;\n  }\n  enum E {\n    One = 0\n  }\n  export type R = A;\n  export let c: C;\n  export let e: E;\n  export {};\n}\n",
        },
        .{
            .source = "export namespace N { namespace M { export interface I { a: 1 } interface H { h: 1 } } export type R = M.I; }",
            .expected = "export declare namespace N {\n  namespace M {\n    interface I {\n      a: 1;\n    }\n  }\n  export type R = M.I;\n  export {};\n}\n",
        },
        .{
            .source = "interface Q { top: 1 } interface P { p: 1 } export namespace N { interface Q { z: 1 } export type R = Q; export type S = P; }",
            .expected = "interface P {\n  p: 1;\n}\nexport declare namespace N {\n  interface Q {\n    z: 1;\n  }\n  export type R = Q;\n  export type S = P;\n  export {};\n}\nexport {};\n",
        },
    }) |fixture| {
        const output = try emitTest(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: namespaces print export modifiers only next to non-exported members" {
    // Expected text checked against TypeScript 5.9.3, apart from the indent width.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "export namespace N { interface U { V: 1 } export interface W { U: 1 } export type R = 1; }",
            .expected = "export declare namespace N {\n  interface W {\n    U: 1;\n  }\n  type R = 1;\n}\n",
        },
        .{
            .source = "export namespace N { interface U { u: 1 } const x = 1; }",
            .expected = "export declare namespace N { }\n",
        },
        .{
            .source = "export declare namespace N { interface U { u: 1 } export type R = 1; }",
            .expected = "export declare namespace N {\n  interface U {\n    u: 1;\n  }\n  type R = 1;\n}\n",
        },
        .{
            .source = "export declare namespace N { interface U { u: 1 } export type R = 1; export {}; }",
            .expected = "export declare namespace N {\n  interface U {\n    u: 1;\n  }\n  export type R = 1;\n  export {};\n}\n",
        },
    }) |fixture| {
        const output = try emitTest(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: global and module augmentations are kept" {
    // Expected text is what TypeScript 5.9.3 writes.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "export {}; declare global { interface Window { foo: 1 } }",
            .expected = "export {};\ndeclare global {\n    interface Window {\n        foo: 1;\n    }\n}\n",
        },
        .{
            .source = "import { A, B } from \"./u1\"; interface L { l: 1 } interface M { m: 1 } declare global { interface Window { foo: A; l: L } export type G = 1; var q: number; } export const z: number = 1;",
            .expected = "import { A } from \"./u1\";\ninterface L {\n    l: 1;\n}\ndeclare global {\n    interface Window {\n        foo: A;\n        l: L;\n    }\n    export type G = 1;\n    var q: number;\n}\nexport declare const z: number;\nexport {};\n",
        },
        .{
            .source = "import type { A } from \"./u1\"; declare module \"./u1\" { interface Extra { e: 1 } } export type Z = 1;",
            .expected = "declare module \"./u1\" {\n    interface Extra {\n        e: 1;\n    }\n}\nexport type Z = 1;\n",
        },
        .{
            .source = "import type { A } from \"./u1\"; interface L { l: 1 } interface M { m: 1 } declare module \"./u1\" { interface Extra { e: L } export interface F { f: 1 } } export type Z = 1;",
            .expected = "interface L {\n    l: 1;\n}\ndeclare module \"./u1\" {\n    interface Extra {\n        e: L;\n    }\n    interface F {\n        f: 1;\n    }\n}\nexport type Z = 1;\nexport {};\n",
        },
        .{
            .source = "declare module \"a\" { global { interface W { w: 1 } } export {}; }",
            .expected = "declare module \"a\" {\n    global {\n        interface W {\n            w: 1;\n        }\n    }\n    export {};\n}\n",
        },
    }) |fixture| {
        const output = try emitTestSource(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: files with only imports are modules" {
    // Expected text is what TypeScript 5.9.3 writes.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "import { A } from \"./u1\";",
            .expected = "export {};\n",
        },
        .{
            .source = "import \"./u1\"; const x: number = 1; interface L { l: 1 }",
            .expected = "import \"./u1\";\n",
        },
        .{
            .source = "import { A } from \"./u1\"; interface L { l: A } interface M { m: 1 } declare global { interface Window { foo: L } }",
            .expected = "import { A } from \"./u1\";\ninterface L {\n    l: A;\n}\ndeclare global {\n    interface Window {\n        foo: L;\n    }\n}\nexport {};\n",
        },
        .{
            .source = "import \"./u1\"; interface L { l: 1 } declare module \"./u1\" { interface A { extra: L } }",
            .expected = "import \"./u1\";\ninterface L {\n    l: 1;\n}\ndeclare module \"./u1\" {\n    interface A {\n        extra: L;\n    }\n}\nexport {};\n",
        },
        .{
            .source = "import * as u from \"./u1\"; namespace N { export type T = u.A } import X = N; type R = X.T;",
            .expected = "export {};\n",
        },
        .{
            .source = "import type { A } from \"./u1\"; function f(a: A): A { return a; } class C { x: A | undefined }",
            .expected = "export {};\n",
        },
        .{
            .source = "import x = require(\"./m\"); const y: number = 1;",
            .expected = "export {};\n",
        },
        .{
            .source = "import { A } from \"./u1\"; declare module \"./u1\" { interface A { x: 1 } }",
            .expected = "declare module \"./u1\" {\n    interface A {\n        x: 1;\n    }\n}\nexport {};\n",
        },
    }) |fixture| {
        const output = try emitTestSource(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: ambient modules keep their quoted names" {
    // Expected text is what TypeScript 5.9.3 writes.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "declare module \"foo\" { export interface A { a: 1 } interface B { b: 1 } export function f(): B; }",
            .expected = "declare module \"foo\" {\n    interface A {\n        a: 1;\n    }\n    interface B {\n        b: 1;\n    }\n    function f(): B;\n}\n",
        },
        .{
            .source = "declare module 'foo' { const x: number; export = x; } declare module \"bar\"; declare module \"*.css\" { const s: string; export default s; }",
            .expected = "declare module 'foo' {\n    const x: number;\n    export = x;\n}\ndeclare module \"bar\";\ndeclare module \"*.css\" {\n    const s: string;\n    export default s;\n}\n",
        },
        .{
            .source = "declare module \"foo\" { import { A } from \"bar\"; import x = require(\"bar\"); export { A }; export * from \"bar\"; } declare module \"bar\" { export interface A { a: 1 } }",
            .expected = "declare module \"foo\" {\n    import { A } from \"bar\";\n    export { A };\n    export * from \"bar\";\n}\ndeclare module \"bar\" {\n    interface A {\n        a: 1;\n    }\n}\n",
        },
        .{
            .source = "declare module Foo { interface A { a: 1 } } module Bar { export interface B { b: 1 } }",
            .expected = "declare namespace Foo {\n    interface A {\n        a: 1;\n    }\n}\ndeclare namespace Bar {\n    interface B {\n        b: 1;\n    }\n}\n",
        },
        .{
            .source = "declare module \"a\\u0062\" { } declare module \"bare\" {}",
            .expected = "declare module \"a\\u0062\" { }\ndeclare module \"bare\" { }\n",
        },
    }) |fixture| {
        const output = try emitTestSource(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: import aliases keep the namespaces they name" {
    // Expected text is what TypeScript 5.9.3 writes.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "namespace I { export interface U { u: 1 } } import X = I; export type R = X.U;",
            .expected = "declare namespace I {\n    interface U {\n        u: 1;\n    }\n}\nimport X = I;\nexport type R = X.U;\nexport {};\n",
        },
        .{
            .source = "namespace I { export namespace J { export interface U { u: 1 } } } namespace K { export type T = 1 } import X = I.J; import Y = K; export type R = X.U;",
            .expected = "declare namespace I {\n    namespace J {\n        interface U {\n            u: 1;\n        }\n    }\n}\nimport X = I.J;\nexport type R = X.U;\nexport {};\n",
        },
        .{
            .source = "namespace I { export interface U { u: 1 } } export import X = I;",
            .expected = "declare namespace I {\n    interface U {\n        u: 1;\n    }\n}\nexport import X = I;\nexport {};\n",
        },
        .{
            .source = "namespace I { export interface U { u: 1 } } import X = I;",
            .expected = "declare namespace I {\n    interface U {\n        u: 1;\n    }\n}\nimport X = I;\n",
        },
        .{
            .source = "namespace I { export interface U { u: 1 } } import X = I; export const z: number = 1;",
            .expected = "export declare const z: number;\n",
        },
    }) |fixture| {
        const output = try emitTestSource(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: import require declarations are printed as written" {
    // Expected text is what TypeScript 5.9.3 writes.
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{
            .source = "import x = require(\"./m\"); export let y: x;",
            .expected = "import x = require(\"./m\");\nexport declare let y: x;\n",
        },
        .{
            .source = "import x = require('./m'); export let y: number = 1;",
            .expected = "export declare let y: number;\n",
        },
        .{
            .source = "export import x = require(\"./m\");",
            .expected = "export import x = require(\"./m\");\n",
        },
        .{
            .source = "import type x = require(\"./m\"); export let y: x;",
            .expected = "import type x = require(\"./m\");\nexport declare let y: x;\n",
        },
        .{
            .source = "import x = require(\"./m\"); export = x;",
            .expected = "import x = require(\"./m\");\nexport = x;\n",
        },
    }) |fixture| {
        const output = try emitTestSource(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

test "d.ts: imports follow explicit declaration types and reexports rather than initializers" {
    for ([_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "import { value } from './lib'; export const result: number = value;", .expected = "export declare const result: number;\n" },
        .{ .source = "import { Value, unused } from './lib'; export type Result = Value;", .expected = "import { Value } from \"./lib\";\nexport type Result = Value;\n" },
        .{ .source = "import * as ns from './lib'; export type Result = ns.Value;", .expected = "import * as ns from \"./lib\";\nexport type Result = ns.Value;\n" },
        .{ .source = "import './effects'; import { value } from './lib'; export const result: number = value;", .expected = "import \"./effects\";\nexport declare const result: number;\n" },
        .{ .source = "import { value as alias } from './lib'; export { alias };", .expected = "import { value as alias } from \"./lib\";\nexport { alias };\n" },
    }) |fixture| {
        const output = try emitTest(fixture.source);
        defer T.allocator.free(output);
        try T.expectEqualStrings(fixture.expected, output);
    }
}

fn testDeclarationImportAllocationFailures(gpa: std.mem.Allocator, setup: *const TestSetup) !void {
    var emitter = Emitter.init(gpa, &setup.hir, &setup.sint, .{});
    defer emitter.deinit();
    try emitter.emitSourceFile(setup.root);
}

test "d.ts: declaration import collection releases partial allocations" {
    const setup = try newSetup("import { Value, unused } from './lib'; export type Result = Value;");
    defer destroySetup(setup);
    try T.checkAllAllocationFailures(T.allocator, testDeclarationImportAllocationFailures, .{setup});
}

fn emitDtsWithMapForTest(gpa: std.mem.Allocator, source: []const u8) !struct { dts: []u8, map_json: []u8 } {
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

    var sm = SourceMap.init(gpa, "index.d.ts");
    defer sm.deinit();
    sm.include_sources_content = false;
    const src_idx = try sm.addSource("../src/index.ts", source);

    var em = Emitter.init(gpa, &hir, &sint, .{
        .source_map = &sm,
        .source_map_src_idx = src_idx,
        .indent = "    ",
        .multiline_object_types = true,
    });
    defer em.deinit();
    em.setSource(source);
    try em.emitSourceFile(root);
    const dts = try em.toOwnedSlice();
    errdefer gpa.free(dts);
    const map_json = try sm.toJson();
    return .{ .dts = dts, .map_json = map_json };
}

test "d.ts: imported consumer declaration map segments match TypeScript" {
    const fn_src =
        "import { add, box, type Item } from \"./dep\";\n" ++
        "export const total: number = add(box.count, 2);\n" ++
        "export function run(input: Item): number {\n" ++
        "  return add(input.count, box.count);\n" ++
        "}\n";
    const fn_res = try emitDtsWithMapForTest(T.allocator, fn_src);
    defer T.allocator.free(fn_res.dts);
    defer T.allocator.free(fn_res.map_json);
    try T.expectEqualStrings(
        "import { type Item } from \"./dep\";\n" ++
            "export declare const total: number;\n" ++
            "export declare function run(input: Item): number;\n",
        fn_res.dts,
    );
    try T.expectEqualStrings(
        "{\"version\":3,\"file\":\"index.d.ts\",\"sourceRoot\":\"\",\"sources\":[\"../src/index.ts\"],\"names\":[],\"mappings\":\"AAAA,OAAO,EAAY,KAAK,IAAI,EAAE,MAAM,OAAO,CAAC;AAC5C,eAAO,MAAM,KAAK,EAAE,MAA0B,CAAC;AAC/C,wBAAgB,GAAG,CAAC,KAAK,EAAE,IAAI,GAAG,MAAM,CAEvC\"}",
        fn_res.map_json,
    );

    const cls_src =
        "import { Base, x, type Item } from './dep';\n" ++
        "export class Child extends Base implements Item {\n" ++
        "  count: number = x;\n" ++
        "  read(): number {\n" ++
        "    return this.count + this.baseCount;\n" ++
        "  }\n" ++
        "}\n";
    const cls_res = try emitDtsWithMapForTest(T.allocator, cls_src);
    defer T.allocator.free(cls_res.dts);
    defer T.allocator.free(cls_res.map_json);
    try T.expectEqualStrings(
        "import { Base, type Item } from './dep';\n" ++
            "export declare class Child extends Base implements Item {\n" ++
            "    count: number;\n" ++
            "    read(): number;\n" ++
            "}\n",
        cls_res.dts,
    );
    try T.expectEqualStrings(
        "{\"version\":3,\"file\":\"index.d.ts\",\"sourceRoot\":\"\",\"sources\":[\"../src/index.ts\"],\"names\":[],\"mappings\":\"AAAA,OAAO,EAAE,IAAI,EAAK,KAAK,IAAI,EAAE,MAAM,OAAO,CAAC;AAC3C,qBAAa,KAAM,SAAQ,IAAK,YAAW,IAAI;IAC7C,KAAK,EAAE,MAAM,CAAK;IAClB,IAAI,IAAI,MAAM,CAEb;CACF\"}",
        cls_res.map_json,
    );

    const reexp_src = "export * from './dep';\nexport * as ns from './dep';\nexport type { Item } from './dep';\n";
    const reexp_res = try emitDtsWithMapForTest(T.allocator, reexp_src);
    defer T.allocator.free(reexp_res.dts);
    defer T.allocator.free(reexp_res.map_json);
    try T.expectEqualStrings(
        "export * from './dep';\nexport * as ns from './dep';\nexport type { Item } from './dep';\n",
        reexp_res.dts,
    );
    try T.expectEqualStrings(
        "{\"version\":3,\"file\":\"index.d.ts\",\"sourceRoot\":\"\",\"sources\":[\"../src/index.ts\"],\"names\":[],\"mappings\":\"AAAA,cAAc,OAAO,CAAC;AACtB,OAAO,KAAK,EAAE,MAAM,OAAO,CAAC;AAC5B,OAAO,KAAK,EAAE,IAAI,EAAE,MAAM,OAAO,CAAC\"}",
        reexp_res.map_json,
    );
}

fn testDtsMapAllocFailuresImpl(gpa: std.mem.Allocator, args: struct { setup: *const TestSetup, source: []const u8 }) !void {
    var sm = SourceMap.init(gpa, "index.d.ts");
    defer sm.deinit();
    sm.include_sources_content = false;
    const src_idx = try sm.addSource("../src/index.ts", args.source);
    var emitter = Emitter.init(gpa, &args.setup.hir, &args.setup.sint, .{
        .source_map = &sm,
        .source_map_src_idx = src_idx,
        .indent = "    ",
        .multiline_object_types = true,
    });
    defer emitter.deinit();
    emitter.setSource(args.source);
    try emitter.emitSourceFile(args.setup.root);
    const json = try sm.toJson();
    gpa.free(json);
}

test "d.ts: imported consumer declaration map emission is OOM-safe" {
    const src =
        "import { Base, type Item, unused } from './dep';\n" ++
        "export interface Extended extends Item { readonly tag: string; }\n" ++
        "export class Child extends Base implements Item { count: number = 1; read(b: number = 2): number { return b; } }\n";
    const setup = try newSetup(src);
    defer destroySetup(setup);
    try T.checkAllAllocationFailures(T.allocator, testDtsMapAllocFailuresImpl, .{.{ .setup = setup, .source = src }});
}

test "d.ts: lazy declaration inference for unannotated const, let, var, arrows, and default params" {
    const out = try emitTestTyped(
        \\export const num = 42;
        \\export const neg = -7;
        \\export const str = "hello";
        \\export const flag = true;
        \\export let mutableNum = 42;
        \\export var varStr = "hi";
        \\export const computed = 1 + 2;
        \\export const arrow = (x: number, y = "a") => y;
        \\export function greet(name = "world", count = 1) { return name; }
    );
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        "export declare const num = 42;\n" ++
            "export declare const neg = -7;\n" ++
            "export declare const str = \"hello\";\n" ++
            "export declare const flag = true;\n" ++
            "export declare let mutableNum: number;\n" ++
            "export declare var varStr: string;\n" ++
            "export declare const computed: number;\n" ++
            "export declare const arrow: (x: number, y?: string) => string;\n" ++
            "export declare function greet(name?: string, count?: number): string;\n",
        out,
    );
}

test "d.ts: lazy declaration inference for class members, modifiers, privacy, and parameter properties" {
    const out = try emitTestTyped(
        \\export class Box {
        \\  value = 0;
        \\  readonly tag = "box";
        \\  static kind = "v1";
        \\  private secret = true;
        \\  protected prot = "p";
        \\  private helper() { return 1; }
        \\  get current() { return this.value; }
        \\  set current(v: number) { this.value = v; }
        \\  static make() { return new Box(1, "x", true); }
        \\  constructor(public x = 1, private y = "hi", readonly z = true) {}
        \\}
    );
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "  x: number;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  private y;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  readonly z: boolean;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  value: number;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  readonly tag = \"box\";\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  static kind: string;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  private secret;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  protected prot: string;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  private helper;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  get current(): number;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  set current(v: number);\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  static make(): Box;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "  constructor(x?: number, y?: string, z?: boolean);\n") != null);
}

test "d.ts: module non-exported declarations are pruned unless referenced" {
    const out = try emitTestTyped(
        \\interface Local { id: number; }
        \\const unused = 99;
        \\function helper(n: number) { return n + unused; }
        \\export function make(): Local { return { id: helper(1) }; }
    );
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "interface Local") != null);
    try T.expect(std.mem.indexOf(u8, out, "export declare function make(): Local;") != null);
    try T.expect(std.mem.indexOf(u8, out, "export {};") != null);
    try T.expect(std.mem.indexOf(u8, out, "unused") == null);
    try T.expect(std.mem.indexOf(u8, out, "helper") == null);
}

test "d.ts: export default unannotated function and literal" {
    const fn_out = try emitTestTyped("export default function (x = 1) { return x + 1; }");
    defer T.allocator.free(fn_out);
    try T.expectEqualStrings("export default function (x?: number): number;\n", fn_out);

    const val_out = try emitTestTyped("export default 42;");
    defer T.allocator.free(val_out);
    try T.expectEqualStrings("declare const _default = 42;\nexport default _default;\n", val_out);
}

test "d.ts: as const literals, objects, and readonly tuples" {
    const out = try emitTestTyped(
        \\export const lit = "fixed" as const;
        \\export const numLit = 7 as const;
        \\export const objConst = { a: 1, b: "x" } as const;
        \\export const tupConst = [1, "a"] as const;
    );
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "export declare const lit: \"fixed\";\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "export declare const numLit: 7;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "readonly a: 1;") != null);
    try T.expect(std.mem.indexOf(u8, out, "readonly b: \"x\"") != null);
    try T.expect(std.mem.indexOf(u8, out, "export declare const tupConst: readonly [1, \"a\"];\n") != null);
}

test "d.ts: declaration maps for abstract classes, generics, optional properties, and enums match TypeScript" {
    const src =
        "export abstract class Base {\n" ++
        "  abstract compute(): number;\n" ++
        "}\n" ++
        "export class Counter extends Base {\n" ++
        "  private count: number;\n" ++
        "  constructor(public label: string, initial: number = 0) {\n" ++
        "    super();\n" ++
        "    this.count = initial;\n" ++
        "  }\n" ++
        "  compute(): number { return this.count; }\n" ++
        "  static create(label: string): Counter { return new Counter(label, 1); }\n" ++
        "}\n";
    const res = try emitDtsWithMapForTest(T.allocator, src);
    defer T.allocator.free(res.dts);
    defer T.allocator.free(res.map_json);
    try T.expect(std.mem.indexOf(u8, res.dts, "export declare abstract class Base {") != null);
    try T.expect(std.mem.indexOf(u8, res.map_json, "AAAA,8BAAsB,IAAI;IACxB,QAAQ,CAAC,OAAO,IAAI,MAAM,CAAC;CAC5B") != null);
    try T.expect(std.mem.indexOf(u8, res.map_json, "IACtB,YAAmB,KAAK,EAAE,MAAM,EAAE,OAAO,GAAE,MAAU") != null);

    const gen_src =
        "export async function fetchSum(p: Promise<number>): Promise<number> { return await p; }\n" ++
        "export function extract(obj: { a: number; b?: { c?: number } }): number { return obj.a; }\n";
    const gen_res = try emitDtsWithMapForTest(T.allocator, gen_src);
    defer T.allocator.free(gen_res.dts);
    defer T.allocator.free(gen_res.map_json);
    try T.expect(std.mem.indexOf(u8, gen_res.map_json, "OAAO,CAAC,MAAM,CAAC,GAAG,OAAO,CAAC,MAAM,CAAC") != null);
    try T.expect(std.mem.indexOf(u8, gen_res.map_json, "IAAC,CAAC,CAAC,EAAE;QAAE,CAAC,CAAC,EAAE,MAAM") != null);
}

test "d.ts: enum literal initializers and declaration map segments match TypeScript" {
    const src = "export enum Direction {\n  Up = 1,\n  Down = 'DOWN',\n}\n";
    const res = try emitDtsWithMapForTest(T.allocator, src);
    defer T.allocator.free(res.dts);
    defer T.allocator.free(res.map_json);
    try T.expectEqualStrings(
        "export declare enum Direction {\n    Up = 1,\n    Down = \"DOWN\"\n}\n",
        res.dts,
    );
    try T.expect(std.mem.indexOf(u8, res.map_json, "\"mappings\":\"AAAA,oBAAY,SAAS;IACnB,EAAE,IAAI;IACN,IAAI,SAAS;CACd\"") != null);
}

test "d.ts: a declaration map records only the written types of a function expression" {
    const src =
        "export const pick = (flag: boolean, left: number): number => left;\n" ++
        "export function named(flag: boolean): number { return 1; }\n";
    const setup = try newSetup(src);
    defer destroySetup(setup);
    var types = try ts_checker.Interner.init(T.allocator);
    defer types.deinit();
    var engine = try ts_checker.Engine.init(T.allocator, &types);
    defer engine.deinit();
    var checker = ts_checker.Checker.init(T.allocator, &setup.hir, &types, &setup.sint, &engine);
    defer checker.deinit();
    try checker.checkSourceFile(setup.root);
    var map = SourceMap.init(T.allocator, "index.d.ts");
    defer map.deinit();
    map.include_sources_content = false;
    const source_index = try map.addSource("../src/index.ts", src);
    var emitter = Emitter.initWithTypes(T.allocator, &setup.hir, &setup.sint, &types, .{
        .source_map = &map,
        .source_map_src_idx = source_index,
    });
    defer emitter.deinit();
    emitter.setSource(src);
    try emitter.emitSourceFile(setup.root);
    try T.expectEqualStrings(
        "export declare const pick: (flag: boolean, left: number) => number;\n" ++
            "export declare function named(flag: boolean): number;\n",
        emitter.out.items,
    );
    const json = try map.toJson();
    defer T.allocator.free(json);
    // TypeScript 5.7.3 and 7.0.2 both write this map.
    try T.expect(std.mem.indexOf(u8, json, "\"mappings\":\"AAAA,eAAO,MAAM,IAAI,SAAU,OAAO,QAAQ,MAAM,KAAG,MAAc,CAAC;AAClE,wBAAgB,KAAK,CAAC,IAAI,EAAE,OAAO,GAAG,MAAM,CAAc\"") != null);
}

test "d.ts: non-ASCII literal string escaping matches TypeScript uppercase \\uXXXX" {
    const src = "export const greeting = 'café';\n";
    const res = try emitDtsWithMapForTest(T.allocator, src);
    defer T.allocator.free(res.dts);
    defer T.allocator.free(res.map_json);
    try T.expectEqualStrings("export declare const greeting = \"caf\\u00E9\";\n", res.dts);
    try T.expect(std.mem.indexOf(u8, res.map_json, "\"mappings\":\"AAAA,eAAO,MAAM,QAAQ,cAAS,CAAC\"") != null);
}

test "d.ts: stripInternal omits @internal declarations, members, parameter properties, and emits export {}" {
    const src =
        "export const visible = 1;\n" ++
        "/** @internal */\n" ++
        "export const hidden = 2;\n" ++
        "// @internal\n" ++
        "export function hiddenFn(): void {}\n" ++
        "export interface Pub {\n" ++
        "  ok: string;\n" ++
        "  /** @internal */\n" ++
        "  secret?: number;\n" ++
        "}\n" ++
        "export class Svc {\n" ++
        "  constructor(/** @internal */ public h: number, public s: string) {}\n" ++
        "  /** @internal */\n" ++
        "  private tok: string = 'a';\n" ++
        "  run(): number { return 1; }\n" ++
        "}\n";
    var sint = try string_interner.Interner.init(T.allocator);
    defer sint.deinit();
    var hir = try Hir.init(T.allocator);
    defer hir.deinit();
    var scanner = ts_lexer.Scanner.init(T.allocator, src);
    defer scanner.deinit(T.allocator);
    var tokens = try scanner.tokenize(T.allocator);
    defer tokens.deinit(T.allocator);
    var p = ts_parser.Parser.init(T.allocator, &hir, &sint, src, tokens.items);
    defer p.deinit();
    const root = try p.parseSourceFile();
    var e = Emitter.init(T.allocator, &hir, &sint, .{ .indent = "    ", .strip_internal = true });
    defer e.deinit();
    e.setSource(src);
    try e.emitSourceFile(root);
    const out = try e.toOwnedSlice();
    defer T.allocator.free(out);
    try T.expect(std.mem.indexOf(u8, out, "export declare const visible = 1;") != null);
    try T.expect(std.mem.indexOf(u8, out, "hidden") == null);
    try T.expect(std.mem.indexOf(u8, out, "secret") == null);
    try T.expect(std.mem.indexOf(u8, out, "tok") == null);
    try T.expect(std.mem.indexOf(u8, out, "    s: string;\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "    h: number;\n") == null);
    try T.expect(std.mem.indexOf(u8, out, "constructor(h: number, s: string);") != null);

    // When every export is @internal, emit `export {};\n`.
    const all_int = "/** @internal */\nexport const only = 1;\n";
    var sint2 = try string_interner.Interner.init(T.allocator);
    defer sint2.deinit();
    var hir2 = try Hir.init(T.allocator);
    defer hir2.deinit();
    var scanner2 = ts_lexer.Scanner.init(T.allocator, all_int);
    defer scanner2.deinit(T.allocator);
    var tokens2 = try scanner2.tokenize(T.allocator);
    defer tokens2.deinit(T.allocator);
    var p2 = ts_parser.Parser.init(T.allocator, &hir2, &sint2, all_int, tokens2.items);
    defer p2.deinit();
    const root2 = try p2.parseSourceFile();
    var e2 = Emitter.init(T.allocator, &hir2, &sint2, .{ .indent = "    ", .strip_internal = true });
    defer e2.deinit();
    e2.setSource(all_int);
    try e2.emitSourceFile(root2);
    const out2 = try e2.toOwnedSlice();
    defer T.allocator.free(out2);
    try T.expectEqualStrings("export {};\n", out2);
}

test "d.ts: const enum preserves const keyword and declaration map segment" {
    const src = "export const enum Mode {\n  Off = 0,\n  On = 1,\n}\n";
    const res = try emitDtsWithMapForTest(T.allocator, src);
    defer T.allocator.free(res.dts);
    defer T.allocator.free(res.map_json);
    try T.expectEqualStrings("export declare const enum Mode {\n    Off = 0,\n    On = 1\n}\n", res.dts);
    try T.expect(std.mem.indexOf(u8, res.map_json, "\"mappings\":\"AAAA,0BAAkB,IAAI;IACpB,GAAG,IAAI;IACP,EAAE,IAAI;CACP\"") != null);
}

test "d.ts: const enum evaluates auto/computed members, quotes string keys, and emits enum literal const initializers" {
    const src =
        "const enum Dir {\n" ++
        "    Up,\n" ++
        "    Down,\n" ++
        "    Left = 10,\n" ++
        "    Right,\n" ++
        "    Neg = -2,\n" ++
        "    Shift = 1 << 3,\n" ++
        "    Combined = Left | Shift,\n" ++
        "}\n" ++
        "export const enum Color {\n" ++
        "    Red = \"red\",\n" ++
        "    \"Dark Blue\" = \"dark-blue\",\n" ++
        "}\n" ++
        "export const a = Dir.Up;\n" ++
        "export const d = Dir.Combined;\n" ++
        "export const e = Dir[\"Left\"];\n" ++
        "export const g = Color[\"Dark Blue\"];\n";
    const res = try emitDtsWithMapForTest(T.allocator, src);
    defer T.allocator.free(res.dts);
    defer T.allocator.free(res.map_json);
    try T.expectEqualStrings(
        "declare const enum Dir {\n" ++
            "    Up = 0,\n" ++
            "    Down = 1,\n" ++
            "    Left = 10,\n" ++
            "    Right = 11,\n" ++
            "    Neg = -2,\n" ++
            "    Shift = 8,\n" ++
            "    Combined = 10\n" ++
            "}\n" ++
            "export declare const enum Color {\n" ++
            "    Red = \"red\",\n" ++
            "    \"Dark Blue\" = \"dark-blue\"\n" ++
            "}\n" ++
            "export declare const a = Dir.Up;\n" ++
            "export declare const d = Dir.Left;\n" ++
            "export declare const e = Dir.Left;\n" ++
            "export declare const g = Color[\"Dark Blue\"];\n" ++
            "export {};\n",
        res.dts,
    );
    try T.expect(std.mem.indexOf(u8, res.map_json, "\"mappings\":\"AAAA,mBAAW,GAAG;IACV,EAAE,IAAA;IACF,IAAI,IAAA;IACJ,IAAI,KAAK;IACT,KAAK,KAAA;IACL,GAAG,KAAK;IACR,KAAK,IAAS;IACd,QAAQ,KAAe;CAC1B;AACD,0BAAkB,KAAK;IACnB,GAAG,QAAQ;IACX,WAAW,cAAc;CAC5B;AACD,eAAO,MAAM,CAAC,SAAS,CAAC;AACxB,eAAO,MAAM,CAAC,WAAe,CAAC;AAC9B,eAAO,MAAM,CAAC,WAAc,CAAC;AAC7B,eAAO,MAAM,CAAC,qBAAqB,CAAC\"") != null);
}

test "d.ts: export = assignment emits export = ident without trailing export {}" {
    const out = try emitTestTyped("const c = 2;\nexport = c;\n");
    defer T.allocator.free(out);
    try T.expectEqualStrings("declare const c = 2;\nexport = c;\n", out);
}

test "d.ts: force_module_emit hides unexported locals and emits export {}" {
    const s = try newSetup("const localOnly: number = 9;\n");
    defer destroySetup(s);
    var em = Emitter.init(T.allocator, &s.hir, &s.sint, .{ .force_module_emit = true });
    defer em.deinit();
    try em.emitSourceFile(s.root);
    try T.expectEqualStrings("export {};\n", em.out.items);
}

test "d.ts: is_js_source emits JSDoc typedefs, @param, @returns, and @type declarations" {
    const src =
        \\/** @typedef {{ id: number, name: string }} User */
        \\/** @param {User} u
        \\ * @returns {string} */
        \\export function fmt(u) { return u.name + u.id; }
        \\/** @type {number} */
        \\export const count = 42;
    ;
    const s = try newSetup(src);
    defer destroySetup(s);
    var em = Emitter.init(T.allocator, &s.hir, &s.sint, .{ .indent = "    ", .is_js_source = true });
    defer em.deinit();
    em.setSource(src);
    try em.emitSourceFile(s.root);
    try T.expectEqualStrings(
        "export type User = {\n" ++
            "    id: number;\n" ++
            "    name: string;\n" ++
            "};\n" ++
            "/** @typedef {{ id: number, name: string }} User */\n" ++
            "/** @param {User} u\n" ++
            " * @returns {string} */\n" ++
            "export declare function fmt(u: User): string;\n" ++
            "/** @type {number} */\n" ++
            "export declare const count: number;\n",
        em.out.items,
    );
}

test "d.ts: interfaces, object types, and classes preserve index signatures" {
    const src =
        \\export interface Bag {
        \\    [k: string]: string;
        \\    readonly [i: number]: number;
        \\}
        \\export type Inline = { [key: string]: boolean };
        \\export class MapLike {
        \\    [k: string]: number;
        \\}
    ;
    const s = try newSetup(src);
    defer destroySetup(s);
    var em = Emitter.init(T.allocator, &s.hir, &s.sint, .{ .indent = "    " });
    defer em.deinit();
    em.setSource(src);
    try em.emitSourceFile(s.root);
    try T.expectEqualStrings(
        "export interface Bag {\n" ++
            "    [k: string]: string;\n" ++
            "    readonly [i: number]: number;\n" ++
            "}\n" ++
            "export type Inline = { [key: string]: boolean; };\n" ++
            "export declare class MapLike {\n" ++
            "    [k: string]: number;\n" ++
            "}\n",
        em.out.items,
    );
}

fn emitTestSource(src: []const u8) ![]u8 {
    const s = try newSetup(src);
    defer destroySetup(s);
    var em = Emitter.init(T.allocator, &s.hir, &s.sint, .{ .indent = "    ", .multiline_object_types = true });
    defer em.deinit();
    em.setSource(src);
    try em.emitSourceFile(s.root);
    return T.allocator.dupe(u8, em.out.items);
}

/// The source is already in the form TypeScript 5.9.3 writes, so the emitter
/// must hand it back unchanged.
fn expectEmitUnchanged(src: []const u8) !void {
    const out = try emitTestSource(src);
    defer T.allocator.free(out);
    try T.expectEqualStrings(src, out);
}

test "d.ts: written type parentheses survive declaration emission" {
    try expectEmitUnchanged(
        \\export type Items = (string | number)[];
        \\export type Callback = (() => void) | string;
        \\export type Keys<T> = keyof (T | string);
        \\export type Nested = ((string | number));
        \\export type Chosen<T> = (T extends string ? 1 : 2) extends 1 ? "y" : "n";
        \\
    );
}

test "d.ts: mapped types keep their modifiers and key remapping" {
    try expectEmitUnchanged(
        \\export type M<T> = {
        \\    readonly [K in keyof T]?: T[K];
        \\};
        \\export type Strip<T> = {
        \\    -readonly [K in keyof T]-?: T[K];
        \\};
        \\export type Add<T> = {
        \\    +readonly [K in keyof T]+?: T[K];
        \\};
        \\export type Getters<T> = {
        \\    [K in keyof T as `get${Capitalize<string & K>}`]: () => T[K];
        \\};
        \\export type Outer = {
        \\    [K in "a" | "b"]: {
        \\        [J in "c"]: K;
        \\    };
        \\};
        \\
    );
}

test "d.ts: template literal types are printed" {
    try expectEmitUnchanged(
        \\export type T1 = `a${string}`;
        \\export type T2 = `plain`;
        \\export type T3<A extends string> = `x${`y${A}`}z`;
        \\export type T4 = `a\n\`${number}\${`;
        \\
    );
}

test "d.ts: type predicates are printed" {
    try expectEmitUnchanged(
        \\export declare function isS(x: unknown): x is string;
        \\export declare function assertS(x: unknown): asserts x is string;
        \\export declare function assertAny(x: unknown): asserts x;
        \\export declare class C {
        \\    isC(): this is C;
        \\    assertC(): asserts this;
        \\}
        \\export type Guard = (x: unknown) => x is string;
        \\
    );
}

test "d.ts: infer types are printed" {
    try expectEmitUnchanged(
        \\export type Item<T> = T extends (infer U)[] ? U : never;
        \\export type Call<T> = T extends (...args: infer A) => infer R ? [A, R] : never;
        \\export type Head<T> = T extends [infer H extends string, ...infer R] ? H : never;
        \\export type Split<S extends string> = S extends `${infer H}.${infer R}` ? [H, ...Split<R>] : [S];
        \\export type Ctor<T> = T extends abstract new (...args: infer P) => any ? P : never;
        \\
    );
}

test "d.ts: readonly types and tuple elements are printed" {
    try expectEmitUnchanged(
        \\export type R = readonly string[];
        \\export type Named = readonly [a: string, b?: number, ...c: boolean[]];
        \\export type Plain = [string, number?, ...boolean[]];
        \\export type Lines = [
        \\    a: string,
        \\    b: number
        \\];
        \\
    );
}

test "d.ts: literal types keep their spelling" {
    try expectEmitUnchanged(
        \\export type Text = 'single' | "q\"q" | 'a\nb';
        \\export type Num = -1 | 0x10 | 1e3 | 1_000;
        \\export type Big = 1n | -1n | 0x10n;
        \\
    );
    const out = try emitTestSource("export type Big = 0b11n | 1_0n | -0o7n;\n");
    defer T.allocator.free(out);
    try T.expectEqualStrings("export type Big = 3n | 10n | -7n;\n", out);
}

test "d.ts: unique symbol and typeof type arguments are printed" {
    try expectEmitUnchanged(
        \\export declare const tag: unique symbol;
        \\export declare function make<T>(x: T): T;
        \\export type Made = ReturnType<typeof make<string>>;
        \\
    );
}

test "d.ts: class fields keep the type guard of a function initializer" {
    const out = try emitTestTyped("export class W { f = (x: unknown): x is string => typeof x === 'string'; }");
    defer T.allocator.free(out);
    try T.expectEqualStrings("export declare class W {\n  f: (x: unknown) => x is string;\n}\n", out);
}

test "d.ts: interface and object type members keep their declared form" {
    try expectEmitUnchanged(
        \\export interface I<U> {
        \\    (x: number): string;
        \\    new <T extends string>(x?: T): I<T>;
        \\    "a-b": number;
        \\    readonly 'single'?: string;
        \\    0x10: number;
        \\    [Symbol.iterator](): any;
        \\    readonly [Symbol.toStringTag]: string;
        \\    m?<T>(x: T, ...rest: U[]): T;
        \\    prop: (x: number) => void;
        \\    get g(): number;
        \\    set g(value: number);
        \\    get "q-g"(): string;
        \\    get: number;
        \\}
        \\export type O = {
        \\    (): void;
        \\    "x y"(): void;
        \\    get g(): number;
        \\};
        \\
    );
    const out = try emitTestSource("export interface I { noType; m(x, ...y); get g(); set g(v); }\n");
    defer T.allocator.free(out);
    try T.expectEqualStrings(
        \\export interface I {
        \\    noType: any;
        \\    m(x: any, ...y: any[]): any;
        \\    get g(): any;
        \\    set g(v: any);
        \\}
        \\
    , out);
}

test "d.ts: class members keep quoted and computed names" {
    try expectEmitUnchanged(
        \\export declare class C {
        \\    "a-b": number;
        \\    "m-q"(): void;
        \\    static [Symbol.hasInstance]?<T>(x: T): boolean;
        \\    readonly [Symbol.toStringTag]: string;
        \\    get "g-q"(): string;
        \\}
        \\
    );
    try expectInferred(
        \\export const key: unique symbol = Symbol();
        \\export class D { [key] = 2; [key + ""] = 1; }
        \\
    ,
        \\export declare const key: unique symbol;
        \\export declare class D {
        \\    [key]: number;
        \\}
        \\
    );
}

test "d.ts: destructured parameters keep their pattern" {
    try expectEmitUnchanged(
        \\export type F = (this: Date, { a, b: x, "q-r": y, ...rest }: Options, [c, , { d }]?: any, ...[e]: any) => void;
        \\
    );
    const out = try emitTestSource("export declare const k: \"kk\";\nexport function f({ a = 1, b: { c = 2 }, [k]: v }: P = {}): void {}\n");
    defer T.allocator.free(out);
    try T.expectEqualStrings("export declare const k: \"kk\";\nexport declare function f({ a, b: { c }, [k]: v }?: P): void;\n", out);
}

test "d.ts: abstract class properties stay abstract" {
    try expectEmitUnchanged(
        \\export declare abstract class C {
        \\    abstract x: number;
        \\    protected abstract readonly y?: string;
        \\    abstract [Symbol.toStringTag]: string;
        \\}
        \\
    );
}

fn expectInferred(src: []const u8, expected: []const u8) !void {
    const s = try newSetup(src);
    defer destroySetup(s);
    var ti = try ts_checker.Interner.init(T.allocator);
    defer ti.deinit();
    var engine = try ts_checker.Engine.init(T.allocator, &ti);
    defer engine.deinit();
    var checker = ts_checker.Checker.init(T.allocator, &s.hir, &ti, &s.sint, &engine);
    defer checker.deinit();
    try checker.checkSourceFile(s.root);
    var checked: ts_checker.CheckedTypes = .{};
    defer checked.deinit(T.allocator);
    try checker.takeCheckedTypes(&checked);
    var em = Emitter.initWithTypes(T.allocator, &s.hir, &s.sint, &ti, .{
        .indent = "    ",
        .multiline_object_types = true,
        .checked_types = &checked,
    });
    defer em.deinit();
    em.setSource(src);
    try em.emitSourceFile(s.root);
    try T.expectEqualStrings(expected, em.out.items);
}

test "d.ts: inferred functions keep type parameters and parameter names" {
    try expectInferred(
        \\export const o = {
        \\    f<T extends string>(x: T, y?: number, ...z: T[]): T { return x; },
        \\    "a-b"({ p }: { p: number }, q = 1) { return p; },
        \\    g: <U>(x: U) => x,
        \\    is(x: unknown): x is string { return true; },
        \\};
        \\export function make() { return <T>(x: T) => x; }
        \\export function local() {
        \\    type Hidden = string;
        \\    return { m(x: Hidden) {}, g<T extends Hidden>(x: T) {} };
        \\}
        \\
    ,
        \\export declare const o: {
        \\    f<T extends string>(x: T, y?: number, ...z: T[]): T;
        \\    "a-b"({ p }: {
        \\        p: number;
        \\    }, q?: number): number;
        \\    g: <U>(x: U) => U;
        \\    is(x: unknown): x is string;
        \\};
        \\export declare function make(): <T>(x: T) => T;
        \\export declare function local(): {
        \\    m(x: string): void;
        \\    g<T extends string>(x: T): void;
        \\};
        \\
    );
}

test "d.ts: inferred promises print as Promise" {
    try expectInferred(
        \\export const a = async () => 1;
        \\export const o = { async m(x: string) { return [x]; } };
        \\
    ,
        \\export declare const a: () => Promise<number>;
        \\export declare const o: {
        \\    m(x: string): Promise<string[]>;
        \\};
        \\
    );
}

test "d.ts: classes keep accessors and hide private names and constructors" {
    try expectInferred(
        \\export class A {
        \\    #p = 1;
        \\    #q() { return this.#p; }
        \\    accessor acc = 1;
        \\    static accessor sacc: string = "";
        \\    private accessor pacc = 1;
        \\    private constructor(x: number) { this.#q(); }
        \\    private get g() { return 1; }
        \\    private set g(v) {}
        \\    private o(): void;
        \\    private o(x: number): void;
        \\    private o(x?: number) {}
        \\}
        \\export class B { protected constructor(public x: number, private y?: string) {} }
        \\export class C { constructor(x: number); constructor(x: string); constructor(x: any) {} }
        \\
    ,
        \\export declare class A {
        \\    #private;
        \\    accessor acc: number;
        \\    static accessor sacc: string;
        \\    private accessor pacc;
        \\    private constructor();
        \\    private get g();
        \\    private set g(value);
        \\    private o;
        \\}
        \\export declare class B {
        \\    x: number;
        \\    private y?;
        \\    protected constructor(x: number, y?: string | undefined);
        \\}
        \\export declare class C {
        \\    constructor(x: number);
        \\    constructor(x: string);
        \\}
        \\
    );
}

test "d.ts: a default before a required parameter is not optional" {
    try expectInferred(
        \\export function d(a = 1, b: string, c = 2) {}
        \\export function h(a: string | null = null, b: string) {}
        \\export function g(a: string | undefined = "", b: string) {}
        \\export function r(a = 1, ...b: string[]) {}
        \\export const f = (a: () => void = () => {}, b: number) => b;
        \\export const o = { m(a = 1, b: string) {} };
        \\
    ,
        \\export declare function d(a: number | undefined, b: string, c?: number): void;
        \\export declare function h(a: string | null | undefined, b: string): void;
        \\export declare function g(a: string | undefined, b: string): void;
        \\export declare function r(a?: number, ...b: string[]): void;
        \\export declare const f: (a: (() => void) | undefined, b: number) => number;
        \\export declare const o: {
        \\    m(a: number | undefined, b: string): void;
        \\};
        \\
    );
}

test "d.ts: inferred types print by name with their type arguments" {
    try expectInferred(
        \\export const m = new Map<string, Set<number>>();
        \\export const dt = new Date();
        \\export function* gen() { yield 1; }
        \\export interface Box<T> { v: T }
        \\export function boxes(x: Box<number>[]) { return { x, y: x[0] }; }
        \\class Gen<T> { v!: T; }
        \\export function mk() { return new Gen<string>(); }
        \\export namespace N {
        \\    export interface In<T> { b: T }
        \\    export function f(x: In<string>) { return x; }
        \\}
        \\export function outer(x: N.In<string>) { return x; }
        \\
    ,
        \\export declare const m: Map<string, Set<number>>;
        \\export declare const dt: Date;
        \\export declare function gen(): Generator<number, void, unknown>;
        \\export interface Box<T> {
        \\    v: T;
        \\}
        \\export declare function boxes(x: Box<number>[]): {
        \\    x: Box<number>[];
        \\    y: Box<number>;
        \\};
        \\declare class Gen<T> {
        \\    v: T;
        \\}
        \\export declare function mk(): Gen<string>;
        \\export declare namespace N {
        \\    interface In<T> {
        \\        b: T;
        \\    }
        \\    function f(x: In<string>): In<string>;
        \\}
        \\export declare function outer(x: N.In<string>): N.In<string>;
        \\export {};
        \\
    );
}

test "d.ts: a name that means something else here is not used for an inferred type" {
    try expectInferred(
        \\export interface Map<K, V> { mine: K; other: V }
        \\export function a(x: Map<string, number>) { return x; }
        \\export function local() { class L { x = 1; } return new L(); }
        \\
    ,
        \\export interface Map<K, V> {
        \\    mine: K;
        \\    other: V;
        \\}
        \\export declare function a(x: Map<string, number>): Map<string, number>;
        \\export declare function local(): {
        \\    x: number;
        \\};
        \\
    );
}

test "d.ts: tuples, spreads, getters and function types keep their form" {
    try expectInferred(
        \\export interface P { a: number; b: string }
        \\export function sp(p: P) { return { ...p }; }
        \\export const o = { get r() { return 1; }, get w() { return 1; }, set w(v) {} };
        \\export function tt(x: readonly [number, string], y: [number, ...string[]]) { return { x, y }; }
        \\export const k = {
        \\    f: null! as (x: number, ...y: string[]) => string,
        \\    h: null! as <T>(x?: T) => T,
        \\    c: null! as new (x: string) => P,
        \\};
        \\export function guard() { return (x: unknown): x is string => true; }
        \\
    ,
        \\export interface P {
        \\    a: number;
        \\    b: string;
        \\}
        \\export declare function sp(p: P): {
        \\    a: number;
        \\    b: string;
        \\};
        \\export declare const o: {
        \\    readonly r: number;
        \\    w: number;
        \\};
        \\export declare function tt(x: readonly [number, string], y: [number, ...string[]]): {
        \\    x: readonly [number, string];
        \\    y: [number, ...string[]];
        \\};
        \\export declare const k: {
        \\    f: (x: number, ...y: string[]) => string;
        \\    h: <T>(x?: T) => T;
        \\    c: new (x: string) => P;
        \\};
        \\export declare function guard(): (x: unknown) => x is string;
        \\
    );
}

test "d.ts: a quoted accessor signature is read by its unquoted name" {
    try expectInferred(
        \\export interface I { get "x-y"(): number; get 'z'(): string }
        \\declare const a: I;
        \\export const v = a["x-y"];
        \\export const w = a.z;
        \\
    ,
        \\export interface I {
        \\    get "x-y"(): number;
        \\    get 'z'(): string;
        \\}
        \\export declare const v: number;
        \\export declare const w: string;
        \\
    );
}

test "d.ts: deeply nested types print in full" {
    try expectInferred(
        \\export const a = { b: { c: { d: { e: { f: { g: { h: { i: { j: 1 } } } } } } } } };
    ,
        \\export declare const a: {
        \\    b: {
        \\        c: {
        \\            d: {
        \\                e: {
        \\                    f: {
        \\                        g: {
        \\                            h: {
        \\                                i: {
        \\                                    j: number;
        \\                                };
        \\                            };
        \\                        };
        \\                    };
        \\                };
        \\            };
        \\        };
        \\    };
        \\};
        \\
    );
}
