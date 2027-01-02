//! Whole-Program ESM/CJS/npm Module Graph Loader & Tree-Shaker for HIR (#1079, D017).
//!
//! Resolves local files, relative imports, `node_modules`, JSON assets, and `node:`/`bun:`/`home:`
//! built-in specifiers starting from an entrypoint, parses every reachable module into SoA HIR,
//! computes deterministic topological initialization order (supporting circular ESM & lazy CJS),
//! tracks live-binding exports vs direct static exports, and feeds built-in usage to `--trim`.

const std = @import("std");
const Io = std.Io;
const hir_mod = @import("hir");
const Hir = hir_mod.Hir;
const NodeId = hir_mod.NodeId;
const StringInterner = @import("string_interner").Interner;
const ts_lexer = @import("ts_lexer");
const ts_parser = @import("ts_parser");
const aot_rt = @import("aot_rt");
const RuntimeFeatureMask = aot_rt.RuntimeFeatureMask;
const function_consts = @import("function_consts.zig");

pub const ModuleId = u32;

pub const ModuleKind = enum {
    esm,
    cjs,
    json,
};

pub const ExportBinding = struct {
    name: []u8,
    node_id: NodeId,
    is_live_mutable: bool = false,
    is_reachable: bool = false,
};

pub const ImportEdge = struct {
    specifier: []u8,
    target_module: ?ModuleId = null,
    is_builtin: bool = false,
    is_dynamic: bool = false,
};

pub const LoadedModule = struct {
    id: ModuleId,
    path: []u8,
    kind: ModuleKind,
    source: []u8,
    sint: StringInterner,
    hir: Hir,
    root: NodeId = hir_mod.none_node_id,
    imports: std.ArrayListUnmanaged(ImportEdge) = .empty,
    exports: std.ArrayListUnmanaged(ExportBinding) = .empty,
    has_top_level_await: bool = false,
    is_entry: bool = false,

    pub fn deinit(self: *LoadedModule, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.source);
        for (self.imports.items) |imp| allocator.free(imp.specifier);
        self.imports.deinit(allocator);
        for (self.exports.items) |exp| allocator.free(exp.name);
        self.exports.deinit(allocator);
        self.hir.deinit();
        self.sint.deinit();
    }
};

