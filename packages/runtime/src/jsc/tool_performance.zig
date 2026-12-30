//! Native monotonic clock, OS memory/rusage counters, and GC triggers (#869, #873, #1145).
const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const ZJSGCCompactionStatus = enum(c_uint) {
    compacted = 0,
    no_candidates = 1,
    unsupported = 2,
    out_of_memory = 3,
};

extern "c" fn ZJSContextCompactGarbage(ctx: ?*types.JSContextRef, moved_cells: ?*usize, moved_bytes: ?*usize) ZJSGCCompactionStatus;
extern "c" fn ZJSContextGetCollectionEpoch(ctx: ?*types.JSContextRef) u64;
extern "c" fn JSContextGetGroup(ctx: ?*types.JSContextRef) ?*anyopaque;
extern "c" fn JSC__VM__heapSize(vm_ref: ?*anyopaque) usize;
extern "c" fn JSC__VM__blockBytesAllocated(vm_ref: ?*anyopaque) usize;
extern "c" fn JSC__VM__externalMemorySize(vm_ref: ?*anyopaque) usize;

const glibc_trim = if (builtin.os.tag == .linux and builtin.link_libc and builtin.abi.isGnu()) struct {
    extern "c" fn malloc_trim(pad: usize) c_int;
    fn trim() void {
        _ = malloc_trim(0);
    }
} else struct {
    fn trim() void {}
};

fn setProp(ctx: *types.JSContextRef, obj: *types.JSObject, name: [:0]const u8, val: ?*types.JSValue) void {
    const key = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(key);
    api.JSObjectSetProperty(ctx, obj, key, val, 0, null);
}

const OsMemorySample = struct {
    rss_bytes: u64 = 0,
    peak_rss_bytes: u64 = 0,
    virtual_bytes: u64 = 0,
    page_faults: u64 = 0,
};

fn readOsMemorySample() OsMemorySample {
    var sample: OsMemorySample = .{};
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    if (std.c.getrusage(std.c.rusage.SELF, &ru) == 0) {
        const raw_maxrss: u64 = if (ru.maxrss > 0) @intCast(ru.maxrss) else 0;
        // On macOS ru_maxrss is already in bytes; on Linux/BSD it is in KiB.
        sample.peak_rss_bytes = if (comptime builtin.os.tag == .macos) raw_maxrss else raw_maxrss * 1024;
        const minflt: u64 = if (ru.minflt > 0) @intCast(ru.minflt) else 0;
        const majflt: u64 = if (ru.majflt > 0) @intCast(ru.majflt) else 0;
        sample.page_faults = minflt + majflt;
    }

    if (comptime builtin.os.tag == .macos) {
        const MachTaskBasicInfo = extern struct {
            virtual_size: u64,
            resident_size: u64,
            resident_size_max: u64,
            user_time_sec: i32,
            user_time_usec: i32,
            system_time_sec: i32,
            system_time_usec: i32,
            policy: i32,
            suspend_count: i32,
        };
        const mach = struct {
            extern "c" fn mach_task_self() u32;
            extern "c" fn task_info(target_task: u32, flavor: u32, info_out: *anyopaque, count: *u32) c_int;
        };
        const MACH_TASK_BASIC_INFO: u32 = 20;
        var info: MachTaskBasicInfo = std.mem.zeroes(MachTaskBasicInfo);
        var count: u32 = @sizeOf(MachTaskBasicInfo) / @sizeOf(u32);
        if (mach.task_info(mach.mach_task_self(), MACH_TASK_BASIC_INFO, &info, &count) == 0) {
            sample.rss_bytes = info.resident_size;
            sample.virtual_bytes = info.virtual_size;
            if (info.resident_size_max > sample.peak_rss_bytes) {
                sample.peak_rss_bytes = info.resident_size_max;
            }
        }
    } else if (comptime builtin.os.tag == .linux) {
        const io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().readFileAlloc(io, "/proc/self/statm", std.heap.page_allocator, std.Io.Limit.limited(4096))) |raw| {
            defer std.heap.page_allocator.free(raw);
            var it = std.mem.tokenizeScalar(u8, std.mem.trim(u8, raw, " \t\r\n"), ' ');
            const page_size: u64 = std.heap.pageSize();
            if (it.next()) |vsz_tok| {
                const pages = std.fmt.parseInt(u64, vsz_tok, 10) catch 0;
                sample.virtual_bytes = pages * page_size;
            }
            if (it.next()) |rss_tok| {
                const pages = std.fmt.parseInt(u64, rss_tok, 10) catch 0;
                sample.rss_bytes = pages * page_size;
            }
        } else |_| {}
    }

    if (sample.rss_bytes == 0) sample.rss_bytes = sample.peak_rss_bytes;
    if (sample.peak_rss_bytes < sample.rss_bytes) sample.peak_rss_bytes = sample.rss_bytes;
    if (sample.virtual_bytes < sample.rss_bytes) sample.virtual_bytes = sample.rss_bytes;
    return sample;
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

