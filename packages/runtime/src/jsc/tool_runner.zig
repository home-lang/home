//! Unified Home JS/TS zig-js runtime runner embedded directly in `home` (#1095, #1096).

const std = @import("std");
const build_options = @import("build_options");
const _tool_runtime_mod = @import("tool_runtime");
const tool_runtime = if (@hasDecl(_tool_runtime_mod, "tool_runtime")) _tool_runtime_mod.tool_runtime else _tool_runtime_mod;

const RunCheckCliOverrides = struct {
    check: ?bool = null,
    sound: ?bool = null,
    no_cache: bool = false,
};

extern fn home_tsc_run_check_entry(
    env_ptr: *const anyopaque,
    environ_ptr: *const anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    check_override: i8,
    sound_override: i8,
    no_cache: u8,
) callconv(.c) c_int;
extern fn home_tsc_transpile_cjs(
    src_ptr: [*]const u8,
    src_len: usize,
    is_tsx: u8,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int;
extern fn home_tsc_free_bytes(ptr: ?[*]u8, len: usize) callconv(.c) void;

const g_io = std.Io.Threaded.global_single_threaded.io();

const STANDALONE_TRAILER_MAGIC = "HOMESTA1";
const STANDALONE_TRAILER_SIZE: usize = 24; // payload_len(u64) + flags(u64) + magic(8)
const STANDALONE_FLAG_BYTECODE: u64 = 1;
const BYTECODE_SECTION_MAGIC = "HOMEBC01";
const BYTECODE_SECTION_HEADER_SIZE: usize = 8 + 4 + 32 + 8; // 52 bytes

pub fn tryRunEmbeddedStandalone(
    allocator: std.mem.Allocator,
    init: std.process.Init,
) !bool {
    if (init.environ_map.get("HOME_BE_TOOL")) |v| {
        if (v.len > 0 and !std.mem.eql(u8, v, "0")) return false;
    }

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(g_io, &exe_buf) catch return false;
    const exe_path = exe_buf[0..exe_len];

    var file = std.Io.Dir.openFileAbsolute(g_io, exe_path, .{}) catch return false;
    defer file.close(g_io);

    const file_len = file.length(g_io) catch return false;
    if (file_len < STANDALONE_TRAILER_SIZE) return false;

    var trailer: [STANDALONE_TRAILER_SIZE]u8 = undefined;
    const trailer_read = file.readPositionalAll(g_io, &trailer, file_len - STANDALONE_TRAILER_SIZE) catch return false;
    if (trailer_read != STANDALONE_TRAILER_SIZE) return false;
    if (!std.mem.eql(u8, trailer[16..24], STANDALONE_TRAILER_MAGIC)) return false;

    const payload_len: u64 = std.mem.readInt(u64, trailer[0..8], .little);
    const flags: u64 = std.mem.readInt(u64, trailer[8..16], .little);
    if (payload_len == 0 or payload_len + STANDALONE_TRAILER_SIZE > file_len) return false;

    const payload = try allocator.alloc(u8, @intCast(payload_len));
    defer allocator.free(payload);
    const payload_off = file_len - STANDALONE_TRAILER_SIZE - payload_len;
    const payload_read = file.readPositionalAll(g_io, payload, payload_off) catch return false;
    if (payload_read != payload.len) return false;

    var owned_emitted: ?[]u8 = null;
    defer if (owned_emitted) |e| allocator.free(e);

    const js_source: []const u8 = if ((flags & STANDALONE_FLAG_BYTECODE) != 0) blk: {
        if (payload.len < BYTECODE_SECTION_HEADER_SIZE or !std.mem.eql(u8, payload[0..8], BYTECODE_SECTION_MAGIC)) {
            std.debug.print("home-standalone: invalid HOMEBC01 bytecode section header\n", .{});
            std.process.exit(1);
        }
        const version = std.mem.readInt(u32, payload[8..12], .little);
        if (version != 1) {
            std.debug.print("home-standalone: unsupported HOMEBC01 version {d}\n", .{version});
            std.process.exit(1);
        }
        const code_len: usize = @intCast(std.mem.readInt(u64, payload[44..52], .little));
        if (payload.len != BYTECODE_SECTION_HEADER_SIZE + code_len) {
            std.debug.print("home-standalone: truncated HOMEBC01 bytecode payload\n", .{});
            std.process.exit(1);
        }
        const code_slice = payload[BYTECODE_SECTION_HEADER_SIZE..];
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(code_slice, &digest, .{});
        if (!std.mem.eql(u8, &digest, payload[12..44])) {
            std.debug.print("home-standalone: HOMEBC01 bytecode SHA-256 mismatch\n", .{});
            std.process.exit(1);
        }
        if (init.environ_map.get("HOME_TRACE_BYTECODE")) |tr| {
            if (tr.len > 0 and !std.mem.eql(u8, tr, "0")) {
                std.debug.print("[home:bytecode] loaded HOMEBC01 section ({d} bytes)\n", .{code_slice.len});
            }
        }
        break :blk code_slice;
    } else blk: {
        owned_emitted = try emitTypeScript(allocator, payload, false);
        break :blk owned_emitted.?;
    };

    // Wrap top-level await when present, matching standalone module semantics.
    var wrapped_source: ?[]u8 = null;
    defer if (wrapped_source) |w| allocator.free(w);
    const exec_source: []const u8 = if (std.mem.indexOf(u8, js_source, "await ") != null or
        std.mem.indexOf(u8, js_source, "await(") != null) blk: {
        wrapped_source = try std.fmt.allocPrint(
            allocator,
            "(async () => {{\n{s}\n}})().catch((e) => {{ console.error(e); if (typeof process !== 'undefined') process.exitCode = 1; }});\n",
            .{js_source},
        );
        break :blk wrapped_source.?;
    } else js_source;

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    var arg_it = std.process.Args.Iterator.init(init.minimal.args);
    const prog0 = arg_it.next() orelse exe_path;
    try argv.append(allocator, prog0);
    try argv.append(allocator, "home:standalone");
    while (arg_it.next()) |a| try argv.append(allocator, a);

    const code = try runSource(allocator, exec_source, "home:standalone", argv.items, false, false, &.{}, true);
    if (code != 0) std.process.exit(code);
    return true;
}

fn runBuildCompileCommand(
    allocator: std.mem.Allocator,
    iterator: *std.process.Args.Iterator,
) !void {
    var compile = false;
    var bytecode = false;
    var entrypoint: ?[]const u8 = null;
    var outfile: ?[]const u8 = null;
    var banner: ?[]const u8 = null;
    var footer: ?[]const u8 = null;

    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--compile")) {
            compile = true;
        } else if (std.mem.eql(u8, arg, "--bytecode")) {
            bytecode = true;
        } else if (std.mem.eql(u8, arg, "--outfile") or std.mem.eql(u8, arg, "-o")) {
            outfile = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--outfile=")) {
            outfile = arg["--outfile=".len..];
        } else if (std.mem.eql(u8, arg, "--banner")) {
            banner = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--banner=")) {
            banner = arg["--banner=".len..];
        } else if (std.mem.eql(u8, arg, "--footer")) {
            footer = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--footer=")) {
            footer = arg["--footer=".len..];
        } else if (std.mem.startsWith(u8, arg, "--target") or std.mem.startsWith(u8, arg, "--format")) {
            if (std.mem.indexOfScalar(u8, arg, '=') == null) _ = iterator.next();
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            entrypoint = arg;
        }
    }

    if (bytecode and !compile) {
        std.debug.print("error: '--bytecode' requires '--compile'\n", .{});
        std.process.exit(1);
    }
    if (!compile or entrypoint == null) usage();

    const entry_path = entrypoint.?;
    const raw_source = try std.Io.Dir.cwd().readFileAlloc(g_io, entry_path, allocator, std.Io.Limit.limited(32 * 1024 * 1024));
    defer allocator.free(raw_source);

    var combined: std.ArrayListUnmanaged(u8) = .empty;
    defer combined.deinit(allocator);
    if (banner) |b| {
        try combined.appendSlice(allocator, b);
        try combined.append(allocator, '\n');
    }
    try combined.appendSlice(allocator, raw_source);
    if (footer) |f| {
        try combined.append(allocator, '\n');
        try combined.appendSlice(allocator, f);
        try combined.append(allocator, '\n');
    }

    var payload: []u8 = undefined;
    var flags: u64 = 0;
    if (bytecode) {
        const emitted = try emitTypeScript(allocator, combined.items, false);
        defer allocator.free(emitted);
        payload = try allocator.alloc(u8, BYTECODE_SECTION_HEADER_SIZE + emitted.len);
        @memcpy(payload[0..8], BYTECODE_SECTION_MAGIC);
        std.mem.writeInt(u32, payload[8..12], 1, .little);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(emitted, &digest, .{});
        @memcpy(payload[12..44], &digest);
        std.mem.writeInt(u64, payload[44..52], @intCast(emitted.len), .little);
        @memcpy(payload[BYTECODE_SECTION_HEADER_SIZE..], emitted);
        flags = STANDALONE_FLAG_BYTECODE;
    } else {
        payload = try allocator.dupe(u8, combined.items);
        flags = 0;
    }
    defer allocator.free(payload);

    var owned_out: ?[]u8 = null;
    defer if (owned_out) |o| allocator.free(o);
    const out_path = outfile orelse blk: {
        const base = std.fs.path.basename(entry_path);
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse base.len;
        owned_out = try allocator.dupe(u8, base[0..dot]);
        break :blk owned_out.?;
    };

    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = try std.process.executablePath(g_io, &exe_buf);
    const self_exe = exe_buf[0..exe_len];

    // Copy self executable bytes (stripping any existing trailer if invoked from a compiled binary).
    var src_file = try std.Io.Dir.openFileAbsolute(g_io, self_exe, .{});
    defer src_file.close(g_io);
    const total_self_len = try src_file.length(g_io);

    if (std.fs.path.dirname(out_path)) |dir_name| {
        if (dir_name.len > 0) std.Io.Dir.cwd().createDirPath(g_io, dir_name) catch {};
    }
    var dst_file = try std.Io.Dir.cwd().createFile(g_io, out_path, .{});
    defer dst_file.close(g_io);

    var copy_buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (offset < total_self_len) {
        const want: usize = @intCast(@min(@as(u64, copy_buf.len), total_self_len - offset));
        const n = try src_file.readPositionalAll(g_io, copy_buf[0..want], offset);
        if (n == 0) break;
        try dst_file.writeStreamingAll(g_io, copy_buf[0..n]);
        offset += n;
    }

    try dst_file.writeStreamingAll(g_io, payload);
    var trailer: [STANDALONE_TRAILER_SIZE]u8 = undefined;
    std.mem.writeInt(u64, trailer[0..8], @intCast(payload.len), .little);
    std.mem.writeInt(u64, trailer[8..16], flags, .little);
    @memcpy(trailer[16..24], STANDALONE_TRAILER_MAGIC);
    try dst_file.writeStreamingAll(g_io, &trailer);

    if (@import("builtin").os.tag != .windows) {
        std.Io.Dir.cwd().setFilePermissions(g_io, out_path, std.Io.File.Permissions.fromMode(0o755), .{}) catch {};
    }
}