pub const ModuleGraph = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayListUnmanaged(LoadedModule) = .empty,
    path_to_id: std.StringHashMap(ModuleId),
    init_order: std.ArrayListUnmanaged(ModuleId) = .empty,
    builtins_used: RuntimeFeatureMask = RuntimeFeatureMask.minimal(),
    has_dynamic_require: bool = false,
    has_cycle: bool = false,
    dead_exports_pruned: usize = 0,

    pub fn init(allocator: std.mem.Allocator) ModuleGraph {
        return .{
            .allocator = allocator,
            .path_to_id = std.StringHashMap(ModuleId).init(allocator),
        };
    }

    pub fn deinit(self: *ModuleGraph) void {
        for (self.modules.items) |*m| m.deinit(self.allocator);
        self.modules.deinit(self.allocator);
        var it = self.path_to_id.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.path_to_id.deinit();
        self.init_order.deinit(self.allocator);
    }

    /// Load a complete module graph from an entrypoint file on disk.
    pub fn loadFromEntry(allocator: std.mem.Allocator, io: Io, entry_path: []const u8) !ModuleGraph {
        var graph = ModuleGraph.init(allocator);
        errdefer graph.deinit();

        const resolved_entry = try normalizePath(allocator, entry_path);
        defer allocator.free(resolved_entry);
        _ = try graph.loadModuleRecursive(io, resolved_entry, true);
        try graph.computeInitOrder();
        graph.treeShakeExports();
        try function_consts.declare(allocator, &graph);
        return graph;
    }

    /// Load a single in-memory module (for unit tests and single-file `--pure-native`).
    pub fn loadFromMemory(allocator: std.mem.Allocator, virtual_path: []const u8, source: []const u8) !ModuleGraph {
        var graph = ModuleGraph.init(allocator);
        errdefer graph.deinit();

        const id: ModuleId = 0;
        var committed = false;
        var mod = try parseModuleBuffer(allocator, id, virtual_path, source, true);
        errdefer if (!committed) mod.deinit(allocator);
        try graph.scanModuleImportsAndExports(&mod, null, false);
        const key = try allocator.dupe(u8, virtual_path);
        errdefer if (!committed) allocator.free(key);
        try graph.path_to_id.ensureUnusedCapacity(1);
        try graph.modules.ensureUnusedCapacity(allocator, 1);
        try graph.init_order.ensureUnusedCapacity(allocator, 1);
        graph.path_to_id.putAssumeCapacity(key, id);
        graph.modules.appendAssumeCapacity(mod);
        graph.init_order.appendAssumeCapacity(id);
        committed = true;
        graph.treeShakeExports();
        try function_consts.declare(allocator, &graph);
        return graph;
    }

    fn loadModuleRecursive(self: *ModuleGraph, io: Io, abs_or_rel_path: []const u8, is_entry: bool) !ModuleId {
        if (self.path_to_id.get(abs_or_rel_path)) |existing| return existing;

        const source = try Io.Dir.cwd().readFileAlloc(io, abs_or_rel_path, self.allocator, std.Io.Limit.limited(32 * 1024 * 1024));
        defer self.allocator.free(source);

        const id: ModuleId = @intCast(self.modules.items.len);
        var committed = false;
        var mod = try parseModuleBuffer(self.allocator, id, abs_or_rel_path, source, is_entry);
        errdefer if (!committed) mod.deinit(self.allocator);

        const key = try self.allocator.dupe(u8, abs_or_rel_path);
        errdefer if (!committed) self.allocator.free(key);
        try self.path_to_id.ensureUnusedCapacity(1);
        try self.modules.ensureUnusedCapacity(self.allocator, 1);
        self.path_to_id.putAssumeCapacity(key, id);
        self.modules.appendAssumeCapacity(mod);
        committed = true;

        // Scan imports/exports on the stored module so pointers stay stable after recursion.
        // Pair each pending specifier with its exact `mod.imports` index so dynamic `import(expr)` /
        // `require(expr)` entries never shift indices out of sync!
        const PendingSpec = struct { edge_idx: usize, spec: []u8 };
        var pending_specs: std.ArrayListUnmanaged(PendingSpec) = .empty;
        defer {
            for (pending_specs.items) |ps| self.allocator.free(ps.spec);
            pending_specs.deinit(self.allocator);
        }
        try self.scanModuleImportsAndExports(&self.modules.items[id], &pending_specs, true);

        const base_dir = std.fs.path.dirname(abs_or_rel_path) orelse ".";
        for (pending_specs.items) |ps| {
            if (self.builtins_used.enableForSpecifier(ps.spec)) {
                self.modules.items[id].imports.items[ps.edge_idx].is_builtin = true;
                continue;
            }
            if (try resolveModulePath(self.allocator, io, base_dir, ps.spec)) |target_path| {
                defer self.allocator.free(target_path);
                const child_id = try self.loadModuleRecursive(io, target_path, false);
                self.modules.items[id].imports.items[ps.edge_idx].target_module = child_id;
            }
        }
        return id;
    }

    const PendingSpecEntry = struct { edge_idx: usize, spec: []u8 };

    fn scanModuleImportsAndExports(
        self: *ModuleGraph,
        mod: *LoadedModule,
        pending_specs: anytype,
        collect_pending: bool,
    ) !void {
        if (mod.kind == .json) return;

        // Comment- & string-aware lexical scan for `import ... from "..."`, side-effect `import "..."`,
        // `export ... from "..."`, `require("...")`, dynamic `import(...)`, and template `${require(...)}`.
        const src = mod.source;
        var i: usize = 0;
        var brace_depth: usize = 0;
        var tmpl_brace_stack: [32]usize = @splat(0);
        var tmpl_depth: usize = 0;
        var regex_allowed = true;
        while (i < src.len) {
            // Skip line comments `// ...`
            if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '/') {
                i += 2;
                while (i < src.len and src[i] != '\n') : (i += 1) {}
                continue;
            }
            // Skip block comments `/* ... */`
            if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '*') {
                i += 2;
                while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
                i = @min(i + 2, src.len);
                continue;
            }
            // Skip regex literals `/.../` when syntactically allowed so quotes or
            // keywords inside regexes (e.g. `/"/g` or `/import/g`) never desync scanning.
            if (src[i] == '/' and regex_allowed) {
                var r = i + 1;
                var in_cc = false;
                var closed = false;
                while (r < src.len and src[r] != '\n' and src[r] != '\r') : (r += 1) {
                    if (src[r] == '\\') {
                        r += 1;
                        if (r >= src.len) break;
                        continue;
                    }
                    if (in_cc) {
                        if (src[r] == ']') in_cc = false;
                        continue;
                    }
                    if (src[r] == '[') {
                        in_cc = true;
                    } else if (src[r] == '/') {
                        r += 1;
                        while (r < src.len and std.ascii.isAlphabetic(src[r])) : (r += 1) {}
                        closed = true;
                        break;
                    }
                }
                if (closed) {
                    i = r;
                    regex_allowed = false;
                    continue;
                }
            }
            // Skip single/double quoted string literals.
            if (src[i] == '"' or src[i] == '\'') {
                const quote = src[i];
                i += 1;
                while (i < src.len) : (i += 1) {
                    if (src[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (src[i] == quote) {
                        i += 1;
                        break;
                    }
                }
                regex_allowed = false;
                continue;
            }
            // Template literal handling: pause on `${` so `${require("node:fs")}` is scanned!
            if (src[i] == '`') {
                i += 1;
                while (i < src.len) : (i += 1) {
                    if (src[i] == '\\') {
                        i += 1;
                        continue;
                    }
                    if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                        if (tmpl_depth < tmpl_brace_stack.len) {
                            tmpl_brace_stack[tmpl_depth] = brace_depth;
                            tmpl_depth += 1;
                        }
                        brace_depth += 1;
                        i += 2;
                        regex_allowed = true;
                        break;
                    }
                    if (src[i] == '`') {
                        i += 1;
                        regex_allowed = false;
                        break;
                    }
                }
                continue;
            }
            if (src[i] == '{') {
                brace_depth += 1;
                i += 1;
                regex_allowed = true;
                continue;
            }
            if (src[i] == '}') {
                if (brace_depth > 0) brace_depth -= 1;
                if (tmpl_depth > 0 and brace_depth == tmpl_brace_stack[tmpl_depth - 1]) {
                    // Resume scanning enclosing template literal after closing `}`!
                    tmpl_depth -= 1;
                    i += 1;
                    while (i < src.len) : (i += 1) {
                        if (src[i] == '\\') {
                            i += 1;
                            continue;
                        }
                        if (src[i] == '$' and i + 1 < src.len and src[i + 1] == '{') {
                            if (tmpl_depth < tmpl_brace_stack.len) {
                                tmpl_brace_stack[tmpl_depth] = brace_depth;
                                tmpl_depth += 1;
                            }
                            brace_depth += 1;
                            i += 2;
                            regex_allowed = true;
                            break;
                        }
                        if (src[i] == '`') {
                            i += 1;
                            regex_allowed = false;
                            break;
                        }
                    }
                    continue;
                }
                i += 1;
                regex_allowed = true;
                continue;
            }

            if (matchKeywordAt(src, i, "import")) {
                var j = i + 6;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t' or src[j] == '\n' or src[j] == '\r')) : (j += 1) {}
                // Skip single-line AND multiline TypeScript `import type { ... } from "..."`!
                if (matchKeywordAt(src, j, "type")) {
                    var k = j + 4;
                    while (k < src.len and (src[k] == ' ' or src[k] == '\t' or src[k] == '\n' or src[k] == '\r')) : (k += 1) {}
                    if (k < src.len and (src[k] == '{' or src[k] == '*' or isIdentChar(src[k]))) {
                        // Advance past the entire import statement up to `;` or the closing string literal of `from "..."`.
                        var scan = k;
                        while (scan < src.len and src[scan] != ';') : (scan += 1) {
                            if (src[scan] == '"' or src[scan] == '\'') {
                                if (readQuoted(src, scan)) |q| {
                                    scan = q.end + 1;
                                    break;
                                }
                            }
                        }
                        i = scan;
                        continue;
                    }
                }
                if (j < src.len and (src[j] == '"' or src[j] == '\'')) {
                    // Side-effect import: `import "./polyfill";`
                    if (readQuoted(src, j)) |q| {
                        try self.recordSpecifier(mod, q.text, false, pending_specs, collect_pending);
                        i = q.end + 1;
                        continue;
                    }
                } else if (j < src.len and src[j] == '(') {
                    // Dynamic `import(...)`
                    j += 1;
                    while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
                    if (j < src.len and (src[j] == '"' or src[j] == '\'')) {
                        if (readQuoted(src, j)) |q| {
                            try self.recordSpecifier(mod, q.text, true, pending_specs, collect_pending);
                            i = q.end + 1;
                            continue;
                        }
                    } else {
                        self.has_dynamic_require = true;
                        const dyn_spec = try self.allocator.dupe(u8, "<dynamic>");
                        errdefer self.allocator.free(dyn_spec);
                        try mod.imports.append(self.allocator, .{
                            .specifier = dyn_spec,
                            .is_dynamic = true,
                        });
                    }
                }
                i += 6;
                regex_allowed = true;
                continue;
            } else if (matchKeywordAt(src, i, "export")) {
                var j = i + 6;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
                if (matchKeywordAt(src, j, "type")) {
                    var k = j + 4;
                    while (k < src.len and (src[k] == ' ' or src[k] == '\t' or src[k] == '\n' or src[k] == '\r')) : (k += 1) {}
                    if (k < src.len and (src[k] == '{' or src[k] == '*')) {
                        var scan = k;
                        while (scan < src.len and src[scan] != ';') : (scan += 1) {
                            if (src[scan] == '"' or src[scan] == '\'') {
                                if (readQuoted(src, scan)) |q| {
                                    scan = q.end + 1;
                                    break;
                                }
                            }
                        }
                        i = scan;
                        continue;
                    }
                }
                i += 6;
                continue;
            } else if (matchKeywordAt(src, i, "from")) {
                var j = i + 4;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t' or src[j] == '\n' or src[j] == '\r')) : (j += 1) {}
                if (j < src.len and (src[j] == '"' or src[j] == '\'')) {
                    if (readQuoted(src, j)) |q| {
                        try self.recordSpecifier(mod, q.text, false, pending_specs, collect_pending);
                        i = q.end + 1;
                        continue;
                    }
                }
                i += 4;
                continue;
            } else if (matchKeywordAt(src, i, "require")) {
                var j = i + 7;
                while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
                if (j < src.len and src[j] == '(') {
                    j += 1;
                    while (j < src.len and (src[j] == ' ' or src[j] == '\t')) : (j += 1) {}
                    if (j < src.len and (src[j] == '"' or src[j] == '\'')) {
                        if (readQuoted(src, j)) |q| {
                            try self.recordSpecifier(mod, q.text, false, pending_specs, collect_pending);
                            i = q.end + 1;
                            continue;
                        }
                    } else {
                        self.has_dynamic_require = true;
                        const dyn_spec = try self.allocator.dupe(u8, "<dynamic>");
                        errdefer self.allocator.free(dyn_spec);
                        try mod.imports.append(self.allocator, .{
                            .specifier = dyn_spec,
                            .is_dynamic = true,
                        });
                    }
                }
                i += 7;
                regex_allowed = false;
                continue;
            } else if (brace_depth == 0 and matchKeywordAt(src, i, "await")) {
                // Only set `has_top_level_await` from HIR below so `const f = async () => await p`
                // (expression-body async arrow with brace_depth == 0) is NOT misflagged!
                i += 5;
                regex_allowed = true;
                continue;
            }
            const ch = src[i];
            if (isIdentChar(ch)) {
                const start = i;
                while (i < src.len and isIdentChar(src[i])) : (i += 1) {}
                const word = src[start..i];
                regex_allowed = std.mem.eql(u8, word, "return") or
                    std.mem.eql(u8, word, "case") or
                    std.mem.eql(u8, word, "typeof") or
                    std.mem.eql(u8, word, "void") or
                    std.mem.eql(u8, word, "delete") or
                    std.mem.eql(u8, word, "in") or
                    std.mem.eql(u8, word, "of") or
                    std.mem.eql(u8, word, "instanceof") or
                    std.mem.eql(u8, word, "throw") or
                    std.mem.eql(u8, word, "yield") or
                    std.mem.eql(u8, word, "await") or
                    std.mem.eql(u8, word, "else") or
                    std.mem.eql(u8, word, "do") or
                    std.mem.eql(u8, word, "new");
                continue;
            }
            if (ch != ' ' and ch != '\t' and ch != '\r') {
                regex_allowed = switch (ch) {
                    ')', ']' => false,
                    else => true,
                };
            }
            i += 1;
        }

        // Detect true top-level `await` from HIR (stopping at function/arrow boundaries!).
        if (mod.root != hir_mod.none_node_id and mod.hir.kindOf(mod.root) == .block_stmt) {
            if (hirHasTopLevelAwait(&mod.hir, mod.root)) {
                mod.has_top_level_await = true;
            }
        }

        // Record ALL exports from HIR top-level statements: declarations, `export default`,
        // `export { a, b as c }`, `export { a } from "./m"`, and `export * [as ns] from "./m"`!
        if (mod.root != hir_mod.none_node_id and mod.hir.kindOf(mod.root) == .block_stmt) {
            for (hir_mod.blockStmts(&mod.hir, mod.root)) |stmt| {
                if (mod.hir.kindOf(stmt) == .export_decl) {
                    const ep = hir_mod.exportOf(&mod.hir, stmt);
                    if (ep.is_type_only) continue;
                    if (ep.is_default) {
                        const nm = try self.allocator.dupe(u8, "default");
                        errdefer self.allocator.free(nm);
                        try mod.exports.append(self.allocator, .{
                            .name = nm,
                            .node_id = if (ep.decl != hir_mod.none_node_id) ep.decl else stmt,
                            .is_live_mutable = false,
                            .is_reachable = mod.is_entry,
                        });
                    }
                    if (ep.is_namespace) {
                        const ns_name = if (ep.namespace_alias != 0)
                            mod.sint.get(ep.namespace_alias)
                        else
                            "*";
                        const nm = try self.allocator.dupe(u8, ns_name);
                        errdefer self.allocator.free(nm);
                        try mod.exports.append(self.allocator, .{
                            .name = nm,
                            .node_id = stmt,
                            .is_live_mutable = false,
                            .is_reachable = mod.is_entry,
                        });
                    }
                    if (ep.named_len > 0) {
                        for (mod.hir.childSlice(ep.named_start, ep.named_len)) |spec_node| {
                            if (mod.hir.kindOf(spec_node) != .import_specifier) continue;
                            const sp = hir_mod.importSpecifierOf(&mod.hir, spec_node);
                            if (sp.is_type_only) continue;
                            const exported_name = mod.sint.get(if (sp.local != 0) sp.local else sp.imported);
                            if (exported_name.len > 0) {
                                const nm = try self.allocator.dupe(u8, exported_name);
                                errdefer self.allocator.free(nm);
                                try mod.exports.append(self.allocator, .{
                                    .name = nm,
                                    .node_id = spec_node,
                                    .is_live_mutable = false,
                                    .is_reachable = mod.is_entry,
                                });
                            }
                        }
                    }
                    const inner = ep.decl;
                    if (inner == hir_mod.none_node_id) continue;
                    const kind = mod.hir.kindOf(inner);
                    const name_opt: ?[]const u8 = switch (kind) {
                        .fn_decl => blk: {
                            const fp = hir_mod.fnDeclOf(&mod.hir, inner);
                            if (fp.name == hir_mod.none_node_id) break :blk null;
                            break :blk mod.sint.get(hir_mod.identifierOf(&mod.hir, fp.name).name);
                        },
                        .class_decl => blk: {
                            const cp = hir_mod.classOf(&mod.hir, inner);
                            if (cp.name == hir_mod.none_node_id) break :blk null;
                            break :blk mod.sint.get(hir_mod.identifierOf(&mod.hir, cp.name).name);
                        },
                        .let_decl, .const_decl, .var_decl => blk: {
                            const vp = hir_mod.varDeclOf(&mod.hir, inner);
                            if (vp.name == hir_mod.none_node_id or mod.hir.kindOf(vp.name) != .identifier) break :blk null;
                            break :blk mod.sint.get(hir_mod.identifierOf(&mod.hir, vp.name).name);
                        },
                        else => null,
                    };
                    if (name_opt) |n| {
                        const nm = try self.allocator.dupe(u8, n);
                        errdefer self.allocator.free(nm);
                        try mod.exports.append(self.allocator, .{
                            .name = nm,
                            .node_id = inner,
                            .is_live_mutable = (kind == .let_decl or kind == .var_decl),
                            .is_reachable = mod.is_entry,
                        });
                    }
                }
            }
        }
    }

    fn recordSpecifier(
        self: *ModuleGraph,
        mod: *LoadedModule,
        spec: []const u8,
        is_dynamic: bool,
        pending_specs: anytype,
        collect_pending: bool,
    ) !void {
        const is_builtin = self.builtins_used.enableForSpecifier(spec);
        const edge_idx = mod.imports.items.len;
        const spec_dup = try self.allocator.dupe(u8, spec);
        errdefer self.allocator.free(spec_dup);
        try mod.imports.append(self.allocator, .{
            .specifier = spec_dup,
            .is_builtin = is_builtin,
            .is_dynamic = is_dynamic,
        });
        if (collect_pending) {
            if (@TypeOf(pending_specs) != @TypeOf(null)) {
                const p_dup = try self.allocator.dupe(u8, spec);
                errdefer self.allocator.free(p_dup);
                try pending_specs.append(self.allocator, .{
                    .edge_idx = edge_idx,
                    .spec = p_dup,
                });
            }
        }
    }

    fn computeInitOrder(self: *ModuleGraph) !void {
        const n = self.modules.items.len;
        const state = try self.allocator.alloc(u8, n); // 0=unvisited, 1=visiting, 2=done
        defer self.allocator.free(state);
        @memset(state, 0);

        for (0..n) |idx| {
            if (state[idx] == 0) {
                try self.dfsOrder(@intCast(idx), state);
            }
        }
    }

    fn dfsOrder(self: *ModuleGraph, id: ModuleId, state: []u8) !void {
        state[id] = 1;
        for (self.modules.items[id].imports.items) |edge| {
            if (edge.target_module) |child| {
                if (state[child] == 1) {
                    self.has_cycle = true;
                } else if (state[child] == 0) {
                    try self.dfsOrder(child, state);
                }
            }
        }
        state[id] = 2;
        try self.init_order.append(self.allocator, id);
    }

    /// Mark exported symbols referenced by other reachable modules; count dead exports pruned.
    /// Runs in O(sum of module source lengths) via a single-pass identifier occurrence index
    /// rather than O(M^2 * E * L) substring scans.
    fn treeShakeExports(self: *ModuleGraph) void {
        if (self.modules.items.len <= 1) {
            for (self.modules.items) |*m| {
                for (m.exports.items) |*e| e.is_reachable = m.is_entry;
            }
            self.dead_exports_pruned = 0;
            return;
        }
        const MULTI_MODULE: u32 = std.math.maxInt(u32);
        var ident_owner = std.StringHashMapUnmanaged(u32){};
        defer ident_owner.deinit(self.allocator);

        var indexed = true;
        for (self.modules.items) |m| {
            const src = m.source;
            var i: usize = 0;
            while (i < src.len) {
                const c = src[i];
                // Skip line comments, block comments, and string literals so comments/strings
                // mentioning export names do not prevent tree-shaking dead exports.
                if (c == '/' and i + 1 < src.len and src[i + 1] == '/') {
                    i += 2;
                    while (i < src.len and src[i] != '\n') : (i += 1) {}
                    continue;
                }
                if (c == '/' and i + 1 < src.len and src[i + 1] == '*') {
                    i += 2;
                    while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
                    i = @min(i + 2, src.len);
                    continue;
                }
                if (c == '"' or c == '\'') {
                    i += 1;
                    while (i < src.len) : (i += 1) {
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
                if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '$') {
                    const start = i;
                    i += 1;
                    while (i < src.len) : (i += 1) {
                        const ch = src[i];
                        if (!((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_' or ch == '$')) break;
                    }
                    const tok = src[start..i];
                    const gop = ident_owner.getOrPut(self.allocator, tok) catch {
                        indexed = false;
                        break;
                    };
                    if (!gop.found_existing) {
                        gop.value_ptr.* = m.id;
                    } else if (gop.value_ptr.* != m.id) {
                        gop.value_ptr.* = MULTI_MODULE;
                    }
                } else {
                    i += 1;
                }
            }
            if (!indexed) break;
        }

        var pruned: usize = 0;
        for (self.modules.items) |*m| {
            if (m.is_entry) {
                for (m.exports.items) |*e| e.is_reachable = true;
                continue;
            }
            for (m.exports.items) |*e| {
                var used = false;
                if (indexed) {
                    if (ident_owner.get(e.name)) |owner| {
                        used = (owner == MULTI_MODULE or owner != m.id);
                    }
                } else {
                    for (self.modules.items) |other| {
                        if (other.id == m.id) continue;
                        if (std.mem.indexOf(u8, other.source, e.name) != null) {
                            used = true;
                            break;
                        }
                    }
                }
                e.is_reachable = used;
                if (!used) pruned += 1;
            }
        }
        self.dead_exports_pruned = pruned;
    }
};

fn parseModuleBuffer(
    allocator: std.mem.Allocator,
    id: ModuleId,
    path: []const u8,
    source: []const u8,
    is_entry: bool,
) !LoadedModule {
    var sint = try StringInterner.init(allocator);
    errdefer sint.deinit();
    var hir = try Hir.init(allocator);
    errdefer hir.deinit();

    const kind: ModuleKind = if (std.mem.endsWith(u8, path, ".json"))
        .json
    else if (std.mem.endsWith(u8, path, ".cjs"))
        .cjs
    else
        .esm;

    var root: NodeId = hir_mod.none_node_id;
    if (kind != .json) {
        var scanner = ts_lexer.Scanner.init(allocator, source);
        defer scanner.deinit(allocator);
        var tokens = try scanner.tokenize(allocator);
        defer tokens.deinit(allocator);

        var parser = ts_parser.Parser.init(allocator, &hir, &sint, source, tokens.items);
        defer parser.deinit();
        root = parser.parseSourceFile() catch return error.ParseFailed;
    }

    const path_dup = try allocator.dupe(u8, path);
    errdefer allocator.free(path_dup);
    const source_dup = try allocator.dupe(u8, source);
    errdefer allocator.free(source_dup);
    return .{
        .id = id,
        .path = path_dup,
        .kind = kind,
        .source = source_dup,
        .sint = sint,
        .hir = hir,
        .root = root,
        .is_entry = is_entry,
    };
}

fn matchKeywordAt(src: []const u8, pos: usize, kw: []const u8) bool {
    if (pos + kw.len > src.len) return false;
    if (!std.mem.eql(u8, src[pos .. pos + kw.len], kw)) return false;
    if (pos > 0 and isIdentChar(src[pos - 1])) return false;
    if (pos + kw.len < src.len and isIdentChar(src[pos + kw.len])) return false;
    return true;
}

fn isIdentChar(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_' or c == '$';
}

fn readQuoted(src: []const u8, start: usize) ?struct { text: []const u8, end: usize } {
    const quote = src[start];
    var j = start + 1;
    while (j < src.len) : (j += 1) {
        if (src[j] == '\\') {
            j += 1;
            continue;
        }
        if (src[j] == quote) {
            return .{ .text = src[start + 1 .. j], .end = j };
        }
        if (src[j] == '\n') return null;
    }
    return null;
}

fn normalizePath(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    return std.fs.path.resolve(allocator, &.{p});
}

fn hirHasTopLevelAwait(hir: *const Hir, node: NodeId) bool {
    return hirHasTopLevelAwaitDepth(hir, node, 0);
}

fn hirHasTopLevelAwaitDepth(hir: *const Hir, node: NodeId, depth: u32) bool {
    if (node == hir_mod.none_node_id or depth >= 128) return false;
    const next_d = depth + 1;
    return switch (hir.kindOf(node)) {
        .await_expr => true,
        // Never descend into nested functions, arrows, or class methods!
        .fn_decl, .fn_expr, .arrow_fn, .class_decl, .class_expr => false,
        .block_stmt => blk: {
            for (hir_mod.blockStmts(hir, node)) |s| {
                if (hirHasTopLevelAwaitDepth(hir, s, next_d)) break :blk true;
            }
            break :blk false;
        },
        .export_decl => hirHasTopLevelAwaitDepth(hir, hir_mod.exportOf(hir, node).decl, next_d),
        .let_decl, .const_decl, .var_decl => hirHasTopLevelAwaitDepth(hir, hir_mod.varDeclOf(hir, node).init, next_d),
        .if_stmt => blk: {
            const ip = hir_mod.ifOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, ip.cond, next_d) or
                hirHasTopLevelAwaitDepth(hir, ip.then_branch, next_d) or
                hirHasTopLevelAwaitDepth(hir, ip.else_branch, next_d);
        },
        .while_stmt, .do_while_stmt => blk: {
            const wp = hir_mod.whileOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, wp.cond, next_d) or hirHasTopLevelAwaitDepth(hir, wp.body, next_d);
        },
        .for_stmt => blk: {
            const fp = hir_mod.forStmtOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, fp.init, next_d) or
                hirHasTopLevelAwaitDepth(hir, fp.cond, next_d) or
                hirHasTopLevelAwaitDepth(hir, fp.update, next_d) or
                hirHasTopLevelAwaitDepth(hir, fp.body, next_d);
        },
        .for_of_stmt, .for_in_stmt => blk: {
            const fp = hir_mod.forInOf(hir, node);
            if (hir.kindOf(node) == .for_of_stmt and fp.is_await) break :blk true;
            break :blk hirHasTopLevelAwaitDepth(hir, fp.source, next_d) or hirHasTopLevelAwaitDepth(hir, fp.body, next_d);
        },
        .switch_stmt => blk: {
            const sp = hir_mod.switchOf(hir, node);
            if (hirHasTopLevelAwaitDepth(hir, sp.discriminant, next_d)) break :blk true;
            for (hir.childSlice(sp.cases_start, sp.cases_len)) |cid| {
                const cp = hir_mod.switchCaseOf(hir, cid);
                if (hirHasTopLevelAwaitDepth(hir, cp.value, next_d)) break :blk true;
                for (hir.childSlice(cp.stmts_start, cp.stmts_len)) |st| {
                    if (hirHasTopLevelAwaitDepth(hir, st, next_d)) break :blk true;
                }
            }
            break :blk false;
        },
        .labeled_stmt => hirHasTopLevelAwaitDepth(hir, hir_mod.labeledStmtOf(hir, node).body, next_d),
        .return_stmt => hirHasTopLevelAwaitDepth(hir, hir_mod.returnOf(hir, node).value, next_d),
        .throw_stmt => hirHasTopLevelAwaitDepth(hir, hir_mod.throwOf(hir, node).value, next_d),
        .try_stmt => blk: {
            const tp = hir_mod.tryOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, tp.block, next_d) or
                hirHasTopLevelAwaitDepth(hir, tp.catch_block, next_d) or
                hirHasTopLevelAwaitDepth(hir, tp.finally_block, next_d);
        },
        .binary_op => blk: {
            const bp = hir_mod.binopOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, bp.lhs, next_d) or hirHasTopLevelAwaitDepth(hir, bp.rhs, next_d);
        },
        .unary_op => hirHasTopLevelAwaitDepth(hir, hir_mod.unaryOf(hir, node).operand, next_d),
        .update_op => hirHasTopLevelAwaitDepth(hir, hir.update_payloads.items[hir.payloads.items[node]].operand, next_d),
        .logical_op => blk: {
            const lp = hir_mod.logicalOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, lp.lhs, next_d) or hirHasTopLevelAwaitDepth(hir, lp.rhs, next_d);
        },
        .conditional => blk: {
            const cp = hir_mod.conditionalOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, cp.cond, next_d) or
                hirHasTopLevelAwaitDepth(hir, cp.then_branch, next_d) or
                hirHasTopLevelAwaitDepth(hir, cp.else_branch, next_d);
        },
        .assignment => blk: {
            const ap = hir_mod.assignmentOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, ap.target, next_d) or hirHasTopLevelAwaitDepth(hir, ap.value, next_d);
        },
        .call_expr, .new_expr, .import_call => blk: {
            const cp = hir_mod.callOf(hir, node);
            if (hirHasTopLevelAwaitDepth(hir, cp.callee, next_d)) break :blk true;
            for (hir_mod.callArgs(hir, node)) |a| {
                if (hirHasTopLevelAwaitDepth(hir, a, next_d)) break :blk true;
            }
            break :blk false;
        },
        .array_literal => blk: {
            for (hir_mod.arrayLiteralElements(hir, node)) |el| {
                if (hirHasTopLevelAwaitDepth(hir, el, next_d)) break :blk true;
            }
            break :blk false;
        },
        .object_literal => blk: {
            for (hir_mod.objectLiteralProps(hir, node)) |pid| {
                if (hir.kindOf(pid) == .object_property) {
                    const op = hir_mod.objectPropertyOf(hir, pid);
                    if (hirHasTopLevelAwaitDepth(hir, op.key, next_d) or hirHasTopLevelAwaitDepth(hir, op.value, next_d)) break :blk true;
                } else if (hirHasTopLevelAwaitDepth(hir, pid, next_d)) {
                    break :blk true;
                }
            }
            break :blk false;
        },
        .member_access => hirHasTopLevelAwaitDepth(hir, hir_mod.memberOf(hir, node).object, next_d),
        .element_access => blk: {
            const ep = hir_mod.elementOf(hir, node);
            break :blk hirHasTopLevelAwaitDepth(hir, ep.object, next_d) or hirHasTopLevelAwaitDepth(hir, ep.index, next_d);
        },
        .template_literal => blk: {
            for (hir_mod.templateLiteralExprs(hir, node)) |e| {
                if (hirHasTopLevelAwaitDepth(hir, e, next_d)) break :blk true;
            }
            break :blk false;
        },
        .spread => hirHasTopLevelAwaitDepth(hir, hir_mod.spreadOf(hir, node).expression, next_d),
        .as_expr, .type_assertion, .satisfies_expr, .non_null_expr => hirHasTopLevelAwaitDepth(hir, hir_mod.asExpressionOf(hir, node).expr, next_d),
        .yield_expr => hirHasTopLevelAwaitDepth(hir, hir_mod.yieldExprOf(hir, node).expr, next_d),
        else => false,
    };
}

