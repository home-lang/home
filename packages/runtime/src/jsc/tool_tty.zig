//! Native terminal classification and read-only window-size queries.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const tool_fs = @import("tool_fs.zig");

const PtyC = if (builtin.os.tag == .macos or builtin.os.tag == .linux) struct {
    extern "c" fn openpty(
        amaster: *c_int,
        aslave: *c_int,
        name: ?[*]u8,
        termp: ?*const anyopaque,
        winp: ?*const std.posix.winsize,
    ) c_int;
    extern "c" fn setsid() std.c.pid_t;
    extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
} else struct {};

var saved_stdin_termios: ?std.posix.termios = null;

fn ptyOpen(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNull(c);
    var cols: u16 = 80;
    var rows: u16 = 24;
    if (count >= 1 and api.JSValueIsNumber(c, args[0])) {
        const n = api.JSValueToNumber(c, args[0], exception);
        if (std.math.isFinite(n) and n >= 1 and n <= 65535) cols = @intFromFloat(@trunc(n));
    }
    if (count >= 2 and api.JSValueIsNumber(c, args[1])) {
        const n = api.JSValueToNumber(c, args[1], exception);
        if (std.math.isFinite(n) and n >= 1 and n <= 65535) rows = @intFromFloat(@trunc(n));
    }
    var ws: std.posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
    var master: c_int = -1;
    var slave: c_int = -1;
    var name_buf: [256]u8 = @splat(0);
    if (PtyC.openpty(&master, &slave, &name_buf, null, &ws) != 0) return api.JSValueMakeNull(c);
    _ = std.c.fcntl(master, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    _ = std.c.fcntl(slave, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    const fl = std.c.fcntl(master, std.c.F.GETFL);
    if (fl >= 0) {
        const nonblock: c_int = @intCast(@as(u32, @bitCast(std.c.O{ .NONBLOCK = true })));
        _ = std.c.fcntl(master, std.c.F.SETFL, fl | nonblock);
    }
    const obj = api.JSObjectMake(c, null, null) orelse {
        _ = std.c.close(master);
        _ = std.c.close(slave);
        return api.JSValueMakeNull(c);
    };
    api.JSValueProtect(c, @ptrCast(obj));
    defer api.JSValueUnprotect(c, @ptrCast(obj));
    tool_fs.set(c, obj, "masterFd", api.JSValueMakeNumber(c, @floatFromInt(master)));
    tool_fs.set(c, obj, "slaveFd", api.JSValueMakeNumber(c, @floatFromInt(slave)));
    tool_fs.set(c, obj, "slaveName", tool_fs.text(c, std.mem.sliceTo(&name_buf, 0)));
    tool_fs.set(c, obj, "cols", api.JSValueMakeNumber(c, @floatFromInt(cols)));
    tool_fs.set(c, obj, "rows", api.JSValueMakeNumber(c, @floatFromInt(rows)));
    return @ptrCast(obj);
}

fn ptyResize(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeBoolean(c, false);
    if (count < 3 or !api.JSValueIsNumber(c, args[0]) or !api.JSValueIsNumber(c, args[1]) or !api.JSValueIsNumber(c, args[2]))
        return api.JSValueMakeBoolean(c, false);
    const fd_n = api.JSValueToNumber(c, args[0], exception);
    const cols_n = api.JSValueToNumber(c, args[1], exception);
    const rows_n = api.JSValueToNumber(c, args[2], exception);
    if (!std.math.isFinite(fd_n) or fd_n < 0 or !std.math.isFinite(cols_n) or cols_n < 1 or !std.math.isFinite(rows_n) or rows_n < 1)
        return api.JSValueMakeBoolean(c, false);
    const fd: c_int = @intFromFloat(@trunc(fd_n));
    var ws: std.posix.winsize = .{
        .row = @intFromFloat(@min(@trunc(rows_n), 65535.0)),
        .col = @intFromFloat(@min(@trunc(cols_n), 65535.0)),
        .xpixel = 0,
        .ypixel = 0,
    };
    const TIOCSWINSZ: c_ulong = if (builtin.os.tag == .macos) 0x80087467 else 0x5414;
    const rc = PtyC.ioctl(fd, TIOCSWINSZ, &ws);
    return api.JSValueMakeBoolean(c, rc == 0);
}

fn ptySetRawMode(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeBoolean(c, false);
    if (count < 2 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const fd_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(fd_n) or fd_n < 0) return api.JSValueMakeBoolean(c, false);
    const fd: c_int = @intFromFloat(@trunc(fd_n));
    const raw = api.JSValueToBoolean(c, args[1]);
    var term: std.posix.termios = undefined;
    const get_ok = if (comptime builtin.os.tag == .linux)
        std.os.linux.errno(std.os.linux.tcgetattr(@intCast(fd), &term)) == .SUCCESS
    else
        std.c.errno(std.posix.system.tcgetattr(@intCast(fd), &term)) == .SUCCESS;
    if (!get_ok) {
        return api.JSValueMakeBoolean(c, false);
    }
    if (fd == 0 and saved_stdin_termios == null) {
        saved_stdin_termios = term;
    }
    if (raw) {
        term.iflag.BRKINT = false;
        term.iflag.ICRNL = false;
        term.iflag.INPCK = false;
        term.iflag.ISTRIP = false;
        term.iflag.IXON = false;
        term.oflag.ONLCR = true;
        term.cflag.CSIZE = .CS8;
        term.lflag.ECHO = false;
        term.lflag.ICANON = false;
        term.lflag.IEXTEN = false;
        term.lflag.ISIG = false;
        term.cc[@intFromEnum(std.posix.V.MIN)] = 1;
        term.cc[@intFromEnum(std.posix.V.TIME)] = 0;
    } else if (fd == 0 and saved_stdin_termios != null) {
        term = saved_stdin_termios.?;
    } else {
        term.iflag.ICRNL = true;
        term.iflag.IXON = true;
        term.lflag.ICANON = true;
        term.lflag.ECHO = true;
        term.lflag.IEXTEN = true;
        term.lflag.ISIG = true;
        term.oflag.OPOST = true;
    }
    const ok = if (comptime builtin.os.tag == .linux)
        std.os.linux.errno(std.os.linux.tcsetattr(@intCast(fd), .NOW, &term)) == .SUCCESS
    else
        std.c.errno(std.posix.system.tcsetattr(@intCast(fd), .NOW, &term)) == .SUCCESS;
    return api.JSValueMakeBoolean(c, ok);
}

fn ptyRead(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNull(c);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNull(c);
    const fd_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(fd_n) or fd_n < 0) return api.JSValueMakeNull(c);
    const fd: c_int = @intFromFloat(@trunc(fd_n));
    var buf: [16384]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n > 0) {
        const len: usize = @intCast(n);
        const allocator = std.heap.smp_allocator;
        const encoded = allocator.alloc(u8, len * 2) catch return api.JSValueMakeNull(c);
        defer allocator.free(encoded);
        const digits = "0123456789abcdef";
        for (buf[0..len], 0..) |b, i| {
            encoded[i * 2] = digits[b >> 4];
            encoded[i * 2 + 1] = digits[b & 0xf];
        }
        return tool_fs.text(c, encoded);
    }
    if (n == 0) return api.JSValueMakeBoolean(c, false); // EOF
    const err = std.posix.errno(n);
    if (err == .AGAIN or err == .INTR) return api.JSValueMakeNull(c); // no data yet
    return api.JSValueMakeBoolean(c, false); // EIO / EBADF -> EOF
}

