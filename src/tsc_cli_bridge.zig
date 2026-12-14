const std = @import("std");
const Io = std.Io;
const tsc_main = @import("tsc_main");
const ts_lsp_server = @import("ts_lsp_server");

const c_alloc = std.heap.c_allocator;

export fn home_tsc_run_cli(
    environ_ptr: *const anyopaque,
    args_ptr: [*]const [*:0]const u8,
    args_len: usize,
) callconv(.c) c_int {
    const environ: *const std.process.Environ.Map = @ptrCast(@alignCast(environ_ptr));
    var slices = c_alloc.alloc([:0]const u8, args_len) catch return 1;
    defer c_alloc.free(slices);
    for (0..args_len) |i| {
        slices[i] = std.mem.span(args_ptr[i]);
    }
    tsc_main.run(environ, slices) catch |err| {
        std.debug.print("error: tsc failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

export fn home_tsc_run_check_entry(
    env_ptr: *const anyopaque,
    environ_ptr: *const anyopaque,
    path_ptr: [*]const u8,
    path_len: usize,
    check_override: i8,
    sound_override: i8,
    no_cache: u8,
) callconv(.c) c_int {
    const env: std.process.Environ = @as(*const std.process.Environ, @ptrCast(@alignCast(env_ptr))).*;
    var threaded = std.Io.Threaded.init(c_alloc, .{ .environ = env });
    defer threaded.deinit();
    const io = threaded.io();
    const environ: *const std.process.Environ.Map = @ptrCast(@alignCast(environ_ptr));
    const file_path = path_ptr[0..path_len];
    if (!tsc_main.run_check.isTypeScriptPath(file_path)) return 0;

    const cli: tsc_main.run_check.CliOverrides = .{
        .check = if (check_override < 0) null else (check_override != 0),
        .sound = if (sound_override < 0) null else (sound_override != 0),
        .no_cache = no_cache != 0,
    };

    const cwd = std.process.currentPathAlloc(io, c_alloc) catch return 2;
    defer c_alloc.free(cwd);
    const entry_abs = std.fs.path.resolve(c_alloc, &.{ cwd, file_path }) catch return 2;
    defer c_alloc.free(entry_abs);
    const settings = tsc_main.run_check.resolveSettings(c_alloc, io, entry_abs, cli, environ);
    if (!settings.check) return 0;
    const result = tsc_main.checkEntryGraph(c_alloc, entry_abs, .{
        .sound = settings.sound,
        .no_cache = settings.no_cache,
        .environ = environ,
    }) catch return 2;
    return if (result.ok) 0 else 1;
}

export fn home_tsc_lsp_init_caps(out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int {
    const caps = ts_lsp_server.renderInitializeCapabilitiesWithCompletionTriggers(c_alloc, &.{ ":", "@" }) catch {
        out_ptr.* = null;
        out_len.* = 0;
        return 1;
    };
    out_ptr.* = caps.ptr;
    out_len.* = caps.len;
    return 0;
}

export fn home_tsc_lsp_document_uri_is_home(msg_ptr: [*]const u8, msg_len: usize) callconv(.c) c_int {
    const msg = msg_ptr[0..msg_len];
    if (ts_lsp_server.documentUri(msg)) |uri| {
        if (std.mem.endsWith(u8, uri, ".home") or std.mem.endsWith(u8, uri, ".hm")) return 1;
    }
    return 0;
}

export fn home_tsc_lsp_create_default() callconv(.c) ?*anyopaque {
    const proj = tsc_main.LspProject.create(c_alloc, "tsconfig.json") catch return null;
    return @ptrCast(proj);
}

export fn home_tsc_lsp_destroy(handle: ?*anyopaque) callconv(.c) void {
    const h = handle orelse return;
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(h));
    proj.destroy();
}

export fn home_tsc_lsp_handle(
    handle: *anyopaque,
    msg_ptr: [*]const u8,
    msg_len: usize,
    out_ptr: *?[*]u8,
    out_len: *usize,
    err_name_ptr: *?[*:0]const u8,
) callconv(.c) c_int {
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(handle));
    const body = proj.handle(msg_ptr[0..msg_len]) catch |err| {
        out_ptr.* = null;
        out_len.* = 0;
        err_name_ptr.* = @errorName(err);
        return 1;
    };
    out_ptr.* = if (body.len > 0) body.ptr else null;
    out_len.* = body.len;
    err_name_ptr.* = null;
    return 0;
}

export fn home_tsc_lsp_take_diag(
    handle: *anyopaque,
    out_ptr: *?[*]u8,
    out_len: *usize,
) callconv(.c) c_int {
    const proj: *tsc_main.LspProject = @ptrCast(@alignCast(handle));
    const body = proj.takePendingDiagnostic() orelse {
        out_ptr.* = null;
        out_len.* = 0;
        return 0;
    };
    out_ptr.* = body.ptr;
    out_len.* = body.len;
    return 1;
}

export fn home_tsc_free_bytes(ptr: ?[*]u8, len: usize) callconv(.c) void {
    const p = ptr orelse return;
    c_alloc.free(p[0..len]);
}
