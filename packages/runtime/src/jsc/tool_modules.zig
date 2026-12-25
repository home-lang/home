//! CommonJS module loading for Home repository tools.
//!
//! Resolution and TypeScript emission stay in Home. JavaScript glue owns the
//! CommonJS cache and cycle behavior so both zig-js and JSC execute identical
//! emitted sources without inheriting Node or Bun at runtime.

const std = @import("std");
const bun = @import("bun");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const standalone = @import("tool_standalone.zig");
const extern_fns = @import("extern_fns.zig");
const opaques = @import("opaques.zig");
const package_exports = @import("tool_package_exports.zig");
const source_positions = @import("tool_source_positions.zig");

const TranspileModuleOut = extern struct {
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
    mappings_ptr: ?[*]u8 = null,
    mappings_len: usize = 0,
    error_ptr: ?[*]u8 = null,
    error_len: usize = 0,
    is_esm: u8 = 0,
    top_await: u8 = 0,
};

const TranspileBundleModuleOut = extern struct {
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

const JsxOptions = extern struct {
    runtime: enum(u8) { classic, automatic, automatic_dev, _ } = .automatic_dev,
    factory_ptr: ?[*]const u8 = null,
    factory_len: usize = 0,
    fragment_ptr: ?[*]const u8 = null,
    fragment_len: usize = 0,
    source_ptr: ?[*]const u8 = null,
    source_len: usize = 0,

    fn init(runtime: @FieldType(JsxOptions, "runtime"), factory: ?[]const u8, fragment: ?[]const u8, source: ?[]const u8) JsxOptions {
        var options: JsxOptions = .{ .runtime = runtime };
        if (factory) |text| {
            options.factory_ptr = text.ptr;
            options.factory_len = text.len;
        }
        if (fragment) |text| {
            options.fragment_ptr = text.ptr;
            options.fragment_len = text.len;
        }
        if (source) |text| {
            options.source_ptr = text.ptr;
            options.source_len = text.len;
        }
        return options;
    }
};

extern fn home_tsc_transpile_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    jsx: ?*const JsxOptions,
    out: *TranspileModuleOut,
) callconv(.c) c_int;
extern fn home_tsc_transpile_bundle_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
    is_tsx: u8,
    want_mappings: u8,
    jsx: ?*const JsxOptions,
    out: *TranspileBundleModuleOut,
) callconv(.c) c_int;
extern fn home_tsc_transpile_esm_source_ex(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    trim_unused: u8,
    jsx: ?*const JsxOptions,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;
extern fn home_tsc_scan_source(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    trim_unused: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;
extern fn home_tsc_free_bytes(ptr: ?[*]u8, len: usize) callconv(.c) void;

const JSValue = opaques.JSValue;
const JSContextRef = opaques.JSContextRef;
const JSObject = opaques.JSObject;
const JSGlobalObject = opaques.JSGlobalObject;
const g_io = std.Io.Threaded.global_single_threaded.io();

// Native filenames participate in lookup, but never in source evaluation.
const extensions = [_][]const u8{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs", ".json", ".node" };

fn valueToOwnedUtf8(ctx: *JSContextRef, value: *JSValue, allocator: std.mem.Allocator) ?[]u8 {
    const string = extern_fns.JSValueToStringCopy(ctx, value, null) orelse return null;
    defer extern_fns.JSStringRelease(string);
    const capacity = extern_fns.JSStringGetLength(string) * 4 + 1;
    const buffer = allocator.alloc(u8, capacity) catch return null;
    defer allocator.free(buffer);
    const written = extern_fns.JSStringGetUTF8CString(string, buffer.ptr, buffer.len);
    const end = if (written > 0) written - 1 else 0;
    return allocator.dupe(u8, buffer[0..end]) catch null;
}

fn stringValue(ctx: *JSContextRef, text: []const u8) ?*JSValue {
    const allocator = std.heap.smp_allocator;
    const string = evaluate.createUtf8String(allocator, text) catch return null;
    defer extern_fns.JSStringRelease(string);
    return extern_fns.JSValueMakeString(ctx, string);
}

fn setProperty(ctx: *JSContextRef, object: *JSObject, name: []const u8, value: ?*JSValue) void {
    const allocator = std.heap.page_allocator;
    const name_z = bun.dupeZ(allocator, u8, name) catch return;
    defer allocator.free(name_z);
    const string = extern_fns.JSStringCreateWithUTF8CString(name_z.ptr) orelse return;
    defer extern_fns.JSStringRelease(string);
    extern_fns.JSObjectSetProperty(ctx, object, string, value, 0, null);
}

fn isFile(path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(g_io, path, .{}) catch return false;
    return stat.kind == .file;
}

fn isDirectory(path: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(g_io, path, .{}) catch return false;
    dir.close(g_io);
    return true;
}

fn resolvedFile(allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
    if (!isFile(path)) return null;
    const canonical = std.Io.Dir.cwd().realPathFileAlloc(g_io, path, allocator) catch return null;
    defer allocator.free(canonical);
    return allocator.dupe(u8, canonical) catch null;
}

fn tryWithExtensions(allocator: std.mem.Allocator, base: []const u8) ?[]u8 {
    if (resolvedFile(allocator, base)) |path| return path;
    // CommonJS LOAD_AS_FILE appends supported source suffixes even when the
    // requested basename contains dots (e.g. module.compiled.js). Keep an
    // existing exact filename first, and preserve Home's extension priority.
    // https://nodejs.org/api/modules.html#all-together
    for (extensions) |extension| {
        const candidate = std.mem.concat(allocator, u8, &.{ base, extension }) catch return null;
        defer allocator.free(candidate);
        if (resolvedFile(allocator, candidate)) |path| return path;
    }
    // Source packages can spell imports using the emitted JavaScript suffix.
    // Bun keeps exact/appended files first, then substitutes source extensions;
    // its mjs/cjs substitutions apply only outside node_modules (including cjs
    // in the executed Bun1.4.4 controls). Package imports/exports keep their
    // separate exact-target validation and are not routed here.
    // https://bun.sh/docs/runtime/module-resolution
    const extension = std.fs.path.extension(base);
    var in_node_modules = false;
    var components = std.mem.tokenizeAny(u8, base, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "node_modules")) in_node_modules = true;
    }
    const replacements: []const []const u8 = if (std.mem.eql(u8, extension, ".js") or std.mem.eql(u8, extension, ".jsx"))
        &.{ ".ts", ".tsx" }
    else if (!in_node_modules and std.mem.eql(u8, extension, ".mjs"))
        &.{".mts"}
    else if (!in_node_modules and std.mem.eql(u8, extension, ".cjs"))
        &.{".cts"}
    else
        &.{};
    for (replacements) |replacement| {
        const candidate = std.mem.concat(allocator, u8, &.{ base[0 .. base.len - extension.len], replacement }) catch return null;
        defer allocator.free(candidate);
        if (resolvedFile(allocator, candidate)) |path| return path;
    }
    return null;
}

fn packageMain(allocator: std.mem.Allocator, directory: []const u8) ?[]u8 {
    const package_path = std.fs.path.join(allocator, &.{ directory, "package.json" }) catch return null;
    defer allocator.free(package_path);
    const source = std.Io.Dir.cwd().readFileAlloc(g_io, package_path, allocator, .limited(1024 * 1024)) catch return null;
    defer allocator.free(source);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const main_value = parsed.value.object.get("main") orelse parsed.value.object.get("module") orelse return null;
    if (main_value != .string or main_value.string.len == 0) return null;
    return std.fs.path.join(allocator, &.{ directory, main_value.string }) catch null;
}

fn tryPath(allocator: std.mem.Allocator, base: []const u8) ?[]u8 {
    if (tryWithExtensions(allocator, base)) |path| return path;
    if (!isDirectory(base)) return null;
    if (packageMain(allocator, base)) |main_path| {
        defer allocator.free(main_path);
        if (!std.mem.eql(u8, main_path, base)) {
            if (tryWithExtensions(allocator, main_path)) |path| return path;
            if (isDirectory(main_path)) {
                for (extensions) |extension| {
                    const index_name = std.mem.concat(allocator, u8, &.{ "index", extension }) catch return null;
                    defer allocator.free(index_name);
                    const candidate = std.fs.path.join(allocator, &.{ main_path, index_name }) catch return null;
                    defer allocator.free(candidate);
                    if (resolvedFile(allocator, candidate)) |path| return path;
                }
            }
        }
    }
    for (extensions) |extension| {
        const index_name = std.mem.concat(allocator, u8, &.{ "index", extension }) catch return null;
        defer allocator.free(index_name);
        const candidate = std.fs.path.join(allocator, &.{ base, index_name }) catch return null;
        defer allocator.free(candidate);
        if (resolvedFile(allocator, candidate)) |path| return path;
    }
    return null;
}

fn resolvePackageImport(allocator: std.mem.Allocator, specifier: []const u8, parent_dir: []const u8, mode: package_exports.Mode, conditions: []const []const u8) !?[]u8 {
    if (specifier.len < 2 or specifier[1] == '/') return error.InvalidModuleSpecifier;
    var search_dir = try std.fs.path.resolve(allocator, &.{parent_dir});
    defer allocator.free(search_dir);
    while (true) {
        // Node's LOOKUP_PACKAGE_SCOPE stops at the nearest package.json and
        // never inherits a repository's private imports through node_modules.
        // https://nodejs.org/api/packages.html#subpath-imports
        if (std.mem.eql(u8, std.fs.path.basename(search_dir), "node_modules")) return null;
        const package_path = try std.fs.path.join(allocator, &.{ search_dir, "package.json" });
        defer allocator.free(package_path);
        if (isFile(package_path)) {
            const source = std.Io.Dir.cwd().readFileAlloc(g_io, package_path, allocator, .limited(1024 * 1024)) catch return error.InvalidPackageConfig;
            defer allocator.free(source);
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch return error.InvalidPackageConfig;
            defer parsed.deinit();
            if (parsed.value != .object) return error.InvalidPackageConfig;
            const imports = parsed.value.object.get("imports") orelse return null;
            if (imports != .object) return null;
            const resolved_target = package_exports.resolveImportWithConditions(allocator, imports, specifier, mode, conditions) catch |err| switch (err) {
                error.PackageImportNotDefined => return null,
                else => return err,
            };
            switch (resolved_target) {
                .local => |relative| {
                    defer allocator.free(relative);
                    const candidate = try std.fs.path.join(allocator, &.{ search_dir, relative });
                    defer allocator.free(candidate);
                    // Import targets are exact files: no extension or directory-main
                    // fallback may turn a missing/blocked target into another module.
                    return resolvedFile(allocator, candidate);
                },
                .package => |pkg_spec| {
                    defer allocator.free(pkg_spec);
                    return try resolvePackage(allocator, pkg_spec, search_dir, mode, conditions);
                },
            }
        }
        const next = std.fs.path.dirname(search_dir) orelse return null;
        if (std.mem.eql(u8, next, search_dir)) return null;
        const replacement = try allocator.dupe(u8, next);
        allocator.free(search_dir);
        search_dir = replacement;
    }
}

const PackageExport = union(enum) { absent, path: []u8 };

fn packageExport(allocator: std.mem.Allocator, directory: []const u8, subpath: []const u8, mode: package_exports.Mode, conditions: []const []const u8, self_name: ?[]const u8) !PackageExport {
    const package_path = try std.fs.path.join(allocator, &.{ directory, "package.json" });
    defer allocator.free(package_path);
    const source = std.Io.Dir.cwd().readFileAlloc(g_io, package_path, allocator, .limited(1024 * 1024)) catch |err| {
        if (err == error.FileNotFound) return .absent;
        return error.InvalidPackageConfig;
    };
    defer allocator.free(source);
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, source, .{}) catch return error.InvalidPackageConfig;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidPackageConfig;
    if (self_name) |expected| {
        const name = parsed.value.object.get("name") orelse return .absent;
        if (name != .string or !std.mem.eql(u8, name.string, expected)) return .absent;
    }
    const exports = parsed.value.object.get("exports") orelse return .absent;
    // Node's package reader ignores null/primitive fields other than strings.
    // Invalid nested targets still fail PACKAGE_TARGET_RESOLVE.
    if (exports != .string and exports != .object and exports != .array) return .absent;
    const relative = try package_exports.resolveWithConditions(allocator, exports, subpath, mode, conditions);
    defer allocator.free(relative);
    const target = try std.fs.path.join(allocator, &.{ directory, relative });
    defer allocator.free(target);
    // Exports selects an exact file, never extension/index/array fallbacks
    // chosen by filesystem existence. A missing selected target stays failed.
    return .{ .path = resolvedFile(allocator, target) orelse return error.ExportedFileNotFound };
}

