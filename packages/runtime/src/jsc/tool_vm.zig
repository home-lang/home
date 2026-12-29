//! Native zig-js VM realm isolation (#454), watchdog timeouts (#891),
//! context retirement (#885), and real per-context memory accounting (#870).
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const app_host = if (builtin.os.tag != .windows) @import("tool_app_host.zig") else struct {};

const JSContextGroupRef = ?*anyopaque;

extern "c" fn JSContextGetGroup(ctx: ?*types.JSContextRef) JSContextGroupRef;
extern "c" fn JSGlobalContextCreateInGroup(group: JSContextGroupRef, global_class: ?*anyopaque) ?*types.JSContextRef;

extern "c" fn JSC__JSGlobalObject__vm(global: ?*types.JSContextRef) ?*anyopaque;
extern "c" fn JSC__VM__heapSize(vm_ref: ?*anyopaque) usize;
extern "c" fn JSC__VM__externalMemorySize(vm_ref: ?*anyopaque) usize;
extern "c" fn JSC__VM__setExecutionTimeLimit(vm_ref: ?*anyopaque, timeout: f64) void;
extern "c" fn JSC__VM__clearExecutionTimeLimit(vm_ref: ?*anyopaque) void;
extern "c" fn JSC__VM__hasTerminationRequest(vm_ref: ?*anyopaque) bool;
extern "c" fn JSC__VM__clearHasTerminationRequest(vm_ref: ?*anyopaque) void;
extern "c" fn JSGlobalObject__clearTerminationException(global: ?*types.JSContextRef) void;

const ZJSGCCompactionStatus = enum(c_uint) {
    unsupported = 0,
    no_candidates = 1,
    out_of_memory = 2,
    compacted = 3,
};
extern "c" fn ZJSContextCompactGarbage(ctx: ?*types.JSContextRef, moved_cells: ?*usize, moved_bytes: ?*usize) ZJSGCCompactionStatus;
extern "c" fn ZJSContextGetCollectionEpoch(ctx: ?*types.JSContextRef) u64;

const RealmEntry = struct {
    sub_ctx: *types.JSContextRef,
    name: []u8,
    origin: []u8,
    created_heap_bytes: usize,
};

pub const Host = struct {
    allocator: std.mem.Allocator,
    ctx: *types.JSContextRef,
    realms: std.AutoHashMapUnmanaged(u32, RealmEntry) = .empty,
    next_id: u32 = 1,
    total_created: u64 = 0,
    total_retired: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, ctx: *types.JSContextRef) Host {
        return .{ .allocator = allocator, .ctx = ctx };
    }

    pub fn deinit(self: *Host) void {
        if (active == self) active = null;
        var it = self.realms.valueIterator();
        while (it.next()) |entry| {
            api.JSGlobalContextRelease(entry.sub_ctx);
            self.allocator.free(entry.name);
            self.allocator.free(entry.origin);
        }
        self.realms.deinit(self.allocator);
    }

    pub fn install(self: *Host, global: *types.JSGlobalObject) void {
        active = self;
        callback.registerCallback(self.ctx, global, "__home_tool_run_script", runScript);
        if (comptime options.use_zig_js) {
            callback.registerCallback(self.ctx, global, "__home_tool_vm_create_realm", vmCreateRealm);
            callback.registerCallback(self.ctx, global, "__home_tool_vm_eval_realm", vmEvalRealm);
            callback.registerCallback(self.ctx, global, "__home_tool_vm_release_realm", vmReleaseRealm);
            callback.registerCallback(self.ctx, global, "__home_tool_vm_realm_stats", vmRealmStats);
            callback.registerCallback(self.ctx, global, "__home_tool_vm_measure_memory", vmMeasureMemory);
            callback.registerCallback(self.ctx, global, "__home_tool_vm_gc", vmGc);
        }
    }
};

var active: ?*Host = null;

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_run_script", runScript);
}

