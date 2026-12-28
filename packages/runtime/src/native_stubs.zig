const std = @import("std");

const Environment = @import("environment.zig");

fn noop() callconv(.c) void {}
fn noopSize() callconv(.c) usize {
    return 0;
}
fn noopPtr() callconv(.c) ?*anyopaque {
    return null;
}
fn noopBool() callconv(.c) bool {
    return false;
}
/// JSC reserves zero as the empty JSValue sentinel. Returning it across a host
/// callback boundary corrupts ordinary JavaScript operations such as `typeof`
/// and property enumeration. Unsupported callbacks must return a valid value.
fn unsupportedEncoded() callconv(.c) usize {
    return 0xa; // JSValue.js_undefined
}

test "unsupported encoded callbacks return JavaScript undefined, never the empty sentinel" {
    try @import("std").testing.expectEqual(@as(usize, 0xa), unsupportedEncoded());
}
fn noopDetached(_: ?*anyopaque, _: usize) callconv(.c) void {}
extern fn u_hasBinaryProperty(c: c_int, which: c_int) callconv(.c) u8;
fn icuHasBinaryProperty(c: u32, which: c_uint) callconv(.c) bool {
    return u_hasBinaryProperty(@intCast(c), @intCast(which)) != 0;
}
comptime {
    // NetworkSink__memoryCost now has its real export (streams.zig NetworkSink,
    // force-referenced once the S3 write path un-stub links the real uploader).
    // Bun object sets differ on whether workaround-missing-symbols.cpp.o
    // exports this wrapper, so Home keeps a weak bridge to ICU.
    @export(&icuHasBinaryProperty, .{ .name = "icu_hasBinaryProperty", .linkage = .weak });

    for ([_][]const u8{
        "ArrayBufferSink__controllerDetached",
        "FileSink__controllerDetached",
        "H3ResponseSink__controllerDetached",
        "HTTPResponseSink__controllerDetached",
        "HTTPSResponseSink__controllerDetached",
        "NetworkSink__controllerDetached",
    }) |name| {
        @export(&noopDetached, .{ .name = name });
    }

    for ([_][]const u8{
        "JS2Zig___src_collections_linear_fifo_zig__TestingAPIs_orderedRemoveProbe",
        "JS2Zig___src_sys_sys_zig__TestingAPIs_translateNtStatusToE",
        "TCPSocketPrototype__getTypeOfService",
        "TCPSocketPrototype__setKeyCert",
        "TCPSocketPrototype__setTypeOfService",
        "TLSSocketPrototype__getTypeOfService",
        "TLSSocketPrototype__setKeyCert",
        "TLSSocketPrototype__setTypeOfService",
    }) |name| {
        @export(&unsupportedEncoded, .{ .name = name });
    }

    for ([_][]const u8{
        // Bun__dns_internal_registerQuic now has its real export in
        // dns.zig (the noop left hostname HTTP/3 connects hanging).
        // Bun__InspectorBunFrontendDevServerAgent__setEnabled now has its real
        // export in InspectorBunFrontendDevServerAgent.zig.
        // Bun__Secrets__scheduleJob now has its real export in JSSecrets.zig;
        // the noop left every Bun.secrets promise permanently pending.
        // Entry-point result handlers are real VirtualMachine exports. Native
        // promiseHandlerID compares their addresses against its fixed table.
        "BlockList__onStructuredCloneDestroy",
        "CryptoClass__finalize",
        "FileSink__assertLive",
        // NetworkSink__* now have their real exports (streams.zig NetworkSink),
        // pulled in once the S3 write path un-stub (home.zig S3.uploadStream/
        // writableStream → real client) links the real uploader/sink. Keeping
        // the noops here would collide with the real strong exports.
        // ResolvePath__joinAbsStringBufCurrentPlatformBunString +
        // Resolver__nodeModulePaths{ForJS,JSValue} now have their real exports in
        // jsc/resolve_path_jsc.zig + jsc/resolver_jsc.zig (force-linked from
        // home.zig). The no-ops made relative Bun.pathToFileURL collapse to
        // file:/// and require.resolve.paths()/_nodeModulePaths return garbage.
        // HTTPRequestContext onResolve/onReject exports now have their real
        // request lifecycle callbacks in runtime/server/RequestContext.zig.
    }) |name| {
        @export(&noop, .{ .name = name });
    }

    if (!Environment.export_cpp_apis) {
        // NOTE: the JSSink method symbols (ArrayBufferSink/FileSink/H3ResponseSink/
        // HTTPResponseSink/HTTPSResponseSink __write/__end/__flush/__close/… and
        // Bun__FileSink__on{Resolve,Reject}Stream) are NO LONGER noop-stubbed here.
        // `Sink.JSSink` (and FileSink) now export their real Zig implementations
        // unconditionally; the noops silently broke every sink JS `.write()/.end()`
        // in the `.Exe` runtime build (e.g. subprocess `stdin:"pipe"` writes never
        // reached the child). Re-adding any of them here would be a duplicate symbol.
        // WebCore__alert/confirm/prompt are NO LONGER noop-stubbed: prompt.zig
        // now exports its real Zig implementations (force-linked from home.zig)
        // so `alert()/confirm()/prompt()` actually work in the `.Exe` build.
    }

    // JSValue-returning host stubs: return encoded JS `undefined` (0xa) instead
    // of `void` so callers never observe uninitialized return registers or the
    // empty JSValue sentinel (0).
    for ([_][]const u8{
        "JS2Zig___src_bun_zig__getUseSystemCA",
        "JS2Zig___src_crash_handler_crash_handler_zig__js_bindings_generate_workaround",
        "JS2Zig___src_install_dependency_zig__Version_Tag_inferFromJS",
        "JS2Zig___src_install_dependency_zig__fromJS",
        "JS2Zig___src_install_jsc_install_binding_zig__bun_install_js_bindings_generate_workaround",
        "JS2Zig___src_jsc_bindgen_test_zig__getBindgenTestFunctions_workaround",
        "JS2Zig___src_runtime_api_bun_subprocess_zig__TestingAPIs_injectStdioReadError",
        "JS2Zig___src_sys_sys_zig__TestingAPIs_sigactionLayout",
        "bindgen_Bindgen_test_dispatchAdd1",
        "bindgen_Bindgen_test_dispatchRequiredAndOptionalArg1",
        "bindgen_Node_os_dispatchCpus1",
        "bindgen_Node_os_dispatchFreemem1",
        "bindgen_Node_os_dispatchGetPriority1",
        "bindgen_Node_os_dispatchHomedir1",
        "bindgen_Node_os_dispatchHostname1",
        "bindgen_Node_os_dispatchLoadavg1",
        "bindgen_Node_os_dispatchNetworkInterfaces1",
        "bindgen_Node_os_dispatchRelease1",
        "bindgen_Node_os_dispatchSetPriority1",
        "bindgen_Node_os_dispatchSetPriority2",
        "bindgen_Node_os_dispatchTotalmem1",
        "bindgen_Node_os_dispatchUptime1",
        "bindgen_Node_os_dispatchUserInfo1",
        "bindgen_Node_os_dispatchVersion1",
    }) |name| {
        @export(&unsupportedEncoded, .{ .name = name });
    }
}

// #199: Unsafe generic lol_html_* noop stubs removed.
// Native zig-js builds provide a self-contained HTMLRewriter in tool_bun_extras.js
// with zero .native/liblolhtml.a dependency; enable_jsc builds enforce linking
// .native/liblolhtml.a explicitly in build.zig.
