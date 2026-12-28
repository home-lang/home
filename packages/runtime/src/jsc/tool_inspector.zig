//! Native zig-js CDP Inspector & CPU Profiler bindings (#428, #888).
const std = @import("std");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const ZJSInspectorSessionRef = ?*anyopaque;
const ZJSInspectorMessageCallback = ?*const fn ([*]const u8, usize, ?*anyopaque) callconv(.c) void;

extern "c" fn JSGlobalContextSetInspectable(ctx: ?*types.JSContextRef, inspectable: bool) void;
extern "c" fn ZJSInspectorSessionCreate(
    ctx: ?*types.JSContextRef,
    cb: ZJSInspectorMessageCallback,
    user_data: ?*anyopaque,
) ZJSInspectorSessionRef;
extern "c" fn ZJSInspectorSessionDispatch(
    session_ref: ZJSInspectorSessionRef,
    message: [*c]const u8,
    message_length: usize,
) bool;
extern "c" fn ZJSInspectorSessionRelease(session_ref: ZJSInspectorSessionRef) void;
extern "c" fn ZJSContextStartCPUProfile(ctx: ?*types.JSContextRef, interval_us: u32) bool;
extern "c" fn ZJSContextStopCPUProfile(ctx: ?*types.JSContextRef) ?*types.JSString;

const SessionBox = struct {
    allocator: std.mem.Allocator,
    session: ZJSInspectorSessionRef = null,
    messages: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *SessionBox) void {
        if (comptime options.use_zig_js) {
            if (self.session != null) {
                ZJSInspectorSessionRelease(self.session);
                self.session = null;
            }
        }
        for (self.messages.items) |msg| self.allocator.free(msg);
        self.messages.deinit(self.allocator);
        self.allocator.destroy(self);
    }
};

fn onInspectorMessage(ptr: [*]const u8, len: usize, user_data: ?*anyopaque) callconv(.c) void {
    const raw = user_data orelse return;
    const box: *SessionBox = @ptrCast(@alignCast(raw));
    const copy = box.allocator.dupe(u8, ptr[0..len]) catch return;
    box.messages.append(box.allocator, copy) catch {
        box.allocator.free(copy);
    };
}

pub const Host = struct {
    allocator: std.mem.Allocator,
    ctx: *types.JSContextRef,
    sessions: std.AutoHashMapUnmanaged(u32, *SessionBox) = .empty,
    next_id: u32 = 1,

    pub fn init(allocator: std.mem.Allocator, ctx: *types.JSContextRef) Host {
        return .{ .allocator = allocator, .ctx = ctx };
    }

    pub fn deinit(self: *Host) void {
        if (active == self) active = null;
        var it = self.sessions.valueIterator();
        while (it.next()) |box_ptr| {
            box_ptr.*.deinit();
        }
        self.sessions.deinit(self.allocator);
    }

    pub fn install(self: *Host, global: *types.JSGlobalObject) void {
        active = self;
        if (comptime !options.use_zig_js) return;
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_connect", inspectorConnect);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_dispatch", inspectorDispatch);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_poll", inspectorPoll);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_disconnect", inspectorDisconnect);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_active_count", inspectorActiveCount);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_cpu_start", inspectorCpuStart);
        callback.registerCallback(self.ctx, global, "__home_tool_inspector_cpu_stop", inspectorCpuStop);
    }
};

var active: ?*Host = null;

fn drainMessagesToJsArray(ctx: *types.JSContextRef, box: *SessionBox) ?*types.JSValue {
    const arr = api.JSObjectMakeArray(ctx, 0, null, null) orelse return api.JSValueMakeNull(ctx);
    var idx: c_uint = 0;
    for (box.messages.items) |msg| {
        defer box.allocator.free(msg);
        const zbuf = box.allocator.allocSentinel(u8, msg.len, 0) catch continue;
        defer box.allocator.free(zbuf);
        @memcpy(zbuf[0..msg.len], msg);
        const js_str = api.JSStringCreateWithUTF8CString(zbuf.ptr) orelse continue;
        defer api.JSStringRelease(js_str);
        const val = api.JSValueMakeString(ctx, js_str);
        api.JSObjectSetPropertyAtIndex(ctx, arr, idx, val, null);
        idx += 1;
    }
    box.messages.clearRetainingCapacity();
    return @ptrCast(arr);
}

