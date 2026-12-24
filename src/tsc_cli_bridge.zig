const std = @import("std");
const Io = std.Io;
const tsc_main = @import("tsc_main");
const ts_lsp_server = @import("ts_lsp_server");
const ts_driver = @import("ts_driver");
const hir_mod = @import("hir");
const ts_emit = @import("ts_emit");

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
        .module_goal = true,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .emit = .{ .module_kind = .commonjs },
    }) catch return 1;
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    const emitted = ts_driver.emitPreparedSource(compilation, .{ .module_kind = .commonjs }) catch return 1;
    out_ptr.* = emitted.ptr;
    out_len.* = emitted.len;
    return 0;
}

fn hasTopLevelAwait(hir: *const hir_mod.Hir) bool {
    for (hir.kinds.items, 0..) |kind, index| {
        const node: hir_mod.NodeId = @intCast(index);
        if (kind != .await_expr and !(kind == .for_of_stmt and hir_mod.forInOf(hir, node).is_await)) continue;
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
    is_esm: u8 = 0,
    top_await: u8 = 0,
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

/// `.cjs` and `.cts` name CommonJS explicitly; `await` is an ordinary name there.
fn isCommonJsPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".cjs") or std.mem.endsWith(u8, path, ".cts");
}

export fn home_tsc_transpile_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    out: *TranspileModuleOut,
) callconv(.c) c_int {
    out.* = .{};
    const source = src_ptr[0..src_len];
    const path = path_ptr[0..path_len];
    const is_tsx = std.mem.endsWith(u8, path, ".tsx") or std.mem.endsWith(u8, path, ".jsx");
    var options: ts_driver.CompileOptions = .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .module_goal = !isCommonJsPath(path),
        .is_tsx = is_tsx,
        .jsx_option_present = is_tsx,
        .importer_path = path,
        .emit = .{ .module_kind = .commonjs },
    };
    var compilation = ts_driver.prepareSource(c_alloc, source, options) catch return 1;
    defer {
        compilation.deinit();
        c_alloc.destroy(compilation);
    }
    var imports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer imports.deinit(c_alloc);
    const top_await = hasTopLevelAwait(&compilation.hir);
    const extension = std.fs.path.extension(path);
    var is_esm = std.mem.eql(u8, extension, ".mjs") or std.mem.eql(u8, extension, ".mts") or
        (top_await and !std.mem.eql(u8, extension, ".cjs") and !std.mem.eql(u8, extension, ".cts"));
    if (compilation.root != hir_mod.none_node_id) {
        for (hir_mod.blockStmts(&compilation.hir, compilation.root)) |statement| {
            if (compilation.hir.kindOf(statement) == .import_decl) {
                const imp = hir_mod.importOf(&compilation.hir, statement);
                if (imp.is_require_equals) continue;
                is_esm = true;
                if (!imp.is_type_only) imports.append(c_alloc, compilation.interner.get(imp.module)) catch return 1;
            } else if (compilation.hir.kindOf(statement) == .export_decl) {
                const ex = hir_mod.exportOf(&compilation.hir, statement);
                if (ex.is_export_equals) continue;
                is_esm = true;
                const target = compilation.interner.get(ex.module);
                if (!ex.is_type_only and target.len != 0) imports.append(c_alloc, target) catch return 1;
            }
        }
    }
    const static_json = std.json.Stringify.valueAlloc(c_alloc, imports.items, .{}) catch return 1;
    errdefer c_alloc.free(static_json);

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
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_import_meta_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            meta_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    errdefer c_alloc.free(meta_binding);
    options.emit.import_meta_binding = meta_binding;

    suffix = 0;
    var dynamic_binding: []u8 = &.{};
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_dynamic_import_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            dynamic_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    errdefer c_alloc.free(dynamic_binding);
    options.emit.commonjs_dynamic_import_binding = dynamic_binding;

    var module_binding: ?[]u8 = null;
    errdefer if (module_binding) |b| c_alloc.free(b);
    var default_helper_buffer: [96]u8 = undefined;
    var star_helper_buffer: [96]u8 = undefined;
    var import_binding: ?[]u8 = null;
    errdefer if (import_binding) |b| c_alloc.free(b);
    var eval_deps_binding: ?[]u8 = null;
    errdefer if (eval_deps_binding) |b| c_alloc.free(b);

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
        // Reached through the import binding, which no source name can capture.
        options.emit.interop_default_helper = std.fmt.bufPrint(&default_helper_buffer, "{s}.toDefault", .{import_binding.?}) catch return 1;
        options.emit.interop_star_helper = std.fmt.bufPrint(&star_helper_buffer, "{s}.toStar", .{import_binding.?}) catch return 1;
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

    const emitted = ts_driver.emitPreparedSource(compilation, options.emit) catch return 1;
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
        .is_esm = if (is_esm) 1 else 0,
        .top_await = if (top_await) 1 else 0,
    };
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
        .module_goal = true,
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .bind_only = true,
        .no_resolve = true,
        .no_lib = true,
        .emit = .{ .module_kind = .esm, .es_target = .esnext },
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
    static_imports_ptr: ?[*]u8 = null,
    static_imports_len: usize = 0,
    export_names_ptr: ?[*]u8 = null,
    export_names_len: usize = 0,
    star_exports_ptr: ?[*]u8 = null,
    star_exports_len: usize = 0,
    dynamic_imports_ptr: ?[*]u8 = null,
    dynamic_imports_len: usize = 0,
    requires_ptr: ?[*]u8 = null,
    requires_len: usize = 0,
    mappings_ptr: ?[*]u8 = null,
    mappings_len: usize = 0,
    error_ptr: ?[*]u8 = null,
    error_len: usize = 0,
    is_esm: u8 = 0,
    top_await: u8 = 0,
};

