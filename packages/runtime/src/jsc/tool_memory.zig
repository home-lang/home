//! Process memory, resource usage, heap accounting and explicit collection.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("build_options");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

/// `ZJSHeapStatistics` in zig-js's `Extensions.h`.
const HeapStatistics = extern struct {
    live_bytes: usize,
    last_full_collection_bytes: usize,
    external_bytes: usize,
    array_buffer_bytes: usize,
    live_cells: usize,
    protected_values: usize,
    global_objects: usize,
    collections: usize,
    full_collections: usize,
};
extern "c" fn ZJSContextGetHeapStatistics(ctx: ?*types.JSContextRef, statistics: *HeapStatistics) bool;
extern "c" fn ZJSContextCreateHeapSnapshot(ctx: ?*types.JSContextRef) ?*types.JSString;
extern "c" fn ZJSContextCreateProtectedTypeCounts(ctx: ?*types.JSContextRef) ?*types.JSString;
extern "c" fn ZJSBlobCopyBytes(ctx: ?*types.JSContextRef, value: ?*types.JSValue, exception: api.ExceptionRef) ?*types.JSValue;
extern "c" fn ZJSContextCollectGarbage(ctx: ?*types.JSContextRef) bool;

const ProcessMemory = struct { rss: u64, commit: u64, peak_commit: u64 };

/// `struct rusage_info_v4` in <sys/resource.h>, after its UUID.
const DarwinUsage = extern struct {
    uuid: [16]u8,
    before_resident: [6]u64,
    resident_size: u64,
    phys_footprint: u64,
    between: [20]u64,
    lifetime_max_phys_footprint: u64,
    after: [6]u64,

    comptime {
        std.debug.assert(@sizeOf(DarwinUsage) == 16 + 35 * 8);
        std.debug.assert(@offsetOf(DarwinUsage, "resident_size") == 16 + 6 * 8);
        std.debug.assert(@offsetOf(DarwinUsage, "lifetime_max_phys_footprint") == 16 + 28 * 8);
    }
};
extern "c" fn proc_pid_rusage(pid: c_int, flavor: c_int, buffer: *DarwinUsage) c_int;

fn processMemory() ?ProcessMemory {
    if (comptime builtin.os.tag.isDarwin()) {
        var usage: DarwinUsage = undefined;
        if (proc_pid_rusage(std.c.getpid(), 4, &usage) != 0) return null;
        return .{
            .rss = usage.resident_size,
            .commit = usage.phys_footprint,
            .peak_commit = usage.lifetime_max_phys_footprint,
        };
    }
    if (comptime builtin.os.tag == .linux) {
        // size resident shared text lib data dt, in pages
        const fd = std.c.open("/proc/self/statm", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        var buffer: [256]u8 = undefined;
        const len = std.c.read(fd, &buffer, buffer.len);
        if (len <= 0) return null;
        return parseStatm(buffer[0..@intCast(len)], std.heap.pageSize());
    }
    return null;
}

var linux_peak_commit: u64 = 0;

fn parseStatm(text: []const u8, page: u64) ?ProcessMemory {
    var fields = std.mem.tokenizeAny(u8, text, " \n");
    var pages: [7]u64 = @splat(0);
    for (&pages) |*field| field.* = std.fmt.parseInt(u64, fields.next() orelse return null, 10) catch return null;
    linux_peak_commit = @max(linux_peak_commit, pages[5] * page);
    return .{ .rss = pages[1] * page, .commit = pages[5] * page, .peak_commit = linux_peak_commit };
}

fn numbers(ctx: *types.JSContextRef, values: []const f64) ?*types.JSValue {
    var items: [16]?*types.JSValue = undefined;
    std.debug.assert(values.len <= items.len);
    for (values, items[0..values.len]) |value, *item| item.* = api.JSValueMakeNumber(ctx, value);
    return @ptrCast(api.JSObjectMakeArray(ctx, values.len, &items, null) orelse return api.JSValueMakeNull(ctx));
}

fn number(value: anytype) f64 {
    return @floatFromInt(value);
}

/// [rss, commit, peakCommit], or null when the system will not say.
fn processNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const memory = processMemory() orelse return api.JSValueMakeNull(c);
    return numbers(c, &.{ number(memory.rss), number(memory.commit), number(memory.peak_commit) });
}