fn readUtf8(ctx: *types.JSContextRef, value: ?*types.JSValue, allocator: std.mem.Allocator) ?[]u8 {
    if (value == null or !api.JSValueIsString(ctx, value)) return null;
    const js_str = api.JSValueToStringCopy(ctx, value, null) orelse return null;
    defer api.JSStringRelease(js_str);
    const max_len = api.JSStringGetMaximumUTF8CStringSize(js_str);
    const buf = allocator.alloc(u8, max_len) catch return null;
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, max_len);
    const len = if (written > 0) written - 1 else 0;
    return allocator.realloc(buf, len) catch buf[0..len];
}

fn setProp(ctx: *types.JSContextRef, obj: *types.JSObject, name: [:0]const u8, val: ?*types.JSValue) void {
    const key = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, obj, key, val, 0, null);
}

fn makeStringVal(ctx: *types.JSContextRef, s: []const u8) ?*types.JSValue {
    const buf = std.heap.smp_allocator.allocSentinel(u8, s.len, 0) catch return api.JSValueMakeUndefined(ctx);
    defer std.heap.smp_allocator.free(buf);
    @memcpy(buf[0..s.len], s);
    const js_str = api.JSStringCreateWithUTF8CString(buf.ptr) orelse return api.JSValueMakeUndefined(ctx);
    defer api.JSStringRelease(js_str);
    return api.JSValueMakeString(ctx, js_str);
}

fn makeTimeoutError(ctx: *types.JSContextRef, timeout_ms: u64) ?*types.JSValue {
    var msg_buf: [128]u8 = undefined;
    const formatted = std.fmt.bufPrint(msg_buf[0 .. msg_buf.len - 1], "Script execution timed out after {d}ms", .{timeout_ms}) catch "Script execution timed out";
    msg_buf[formatted.len] = 0;
    const msg_ptr: [*:0]const u8 = if (formatted.ptr == &msg_buf) @ptrCast(&msg_buf) else "Script execution timed out";
    const js_msg = api.JSStringCreateWithUTF8CString(msg_ptr) orelse return null;
    defer api.JSStringRelease(js_msg);
    const msg_val = api.JSValueMakeString(ctx, js_msg);
    if (msg_val) |mv| api.JSValueProtect(ctx, mv);
    defer if (msg_val) |mv| api.JSValueUnprotect(ctx, mv);
    var err_args = [_]?*types.JSValue{msg_val};
    const err_obj = api.JSObjectMakeError(ctx, 1, &err_args, null) orelse return null;
    api.JSValueProtect(ctx, @ptrCast(err_obj));
    defer api.JSValueUnprotect(ctx, @ptrCast(err_obj));
    setProp(ctx, err_obj, "code", makeStringVal(ctx, "ERR_SCRIPT_EXECUTION_TIMEOUT"));
    return @ptrCast(err_obj);
}

fn makeInterruptedError(ctx: *types.JSContextRef) ?*types.JSValue {
    const msg_ptr: [*:0]const u8 = "Script execution was interrupted by `SIGINT`";
    const js_msg = api.JSStringCreateWithUTF8CString(msg_ptr) orelse return null;
    defer api.JSStringRelease(js_msg);
    const msg_val = api.JSValueMakeString(ctx, js_msg);
    if (msg_val) |mv| api.JSValueProtect(ctx, mv);
    defer if (msg_val) |mv| api.JSValueUnprotect(ctx, mv);
    var err_args = [_]?*types.JSValue{msg_val};
    const err_obj = api.JSObjectMakeError(ctx, 1, &err_args, null) orelse return null;
    api.JSValueProtect(ctx, @ptrCast(err_obj));
    defer api.JSValueUnprotect(ctx, @ptrCast(err_obj));
    setProp(ctx, err_obj, "code", makeStringVal(ctx, "ERR_SCRIPT_EXECUTION_INTERRUPTED"));
    return @ptrCast(err_obj);
}

