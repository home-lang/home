//! Native monotonic clock and OS rusage counters for Performance API & ELU (#869, #873).
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

fn setProp(ctx: *types.JSContextRef, obj: *types.JSObject, name: [:0]const u8, val: ?*types.JSValue) void {
    const key = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, obj, key, val, 0, null);
}

fn milliseconds(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var timestamp: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &timestamp) != 0)
        return api.JSValueMakeNull(c);
    const result = @as(f64, @floatFromInt(timestamp.sec)) * 1.0e3 + @as(f64, @floatFromInt(timestamp.nsec)) / 1.0e6;
    return api.JSValueMakeNumber(c, result);
}

fn nanoseconds(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var timestamp: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &timestamp) != 0)
        return api.JSValueMakeNull(c);
    const result = @as(f64, @floatFromInt(timestamp.sec)) * 1.0e9 + @as(f64, @floatFromInt(timestamp.nsec));
    return api.JSValueMakeNumber(c, result);
}

fn rusageMs(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    if (std.c.getrusage(std.c.rusage.SELF, &ru) != 0)
        return api.JSValueMakeNull(c);
    const user_ms = @as(f64, @floatFromInt(ru.utime.sec)) * 1000.0 + @as(f64, @floatFromInt(ru.utime.usec)) / 1000.0;
    const sys_ms = @as(f64, @floatFromInt(ru.stime.sec)) * 1000.0 + @as(f64, @floatFromInt(ru.stime.usec)) / 1000.0;
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "userMs", api.JSValueMakeNumber(c, user_ms));
    setProp(c, obj, "systemMs", api.JSValueMakeNumber(c, sys_ms));
    setProp(c, obj, "totalMs", api.JSValueMakeNumber(c, user_ms + sys_ms));
    setProp(c, obj, "maxRss", api.JSValueMakeNumber(c, @floatFromInt(ru.maxrss)));
    return @ptrCast(obj);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_monotonic_millis", milliseconds);
    callback.registerCallback(ctx, global, "__home_tool_monotonic_nanos", nanoseconds);
    callback.registerCallback(ctx, global, "__home_tool_rusage_ms", rusageMs);
}
