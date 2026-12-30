const std = @import("std");
const Io = std.Io;
const ts_aot = @import("ts_aot");
const codegen_mod = @import("codegen");

const c_alloc = std.heap.c_allocator;

pub const AotCompileArgs = extern struct {
    entrypoint_ptr: [*]const u8,
    entrypoint_len: usize,
    output_ptr: ?[*]const u8,
    output_len: usize,
    target_ptr: ?[*]const u8,
    target_len: usize,
    trim: u8, // 0=auto, 1=aggressive, 2=off
    eval_mode: u8, // 0=auto, 1=allow, 2=disabled
    explain: u8, // 0=none, 1=text, 2=json
    opt_level: u8, // 0=O0, 1=O1, 2=O2, 3=O3, 4=Os, 5=Oz
    pure_native: u8,
    trim_report: u8,
    lto: u8,
    windows_gui: u8,
    macos_app: u8,
    dump_ir: u8,
    keep_ptrs: [16]?[*]const u8,
    keep_lens: [16]usize,
    keep_count: usize,
};

export fn home_ts_aot_explain_check(
    env_ptr: *const anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    explain_json: u8,
) callconv(.c) c_int {
    const env: std.process.Environ = @as(*const std.process.Environ, @ptrCast(@alignCast(env_ptr))).*;
    var threaded = std.Io.Threaded.init(c_alloc, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const file_path = path_ptr[0..path_len];
    var graph = ts_aot.module_graph.ModuleGraph.loadFromEntry(c_alloc, io, file_path) catch |err| {
        std.debug.print("error: failed to load module graph for '{s}': {s}\n", .{ file_path, @errorName(err) });
        return 1;
    };
    defer graph.deinit();
    var sema_res = ts_aot.sema.ProgramSema.analyze(c_alloc, &graph) catch |err| {
        std.debug.print("error: AOT semantic analysis failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer sema_res.deinit();
    const trim_plan = ts_aot.trim.computeTrimPlan(&graph, &sema_res, .auto, .auto, &.{}) catch |err| {
        std.debug.print("error: AOT trim analysis failed: {s}\n", .{@errorName(err)});
        return 1;
    };

    if (explain_json != 0) {
        const json = ts_aot.explain.formatJsonReport(c_alloc, &sema_res, trim_plan) catch return 1;
        defer c_alloc.free(json);
        std.debug.print("{s}", .{json});
        return 0;
    }

    const report = ts_aot.explain.formatTextReport(c_alloc, &sema_res, trim_plan) catch return 1;
    defer c_alloc.free(report);
    std.debug.print("{s}", .{report});
    return 0;
}

export fn home_ts_aot_explain_module(
    src_ptr: [*]const u8,
    src_len: usize,
    path_ptr: [*]const u8,
    path_len: usize,
) callconv(.c) c_int {
    if (ts_aot.explainModule(c_alloc, src_ptr[0..src_len], path_ptr[0..path_len])) |report| {
        defer c_alloc.free(report);
        std.debug.print("{s}", .{report});
        return 0;
    } else |_| return 1;
}

export fn home_ts_aot_patch_pe_gui(bytes_ptr: [*]u8, bytes_len: usize) callconv(.c) c_int {
    return if (ts_aot.coff.patchPeSubsystemGui(bytes_ptr[0..bytes_len])) 1 else 0;
}

export fn home_ts_aot_compile(
    env_ptr: *const anyopaque,
    args_ptr: *const AotCompileArgs,
) callconv(.c) c_int {
    const env: std.process.Environ = @as(*const std.process.Environ, @ptrCast(@alignCast(env_ptr))).*;
    var threaded = std.Io.Threaded.init(c_alloc, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    compileImpl(io, args_ptr) catch |err| {
        std.debug.print("error: AOT compilation failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

/// Resolve `libhome-aot-rt.a` for `target`. For cross-compilation targets, look
/// for target-qualified archives (`libhome-aot-rt-<triple>.a` or `<triple>/libhome-aot-rt.a`)
/// first and never silently link a host archive into a foreign target.
fn resolveRuntimeArchive(allocator: std.mem.Allocator, io: Io, target: ts_aot.linker_driver.TargetTriple) ?[]u8 {
    const is_host = (target == ts_aot.linker_driver.TargetTriple.host());
    const triple = target.zigTriple();
    const target_rel_a = std.fmt.allocPrint(allocator, "../lib/libhome-aot-rt-{s}.a", .{triple}) catch null;
    defer if (target_rel_a) |p| allocator.free(p);
    const target_rel_b = std.fmt.allocPrint(allocator, "../lib/{s}/libhome-aot-rt.a", .{triple}) catch null;
    defer if (target_rel_b) |p| allocator.free(p);
    const cwd_target_a = std.fmt.allocPrint(allocator, "zig-out/lib/{s}/libhome-aot-rt.a", .{triple}) catch null;
    defer if (cwd_target_a) |p| allocator.free(p);
    const cwd_target_b = std.fmt.allocPrint(allocator, "zig-out/lib/libhome-aot-rt-{s}.a", .{triple}) catch null;
    defer if (cwd_target_b) |p| allocator.free(p);

    if (std.process.executableDirPathAlloc(io, allocator)) |exe_dir| {
        defer allocator.free(exe_dir);
        for ([_]?[]const u8{ target_rel_a, target_rel_b }) |rel_opt| {
            const rel = rel_opt orelse continue;
            if (std.fs.path.resolve(allocator, &.{ exe_dir, rel })) |cand| {
                if (Io.Dir.accessAbsolute(io, cand, .{})) |_| return cand else |_| allocator.free(cand);
            } else |_| {}
        }
        if (is_host) {
            const rel_candidates = [_][]const u8{
                "../lib/libhome-aot-rt.a",
                "libhome-aot-rt.a",
                "../zig-out/lib/libhome-aot-rt.a",
            };
            for (rel_candidates) |rel| {
                if (std.fs.path.resolve(allocator, &.{ exe_dir, rel })) |cand| {
                    if (Io.Dir.accessAbsolute(io, cand, .{})) |_| return cand else |_| allocator.free(cand);
                } else |_| {}
            }
        }
    } else |_| {}

    for ([_]?[]const u8{ cwd_target_a, cwd_target_b }) |cand_opt| {
        const cand = cand_opt orelse continue;
        if (Io.Dir.cwd().access(io, cand, .{})) |_| {
            return allocator.dupe(u8, cand) catch null;
        } else |_| {}
    }
    if (is_host) {
        if (Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{})) |_| {
            return allocator.dupe(u8, "zig-out/lib/libhome-aot-rt.a") catch null;
        } else |_| {}
    }
    return null;
}

fn compileImpl(io: Io, args: *const AotCompileArgs) !void {
    const entrypoint = args.entrypoint_ptr[0..args.entrypoint_len];
    const output_path: ?[]const u8 = if (args.output_ptr) |p| p[0..args.output_len] else null;
    const target_str: ?[]const u8 = if (args.target_ptr) |p| p[0..args.target_len] else null;

    if (args.pure_native != 0) {
        const src = Io.Dir.cwd().readFileAlloc(io, entrypoint, c_alloc, std.Io.Limit.limited(16 * 1024 * 1024)) catch |err| {
            std.debug.print("error: failed to read '{s}': {}\n", .{ entrypoint, err });
            return err;
        };
        defer c_alloc.free(src);
        const out_path = output_path orelse "a.out";
        const target = if (target_str) |t|
            codegen_mod.NativeTarget.parse(t) orelse {
                std.debug.print("error: --pure-native does not yet support target '{s}'\n", .{t});
                return error.UnsupportedTarget;
            }
        else
            codegen_mod.NativeTarget.host();
        if (args.explain != 0) {
            if (ts_aot.explainModule(c_alloc, src, entrypoint)) |rep| {
                defer c_alloc.free(rep);
                std.debug.print("{s}", .{rep});
            } else |_| {}
        }
        ts_aot.compileTypeScriptToExecutable(c_alloc, io, src, entrypoint, out_path, target) catch |err| {
            std.debug.print("error: pure-native AOT compilation failed: {s}\n", .{@errorName(err)});
            return err;
        };
        std.debug.print("Compiled (pure-native AOT): {s} -> {s}\n", .{ entrypoint, out_path });
        return;
    }

    var graph = ts_aot.module_graph.ModuleGraph.loadFromEntry(c_alloc, io, entrypoint) catch |err| {
        std.debug.print("error: failed to load module graph for '{s}': {s}\n", .{ entrypoint, @errorName(err) });
        return err;
    };
    defer graph.deinit();

    var sema_res = try ts_aot.sema.ProgramSema.analyze(c_alloc, &graph);
    defer sema_res.deinit();

    const trim_policy: ts_aot.trim.TrimPolicy = switch (args.trim) {
        0 => .auto,
        1 => .aggressive,
        else => .off,
    };
    const eval_policy: ts_aot.trim.EvalPolicy = switch (args.eval_mode) {
        0 => .auto,
        1 => .allow,
        else => .disabled,
    };
    var keep_buf: [16][]const u8 = @splat("");
    const keep_n = @min(args.keep_count, keep_buf.len);
    for (0..keep_n) |i| {
        keep_buf[i] = if (args.keep_ptrs[i]) |p| p[0..args.keep_lens[i]] else "";
    }
    const trim_plan = ts_aot.trim.computeTrimPlan(&graph, &sema_res, trim_policy, eval_policy, keep_buf[0..keep_n]) catch |err| {
        if (err == error.EvalForbiddenByNoEval) {
            std.debug.print("error: eval() or new Function() is reachable but --no-eval was specified\n", .{});
        } else {
            std.debug.print("error: --trim analysis failed: {s}\n", .{@errorName(err)});
        }
        return err;
    };

    const link_target = if (target_str) |t|
        ts_aot.linker_driver.TargetTriple.parse(t) orelse return error.InvalidTargetTriple
    else
        ts_aot.linker_driver.TargetTriple.host();
    var pool = ts_aot.const_pool.ConstPool.init(c_alloc);
    defer pool.deinit();
    var mod_ir = try ts_aot.lower.LowerContext.lowerGraphForTarget(c_alloc, &graph, &sema_res, &pool, link_target);
    defer mod_ir.deinit();
    _ = try ts_aot.coroutine_lower.lowerModuleCoroutines(c_alloc, &mod_ir);

    const ir_opt_level: ts_aot.opt.OptLevel = switch (args.opt_level) {
        0 => .O0,
        1 => .O1,
        2 => .O2,
        3 => .O3,
        4 => .Os,
        else => .Oz,
    };
    const opt_stats = try ts_aot.opt.optimizeModule(c_alloc, &mod_ir, ir_opt_level);

    if (args.explain != 0) {
        const rep = if (args.explain == 2)
            try ts_aot.explain.formatJsonReportWithStats(c_alloc, &sema_res, trim_plan, opt_stats)
        else
            try ts_aot.explain.formatTextReportWithStats(c_alloc, &sema_res, trim_plan, opt_stats);
        defer c_alloc.free(rep);
        std.debug.print("{s}", .{rep});
    } else if (args.trim_report != 0) {
        const rep = try trim_plan.formatReport(c_alloc);
        defer c_alloc.free(rep);
        std.debug.print("{s}", .{rep});
    }

    if (args.dump_ir != 0) {
        for (mod_ir.functions.items) |*f| {
            const dumped = try f.dump(c_alloc);
            defer c_alloc.free(dumped);
            std.debug.print("{s}\n", .{dumped});
        }
    }

    const out_path = output_path orelse "a.out";
    const rt_lib_owned = resolveRuntimeArchive(c_alloc, io, link_target);
    defer if (rt_lib_owned) |p| c_alloc.free(p);

    // Include trim, eval, keep, and LTO flags in cache salt so toggling build flags never serves stale `.o` files.
    var cache_salt_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer cache_salt_buf.deinit(c_alloc);
    var hdr_buf: [64]u8 = undefined;
    const hdr = try std.fmt.bufPrint(&hdr_buf, "t={d};e={d};l={d};k=", .{ args.trim, args.eval_mode, args.lto });
    try cache_salt_buf.appendSlice(c_alloc, hdr);
    for (keep_buf[0..keep_n]) |k| {
        try cache_salt_buf.appendSlice(c_alloc, k);
        try cache_salt_buf.append(c_alloc, ',');
    }

    const link_opts = ts_aot.linker_driver.LinkOptions{
        .target = link_target,
        .opt_level = ir_opt_level,
        .runtime_archive = rt_lib_owned,
        .gc_sections = true,
        .windows_gui = args.windows_gui != 0,
        .lto = args.lto != 0,
        .cache_salt = cache_salt_buf.items,
    };

    var macos_bin_owned: ?[]u8 = null;
    defer if (macos_bin_owned) |p| c_alloc.free(p);
    const effective_out: []const u8 = if (args.macos_app != 0) blk: {
        const stripped_out = std.mem.trimEnd(u8, out_path, "/\\");
        const bundle_base = if (std.mem.endsWith(u8, stripped_out, ".app"))
            stripped_out[0 .. stripped_out.len - 4]
        else
            stripped_out;
        const app_name = std.fs.path.stem(bundle_base);
        if (app_name.len == 0 or std.mem.eql(u8, app_name, ".") or std.mem.eql(u8, app_name, "..")) {
            return error.InvalidAppName;
        }
        const contents_dir = try std.fmt.allocPrint(c_alloc, "{s}.app/Contents", .{bundle_base});
        defer c_alloc.free(contents_dir);
        const macos_dir = try std.fmt.allocPrint(c_alloc, "{s}/MacOS", .{contents_dir});
        defer c_alloc.free(macos_dir);
        try Io.Dir.cwd().createDirPath(io, macos_dir);
        const plist_path = try std.fmt.allocPrint(c_alloc, "{s}/Info.plist", .{contents_dir});
        defer c_alloc.free(plist_path);
        var escaped_name: std.ArrayListUnmanaged(u8) = .empty;
        defer escaped_name.deinit(c_alloc);
        for (app_name) |ch| {
            switch (ch) {
                '&' => try escaped_name.appendSlice(c_alloc, "&amp;"),
                '<' => try escaped_name.appendSlice(c_alloc, "&lt;"),
                '>' => try escaped_name.appendSlice(c_alloc, "&gt;"),
                '"' => try escaped_name.appendSlice(c_alloc, "&quot;"),
                '\'' => try escaped_name.appendSlice(c_alloc, "&apos;"),
                else => try escaped_name.append(c_alloc, ch),
            }
        }
        const plist = try std.fmt.allocPrint(
            c_alloc,
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>CFBundleExecutable</key><string>{s}</string><key>CFBundlePackageType</key><string>APPL</string></dict></plist>\n",
            .{escaped_name.items},
        );
        defer c_alloc.free(plist);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = plist_path, .data = plist });
        macos_bin_owned = try std.fmt.allocPrint(c_alloc, "{s}/{s}", .{ macos_dir, app_name });
        break :blk macos_bin_owned.?;
    } else out_path;

    // Hash ALL reachable modules in topological `init_order` so editing any imported dependency
    // immediately invalidates the `.home-cache/aot/` object cache!
    var combined_src: std.ArrayListUnmanaged(u8) = .empty;
    defer combined_src.deinit(c_alloc);
    for (graph.init_order.items) |mid| {
        const m = &graph.modules.items[mid];
        try combined_src.appendSlice(c_alloc, m.path);
        try combined_src.append(c_alloc, 0);
        try combined_src.appendSlice(c_alloc, m.source);
        try combined_src.append(c_alloc, 0);
    }
    var cached = try ts_aot.linker_driver.emitCachedObject(c_alloc, io, &mod_ir, combined_src.items, entrypoint, link_opts);
    defer cached.deinit(c_alloc);
    try ts_aot.linker_driver.linkExecutable(c_alloc, io, &.{cached.obj_path}, effective_out, link_opts);

    std.debug.print("Compiled (AOT, {s}, saved ~{d} KB): {s} -> {s}\n", .{
        link_target.zigTriple(),
        trim_plan.saved_kb,
        entrypoint,
        effective_out,
    });
}
