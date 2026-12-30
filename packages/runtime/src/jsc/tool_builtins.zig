//! Real, deliberately bounded built-in adapters for the repository-tool host.
const std = @import("std");
const api = @import("extern_fns.zig");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const opaques = @import("opaques.zig");
const minified_js = @import("minified_js");

fn evalLazyBuiltin(
    ctx: ?*opaques.JSContextRef,
    _: ?*opaques.JSObject,
    _: ?*opaques.JSObject,
    count: usize,
    args: [*c]const ?*opaques.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*opaques.JSValue {
    const c = ctx orelse return null;
    if (count < 1) return api.JSValueMakeBoolean(c, false);
    const js_str = api.JSValueToStringCopy(c, args[0], exception) orelse return api.JSValueMakeBoolean(c, false);
    defer api.JSStringRelease(js_str);
    var buf: [64]u8 = undefined;
    const n = api.JSStringGetUTF8CString(js_str, &buf, buf.len);
    const name = if (n > 0) buf[0 .. n - 1] else "";
    const src: ?[]const u8 = if (std.mem.eql(u8, name, "bun_test"))
        minified_js.tool_bun_test
    else if (std.mem.eql(u8, name, "node_tls"))
        minified_js.tool_node_tls
    else if (std.mem.eql(u8, name, "node_http2"))
        minified_js.tool_node_http2
    else if (std.mem.eql(u8, name, "node_wasi"))
        minified_js.tool_node_wasi
    else if (std.mem.eql(u8, name, "node_stream_iter"))
        minified_js.tool_node_stream_iter
    else if (std.mem.eql(u8, name, "node_crypto_ext"))
        minified_js.tool_node_crypto_ext
    else if (std.mem.eql(u8, name, "node_vm"))
        minified_js.tool_node_vm
    else if (std.mem.eql(u8, name, "node_readline"))
        minified_js.tool_node_readline
    else if (std.mem.eql(u8, name, "node_dns"))
        minified_js.tool_node_dns
    else if (std.mem.eql(u8, name, "node_cluster"))
        minified_js.tool_node_cluster
    else if (std.mem.eql(u8, name, "net_dgram"))
        minified_js.tool_net_dgram
    else if (std.mem.eql(u8, name, "http_wire"))
        minified_js.tool_http_wire
    else if (std.mem.eql(u8, name, "node_zlib_ext"))
        minified_js.tool_node_zlib_ext
    else if (std.mem.eql(u8, name, "node_inspector_repl"))
        minified_js.tool_node_inspector_repl
    else if (std.mem.eql(u8, name, "node_ws"))
        minified_js.tool_node_ws
    else if (std.mem.eql(u8, name, "node_urlpattern"))
        minified_js.tool_node_urlpattern
    else if (std.mem.eql(u8, name, "node_worker_threads"))
        minified_js.tool_node_worker_threads
    else if (std.mem.eql(u8, name, "bun_extras"))
        minified_js.tool_bun_extras
    else if (std.mem.eql(u8, name, "bun_sqlite"))
        minified_js.tool_sqlite
    else if (std.mem.eql(u8, name, "bun_markdown"))
        minified_js.tool_markdown
    else if (std.mem.eql(u8, name, "node_sqlite"))
        minified_js.tool_node_sqlite
    else if (std.mem.eql(u8, name, "node_testing_internals"))
        minified_js.tool_node_testing_internals
    else if (std.mem.eql(u8, name, "v8_base"))
        minified_js.tool_v8
    else if (std.mem.eql(u8, name, "node_v8_ext"))
        minified_js.tool_node_v8_ext
    else if (std.mem.eql(u8, name, "node_fs_ext"))
        minified_js.tool_node_fs_ext
    else if (std.mem.eql(u8, name, "node_binding"))
        minified_js.tool_node_binding
    else if (std.mem.eql(u8, name, "node_qs_puny_dc"))
        minified_js.tool_node_qs_puny_dc
    else if (std.mem.eql(u8, name, "node_stream_ext"))
        minified_js.tool_node_stream_ext
    else if (std.mem.eql(u8, name, "inspect"))
        minified_js.tool_inspect
    else if (std.mem.eql(u8, name, "text_decoder_ext"))
        minified_js.tool_text_decoder_ext
    else if (std.mem.eql(u8, name, "node_url_ext"))
        minified_js.tool_node_url_ext
    else if (std.mem.eql(u8, name, "node_cp_ext"))
        minified_js.tool_node_cp_ext
    else if (std.mem.eql(u8, name, "node_misc_ext"))
        minified_js.tool_node_misc_ext
    else if (std.mem.eql(u8, name, "node_compat_lazy"))
        minified_js.tool_node_compat_lazy
    else if (std.mem.eql(u8, name, "parse_args"))
        minified_js.tool_parse_args
    else if (std.mem.eql(u8, name, "glob"))
        minified_js.tool_glob
    else if (std.mem.eql(u8, name, "file_base"))
        minified_js.tool_file
    else if (std.mem.eql(u8, name, "spawn_base"))
        minified_js.tool_spawn
    else if (std.mem.eql(u8, name, "vm_base"))
        minified_js.tool_vm
    else if (std.mem.eql(u8, name, "net_base"))
        minified_js.tool_net
    else if (std.mem.eql(u8, name, "path_win32_base"))
        minified_js.tool_path_win32
    else if (std.mem.eql(u8, name, "streams_base"))
        minified_js.tool_streams
    else if (std.mem.eql(u8, name, "tty_base"))
        minified_js.tool_tty
    else if (std.mem.eql(u8, name, "async_hooks_base"))
        minified_js.tool_async_hooks
    else if (std.mem.eql(u8, name, "dns_base"))
        minified_js.tool_dns
    else if (std.mem.eql(u8, name, "string_decoder_base"))
        minified_js.tool_string_decoder
    else if (std.mem.eql(u8, name, "zlib_base"))
        minified_js.tool_zlib
    else if (std.mem.eql(u8, name, "exec_base"))
        minified_js.tool_exec
    else if (std.mem.eql(u8, name, "function_mocks"))
        minified_js.tool_function_mocks
    else
        null;
    if (src) |s| {
        const ok = evalBuiltin(std.heap.page_allocator, c, s, "home:tool-lazy-builtin");
        return api.JSValueMakeBoolean(c, ok);
    }
    return api.JSValueMakeBoolean(c, false);
}

fn evalBuiltin(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef, source: []const u8, label: [:0]const u8) bool {
    // Pass null source_url so zig-js does not retain ~1.6 MB of builtin JS source
    // bytes + line tables in the realm arena for every process startup.
    const res = evaluate.evaluateUtf8Detailed(allocator, ctx, source, null, 1) catch return false;
    defer res.deinit(allocator);
    if (res.exception != null) {
        std.debug.print("home-tool builtin bootstrap failed ({s}): {s}\n", .{
            label,
            res.exception_message orelse "uncaught exception",
        });
        return false;
    }
    return true;
}


fn isSameValueNative(c: *opaques.JSContextRef, a: ?*opaques.JSValue, b: ?*opaques.JSValue) bool {
    if (a == b) return true;
    if (api.JSValueIsStrictEqual(c, a, b)) {
        if (api.JSValueIsNumber(c, a)) {
            const na = api.JSValueToNumber(c, a, null);
            if (na == 0.0) {
                const nb = api.JSValueToNumber(c, b, null);
                return std.math.signbit(na) == std.math.signbit(nb);
            }
        }
        return true;
    }
    if (api.JSValueIsNumber(c, a) and api.JSValueIsNumber(c, b)) {
        const na = api.JSValueToNumber(c, a, null);
        const nb = api.JSValueToNumber(c, b, null);
        return std.math.isNan(na) and std.math.isNan(nb);
    }
    return false;
}

fn invokeAssertFailHelper(
    c: *opaques.JSContextRef,
    fn_obj: ?*opaques.JSObject,
    this_obj: ?*opaques.JSObject,
    count: usize,
    args: [*c]const ?*opaques.JSValue,
    exception: api.ExceptionRef,
) ?*opaques.JSValue {
    const f = fn_obj orelse return api.JSValueMakeUndefined(c);
    const key = api.JSStringCreateWithUTF8CString("__fail") orelse return api.JSValueMakeUndefined(c);
    defer api.JSStringRelease(key);
    const fail_val = api.JSObjectGetProperty(c, f, key, exception) orelse return api.JSValueMakeUndefined(c);
    const fail_fn = api.JSValueToObject(c, fail_val, exception) orelse return api.JSValueMakeUndefined(c);
    return api.JSObjectCallAsFunction(c, fail_fn, this_obj, count, args, exception);
}

fn assertStrictEqualNative(
    ctx: ?*opaques.JSContextRef,
    fn_obj: ?*opaques.JSObject,
    this_obj: ?*opaques.JSObject,
    count: usize,
    args: [*c]const ?*opaques.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*opaques.JSValue {
    const c = ctx orelse return null;
    if (count >= 2 and isSameValueNative(c, args[0], args[1])) {
        return api.JSValueMakeUndefined(c);
    }
    return invokeAssertFailHelper(c, fn_obj, this_obj, count, args, exception);
}

fn assertNotStrictEqualNative(
    ctx: ?*opaques.JSContextRef,
    fn_obj: ?*opaques.JSObject,
    this_obj: ?*opaques.JSObject,
    count: usize,
    args: [*c]const ?*opaques.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*opaques.JSValue {
    const c = ctx orelse return null;
    if (count >= 2 and !isSameValueNative(c, args[0], args[1])) {
        return api.JSValueMakeUndefined(c);
    }
    return invokeAssertFailHelper(c, fn_obj, this_obj, count, args, exception);
}

fn installImpl(allocator: std.mem.Allocator, ctx: *opaques.JSContextRef, comptime is_app: bool, include_compat: bool) void {
    _ = is_app;
    // Concatenate builtin bootstrap scripts at comptime so zig-js hashes, caches,
    // and evaluates ONE unified AST via ZJSContextSetScriptCacheDirectory instead
    // of 29 separate JSEvaluateScript roundtrips per process startup.
    const core_prefix = minified_js.tool_events ++ "\n;\n" ++
        minified_js.tool_buffer ++ "\n;\n" ++
        minified_js.tool_performance ++ "\n;\n" ++
        minified_js.tool_timers ++ "\n;\n" ++

        minified_js.tool_node_extras ++ "\n;\n";

    if (api.JSContextGetGlobalObject(ctx)) |g| {
        callback.registerCallback(ctx, @ptrCast(g), "__home_tool_eval_lazy", evalLazyBuiltin);
        callback.registerCallback(ctx, @ptrCast(g), "__home_tool_assert_strict_equal", assertStrictEqualNative);
        callback.registerCallback(ctx, @ptrCast(g), "__home_tool_assert_not_strict_equal", assertNotStrictEqualNative);
    }
    if (include_compat) {
        const compat_bundle = core_prefix ++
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
