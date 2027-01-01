const std = @import("std");
const Io = std.Io;
const tsc_main = @import("tsc_main");
const ts_lsp_server = @import("ts_lsp_server");
const ts_driver = @import("ts_driver");
const hir_mod = @import("hir");

const c_alloc = std.heap.c_allocator;

export fn home_tsc_run_cli(
    environ_ptr: *const anyopaque,
    args_ptr: [*]const [*:0]const u8,
    args_len: usize,
) callconv(.c) c_int {
    const environ: *const std.process.Environ.Map = @ptrCast(@alignCast(environ_ptr));
    var slices = c_alloc.alloc([:0]const u8, args_len) catch return 1;
    defer c_alloc.free(slices);
    for (0..args_len) |i| {
        slices[i] = std.mem.span(args_ptr[i]);
    }
    tsc_main.run(environ, slices) catch |err| {
        std.debug.print("error: tsc failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

export fn home_tsc_run_check_entry(
    env_ptr: *const anyopaque,
    environ_ptr: *const anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    check_override: i8,
    sound_override: i8,
    no_cache: u8,
) callconv(.c) c_int {
    const env: std.process.Environ = @as(*const std.process.Environ, @ptrCast(@alignCast(env_ptr))).*;
    var threaded = std.Io.Threaded.init(c_alloc, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const environ: *const std.process.Environ.Map = @ptrCast(@alignCast(environ_ptr));
    const file_path = path_ptr[0..path_len];
    if (!tsc_main.run_check.isTypeScriptPath(file_path)) return 0;

    const cli: tsc_main.run_check.CliOverrides = .{
        .check = if (check_override < 0) null else (check_override != 0),
        .sound = if (sound_override < 0) null else (sound_override != 0),
        .no_cache = no_cache != 0,
    };

    const cwd = std.process.currentPathAlloc(io, c_alloc) catch return 2;
    defer c_alloc.free(cwd);
    const entry_abs = std.fs.path.resolve(c_alloc, &.{ cwd, file_path }) catch return 2;
    defer c_alloc.free(entry_abs);
    const settings = tsc_main.run_check.resolveSettings(c_alloc, io, entry_abs, cli, environ);
    if (!settings.check) return 0;
    const result = tsc_main.checkEntryGraph(c_alloc, entry_abs, .{
        .sound = settings.sound,
        .no_cache = settings.no_cache,
        .environ = environ,
    }) catch return 2;
    return if (result.ok) 0 else 1;
}

export fn home_tsc_lsp_init_caps(out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int {
    const caps = ts_lsp_server.renderInitializeCapabilitiesWithCompletionTriggers(c_alloc, &.{ ":", "@" }) catch {
        out_ptr.* = null;
        out_len.* = 0;
        return 1;
    };
    out_ptr.* = caps.ptr;
    out_len.* = caps.len;
    return 0;
}

export fn home_tsc_lsp_document_uri_is_home(msg_ptr: [*]const u8, msg_len: usize) callconv(.c) c_int {
    const msg = msg_ptr[0..msg_len];
    if (ts_lsp_server.documentUri(msg)) |uri| {
        if (std.mem.endsWith(u8, uri, ".home") or std.mem.endsWith(u8, uri, ".hm")) return 1;
    }
    return 0;
}

export fn home_tsc_lsp_create_default() callconv(.c) ?*anyopaque {
    const proj = tsc_main.LspProject.create(c_alloc, "tsconfig.json") catch return null;
    return @ptrCast(proj);
}

export fn home_tsc_lsp_create_for_root(root_ptr: [*]const u8, root_len: usize) callconv(.c) ?*anyopaque {
    if (root_len == 0) return home_tsc_lsp_create_default();
    const root = root_ptr[0..root_len];
    const cfg_path = std.fs.path.join(c_alloc, &.{ root, "tsconfig.json" }) catch return null;
    defer c_alloc.free(cfg_path);
    const proj = tsc_main.LspProject.create(c_alloc, cfg_path) catch return null;
    return @ptrCast(proj);
}

export fn home_tsc_lsp_destroy(handle: ?*anyopaque) callconv(.c) void {
    const h = handle orelse return;
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(h));
    proj.destroy();
}

export fn home_tsc_lsp_handle(
    handle: *anyopaque,
    msg_ptr: [*]const u8,
    msg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
    err_name_ptr: *?[*:0]const u8,
) callconv(.c) c_int {
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(handle));
    const body = proj.handle(msg_ptr[0..msg_len]) catch |err| {
        out_ptr.* = null;
        out_len.* = 0;
        err_name_ptr.* = @errorName(err);
        return 1;
    };
    out_ptr.* = if (body.len > 0) body.ptr else null;
    out_len.* = body.len;
    err_name_ptr.* = null;
    return 0;
}

export fn home_tsc_lsp_take_diag(
    handle: *anyopaque,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(handle));
    const body = proj.takePendingDiagnostic() orelse {
        out_ptr.* = null;
        out_len.* = 0;
        return 0;
    };
    out_ptr.* = body.ptr;
    out_len.* = body.len;
    return 1;
}

export fn home_tsc_free_bytes(ptr: ?[*]u8, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    c_alloc.free(p[0..len]);
}

export fn home_tsc_transpile_cjs(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    out_ptr.* = null;
    out_len.* = 0;
    const tsx = is_tsx != 0;
    var compilation = ts_driver.prepareSource(c_alloc, src_ptr[0..src_len], .{
        .continue_on_error = false,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .allow_top_level_await = true,
        .emit = .{ .module_kind = .commonjs, .lower_using = true },
    }) catch return 1;
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    const emitted = ts_driver.emitPreparedSource(compilation, .{ .module_kind = .commonjs, .lower_using = true }) catch return 1;
    out_ptr.* = emitted.ptr;
    out_len.* = emitted.len;
    return 0;
}

fn hasTopLevelAwait(hir: *const hir_mod.Hir) bool {
    for (hir.kinds.items, 0..) |kind, index| {
        const node: hir_mod.NodeId = @intCast(index);
        const is_top_await_node = kind == .await_expr or
            (kind == .for_of_stmt and hir_mod.forInOf(hir, node).is_await) or
            ((kind == .const_decl or kind == .let_decl or kind == .var_decl) and hir_mod.varDeclOf(hir, node).is_await_using);
        if (!is_top_await_node) continue;
        var child = node;
        var parent = hir.parentOf(child);
        var in_function = false;
        while (parent != hir_mod.none_node_id) : ({
            child = parent;
            parent = hir.parentOf(parent);
        }) {
            switch (hir.kindOf(parent)) {
                .fn_decl, .fn_expr, .arrow_fn => {
                    const function = hir_mod.fnDeclOf(hir, parent);
                    if (child == function.body or hir.kindOf(child) == .parameter) {
                        in_function = true;
                        break;
                    }
                },
                else => {},
            }
        }
        if (!in_function) return true;
    }
    return false;
}

pub const TranspileModuleOut = extern struct {
    emitted_ptr: ?[*]u8 = null,
    emitted_len: usize = 0,
    meta_ptr: ?[*]u8 = null,
    meta_len: usize = 0,
    module_ptr: ?[*]u8 = null,
    module_len: usize = 0,
    import_ptr: ?[*]u8 = null,
    import_len: usize = 0,
    dynamic_ptr: ?[*]u8 = null,
    dynamic_len: usize = 0,
    eval_deps_ptr: ?[*]u8 = null,
    eval_deps_len: usize = 0,
    static_imports_ptr: ?[*]u8 = null,
    static_imports_len: usize = 0,
    source_map_ptr: ?[*]u8 = null,
    source_map_len: usize = 0,
    is_esm: u8 = 0,
    top_await: u8 = 0,
    /// Whether a syntax error was printed.
    diagnosed: u8 = 0,
};

fn hasHoistedExportOrReExport(hir: *const hir_mod.Hir, interner: anytype, root: hir_mod.NodeId) bool {
    if (root == hir_mod.none_node_id) return false;
    const stmts = hir_mod.blockStmts(hir, root);
    var has_top_fn = false;
    for (stmts) |stmt| {
        if (hir.kindOf(stmt) == .fn_decl) {
            const f = hir_mod.fnDeclOf(hir, stmt);
            if (f.body != hir_mod.none_node_id and f.name != hir_mod.none_node_id) has_top_fn = true;
        }
    }
    for (stmts) |stmt| {
        if (hir.kindOf(stmt) != .export_decl) continue;
        const ex = hir_mod.exportOf(hir, stmt);
        if (ex.is_type_only or ex.is_export_equals) continue;
        if (ex.decl != hir_mod.none_node_id) {
            if (hir.kindOf(ex.decl) == .fn_decl) {
                const f = hir_mod.fnDeclOf(hir, ex.decl);
                if (f.body != hir_mod.none_node_id and f.name != hir_mod.none_node_id) return true;
            }
            continue;
        }
        const re_export_module = interner.get(ex.raw_module orelse ex.module);
        if (re_export_module.len > 0) return true;
        if (has_top_fn and !ex.is_namespace) {
            for (hir_mod.exportNamed(hir, stmt)) |spec| {
                if (hir.kindOf(spec) != .import_specifier) continue;
                const sp = hir_mod.importSpecifierOf(hir, spec);
                for (stmts) |cand| {
                    if (hir.kindOf(cand) != .fn_decl) continue;
                    const f = hir_mod.fnDeclOf(hir, cand);
                    if (f.body == hir_mod.none_node_id or f.name == hir_mod.none_node_id) continue;
                    if (hir.kindOf(f.name) == .identifier and hir_mod.identifierOf(hir, f.name).name == sp.imported) return true;
                }
            }
        }
    }
    return false;
}

fn appendUniqueStaticImport(allocator: std.mem.Allocator, imports: *std.ArrayListUnmanaged([]const u8), spec: []const u8) !void {
    if (spec.len == 0) return;
    for (imports.items) |existing| {
        if (std.mem.eql(u8, existing, spec)) return;
    }
    try imports.append(allocator, spec);
}

/// Collect synthetic `import_binding("...")` calls emitted for automatic JSX
/// runtimes (e.g. `react/jsx-runtime`, `react/jsx-dev-runtime`, `react`) so
/// `tool_modules.js` links them alongside declared source imports.
fn collectEmittedStaticImportCalls(
    allocator: std.mem.Allocator,
    emitted_js: []const u8,
    import_binding: []const u8,
    imports: *std.ArrayListUnmanaged([]const u8),
) !void {
    var needle_buf: [96]u8 = undefined;
    const needle = std.fmt.bufPrint(&needle_buf, "{s}(\"", .{import_binding}) catch return;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, emitted_js, pos, needle)) |idx| {
        const start = idx + needle.len;
        var end = start;
        var escaped = false;
        while (end < emitted_js.len) : (end += 1) {
            const ch = emitted_js[end];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\') {
                escaped = true;
                continue;
            }
            if (ch == '"') break;
        }
        if (end < emitted_js.len and end > start) {
            try appendUniqueStaticImport(allocator, imports, emitted_js[start..end]);
        }
        pos = if (end < emitted_js.len) end + 1 else emitted_js.len;
    }
}

