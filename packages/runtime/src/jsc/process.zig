// Phase 2 — a minimal `process` global for the native JSC eval/run realm.
//
// Like `console` (see `console.zig`), the bare `JSGlobalContextCreate` realm
// used by `home eval`/`home run` has no host globals. Bun's realms expose a
// rich `process`; this installs the core surface real scripts reach for:
// `argv`, `env`, `platform`, `arch`, `version`, `versions.node`, `pid`,
// `cwd()`, `exit()`, `nextTick()`, and `stdout.write`/`stderr.write`.
//
// The pattern mirrors `console.zig`: a handful of host callbacks are
// registered on the global under temporary names, then a static JS glue
// snippet (run inside an IIFE so the temporaries are captured as locals and
// then deleted from the global) assembles `globalThis.process`.
//
// `version`/`versions.node` report the pinned Bun engine's Node-compat version
// through `bun.Environment.reported_nodejs_version`, the same build option
// consumed by N-API and package-manager child environments. Object
// inspect-formatting and the full stream surface are deliberate later
// refinements.

const std = @import("std");
const bun = @import("bun");
const builtin = @import("builtin");
const build_options = @import("build_options");
const evaluate = @import("evaluate.zig");
const callback = @import("callback.zig");
const extern_fns = @import("extern_fns.zig");
const opaques = @import("opaques.zig");

const JSValue = opaques.JSValue;
const JSContextRef = opaques.JSContextRef;
const JSObject = opaques.JSObject;
const JSGlobalObject = opaques.JSGlobalObject;

/// Process argv backing the `process.argv` native. The CLI is single-threaded
/// and the slice outlives the eval, so a module-level reference is safe.
var g_argv: []const []const u8 = &.{};

const platform_name = switch (builtin.os.tag) {
    .macos => "darwin",
    .windows => "win32",
    else => "linux",
};
const arch_name = switch (builtin.cpu.arch) {
    .aarch64 => "arm64",
    .x86_64 => "x64",
    else => @tagName(builtin.cpu.arch),
};
const node_version = bun.Environment.reported_nodejs_version;

const stdout_fd: c_int = 1;
const stderr_fd: c_int = 2;

pub const NaturalExitResult = struct {
    exit_code: u8,
    exception_message: ?[]u8 = null,

    pub fn deinit(self: *NaturalExitResult, allocator: std.mem.Allocator) void {
        if (self.exception_message) |message| allocator.free(message);
        self.* = undefined;
    }
};

fn writeAll(fd: c_int, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const rc = std.c.write(fd, bytes.ptr + offset, bytes.len - offset);
        if (rc > 0) {
            offset += @intCast(rc);
            continue;
        }
        if (rc == 0) return;
        const err = std.posix.errno(rc);
        if (err == .INTR) continue;
        if (err == .AGAIN) {
            if (comptime builtin.os.tag != .windows) {
                var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = std.posix.poll(&pfd, 1000) catch {};
                continue;
            }
        }
        return;
    }
}

/// Build a JS string value from a Zig slice (page allocator: the C-ABI
/// callback carries no host allocator).
fn jsStringValue(ctx: *JSContextRef, text: []const u8) ?*JSValue {
    const allocator = std.heap.page_allocator;
    const text_z = bun.dupeZ(allocator, u8, text) catch return null;
    defer allocator.free(text_z);
    const string = extern_fns.JSStringCreateWithUTF8CString(text_z.ptr) orelse return null;
    defer extern_fns.JSStringRelease(string);
    return extern_fns.JSValueMakeString(ctx, string);
}

/// Set `object[key] = value` (no-op on allocation/JSC failure).
fn setProp(ctx: *JSContextRef, object: *JSObject, key: []const u8, value: ?*JSValue) void {
    const allocator = std.heap.page_allocator;
    const key_z = bun.dupeZ(allocator, u8, key) catch return;
    defer allocator.free(key_z);
    const name = extern_fns.JSStringCreateWithUTF8CString(key_z.ptr) orelse return;
    defer extern_fns.JSStringRelease(name);
    extern_fns.JSObjectSetProperty(ctx, object, name, value, 0, null);
}

/// Write a single JS string argument to `fd` verbatim (no trailing newline,
/// matching `stream.write`).
fn writeArg(ctx: *JSContextRef, fd: c_int, value: *JSValue) void {
    const allocator = std.heap.page_allocator;
    const string = extern_fns.JSValueToStringCopy(ctx, value, null) orelse return;
    defer extern_fns.JSStringRelease(string);
    const capacity = extern_fns.JSStringGetLength(string) * 4 + 1;
    if (capacity == 1) return;
    const buf = allocator.alloc(u8, capacity) catch return;
    defer allocator.free(buf);
    const written = extern_fns.JSStringGetUTF8CString(string, buf.ptr, buf.len);
    const end = if (written > 0) written - 1 else 0;
    writeAll(fd, buf[0..end]);
}

fn argvNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    const allocator = std.heap.page_allocator;
    const items = allocator.alloc(?*JSValue, g_argv.len) catch
        return @ptrCast(extern_fns.JSObjectMakeArray(c, 0, null, null) orelse return extern_fns.JSValueMakeUndefined(c));
    defer allocator.free(items);
    var n: usize = 0;
    for (g_argv) |arg| {
        items[n] = jsStringValue(c, arg) orelse continue;
        n += 1;
    }
    const array = extern_fns.JSObjectMakeArray(c, n, items.ptr, null) orelse return extern_fns.JSValueMakeUndefined(c);
    return @ptrCast(array);
}