fn ptyWrite(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNumber(c, -1);
    if (count < 2 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNumber(c, -1);
    const fd_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(fd_n) or fd_n < 0) return api.JSValueMakeNumber(c, -1);
    const fd: c_int = @intFromFloat(@trunc(fd_n));
    const allocator = std.heap.smp_allocator;
    var owned: ?[]u8 = null;
    defer if (owned) |o| allocator.free(o);
    const bytes: []const u8 = blk: {
        if (api.JSValueIsString(c, args[1])) {
            owned = tool_fs.string(c, args[1], allocator) orelse return api.JSValueMakeNumber(c, -1);
            break :blk owned.?;
        }
        const kind = api.JSValueGetTypedArrayType(c, args[1], exception);
        if (kind == .kJSTypedArrayTypeNone or kind == .kJSTypedArrayTypeArrayBuffer) return api.JSValueMakeNumber(c, -1);
        const view = api.JSValueToObject(c, args[1], exception) orelse return api.JSValueMakeNumber(c, -1);
        const length = api.JSObjectGetTypedArrayByteLength(c, view, exception);
        if (length == 0) break :blk "";
        const offset = api.JSObjectGetTypedArrayByteOffset(c, view, exception);
        const raw = api.JSObjectGetTypedArrayBytesPtr(c, view, exception) orelse return api.JSValueMakeNumber(c, -1);
        const ptr: [*]const u8 = @ptrCast(raw);
        break :blk ptr[offset..][0..length];
    };
    var written: usize = 0;
    while (written < bytes.len) {
        const n = std.c.write(fd, bytes[written..].ptr, bytes.len - written);
        if (n < 0) {
            const err = std.posix.errno(n);
            if (err == .INTR) continue;
            if (err == .AGAIN) break;
            return api.JSValueMakeNumber(c, -1);
        }
        if (n == 0) break;
        written += @intCast(n);
    }
    return api.JSValueMakeNumber(c, @floatFromInt(written));
}