export fn home_tsc_transpile_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    out: *TranspileModuleOut,
) callconv(.c) c_int {
    return home_tsc_transpile_module_ex(
        src_ptr,
        src_len,
        path_ptr,
        path_len,
        0,
        null,
        0,
        null,
        0,
        null,
        0,
        out,
    );
}

export fn home_tsc_transpile_module_ex(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    jsx_runtime_code: u8,
    jsx_import_source_ptr: ?[*]const u8,
    jsx_import_source_len: usize,
    jsx_factory_ptr: ?[*]const u8,
    jsx_factory_len: usize,
    jsx_fragment_factory_ptr: ?[*]const u8,
    jsx_fragment_factory_len: usize,
    out: *TranspileModuleOut,
) callconv(.c) c_int {
    out.* = .{};
    const source = src_ptr[0..src_len];
    const path = path_ptr[0..path_len];
    const is_tsx = std.mem.endsWith(u8, path, ".tsx") or std.mem.endsWith(u8, path, ".jsx");
    const extension = std.fs.path.extension(path);
    const is_explicit_cjs = std.mem.eql(u8, extension, ".cjs") or std.mem.eql(u8, extension, ".cts");
    var options: ts_driver.CompileOptions = .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .allow_top_level_await = !is_explicit_cjs,
        .is_tsx = is_tsx,
        .jsx_option_present = is_tsx,
        .importer_path = path,
        .emit = .{ .module_kind = .commonjs, .lower_using = true },
    };
    if (is_tsx) {
        options.emit.jsx_runtime = switch (jsx_runtime_code) {
            1 => .automatic,
            2 => .automatic_dev,
            else => .classic,
        };
        if (jsx_import_source_ptr) |p| {
            if (jsx_import_source_len > 0) options.emit.jsx_import_source = p[0..jsx_import_source_len];
        }
        if (jsx_factory_ptr) |p| {
            if (jsx_factory_len > 0) options.emit.jsx_factory = p[0..jsx_factory_len];
        }
        if (jsx_fragment_factory_ptr) |p| {
            if (jsx_fragment_factory_len > 0) options.emit.jsx_fragment_factory = p[0..jsx_fragment_factory_len];
        }
        options.emit.jsx_file_name = path;
    }
    var compilation = ts_driver.prepareSource(c_alloc, source, options) catch return 1;
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    var imports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer imports.deinit(c_alloc);
    const top_await = hasTopLevelAwait(&compilation.hir);
    var is_esm = std.mem.eql(u8, extension, ".mjs") or std.mem.eql(u8, extension, ".mts") or
        (top_await and !is_explicit_cjs);
    if (compilation.root != hir_mod.none_node_id) {
        for (hir_mod.blockStmts(&compilation.hir, compilation.root)) |statement| {
            if (compilation.hir.kindOf(statement) == .import_decl) {
                const imp = hir_mod.importOf(&compilation.hir, statement);
                if (imp.is_require_equals) continue;
                is_esm = true;
                if (isRuntimeImportDecl(&compilation.hir, statement)) imports.append(c_alloc, compilation.interner.get(imp.module)) catch return 1;
            } else if (compilation.hir.kindOf(statement) == .export_decl) {
                const ex = hir_mod.exportOf(&compilation.hir, statement);
                if (ex.is_export_equals) continue;
                is_esm = true;
                const target = compilation.interner.get(ex.module);
                if (target.len != 0 and isRuntimeReExportDecl(&compilation.hir, statement)) imports.append(c_alloc, target) catch return 1;
            }
        }
    }
    var committed = false;

    if (compilation.has_syntactic_parse_diagnostics) {
        for (compilation.diagnostics.items) |diagnostic| {
            if (diagnostic.is_syntactic) {
                std.debug.print("{s}:{d}: {s} (TS{d})\n", .{ path, diagnostic.pos, diagnostic.message, diagnostic.code });
                break;
            }
        }
    }

    var buffer: [80]u8 = undefined;
    var suffix: usize = 0;
    var meta_binding: []u8 = &.{};
    defer if (!committed and meta_binding.len > 0) c_alloc.free(meta_binding);
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_import_meta_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            meta_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    options.emit.import_meta_binding = meta_binding;

    suffix = 0;
    var dynamic_binding: []u8 = &.{};
    defer if (!committed and dynamic_binding.len > 0) c_alloc.free(dynamic_binding);
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_dynamic_import_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            dynamic_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    options.emit.commonjs_dynamic_import_binding = dynamic_binding;

    var module_binding: ?[]u8 = null;
    defer if (!committed) if (module_binding) |b| c_alloc.free(b);
    var import_binding: ?[]u8 = null;
    defer if (!committed) if (import_binding) |b| c_alloc.free(b);
    var eval_deps_binding: ?[]u8 = null;
    defer if (!committed) if (eval_deps_binding) |b| c_alloc.free(b);

    if (is_esm) {
        suffix = 0;
        while (true) : (suffix += 1) {
            const name = std.fmt.bufPrint(&buffer, "__home_module_{d}", .{suffix}) catch return 1;
            if (compilation.interner.lookup(name) == null) {
                module_binding = c_alloc.dupe(u8, name) catch return 1;
                break;
            }
        }
        options.emit.commonjs_module_binding = module_binding;
        suffix = 0;
        while (true) : (suffix += 1) {
            const name = std.fmt.bufPrint(&buffer, "__home_static_import_{d}", .{suffix}) catch return 1;
            if (compilation.interner.lookup(name) == null) {
                import_binding = c_alloc.dupe(u8, name) catch return 1;
                break;
            }
        }
        options.emit.commonjs_import_binding = import_binding;
        options.emit.live_cjs_imports = true;
        if (!top_await and hasHoistedExportOrReExport(&compilation.hir, &compilation.interner, compilation.root)) {
            suffix = 0;
            while (true) : (suffix += 1) {
                const name = std.fmt.bufPrint(&buffer, "__home_eval_deps_{d}", .{suffix}) catch return 1;
                if (compilation.interner.lookup(name) == null) {
                    eval_deps_binding = c_alloc.dupe(u8, name) catch return 1;
                    break;
                }
            }
            options.emit.commonjs_eval_deps_binding = eval_deps_binding;
        }
    }

    const emitted_pair = ts_driver.emitPreparedSourceWithSourceMap(compilation, options.emit, path) catch return 1;
    if (is_tsx) {
        if (import_binding) |ib| {
            collectEmittedStaticImportCalls(c_alloc, emitted_pair.js, ib, &imports) catch {
                c_alloc.free(emitted_pair.js);
                if (emitted_pair.mappings.len > 0) c_alloc.free(emitted_pair.mappings);
                return 1;
            };
        }
    }
    const static_json = std.json.Stringify.valueAlloc(c_alloc, imports.items, .{}) catch {
        c_alloc.free(emitted_pair.js);
        if (emitted_pair.mappings.len > 0) c_alloc.free(emitted_pair.mappings);
        return 1;
    };
    defer if (!committed) c_alloc.free(static_json);
    out.* = .{
        .emitted_ptr = emitted_pair.js.ptr,
        .emitted_len = emitted_pair.js.len,
        .meta_ptr = meta_binding.ptr,
        .meta_len = meta_binding.len,
        .module_ptr = if (module_binding) |b| b.ptr else null,
        .module_len = if (module_binding) |b| b.len else 0,
        .import_ptr = if (import_binding) |b| b.ptr else null,
        .import_len = if (import_binding) |b| b.len else 0,
        .dynamic_ptr = dynamic_binding.ptr,
        .dynamic_len = dynamic_binding.len,
        .eval_deps_ptr = if (eval_deps_binding) |b| b.ptr else null,
        .eval_deps_len = if (eval_deps_binding) |b| b.len else 0,
        .static_imports_ptr = static_json.ptr,
        .static_imports_len = static_json.len,
        .source_map_ptr = if (emitted_pair.mappings.len > 0) emitted_pair.mappings.ptr else null,
        .source_map_len = emitted_pair.mappings.len,
        .is_esm = if (is_esm) 1 else 0,
        .top_await = if (top_await) 1 else 0,
        .diagnosed = @intFromBool(compilation.has_syntactic_parse_diagnostics),
    };
    committed = true;
    return 0;
}

