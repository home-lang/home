//! Home standalone application runtime (`home-app`).
//!
//! Runs bundled JS/TS desktop apps, HTTP servers, and standalone CLIs on top
//! of Home's native runtime and `zig-js` (or system `JavaScriptCore`):
//!
//! Auto-boot priority:
//!   1. Embedded standalone trailer at EOF (`HOMEAPP1` or `ZIGJSAPP`, created
//!      by `home-app compile <bundle.js> -o <outfile>`).
//!   2. Sibling macOS `.app` bundle script (`../Resources/launcher.bundle.js`
//!      or `../Resources/app.bundle.js`) so the signed Mach-O stays untouched
//!      for Apple Notarization and Mac App Store.
//!   3. CLI commands:
//!        home-app run <script.js> [args...]
//!        home-app eval <code> [--print]
//!        home-app compile <bundle.js> -o <outfile>
//!        home-app --version

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const app_runtime = @import("tool_app_runtime");

const g_io = std.Io.Threaded.global_single_threaded.io();
const HOME_VERSION = "0.1.4";

const TRAILER_MAGIC_HOME = "HOMEAPP1";
const TRAILER_MAGIC_ZIGJS = "ZIGJSAPP";
const TRAILER_SIZE: usize = 8 + 8 + 4; // [u64 payload_len][u32 crc32][8-byte magic]

const _darwin_exe = if (builtin.os.tag == .macos) struct {
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, bufsize: *u32) c_int;
} else struct {};

fn usage() noreturn {
    std.debug.print(
        "usage:\n" ++
            "  home-app run <script.js> [args...]\n" ++
            "  home-app eval <js> [--print]\n" ++
            "  home-app compile <bundle.js> -o <outfile>\n" ++
            "  home-app --version\n",
        .{},
    );
    std.process.exit(2);
}

fn getExecutablePath(allocator: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    if (comptime builtin.os.tag == .macos) {
        var size: u32 = @intCast(buf.len);
        if (_darwin_exe._NSGetExecutablePath(&buf, &size) == 0) {
            const raw = std.mem.sliceTo(&buf, 0);
            return std.fs.path.resolve(allocator, &.{raw});
        }
    } else if (comptime builtin.os.tag == .linux) {
        const n = std.c.readlink("/proc/self/exe", &buf, buf.len);
        if (n > 0) return allocator.dupe(u8, buf[0..@intCast(n)]);
    }
    return error.ExecutablePathUnavailable;
}

fn readFileAll(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(g_io, path, allocator, std.Io.Limit.unlimited);
}

fn tryReadEmbeddedBundle(allocator: std.mem.Allocator, exe_path: []const u8) ?[]u8 {
    const exe_z = allocator.dupeSentinel(u8, exe_path, 0) catch return null;
    defer allocator.free(exe_z);
    const fd = std.c.open(exe_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return null;
    defer _ = std.c.close(fd);

    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0 or st.size < TRAILER_SIZE) return null;
    const file_size: u64 = @intCast(st.size);

    var trailer: [TRAILER_SIZE]u8 = undefined;
    const tn = std.c.pread(fd, &trailer, TRAILER_SIZE, @intCast(file_size - TRAILER_SIZE));
    if (tn != TRAILER_SIZE) return null;

    const magic = trailer[12..20];
    if (!std.mem.eql(u8, magic, TRAILER_MAGIC_HOME) and !std.mem.eql(u8, magic, TRAILER_MAGIC_ZIGJS)) {
        return null;
    }
    const payload_len = std.mem.readInt(u64, trailer[0..8], .little);
    const expected_crc = std.mem.readInt(u32, trailer[8..12], .little);
    if (payload_len == 0 or payload_len > file_size - TRAILER_SIZE or payload_len > 256 * 1024 * 1024) {
        return null;
    }

    const payload = allocator.alloc(u8, @intCast(payload_len)) catch return null;
    errdefer allocator.free(payload);
    const start_off: std.c.off_t = @intCast(file_size - TRAILER_SIZE - payload_len);
    var total: usize = 0;
    while (total < payload.len) {
        const n = std.c.pread(fd, payload.ptr + total, payload.len - total, start_off + @as(std.c.off_t, @intCast(total)));
        if (n <= 0) return null;
        total += @intCast(n);
    }

    const actual_crc = std.hash.Crc32.hash(payload);
    if (actual_crc != expected_crc) return null;
    return payload;
}