fn resolvePackage(allocator: std.mem.Allocator, specifier: []const u8, parent_dir: []const u8, mode: package_exports.Mode, conditions: []const []const u8) !?[]u8 {
    const first_slash = std.mem.findScalar(u8, specifier, '/');
    const name_end = if (specifier[0] == '@') blk: {
        const scope_end = first_slash orelse return error.InvalidModuleSpecifier;
        if (scope_end < 2 or scope_end + 1 == specifier.len) return error.InvalidModuleSpecifier;
        break :blk if (std.mem.findScalar(u8, specifier[scope_end + 1 ..], '/')) |offset| scope_end + 1 + offset else specifier.len;
    } else first_slash orelse specifier.len;
    const name = specifier[0..name_end];
    if (name[0] == '.' or name[name.len - 1] == '/' or std.mem.findAny(u8, name, "\\%") != null) return error.InvalidModuleSpecifier;
    const subpath = if (name_end == specifier.len) try allocator.dupe(u8, ".") else try std.mem.concat(allocator, u8, &.{ ".", specifier[name_end..] });
    defer allocator.free(subpath);
    var search_dir = try std.fs.path.resolve(allocator, &.{parent_dir});
    defer allocator.free(search_dir);
    // PACKAGE_SELF_RESOLVE uses only the nearest package scope and only when
    // its name matches and exports exists. It cannot inherit a parent's name.
    var scope = try allocator.dupe(u8, search_dir);
    defer allocator.free(scope);
    while (!std.mem.eql(u8, std.fs.path.basename(scope), "node_modules")) {
        const manifest = try std.fs.path.join(allocator, &.{ scope, "package.json" });
        defer allocator.free(manifest);
        if (isFile(manifest)) {
            switch (try packageExport(allocator, scope, subpath, mode, conditions, name)) {
                .path => |path| return path,
                .absent => break,
            }
        }
        const next = std.fs.path.dirname(scope) orelse break;
        if (std.mem.eql(u8, next, scope)) break;
        const replacement = try allocator.dupe(u8, next);
        allocator.free(scope);
        scope = replacement;
    }
    while (true) {
        const directory = try std.fs.path.join(allocator, &.{ search_dir, "node_modules", name });
        defer allocator.free(directory);
        if (isDirectory(directory)) {
            switch (try packageExport(allocator, directory, subpath, mode, conditions, null)) {
                .path => |path| return path,
                .absent => {
                    const candidate = try std.fs.path.join(allocator, &.{ search_dir, "node_modules", specifier });
                    defer allocator.free(candidate);
                    return tryPath(allocator, candidate);
                },
            }
        }
        const next = std.fs.path.dirname(search_dir) orelse break;
        if (std.mem.eql(u8, next, search_dir)) break;
        const replacement = try allocator.dupe(u8, next);
        allocator.free(search_dir);
        search_dir = replacement;
    }
    return null;
}