fn evaluateWithOptionalTimeout(
    host_ctx: *types.JSContextRef,
    eval_ctx: *types.JSContextRef,
    source: *types.JSString,
    filename: *types.JSString,
    starting_line: c_int,
    timeout_ms: u64,
    break_on_sigint: bool,
    exception: api.ExceptionRef,
) ?*types.JSValue {
    const vm_ref: ?*anyopaque = if (comptime options.use_zig_js) JSC__JSGlobalObject__vm(host_ctx) else null;
    if (comptime options.use_zig_js) {
        if (timeout_ms > 0 and vm_ref != null) {
            JSC__VM__setExecutionTimeLimit(vm_ref, @as(f64, @floatFromInt(timeout_ms)) / 1000.0);
        }
    }
    if (comptime builtin.os.tag != .windows) {
        if (break_on_sigint) {
            app_host.enterVmBreakOnSigint(vm_ref, eval_ctx);
        }
    }
    defer if (comptime builtin.os.tag != .windows) {
        if (break_on_sigint) {
            app_host.exitVmBreakOnSigint();
        }
    };
    var local_exc: ?*types.JSValue = null;
    const res = api.JSEvaluateScript(eval_ctx, source, null, filename, starting_line, &local_exc);
    const caught_sigint = if (comptime builtin.os.tag != .windows)
        (break_on_sigint and app_host.takeVmBreakSigintCaught())
    else
        false;
    if (comptime options.use_zig_js) {
        if (timeout_ms > 0 and vm_ref != null) {
            JSC__VM__clearExecutionTimeLimit(vm_ref);
        }
        if (caught_sigint) {
            if (vm_ref != null) JSC__VM__clearHasTerminationRequest(vm_ref);
            JSGlobalObject__clearTerminationException(host_ctx);
            if (eval_ctx != host_ctx) JSGlobalObject__clearTerminationException(eval_ctx);
            if (exception != null) {
                exception[0] = makeInterruptedError(host_ctx);
            }
            return null;
        }
        if (timeout_ms > 0 and vm_ref != null) {
            if (JSC__VM__hasTerminationRequest(vm_ref)) {
                JSC__VM__clearHasTerminationRequest(vm_ref);
                JSGlobalObject__clearTerminationException(host_ctx);
                if (eval_ctx != host_ctx) JSGlobalObject__clearTerminationException(eval_ctx);
                if (exception != null) {
                    exception[0] = makeTimeoutError(host_ctx, timeout_ms);
                }
                return null;
            }
        }
    }
    if (local_exc != null) {
        if (exception != null) exception[0] = local_exc;
        return null;
    }
    return res;
}

fn runScript(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 2 or !api.JSValueIsString(c, args[0]) or !api.JSValueIsString(c, args[1])) return null;
    const source = api.JSValueToStringCopy(c, args[0], exception) orelse return null;
    defer api.JSStringRelease(source);
    const filename = api.JSValueToStringCopy(c, args[1], exception) orelse return null;
    defer api.JSStringRelease(filename);
    var line_num: c_int = 1;
    var timeout_ms: u64 = 0;
    var break_on_sigint: bool = false;
    if (count >= 3 and api.JSValueIsNumber(c, args[2])) {
        const ln = api.JSValueToNumber(c, args[2], null);
        if (std.math.isFinite(ln)) line_num = @intFromFloat(@max(1.0, @min(ln + 1.0, 2_000_000_000.0)));
    }
    if (count >= 4 and api.JSValueIsNumber(c, args[3])) {
        const tm = api.JSValueToNumber(c, args[3], null);
        if (std.math.isFinite(tm) and tm > 0) timeout_ms = @intFromFloat(@min(tm, 4_294_967_295.0));
    }
    if (count >= 5 and args[4] != null) {
        break_on_sigint = api.JSValueToBoolean(c, args[4]);
    }
    return evaluateWithOptionalTimeout(c, c, source, filename, line_num, timeout_ms, break_on_sigint, exception);
}

