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
    if (!evalBuiltin(allocator, ctx, minified_js.tool_events, "home:tool-events-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_buffer, "home:tool-buffer-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_string_decoder, "home:tool-string-decoder-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_tty, "home:tool-tty-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_streams, "home:tool-streams-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_zlib, "home:tool-zlib-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_glob, "home:tool-glob-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_file, "home:tool-file-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_async_hooks, "home:tool-async-hooks-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_performance, "home:tool-performance-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_markdown, "home:tool-markdown-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_timers, "home:tool-timers-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_spawn, "home:tool-spawn-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_exec, "home:tool-exec-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_sqlite, "home:tool-sqlite-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_v8, "home:tool-v8-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_net, "home:tool-net-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_dns, "home:tool-dns-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_path_win32, "home:tool-win32-path-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_vm, "home:tool-vm-factory-install")) return;
    if (!is_app) {
        if (!evalBuiltin(allocator, ctx, minified_js.tool_function_mocks, "home:tool-function-mocks-factory-install")) return;
    }
    if (!evalBuiltin(allocator, ctx, minified_js.tool_parse_args, "home:tool-parse-args-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_node_extras, "home:tool-node-extras-factory-install")) return;
    if (!evalBuiltin(allocator, ctx, minified_js.tool_bun_extras, "home:tool-bun-extras-factory-install")) return;
    if (!is_app and include_compat) {
        if (!evalBuiltin(allocator, ctx, minified_js.tool_bun_test, "home:tool-bun-test-factory-install")) return;
    }
    // Skip ~668 KB of net_dgram + http_wire + node_compat_ext when test_mode is off
    // (tool_builtins.js would otherwise immediately delete these hooks unused).
    if (include_compat) {
        if (!evalBuiltin(allocator, ctx, minified_js.tool_net_dgram, "home:tool-net-dgram-install")) return;
        if (!evalBuiltin(allocator, ctx, minified_js.tool_http_wire, "home:tool-http-wire-install")) return;
        if (!evalBuiltin(allocator, ctx, minified_js.tool_node_compat_ext, "home:tool-node-compat-ext-install")) return;
    }
    _ = evalBuiltin(allocator, ctx, minified_js.tool_builtins, "home:tool-builtins-install");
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
