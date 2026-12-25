//! Native inspection for node:util/types, util.inspect, Bun.inspect and the
//! console: brands, promise state, proxy internals and iterator previews, all
//! read without running JavaScript, plus the console's output.
const std = @import("std");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const Context = types.JSContextRef;
const Value = types.JSValue;
const Object = types.JSObject;

extern "c" fn ZJSValueGetBrand(?*Context, ?*Value) c_int;
extern "c" fn ZJSReadableStreamIsDisturbed(?*Context, ?*Value) c_int;
extern "c" fn ZJSWeakCollectionGetSize(?*Context, ?*Value) i64;
extern "c" fn ZJSPromiseGetState(?*Context, ?*Value, ?*?*Value) c_int;
extern "c" fn ZJSProxyGetDetails(?*Context, ?*Value, ?*?*Value, ?*?*Value) bool;
extern "c" fn ZJSIteratorPreview(?*Context, ?*Value, ?*bool, api.ExceptionRef) ?*Value;

fn argument(count: usize, args: [*c]const ?*Value, index: usize) ?*Value {
    return if (index < count) args[index] else null;
}

fn pair(ctx: *Context, first: ?*Value, second: ?*Value, exception: api.ExceptionRef) ?*Value {
    const values = [_]?*Value{ first, second };
    return @ptrCast(api.JSObjectMakeArray(ctx, values.len, &values, exception));
}

/// `(value) => brand`: the ZJSValueBrand of `value`.
fn valueBrand(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, _: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    return api.JSValueMakeNumber(c, @floatFromInt(ZJSValueGetBrand(c, argument(count, args, 0))));
}

/// `(value) => [state, result] | undefined`: 0 pending, 1 fulfilled, 2 rejected.
fn promiseState(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, exception: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    var result: ?*Value = null;
    const state = ZJSPromiseGetState(c, argument(count, args, 0), &result);
    if (state < 0) return api.JSValueMakeUndefined(c);
    return pair(c, api.JSValueMakeNumber(c, @floatFromInt(state)), result, exception);
}

/// `(value) => 1 | 0 | -1`: whether a ReadableStream was read from or cancelled.
fn streamDisturbed(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, _: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    return api.JSValueMakeNumber(c, @floatFromInt(ZJSReadableStreamIsDisturbed(c, argument(count, args, 0))));
}

/// `(value) => number`: the entries of a WeakMap or WeakSet, or -1.
fn weakSize(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, _: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    return api.JSValueMakeNumber(c, @floatFromInt(ZJSWeakCollectionGetSize(c, argument(count, args, 0))));
}

/// `(value) => [target, handler] | undefined`, both null once revoked.
fn proxyDetails(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, exception: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    var target: ?*Value = null;
    var handler: ?*Value = null;
    if (!ZJSProxyGetDetails(c, argument(count, args, 0), &target, &handler)) return api.JSValueMakeUndefined(c);
    return pair(c, target, handler, exception);
}

/// `(iterator) => [isKeyValue, entries] | undefined`, entries as a flat list.
fn iteratorPreview(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, exception: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    var is_key_value = false;
    var thrown: ?*Value = null;
    const entries = ZJSIteratorPreview(c, argument(count, args, 0), &is_key_value, &thrown);
    if (thrown) |value| {
        if (exception != null) exception.* = value;
        return null;
    }
    if (entries == null) return api.JSValueMakeUndefined(c);
    return pair(c, api.JSValueMakeBoolean(c, is_key_value), entries, exception);
}

/// Write all of `bytes`, waiting when the descriptor is a full non-blocking
/// pipe. Output to a closed reader is dropped, as Bun's console does.
fn writeAll(fd: c_int, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const written = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (written > 0) {
            offset += @intCast(written);
            continue;
        }
        if (written == 0) return;
        switch (std.c.errno(written)) {
            .INTR => {},
            .AGAIN => {
                var ready = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.OUT, .revents = 0 }};
                _ = std.c.poll(&ready, 1, -1);
            },
            else => return,
        }
    }
}

/// `(fd, data) => undefined`: `data` is a string, written as UTF-8 with
/// unpaired surrogates replaced, or a typed array's bytes.
fn consoleWrite(ctx: ?*Context, _: ?*Object, _: ?*Object, count: usize, args: [*c]const ?*Value, exception: api.ExceptionRef) callconv(.c) ?*Value {
    const c = ctx orelse return null;
    const undefined_value = api.JSValueMakeUndefined(c);
    const data = argument(count, args, 1) orelse return undefined_value;
    const fd: c_int = if (api.JSValueToNumber(c, argument(count, args, 0), null) == 2) 2 else 1;
    if (api.JSValueGetTypedArrayType(c, data, null) != .kJSTypedArrayTypeNone) {
        const view = api.JSValueToObject(c, data, exception) orelse return null;
        const length = api.JSObjectGetTypedArrayByteLength(c, view, exception);
        const raw = api.JSObjectGetTypedArrayBytesPtr(c, view, exception) orelse return undefined_value;
        const start = api.JSObjectGetTypedArrayByteOffset(c, view, exception);
        writeAll(fd, @as([*]const u8, @ptrCast(raw))[start..][0..length]);
        return undefined_value;
    }
    const string = api.JSValueToStringCopy(c, data, exception) orelse return null;
    defer api.JSStringRelease(string);
    const units = api.JSStringGetCharactersPtr(string)[0..api.JSStringGetLength(string)];
    var buffer: [16 * 1024]u8 = undefined;
    var used: usize = 0;
    var i: usize = 0;
    while (i < units.len) {
        if (used + 4 > buffer.len) {
            writeAll(fd, buffer[0..used]);
            used = 0;
        }
        const unit = units[i];
        i += 1;
        if (unit < 0x80) {
            buffer[used] = @intCast(unit);
            used += 1;
            continue;
        }
        var code_point: u21 = unit;
        if (std.unicode.utf16IsHighSurrogate(unit) and i < units.len and std.unicode.utf16IsLowSurrogate(units[i])) {
            code_point = 0x10000 + ((@as(u21, unit) - 0xD800) << 10) + (@as(u21, units[i]) - 0xDC00);
            i += 1;
        } else if (unit >= 0xD800 and unit <= 0xDFFF) {
            code_point = 0xFFFD;
        }
        used += std.unicode.utf8Encode(code_point, buffer[used..]) catch unreachable;
    }
    writeAll(fd, buffer[0..used]);
    return undefined_value;
}

pub fn install(ctx: *Context, global: *types.JSGlobalObject) void {
    if (comptime !options.use_zig_js) return;
    callback.registerCallback(ctx, global, "__home_tool_value_brand", valueBrand);
    callback.registerCallback(ctx, global, "__home_tool_promise_state", promiseState);
    callback.registerCallback(ctx, global, "__home_tool_proxy_details", proxyDetails);
    callback.registerCallback(ctx, global, "__home_tool_iterator_preview", iteratorPreview);
    callback.registerCallback(ctx, global, "__home_tool_stream_disturbed", streamDisturbed);
    callback.registerCallback(ctx, global, "__home_tool_weak_size", weakSize);
    callback.registerCallback(ctx, global, "__home_tool_console_write", consoleWrite);
}