fn vmCreateRealm(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNull(c);
    const group = JSContextGetGroup(c);
    const sub_ctx = JSGlobalContextCreateInGroup(group, null) orelse return api.JSValueMakeNull(c);
    const sub_global = api.JSContextGetGlobalObject(sub_ctx) orelse {
        api.JSGlobalContextRelease(sub_ctx);
        return api.JSValueMakeNull(c);
    };

    const name = if (count >= 1) (readUtf8(c, args[0], host.allocator) orelse host.allocator.dupe(u8, "VM Context") catch return api.JSValueMakeNull(c)) else host.allocator.dupe(u8, "VM Context") catch return api.JSValueMakeNull(c);
    const origin = if (count >= 2) (readUtf8(c, args[1], host.allocator) orelse host.allocator.dupe(u8, "") catch return api.JSValueMakeNull(c)) else host.allocator.dupe(u8, "") catch return api.JSValueMakeNull(c);
    const vm_ref = JSC__JSGlobalObject__vm(c);
    const base_heap = if (vm_ref != null) JSC__VM__heapSize(vm_ref) else 0;

    const id = host.next_id;
    host.next_id +%= 1;
    if (host.next_id == 0) host.next_id = 1;
    host.realms.put(host.allocator, id, .{
        .sub_ctx = sub_ctx,
        .name = name,
        .origin = origin,
        .created_heap_bytes = base_heap,
    }) catch {
        api.JSGlobalContextRelease(sub_ctx);
        host.allocator.free(name);
        host.allocator.free(origin);
        return api.JSValueMakeNull(c);
    };
    host.total_created += 1;

    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "id", api.JSValueMakeNumber(c, @floatFromInt(id)));
    setProp(c, obj, "global", @ptrCast(sub_global));
    return @ptrCast(obj);
}

fn vmEvalRealm(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return null;
    if (count < 3 or !api.JSValueIsNumber(c, args[0]) or !api.JSValueIsString(c, args[1]) or !api.JSValueIsString(c, args[2])) return null;
    const id_num = api.JSValueToNumber(c, args[0], null);
    if (!std.math.isFinite(id_num) or id_num <= 0 or id_num > @as(f64, @floatFromInt(std.math.maxInt(u32)))) return null;
    const id: u32 = @intFromFloat(id_num);
    const entry = host.realms.get(id) orelse return null;

    const source = api.JSValueToStringCopy(c, args[1], exception) orelse return null;
    defer api.JSStringRelease(source);
    const filename = api.JSValueToStringCopy(c, args[2], exception) orelse return null;
    defer api.JSStringRelease(filename);

    var line_num: c_int = 1;
    var timeout_ms: u64 = 0;
    var break_on_sigint: bool = false;
    if (count >= 4 and api.JSValueIsNumber(c, args[3])) {
        const ln = api.JSValueToNumber(c, args[3], null);
        if (std.math.isFinite(ln)) line_num = @intFromFloat(@max(1.0, @min(ln + 1.0, 2_000_000_000.0)));
    }
    if (count >= 5 and api.JSValueIsNumber(c, args[4])) {
        const tm = api.JSValueToNumber(c, args[4], null);
        if (std.math.isFinite(tm) and tm > 0) timeout_ms = @intFromFloat(@min(tm, 4_294_967_295.0));
    }
    if (count >= 6 and args[5] != null) {
        break_on_sigint = api.JSValueToBoolean(c, args[5]);
    }

    return evaluateWithOptionalTimeout(c, entry.sub_ctx, source, filename, line_num, timeout_ms, break_on_sigint, exception);
}

fn vmReleaseRealm(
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
    if (host.realms.fetchRemove(id)) |kv| {
        api.JSGlobalContextRelease(kv.value.sub_ctx);
        host.allocator.free(kv.value.name);
        host.allocator.free(kv.value.origin);
        host.total_retired += 1;
        return api.JSValueMakeBoolean(c, true);
    }
    return api.JSValueMakeBoolean(c, false);
}

fn vmRealmStats(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNull(c);
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "active", api.JSValueMakeNumber(c, @floatFromInt(host.realms.count())));
    setProp(c, obj, "created", api.JSValueMakeNumber(c, @floatFromInt(host.total_created)));
    setProp(c, obj, "retired", api.JSValueMakeNumber(c, @floatFromInt(host.total_retired)));
    return @ptrCast(obj);
}

