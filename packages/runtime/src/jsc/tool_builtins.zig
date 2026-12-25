//! Real, deliberately bounded built-in adapters for the repository-tool host.
const std = @import("std");
const evaluate = @import("evaluate.zig");
const opaques = @import("opaques.zig");
const minified_js = @import("minified_js");

fn evalBuiltin(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef, source: []const u8, _: [:0]const u8) bool {
    // Pass null source_url so zig-js does not retain ~1.6 MB of builtin JS source
    // bytes + line tables in the realm arena for every process startup.
    const res = evaluate.evaluateUtf8Detailed(allocator, ctx, source, null, 1) catch return false;
    defer res.deinit(allocator);
    return res.exception == null;
}

fn installImpl(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef, comptime is_app: bool, include_compat: bool) void {
    // Concatenate builtin bootstrap scripts at comptime so zig-js hashes, caches,
    // and evaluates ONE unified AST via ZJSContextSetScriptCacheDirectory instead
    // of 29 separate JSEvaluateScript roundtrips per process startup.
    const core_prefix = minified_js.tool_events ++ "\n;\n" ++
        minified_js.tool_buffer ++ "\n;\n" ++
        minified_js.tool_string_decoder ++ "\n;\n" ++
        minified_js.tool_tty ++ "\n;\n" ++
        minified_js.tool_streams ++ "\n;\n" ++
        minified_js.tool_zlib ++ "\n;\n" ++
        minified_js.tool_digest ++ "\n;\n" ++
        minified_js.tool_data_formats ++ "\n;\n" ++
        minified_js.tool_api_extras ++ "\n;\n" ++
        minified_js.tool_archive ++ "\n;\n" ++
        minified_js.tool_glob ++ "\n;\n" ++
        minified_js.tool_file ++ "\n;\n" ++
        minified_js.tool_blob ++ "\n;\n" ++
        minified_js.tool_async_hooks ++ "\n;\n" ++
        minified_js.tool_performance ++ "\n;\n" ++
        minified_js.tool_markdown ++ "\n;\n" ++
        minified_js.tool_timers ++ "\n;\n" ++
        minified_js.tool_spawn ++ "\n;\n" ++
        minified_js.tool_exec ++ "\n;\n" ++
        minified_js.tool_sqlite ++ "\n;\n" ++
        minified_js.tool_inspect ++ "\n;\n" ++
        // Both ports are single factory expressions.
        "globalThis.__home_tool_inspect_node_port = " ++ minified_js.tool_inspect_node ++ "\n;\n" ++
        "globalThis.__home_tool_inspect_bun_port = " ++ minified_js.tool_inspect_bun ++ "\n;\n" ++
        minified_js.tool_v8 ++ "\n;\n" ++
        minified_js.tool_memory ++ "\n;\n" ++
        minified_js.tool_net ++ "\n;\n" ++
        minified_js.tool_dns ++ "\n;\n" ++
        minified_js.tool_path_win32 ++ "\n;\n" ++
        minified_js.tool_vm ++ "\n;\n" ++
        (if (!is_app) minified_js.tool_function_mocks ++ "\n;\n" else "") ++
        minified_js.tool_parse_args ++ "\n;\n" ++
        minified_js.tool_node_extras ++ "\n;\n" ++
        minified_js.tool_bun_extras ++ "\n;\n";

    if (include_compat) {
        const compat_bundle = core_prefix ++
            (if (!is_app) minified_js.tool_test_runner ++ "\n;\n" ++ minified_js.tool_snapshots ++ "\n;\n" ++ minified_js.tool_text_diff ++ "\n;\n" ++ minified_js.tool_expect ++ "\n;\n" ++ minified_js.tool_bun_test ++ "\n;\n" else "") ++
            minified_js.tool_net_dgram ++ "\n;\n" ++
            minified_js.tool_http_wire ++ "\n;\n" ++
            minified_js.tool_tls ++ "\n;\n" ++
            minified_js.tool_node_compat_ext ++ "\n;\n" ++
            minified_js.tool_builtins;
        _ = evalBuiltin(allocator, ctx, compat_bundle, "home:tool-builtins-compat-bundle");
    } else {
        const slim_bundle = core_prefix ++ minified_js.tool_builtins;
        _ = evalBuiltin(allocator, ctx, slim_bundle, "home:tool-builtins-slim-bundle");
    }
}

pub fn install(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef) void {
    installImpl(allocator, ctx, false, true);
}

pub fn installWithMode(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef, is_app: bool, include_compat: bool) void {
    if (is_app) {
        installImpl(allocator, ctx, true, include_compat);
    } else {
        installImpl(allocator, ctx, false, include_compat);
    }
}

/// Slim installer for standalone `home-app` binaries: omits test-runner shims
/// (`bun:test`, `function_mocks`) that standalone applications never execute.
pub fn installForApp(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef) void {
    installImpl(allocator, ctx, true, true);
}