fn envNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeUndefined(c);
    var i: usize = 0;
    while (std.c.environ[i]) |entry| : (i += 1) {
        const pair = std.mem.span(entry);
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const value = jsStringValue(c, pair[eq + 1 ..]) orelse continue;
        setProp(c, object, pair[0..eq], value);
    }
    return @ptrCast(object);
}

/// The zone Date and Intl use from now on. An empty name returns to the one the
/// process started in; one that is not a time zone changes nothing.
fn setTimeZoneNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    const c = ctx orelse return null;
    const result = extern_fns.JSValueMakeUndefined(c);
    if (argument_count == 0) return result;
    const string = extern_fns.JSValueToStringCopy(c, arguments[0] orelse return result, null) orelse return result;
    defer extern_fns.JSStringRelease(string);
    var buf: [128]u8 = undefined;
    if (extern_fns.JSStringGetLength(string) * 4 >= buf.len) return result;
    const written = extern_fns.JSStringGetUTF8CString(string, &buf, buf.len);
    const name: ZigString = .{ .ptr = &buf, .len = written -| 1 };
    if (comptime @hasDecl(build_options, "use_zig_js") and build_options.use_zig_js) _ = JSGlobalObject__setTimeZone(c, &name);
    return result;
}

const ZigString = extern struct { ptr: [*]const u8, len: usize };
extern fn JSGlobalObject__setTimeZone(global: *JSContextRef, time_zone: *const ZigString) callconv(.c) bool;

fn staticInfoNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeUndefined(c);
    setProp(c, object, "platform", jsStringValue(c, platform_name));
    setProp(c, object, "arch", jsStringValue(c, arch_name));
    setProp(c, object, "version", jsStringValue(c, "v" ++ node_version));
    setProp(c, object, "node", jsStringValue(c, node_version));
    setProp(c, object, "pid", extern_fns.JSValueMakeNumber(c, @floatFromInt(std.c.getpid())));
    if (comptime builtin.os.tag != .windows) {
        const c_ids = struct {
            extern "c" fn getuid() c_uint;
            extern "c" fn geteuid() c_uint;
            extern "c" fn getgid() c_uint;
            extern "c" fn getegid() c_uint;
        };
        setProp(c, object, "uid", extern_fns.JSValueMakeNumber(c, @floatFromInt(c_ids.getuid())));
        setProp(c, object, "euid", extern_fns.JSValueMakeNumber(c, @floatFromInt(c_ids.geteuid())));
        setProp(c, object, "gid", extern_fns.JSValueMakeNumber(c, @floatFromInt(c_ids.getgid())));
        setProp(c, object, "egid", extern_fns.JSValueMakeNumber(c, @floatFromInt(c_ids.getegid())));
    }
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe: []const u8 = if (std.process.executablePath(std.Options.debug_io, &exe_buf)) |n| exe_buf[0..n] else |_| "";
    setProp(c, object, "execPath", jsStringValue(c, exe));
    // glibc runtime version — non-empty only on a glibc Linux build, mirroring
    // process.report.getReport().header.glibcVersionRuntime (absent => musl).
    const glibc_ver: []const u8 = if (comptime (builtin.os.tag == .linux and builtin.abi == .gnu)) blk: {
        const c_ext = struct {
            extern fn gnu_get_libc_version() callconv(.c) [*:0]const u8;
        };
        break :blk std.mem.span(c_ext.gnu_get_libc_version());
    } else "";
    setProp(c, object, "glibc", jsStringValue(c, glibc_ver));
    return @ptrCast(object);
}

/// `__home_process_mono_ns()` -> monotonic clock in nanoseconds (used to build
/// process.hrtime / hrtime.bigint / uptime in JS).
fn monoNsNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    const ns: f64 = @as(f64, @floatFromInt(ts.sec)) * 1.0e9 + @as(f64, @floatFromInt(ts.nsec));
    return extern_fns.JSValueMakeNumber(c, ns);
}

/// `__home_process_kill(pid, sig)` -> kill(2) result (0 on success). Signal 0
/// only checks for the process's existence/permission.
fn killNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    const c = ctx orelse return null;
    if (argument_count < 2 or arguments[0] == null or arguments[1] == null) return extern_fns.JSValueMakeNumber(c, -1);
    const pid: i32 = @intFromFloat(extern_fns.JSValueToNumber(c, arguments[0].?, null));
    const sig: c_int = @intFromFloat(extern_fns.JSValueToNumber(c, arguments[1].?, null));
    // Raw libc kill: signal 0 (existence probe) is not a member of std.c's typed
    // SIG enum, so @enumFromInt would trip a safety panic — pass a plain c_int.
    const c_kill = struct {
        extern "c" fn kill(pid: std.c.pid_t, sig: c_int) c_int;
    };
    const rc = c_kill.kill(@intCast(pid), sig);
    return extern_fns.JSValueMakeNumber(c, @floatFromInt(rc));
}

/// `__home_process_umask(mask)` queries (`mask < 0`) or replaces the real
/// process file-creation mask and returns the previous value. The repository
/// tool is single-threaded, so the query's set-and-restore sequence cannot race
/// another Home execution thread.
fn umaskNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    const c = ctx orelse return null;

    if (comptime builtin.os.tag == .windows) {
        return extern_fns.JSValueMakeNumber(c, 0);
    }

    const requested = if (argument_count > 0 and arguments[0] != null)
        extern_fns.JSValueToNumber(c, arguments[0], null)
    else
        -1;
    if (requested < 0) {
        const previous = std.c.umask(0);
        _ = std.c.umask(previous);
        return extern_fns.JSValueMakeNumber(c, @floatFromInt(previous));
    }

    const previous = std.c.umask(@intCast(@as(u32, @intFromFloat(requested)) & 0o777));
    return extern_fns.JSValueMakeNumber(c, @floatFromInt(previous));
}