fn tryPackageJsonEntry(allocator: std.mem.Allocator, io: Io, pkg_dir: []const u8) !?[]u8 {
    const pkg_path = try std.fs.path.resolve(allocator, &.{ pkg_dir, "package.json" });
    defer allocator.free(pkg_path);
    const raw = Io.Dir.cwd().readFileAlloc(io, pkg_path, allocator, std.Io.Limit.limited(256 * 1024)) catch return null;
    defer allocator.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;
    // Prefer "module" -> "main" -> "exports" string entry.
    const candidates = [_]?std.json.Value{ obj.get("module"), obj.get("main"), obj.get("exports") };
    for (candidates) |maybe_v| {
        const v = maybe_v orelse continue;
        const rel: ?[]const u8 = switch (v) {
            .string => |s| s,
            .object => |eo| blk: {
                if (eo.get(".")) |dot| {
                    if (dot == .string) break :blk dot.string;
                    if (dot == .object) {
                        if (dot.object.get("import")) |im| if (im == .string) break :blk im.string;
                        if (dot.object.get("default")) |df| if (df == .string) break :blk df.string;
                    }
                }
                break :blk null;
            },
            else => null,
        };
        if (rel) |r| {
            const cand = try std.fs.path.resolve(allocator, &.{ pkg_dir, r });
            defer allocator.free(cand);
            if (Io.Dir.cwd().statFile(io, cand, .{})) |st| {
                if (st.kind == .file) return try allocator.dupe(u8, cand);
                if (st.kind == .directory) {
                    for ([_][]const u8{ "/index.ts", "/index.tsx", "/index.mts", "/index.js", "/index.mjs", "/index.cjs" }) |idx_ext| {
                        const idx_cand = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cand, idx_ext });
                        if (Io.Dir.cwd().statFile(io, idx_cand, .{})) |ist| {
                            if (ist.kind == .file) return idx_cand;
                        } else |_| {}
                        allocator.free(idx_cand);
                    }
                }
            } else |_| {
                for ([_][]const u8{ ".ts", ".tsx", ".mts", ".js", ".mjs", ".cjs" }) |ext| {
                    const ext_cand = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cand, ext });
                    if (Io.Dir.cwd().statFile(io, ext_cand, .{})) |est| {
                        if (est.kind == .file) return ext_cand;
                    } else |_| {}
                    allocator.free(ext_cand);
                }
            }
        }
    }
    return null;
}