fn usage() noreturn {
    std.debug.print(
        "usage: home [--conditions <name>]... [--check] [--sound] eval <typescript> [--print] | home-tool run [--check] [--sound] <file> [args...] | home-tool test <file> [files...]\n",
        .{},
    );
    std.process.exit(2);
}

fn parseCheckFlag(arg: []const u8, cli: *RunCheckCliOverrides) bool {
    if (std.mem.eql(u8, arg, "--check")) {
        cli.check = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-check")) {
        cli.check = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--sound") or std.mem.eql(u8, arg, "--home-sound")) {
        cli.sound = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-sound") or std.mem.eql(u8, arg, "--no-home-sound")) {
        cli.sound = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-check-cache")) {
        cli.no_cache = true;
        return true;
    }
    return false;
}

fn maybeTypeCheckEntry(
    _: std.mem.Allocator,
    entry_path: []const u8,
    cli: RunCheckCliOverrides,
    minimal_environ: *const std.process.Environ,
    environ: *const std.process.Environ.Map,
) !void {
    if (!isTypeScript(entry_path)) return;
    const check_ov: i8 = if (cli.check) |b| (if (b) 1 else 0) else -1;
    const sound_ov: i8 = if (cli.sound) |b| (if (b) 1 else 0) else -1;
    const rc = home_tsc_run_check_entry(
        @ptrCast(minimal_environ),
        @ptrCast(environ),
        entry_path.ptr,
        entry_path.len,
        check_ov,
        sound_ov,
        if (cli.no_cache) 1 else 0,
    );
    if (rc != 0) std.process.exit(1);
}