fn processMemoryUsageNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const s = readOsMemorySample();
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "rss", api.JSValueMakeNumber(c, @floatFromInt(s.rss_bytes)));
    setProp(c, obj, "peakRss", api.JSValueMakeNumber(c, @floatFromInt(s.peak_rss_bytes)));
    setProp(c, obj, "virtualSize", api.JSValueMakeNumber(c, @floatFromInt(s.virtual_bytes)));
    setProp(c, obj, "pageFaults", api.JSValueMakeNumber(c, @floatFromInt(s.page_faults)));
    if (comptime build_options.use_zig_js) {
        if (JSContextGetGroup(c)) |vm_ref| {
            const heap_used = JSC__VM__heapSize(vm_ref);
            const heap_total = JSC__VM__blockBytesAllocated(vm_ref);
            const external = JSC__VM__externalMemorySize(vm_ref);
            if (heap_used > 0) setProp(c, obj, "heapUsed", api.JSValueMakeNumber(c, @floatFromInt(heap_used)));
            if (heap_total > 0) setProp(c, obj, "heapTotal", api.JSValueMakeNumber(c, @floatFromInt(@max(heap_total, heap_used))));
            setProp(c, obj, "external", api.JSValueMakeNumber(c, @floatFromInt(external)));
        }
    }
    return @ptrCast(obj);
}

fn processResourceUsageNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    if (std.c.getrusage(std.c.rusage.SELF, &ru) != 0)
        return api.JSValueMakeNull(c);
    const user_us: i64 = @as(i64, @intCast(ru.utime.sec)) * 1_000_000 + @as(i64, @intCast(ru.utime.usec));
    const sys_us: i64 = @as(i64, @intCast(ru.stime.sec)) * 1_000_000 + @as(i64, @intCast(ru.stime.usec));
    // Node/Bun report maxRSS in kilobytes.
    const max_rss_kb: i64 = if (comptime builtin.os.tag == .macos)
        @divTrunc(@as(i64, @intCast(ru.maxrss)), 1024)
    else
        @as(i64, @intCast(ru.maxrss));
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "userCPUTime", api.JSValueMakeNumber(c, @floatFromInt(@max(user_us, 0))));
    setProp(c, obj, "systemCPUTime", api.JSValueMakeNumber(c, @floatFromInt(@max(sys_us, 0))));
    setProp(c, obj, "maxRSS", api.JSValueMakeNumber(c, @floatFromInt(@max(max_rss_kb, 0))));
    setProp(c, obj, "sharedMemorySize", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.ixrss, 0))));
    setProp(c, obj, "unsharedDataSize", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.idrss, 0))));
    setProp(c, obj, "unsharedStackSize", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.isrss, 0))));
    setProp(c, obj, "minorPageFault", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.minflt, 0))));
    setProp(c, obj, "majorPageFault", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.majflt, 0))));
    setProp(c, obj, "swappedOut", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.nswap, 0))));
    setProp(c, obj, "fsRead", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.inblock, 0))));
    setProp(c, obj, "fsWrite", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.oublock, 0))));
    setProp(c, obj, "ipcSent", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.msgsnd, 0))));
    setProp(c, obj, "ipcReceived", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.msgrcv, 0))));
    setProp(c, obj, "signalsCount", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.nsignals, 0))));
    setProp(c, obj, "voluntaryContextSwitches", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.nvcsw, 0))));
    setProp(c, obj, "involuntaryContextSwitches", api.JSValueMakeNumber(c, @floatFromInt(@max(ru.nivcsw, 0))));
    return @ptrCast(obj);
}

fn gcRunNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const moved_cells: usize = 0;
    const moved_bytes: usize = 0;
    var epoch: u64 = 0;
    if (comptime build_options.use_zig_js) {
        api.JSGarbageCollect(c);
        epoch = ZJSContextGetCollectionEpoch(c);
    } else {
        api.JSGarbageCollect(c);
    }
    glibc_trim.trim();
    const s = readOsMemorySample();
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    setProp(c, obj, "epoch", api.JSValueMakeNumber(c, @floatFromInt(epoch)));
    setProp(c, obj, "movedCells", api.JSValueMakeNumber(c, @floatFromInt(moved_cells)));
    setProp(c, obj, "movedBytes", api.JSValueMakeNumber(c, @floatFromInt(moved_bytes)));
    setProp(c, obj, "rss", api.JSValueMakeNumber(c, @floatFromInt(s.rss_bytes)));
    return @ptrCast(obj);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_monotonic_millis", milliseconds);
    callback.registerCallback(ctx, global, "__home_tool_monotonic_nanos", nanoseconds);
    callback.registerCallback(ctx, global, "__home_tool_rusage_ms", rusageMs);
    callback.registerCallback(ctx, global, "__home_tool_process_memory_usage", processMemoryUsageNative);
    callback.registerCallback(ctx, global, "__home_tool_process_resource_usage", processResourceUsageNative);
    callback.registerCallback(ctx, global, "__home_tool_gc_run", gcRunNative);
}
