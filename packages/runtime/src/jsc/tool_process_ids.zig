//! The POSIX calls behind process.setuid and its relatives, process.execve,
//! process.threadCpuUsage, fs.futimes and fs.lchmod. Each returns 0 or an errno;
//! tool_api_extras.js turns that into Node's errors.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const allocator = std.heap.c_allocator;

extern "c" fn setuid(id: c_uint) c_int;
extern "c" fn seteuid(id: c_uint) c_int;
extern "c" fn setgid(id: c_uint) c_int;
extern "c" fn setegid(id: c_uint) c_int;
extern "c" fn setgroups(count: if (builtin.os.tag == .linux) usize else c_int, groups: [*]const c_uint) c_int;
extern "c" fn initgroups(user: [*:0]const u8, group: c_uint) c_int;
extern "c" fn lchmod(path: [*:0]const u8, mode: std.c.mode_t) c_int;
extern "c" fn futimens(fd: c_int, times: *const [2]std.c.timespec) c_int;
extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn _exit(code: c_int) noreturn;

// Both start with the name, the password and the id we want; passwd's uid and
// group's gid sit at the same offset.
const Entry = extern struct { name: ?[*:0]const u8, password: ?[*:0]const u8, id: c_uint };
extern "c" fn getpwnam(name: [*:0]const u8) ?*const Entry;
extern "c" fn getgrnam(name: [*:0]const u8) ?*const Entry;

fn errnoOf(result: c_int) c_int {
    return if (result == 0) 0 else std.c._errno().*;
}

const Args = struct {
    ctx: *types.JSContextRef,
    count: usize,
    values: [*c]const ?*types.JSValue,

    fn number(self: Args, comptime T: type, index: usize) T {
        if (index >= self.count) return 0;
        return std.math.lossyCast(T, api.JSValueToNumber(self.ctx, self.values[index], null));
    }

    fn bytes(self: Args, index: usize) []const u8 {
        if (index >= self.count) return "";
        if (api.JSValueGetTypedArrayType(self.ctx, self.values[index], null) != .kJSTypedArrayTypeUint8Array) return "";
        const object = api.JSValueToObject(self.ctx, self.values[index], null) orelse return "";
        const length = api.JSObjectGetTypedArrayByteLength(self.ctx, object, null);
        if (length == 0) return "";
        const base: [*]const u8 = @ptrCast(api.JSObjectGetTypedArrayBytesPtr(self.ctx, object, null) orelse return "");
        return base[api.JSObjectGetTypedArrayByteOffset(self.ctx, object, null)..][0..length];
    }

    fn string(self: Args, index: usize) ?[:0]u8 {
        return allocator.dupeSentinel(u8, self.bytes(index), 0) catch null;
    }
};

const out_of_memory: c_int = @intCast(@backingInt(std.c.E.NOMEM));

/// (which, id)
fn setIdNative(args: Args) c_int {
    const id = args.number(c_uint, 1);
    return errnoOf(switch (args.number(u8, 0)) {
        0 => setuid(id),
        1 => seteuid(id),
        2 => setgid(id),
        else => setegid(id),
    });
}

/// (little-endian u32 ids)
fn setGroupsNative(args: Args) c_int {
    const raw = args.bytes(0);
    const ids = allocator.alloc(c_uint, raw.len / 4 + 1) catch return out_of_memory;
    defer allocator.free(ids);
    const count = raw.len / 4;
    for (ids[0..count], 0..) |*id, index| id.* = std.mem.readInt(u32, raw[index * 4 ..][0..4], .little);
    return errnoOf(setgroups(@intCast(count), ids.ptr));
}

/// (user, group)
fn initGroupsNative(args: Args) c_int {
    const user = args.string(0) orelse return out_of_memory;
    defer allocator.free(user);
    return errnoOf(initgroups(user, args.number(c_uint, 1)));
}

/// (name, whether it names a group) => id, or -1
fn lookupNative(args: Args) c_int {
    const name = args.string(0) orelse return -1;
    defer allocator.free(name);
    const entry = (if (args.number(u8, 1) == 1) getgrnam(name) else getpwnam(name)) orelse return -1;
    return @bitCast(entry.id);
}

/// (fd, atime seconds, atime nanoseconds, mtime seconds, mtime nanoseconds)
fn futimesNative(args: Args) c_int {
    const times = [2]std.c.timespec{
        .{ .sec = args.number(isize, 1), .nsec = args.number(isize, 2) },
        .{ .sec = args.number(isize, 3), .nsec = args.number(isize, 4) },
    };
    return errnoOf(futimens(args.number(c_int, 0), &times));
}