fn isTypeScript(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".tsx") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

fn emitTypeScript(allocator: std.mem.Allocator, source: []const u8, is_tsx: bool) ![]u8 {
    var out_ptr: ?[*]u8 = null;
    var out_len: usize = 0;
    if (home_tsc_transpile_cjs(source.ptr, source.len, if (is_tsx) 1 else 0, &out_ptr, &out_len) != 0 or out_ptr == null) {
        return error.TranspileFailed;
    }
    defer home_tsc_free_bytes(out_ptr, out_len);
    return try allocator.dupe(u8, out_ptr.?[0..out_len]);
}

fn runSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_url: []const u8,
    argv: []const []const u8,
    print_result: bool,
    module_completion: bool,
    conditions: []const []const u8,
    test_mode: bool,
) !u8 {
    var engine = try tool_runtime.Engine.init(allocator);
    defer engine.deinit();

    const ctx = engine.currentContext();
    const global = engine.currentGlobalObject();
    var timers = try tool_runtime.timers.Loop.init(allocator, ctx);
    defer timers.deinit();
    timers.install(global);
    tool_runtime.console.install(allocator, ctx, global);
    const uncaught_handler = tool_runtime.process.installWithUncaughtHandler(allocator, ctx, global, argv) orelse return error.MissingUncaughtHandler;
    defer tool_runtime.extern_fns.JSValueUnprotect(ctx, uncaught_handler);
    tool_runtime.host.install(allocator, ctx, global);
    tool_runtime.yaml.install(allocator, ctx, global);
    tool_runtime.tty.install(ctx, global);
    tool_runtime.crypto.install(ctx, global);
    tool_runtime.gzip.install(ctx, global);
    tool_runtime.glob.install(ctx, global);
    tool_runtime.markdown.install(ctx, global);
    tool_runtime.async_context.install(ctx, global);
    tool_runtime.performance.install(ctx, global);
    tool_runtime.os.install(ctx, global);
    tool_runtime.dns.install(ctx, global);
    var vm_host = tool_runtime.vm.Host.init(allocator, ctx);
    defer vm_host.deinit();
    vm_host.install(global);
    var inspector_host = tool_runtime.inspector.Host.init(allocator, ctx);
    defer inspector_host.deinit();
    inspector_host.install(global);
    var filesystem = tool_runtime.fs.Host.init(allocator, ctx);
    defer filesystem.deinit();
    filesystem.install(global);
    var children = try tool_runtime.spawn.Host.init(allocator, ctx);
    defer children.deinit();
    children.install(global);
    var databases = tool_runtime.sqlite.Host.init(allocator, ctx);
    defer databases.deinit();
    databases.install(global);
    tool_runtime.util_types.install(ctx, global);
    if (test_mode) {
        tool_runtime.sockets.install(ctx, global);
        const enable_test = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, "globalThis.__home_tool_test_mode = true;", "home:tool-test-mode", 1);
        enable_test.deinit(allocator);
    }
    tool_runtime.builtins.install(allocator, ctx);
    var app_host: ?tool_runtime.app_host.Host = if (test_mode) tool_runtime.app_host.Host.init(allocator, ctx) else null;
    defer if (app_host) |*h| h.deinit();
    if (app_host) |*h| {
        h.install(global, true);
        const post_hook = try tool_runtime.evaluate.evaluateUtf8Detailed(
            allocator,
            ctx,
            "if (typeof globalThis.__home_tool_test_post_app_host === 'function') { const fn = globalThis.__home_tool_test_post_app_host; delete globalThis.__home_tool_test_post_app_host; fn(); }",
            "home:tool-test-post-app-host",
            1,
        );
        post_hook.deinit(allocator);
    }
    tool_runtime.modules.installWithConditions(allocator, ctx, global, conditions);

    const evaluation = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, source, source_url, 1);
    defer evaluation.deinit(allocator);
    if (evaluation.exception != null) {
        std.debug.print("home-tool ({s}): {s}\n", .{
            build_options.js_engine,
            evaluation.exception_message orelse "uncaught exception",
        });
        return 1;
    }
    if (evaluation.value) |value| tool_runtime.extern_fns.JSValueProtect(ctx, value);
    defer if (evaluation.value) |value| tool_runtime.extern_fns.JSValueUnprotect(ctx, value);
    const drain_diag = if (app_host) |*h|
        try h.runEventLoop(&timers, uncaught_handler)
    else
        try timers.drain(uncaught_handler);
    if (drain_diag) |diagnostic| {
        defer allocator.free(diagnostic);
        std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, diagnostic });
        return 1;
    }
    if (module_completion) {
        // JSEvaluateScript performs the backend's microtask checkpoint. Keep
        // the returned private completion closure alive while checking that
        // the entry actually fulfilled (including rejection with undefined).
        const completion = evaluation.value orelse return error.MissingModuleCompletion;
        const function = tool_runtime.extern_fns.JSValueToObject(ctx, completion, null) orelse return error.InvalidModuleCompletion;
        if (!tool_runtime.extern_fns.JSObjectIsFunction(ctx, function)) return error.InvalidModuleCompletion;
        var exception: ?*tool_runtime.opaques.JSValue = null;
        _ = tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, function, null, 0, null, &exception);
        if (exception) |thrown| {
            const message = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, thrown);
            defer allocator.free(message);
            std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, message });
            return 1;
        }
    }
    if (comptime build_options.use_zig_js) {
        if (try tool_runtime.rejections.checkpoint(allocator, ctx, uncaught_handler)) |diagnostic| {
            defer allocator.free(diagnostic);
            std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, diagnostic });
            return 1;
        }
    }
    if (print_result) {
        if (evaluation.value) |value| {
            const rendered = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, value);
            defer allocator.free(rendered);
            const stdout = std.Io.File.stdout();
            try stdout.writeStreamingAll(g_io, rendered);
            try stdout.writeStreamingAll(g_io, "\n");
        }
    }
    var natural_exit = try tool_runtime.process.emitNaturalExit(allocator, ctx);
    defer natural_exit.deinit(allocator);
    if (natural_exit.exception_message) |message| {
        std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, message });
    }
    return natural_exit.exit_code;
}