fn appendUniqueString(list: *std.ArrayListUnmanaged([]const u8), item: []const u8) !void {
    if (item.len == 0) return;
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, item)) return;
    }
    try list.append(c_alloc, item);
}

/// A `require()`/`import()` request with a literal specifier. `handled` is
/// true when the source catches a failure of every such request, in which case
/// an unresolvable target is left for run time instead of failing the build.
const BundleRequest = struct {
    specifier: []const u8,
    handled: bool,
};

fn appendBundleRequest(list: *std.ArrayListUnmanaged(BundleRequest), item: BundleRequest) !void {
    if (item.specifier.len == 0) return;
    for (list.items) |*existing| {
        if (!std.mem.eql(u8, existing.specifier, item.specifier)) continue;
        existing.handled = existing.handled and item.handled;
        return;
    }
    try list.append(c_alloc, item);
}

/// Mirrors Bun's `handles_import_errors`: `require()` inside a `try` block,
/// `await import()` inside a `try` block, `import().catch(...)` and
/// `import().then(ok, failed)`. A function boundary leaves the `try` scope.
fn importErrorsHandled(
    hir: *const hir_mod.Hir,
    interner: anytype,
    request: hir_mod.NodeId,
    is_import: bool,
) bool {
    var parent = hir.parentOf(request);
    if (is_import) {
        if (parent == hir_mod.none_node_id) return false;
        if (hir.kindOf(parent) == .member_access) {
            const member = hir_mod.memberOf(hir, parent);
            if (member.object != request) return false;
            const name = interner.get(member.name);
            if (std.mem.eql(u8, name, "catch")) return true;
            const call = hir.parentOf(parent);
            return std.mem.eql(u8, name, "then") and call != hir_mod.none_node_id and
                hir.kindOf(call) == .call_expr and hir_mod.callOf(hir, call).callee == parent and
                hir_mod.callArgs(hir, call).len > 1;
        }
        if (hir.kindOf(parent) != .await_expr) return false;
    }
    var child = request;
    while (parent != hir_mod.none_node_id) : ({
        child = parent;
        parent = hir.parentOf(parent);
    }) {
        switch (hir.kindOf(parent)) {
            .try_stmt => if (hir_mod.tryOf(hir, parent).block == child) return true,
            .fn_decl, .fn_expr, .arrow_fn => return false,
            else => {},
        }
    }
    return false;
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
    want_mappings: u8,
    out: *TranspileBundleModuleOut,
) callconv(.c) c_int {
    out.* = .{};
    const source = src_ptr[0..src_len];
    const path = path_ptr[0..path_len];
    const tsx = is_tsx != 0 or std.mem.endsWith(u8, path, ".tsx") or std.mem.endsWith(u8, path, ".jsx");
    var options: ts_driver.CompileOptions = .{
        .continue_on_error = false,
        .report_jsdoc_diagnostics = false,
        .module_goal = !isCommonJsPath(path),
        .is_tsx = tsx,
        .jsx_option_present = tsx,
        .importer_path = path,
        .emit = .{ .module_kind = .commonjs },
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
    const extension = std.fs.path.extension(path);
    var is_esm = std.mem.eql(u8, extension, ".mjs") or std.mem.eql(u8, extension, ".mts") or
        (top_await and !std.mem.eql(u8, extension, ".cjs") and !std.mem.eql(u8, extension, ".cts"));

    if (compilation.root != hir_mod.none_node_id) {
        for (hir_mod.blockStmts(&compilation.hir, compilation.root)) |statement| {
            const kind = compilation.hir.kindOf(statement);
            if (kind == .import_decl) {
                const imp = hir_mod.importOf(&compilation.hir, statement);
                if (imp.is_require_equals) continue;
                is_esm = true;
                if (!imp.is_type_only) {
                    const mod_spec = compilation.interner.get(imp.module);
                    imports.append(c_alloc, mod_spec) catch return 1;
                }
            } else if (kind == .export_decl) {
                const ex = hir_mod.exportOf(&compilation.hir, statement);
                if (ex.is_export_equals) continue;
                is_esm = true;
                if (ex.is_type_only) continue;
                const target = compilation.interner.get(ex.module);
                if (target.len != 0) imports.append(c_alloc, target) catch return 1;

                if (ex.is_default) {
                    appendUniqueString(&export_names, "default") catch return 1;
                    continue;
                }
                if (ex.decl != hir_mod.none_node_id) {
                    const dk = compilation.hir.kindOf(ex.decl);
                    switch (dk) {
                        .interface_decl, .type_alias_decl => {},
                        .fn_decl => {
                            const f = hir_mod.fnDeclOf(&compilation.hir, ex.decl);
                            if (f.body != hir_mod.none_node_id and f.name != hir_mod.none_node_id and compilation.hir.kindOf(f.name) == .identifier) {
                                appendUniqueString(&export_names, compilation.interner.get(hir_mod.identifierOf(&compilation.hir, f.name).name)) catch return 1;
                            }
                        },
                        .class_decl => {
                            const c = hir_mod.classOf(&compilation.hir, ex.decl);
                            if (c.name != hir_mod.none_node_id and compilation.hir.kindOf(c.name) == .identifier) {
                                appendUniqueString(&export_names, compilation.interner.get(hir_mod.identifierOf(&compilation.hir, c.name).name)) catch return 1;
                            }
                        },
                        .enum_decl => {
                            const e = hir_mod.enumOf(&compilation.hir, ex.decl);
                            if (e.name != hir_mod.none_node_id and compilation.hir.kindOf(e.name) == .identifier) {
                                appendUniqueString(&export_names, compilation.interner.get(hir_mod.identifierOf(&compilation.hir, e.name).name)) catch return 1;
                            }
                        },
                        .namespace_decl => {
                            const ns = hir_mod.namespaceOf(&compilation.hir, ex.decl);
                            if (!ns.is_ambient and !ns.is_string_named and ns.name != hir_mod.none_node_id and compilation.hir.kindOf(ns.name) == .identifier) {
                                const full = compilation.interner.get(hir_mod.identifierOf(&compilation.hir, ns.name).name);
                                const root_seg = if (std.mem.indexOfScalar(u8, full, '.')) |dot| full[0..dot] else full;
                                appendUniqueString(&export_names, root_seg) catch return 1;
                            }
                        },
                        .var_decl, .let_decl, .const_decl => {
                            const v = hir_mod.varDeclOf(&compilation.hir, ex.decl);
                            if (!v.is_ambient and v.name != hir_mod.none_node_id and compilation.hir.kindOf(v.name) == .identifier) {
                                appendUniqueString(&export_names, compilation.interner.get(hir_mod.identifierOf(&compilation.hir, v.name).name)) catch return 1;
                            }
                        },
                        else => {},
                    }
                    continue;
                }
                if (ex.is_namespace) {
                    const alias = compilation.interner.get(ex.namespace_alias);
                    if (alias.len > 0) {
                        appendUniqueString(&export_names, alias) catch return 1;
                    } else if (target.len > 0) {
                        appendUniqueString(&star_exports, target) catch return 1;
                    }
                    continue;
                }
                for (hir_mod.exportNamed(&compilation.hir, statement)) |spec| {
                    if (compilation.hir.kindOf(spec) != .import_specifier) continue;
                    const sp = hir_mod.importSpecifierOf(&compilation.hir, spec);
                    if (sp.is_type_only) continue;
                    appendUniqueString(&export_names, compilation.interner.get(sp.local)) catch return 1;
                }
            }
        }
    }

    // `import("literal")` and `require("literal")` targets belong to the
    // bundle graph too. Computed requests stay runtime lookups, as in Bun.
    var dynamic_imports: std.ArrayListUnmanaged(BundleRequest) = .empty;
    defer dynamic_imports.deinit(c_alloc);
    var requires: std.ArrayListUnmanaged(BundleRequest) = .empty;
    defer requires.deinit(c_alloc);
    for (compilation.hir.kinds.items, 0..) |kind, index| {
        if (kind != .call_expr) continue;
        const node: hir_mod.NodeId = @intCast(index);
        const callee = hir_mod.callOf(&compilation.hir, node).callee;
        if (callee == hir_mod.none_node_id or compilation.hir.kindOf(callee) != .identifier) continue;
        const callee_name = compilation.interner.get(hir_mod.identifierOf(&compilation.hir, callee).name);
        const is_import = std.mem.eql(u8, callee_name, "import");
        if (!is_import and !std.mem.eql(u8, callee_name, "require")) continue;
        const args = hir_mod.callArgs(&compilation.hir, node);
        if (args.len == 0 or compilation.hir.kindOf(args[0]) != .literal_string) continue;
        const literal = hir_mod.literalStringOf(&compilation.hir, args[0]);
        appendBundleRequest(if (is_import) &dynamic_imports else &requires, .{
            .specifier = compilation.interner.get(literal.value),
            .handled = importErrorsHandled(&compilation.hir, &compilation.interner, node, is_import),
        }) catch return 1;
    }

    const static_json = std.json.Stringify.valueAlloc(c_alloc, imports.items, .{}) catch return 1;
    errdefer c_alloc.free(static_json);
    const dynamic_json = std.json.Stringify.valueAlloc(c_alloc, dynamic_imports.items, .{}) catch return 1;
    errdefer c_alloc.free(dynamic_json);
    const requires_json = std.json.Stringify.valueAlloc(c_alloc, requires.items, .{}) catch return 1;
    errdefer c_alloc.free(requires_json);
    const exports_json = std.json.Stringify.valueAlloc(c_alloc, export_names.items, .{}) catch return 1;
    errdefer c_alloc.free(exports_json);
    const stars_json = std.json.Stringify.valueAlloc(c_alloc, star_exports.items, .{}) catch return 1;
    errdefer c_alloc.free(stars_json);

    var buffer: [80]u8 = undefined;
    var suffix: usize = 0;
    var meta_binding: []u8 = &.{};
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_import_meta_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            meta_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    errdefer c_alloc.free(meta_binding);
    options.emit.import_meta_binding = meta_binding;

    suffix = 0;
    var dynamic_binding: []u8 = &.{};
    while (true) : (suffix += 1) {
        const name = std.fmt.bufPrint(&buffer, "__home_dynamic_import_{d}", .{suffix}) catch return 1;
        if (compilation.interner.lookup(name) == null) {
            dynamic_binding = c_alloc.dupe(u8, name) catch return 1;
            break;
        }
    }
    errdefer c_alloc.free(dynamic_binding);
    options.emit.commonjs_dynamic_import_binding = dynamic_binding;

    var module_binding: ?[]u8 = null;
    errdefer if (module_binding) |b| c_alloc.free(b);
    var default_helper_buffer: [96]u8 = undefined;
    var star_helper_buffer: [96]u8 = undefined;
    var import_binding: ?[]u8 = null;
    errdefer if (import_binding) |b| c_alloc.free(b);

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
        options.emit.hoist_cjs_function_exports = true;
        // Reached through the import binding, which no source name can capture.
        options.emit.interop_default_helper = std.fmt.bufPrint(&default_helper_buffer, "{s}.toDefault", .{import_binding.?}) catch return 1;
        options.emit.interop_star_helper = std.fmt.bufPrint(&star_helper_buffer, "{s}.toStar", .{import_binding.?}) catch return 1;
    }

    var source_map = ts_emit.SourceMap.init(c_alloc, "");
    defer source_map.deinit();
    if (want_mappings != 0) {
        options.emit.source_map = &source_map;
        options.emit.source_map_src_idx = source_map.addSource("", null) catch return 1;
    }

    const emitted = ts_driver.emitPreparedSource(compilation, options.emit) catch |err| {
        if (c_alloc.dupe(u8, @errorName(err))) |msg| {
            out.error_ptr = msg.ptr;
            out.error_len = msg.len;
        } else |_| {}
        return 1;
    };

    var mappings: ?[]u8 = null;
    if (want_mappings != 0) mappings = source_map.toMappings() catch return 1;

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
        .static_imports_ptr = static_json.ptr,
        .static_imports_len = static_json.len,
        .export_names_ptr = exports_json.ptr,
        .export_names_len = exports_json.len,
        .star_exports_ptr = stars_json.ptr,
        .star_exports_len = stars_json.len,
        .dynamic_imports_ptr = dynamic_json.ptr,
        .dynamic_imports_len = dynamic_json.len,
        .requires_ptr = requires_json.ptr,
        .requires_len = requires_json.len,
        .mappings_ptr = if (mappings) |m| m.ptr else null,
        .mappings_len = if (mappings) |m| m.len else 0,
        .is_esm = if (is_esm) 1 else 0,
        .top_await = if (top_await) 1 else 0,
    };
    return 0;
}