/// `__home_process_cpu_usage()` -> { user, system } CPU time in microseconds
/// for this process (getrusage RUSAGE_SELF), the basis for process.cpuUsage().
fn cpuUsageNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    const ru = std.posix.getrusage(std.posix.rusage.SELF);
    const user_us: f64 = @as(f64, @floatFromInt(ru.utime.sec)) * 1.0e6 + @as(f64, @floatFromInt(ru.utime.usec));
    const sys_us: f64 = @as(f64, @floatFromInt(ru.stime.sec)) * 1.0e6 + @as(f64, @floatFromInt(ru.stime.usec));
    const object = extern_fns.JSObjectMake(c, null, null) orelse return extern_fns.JSValueMakeUndefined(c);
    setProp(c, object, "user", extern_fns.JSValueMakeNumber(c, user_us));
    setProp(c, object, "system", extern_fns.JSValueMakeNumber(c, sys_us));
    return @ptrCast(object);
}

fn cwdNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = argument_count;
    _ = arguments;
    _ = exception;
    const c = ctx orelse return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&buf, buf.len) orelse return jsStringValue(c, "") orelse extern_fns.JSValueMakeUndefined(c);
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
    return jsStringValue(c, cwd) orelse extern_fns.JSValueMakeUndefined(c);
}

fn exitNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    var code: u8 = 0;
    if (argument_count >= 1) {
        if (arguments[0]) |value| {
            const n = extern_fns.JSValueToNumber(ctx, value, null);
            if (!std.math.isNan(n)) code = @intFromFloat(@max(0, @min(255, n)));
        }
    }
    std.process.exit(code);
}

fn stdoutWriteNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    if (ctx) |c| {
        if (argument_count >= 1) {
            if (arguments[0]) |value| writeArg(c, stdout_fd, value);
        }
    }
    return extern_fns.JSValueMakeBoolean(ctx, true);
}

fn stderrWriteNative(
    ctx: ?*JSContextRef,
    function: ?*JSObject,
    this_object: ?*JSObject,
    argument_count: usize,
    arguments: [*c]const ?*JSValue,
    exception: extern_fns.ExceptionRef,
) callconv(.c) ?*JSValue {
    _ = function;
    _ = this_object;
    _ = exception;
    if (ctx) |c| {
        if (argument_count >= 1) {
            if (arguments[0]) |value| writeArg(c, stderr_fd, value);
        }
    }
    return extern_fns.JSValueMakeBoolean(ctx, true);
}