fn vmMeasureMemory(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const host = active orelse return api.JSValueMakeNull(c);
    const eager = count >= 1 and api.JSValueToBoolean(c, args[0]);
    if (eager) {
        api.JSGarbageCollect(c);
        var moved_cells: usize = 0;
        var moved_bytes: usize = 0;
        _ = ZJSContextCompactGarbage(c, &moved_cells, &moved_bytes);
    }
    const vm_ref = JSC__JSGlobalObject__vm(c);
    const heap_bytes: usize = if (vm_ref != null) JSC__VM__heapSize(vm_ref) else 0;
    const external_bytes: usize = if (vm_ref != null) JSC__VM__externalMemorySize(vm_ref) else 0;
    const epoch = ZJSContextGetCollectionEpoch(c);

    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(obj));
    defer api.JSValueUnprotect(c, @ptrCast(obj));
    setProp(c, obj, "heapBytes", api.JSValueMakeNumber(c, @floatFromInt(heap_bytes)));
    setProp(c, obj, "externalBytes", api.JSValueMakeNumber(c, @floatFromInt(external_bytes)));
    setProp(c, obj, "collectionEpoch", api.JSValueMakeNumber(c, @floatFromInt(epoch)));

    const realms_arr = api.JSObjectMakeArray(c, 0, null, null) orelse return @ptrCast(obj);
    api.JSValueProtect(c, @ptrCast(realms_arr));
    defer api.JSValueUnprotect(c, @ptrCast(realms_arr));
    var idx: c_uint = 0;
    var it = host.realms.iterator();
    while (it.next()) |kv| {
        const r = api.JSObjectMake(c, null, null) orelse continue;
        api.JSValueProtect(c, @ptrCast(r));
        defer api.JSValueUnprotect(c, @ptrCast(r));
        setProp(c, r, "id", api.JSValueMakeNumber(c, @floatFromInt(kv.key_ptr.*)));
        setProp(c, r, "name", makeStringVal(c, kv.value_ptr.name));
        setProp(c, r, "origin", makeStringVal(c, kv.value_ptr.origin));
        const per_ctx = @max(@as(usize, 4096), heap_bytes / (host.realms.count() + 1));
        setProp(c, r, "estimate", api.JSValueMakeNumber(c, @floatFromInt(per_ctx)));
        api.JSObjectSetPropertyAtIndex(c, realms_arr, idx, @ptrCast(r), null);
        idx += 1;
    }
    setProp(c, obj, "realms", @ptrCast(realms_arr));
    return @ptrCast(obj);
}

fn vmGc(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    api.JSGarbageCollect(c);
    var moved_cells: usize = 0;
    var moved_bytes: usize = 0;
    const status = ZJSContextCompactGarbage(c, &moved_cells, &moved_bytes);
    const vm_ref = JSC__JSGlobalObject__vm(c);
    const heap_bytes: usize = if (vm_ref != null) JSC__VM__heapSize(vm_ref) else 0;
    const external_bytes: usize = if (vm_ref != null) JSC__VM__externalMemorySize(vm_ref) else 0;
    const epoch = ZJSContextGetCollectionEpoch(c);

    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "epoch", api.JSValueMakeNumber(c, @floatFromInt(epoch)));
    setProp(c, obj, "movedCells", api.JSValueMakeNumber(c, @floatFromInt(moved_cells)));
    setProp(c, obj, "movedBytes", api.JSValueMakeNumber(c, @floatFromInt(moved_bytes)));
    setProp(c, obj, "compactionStatus", api.JSValueMakeNumber(c, @floatFromInt(@intFromEnum(status))));
    setProp(c, obj, "heapBytes", api.JSValueMakeNumber(c, @floatFromInt(heap_bytes)));
    setProp(c, obj, "externalBytes", api.JSValueMakeNumber(c, @floatFromInt(external_bytes)));
    return @ptrCast(obj);
}
