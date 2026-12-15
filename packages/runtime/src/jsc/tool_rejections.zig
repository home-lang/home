//! Consume actual engine notifications; do not approximate Promise tracking in JS.
const std = @import("std");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const evaluate = @import("evaluate.zig");

extern "c" fn ZJSContextTakeUnhandledRejection(
    ctx: ?*types.JSContextRef,
    reason: api.ExceptionRef,
    rejected_promise: api.ExceptionRef,
    exception: api.ExceptionRef,
) bool;

/// Return an owned diagnostic only when the boundary itself failed. The
/// protected handler dispatches real process events and terminates fatal cases.
pub fn checkpoint(allocator: std.mem.Allocator, ctx: *types.JSContextRef, handler: *types.JSValue) !?[]u8 {
    if (comptime !options.use_zig_js) return error.UnhandledRejectionCheckpointUnsupported;
    // Fast path: probe the unhandled rejection queue BEFORE allocating/protecting
    // the "unhandledRejection" JSString or resolving the JS handler (empty 99.99% of ticks).
    var first_reason: ?*types.JSValue = null;
    var first_rejected: ?*types.JSValue = null;
    var first_exc: ?*types.JSValue = null;
    if (!ZJSContextTakeUnhandledRejection(ctx, &first_reason, &first_rejected, &first_exc)) {
        if (first_exc) |thrown| return try evaluate.valueToUtf8(allocator, ctx, thrown);
        return null;
    }

    const function = api.JSValueToObject(ctx, handler, null) orelse return error.InvalidRejectionHandler;
    if (!api.JSObjectIsFunction(ctx, function)) return error.InvalidRejectionHandler;
    const origin_string = api.JSStringCreateWithUTF8CString("unhandledRejection") orelse return error.OutOfMemory;
    defer api.JSStringRelease(origin_string);
    const origin = api.JSValueMakeString(ctx, origin_string) orelse return error.OutOfMemory;
    api.JSValueProtect(ctx, origin);
    defer api.JSValueUnprotect(ctx, origin);

    var reason = first_reason;
    var rejected = first_rejected;
    var has_pending = true;
    while (has_pending) {
        const reason_value = reason orelse return error.MissingRejectionReason;
        const promise_value = rejected orelse return error.MissingRejectedPromise;
        api.JSValueProtect(ctx, reason_value);
        defer api.JSValueUnprotect(ctx, reason_value);
        api.JSValueProtect(ctx, promise_value);
        defer api.JSValueUnprotect(ctx, promise_value);
        var exception: ?*types.JSValue = null;
        const arguments = [_]?*types.JSValue{ reason_value, origin, promise_value };
        const dispatched = api.JSObjectCallAsFunction(ctx, function, null, arguments.len, &arguments, &exception);
        if (exception) |thrown| return try evaluate.valueToUtf8(allocator, ctx, thrown);
        if (dispatched == null) return error.MissingRejectionDispatchResult;
        // JSObjectCallAsFunction already runs the engine's microtask checkpoint on zig-js.
        reason = null;
        rejected = null;
        exception = null;
        has_pending = ZJSContextTakeUnhandledRejection(ctx, &reason, &rejected, &exception);
        if (!has_pending) {
            if (exception) |thrown| return try evaluate.valueToUtf8(allocator, ctx, thrown);
        }
    }
    return null;
}