const install_glue =
    \\(function() {
    \\  var argvFn = globalThis.__home_process_argv;
    \\  var envFn = globalThis.__home_process_env;
    \\  var infoFn = globalThis.__home_process_static_info;
    \\  var cwdFn = globalThis.__home_process_cwd;
    \\  var exitFn = globalThis.__home_process_exit;
    \\  var outWriteFn = globalThis.__home_process_stdout_write;
    \\  var errWriteFn = globalThis.__home_process_stderr_write;
    \\  var monoFn = globalThis.__home_process_mono_ns;
    \\  var cpuFn = globalThis.__home_process_cpu_usage;
    \\  var killFn = globalThis.__home_process_kill;
    \\  var umaskFn = globalThis.__home_process_umask;
    \\  var setTimeZone = globalThis.__home_process_set_time_zone;
    \\  // Signals whose numbers are identical across Linux and macOS/BSD.
    \\  var SIGNALS = { SIGHUP: 1, SIGINT: 2, SIGQUIT: 3, SIGILL: 4, SIGTRAP: 5, SIGABRT: 6, SIGFPE: 8, SIGKILL: 9, SIGSEGV: 11, SIGPIPE: 13, SIGALRM: 14, SIGTERM: 15 };
    \\  var info = infoFn();
    \\  var startNs = BigInt(Math.round(monoFn()));
    \\  function nowNs() { return BigInt(Math.round(monoFn())); }
    \\  function hrtime(prev) {
    \\    var ns = nowNs();
    \\    if (prev) { ns = ns - (BigInt(prev[0]) * 1000000000n + BigInt(prev[1])); }
    \\    return [Number(ns / 1000000000n), Number(ns % 1000000000n)];
    \\  }
    \\  hrtime.bigint = function() { return nowNs(); };
    \\  var unhandledWarnSeq = 0;
    \\  var unhandledPromises = typeof WeakMap === "function" ? new WeakMap() : null;
    \\  var unhandledPromiseCount = 0;
    \\  var origPromiseThen = typeof Promise === "function" && Promise.prototype && Promise.prototype.then;
    \\  if (origPromiseThen && unhandledPromises) {
    \\    Promise.prototype.then = function then(onFulfilled, onRejected) {
    \\      if (unhandledPromiseCount > 0 && typeof onRejected === "function" && unhandledPromises.has(this)) {
    \\        var entry = unhandledPromises.get(this);
    \\        unhandledPromises.delete(this);
    \\        unhandledPromiseCount--;
    \\        var selfPromise = this;
    \\        var scheduleHandled = function() {
    \\          var proc = globalThis.process;
    \\          if (!proc) return;
    \\          var handled = false;
    \\          try { if (typeof proc.emit === "function") handled = proc.emit("rejectionHandled", selfPromise); } catch (ignored) { void ignored; }
    \\          if (!handled && (entry.mode === "warn" || entry.mode === "warn-with-error-code") && typeof proc.emitWarning === "function") {
    \\            try {
    \\              proc.emitWarning(
    \\                "Promise rejection was handled asynchronously (rejection id: " + entry.seq + ")",
    \\                "PromiseRejectionHandledWarning"
    \\              );
    \\            } catch (ignored) { void ignored; }
    \\          }
    \\        };
    \\        if (typeof queueMicrotask === "function") queueMicrotask(scheduleHandled);
    \\        else scheduleHandled();
    \\      }
    \\      return origPromiseThen.call(this, onFulfilled, onRejected);
    \\    };
    \\  }
    \\  function uncaughtTick(error, origin, rejectedPromise) {
    \\    if (error && error === globalThis.__home_worker_exit_sentinel) return;
    \\    var p = globalThis.process;
    \\    if (origin === undefined) origin = "uncaughtException";
    \\    if (origin === "unhandledRejection") {
    \\      var urMode = "throw";
    \\      if (Array.isArray(p.execArgv)) {
    \\        for (var ui = 0; ui < p.execArgv.length; ui++) {
    \\          var uf = p.execArgv[ui];
    \\          if (typeof uf === "string" && uf.indexOf("--unhandled-rejections=") === 0) {
    \\            urMode = uf.slice(23);
    \\          }
    \\        }
    \\      }
    \\      var handledByListener = false;
    \\      try { if (typeof p.emit === "function") handledByListener = p.emit("unhandledRejection", error, rejectedPromise); }
    \\      catch (handlerError) { error = handlerError; origin = "uncaughtException"; }
    \\      if (origin === "unhandledRejection") {
    \\        unhandledWarnSeq++;
    \\        if (unhandledPromises && rejectedPromise && (typeof rejectedPromise === "object" || typeof rejectedPromise === "function")) {
    \\          if (!unhandledPromises.has(rejectedPromise)) unhandledPromiseCount++;
    \\          unhandledPromises.set(rejectedPromise, { seq: unhandledWarnSeq, mode: urMode });
    \\        }
    \\        if (urMode === "none") return;
    \\        if (handledByListener && urMode !== "strict") return;
    \\      }
    \\      if (origin === "unhandledRejection" && (urMode === "warn" || urMode === "warn-with-error-code")) {
    \\        try {
    \\          if (typeof p.emitWarning === "function") {
    \\            var wtext;
    \\            try { wtext = (error instanceof Error && error.stack) ? String(error.stack) : String(error); } catch (ignored) { wtext = "<unprintable rejection>"; }
    \\            p.emitWarning(wtext, "UnhandledPromiseRejectionWarning");
    \\            var note = "Unhandled promise rejection. This error originated either by throwing inside of an async function without a catch block, or by rejecting a promise which was not handled with .catch()." +
    \\              (typeof globalThis.Bun !== "undefined"
    \\                ? " To terminate the bun process on unhandled promise rejection, use the CLI flag `--unhandled-rejections=strict`."
    \\                : " To terminate the node process on unhandled promise rejection, use the CLI flag `--unhandled-rejections=strict` (see https://nodejs.org/api/cli.html#cli_unhandled_rejections_mode). (rejection id: " + unhandledWarnSeq + ")");
    \\            p.emitWarning(note, "UnhandledPromiseRejectionWarning");
    \\          }
    \\        } catch (ignored) { void ignored; }
    \\        if (urMode === "warn-with-error-code") p.exitCode = 1;
    \\        return;
    \\      }
    \\      if (origin === "unhandledRejection" && !(error instanceof Error)) {
    \\        var text;
    \\        try { text = (error !== null && typeof error === "object") ? Object.prototype.toString.call(error) : String(error); } catch (ignored) { text = "<unprintable rejection>"; }
    \\        error = new Error(
    \\          "This error originated either by throwing inside of an async function without a catch block, or by rejecting a promise which was not handled with .catch(). The promise rejected with the reason \"" + text + "\"."
    \\        );
    \\        error.name = "UnhandledPromiseRejection";
    \\        error.code = "ERR_UNHANDLED_REJECTION";
    \\        error.toString = function() { return this.name + " [" + this.code + "]: " + this.message; };
    \\      }
    \\    }
    \\    var code = 1;
    \\    try {
    \\      if (typeof p._uncaughtExceptionCaptureCb === "function") {
    \\        p._uncaughtExceptionCaptureCb(error);
    \\        return;
    \\      }
    \\      if (typeof p.emit === "function") {
    \\        p.emit("uncaughtExceptionMonitor", error, origin);
    \\        if (p.emit("uncaughtException", error, origin)) return;
    \\      }
    \\    } catch (handlerError) {
    \\      error = handlerError;
    \\      code = 7;
    \\    }
    \\    // A rejected scheduling Promise is not an uncaught callback report.
    \\    // Terminate through the captured native function so later ticks cannot
    \\    // run and a missing JS rejection hook cannot turn this into exit zero.
    \\    try {
    \\      var _errHead = String(error);
    \\      var _errStack = (error && typeof error.stack === "string" && error.stack.length > 0) ? error.stack : "";
    \\      var _errOut = (_errStack && _errStack.indexOf(_errHead) === 0)
    \\        ? ("Uncaught " + origin + ": " + _errStack + "\n")
    \\        : ("Uncaught " + origin + ": " + _errHead + (_errStack ? "\n" + _errStack : "") + "\n");
    \\      errWriteFn(_errOut);
    \\    } catch (ignored) { void ignored; }
    \\    try {
    \\      if (code !== 7) {
    \\        p.exitCode = code;
    \\        p._exiting = true;
    \\        try { if (typeof p.emit === "function") p.emit("exit", code); } catch (ignored) { void ignored; }
    \\        var requested = Number(p.exitCode);
    \\        if (Number.isFinite(requested)) code = Math.trunc(requested) & 255;
    \\      }
    \\    } finally { exitFn(code); }
    \\  }
    \\  // Variables are text, whatever is assigned, and TZ moves Date and Intl.
    \\  function environment(values) {
    \\    function store(target, key, value) {
    \\      if (typeof key === "symbol") throw new TypeError("Cannot convert a symbol to a string");
    \\      value = `${value}`;
    \\      target[key] = value;
    \\      if (key === "TZ") setTimeZone(value);
    \\    }
    \\    return new Proxy(values, {
    \\      set: function(target, key, value, receiver) {
    \\        if (receiver !== env) return Reflect.set(target, key, value, receiver);
    \\        store(target, key, value);
    \\        return true;
    \\      },
    \\      defineProperty: function(target, key, descriptor) {
    \\        if (!("value" in descriptor)) return Reflect.defineProperty(target, key, descriptor);
    \\        store(target, key, descriptor.value);
    \\        return true;
    \\      },
    \\      deleteProperty: function(target, key) {
    \\        delete target[key];
    \\        if (key === "TZ") setTimeZone("");
    \\        return true;
    \\      },
    \\    });
    \\  }
    \\  var env = environment(envFn());
    \\  globalThis.process = {
    \\    argv: argvFn(),
    \\    env: env,
    \\    platform: info.platform,
    \\    arch: info.arch,
    \\    version: info.version,
    \\    versions: { node: info.node },
    \\    release: { name: "node" },
    \\    config: {
    \\      variables: { v8_enable_i18n_support: 1, v8_enable_temporal_support: typeof globalThis.Temporal !== "undefined" ? 1 : 0, asan: 0 },
    \\      target_defaults: { default_configuration: "Release" },
    \\    },
    \\    features: { debug: false },
    \\    pid: info.pid,
    \\    getuid: info.uid !== undefined ? function() { return info.uid; } : undefined,
    \\    geteuid: info.euid !== undefined ? function() { return info.euid; } : undefined,
    \\    getgid: info.gid !== undefined ? function() { return info.gid; } : undefined,
    \\    getegid: info.egid !== undefined ? function() { return info.egid; } : undefined,
    \\    execPath: info.execPath,
    \\    execArgv: [],
    \\    exitCode: undefined,
    \\    cwd: function() { return cwdFn(); },
    \\    exit: function(code) { return exitFn(code); },
    \\    uptime: function() { return Number(nowNs() - startNs) / 1e9; },
    \\    hrtime: hrtime,
    \\    cpuUsage: function(prev) { var u = cpuFn(); if (prev) return { user: u.user - prev.user, system: u.system - prev.system }; return u; },
    \\    kill: function(pid, sig) {
    \\      if (sig === undefined) sig = "SIGTERM";
    \\      var n = (typeof sig === "number") ? sig : SIGNALS[sig];
    \\      if (n === undefined) throw new Error("Unknown signal: " + sig);
    \\      var rc = killFn(pid | 0, n);
    \\      if (rc !== 0) { var e = new Error("kill ESRCH"); e.code = "ESRCH"; e.errno = -3; e.syscall = "kill"; throw e; }
    \\      return true;
    \\    },
    \\    report: {
    \\      getReport: function() {
    \\        return {
    \\          header: {
    \\            platform: info.platform,
    \\            arch: info.arch,
    \\            nodejsVersion: info.version,
    \\            glibcVersionRuntime: info.glibc ? info.glibc : undefined,
    \\            glibcVersionCompiler: info.glibc ? info.glibc : undefined,
    \\          },
    \\          javascriptHeap: {},
    \\          resourceUsage: {},
    \\          libuv: [],
    \\          sharedObjects: [],
    \\        };
    \\      },
    \\    },
    \\    nextTick: function(cb) {
    \\      if (typeof cb !== "function") { var error = new TypeError("nextTick callback must be a function"); error.code = "ERR_INVALID_ARG_TYPE"; throw error; }
    \\      if (globalThis.process._exiting) return;
    \\      var args = Array.prototype.slice.call(arguments, 1);
    \\      Promise.resolve().then(function() { try { cb.apply(undefined, args); } catch (error) { uncaughtTick(error); } });
    \\    },
    \\    umask: function(mask) {
    \\      if (mask === undefined) return umaskFn(-1);
    \\      var parsed;
    \\      if (typeof mask === "string") {
    \\        if (!/^[0-7]{1,4}$/.test(mask)) throw new TypeError("The mask must be an octal string or an integer");
    \\        parsed = parseInt(mask, 8);
    \\      } else {
    \\        parsed = Number(mask);
    \\        if (!Number.isInteger(parsed) || parsed < 0 || parsed > 0o777) throw new TypeError("The mask must be an octal string or an integer");
    \\      }
    \\      return umaskFn(parsed);
    \\    },
    \\    stdout: { write: function(s) { return outWriteFn(String(s)); }, isTTY: false, fd: 1 },
    \\    stderr: { write: function(s) { return errWriteFn(String(s)); }, isTTY: false, fd: 2 },
    \\  };
    \\  // process is an EventEmitter (process.on('exit'|'uncaughtException'|...)).
    \\  // Self-contained so it works in realms without node:events installed.
    \\  (function() {
    \\    var p = globalThis.process;
    \\    var events = Object.create(null);
    \\    function listFor(t) { return events[t] || (events[t] = []); }
    \\    p.on = function(t, fn) { listFor(t).push({ fn: fn, once: false }); return p; };
    \\    p.addListener = p.on;
    \\    p.prependListener = function(t, fn) { listFor(t).unshift({ fn: fn, once: false }); return p; };
    \\    p.once = function(t, fn) { listFor(t).push({ fn: fn, once: true }); return p; };
    \\    p.prependOnceListener = function(t, fn) { listFor(t).unshift({ fn: fn, once: true }); return p; };
    \\    p.off = function(t, fn) { var l = events[t]; if (l) events[t] = l.filter(function(e) { return e.fn !== fn; }); return p; };
    \\    p.removeListener = p.off;
    \\    p.removeAllListeners = function(t) { if (t === undefined) events = Object.create(null); else delete events[t]; return p; };
    \\    p.emit = function(t) { var l = events[t]; if (!l || !l.length) return false; var args = Array.prototype.slice.call(arguments, 1); var snap = l.slice(); for (var i = 0; i < snap.length; i++) { var e = snap[i]; if (e.once) p.off(t, e.fn); try { e.fn.apply(p, args); } catch (err) { if (t === "exit" || t === "beforeExit" || t === "warning") throw err; } } return true; };
    \\    p.listeners = function(t) { return (events[t] || []).map(function(e) { return e.fn; }); };
    \\    p.rawListeners = p.listeners;
    \\    p.listenerCount = function(t) { return (events[t] || []).length; };
    \\    p.eventNames = function() { return Object.keys(events); };
    \\    p.setMaxListeners = function() { return p; };
    \\    p.getMaxListeners = function() { return 10; };
    \\  })();
++ @embedFile("process_warnings.js") ++
    \\  delete globalThis.__home_process_argv;
    \\  delete globalThis.__home_process_env;
    \\  delete globalThis.__home_process_static_info;
    \\  delete globalThis.__home_process_cwd;
    \\  delete globalThis.__home_process_exit;
    \\  delete globalThis.__home_process_stdout_write;
    \\  delete globalThis.__home_process_stderr_write;
    \\  delete globalThis.__home_process_mono_ns;
    \\  delete globalThis.__home_process_cpu_usage;
    \\  delete globalThis.__home_process_kill;
    \\  delete globalThis.__home_process_umask;
    \\  delete globalThis.__home_process_set_time_zone;
    \\  return uncaughtTick;
    \\})();