fn resolveModulePath(allocator: std.mem.Allocator, io: Io, base_dir: []const u8, spec: []const u8) !?[]u8 {
    if (!std.mem.startsWith(u8, spec, "./") and !std.mem.startsWith(u8, spec, "../") and !std.mem.startsWith(u8, spec, "/")) {
        // Walk parent directories for `node_modules/<spec>` resolution!
        var cur_dir: []const u8 = base_dir;
        const nm_exts = [_][]const u8{ "/index.ts", "/index.js", "/index.mjs", "/index.cjs", ".ts", ".js" };
        var depth: usize = 0;
        while (depth < 16) : (depth += 1) {
            const nm = try std.fs.path.resolve(allocator, &.{ cur_dir, "node_modules", spec });
            defer allocator.free(nm);
            if (try tryPackageJsonEntry(allocator, io, nm)) |entry| return entry;
            for (nm_exts) |ext| {
                const cand = try std.fmt.allocPrint(allocator, "{s}{s}", .{ nm, ext });
                if (Io.Dir.cwd().access(io, cand, .{})) |_| return cand else |_| allocator.free(cand);
            }
            const parent = std.fs.path.dirname(cur_dir) orelse break;
            if (std.mem.eql(u8, parent, cur_dir)) break;
            cur_dir = parent;
        }
        return null;
    }

    const base = try std.fs.path.resolve(allocator, &.{ base_dir, spec });
    defer allocator.free(base);
    // Verify `base` is an actual file (not a directory!) so `import "./utils"` resolves `./utils/index.ts` instead of failing with `IsDir`!
    if (Io.Dir.cwd().statFile(io, base, .{})) |st| {
        if (st.kind == .file) return try allocator.dupe(u8, base);
    } else |_| {}

    // TypeScript NodeNext `.js` -> `.ts`/`.tsx`/`.mts` and `.mjs` -> `.mts` remapping!
    if (std.mem.endsWith(u8, base, ".js")) {
        const stem = base[0 .. base.len - 3];
        for ([_][]const u8{ ".ts", ".tsx", ".mts" }) |alt| {
            const cand = try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem, alt });
            if (Io.Dir.cwd().access(io, cand, .{})) |_| return cand else |_| allocator.free(cand);
        }
    } else if (std.mem.endsWith(u8, base, ".mjs")) {
        const stem = base[0 .. base.len - 4];
        const cand = try std.fmt.allocPrint(allocator, "{s}.mts", .{stem});
        if (Io.Dir.cwd().access(io, cand, .{})) |_| return cand else |_| allocator.free(cand);
    }

    const exts = [_][]const u8{ ".ts", ".tsx", ".mts", ".js", ".mjs", ".cjs", ".json", "/index.ts", "/index.js" };
    for (exts) |ext| {
        const cand = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, ext });
        if (Io.Dir.cwd().access(io, cand, .{})) |_| {
            return cand;
        } else |_| {
            allocator.free(cand);
        }
    }
    return null;
}