fn tryFindSiblingAppBundle(allocator: std.mem.Allocator, exe_path: []const u8) ?[]u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    const candidates = [_][]const u8{
        "../Resources/launcher.bundle.js",
        "../Resources/app.bundle.js",
    };
    for (candidates) |rel| {
        const resolved = std.fs.path.resolve(allocator, &.{ exe_dir, rel }) catch continue;
        if (std.Io.Dir.cwd().access(g_io, resolved, .{})) |_| {
            return resolved;
        } else |_| {
            allocator.free(resolved);
        }
    }
    return null;
}

fn compileStandalone(allocator: std.mem.Allocator, exe_path: []const u8, bundle_path: []const u8, outfile: []const u8) !void {
    const exe_bytes = try readFileAll(allocator, exe_path);
    defer allocator.free(exe_bytes);

    // Strip any existing trailer if compiling from an already-compiled binary
    var base_len = exe_bytes.len;
    if (base_len >= TRAILER_SIZE) {
        const tail = exe_bytes[base_len - TRAILER_SIZE ..];
        if (std.mem.eql(u8, tail[12..20], TRAILER_MAGIC_HOME) or std.mem.eql(u8, tail[12..20], TRAILER_MAGIC_ZIGJS)) {
            const prev_len = std.mem.readInt(u64, tail[0..8], .little);
            if (prev_len <= base_len - TRAILER_SIZE) {
                base_len = @intCast(base_len - TRAILER_SIZE - prev_len);
            }
        }
    }

    const bundle_bytes = try readFileAll(allocator, bundle_path);
    defer allocator.free(bundle_bytes);
    if (bundle_bytes.len == 0) return error.EmptyBundle;

    const crc = std.hash.Crc32.hash(bundle_bytes);
    var trailer: [TRAILER_SIZE]u8 = undefined;
    std.mem.writeInt(u64, trailer[0..8], @intCast(bundle_bytes.len), .little);
    std.mem.writeInt(u32, trailer[8..12], crc, .little);
    @memcpy(trailer[12..20], TRAILER_MAGIC_HOME);

    if (std.fs.path.dirname(outfile)) |parent| {
        if (parent.len > 0) std.Io.Dir.cwd().createDirPath(g_io, parent) catch {};
    }

    const out_z = try allocator.dupeSentinel(u8, outfile, 0);
    defer allocator.free(out_z);
    const fd = std.c.open(out_z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(c_uint, 0o755));
    if (fd < 0) return error.OutputOpenFailed;
    defer _ = std.c.close(fd);

    const writeAll = struct {
        fn run(out_fd: std.c.fd_t, data: []const u8) !void {
            var off: usize = 0;
            while (off < data.len) {
                const n = std.c.write(out_fd, data.ptr + off, data.len - off);
                if (n <= 0) return error.OutputWriteFailed;
                off += @intCast(n);
            }
        }
    }.run;

    try writeAll(fd, exe_bytes[0..base_len]);
    try writeAll(fd, bundle_bytes);
    try writeAll(fd, &trailer);
    _ = std.c.fchmod(fd, 0o755);
}

fn stripShebang(source: []const u8) []const u8 {
    if (std.mem.startsWith(u8, source, "#!")) {
        if (std.mem.indexOfScalar(u8, source, '\n')) |nl| return source[nl + 1 ..];
    }
    return source;
}