/// Returns: 0 = ok (source in out), 1 = syntax error (message in out), 2 = error (error name in out).
export fn home_tsc_transpile_esm_source(
    src_ptr: [*]const u8,
    src_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    return home_tsc_transpile_esm_source_ex(src_ptr, src_len, 0, out_ptr, out_len);
}

/// Returns: 0 = ok (source in out), 1 = syntax error (message in out), 2 = error (error name in out).
export fn home_tsc_transpile_esm_source_ex(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    out_ptr.* = null;
    out_len.* = 0;
    const tsx = is_tsx != 0;
    const options: ts_driver.CompileOptions = .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .allow_top_level_await = true,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .bind_only = true,
        .no_resolve = true,
        .no_lib = true,
        .emit = .{ .module_kind = .esm, .es_target = .esnext, .lower_using = true },
    };
    const compilation = ts_driver.prepareSource(c_alloc, src_ptr[0..src_len], options) catch |err| {
        const msg = c_alloc.dupe(u8, @errorName(err)) catch return 2;
        out_ptr.* = msg.ptr;
        out_len.* = msg.len;
        return 2;
    };
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    for (compilation.diagnostics.items) |diagnostic| {
        if (!diagnostic.isSyntactic()) continue;
        const message = std.fmt.allocPrint(c_alloc, "{s} (TS{d}, byte {d})", .{ diagnostic.message, diagnostic.code, diagnostic.pos }) catch return 2;
        out_ptr.* = message.ptr;
        out_len.* = message.len;
        return 1;
    }
    const emitted = ts_driver.emitPreparedSource(compilation, options.emit) catch |err| {
        const msg = c_alloc.dupe(u8, @errorName(err)) catch return 2;
        out_ptr.* = msg.ptr;
        out_len.* = msg.len;
        return 2;
    };
    out_ptr.* = emitted.ptr;
    out_len.* = emitted.len;
    return 0;
}