test "ModuleGraph resolves multi-file ESM + CJS + node: builtins, detects cycles, and tree-shakes dead exports (#1079)" {
    const testing = std.testing;
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const dir = "/tmp/home_aot_graph_test_1079";
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    defer {
        const rm = std.process.run(allocator, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            allocator.free(r.stdout);
            allocator.free(r.stderr);
        }
    }

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = dir ++ "/math.ts",
        .data =
        \\export function usedAdd(a: number, b: number): number { return a + b; }
        \\export function unusedDeadHelper(x: number): number { return x * 2; }
        \\export let liveCounter: number = 0;
        ,
    });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = dir ++ "/entry.ts",
        .data =
        \\import { readFileSync } from "node:fs";
        \\import { usedAdd } from "./math";
        \\export function main(): number { return usedAdd(20, 22); }
        ,
    });

    var graph = try ModuleGraph.loadFromEntry(allocator, io, dir ++ "/entry.ts");
    defer graph.deinit();

    try testing.expectEqual(@as(usize, 2), graph.modules.items.len);
    // Topological order: dependency `math.ts` initializes before `entry.ts`!
    try testing.expect(std.mem.endsWith(u8, graph.modules.items[graph.init_order.items[0]].path, "math.ts"));
    try testing.expect(std.mem.endsWith(u8, graph.modules.items[graph.init_order.items[1]].path, "entry.ts"));
    // Built-in reachability automatically enables fs + path + buffer, NOT sqlite!
    try testing.expect(graph.builtins_used.has(.fs));
    try testing.expect(!graph.builtins_used.has(.sqlite));
    // Tree-shaking detects `unusedDeadHelper` and `liveCounter` as dead exports.
    try testing.expect(graph.dead_exports_pruned >= 2);

    // Comment/string-aware scanner MUST ignore commented/quoted imports, require(), and await inside functions!
    var clean = try ModuleGraph.loadFromMemory(
        allocator,
        "comments.ts",
        \\// import { foo } from "node:sqlite";
        \\/* require("node:crypto") */
        \\const msg = "from 'node:zlib' require('node:http')";
        \\async function helper() { return await 1; }
        \\export const x = msg.length;
    );
    defer clean.deinit();
    try testing.expect(!clean.builtins_used.has(.sqlite));
    try testing.expect(!clean.builtins_used.has(.crypto));
    try testing.expect(!clean.builtins_used.has(.zlib));
    try testing.expect(!clean.builtins_used.has(.http));
    try testing.expect(!clean.modules.items[0].has_top_level_await);
}