fn resolveModule(allocator: std.mem.Allocator, specifier: []const u8, parent_path: []const u8, mode: package_exports.Mode, conditions: []const []const u8, allow_dot_dir: bool) !?[]u8 {
    if (specifier.len == 0) return null;
    const parent_dir = if (parent_path.len == 0)
        "."
    else
        std.fs.path.dirname(parent_path) orelse ".";
    if (specifier[0] == '#') return resolvePackageImport(allocator, specifier, parent_dir, mode, conditions);
    // CommonJS LOAD_AS_DIRECTORY accepts the exact current/parent names too.
    // Compat mode (Bun/bundler semantics) also permits `.` / `..` ESM directory imports.
    const dot_directory = (mode == .require or allow_dot_dir) and
        (std.mem.eql(u8, specifier, ".") or std.mem.eql(u8, specifier, ".."));
    const path_like = dot_directory or std.fs.path.isAbsolute(specifier) or
        std.mem.startsWith(u8, specifier, "./") or
        std.mem.startsWith(u8, specifier, "../");
    if (path_like) {
        const candidate = if (std.fs.path.isAbsolute(specifier))
            allocator.dupe(u8, specifier) catch return null
        else
            std.fs.path.join(allocator, &.{ parent_dir, specifier }) catch return null;
        defer allocator.free(candidate);
        return tryPath(allocator, candidate);
    }

    // Entry paths commonly arrive as repository-relative names rather than
    // `./name`; resolve those before applying package lookup semantics.
    if (parent_path.len == 0) {
        if (tryPath(allocator, specifier)) |path| return path;
    }

    return resolvePackage(allocator, specifier, parent_dir, mode, conditions);
}