;

/// Install a minimal `process` global into `ctx`'s realm. `argv` becomes
/// `process.argv` (the slice must outlive the realm). No-op when JSC is not
/// linked.
pub fn install(allocator: std.mem.Allocator, ctx: *JSContextRef, global: *JSGlobalObject, argv: []const []const u8) void {
    const handler = installWithUncaughtHandler(allocator, ctx, global, argv) orelse return;
    extern_fns.JSValueUnprotect(ctx, handler);
}

/// The caller owns one protection of the private fatal-callback handler.
/// Keep it outside JS-visible state while executing untrusted entry modules.
pub fn installWithUncaughtHandler(allocator: std.mem.Allocator, ctx: *JSContextRef, global: *JSGlobalObject, argv: []const []const u8) ?*JSValue {
    const js_c_api_enabled = build_options.enable_jsc or (@hasDecl(build_options, "has_tool_runner") and build_options.has_tool_runner);
    if (comptime !js_c_api_enabled) return null;

    if (comptime builtin.os.tag != .windows) {
        const ign = std.posix.Sigaction{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.XFSZ, &ign, null);
    }

    g_argv = argv;
    callback.registerCallback(ctx, global, "__home_process_argv", argvNative);
    callback.registerCallback(ctx, global, "__home_process_env", envNative);
    callback.registerCallback(ctx, global, "__home_process_static_info", staticInfoNative);
    callback.registerCallback(ctx, global, "__home_process_cwd", cwdNative);
    callback.registerCallback(ctx, global, "__home_process_exit", exitNative);
    callback.registerCallback(ctx, global, "__home_process_stdout_write", stdoutWriteNative);
    callback.registerCallback(ctx, global, "__home_process_stderr_write", stderrWriteNative);
    callback.registerCallback(ctx, global, "__home_process_mono_ns", monoNsNative);
    callback.registerCallback(ctx, global, "__home_process_cpu_usage", cpuUsageNative);
    callback.registerCallback(ctx, global, "__home_process_kill", killNative);
    callback.registerCallback(ctx, global, "__home_process_umask", umaskNative);
    callback.registerCallback(ctx, global, "__home_process_set_time_zone", setTimeZoneNative);

    const result = evaluate.evaluateUtf8Detailed(allocator, ctx, install_glue, "home:process-install", 1) catch return null;
    defer result.deinit(allocator);
    if (result.exception != null) return null;
    const handler = result.value orelse return null;
    extern_fns.JSValueProtect(ctx, handler);
    return handler;
}