fn ptyClose(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeBoolean(c, false);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const fd_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(fd_n) or fd_n < 0) return api.JSValueMakeBoolean(c, false);
    const rc = std.c.close(@intFromFloat(@trunc(fd_n)));
    return api.JSValueMakeBoolean(c, rc == 0);
}

fn ptySpawn(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNumber(c, -1);
    if (count < 4 or !api.JSValueIsString(c, args[0]) or !api.JSValueIsNumber(c, args[2]) or !api.JSValueIsNumber(c, args[3]))
        return api.JSValueMakeNumber(c, -1);
    const allocator = std.heap.smp_allocator;
    const argv_json = tool_fs.string(c, args[0], allocator) orelse return api.JSValueMakeNumber(c, -1);
    defer allocator.free(argv_json);
    const parsed = std.json.parseFromSlice([]const []const u8, allocator, argv_json, .{}) catch return api.JSValueMakeNumber(c, -1);
    defer parsed.deinit();
    if (parsed.value.len == 0) return api.JSValueMakeNumber(c, -1);
    const cwd_opt = if (api.JSValueIsString(c, args[1])) tool_fs.string(c, args[1], allocator) else null;
    defer if (cwd_opt) |d| allocator.free(d);
    const cwd_z = if (cwd_opt) |d| (if (d.len > 0) allocator.dupeSentinel(u8, d, 0) catch null else null) else null;
    defer if (cwd_z) |dz| allocator.free(dz);
    const slave_fd: c_int = @intFromFloat(@trunc(api.JSValueToNumber(c, args[2], exception)));
    const master_fd: c_int = @intFromFloat(@trunc(api.JSValueToNumber(c, args[3], exception)));

    var argv_z = allocator.alloc(?[*:0]const u8, parsed.value.len + 1) catch return api.JSValueMakeNumber(c, -1);
    var allocated_count: usize = 0;
    defer {
        for (argv_z[0..allocated_count]) |item| {
            if (item) |p| allocator.free(std.mem.span(p));
        }
        allocator.free(argv_z);
    }
    for (parsed.value, 0..) |arg, i| {
        const dup = allocator.dupeSentinel(u8, arg, 0) catch return api.JSValueMakeNumber(c, -1);
        argv_z[i] = dup.ptr;
        allocated_count = i + 1;
    }
    argv_z[parsed.value.len] = null;

    const pid = std.c.fork();
    if (pid < 0) return api.JSValueMakeNumber(c, -1);
    if (pid == 0) {
        _ = PtyC.setsid();
        const TIOCSCTTY: c_ulong = if (builtin.os.tag == .macos) 0x20007461 else 0x540E;
        _ = PtyC.ioctl(slave_fd, TIOCSCTTY, @as(c_int, 0));
        if (master_fd >= 0) _ = std.c.close(master_fd);
        _ = std.c.dup2(slave_fd, 0);
        _ = std.c.dup2(slave_fd, 1);
        _ = std.c.dup2(slave_fd, 2);
        if (slave_fd > 2) _ = std.c.close(slave_fd);
        if (cwd_z) |dz| _ = std.c.chdir(dz.ptr);
        _ = PtyC.execvp(argv_z[0].?, @ptrCast(argv_z.ptr));
        PtyC._exit(127);
    }
    return api.JSValueMakeNumber(c, @floatFromInt(pid));
}