/// Every JSX element has one of these; most scripts have neither.
fn mayContainJsx(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "/>") != null or std.mem.indexOf(u8, source, "</") != null;
}

/// Set once, before any module is loaded.
var g_tsconfig_override: []const u8 = "";
var g_runtime_jsx: JsxOptions = .{};
var g_runtime_jsx_state: std.atomic.Value(u8) = .init(0);

/// As in Bun, one tsconfig.json decides for everything a process runs: the one
/// in the directory it was started in.
fn runtimeJsx() *const JsxOptions {
    if (g_runtime_jsx_state.cmpxchgStrong(0, 1, .acquire, .acquire)) |state| {
        if (state != 2) while (g_runtime_jsx_state.load(.acquire) != 2) std.atomic.spinLoopHint();
        return &g_runtime_jsx;
    }
    // Lives as long as the process does.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    const settings = @import("tool_paths.zig").jsxSettings(std.heap.smp_allocator, arena.allocator(), ".", false, g_tsconfig_override);
    const production = if (std.c.getenv("NODE_ENV")) |value| std.mem.eql(u8, std.mem.span(value), "production") else false;
    g_runtime_jsx = .init(switch (settings.mode orelse .react_jsxdev) {
        .react => .classic,
        .react_jsx => .automatic,
        else => if (production) .automatic else .automatic_dev,
    }, settings.factory, settings.fragment, settings.import_source);
    g_runtime_jsx_state.store(2, .release);
    return &g_runtime_jsx;
}

/// What a build or `new Bun.Transpiler()` says about JSX itself.
const JsxChoice = struct {
    runtime: ?[]const u8 = null,
    factory: ?[]const u8 = null,
    fragment: ?[]const u8 = null,
    importSource: ?[]const u8 = null,
    production: bool = false,
};

/// The options for one file. With a `path`, what the closest tsconfig.json says
/// comes before what `json` does, as in Bun.
fn chosenJsx(arena: std.mem.Allocator, json: []const u8, path: ?[]const u8) JsxOptions {
    const choice = if (json.len == 0) JsxChoice{} else std.json.parseFromSliceLeaky(JsxChoice, arena, json, .{ .ignore_unknown_fields = true }) catch JsxChoice{};
    const Settings = @import("tool_paths.zig").Jsx;
    const settings: Settings = if (path) |file|
        @import("tool_paths.zig").jsxSettings(std.heap.smp_allocator, arena, std.fs.path.dirname(file) orelse ".", true, g_tsconfig_override)
    else
        .{};
    const classic = if (settings.mode) |mode| mode == .react else if (choice.runtime) |name| std.mem.eql(u8, name, "classic") else false;
    return .init(
        if (classic) .classic else if (choice.production) .automatic else .automatic_dev,
        settings.factory orelse choice.factory,
        settings.fragment orelse choice.fragment,
        settings.import_source orelse choice.importSource,
    );
}

/// Null when nothing could be emitted, with the reason in `failure` if the
/// source is at fault.
fn emitModule(allocator: std.mem.Allocator, source: []const u8, path: []const u8, failure: *?[]u8, meta_binding: *?[]u8, module_binding: *?[]u8, import_binding: *?[]u8, dynamic_binding: *?[]u8, eval_deps_binding: *?[]u8, is_esm: *bool, top_await: *bool, static_imports: *?[]u8) ?[]u8 {
    meta_binding.* = null;
    module_binding.* = null;
    import_binding.* = null;
    dynamic_binding.* = null;
    eval_deps_binding.* = null;
    is_esm.* = false;
    top_await.* = false;
    static_imports.* = null;
    if (std.mem.eql(u8, std.fs.path.extension(path), ".json"))
        return allocator.dupe(u8, source) catch null;
    var out: TranspileModuleOut = .{};
    if (home_tsc_transpile_module(source.ptr, source.len, path.ptr, path.len, if (mayContainJsx(source)) runtimeJsx() else null, &out) != 0) {
        defer home_tsc_free_bytes(out.error_ptr, out.error_len);
        if (out.error_ptr) |text| failure.* = allocator.dupe(u8, text[0..out.error_len]) catch null;
        return null;
    }
    defer {
        home_tsc_free_bytes(out.emitted_ptr, out.emitted_len);
        home_tsc_free_bytes(out.mappings_ptr, out.mappings_len);
        home_tsc_free_bytes(out.meta_ptr, out.meta_len);
        home_tsc_free_bytes(out.module_ptr, out.module_len);
        home_tsc_free_bytes(out.import_ptr, out.import_len);
        home_tsc_free_bytes(out.dynamic_ptr, out.dynamic_len);
        home_tsc_free_bytes(out.eval_deps_ptr, out.eval_deps_len);
        home_tsc_free_bytes(out.static_imports_ptr, out.static_imports_len);
    }
    const emitted_p = out.emitted_ptr orelse return null;
    is_esm.* = out.is_esm != 0;
    top_await.* = out.top_await != 0;
    // `evaluate` in tool_modules.js puts a header and, for a module, two more lines first.
    if (out.mappings_ptr) |p| source_positions.remember(path, p[0..out.mappings_len], if (is_esm.*) 3 else 1);
    if (out.meta_ptr) |p| meta_binding.* = allocator.dupe(u8, p[0..out.meta_len]) catch return null;
    if (out.module_ptr) |p| module_binding.* = allocator.dupe(u8, p[0..out.module_len]) catch return null;
    if (out.import_ptr) |p| import_binding.* = allocator.dupe(u8, p[0..out.import_len]) catch return null;
    if (out.dynamic_ptr) |p| dynamic_binding.* = allocator.dupe(u8, p[0..out.dynamic_len]) catch return null;
    if (out.eval_deps_ptr) |p| eval_deps_binding.* = allocator.dupe(u8, p[0..out.eval_deps_len]) catch return null;
    if (out.static_imports_ptr) |p| static_imports.* = allocator.dupe(u8, p[0..out.static_imports_len]) catch return null;
    return allocator.dupe(u8, emitted_p[0..out.emitted_len]) catch null;
}