/// (path, mode)
fn lchmodNative(args: Args) c_int {
    if (comptime builtin.os.tag != .macos) return @intCast(@backingInt(std.c.E.OPNOTSUPP));
    const path = args.string(0) orelse return out_of_memory;
    defer allocator.free(path);
    return errnoOf(lchmod(path, args.number(std.c.mode_t, 1)));
}

/// Splits NUL-terminated strings into the vector execve wants.
fn vector(strings: []const u8) ?[:null]?[*:0]const u8 {
    const count = std.mem.countScalar(u8, strings, 0);
    const pointers = allocator.allocSentinel(?[*:0]const u8, count, null) catch return null;
    var rest = strings;
    for (pointers) |*pointer| {
        const end = std.mem.indexOfScalar(u8, rest, 0).?;
        pointer.* = rest[0..end :0].ptr;
        rest = rest[end + 1 ..];
    }
    return pointers;
}

/// (path, NUL-terminated arguments, NUL-terminated environment): only returns on failure.
fn execveNative(args: Args) c_int {
    const path = args.string(0) orelse return out_of_memory;
    defer allocator.free(path);
    const argv = vector(args.bytes(1)) orelse return out_of_memory;
    defer allocator.free(argv);
    const envp = vector(args.bytes(2)) orelse return out_of_memory;
    defer allocator.free(envp);
    // The new program must inherit the standard streams and nothing marked to close.
    for (0..3) |fd| {
        const flags = std.c.fcntl(@intCast(fd), std.c.F.GETFD, @as(c_int, 0));
        if (flags >= 0) _ = std.c.fcntl(@intCast(fd), std.c.F.SETFD, flags & ~@as(c_int, std.c.FD_CLOEXEC));
    }
    return errnoOf(execve(path, argv.ptr, envp.ptr));
}

fn reallyExitNative(args: Args) c_int {
    _exit(args.number(c_int, 0));
}

const ThreadTime = extern struct { seconds: c_int, microseconds: c_int };
const ThreadBasicInfo = extern struct {
    user_time: ThreadTime,
    system_time: ThreadTime,
    rest: [6]c_int,
};
extern "c" fn pthread_mach_thread_np(thread: std.c.pthread_t) c_uint;
extern "c" fn thread_info(thread: c_uint, flavor: c_uint, info: *ThreadBasicInfo, count: *c_uint) c_int;

/// This thread's CPU time in microseconds; `which` picks user or system.
fn threadCpu(which: u8) f64 {
    if (comptime builtin.os.tag == .macos) {
        var info: ThreadBasicInfo = undefined;
        var count: c_uint = @sizeOf(ThreadBasicInfo) / @sizeOf(c_uint);
        if (thread_info(pthread_mach_thread_np(std.c.pthread_self()), 3, &info, &count) != 0) return -1;
        const time = if (which == 0) info.user_time else info.system_time;
        return @as(f64, @floatFromInt(time.seconds)) * 1e6 + @as(f64, @floatFromInt(time.microseconds));
    } else {
        const rusage_thread = 1;
        var usage: std.c.rusage = undefined;
        if (std.c.getrusage(rusage_thread, &usage) != 0) return -1;
        const time = if (which == 0) usage.utime else usage.stime;
        return @as(f64, @floatFromInt(time.sec)) * 1e6 + @as(f64, @floatFromInt(time.usec));
    }
}

fn threadCpuNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, values: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    return api.JSValueMakeNumber(c, threadCpu((Args{ .ctx = c, .count = count, .values = values }).number(u8, 0)));
}

fn wrap(comptime native: fn (Args) c_int) api.JSObjectCallAsFunctionCallback {
    return struct {
        fn call(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, values: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
            const c = ctx orelse return null;
            return api.JSValueMakeNumber(c, @floatFromInt(native(.{ .ctx = c, .count = count, .values = values })));
        }
    }.call;
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    if (comptime builtin.os.tag == .windows) return;
    callback.registerCallback(ctx, global, "__home_tool_ids_set", wrap(setIdNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_setgroups", wrap(setGroupsNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_initgroups", wrap(initGroupsNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_lookup", wrap(lookupNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_futimes", wrap(futimesNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_lchmod", wrap(lchmodNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_execve", wrap(execveNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_exit", wrap(reallyExitNative));
    callback.registerCallback(ctx, global, "__home_tool_ids_thread_cpu", threadCpuNative);
}

test "vectors and thread time" {
    const pointers = vector("a\x00bc\x00").?;
    defer allocator.free(pointers);
    try std.testing.expectEqual(2, pointers.len);
    try std.testing.expectEqualStrings("bc", std.mem.span(pointers[1].?));
    try std.testing.expect(threadCpu(0) > 0);
    try std.testing.expect(threadCpu(1) >= 0);
    try std.testing.expectEqual(0, setuid(std.c.getuid()));
    try std.testing.expectEqual(0, getpwnam("root").?.id);
}