fn inspectorConnect(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNumber(c, -1);
    JSGlobalContextSetInspectable(c, true);
    const box = host.allocator.create(SessionBox) catch return api.JSValueMakeNumber(c, -1);
    box.* = .{ .allocator = host.allocator };
    const session = ZJSInspectorSessionCreate(c, onInspectorMessage, box) orelse {
        host.allocator.destroy(box);
        return api.JSValueMakeNumber(c, -1);
    };
    box.session = session;
    const id = host.next_id;
    host.next_id +%= 1;
    if (host.next_id == 0) host.next_id = 1;
    host.sessions.put(host.allocator, id, box) catch {
        box.deinit();
        return api.JSValueMakeNumber(c, -1);
    };
    return api.JSValueMakeNumber(c, @floatFromInt(id));
}

fn inspectorDispatch(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNull(c);
    if (count < 2 or !api.JSValueIsNumber(c, args[0]) or !api.JSValueIsString(c, args[1])) return api.JSValueMakeNull(c);
    const id_num = api.JSValueToNumber(c, args[0], null);
    if (!std.math.isFinite(id_num) or id_num <= 0 or id_num > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(id_num);
    const box = host.sessions.get(id) orelse return api.JSValueMakeNull(c);

    const js_str = api.JSValueToStringCopy(c, args[1], null) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(js_str);
    const max_len = api.JSStringGetMaximumUTF8CStringSize(js_str);
    const buf = host.allocator.alloc(u8, max_len) catch return api.JSValueMakeNull(c);
    defer host.allocator.free(buf);
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, max_len);
    const len = if (written > 0) written - 1 else 0;

    _ = ZJSInspectorSessionDispatch(box.session, buf.ptr, len);
    return drainMessagesToJsArray(c, box);
}

fn inspectorPoll(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNull(c);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNull(c);
    const id_num = api.JSValueToNumber(c, args[0], null);
    if (!std.math.isFinite(id_num) or id_num <= 0 or id_num > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return api.JSValueMakeNull(c);
    const id: u32 = @intFromFloat(id_num);
    const box = host.sessions.get(id) orelse return api.JSValueMakeNull(c);
    return drainMessagesToJsArray(c, box);
}

fn inspectorDisconnect(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeBoolean(c, false);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const id_num = api.JSValueToNumber(c, args[0], null);
    if (!std.math.isFinite(id_num) or id_num <= 0 or id_num > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return api.JSValueMakeBoolean(c, false);
    const id: u32 = @intFromFloat(id_num);
    if (host.sessions.fetchRemove(id)) |kv| {
        kv.value.deinit();
        return api.JSValueMakeBoolean(c, true);
    }
    return api.JSValueMakeBoolean(c, false);
}

fn inspectorActiveCount(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNumber(c, 0);
    return api.JSValueMakeNumber(c, @floatFromInt(host.sessions.count()));
}

fn inspectorCpuStart(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var interval_us: u32 = 1000;
    if (count >= 1 and api.JSValueIsNumber(c, args[0])) {
        const n = api.JSValueToNumber(c, args[0], null);
        if (std.math.isFinite(n) and n > 0) interval_us = @intFromFloat(@min(n, 60_000_000.0));
    }
    return api.JSValueMakeBoolean(c, ZJSContextStartCPUProfile(c, interval_us));
}

fn inspectorCpuStop(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const js_str = ZJSContextStopCPUProfile(c) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(js_str);
    return api.JSValueMakeString(c, js_str);
}