/// What the loader makes a SyntaxError of, or null for any other failure.
fn syntaxFailure(ctx: *JSContextRef, path: []const u8, failure: ?[]const u8) ?*JSValue {
    const text = failure orelse return extern_fns.JSValueMakeNull(ctx);
    const object = extern_fns.JSObjectMake(ctx, null, null) orelse return extern_fns.JSValueMakeNull(ctx);
    setProperty(ctx, object, "path", stringValue(ctx, path));
    setProperty(ctx, object, "syntaxError", stringValue(ctx, text));
    return @ptrCast(object);
}

fn resolveModuleNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    const c = ctx orelse return null;
    if (argument_count < 2 or arguments[0] == null or arguments[1] == null)
        return extern_fns.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;
    const specifier = valueToOwnedUtf8(c, arguments[0].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(specifier);
    const parent_path = valueToOwnedUtf8(c, arguments[1].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(parent_path);
    const tsconfig_override = if (argument_count > 6 and arguments[6] != null and extern_fns.JSValueIsString(c, arguments[6]))
        valueToOwnedUtf8(c, arguments[6].?, allocator) orelse return extern_fns.JSValueMakeNull(c)
    else
        allocator.dupe(u8, "") catch return extern_fns.JSValueMakeNull(c);
    defer allocator.free(tsconfig_override);
    const alias = @import("tool_paths.zig").resolveWithOverride(allocator, specifier, parent_path, tsconfig_override, tryPath) catch |err| {
        const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
        setProperty(c, object, "error", stringValue(c, @errorName(err)));
        setProperty(c, object, "code", stringValue(c, "ERR_HOME_TSCONFIG"));
        return @ptrCast(object);
    };
    // The install closure retains this immutable JSON string per realm. No
    // process-global conditions or mutable public process flags affect resolution.
    const conditions_json = if (argument_count > 4 and arguments[4] != null)
        valueToOwnedUtf8(c, arguments[4].?, allocator) orelse return extern_fns.JSValueMakeNull(c)
    else
        allocator.dupe(u8, "[]") catch return extern_fns.JSValueMakeNull(c);
    defer allocator.free(conditions_json);
    const conditions = std.json.parseFromSlice([]const []const u8, allocator, conditions_json, .{}) catch
        return extern_fns.JSValueMakeNull(c);
    defer conditions.deinit();
    const mode: package_exports.Mode = if (argument_count > 3 and arguments[3] != null and extern_fns.JSValueToBoolean(c, arguments[3])) .import else .require;
    const allow_dot_dir = argument_count > 5 and arguments[5] != null and extern_fns.JSValueToBoolean(c, arguments[5]);
    const path = alias orelse (resolveModule(allocator, specifier, parent_path, mode, conditions.value, allow_dot_dir) catch |err| {
        const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
        setProperty(c, object, "error", stringValue(c, @errorName(err)));
        const code = if (err == error.ExportedFileNotFound and mode == .import) "ERR_MODULE_NOT_FOUND" else package_exports.code(err);
        setProperty(c, object, "code", stringValue(c, code));
        return @ptrCast(object);
    }) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(path);
    // require.resolve must neither read nor parse/evaluate the target. It can
    // resolve a file containing invalid JavaScript or non-JavaScript assets.
    if (argument_count > 2 and arguments[2] != null and extern_fns.JSValueToBoolean(c, arguments[2])) {
        const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
        setProperty(c, object, "path", stringValue(c, path));
        return @ptrCast(object);
    }
    // A native addon can resolve without being executable by this host. Refuse
    // before reading its bytes: treating .node as TS can execute source text or
    // turn a binary into misleading parser errors and incomplete module state.
    if (std.mem.eql(u8, std.fs.path.extension(path), ".node")) {
        const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
        setProperty(c, object, "error", stringValue(c, "NativeAddonUnsupported: Home cannot execute .node native addons"));
        setProperty(c, object, "code", stringValue(c, "ERR_HOME_UNSUPPORTED_NATIVE_ADDON"));
        return @ptrCast(object);
    }
    const source = std.Io.Dir.cwd().readFileAlloc(g_io, path, allocator, std.Io.Limit.unlimited) catch
        return extern_fns.JSValueMakeNull(c);
    defer allocator.free(source);
    var meta_binding: ?[]u8 = null;
    var module_binding: ?[]u8 = null;
    var import_binding: ?[]u8 = null;
    var dynamic_binding: ?[]u8 = null;
    var eval_deps_binding: ?[]u8 = null;
    defer if (eval_deps_binding) |name| allocator.free(name);
    defer if (dynamic_binding) |name| allocator.free(name);
    defer if (import_binding) |name| allocator.free(name);
    var is_esm = false;
    var top_await = false;
    var static_imports: ?[]u8 = null;
    defer if (static_imports) |json| allocator.free(json);
    defer if (meta_binding) |name| allocator.free(name);
    defer if (module_binding) |name| allocator.free(name);
    var failure: ?[]u8 = null;
    defer if (failure) |text| allocator.free(text);
    const emitted = emitModule(allocator, source, path, &failure, &meta_binding, &module_binding, &import_binding, &dynamic_binding, &eval_deps_binding, &is_esm, &top_await, &static_imports) orelse return syntaxFailure(c, path, failure);
    defer allocator.free(emitted);

    const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
    setProperty(c, object, "path", stringValue(c, path));
    setProperty(c, object, "source", stringValue(c, emitted));
    if (meta_binding) |name| setProperty(c, object, "metaBinding", stringValue(c, name));
    if (module_binding) |name| setProperty(c, object, "moduleBinding", stringValue(c, name));
    if (import_binding) |name| setProperty(c, object, "importBinding", stringValue(c, name));
    if (dynamic_binding) |name| setProperty(c, object, "dynamicImportBinding", stringValue(c, name));
    if (eval_deps_binding) |name| setProperty(c, object, "evalDepsBinding", stringValue(c, name));
    setProperty(c, object, "esModule", extern_fns.JSValueMakeBoolean(c, is_esm));
    setProperty(c, object, "topLevelAwait", extern_fns.JSValueMakeBoolean(c, top_await));
    if (static_imports) |json| setProperty(c, object, "staticImports", stringValue(c, json));
    setProperty(c, object, "format", stringValue(c, if (std.mem.eql(u8, std.fs.path.extension(path), ".json")) "json" else "commonjs"));
    return @ptrCast(object);
}

// Parse/emit an in-memory TypeScript module without resolving imports, checking
// types or executing its body. This is deliberately separate from emitModule's
// CommonJS host linkage: callers need ordinary ESM output for generated code.
/// The string at `index`, or nothing.
fn optionalText(c: *JSContextRef, count: usize, args: [*c]const ?*JSValue, index: usize, allocator: std.mem.Allocator) []const u8 {
    if (count <= index or args[index] == null or !extern_fns.JSValueIsString(c, args[index])) return "";
    return valueToOwnedUtf8(c, args[index].?, allocator) orelse "";
}

/// `(source, isTsx, trimUnusedImports, jsx)` gives the module as JavaScript.
fn transformTypeScriptNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    return transformSource(ctx orelse return null, count, args, false);
}

