//! `Bun.hash` for programs that Home runs.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const bun_hash = @import("bun_hash.zig");

/// `(algo, bytes, seedLow, seedHigh)` gives `[low, high]`, since a number holds
/// no more than 53 bits.
fn hashNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4 or args[1] == null) return api.JSValueMakeNull(c);
    const object = api.JSValueToObject(c, args[1].?, exception) orelse return api.JSValueMakeNull(c);
    const len = api.JSObjectGetTypedArrayByteLength(c, object, exception);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, object, exception);
    // The pointer is to the start of the buffer, whichever part of it the view shows.
    const offset = api.JSObjectGetTypedArrayByteOffset(c, object, exception);
    const input: []const u8 = if (len > 0 and ptr != null) @as([*]const u8, @ptrCast(ptr.?))[offset..][0..len] else "";
    const seed = @as(u64, word(c, args[3])) << 32 | word(c, args[2]);
    const value = bun_hash.hash(@truncate(word(c, args[0])), seed, input);
    const halves = [_]?*types.JSValue{
        api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @truncate(value)))),
        api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @truncate(value >> 32)))),
    };
    return @ptrCast(api.JSObjectMakeArray(c, halves.len, &halves, exception));
}

fn word(ctx: *types.JSContextRef, value: ?*types.JSValue) u32 {
    const number = api.JSValueToNumber(ctx, value orelse return 0, null);
    return if (number >= 0 and number <= std.math.maxInt(u32)) @intFromFloat(number) else 0;
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_bun_hash", hashNative);
}