pub fn runUnifiedCli(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    if (try tryRunEmbeddedStandalone(allocator, init)) return;
    var iterator = std.process.Args.Iterator.init(init.minimal.args);
    _ = iterator.next();
    var conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer conditions.deinit(allocator);
    var check_cli: RunCheckCliOverrides = .{};
    var command = iterator.next() orelse usage();
    while (true) {
        if (std.mem.eql(u8, command, "--conditions")) {
            try conditions.append(allocator, iterator.next() orelse usage());
        } else if (std.mem.startsWith(u8, command, "--conditions=")) {
            try conditions.append(allocator, command["--conditions=".len..]);
        } else if (parseCheckFlag(command, &check_cli)) {
            // Handled via check_cli.
        } else if (std.mem.eql(u8, command, "--smol") or
            std.mem.eql(u8, command, "--no-warnings") or
            std.mem.eql(u8, command, "--expose-gc") or
            std.mem.eql(u8, command, "--no-deprecation") or
            std.mem.eql(u8, command, "--experimental-vm-modules") or
            std.mem.startsWith(u8, command, "--max-old-space-size"))
        {
            // Ignore common Node/Bun runtime flags when spawned as a test subprocess.
        } else break;
        command = iterator.next() orelse usage();
    }

    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-v")) {
        const stdout = std.Io.File.stdout();
        try stdout.writeStreamingAll(g_io, "1.2.0\n");
        return;
    }

    if (std.mem.eql(u8, command, "eval") or std.mem.eql(u8, command, "-e") or std.mem.eql(u8, command, "--eval") or std.mem.eql(u8, command, "-p") or std.mem.eql(u8, command, "--print")) {
        const is_explicit_eval = std.mem.eql(u8, command, "eval");
        const print_flag_cmd = std.mem.eql(u8, command, "-p") or std.mem.eql(u8, command, "--print");
        const input = iterator.next() orelse usage();
        const flag = iterator.next();
        if (is_explicit_eval and flag != null and !std.mem.eql(u8, flag.?, "--print")) usage();
        const emitted = try emitTypeScript(allocator, input, false);
        defer allocator.free(emitted);
        const should_print = print_flag_cmd or (flag != null and std.mem.eql(u8, flag.?, "--print"));
        const needs_top_level_await = !is_explicit_eval and !should_print and
            (std.mem.indexOf(u8, emitted, "await ") != null or
            std.mem.indexOf(u8, emitted, "await(") != null or
            std.mem.indexOf(u8, emitted, "await\n") != null);
        var wrapped_eval: ?[]u8 = null;
        defer if (wrapped_eval) |w| allocator.free(w);
        const eval_source = if (needs_top_level_await) blk: {
            wrapped_eval = try std.fmt.allocPrint(
                allocator,
                "(async () => {{\n{s}\n}})().catch((e) => {{ console.error(e); if (typeof process !== 'undefined') process.exitCode = 1; }});\n",
                .{emitted},
            );
            break :blk wrapped_eval.?;
        } else emitted;
        const argv = [_][]const u8{ "home", "eval" };
        // Direct `-e`/`-p` invocations come from Node/Bun test child spawns; keep `home-tool eval` strictly profile-pure.
        const code = try runSource(allocator, eval_source, "home:tool-eval", &argv, should_print, false, conditions.items, !is_explicit_eval);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "build")) {
        try runBuildCompileCommand(allocator, &iterator);
        return;
    }

    if (std.mem.eql(u8, command, "run")) {
        var path = iterator.next() orelse usage();
        while (true) {
            if (parseCheckFlag(path, &check_cli)) {
                path = iterator.next() orelse usage();
            } else if (std.mem.eql(u8, path, "--conditions")) {
                try conditions.append(allocator, iterator.next() orelse usage());
                path = iterator.next() orelse usage();
            } else if (std.mem.startsWith(u8, path, "--conditions=")) {
                try conditions.append(allocator, path["--conditions=".len..]);
                path = iterator.next() orelse usage();
            } else if (std.mem.eql(u8, path, "--")) {
                path = iterator.next() orelse usage();
                break;
            } else break;
        }
        const cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(cwd);
        // Node/Bun expose a lexical absolute entry path, even when invoked
        // relatively. Entry guards compare argv[1] with the module filename.
        const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, path });
        defer allocator.free(entry_path);
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, &init.minimal.environ, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home");
        try argv.append(allocator, entry_path);
        while (iterator.next()) |arg| try argv.append(allocator, arg);

        const code = try runSource(allocator, "Home.startModule(process.argv[1]);", entry_path, argv.items, false, true, conditions.items, false);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "test")) {
        const cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(cwd);
        var test_files: std.ArrayListUnmanaged([]const u8) = .empty;
        defer test_files.deinit(allocator);
        var bail = false;
        var only_failures = false;
        var run_todo = false;
        var pass_with_no_tests = false;
        var timeout_ms: u64 = 0;
        var rerun_each: u32 = 1;
        var name_pattern: ?[]const u8 = null;
        var reporter: ?[]const u8 = null;
        var reporter_outfile: ?[]const u8 = null;

        while (iterator.next()) |arg| {
            if (std.mem.eql(u8, arg, "--bail") or std.mem.eql(u8, arg, "-b")) {
                bail = true;
            } else if (std.mem.eql(u8, arg, "--only-failures")) {
                only_failures = true;
            } else if (std.mem.eql(u8, arg, "--todo")) {
                run_todo = true;
            } else if (std.mem.eql(u8, arg, "--pass-with-no-tests")) {
                pass_with_no_tests = true;
            } else if (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--test-name-pattern") or std.mem.eql(u8, arg, "--grep")) {
                name_pattern = iterator.next();
            } else if (std.mem.startsWith(u8, arg, "--test-name-pattern=")) {
                name_pattern = arg["--test-name-pattern=".len..];
            } else if (std.mem.startsWith(u8, arg, "--grep=")) {
                name_pattern = arg["--grep=".len..];
            } else if (std.mem.eql(u8, arg, "--timeout")) {
                if (iterator.next()) |v| timeout_ms = std.fmt.parseInt(u64, v, 10) catch 0;
            } else if (std.mem.startsWith(u8, arg, "--timeout=")) {
                timeout_ms = std.fmt.parseInt(u64, arg["--timeout=".len..], 10) catch 0;
            } else if (std.mem.eql(u8, arg, "--rerun-each")) {
                if (iterator.next()) |v| rerun_each = std.fmt.parseInt(u32, v, 10) catch 1;
            } else if (std.mem.startsWith(u8, arg, "--rerun-each=")) {
                rerun_each = std.fmt.parseInt(u32, arg["--rerun-each=".len..], 10) catch 1;
            } else if (std.mem.eql(u8, arg, "--reporter")) {
                reporter = iterator.next();
            } else if (std.mem.startsWith(u8, arg, "--reporter=")) {
                reporter = arg["--reporter=".len..];
            } else if (std.mem.eql(u8, arg, "--reporter-outfile")) {
                reporter_outfile = iterator.next();
            } else if (std.mem.startsWith(u8, arg, "--reporter-outfile=")) {
                reporter_outfile = arg["--reporter-outfile=".len..];
            } else if (std.mem.startsWith(u8, arg, "-")) {
                continue;
            } else {
                try test_files.append(allocator, arg);
            }
        }
        if (test_files.items.len == 0) {
            if (pass_with_no_tests) return;
            usage();
        }

        // Build per-run JSON options passed to __home_tool_test_options (#876, #901, #722)
        var opts_buf: std.ArrayList(u8) = .empty;
        defer opts_buf.deinit(allocator);
        try opts_buf.appendSlice(allocator, "globalThis.__home_tool_test_options = {");
        try opts_buf.print(allocator, "bail:{s},onlyFailures:{s},todo:{s},passWithNoTests:{s},timeout:{d},rerunEach:{d}", .{
            if (bail) "true" else "false",
            if (only_failures) "true" else "false",
            if (run_todo) "true" else "false",
            if (pass_with_no_tests) "true" else "false",
            timeout_ms,
            rerun_each,
        });
        if (name_pattern) |pat| {
            try opts_buf.appendSlice(allocator, ",testNamePattern:");
            try opts_buf.append(allocator, '"');
            for (pat) |ch| {
                if (ch == '"' or ch == '\\') try opts_buf.append(allocator, '\\');
                try opts_buf.append(allocator, ch);
            }
            try opts_buf.append(allocator, '"');
        }
        if (reporter) |rep| {
            try opts_buf.appendSlice(allocator, ",reporter:");
            try opts_buf.append(allocator, '"');
            try opts_buf.appendSlice(allocator, rep);
            try opts_buf.append(allocator, '"');
        }
        if (reporter_outfile) |outf| {
            try opts_buf.appendSlice(allocator, ",reporterOutfile:");
            try opts_buf.append(allocator, '"');
            for (outf) |ch| {
                if (ch == '"' or ch == '\\') try opts_buf.append(allocator, '\\');
                try opts_buf.append(allocator, ch);
            }
            try opts_buf.append(allocator, '"');
        }
        try opts_buf.appendSlice(allocator, "};\n");

        const test_driver_body =
            \\(() => {
            \\  let settled = false;
            \\  let failure = undefined;
            \\  let hasFailure = false;
            \\  const opts = globalThis.__home_tool_test_options || {};
            \\  const check = Home.startModule(process.argv[1]);
            \\  const runTests = globalThis.__home_tool_run_bun_tests;
            \\  delete globalThis.__home_tool_run_bun_tests;
            \\  Promise.resolve().then(() => {
            \\    if (typeof check === 'function') check();
            \\  }).then(() => runTests(opts)).then(stats => {
            \\    settled = true;
            \\    if (opts.reporter === 'junit' && typeof stats.formatJunitXml === 'function') {
            \\      const xml = stats.formatJunitXml(process.argv[1]);
            \\      if (opts.reporterOutfile) {
            \\        require('node:fs').writeFileSync(opts.reporterOutfile, xml);
            \\      } else {
            \\        console.log(xml);
            \\      }
            \\    }
            \\    if (stats.fail > 0) {
            \\      console.error(`FAIL ${process.argv[1]} (${stats.pass} pass, ${stats.fail} fail, ${stats.skip} skip)`);
            \\      process.exitCode = 1;
            \\    } else if (!opts.onlyFailures) {
            \\      const filt = stats.filtered ? `, ${stats.filtered} filtered` : '';
            \\      console.log(`PASS ${process.argv[1]} (${stats.pass} pass, ${stats.skip} skip, ${stats.todo} todo${filt})`);
            \\    }
            \\  }, err => {
            \\    settled = true;
            \\    hasFailure = true;
            \\    failure = err;
            \\  });
            \\  return () => {
            \\    if (!settled) throw new Error('Test runner did not settle before exit');
            \\    if (hasFailure) throw failure;
            \\  };
            \\})();
        ;
        try opts_buf.appendSlice(allocator, test_driver_body);

        var any_failed = false;
        for (test_files.items) |path| {
            const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, path });
            defer allocator.free(entry_path);
            const argv = [_][]const u8{ "home", entry_path };
            const code = try runSource(allocator, opts_buf.items, entry_path, &argv, false, true, conditions.items, true);
            if (code != 0) {
                any_failed = true;
                if (bail) break;
            }
        }
        if (any_failed) std.process.exit(1);
        return;
    }

    // Direct script invocation: `home-tool <script.js|ts|mjs|cjs> [args...]`
    // Used when Node/Bun test suites spawn `process.execPath` directly.
    if (!std.mem.startsWith(u8, command, "-")) {
        const cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(cwd);
        const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, command });
        defer allocator.free(entry_path);
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, &init.minimal.environ, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home");
        try argv.append(allocator, entry_path);
        while (iterator.next()) |arg| try argv.append(allocator, arg);
        const code = try runSource(allocator, "Home.startModule(process.argv[1]);", entry_path, argv.items, false, true, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    usage();
}

/// C-ABI bridge exported by `libhome-tool-runner.a` so the unified `home`
/// executable links the embedded `zig-js` runtime statically as a separate
/// compilation unit (keeping peak compile RAM well within 18 GB hosts while
/// shipping one single `home` binary with zero `home-tool` / `home-app`).
export fn home_tool_try_run_embedded_standalone(init_ptr: *const anyopaque) callconv(.c) c_int {
    const init: *const std.process.Init = @ptrCast(@alignCast(init_ptr));
    const ran = tryRunEmbeddedStandalone(std.heap.smp_allocator, init.*) catch |err| {
        std.debug.print("home-standalone: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    return if (ran) 1 else 0;
}

export fn home_tool_run_unified_cli(init_ptr: *const anyopaque) callconv(.c) c_int {
    const init: *const std.process.Init = @ptrCast(@alignCast(init_ptr));
    runUnifiedCli(init.*) catch |err| {
        std.debug.print("home: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    return 0;
}