pub const TranspileBundleModuleOut = extern struct {
    emitted_ptr: ?[*]u8 = null,
    emitted_len: usize = 0,
    meta_ptr: ?[*]u8 = null,
    meta_len: usize = 0,
    module_ptr: ?[*]u8 = null,
    module_len: usize = 0,
    import_ptr: ?[*]u8 = null,
    import_len: usize = 0,
    dynamic_ptr: ?[*]u8 = null,
    dynamic_len: usize = 0,
    eval_deps_ptr: ?[*]u8 = null,
    eval_deps_len: usize = 0,
    static_imports_ptr: ?[*]u8 = null,
    static_imports_len: usize = 0,
    export_names_ptr: ?[*]u8 = null,
    export_names_len: usize = 0,
    star_exports_ptr: ?[*]u8 = null,
    star_exports_len: usize = 0,
    error_ptr: ?[*]u8 = null,
    error_len: usize = 0,
    is_esm: u8 = 0,
    top_await: u8 = 0,
};

fn isRuntimeImportDecl(hir: *const hir_mod.Hir, stmt: hir_mod.NodeId) bool {
    const imp = hir_mod.importOf(hir, stmt);
    if (imp.is_type_only) return false;
    if (imp.default_binding != hir_mod.none_node_id or imp.namespace_binding != hir_mod.none_node_id) return true;
    const named = hir_mod.importNamed(hir, stmt);
    if (named.len == 0) return true; // side-effect import `import "mod"`
    for (named) |spec| {
        if (hir.kindOf(spec) != .import_specifier) continue;
        if (!hir_mod.importSpecifierOf(hir, spec).is_type_only) return true;
    }
    return false;
}