/// `(request)` answers one stylesheet request; both are JSON (see
/// `tool_css_link.zig`). Null means that the request itself was malformed.
fn stylesheetNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null or !extern_fns.JSValueIsString(c, args[0])) return extern_fns.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;
    const request = valueToOwnedUtf8(c, args[0].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(request);
    const answer = @import("tool_css").run(allocator, request) catch return extern_fns.JSValueMakeNull(c);
    defer allocator.free(answer);
    return stringValue(c, answer);
}

/// `(source, isTsx, trimUnusedImports)` gives its imports and exports as JSON.
fn scanSourceNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    return transformSource(ctx orelse return null, count, args, true);
}

fn transformSource(c: *JSContextRef, count: usize, args: [*c]const ?*JSValue, scan: bool) ?*JSValue {
    if (count < 1 or args[0] == null or !extern_fns.JSValueIsString(c, args[0])) return extern_fns.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const source = valueToOwnedUtf8(c, args[0].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(source);
    const is_tsx: u8 = if (count > 1 and args[1] != null and extern_fns.JSValueToBoolean(c, args[1])) 1 else 0;
    const trim: u8 = if (count > 2 and args[2] != null and extern_fns.JSValueToBoolean(c, args[2])) 1 else 0;
    const result = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    const rc = if (scan) home_tsc_scan_source(source.ptr, source.len, is_tsx, trim, &out_ptr, &out_len) else blk: {
        const jsx = chosenJsx(arena.allocator(), optionalText(c, count, args, 3, arena.allocator()), null);
        break :blk home_tsc_transpile_esm_source_ex(source.ptr, source.len, is_tsx, trim, &jsx, &out_ptr, &out_len);
    };
    defer home_tsc_free_bytes(out_ptr, out_len);
    const out_slice: []const u8 = if (out_ptr) |p| p[0..out_len] else "";
    if (rc == 1) {
        setProperty(c, result, "syntax", stringValue(c, out_slice));
        return @ptrCast(result);
    }
    if (rc != 0) {
        setProperty(c, result, "error", stringValue(c, if (out_slice.len > 0) out_slice else "TranspileFailed"));
        return @ptrCast(result);
    }
    setProperty(c, result, "source", stringValue(c, out_slice));
    return @ptrCast(result);
}

// System JSC does not retain eval sourceURL directives in Error.stack.
// Its public evaluator supplies the same generated-source URL explicitly.
fn evaluateModuleNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    if (argument_count != 2 or arguments[0] == null or arguments[1] == null) return null;
    const source = extern_fns.JSValueToStringCopy(c, arguments[0].?, exception) orelse return null;
    defer extern_fns.JSStringRelease(source);
    const url = extern_fns.JSValueToStringCopy(c, arguments[1].?, exception) orelse return null;
    defer extern_fns.JSStringRelease(url);
    return extern_fns.JSEvaluateScript(c, source, null, url, 1, exception);
}

