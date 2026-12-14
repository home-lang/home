//! Home JS/TS repository-tool runner.

const std = @import("std");
const build_options = @import("build_options");
const tool_runtime = @import("tool_runtime");
const ts_driver = @import("ts_driver");
const tsc_main = @import("tsc_main");

const g_io = std.Io.Threaded.global_single_threaded.io();

fn usage() noreturn {
    std.debug.print(
        "usage: home-tool [--conditions <name>]... [--check] [--sound] eval <typescript> [--print] | home-tool run [--check] [--sound] <file> [args...] | home-tool test <file> [files...]\n",
        .{},
    );
    std.process.exit(2);
}

fn parseCheckFlag(arg: []const u8, cli: *tsc_main.run_check.CliOverrides) bool {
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
    allocator: std.mem.Allocator,
    entry_path: []const u8,
    cli: tsc_main.run_check.CliOverrides,
    environ: *const std.process.Environ.Map,
) !void {
    if (!isTypeScript(entry_path)) return;
    const settings = tsc_main.run_check.resolveSettings(allocator, g_io, entry_path, cli, environ);
    if (!settings.check) return;
    const check_res = try tsc_main.checkEntryGraph(allocator, entry_path, .{
        .sound = settings.sound,
        .no_cache = settings.no_cache,
        .environ = environ,
    });
    if (!check_res.ok) std.process.exit(1);
}

fn isTypeScript(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".tsx") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

fn emitTypeScript(allocator: std.mem.Allocator, source: []const u8, is_tsx: bool) ![]u8 {
    var compilation = try ts_driver.prepareSource(allocator, source, .{
        .continue_on_error = false,
        .is_tsx = is_tsx,
        .jsx_option_present = is_tsx,
        .emit = .{ .module_kind = .commonjs },
    });
    defer {
        compilation.deinit();
        allocator.destroy(compilation);
    }
    return ts_driver.emitPreparedSource(compilation, .{ .module_kind = .commonjs });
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
    tool_runtime.vm.install(ctx, global);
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

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var iterator = std.process.Args.Iterator.init(init.minimal.args);
    _ = iterator.next();
    var conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer conditions.deinit(allocator);
    var check_cli: tsc_main.run_check.CliOverrides = .{};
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
        const argv = [_][]const u8{ "home-tool", "eval" };
        // Direct `-e`/`-p` invocations come from Node/Bun test child spawns; keep `home-tool eval` strictly profile-pure.
        const code = try runSource(allocator, eval_source, "home:tool-eval", &argv, should_print, false, conditions.items, !is_explicit_eval);
        if (code != 0) std.process.exit(code);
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
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home-tool");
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
        while (iterator.next()) |arg| {
            if (std.mem.startsWith(u8, arg, "-")) continue;
            try test_files.append(allocator, arg);
        }
        if (test_files.items.len == 0) usage();

        const test_driver_js =
            \\(() => {
            \\  let settled = false;
            \\  let failure = undefined;
            \\  let hasFailure = false;
            \\  const check = Home.startModule(process.argv[1]);
            \\  const runTests = globalThis.__home_tool_run_bun_tests;
            \\  delete globalThis.__home_tool_run_bun_tests;
            \\  Promise.resolve().then(() => {
            \\    if (typeof check === 'function') check();
            \\  }).then(() => runTests()).then(stats => {
            \\    settled = true;
            \\    if (stats.fail > 0) {
            \\      console.error(`FAIL ${process.argv[1]} (${stats.pass} pass, ${stats.fail} fail, ${stats.skip} skip)`);
            \\      process.exitCode = 1;
            \\    } else {
            \\      console.log(`PASS ${process.argv[1]} (${stats.pass} pass, ${stats.skip} skip, ${stats.todo} todo)`);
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

        var any_failed = false;
        for (test_files.items) |path| {
            const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, path });
            defer allocator.free(entry_path);
            const argv = [_][]const u8{ "home-tool", entry_path };
            const code = try runSource(allocator, test_driver_js, entry_path, &argv, false, true, conditions.items, true);
            if (code != 0) any_failed = true;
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
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home-tool");
        try argv.append(allocator, entry_path);
        while (iterator.next()) |arg| try argv.append(allocator, arg);
        const code = try runSource(allocator, "Home.startModule(process.argv[1]);", entry_path, argv.items, false, true, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    usage();
}