fn ptyWait(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeNull(c);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNull(c);
    const pid_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(pid_n) or pid_n <= 0) return api.JSValueMakeNull(c);
    const pid: std.c.pid_t = @intFromFloat(@trunc(pid_n));
    var status: c_int = 0;
    const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
    if (rc <= 0) return api.JSValueMakeNull(c);
    const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
    api.JSValueProtect(c, @ptrCast(obj));
    defer api.JSValueUnprotect(c, @ptrCast(obj));
    const exit_code: c_int = if (std.c.W.IFEXITED(@bitCast(status)))
        @intCast(std.c.W.EXITSTATUS(@bitCast(status)))
    else if (std.c.W.IFSIGNALED(@bitCast(status)))
        128 + @as(c_int, @intCast(@intFromEnum(std.c.W.TERMSIG(@bitCast(status)))))
    else
        1;
    tool_fs.set(c, obj, "exitCode", api.JSValueMakeNumber(c, @floatFromInt(exit_code)));
    return @ptrCast(obj);
}

fn ptyKill(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (comptime builtin.os.tag != .macos and builtin.os.tag != .linux) return api.JSValueMakeBoolean(c, false);
    if (count < 1 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
    const pid_n = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(pid_n) or pid_n <= 0) return api.JSValueMakeBoolean(c, false);
    const sig: std.posix.SIG = if (count >= 2 and api.JSValueIsNumber(c, args[1]))
        @enumFromInt(@as(u8, @intFromFloat(@trunc(api.JSValueToNumber(c, args[1], exception)))))
    else
        .TERM;
    const rc = std.c.kill(@intFromFloat(@trunc(pid_n)), sig);
    return api.JSValueMakeBoolean(c, rc == 0);
}

fn isatty(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    _ = exception;
    const c = ctx orelse return null;
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .linux) {
        if (count == 0 or args[0] == null or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeBoolean(c, false);
        const number = api.JSValueToNumber(c, args[0], null);
        if (!std.math.isFinite(number) or @trunc(number) != number or number < 0 or number > std.math.maxInt(c_int))
            return api.JSValueMakeBoolean(c, false);
        const descriptor: c_int = @intFromFloat(number);
        return api.JSValueMakeBoolean(c, std.c.isatty(descriptor) != 0);
    }
    return api.JSValueMakeNull(c);
}

// Read-only native terminal facts; stream ownership stays in the FS host.
fn windowSize(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    _ = exception;
    const c = ctx orelse return null;
    if (comptime builtin.os.tag == .macos or builtin.os.tag == .linux) {
        if (count == 0 or !api.JSValueIsNumber(c, args[0])) return api.JSValueMakeNull(c);
        const number = api.JSValueToNumber(c, args[0], null);
        if (!std.math.isFinite(number) or @trunc(number) != number or number < 0 or number > std.math.maxInt(c_int)) return api.JSValueMakeNull(c);
        const descriptor: c_int = @intFromFloat(number);
        if (std.c.isatty(descriptor) == 0) return api.JSValueMakeNull(c);
        var size: std.posix.winsize = undefined;
        if (std.posix.system.ioctl(@intCast(descriptor), std.posix.T.IOCGWINSZ, @intFromPtr(&size)) != 0) return api.JSValueMakeNull(c);
        const object = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
        api.JSValueProtect(c, @ptrCast(object));
        defer api.JSValueUnprotect(c, @ptrCast(object));
        @import("tool_fs.zig").set(c, object, "columns", api.JSValueMakeNumber(c, @floatFromInt(size.col)));
        @import("tool_fs.zig").set(c, object, "rows", api.JSValueMakeNumber(c, @floatFromInt(size.row)));
        return @ptrCast(object);
    }
    return api.JSValueMakeNull(c);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_isatty", isatty);
    callback.registerCallback(ctx, global, "__home_tool_tty_size", windowSize);
    callback.registerCallback(ctx, global, "__home_tool_pty_open", ptyOpen);
    callback.registerCallback(ctx, global, "__home_tool_pty_resize", ptyResize);
    callback.registerCallback(ctx, global, "__home_tool_pty_set_raw_mode", ptySetRawMode);
    callback.registerCallback(ctx, global, "__home_tool_pty_read", ptyRead);
    callback.registerCallback(ctx, global, "__home_tool_pty_write", ptyWrite);
    callback.registerCallback(ctx, global, "__home_tool_pty_close", ptyClose);
    callback.registerCallback(ctx, global, "__home_tool_pty_spawn", ptySpawn);
    callback.registerCallback(ctx, global, "__home_tool_pty_wait", ptyWait);
    callback.registerCallback(ctx, global, "__home_tool_pty_kill", ptyKill);
}