/// Emit the natural process `exit` event exactly once and return the effective
/// exit code. An exit listener may update `process.exitCode`; a thrown listener
/// is returned as an owned diagnostic instead of being silently discarded.
/// Explicit `process.exit()` remains the native noreturn callback above.
pub fn emitNaturalExit(allocator: std.mem.Allocator, ctx: *JSContextRef) !NaturalExitResult {
    const js_c_api_enabled = build_options.enable_jsc or (@hasDecl(build_options, "has_tool_runner") and build_options.has_tool_runner);
    if (comptime !js_c_api_enabled) return error.JSCDisabled;

    var evaluation = try evaluate.evaluateUtf8Detailed(
        allocator,
        ctx,
        \\(function() {
        \\  var p = globalThis.process;
        \\  if (!p || typeof p !== "object") return 0;
        \\  function exitCode(value, fallback) {
        \\    if (value === undefined || value === null) return fallback;
        \\    var number = Number(value);
        \\    if (!Number.isFinite(number)) return fallback;
        \\    return Math.trunc(number);
        \\  }
        \\  var code = exitCode(p.exitCode, 0);
        // Listeners see the requested code; only the native process status is
        // reduced to eight bits (for example, -1 -> 255 and 256 -> 0).
        \\  if (p._exiting) return code & 255;
        \\  p._exiting = true;
        \\  if (typeof p.emit === "function") p.emit("exit", code);
        \\  return exitCode(p.exitCode, code) & 255;
        \\})()
    ,
        "home:process-natural-exit",
        1,
    );

    if (evaluation.exception != null) {
        const message = evaluation.exception_message;
        evaluation.exception_message = null;
        evaluation.deinit(allocator);
        return .{ .exit_code = 1, .exception_message = message };
    }
    defer evaluation.deinit(allocator);

    const value = evaluation.value orelse return error.JSEvaluateReturnedNull;
    const number = extern_fns.JSValueToNumber(ctx, value, null);
    const exit_code: u8 = if (std.math.isNan(number) or number <= 0)
        0
    else if (number >= 255)
        255
    else
        @intFromFloat(number);
    return .{ .exit_code = exit_code };
}