fn isRuntimeReExportDecl(hir: *const hir_mod.Hir, statement: hir_mod.NodeId) bool {
    const ex = hir_mod.exportOf(hir, statement);
    if (ex.is_type_only) return false;
    const named = hir_mod.exportNamed(hir, statement);
    if (named.len == 0) return true;
    for (named) |spec| {
        if (spec == hir_mod.none_node_id or hir.kindOf(spec) != .import_specifier) continue;
        if (!hir_mod.importSpecifierOf(hir, spec).is_type_only) return true;
    }
    return false;
}

fn collectBindingExportNames(
    hir: *const hir_mod.Hir,
    interner: anytype,
    node: hir_mod.NodeId,
    export_names: *std.ArrayListUnmanaged([]const u8),
) !void {
    if (node == hir_mod.none_node_id) return;
    switch (hir.kindOf(node)) {
        .identifier => {
            try appendUniqueString(export_names, interner.get(hir_mod.identifierOf(hir, node).name));
        },
        .parameter => {
            const pp = hir_mod.parameterOf(hir, node);
            if (pp.flags.is_computed_binding_key or pp.flags.is_rename_binding_key) return;
            try collectBindingExportNames(hir, interner, pp.name, export_names);
        },
        .object_pattern => {
            for (hir_mod.patternElements(hir, node)) |prop| {
                if (prop == hir_mod.none_node_id) continue;
                switch (hir.kindOf(prop)) {
                    .spread => try collectBindingExportNames(hir, interner, hir_mod.spreadOf(hir, prop).expression, export_names),
                    .object_property => {
                        const op = hir_mod.objectPropertyOf(hir, prop);
                        const target = if (op.value != hir_mod.none_node_id) op.value else op.key;
                        try collectBindingExportNames(hir, interner, target, export_names);
                    },
                    .parameter => {
                        const pp = hir_mod.parameterOf(hir, prop);
                        if (pp.flags.is_computed_binding_key or pp.flags.is_rename_binding_key) continue;
                        try collectBindingExportNames(hir, interner, pp.name, export_names);
                    },
                    else => {},
                }
            }
        },
        .array_pattern => {
            for (hir_mod.patternElements(hir, node)) |el| {
                if (el == hir_mod.none_node_id) continue;
                try collectBindingExportNames(hir, interner, el, export_names);
            }
        },
        .spread => {
            try collectBindingExportNames(hir, interner, hir_mod.spreadOf(hir, node).expression, export_names);
        },
        .assignment => {
            try collectBindingExportNames(hir, interner, hir_mod.assignmentOf(hir, node).target, export_names);
        },
        else => {},
    }
}