fn runSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_url: []const u8,
    argv: []const []const u8,
    print_result: bool,
) !u8 {
    // Precise GC + bytecode VM (enable_jit = false): rock-solid for long-running
    // desktop agents and servers, with zero MAP_JIT for Mac App Store compliance.
    var engine = try app_runtime.Engine.initGarbageCollected(allocator, false);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const global = engine.currentGlobalObject();

    var timers = try app_runtime.timers.Loop.init(allocator, ctx);
    defer timers.deinit();
    timers.install(global);

    app_runtime.console.install(allocator, ctx, global);
    const uncaught_handler = app_runtime.process.installWithUncaughtHandler(allocator, ctx, global, argv) orelse
        return error.MissingUncaughtHandler;
    defer app_runtime.extern_fns.JSValueUnprotect(ctx, uncaught_handler);

    app_runtime.host.install(allocator, ctx, global);
    app_runtime.yaml.install(allocator, ctx, global);
    app_runtime.tty.install(ctx, global);
    app_runtime.crypto.install(ctx, global);
    app_runtime.gzip.install(ctx, global);
    app_runtime.glob.install(ctx, global);
    app_runtime.markdown.install(ctx, global);
    app_runtime.async_context.install(ctx, global);
    app_runtime.performance.install(ctx, global);
    app_runtime.os.install(ctx, global);
    app_runtime.dns.install(ctx, global);
    app_runtime.vm.install(ctx, global);

    var filesystem = app_runtime.fs.Host.init(allocator, ctx);
    defer filesystem.deinit();
    filesystem.install(global);

    var children = try app_runtime.spawn.Host.init(allocator, ctx);
    defer children.deinit();
    children.install(global);

    var databases = app_runtime.sqlite.Host.init(allocator, ctx);
    defer databases.deinit();
    databases.install(global);

    app_runtime.util_types.install(ctx, global);
    app_runtime.builtins.install(allocator, ctx);

    var app_host = app_runtime.app_host.Host.init(allocator, ctx);
    defer app_host.deinit();
    app_host.install(global, true);

    // Expose __filename / __dirname for the executing script
    if (source_url.len > 0 and source_url[0] == '/') {
        const dir = std.fs.path.dirname(source_url) orelse "/";
        const set_globals = try std.fmt.allocPrint(
            allocator,
            "globalThis.__filename = {f}; globalThis.__dirname = {f};",
            .{ std.json.fmt(source_url, .{}), std.json.fmt(dir, .{}) },
        );
        defer allocator.free(set_globals);
        const gres = try app_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, set_globals, "home:app-globals", 1);
        gres.deinit(allocator);
    }

    const clean_source = stripShebang(source);
    const evaluation = try app_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, clean_source, source_url, 1);
    defer evaluation.deinit(allocator);
    if (evaluation.exception != null) {
        std.debug.print("home-app ({s}): {s}\n", .{
            build_options.js_engine,
            evaluation.exception_message orelse "uncaught exception",
        });
        return 1;
    }
    if (evaluation.value) |value| app_runtime.extern_fns.JSValueProtect(ctx, value);
    defer if (evaluation.value) |value| app_runtime.extern_fns.JSValueUnprotect(ctx, value);

    if (try app_host.runEventLoop(&timers, uncaught_handler)) |diagnostic| {
        defer allocator.free(diagnostic);
        std.debug.print("home-app ({s}): {s}\n", .{ build_options.js_engine, diagnostic });
        return 1;
    }

    if (comptime build_options.use_zig_js) {
        if (try app_runtime.rejections.checkpoint(allocator, ctx, uncaught_handler)) |diagnostic| {
            defer allocator.free(diagnostic);
            std.debug.print("home-app ({s}): {s}\n", .{ build_options.js_engine, diagnostic });
            return 1;
        }
    }

    if (print_result) {
        if (evaluation.value) |value| {
            const rendered = try app_runtime.evaluate.valueToUtf8(allocator, ctx, value);
            defer allocator.free(rendered);
            const stdout = std.Io.File.stdout();
            try stdout.writeStreamingAll(g_io, rendered);
            try stdout.writeStreamingAll(g_io, "\n");
        }
    }

    var natural_exit = try app_runtime.process.emitNaturalExit(allocator, ctx);
    defer natural_exit.deinit(allocator);
    if (natural_exit.exception_message) |message| {
        std.debug.print("home-app ({s}): {s}\n", .{ build_options.js_engine, message });
    }
    return natural_exit.exit_code;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var raw_args: std.ArrayListUnmanaged([]const u8) = .empty;
    defer raw_args.deinit(allocator);

    var iterator = std.process.Args.Iterator.init(init.minimal.args);
    while (iterator.next()) |arg| try raw_args.append(allocator, arg);

    const exe_path = getExecutablePath(allocator) catch (if (raw_args.items.len > 0) try allocator.dupe(u8, raw_args.items[0]) else try allocator.dupe(u8, "home-app"));
    defer allocator.free(exe_path);

    // 1. Embedded standalone trailer (compiled CLI / app binary)
    if (tryReadEmbeddedBundle(allocator, exe_path)) |embedded| {
        defer allocator.free(embedded);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, exe_path);
        try argv.append(allocator, exe_path);
        if (raw_args.items.len > 1) {
            for (raw_args.items[1..]) |a| try argv.append(allocator, a);
        }
        const code = try runSource(allocator, embedded, exe_path, argv.items, false);
        if (code != 0) std.process.exit(code);
        return;
    }

    // 2. Sibling macOS .app bundle script (unless explicit CLI subcommand passed)
    const explicit_subcmd = raw_args.items.len >= 2 and (std.mem.eql(u8, raw_args.items[1], "run") or
        std.mem.eql(u8, raw_args.items[1], "eval") or
        std.mem.eql(u8, raw_args.items[1], "compile") or
        std.mem.eql(u8, raw_args.items[1], "--version") or
        std.mem.eql(u8, raw_args.items[1], "-v"));

    if (!explicit_subcmd) {
        if (tryFindSiblingAppBundle(allocator, exe_path)) |bundle_path| {
            defer allocator.free(bundle_path);
            const source = try readFileAll(allocator, bundle_path);
            defer allocator.free(source);
            var argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer argv.deinit(allocator);
            try argv.append(allocator, exe_path);
            try argv.append(allocator, bundle_path);
            if (raw_args.items.len > 1) {
                for (raw_args.items[1..]) |a| try argv.append(allocator, a);
            }
            const code = try runSource(allocator, source, bundle_path, argv.items, false);
            if (code != 0) std.process.exit(code);
            return;
        }
    }

    if (raw_args.items.len < 2) usage();
    const cmd = raw_args.items[1];

    if (std.mem.eql(u8, cmd, "--version") or std.mem.eql(u8, cmd, "-v")) {
        const stdout = std.Io.File.stdout();
        const line = try std.fmt.allocPrint(allocator, "home-app {s} ({s})\n", .{ HOME_VERSION, build_options.js_engine });
        defer allocator.free(line);
        try stdout.writeStreamingAll(g_io, line);
        return;
    }

    if (std.mem.eql(u8, cmd, "eval")) {
        if (raw_args.items.len < 3) usage();
        const input = raw_args.items[2];
        const print_res = raw_args.items.len >= 4 and std.mem.eql(u8, raw_args.items[3], "--print");
        const argv = [_][]const u8{ exe_path, "eval" };
        const code = try runSource(allocator, input, "home:app-eval", &argv, print_res);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, cmd, "compile")) {
        if (raw_args.items.len < 5) usage();
        const bundle_path = raw_args.items[2];
        var outfile: ?[]const u8 = null;
        var i: usize = 3;
        while (i < raw_args.items.len) : (i += 1) {
            if ((std.mem.eql(u8, raw_args.items[i], "-o") or std.mem.eql(u8, raw_args.items[i], "--outfile")) and i + 1 < raw_args.items.len) {
                outfile = raw_args.items[i + 1];
                i += 1;
            }
        }
        const out_path = outfile orelse usage();
        try compileStandalone(allocator, exe_path, bundle_path, out_path);
        return;
    }

    // `home-app run <script.js> [args...]` or `home-app <script.js> [args...]`
    const is_run_cmd = std.mem.eql(u8, cmd, "run");
    const script_idx: usize = if (is_run_cmd) 2 else 1;
    if (script_idx >= raw_args.items.len) usage();
    const script_arg = raw_args.items[script_idx];

    const cwd = try std.process.currentPathAlloc(g_io, allocator);
    defer allocator.free(cwd);
    const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, script_arg });
    defer allocator.free(entry_path);

    const source = try readFileAll(allocator, entry_path);
    defer allocator.free(source);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, exe_path);
    try argv.append(allocator, entry_path);
    if (script_idx + 1 < raw_args.items.len) {
        for (raw_args.items[script_idx + 1 ..]) |a| try argv.append(allocator, a);
    }

    const code = try runSource(allocator, source, entry_path, argv.items, false);
    if (code != 0) std.process.exit(code);
}