fn evalBool(allocator: std.mem.Allocator, ctx: *JSContextRef, source: []const u8) !bool {
    const value = (try evaluate.evaluateUtf8(allocator, ctx, source, "home:process-probe", 1, null)) orelse
        return error.JSEvaluateReturnedNull;
    return extern_fns.JSValueToBoolean(ctx, value);
}

test "natural process exit emits once and honors listener exitCode" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();
    const ctx = engine.currentContext();
    const argv = [_][]const u8{ "home", "fixture.js" };
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    _ = try evaluate.evaluateUtf8(
        std.testing.allocator,
        ctx,
        "globalThis.__exitCalls = []; process.exitCode = 3; process.on('exit', function(code) { __exitCalls.push(code); process.exitCode = 7; });",
        "home:process-natural-exit-setup",
        1,
        null,
    );

    var first = try emitNaturalExit(std.testing.allocator, ctx);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 7), first.exit_code);
    try std.testing.expect(first.exception_message == null);

    var second = try emitNaturalExit(std.testing.allocator, ctx);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 7), second.exit_code);
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "process._exiting === true && __exitCalls.length === 1 && __exitCalls[0] === 3"));
}

test "natural process exit surfaces listener exceptions" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();
    const ctx = engine.currentContext();
    const argv = [_][]const u8{ "home", "fixture.js" };
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    _ = try evaluate.evaluateUtf8(
        std.testing.allocator,
        ctx,
        "process.on('exit', function() { throw new Error('exit listener boom'); });",
        "home:process-natural-exit-throw-setup",
        1,
        null,
    );

    var result = try emitNaturalExit(std.testing.allocator, ctx);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u8, 1), result.exit_code);
    try std.testing.expect(result.exception_message != null);
    try std.testing.expect(std.mem.indexOf(u8, result.exception_message.?, "exit listener boom") != null);
}

test "process install exposes the core surface" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{ "home", "script.js", "a" };
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    // Shape: process is an object with the expected primitive/array/object members.
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "typeof process === 'object' && " ++
        "Array.isArray(process.argv) && process.argv.length === 3 && process.argv[0] === 'home' && " ++
        "typeof process.env === 'object' && " ++
        "typeof process.platform === 'string' && typeof process.arch === 'string' && " ++
        "process.version === 'v" ++ node_version ++ "' && process.versions.node === '" ++ node_version ++ "' && " ++
        "process.release && process.release.name === 'node' && " ++
        "typeof process.pid === 'number' && " ++
        "typeof process.cwd === 'function' && typeof process.exit === 'function' && " ++
        "typeof process.nextTick === 'function' && " ++
        "typeof process.stdout.write === 'function' && typeof process.stderr.write === 'function'"));

    // The temporary registration globals were cleaned up.
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "typeof globalThis.__home_process_argv === 'undefined' && " ++
        "typeof globalThis.__home_process_static_info === 'undefined'"));
}

test "process exposes execPath, exitCode, uptime, and hrtime(+bigint)" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "(function() {" ++
        "  if (typeof process.execPath !== 'string' || process.execPath.length === 0) return false;" ++
        "  if (!('exitCode' in process) || process.exitCode !== undefined) return false;" ++
        "  process.exitCode = 3; if (process.exitCode !== 3) return false;" ++
        "  if (typeof process.uptime !== 'function' || !(process.uptime() >= 0)) return false;" ++
        "  var t = process.hrtime();" ++
        "  if (!Array.isArray(t) || t.length !== 2 || t[1] < 0 || t[1] >= 1e9) return false;" ++
        "  var d = process.hrtime(t);" ++ // diff from a near-now mark is tiny
        "  if (d[0] < 0 || (d[0] === 0 && d[1] < 0)) return false;" ++
        "  if (typeof process.hrtime.bigint !== 'function' || typeof process.hrtime.bigint() !== 'bigint') return false;" ++
        "  if (process.hrtime.bigint() < 0n) return false;" ++
        "  var cu = process.cpuUsage();" ++
        "  if (typeof cu !== 'object' || typeof cu.user !== 'number' || typeof cu.system !== 'number' || cu.user < 0) return false;" ++
        "  var cd = process.cpuUsage(cu);" ++ // diff from a near-now mark is non-negative
        "  return cd.user >= 0 && cd.system >= 0;" ++
        "})()"));

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "typeof globalThis.__home_process_mono_ns === 'undefined' && typeof globalThis.__home_process_cpu_usage === 'undefined'"));
}