fn transpileVirtualModuleNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    if (argument_count < 2 or arguments[0] == null or arguments[1] == null) return extern_fns.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;
    const source = valueToOwnedUtf8(c, arguments[0].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(source);
    const path = valueToOwnedUtf8(c, arguments[1].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(path);
    var meta_binding: ?[]u8 = null;
    var module_binding: ?[]u8 = null;
    var import_binding: ?[]u8 = null;
    var dynamic_binding: ?[]u8 = null;
    var eval_deps_binding: ?[]u8 = null;
    defer if (eval_deps_binding) |name| allocator.free(name);
    defer if (dynamic_binding) |name| allocator.free(name);
    defer if (import_binding) |name| allocator.free(name);
    defer if (meta_binding) |name| allocator.free(name);
    defer if (module_binding) |name| allocator.free(name);
    var is_esm = false;
    var top_await = false;
    var static_imports: ?[]u8 = null;
    defer if (static_imports) |json| allocator.free(json);
    var failure: ?[]u8 = null;
    defer if (failure) |text| allocator.free(text);
    const emitted = emitModule(allocator, source, path, &failure, &meta_binding, &module_binding, &import_binding, &dynamic_binding, &eval_deps_binding, &is_esm, &top_await, &static_imports) orelse return syntaxFailure(c, path, failure);
    defer allocator.free(emitted);
    const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
    setProperty(c, object, "path", stringValue(c, path));
    setProperty(c, object, "source", stringValue(c, emitted));
    if (meta_binding) |name| setProperty(c, object, "metaBinding", stringValue(c, name));
    if (module_binding) |name| setProperty(c, object, "moduleBinding", stringValue(c, name));
    if (import_binding) |name| setProperty(c, object, "importBinding", stringValue(c, name));
    if (dynamic_binding) |name| setProperty(c, object, "dynamicImportBinding", stringValue(c, name));
    if (eval_deps_binding) |name| setProperty(c, object, "evalDepsBinding", stringValue(c, name));
    setProperty(c, object, "esModule", extern_fns.JSValueMakeBoolean(c, is_esm));
    setProperty(c, object, "topLevelAwait", extern_fns.JSValueMakeBoolean(c, top_await));
    if (static_imports) |json| setProperty(c, object, "staticImports", stringValue(c, json));
    setProperty(c, object, "format", stringValue(c, "commonjs"));
    return @ptrCast(object);
}

fn transpileBundleModuleNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    if (count < 2 or args[0] == null or args[1] == null) return extern_fns.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;
    const source = valueToOwnedUtf8(c, args[0].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(source);
    const path = valueToOwnedUtf8(c, args[1].?, allocator) orelse return extern_fns.JSValueMakeNull(c);
    defer allocator.free(path);
    const is_tsx: u8 = if (count > 2 and args[2] != null and extern_fns.JSValueToBoolean(c, args[2])) 1 else 0;
    const want_mappings: u8 = if (count > 3 and args[3] != null and extern_fns.JSValueToBoolean(c, args[3])) 1 else 0;
    const result = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeNull(c);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const jsx: ?JsxOptions = if (is_tsx != 0 and mayContainJsx(source)) chosenJsx(arena.allocator(), optionalText(c, count, args, 4, arena.allocator()), path) else null;
    var out: TranspileBundleModuleOut = .{};
    const rc = home_tsc_transpile_bundle_module(source.ptr, source.len, path.ptr, path.len, is_tsx, want_mappings, if (jsx) |*options| options else null, &out);
    defer {
        home_tsc_free_bytes(out.emitted_ptr, out.emitted_len);
        home_tsc_free_bytes(out.meta_ptr, out.meta_len);
        home_tsc_free_bytes(out.module_ptr, out.module_len);
        home_tsc_free_bytes(out.import_ptr, out.import_len);
        home_tsc_free_bytes(out.dynamic_ptr, out.dynamic_len);
        home_tsc_free_bytes(out.static_imports_ptr, out.static_imports_len);
        home_tsc_free_bytes(out.export_names_ptr, out.export_names_len);
        home_tsc_free_bytes(out.star_exports_ptr, out.star_exports_len);
        home_tsc_free_bytes(out.dynamic_imports_ptr, out.dynamic_imports_len);
        home_tsc_free_bytes(out.requires_ptr, out.requires_len);
        home_tsc_free_bytes(out.mappings_ptr, out.mappings_len);
        home_tsc_free_bytes(out.error_ptr, out.error_len);
    }
    if (rc != 0 or out.emitted_ptr == null) {
        const err_slice: []const u8 = if (out.error_ptr) |p| p[0..out.error_len] else "TranspileFailed";
        setProperty(c, result, "error", stringValue(c, err_slice));
        return @ptrCast(result);
    }
    setProperty(c, result, "source", stringValue(c, out.emitted_ptr.?[0..out.emitted_len]));
    if (out.meta_ptr) |p| setProperty(c, result, "metaBinding", stringValue(c, p[0..out.meta_len]));
    if (out.module_ptr) |p| setProperty(c, result, "moduleBinding", stringValue(c, p[0..out.module_len]));
    if (out.import_ptr) |p| setProperty(c, result, "importBinding", stringValue(c, p[0..out.import_len]));
    if (out.dynamic_ptr) |p| setProperty(c, result, "dynamicImportBinding", stringValue(c, p[0..out.dynamic_len]));
    if (out.static_imports_ptr) |p| setProperty(c, result, "staticImports", stringValue(c, p[0..out.static_imports_len]));
    if (out.export_names_ptr) |p| setProperty(c, result, "exportNames", stringValue(c, p[0..out.export_names_len]));
    if (out.star_exports_ptr) |p| setProperty(c, result, "starExports", stringValue(c, p[0..out.star_exports_len]));
    if (out.dynamic_imports_ptr) |p| setProperty(c, result, "dynamicImports", stringValue(c, p[0..out.dynamic_imports_len]));
    if (out.requires_ptr) |p| setProperty(c, result, "requires", stringValue(c, p[0..out.requires_len]));
    if (out.mappings_ptr) |p| setProperty(c, result, "mappings", stringValue(c, p[0..out.mappings_len]));
    setProperty(c, result, "esModule", extern_fns.JSValueMakeBoolean(c, out.is_esm != 0));
    setProperty(c, result, "topLevelAwait", extern_fns.JSValueMakeBoolean(c, out.top_await != 0));
    return @ptrCast(result);
}

/// `(target)` reports whether this executable can serve that platform.
/// `(outfile, payload, bytecode, executable)` writes a standalone executable
/// and returns an error name, or undefined on success.
fn packStandaloneNative(
    ctx: ?*JSContextRef,
    _: ?*JSObject,
    _: ?*JSObject,
    count: usize,
    args: [*c]const ?*JSValue,
    _: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    const allocator = std.heap.smp_allocator;
    if (count == 0 or args[0] == null) return stringValue(c, "InvalidArguments");
    const name = valueToOwnedUtf8(c, args[0].?, allocator) orelse return stringValue(c, "OutOfMemory");
    defer allocator.free(name);
    if (count == 1) return extern_fns.JSValueMakeBoolean(c, standalone.isHostCompileTargetSupported(name));
    if (count < 4 or args[1] == null or args[2] == null or args[3] == null) return stringValue(c, "InvalidArguments");
    const source = valueToOwnedUtf8(c, args[1].?, allocator) orelse return stringValue(c, "OutOfMemory");
    defer allocator.free(source);
    const executable = valueToOwnedUtf8(c, args[3].?, allocator) orelse return stringValue(c, "OutOfMemory");
    defer allocator.free(executable);
    const from: ?[]const u8 = if (executable.len > 0) executable else null;
    if (extern_fns.JSValueToBoolean(c, args[2])) {
        const section = standalone.bytecodeSection(allocator, source) catch return stringValue(c, "OutOfMemory");
        defer allocator.free(section);
        standalone.write(name, section, standalone.FLAG_BYTECODE, from) catch |err| return stringValue(c, @errorName(err));
    } else {
        standalone.write(name, source, standalone.FLAG_PREEMITTED, from) catch |err| return stringValue(c, @errorName(err));
    }
    return extern_fns.JSValueMakeUndefined(c);
}

/// Browser versions of Node's modules, as Bun ships them. Regenerate with
/// scripts/gen-node-fallbacks.mjs.
const node_fallbacks = std.StaticStringMap([]const u8).initComptime(blk: {
    const names = [_][]const u8{
        "assert",         "buffer", "console", "constants", "crypto",  "domain",   "events",      "http",
        "https",          "net",    "os",      "path",      "process", "punycode", "querystring", "stream",
        "string_decoder", "sys",    "timers",  "tty",       "url",     "util",     "zlib",
    };
    var entries: [names.len]struct { []const u8, []const u8 } = undefined;
    for (names, 0..) |name, i| entries[i] = .{ name, @embedFile("node_fallbacks/" ++ name ++ ".js") };
    break :blk entries;
});

/// Source of the browser version of a Node module, or undefined without one.
fn nodeFallbackNative(ctx: ?*JSContextRef, _: ?*JSObject, _: ?*JSObject, count: usize, args: [*c]const ?*JSValue, _: extern_fns.ExceptionRef) callconv(.c) ?*JSValue {
    const c = ctx orelse return null;
    if (count < 1) return extern_fns.JSValueMakeUndefined(c);
    const allocator = std.heap.c_allocator;
    const name = valueToOwnedUtf8(c, args[0].?, allocator) orelse return extern_fns.JSValueMakeUndefined(c);
    defer allocator.free(name);
    return stringValue(c, node_fallbacks.get(name) orelse return extern_fns.JSValueMakeUndefined(c));
}

const install_glue = @embedFile("tool_modules.js");
const bundler_glue = @embedFile("tool_bundler.js");

pub fn install(allocator: std.mem.Allocator, ctx: *JSContextRef, global: *JSGlobalObject) void {
    installWithOptions(allocator, ctx, global, &.{}, null);
}

pub fn installWithConditions(allocator: std.mem.Allocator, ctx: *JSContextRef, global: *JSGlobalObject, conditions: []const []const u8) void {
    installWithOptions(allocator, ctx, global, conditions, null);
}

pub fn installWithOptions(allocator: std.mem.Allocator, ctx: *JSContextRef, global: *JSGlobalObject, conditions: []const []const u8, tsconfig_override: ?[]const u8) void {
    source_positions.install(ctx);
    callback.registerCallback(ctx, global, "__home_tool_transform_ts", transformTypeScriptNative);
    callback.registerCallback(ctx, global, "__home_tool_scan_source", scanSourceNative);
    callback.registerCallback(ctx, global, "__home_tool_css", stylesheetNative);
    const transpiler = evaluate.evaluateUtf8Detailed(allocator, ctx, @embedFile("tool_transpiler.js"), "home:tool-transpiler-install", 1) catch return;
    defer transpiler.deinit(allocator);
    if (transpiler.exception != null) return;
    const json = std.json.Stringify.valueAlloc(allocator, conditions, .{}) catch return;
    defer allocator.free(json);
    setProperty(ctx, @ptrCast(global), "__home_tool_conditions", stringValue(ctx, json));
    if (tsconfig_override) |override_path| {
        g_tsconfig_override = override_path;
        setProperty(ctx, @ptrCast(global), "__home_tool_tsconfig_override", stringValue(ctx, override_path));
    }
    callback.registerCallback(ctx, global, "__home_tool_resolve_module", resolveModuleNative);
    callback.registerCallback(ctx, global, "__home_tool_transpile_virtual_module", transpileVirtualModuleNative);
    callback.registerCallback(ctx, global, "__home_tool_bundle_transpile", transpileBundleModuleNative);
    callback.registerCallback(ctx, global, "__home_tool_pack_standalone", packStandaloneNative);
    callback.registerCallback(ctx, global, "__home_tool_node_fallback", nodeFallbackNative);
    if (comptime !@import("build_options").use_zig_js)
        callback.registerCallback(ctx, global, "__home_tool_evaluate_module", evaluateModuleNative);
    const result = evaluate.evaluateUtf8Detailed(allocator, ctx, install_glue, "home:tool-module-install", 1) catch return;
    result.deinit(allocator);
    const bundler_res = evaluate.evaluateUtf8Detailed(allocator, ctx, bundler_glue, "home:tool-bundler-install", 1) catch return;
    bundler_res.deinit(allocator);
}