/// The 16 fields of process.resourceUsage(), in its order.
fn resourceNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    var usage: std.c.rusage = std.mem.zeroes(std.c.rusage);
    if (std.c.getrusage(std.c.rusage.SELF, &usage) != 0) return api.JSValueMakeNull(c);
    return numbers(c, &.{
        number(usage.utime.sec) * 1e6 + number(usage.utime.usec),
        number(usage.stime.sec) * 1e6 + number(usage.stime.usec),
        number(usage.maxrss),
        number(usage.ixrss),
        number(usage.idrss),
        number(usage.isrss),
        number(usage.minflt),
        number(usage.majflt),
        number(usage.nswap),
        number(usage.inblock),
        number(usage.oublock),
        number(usage.msgsnd),
        number(usage.msgrcv),
        number(usage.nsignals),
        number(usage.nvcsw),
        number(usage.nivcsw),
    });
}

/// [live, afterFullCollection, external, arrayBuffers, cells, protected, globals]
fn heapNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime !options.use_zig_js) return api.JSValueMakeNull(c);
    var heap: HeapStatistics = undefined;
    if (!ZJSContextGetHeapStatistics(c, &heap)) return api.JSValueMakeNull(c);
    return numbers(c, &.{
        number(heap.live_bytes),
        number(heap.last_full_collection_bytes),
        number(heap.external_bytes),
        number(heap.array_buffer_bytes),
        number(heap.live_cells),
        number(heap.protected_values),
        number(heap.global_objects),
    });
}

fn snapshotNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime !options.use_zig_js) return api.JSValueMakeNull(c);
    const json = ZJSContextCreateHeapSnapshot(c) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(json);
    return api.JSValueMakeString(c, json);
}

fn protectedNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime !options.use_zig_js) return api.JSValueMakeNull(c);
    const json = ZJSContextCreateProtectedTypeCounts(c) orelse return api.JSValueMakeNull(c);
    defer api.JSStringRelease(json);
    return api.JSValueMakeString(c, json);
}

/// A Blob's bytes as a new Uint8Array, or null for any other value.
fn blobBytesNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, exception: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime !options.use_zig_js) return api.JSValueMakeNull(c);
    if (count < 1) return api.JSValueMakeNull(c);
    return ZJSBlobCopyBytes(c, args[0], exception) orelse api.JSValueMakeNull(c);
}

fn collectNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, _: usize, _: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime !options.use_zig_js) return api.JSValueMakeBoolean(c, false);
    return api.JSValueMakeBoolean(c, ZJSContextCollectGarbage(c));
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_memory_process", processNative);
    callback.registerCallback(ctx, global, "__home_tool_memory_resources", resourceNative);
    callback.registerCallback(ctx, global, "__home_tool_memory_heap", heapNative);
    callback.registerCallback(ctx, global, "__home_tool_memory_snapshot", snapshotNative);
    callback.registerCallback(ctx, global, "__home_tool_memory_collect", collectNative);
    callback.registerCallback(ctx, global, "__home_tool_memory_protected", protectedNative);
    callback.registerCallback(ctx, global, "__home_tool_blob_bytes", blobBytesNative);
}

test "statm pages become bytes" {
    linux_peak_commit = 0;
    const memory = parseStatm("1000 200 30 4 0 500 0\n", 4096).?;
    try std.testing.expectEqual(@as(u64, 200 * 4096), memory.rss);
    try std.testing.expectEqual(@as(u64, 500 * 4096), memory.commit);
    try std.testing.expectEqual(@as(u64, 600 * 4096), parseStatm("1 2 3 4 0 600 0", 4096).?.peak_commit);
    try std.testing.expectEqual(@as(u64, 600 * 4096), parseStatm("1 2 3 4 0 100 0", 4096).?.peak_commit);
    try std.testing.expect(parseStatm("1 2 x", 4096) == null);
}

test "the running process has resident memory" {
    if (comptime !(builtin.os.tag.isDarwin() or builtin.os.tag == .linux)) return error.SkipZigTest;
    const memory = processMemory().?;
    try std.testing.expect(memory.rss > 0 and memory.peak_commit >= memory.commit);
}
