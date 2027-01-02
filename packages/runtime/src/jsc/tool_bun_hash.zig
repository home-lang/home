//! `Bun.hash` for programs that Home runs, and the Blob bytes it reads.
const std = @import("std");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const bun_hash = @import("bun_hash.zig");
const buffer_native = @import("tool_buffer_native.zig");

/// `(algo, input, seedLow, seedHigh, wide)` hashes a string's UTF-8 or a view's
/// bytes. It gives a number, or a BigInt when `wide`. An engine that cannot make
/// a BigInt here gives `[low, high]`, since a number holds no more than 53 bits.
fn hashNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 5 or args[1] == null) return api.JSValueMakeNull(c);
    const algo: u8 = @truncate(word(c, args[0]));
    const seed = @as(u64, word(c, args[3])) << 32 | word(c, args[2]);
    const wide = api.JSValueToBoolean(c, args[4]);
    if (api.JSValueIsString(c, args[1])) {
        const string = api.JSValueToStringCopy(c, args[1], exception) orelse return null;
        defer api.JSStringRelease(string);
        const len = api.JSStringGetLength(string);
        if (len == 0) return answer(c, bun_hash.hash(algo, seed, ""), wide, exception);
        const chars = api.JSStringGetCharactersPtr(string)[0..len];
        var room: [3072]u8 = undefined;
        const allocator = std.heap.smp_allocator;
        const text: []u8 = if (len * 3 <= room.len) &room else allocator.alloc(u8, len * 3) catch return api.JSValueMakeNull(c);
        defer if (len * 3 > room.len) allocator.free(text);
        return answer(c, bun_hash.hash(algo, seed, text[0..buffer_native.encodeUtf8(text, chars)]), wide, exception);
    }
    const object = api.JSValueToObject(c, args[1].?, exception) orelse return api.JSValueMakeNull(c);
    const len = api.JSObjectGetTypedArrayByteLength(c, object, exception);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, object, exception);
    // The pointer is to the start of the buffer, whichever part of it the view shows.
    const offset = api.JSObjectGetTypedArrayByteOffset(c, object, exception);
    const input: []const u8 = if (len > 0 and ptr != null) @as([*]const u8, @ptrCast(ptr.?))[offset..][0..len] else "";
    return answer(c, bun_hash.hash(algo, seed, input), wide, exception);
}

fn answer(c: *types.JSContextRef, value: u64, wide: bool, exception: api.ExceptionRef) ?*types.JSValue {
    if (!wide) return api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @truncate(value))));
    if (comptime options.use_zig_js) return api.JSBigIntCreateWithUInt64(c, value, exception);
    const halves = [_]?*types.JSValue{
        api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @truncate(value)))),
        api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @truncate(value >> 32)))),
    };
    return @ptrCast(api.JSObjectMakeArray(c, halves.len, &halves, exception));
}

/// A Blob's bytes in a new Uint8Array, or null for anything but a Blob. Its own
/// methods give a promise, which a call that has to answer at once cannot use.
fn blobBytesNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1) return api.JSValueMakeNull(c);
    const len = api.ZJSBlobCopyBytes(c, args[0], null, 0);
    if (len == std.math.maxInt(usize)) return api.JSValueMakeNull(c);
    const array = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, len, exception) orelse return null;
    if (len > 0) {
        const bytes = api.JSObjectGetTypedArrayBytesPtr(c, array, exception) orelse return null;
        _ = api.ZJSBlobCopyBytes(c, args[0], @ptrCast(bytes), len);
    }
    return @ptrCast(array);
}

fn word(ctx: *types.JSContextRef, value: ?*types.JSValue) u32 {
    const number = api.JSValueToNumber(ctx, value orelse return 0, null);
    return if (number >= 0 and number <= std.math.maxInt(u32)) @intFromFloat(number) else 0;
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_bun_hash", hashNative);
    // Only zig-js has the call for it.
    if (comptime options.use_zig_js) callback.registerCallback(ctx, global, "__home_tool_blob_bytes", blobBytesNative);
}