fn appendUniqueString(list: *std.ArrayListUnmanaged([]const u8), item: []const u8) !void {
    if (item.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    try list.append(c_alloc, item);
}

/// The module's own syntax at its top level: what it imports statically, what
/// it exports, and what it re-exports whole. Returns whether it is an ES module.
fn collectModuleSyntax(
    module: *const ts_driver.Compilation,
    imports: *std.ArrayListUnmanaged([]const u8),
    export_names: *std.ArrayListUnmanaged([]const u8),
    star_exports: *std.ArrayListUnmanaged([]const u8),
) std.mem.Allocator.Error!bool {
    var is_esm = false;
    if (module.root != hir_mod.none_node_id) {
        for (hir_mod.blockStmts(&module.hir, module.root)) |statement| {
            const kind = module.hir.kindOf(statement);
            if (kind == .import_decl) {
                const imp = hir_mod.importOf(&module.hir, statement);
                if (imp.is_require_equals) continue;
                is_esm = true;
                if (isRuntimeImportDecl(&module.hir, statement)) {
                    const mod_spec = module.interner.get(imp.module);
                    try imports.append(c_alloc, mod_spec);
                }
            } else if (kind == .export_decl) {
                const ex = hir_mod.exportOf(&module.hir, statement);
                if (ex.is_export_equals) continue;
                is_esm = true;
                if (ex.is_type_only) continue;
                const target = module.interner.get(ex.module);
                if (target.len != 0 and isRuntimeReExportDecl(&module.hir, statement)) try imports.append(c_alloc, target);

                if (ex.is_default) {
                    try appendUniqueString(export_names, "default");
                    continue;
                }
                if (ex.decl != hir_mod.none_node_id) {
                    const dk = module.hir.kindOf(ex.decl);
                    switch (dk) {
                        .interface_decl, .type_alias_decl => {},
                        .fn_decl => {
                            const f = hir_mod.fnDeclOf(&module.hir, ex.decl);
                            if (f.body != hir_mod.none_node_id and f.name != hir_mod.none_node_id and module.hir.kindOf(f.name) == .identifier) {
                                try appendUniqueString(export_names, module.interner.get(hir_mod.identifierOf(&module.hir, f.name).name));
                            }
                        },
                        .class_decl => {
                            const c = hir_mod.classOf(&module.hir, ex.decl);
                            if (c.name != hir_mod.none_node_id and module.hir.kindOf(c.name) == .identifier) {
                                try appendUniqueString(export_names, module.interner.get(hir_mod.identifierOf(&module.hir, c.name).name));
                            }
                        },
                        .enum_decl => {
                            const e = hir_mod.enumOf(&module.hir, ex.decl);
                            if (!e.is_const and e.name != hir_mod.none_node_id and module.hir.kindOf(e.name) == .identifier) {
                                try appendUniqueString(export_names, module.interner.get(hir_mod.identifierOf(&module.hir, e.name).name));
                            }
                        },
                        .namespace_decl => {
                            const ns = hir_mod.namespaceOf(&module.hir, ex.decl);
                            if (!ns.is_ambient and !ns.is_string_named and ns.name != hir_mod.none_node_id and module.hir.kindOf(ns.name) == .identifier) {
                                const full = module.interner.get(hir_mod.identifierOf(&module.hir, ns.name).name);
                                const root_seg = if (std.mem.indexOfScalar(u8, full, '.')) |dot| full[0..dot] else full;
                                try appendUniqueString(export_names, root_seg);
                            }
                        },
                        .var_decl, .let_decl, .const_decl => {
                            const v = hir_mod.varDeclOf(&module.hir, ex.decl);
                            if (!v.is_ambient and v.name != hir_mod.none_node_id) {
                                try collectBindingExportNames(&module.hir, &module.interner, v.name, export_names);
                            }
                        },
                        else => {},
                    }
                    continue;
                }
                if (ex.is_namespace) {
                    const alias = module.interner.get(ex.namespace_alias);
                    if (alias.len > 0) {
                        try appendUniqueString(export_names, alias);
                    } else if (target.len > 0) {
                        try appendUniqueString(star_exports, target);
                    }
                    continue;
                }
                for (hir_mod.exportNamed(&module.hir, statement)) |spec| {
                    if (module.hir.kindOf(spec) != .import_specifier) continue;
                    const sp = hir_mod.importSpecifierOf(&module.hir, spec);
                    if (sp.is_type_only) continue;
                    try appendUniqueString(export_names, module.interner.get(sp.local));
                }
            }
        }
    }
    return is_esm;
}

fn sortedBefore(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const ScannedImport = struct {
    kind: []const u8,
    path: []const u8,
};

const ScannedCall = struct {
    at: u32,
    import: ScannedImport,

    fn before(_: void, a: ScannedCall, b: ScannedCall) bool {
        return a.at < b.at;
    }
};

/// `import("path")` and `require("path")` anywhere in the module, in the order
/// they are written.
fn collectImportCalls(module: *const ts_driver.Compilation, calls: *std.ArrayListUnmanaged(ScannedCall)) std.mem.Allocator.Error!void {
    for (module.hir.kinds.items, 0..) |kind, index| {
        if (kind != .call_expr) continue;
        const node: hir_mod.NodeId = @intCast(index);
        const call = hir_mod.callOf(&module.hir, node);
        if (call.is_instantiation or call.is_tagged_template or module.hir.kindOf(call.callee) != .identifier) continue;
        const callee = module.interner.get(hir_mod.identifierOf(&module.hir, call.callee).name);
        const dynamic = std.mem.eql(u8, callee, "import");
        if (!dynamic and !std.mem.eql(u8, callee, "require")) continue;
        const arguments = hir_mod.callArgs(&module.hir, node);
        if (arguments.len == 0 or module.hir.kindOf(arguments[0]) != .literal_string) continue;
        try calls.append(c_alloc, .{
            .at = module.hir.spanOf(node).start,
            .import = .{
                .kind = if (dynamic) "dynamic-import" else "require-call",
                .path = module.interner.get(hir_mod.literalStringOf(&module.hir, arguments[0]).value),
            },
        });
    }
    std.mem.sort(ScannedCall, calls.items, {}, ScannedCall.before);
}

/// Parses a module for `Bun.Transpiler.scan()`. Writes JSON with `imports`, in
/// the order Bun lists them, and `exports`, sorted, or a syntax error.
export fn home_tsc_scan_module(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    out_ptr.* = null;
    out_len.* = 0;
    const answer = scanModule(src_ptr[0..src_len], is_tsx != 0) catch return 1;
    out_ptr.* = answer.ptr;
    out_len.* = answer.len;
    return 0;
}

fn scanModule(source: []const u8, tsx: bool) ![]u8 {
    var compilation = try ts_driver.prepareSource(c_alloc, source, .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .allow_top_level_await = true,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .importer_path = if (tsx) "input.tsx" else "input.ts",
    });
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    for (compilation.diagnostics.items) |diagnostic| {
        if (diagnostic.isSyntactic()) return std.json.Stringify.valueAlloc(c_alloc, .{ .syntax = diagnostic.message, .position = diagnostic.pos }, .{});
    }
    var static: std.ArrayListUnmanaged([]const u8) = .empty;
    defer static.deinit(c_alloc);
    var exports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer exports.deinit(c_alloc);
    var stars: std.ArrayListUnmanaged([]const u8) = .empty;
    defer stars.deinit(c_alloc);
    var calls: std.ArrayListUnmanaged(ScannedCall) = .empty;
    defer calls.deinit(c_alloc);
    var imports: std.ArrayListUnmanaged(ScannedImport) = .empty;
    defer imports.deinit(c_alloc);

    _ = try collectModuleSyntax(compilation, &static, &exports, &stars);
    try collectImportCalls(compilation, &calls);
    for (static.items) |path| try imports.append(c_alloc, .{ .kind = "import-statement", .path = path });
    for (calls.items) |call| try imports.append(c_alloc, call.import);
    std.mem.sort([]const u8, exports.items, {}, sortedBefore);
    return std.json.Stringify.valueAlloc(c_alloc, .{ .exports = exports.items, .imports = imports.items }, .{});
}

/// Transpiles one source module for `Bun.build()`, returning CommonJS-lowered
/// code, exact static imports, exact runtime export names, star re-exports,
/// and any syntactic diagnostic message.
export fn home_tsc_transpile_bundle_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    is_tsx: u8,
    out: *TranspileBundleModuleOut,
) callconv(.c) c_int {
    out.* = .{};
    const source = src_ptr[0..src_len];
    const path = path_ptr[0..path_len];
    const tsx = is_tsx != 0 or std.mem.endsWith(u8, path, ".tsx") or std.mem.endsWith(u8, path, ".jsx");
    const extension = std.fs.path.extension(path);
    const is_explicit_cjs = std.mem.eql(u8, extension, ".cjs") or std.mem.eql(u8, extension, ".cts");
    var options: ts_driver.CompileOptions = .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .allow_top_level_await = !is_explicit_cjs,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .importer_path = path,
        .emit = .{ .module_kind = .commonjs, .lower_using = true },
    };
    var compilation = ts_driver.prepareSource(c_alloc, source, options) catch |err| {
        if (c_alloc.dupe(u8, @errorName(err))) |msg| {
            out.error_ptr = msg.ptr;
            out.error_len = msg.len;
        } else |_| {}
        return 1;
    };
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }

    if (compilation.has_syntactic_parse_diagnostics) {
        for (compilation.diagnostics.items) |diagnostic| {
            if (!diagnostic.isSyntactic()) continue;
            if (std.fmt.allocPrint(c_alloc, "{s}:{d}: {s} (TS{d})", .{ path, diagnostic.pos, diagnostic.message, diagnostic.code })) |msg| {
                out.error_ptr = msg.ptr;
                out.error_len = msg.len;
            } else |_| {}
            return 1;
        }
    }

    var imports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer imports.deinit(c_alloc);
    var export_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer export_names.deinit(c_alloc);
    var star_exports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer star_exports.deinit(c_alloc);

    const top_await = hasTopLevelAwait(&compilation.hir);
    var is_esm = std.mem.eql(u8, extension, ".mjs") or std.mem.eql(u8, extension, ".mts") or
        (top_await and !is_explicit_cjs);

    if (collectModuleSyntax(compilation, &imports, &export_names, &star_exports) catch return 1) is_esm = true;

    var committed = false;
    const static_json = std.json.Stringify.valueAlloc(c_alloc, imports.items, .{}) catch return 1;
    defer if (!committed) c_alloc.free(static_json);
    const exports_json = std.json.Stringify.valueAlloc(c_alloc, export_names.items, .{}) catch return 1;
    defer if (!committed) c_alloc.free(exports_json);
    const stars_json = std.json.Stringify.valueAlloc(c_alloc, star_exports.items, .{}) catch return 1;
    defer if (!committed) c_alloc.free(stars_json);

    var buffer: [80]u8 = undefined;
    var suffix: usize = 0;
    var meta_binding: []u8 = &.{};
    defer if (!committed and meta_binding.len > 0) c_alloc.free(meta_binding);
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_import_meta_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            meta_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    options.emit.import_meta_binding = meta_binding;

    suffix = 0;
    var dynamic_binding: []u8 = &.{};
    defer if (!committed and dynamic_binding.len > 0) c_alloc.free(dynamic_binding);
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_dynamic_import_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            dynamic_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    options.emit.commonjs_dynamic_import_binding = dynamic_binding;

    var module_binding: ?[]u8 = null;
    defer if (!committed) if (module_binding) |b| c_alloc.free(b);
    var import_binding: ?[]u8 = null;
    defer if (!committed) if (import_binding) |b| c_alloc.free(b);
    var eval_deps_binding: ?[]u8 = null;
    defer if (!committed) if (eval_deps_binding) |b| c_alloc.free(b);

    if (is_esm) {
        suffix = 0;
        while (true) : (suffix += 1) {
            const name = std.fmt.bufPrint(&buffer, "__home_module_{d}", .{suffix}) catch return 1;
            if (compilation.interner.lookup(name) == null) {
                module_binding = c_alloc.dupe(u8, name) catch return 1;
                break;
            }
        }
        options.emit.commonjs_module_binding = module_binding;
        suffix = 0;
        while (true) : (suffix += 1) {
            const name = std.fmt.bufPrint(&buffer, "__home_static_import_{d}", .{suffix}) catch return 1;
            if (compilation.interner.lookup(name) == null) {
                import_binding = c_alloc.dupe(u8, name) catch return 1;
                break;
            }
        }
        options.emit.commonjs_import_binding = import_binding;
        options.emit.live_cjs_imports = true;
        if (!top_await and hasHoistedExportOrReExport(&compilation.hir, &compilation.interner, compilation.root)) {
            suffix = 0;
            while (true) : (suffix += 1) {
                const name = std.fmt.bufPrint(&buffer, "__home_eval_deps_{d}", .{suffix}) catch return 1;
                if (compilation.interner.lookup(name) == null) {
                    eval_deps_binding = c_alloc.dupe(u8, name) catch return 1;
                    break;
                }
            }
            options.emit.commonjs_eval_deps_binding = eval_deps_binding;
        }
    }

    const emitted = ts_driver.emitPreparedSource(compilation, options.emit) catch |err| {
        if (c_alloc.dupe(u8, @errorName(err))) |msg| {
            out.error_ptr = msg.ptr;
            out.error_len = msg.len;
        } else |_| {}
        return 1;
    };

    out.* = .{
        .emitted_ptr = emitted.ptr,
        .emitted_len = emitted.len,
        .meta_ptr = meta_binding.ptr,
        .meta_len = meta_binding.len,
        .module_ptr = if (module_binding) |b| b.ptr else null,
        .module_len = if (module_binding) |b| b.len else 0,
        .import_ptr = if (import_binding) |b| b.ptr else null,
        .import_len = if (import_binding) |b| b.len else 0,
        .dynamic_ptr = dynamic_binding.ptr,
        .dynamic_len = dynamic_binding.len,
        .eval_deps_ptr = if (eval_deps_binding) |b| b.ptr else null,
        .eval_deps_len = if (eval_deps_binding) |b| b.len else 0,
        .static_imports_ptr = static_json.ptr,
        .static_imports_len = static_json.len,
        .export_names_ptr = exports_json.ptr,
        .export_names_len = exports_json.len,
        .star_exports_ptr = stars_json.ptr,
        .star_exports_len = stars_json.len,
        .is_esm = if (is_esm) 1 else 0,
        .top_await = if (top_await) 1 else 0,
    };
    committed = true;
    return 0;
}