test "process.emitWarning fires a warning event with code/detail" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    _ = try evaluate.evaluateUtf8(std.testing.allocator, ctx, "globalThis.__warningTest = { events: [], original: new Error('boom') };" ++
        "process.on('warning', function(w) { __warningTest.events.push(w); });" ++
        "process.emitWarning('be careful', { code: 'W001', detail: 'more' });" ++
        "process.emitWarning(__warningTest.original, { code: 'must-not-mutate' });" ++
        "if (__warningTest.events.length !== 0) throw new Error('warning delivered synchronously');", "home:process-warning-setup", 1, null);
    // The owning host boundary runs the queued warnings before this next entry.
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "__warningTest.events.length === 2 && " ++
        "__warningTest.events[0] instanceof Error && " ++
        "__warningTest.events[0].name === 'Warning' && " ++
        "__warningTest.events[0].message === 'be careful' && " ++
        "__warningTest.events[0].code === 'W001' && " ++
        "__warningTest.events[0].detail === 'more' && " ++
        "__warningTest.events[1] === __warningTest.original && " ++
        "__warningTest.original.code === undefined && " ++
        "process.stdout.fd === 1 && process.stderr.fd === 2"));
}

test "process is an EventEmitter (on/once/off/emit/listeners)" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "(function() {" ++
        "  if (typeof process.on !== 'function' || typeof process.emit !== 'function') return false;" ++
        "  var sum = 0; function add(n) { sum += n; }" ++
        "  process.on('tick', add);" ++
        "  if (process.emit('tick', 2) !== true || process.emit('tick', 3) !== true || sum !== 5) return false;" ++
        "  if (process.listenerCount('tick') !== 1) return false;" ++
        "  process.off('tick', add); if (process.emit('tick', 1) !== false || sum !== 5) return false;" ++
        "  var once = 0; process.once('go', function() { once++; });" ++
        "  process.emit('go'); process.emit('go'); if (once !== 1) return false;" ++
        "  if (process.emit('nobody') !== false) return false;" ++ // no listeners
        "  process.on('multi', function(){}); process.on('multi', function(){});" ++
        "  if (process.listeners('multi').length !== 2) return false;" ++
        "  process.removeAllListeners('multi'); return process.listenerCount('multi') === 0;" ++
        "})()"));
}

test "process.kill sends signals; signal 0 probes existence" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    // Note: we never send a real (terminating) signal to ourselves. Signal 0 is
    // a no-op existence probe; named/numeric signals are exercised against a pid
    // that cannot exist so they fail with ESRCH instead of killing the test.
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "(function() {" ++
        "  if (typeof process.kill !== 'function') return false;" ++
        "  if (process.kill(process.pid, 0) !== true) return false;" ++ // self exists, no-op
        "  var NOPID = 0x7ffffffe;" ++ // far above any real pid
        "  var e1 = false; try { process.kill(NOPID, 0); } catch (e) { e1 = (e.code === 'ESRCH'); } if (!e1) return false;" ++
        "  var e2 = false; try { process.kill(NOPID, 'SIGTERM'); } catch (e) { e2 = (e.code === 'ESRCH'); } if (!e2) return false;" ++ // name maps, then ESRCH
        "  var unknown = false; try { process.kill(process.pid, 'NOPE'); } catch (e) { unknown = (e.code !== 'ESRCH'); }" ++ // rejected before syscall
        "  return unknown;" ++
        "})()"));
}

test "process.report.getReport returns a header echoing platform/arch" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "(function() {" ++
        "  if (typeof process.report !== 'object' || typeof process.report.getReport !== 'function') return false;" ++
        "  var r = process.report.getReport();" ++
        "  if (!r || typeof r.header !== 'object') return false;" ++
        "  if (r.header.platform !== process.platform || r.header.arch !== process.arch) return false;" ++
        // glibcVersionRuntime is a truthy string on glibc, undefined elsewhere (e.g. macOS)
        "  var g = r.header.glibcVersionRuntime;" ++
        "  if (g !== undefined && typeof g !== 'string') return false;" ++
        "  return Array.isArray(r.libuv) && Array.isArray(r.sharedObjects);" ++
        "})()"));
}

test "process.cwd returns a non-empty absolute path" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "typeof process.cwd() === 'string' && process.cwd().length > 0 && process.cwd()[0] === '/'"));
}

test "process.umask reads and updates the native process mask" {
    if (!build_options.enable_jsc or builtin.os.tag == .windows) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "(function() {" ++
        "  var before = process.umask();" ++
        "  try {" ++
        "    if (process.umask('077') !== before || process.umask() !== 0o077) return false;" ++
        "    if (process.umask(0o027) !== 0o077 || process.umask() !== 0o027) return false;" ++
        "    var invalid = 0;" ++
        "    try { process.umask('089'); } catch (e) { if (e instanceof TypeError) invalid++; }" ++
        "    try { process.umask(512); } catch (e) { if (e instanceof TypeError) invalid++; }" ++
        "    return invalid === 2;" ++
        "  } finally {" ++
        "    process.umask(before);" ++
        "  }" ++
        "})()"));
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "typeof globalThis.__home_process_umask === 'undefined'"));
}

test "process.nextTick runs the callback after the current job" {
    if (!build_options.enable_jsc) return error.SkipZigTest;

    const Engine = @import("engine.zig").Engine;
    var engine = try Engine.init(std.testing.allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const argv = [_][]const u8{"home"};
    install(std.testing.allocator, ctx, engine.currentGlobalObject(), &argv);

    // Synchronously the tick has not run; after microtasks drain it has.
    _ = try evaluate.evaluateUtf8(std.testing.allocator, ctx, "globalThis.__t = 0; process.nextTick(function() { globalThis.__t = 1; });", "home:nexttick-setup", 1, null);
    try std.testing.expect(try evalBool(std.testing.allocator, ctx, "globalThis.__t === 1"));
}
