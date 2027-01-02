//! Unified Home JS/TS zig-js runtime runner embedded directly in `home` (#1095, #1096).

const std = @import("std");
const build_options = @import("build_options");
const _tool_runtime_mod = @import("tool_runtime");
const tool_runtime = if (@hasDecl(_tool_runtime_mod, "tool_runtime")) _tool_runtime_mod.tool_runtime else _tool_runtime_mod;
const tool_dotenv = @import("tool_dotenv.zig");
const launch_site = @import("tool_launch_site.zig");
const tool_scripts = @import("tool_scripts.zig");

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

const is_windows = @import("builtin").os.tag == .windows;
const is_macos = @import("builtin").os.tag == .macos;
const is_gnu_linux = @import("builtin").os.tag == .linux and @import("builtin").abi.isGnu();

const AllocatorTrim = struct {
    extern "c" fn malloc_zone_pressure_relief(zone: ?*anyopaque, goal: usize) usize;
    extern "c" fn malloc_trim(pad: usize) c_int;
};

/// Return freed large-allocation caches (`MALLOC_LARGE (empty)` on macOS,
/// glibc malloc arenas on Linux) back to the OS between isolated test files
/// so multi-file `home test` runs do not accumulate hundreds of MiB of dirty
/// freed slabs across context teardowns.
fn releaseAllocatorMemory() void {
    if (comptime is_macos) {
        _ = AllocatorTrim.malloc_zone_pressure_relief(null, 0);
    } else if (comptime is_gnu_linux) {
        _ = AllocatorTrim.malloc_trim(0);
    }
}

const STANDALONE_TRAILER_MAGIC = "HOMESTA1";
const STANDALONE_TRAILER_SIZE: usize = 24; // payload_len(u64) + flags(u64) + magic(8)
const STANDALONE_FLAG_BYTECODE: u64 = 1;
const STANDALONE_FLAG_PREEMITTED: u64 = 2;
const BYTECODE_SECTION_MAGIC = "HOMEBC01";
const BYTECODE_SECTION_HEADER_SIZE: usize = 8 + 4 + 32 + 8; // 52 bytes

const HOMEAPP_TRAILER_SIZE: usize = 20; // payload_len(u64) + crc32(u32) + magic(8)
const HOMEAPP_MAGIC_RAW = "HOMEAPP1";
const HOMEAPP_MAGIC_GZ = "HOMEAPP2";
const HOMEAPP_MAGIC_ZSTD = "HOMEAPP3";
const MAX_STANDALONE_BUNDLE_BYTES: usize = 128 * 1024 * 1024;

fn decompressZstdBundle(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var src_reader: std.Io.Reader = .fixed(compressed);
    const window_buf = try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer allocator.free(window_buf);
    var decoder = std.compress.zstd.Decompress.init(&src_reader, window_buf, .{
        .window_len = std.compress.zstd.default_window_len,
    });
    return decoder.reader.allocRemaining(allocator, .limited(MAX_STANDALONE_BUNDLE_BYTES)) catch |err| {
        if (decoder.err) |reason| return reason;
        return err;
    };
}

fn decompressGzipBundle(allocator: std.mem.Allocator, compressed: []const u8) ![]u8 {
    var src_reader: std.Io.Reader = .fixed(compressed);
    const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(history);
    var decoder: std.compress.flate.Decompress = .init(&src_reader, .gzip, history);
    return decoder.reader.allocRemaining(allocator, .limited(MAX_STANDALONE_BUNDLE_BYTES)) catch |err| {
        if (decoder.err) |reason| return reason;
        return err;
    };
}

/// Directories, relative to the executable, that may hold the app script.
/// A macOS `.app` uses `Contents/Resources`; the flat `resources` folder is
/// the Windows and Linux layout, and macOS accepts it for unpackaged builds.
const sidecar_dirs: []const []const u8 = if (@import("builtin").os.tag == .macos)
    &.{ "../Resources", "resources" }
else
    &.{"resources"};

fn resolveBesideExe(allocator: std.mem.Allocator, exe_path: []const u8, relative: []const u8) !?[]u8 {
    const exe_dir = std.fs.path.dirname(exe_path) orelse return null;
    return try std.fs.path.resolve(allocator, &.{ exe_dir, relative });
}

/// Packaged apps keep the signed executable unmodified (strict codesign,
/// notarization and Authenticode all depend on it) and carry the app script
/// next to it: `launcher.bundle.js.zst` (or raw `.js`) in one of `sidecar_dirs`.
fn tryLoadSidecarBundle(allocator: std.mem.Allocator, exe_path: []const u8) !?[]u8 {
    for (sidecar_dirs) |relative| {
        const resource_dir = try resolveBesideExe(allocator, exe_path, relative) orelse return null;
        defer allocator.free(resource_dir);
        if (try tryLoadBundleFrom(allocator, resource_dir)) |source| return source;
    }
    return null;
}

fn exitIfAppBundleIsMissing(allocator: std.mem.Allocator, init: std.process.Init, exe_path: []const u8) !void {
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer arg_it.deinit();
    const invoked_as = arg_it.next() orelse exe_path;

    const flat_dir = try resolveBesideExe(allocator, exe_path, "resources") orelse return;
    defer allocator.free(flat_dir);
    const has_flat_resources = if (std.Io.Dir.openDirAbsolute(g_io, flat_dir, .{})) |dir| blk: {
        dir.close(g_io);
        break :blk true;
    } else |_| false;

    if (!launch_site.isAppMissingItsBundle(.{
        .exe_path = exe_path,
        .invoked_as = invoked_as,
        .has_args = arg_it.next() != null,
        .has_flat_resources = has_flat_resources,
    })) return;

    std.debug.print("error: {s} has no app bundle to run. Looked for:\n", .{std.fs.path.basename(exe_path)});
    for (sidecar_dirs) |relative| {
        const dir = try resolveBesideExe(allocator, exe_path, relative) orelse continue;
        defer allocator.free(dir);
        std.debug.print("  {s}{c}launcher.bundle.js(.zst)\n", .{ dir, std.fs.path.sep });
    }
    std.debug.print("  a script embedded in the executable\nTo use this file as the `home` command, set HOME_BE_TOOL=1.\n", .{});
    std.process.exit(1);
}

fn tryLoadBundleFrom(allocator: std.mem.Allocator, resource_dir: []const u8) !?[]u8 {
    const zst_path = try std.fs.path.join(allocator, &.{ resource_dir, "launcher.bundle.js.zst" });
    defer allocator.free(zst_path);
    if (std.Io.Dir.openFileAbsolute(g_io, zst_path, .{})) |sidecar| {
        defer sidecar.close(g_io);
        const len = sidecar.length(g_io) catch return error.InvalidSidecarBundle;
        if (len == 0 or len > MAX_STANDALONE_BUNDLE_BYTES) return error.InvalidSidecarBundle;
        const compressed = try allocator.alloc(u8, @intCast(len));
        defer allocator.free(compressed);
        const n = try sidecar.readPositionalAll(g_io, compressed, 0);
        if (n != compressed.len) return error.InvalidSidecarBundle;
        return try decompressZstdBundle(allocator, compressed);
    } else |_| {}

    const raw_path = try std.fs.path.join(allocator, &.{ resource_dir, "launcher.bundle.js" });
    defer allocator.free(raw_path);
    if (std.Io.Dir.openFileAbsolute(g_io, raw_path, .{})) |sidecar| {
        defer sidecar.close(g_io);
        const len = sidecar.length(g_io) catch return error.InvalidSidecarBundle;
        if (len == 0 or len > MAX_STANDALONE_BUNDLE_BYTES) return error.InvalidSidecarBundle;
        const raw = try allocator.alloc(u8, @intCast(len));
        errdefer allocator.free(raw);
        const n = try sidecar.readPositionalAll(g_io, raw, 0);
        if (n != raw.len) return error.InvalidSidecarBundle;
        return raw;
    } else |_| {}

    return null;
}

/// Parse a 20-byte `HOMEAPP1` (raw) / `HOMEAPP2` (gzip) / `HOMEAPP3` (zstd)
/// trailer (`u64 payload_len LE + u32 crc32 LE + 8-byte magic`) appended to
/// a standalone `home` binary.
fn tryLoadHomeAppTrailer(allocator: std.mem.Allocator, file: *std.Io.File, file_len: u64) !?[]u8 {
    if (file_len < HOMEAPP_TRAILER_SIZE) return null;
    var trailer: [HOMEAPP_TRAILER_SIZE]u8 = undefined;
    const trailer_read = file.readPositionalAll(g_io, &trailer, file_len - HOMEAPP_TRAILER_SIZE) catch return null;
    if (trailer_read != HOMEAPP_TRAILER_SIZE) return null;

    const magic = trailer[12..20];
    const mode: enum { raw, gzip, zstd } = if (std.mem.eql(u8, magic, HOMEAPP_MAGIC_ZSTD))
        .zstd
    else if (std.mem.eql(u8, magic, HOMEAPP_MAGIC_GZ))
        .gzip
    else if (std.mem.eql(u8, magic, HOMEAPP_MAGIC_RAW))
        .raw
    else
        return null;

    const payload_len: u64 = std.mem.readInt(u64, trailer[0..8], .little);
    const expected_crc: u32 = std.mem.readInt(u32, trailer[8..12], .little);
    if (payload_len == 0 or payload_len > MAX_STANDALONE_BUNDLE_BYTES or payload_len + HOMEAPP_TRAILER_SIZE > file_len) {
        std.debug.print("home-standalone: invalid {s} payload length\n", .{magic});
        std.process.exit(1);
    }

    const payload = try allocator.alloc(u8, @intCast(payload_len));
    errdefer allocator.free(payload);
    const payload_off = file_len - HOMEAPP_TRAILER_SIZE - payload_len;
    const payload_read = file.readPositionalAll(g_io, payload, payload_off) catch {
        std.debug.print("home-standalone: failed to read {s} payload\n", .{magic});
        std.process.exit(1);
    };
    if (payload_read != payload.len) {
        std.debug.print("home-standalone: truncated {s} payload\n", .{magic});
        std.process.exit(1);
    }

    const actual_crc = std.hash.Crc32.hash(payload);
    if (actual_crc != expected_crc) {
        std.debug.print("home-standalone: {s} CRC32 mismatch\n", .{magic});
        std.process.exit(1);
    }

    switch (mode) {
        .raw => return payload,
        .gzip => {
            defer allocator.free(payload);
            return try decompressGzipBundle(allocator, payload);
        },
        .zstd => {
            defer allocator.free(payload);
            return try decompressZstdBundle(allocator, payload);
        },
    }
}

fn executeStandaloneJs(
    allocator: std.mem.Allocator,
    init: std.process.Init,
    exe_path: []const u8,
    js_source: []const u8,
    wrap_top_level_await: bool,
    profile: RunProfile,
) !bool {
    // Wrap top-level await when requested (HOMESTA1), matching standalone module semantics.
    var wrapped_source: ?[]u8 = null;
    defer if (wrapped_source) |w| allocator.free(w);
    const exec_source: []const u8 = if (wrap_top_level_await and
        (std.mem.indexOf(u8, js_source, "await ") != null or
            std.mem.indexOf(u8, js_source, "await(") != null)) blk: {
        wrapped_source = try std.fmt.allocPrint(
            allocator,
            "(async () => {{\n{s}\n}})().catch((e) => {{ console.error(e); if (typeof process !== 'undefined') process.exitCode = 1; }});\n",
            .{js_source},
        );
        break :blk wrapped_source.?;
    } else js_source;

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    var arg_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer arg_it.deinit();
    const prog0 = arg_it.next() orelse exe_path;
    try argv.append(allocator, prog0);
    try argv.append(allocator, "home:standalone");
    while (arg_it.next()) |a| try argv.append(allocator, a);

    const code = try runSourceImpl(allocator, exec_source, "home:standalone", argv.items, false, false, &.{}, profile);
    if (code != 0) std.process.exit(code);
    return true;
}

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

    if (try tryRunBundledScript(allocator, init, exe_path)) return true;
    try exitIfAppBundleIsMissing(allocator, init, exe_path);
    return false;
}

fn tryRunBundledScript(
    allocator: std.mem.Allocator,
    init: std.process.Init,
    exe_path: []const u8,
) !bool {
    // 1. Packaged app script beside the executable
    if (try tryLoadSidecarBundle(allocator, exe_path)) |sidecar_js| {
        defer allocator.free(sidecar_js);
        return try executeStandaloneJs(allocator, init, exe_path, sidecar_js, false, .packaged_app);
    }

    var file = std.Io.Dir.openFileAbsolute(g_io, exe_path, .{}) catch return false;
    defer file.close(g_io);

    const file_len = file.length(g_io) catch return false;

    // 2. 20-byte `HOMEAPP3` (zstd) / `HOMEAPP2` (gzip) / `HOMEAPP1` (raw) trailer
    if (try tryLoadHomeAppTrailer(allocator, &file, file_len)) |homeapp_js| {
        defer allocator.free(homeapp_js);
        return try executeStandaloneJs(allocator, init, exe_path, homeapp_js, false, .packaged_app);
    }

    // 3. 24-byte `HOMESTA1` trailer (`home build --compile`)
    if (file_len < STANDALONE_TRAILER_SIZE) return false;

    var trailer: [STANDALONE_TRAILER_SIZE]u8 = undefined;
    const trailer_read = file.readPositionalAll(g_io, &trailer, file_len - STANDALONE_TRAILER_SIZE) catch return false;
    if (trailer_read != STANDALONE_TRAILER_SIZE) return false;
    if (!std.mem.eql(u8, trailer[16..24], STANDALONE_TRAILER_MAGIC)) return false;

    const payload_len: u64 = std.mem.readInt(u64, trailer[0..8], .little);
    const flags: u64 = std.mem.readInt(u64, trailer[8..16], .little);
    if (payload_len == 0 or payload_len > file_len - STANDALONE_TRAILER_SIZE) {
        std.debug.print("home-standalone: invalid HOMESTA1 payload length\n", .{});
        std.process.exit(1);
    }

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
    } else if ((flags & STANDALONE_FLAG_PREEMITTED) != 0) blk: {
        break :blk payload;
    } else blk: {
        owned_emitted = try emitTypeScript(allocator, payload, false);
        break :blk owned_emitted.?;
    };

    return try executeStandaloneJs(allocator, init, exe_path, js_source, true, .standalone);
}

fn isHostCompileTargetSupported(target_str: []const u8) bool {
    if (std.mem.eql(u8, target_str, "bun") or
        std.mem.eql(u8, target_str, "node") or
        std.mem.eql(u8, target_str, "home"))
    {
        return true;
    }
    const stripped = if (std.mem.startsWith(u8, target_str, "bun-"))
        target_str["bun-".len..]
    else if (std.mem.startsWith(u8, target_str, "home-"))
        target_str["home-".len..]
    else
        return false;

    const builtin = @import("builtin");
    // Reject explicit musl target unless host ABI is musl
    if (std.mem.indexOf(u8, stripped, "musl") != null and !builtin.abi.isMusl()) {
        return false;
    }

    const host_os_ok = switch (builtin.os.tag) {
        .macos => std.mem.startsWith(u8, stripped, "darwin-") or std.mem.startsWith(u8, stripped, "macos-"),
        .linux => std.mem.startsWith(u8, stripped, "linux-"),
        .windows => std.mem.startsWith(u8, stripped, "windows-") or std.mem.startsWith(u8, stripped, "win32-"),
        else => false,
    };
    if (!host_os_ok) return false;

    const host_arch_ok = switch (builtin.cpu.arch) {
        .aarch64 => std.mem.indexOf(u8, stripped, "arm64") != null or std.mem.indexOf(u8, stripped, "aarch64") != null,
        .x86_64 => std.mem.indexOf(u8, stripped, "x64") != null or std.mem.indexOf(u8, stripped, "x86_64") != null,
        else => false,
    };
    return host_arch_ok;
}

fn sourceMayHaveModuleDependencies(src: []const u8) bool {
    return std.mem.indexOf(u8, src, "import ") != null or
        std.mem.indexOf(u8, src, "import{") != null or
        std.mem.indexOf(u8, src, "import\"") != null or
        std.mem.indexOf(u8, src, "import'") != null or
        std.mem.indexOf(u8, src, "import(") != null or
        std.mem.indexOf(u8, src, "export ") != null or
        std.mem.indexOf(u8, src, "export{") != null or
        std.mem.indexOf(u8, src, "require(") != null;
}

fn appendJsonQuoted(buf: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => try buf.append(allocator, ch),
        }
    }
    try buf.append(allocator, '"');
}

fn runBuildCompileCommand(
    allocator: std.mem.Allocator,
    iterator: *std.process.Args.Iterator,
) !void {
    var compile = false;
    var bytecode = false;
    var minify = false;
    var splitting = false;
    var entrypoints: std.ArrayListUnmanaged([]const u8) = .empty;
    defer entrypoints.deinit(allocator);
    var externals: std.ArrayListUnmanaged([]const u8) = .empty;
    defer externals.deinit(allocator);
    var outfile: ?[]const u8 = null;
    var outdir: ?[]const u8 = null;
    var root_dir: ?[]const u8 = null;
    var target_opt: ?[]const u8 = null;
    var format_opt: ?[]const u8 = null;
    var packages_opt: ?[]const u8 = null;
    var sourcemap_opt: ?[]const u8 = null;
    var entry_naming: ?[]const u8 = null;
    var banner: ?[]const u8 = null;
    var footer: ?[]const u8 = null;

    while (iterator.next()) |arg| {
        if (std.mem.eql(u8, arg, "--compile")) {
            compile = true;
        } else if (std.mem.eql(u8, arg, "--bytecode")) {
            bytecode = true;
        } else if (std.mem.eql(u8, arg, "--minify") or std.mem.eql(u8, arg, "--minify-whitespace") or std.mem.eql(u8, arg, "--minify-syntax") or std.mem.eql(u8, arg, "--minify-identifiers")) {
            minify = true;
        } else if (std.mem.eql(u8, arg, "--splitting")) {
            splitting = true;
        } else if (std.mem.eql(u8, arg, "--outfile") or std.mem.eql(u8, arg, "-o")) {
            outfile = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--outfile=")) {
            outfile = arg["--outfile=".len..];
        } else if (std.mem.eql(u8, arg, "--outdir")) {
            outdir = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--outdir=")) {
            outdir = arg["--outdir=".len..];
        } else if (std.mem.eql(u8, arg, "--root")) {
            root_dir = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--root=")) {
            root_dir = arg["--root=".len..];
        } else if (std.mem.eql(u8, arg, "--target")) {
            target_opt = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            target_opt = arg["--target=".len..];
        } else if (std.mem.eql(u8, arg, "--format")) {
            format_opt = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            format_opt = arg["--format=".len..];
        } else if (std.mem.eql(u8, arg, "--packages")) {
            packages_opt = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--packages=")) {
            packages_opt = arg["--packages=".len..];
        } else if (std.mem.eql(u8, arg, "--external") or std.mem.eql(u8, arg, "-e")) {
            const ext = iterator.next() orelse usage();
            try externals.append(allocator, ext);
        } else if (std.mem.startsWith(u8, arg, "--external=")) {
            try externals.append(allocator, arg["--external=".len..]);
        } else if (std.mem.eql(u8, arg, "--entry-naming")) {
            entry_naming = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--entry-naming=")) {
            entry_naming = arg["--entry-naming=".len..];
        } else if (std.mem.eql(u8, arg, "--sourcemap")) {
            sourcemap_opt = "linked";
        } else if (std.mem.startsWith(u8, arg, "--sourcemap=")) {
            sourcemap_opt = arg["--sourcemap=".len..];
        } else if (std.mem.eql(u8, arg, "--banner")) {
            banner = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--banner=")) {
            banner = arg["--banner=".len..];
        } else if (std.mem.eql(u8, arg, "--footer")) {
            footer = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, arg, "--footer=")) {
            footer = arg["--footer=".len..];
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try entrypoints.append(allocator, arg);
        } else {
            std.debug.print("error: unsupported 'home build' flag '{s}'\n", .{arg});
            std.process.exit(1);
        }
    }

    if (bytecode and !compile) {
        std.debug.print("error: '--bytecode' requires '--compile'\n", .{});
        std.process.exit(1);
    }
    if (entrypoints.items.len == 0) usage();

    if (compile) {
        if (entrypoints.items.len > 1) {
            std.debug.print("error: '--compile' accepts a single entrypoint\n", .{});
            std.process.exit(1);
        }
        if (target_opt) |tgt| {
            if (!isHostCompileTargetSupported(tgt)) {
                std.debug.print("error: cross-compilation target '{s}' is not supported by 'home build --compile' on this host\n", .{tgt});
                std.process.exit(1);
            }
        }
    }

    const entry_path = entrypoints.items[0];
    const raw_source = try std.Io.Dir.cwd().readFileAlloc(g_io, entry_path, allocator, std.Io.Limit.limited(32 * 1024 * 1024));
    defer allocator.free(raw_source);

    // Production JS/TS/JSX bundle emit mode (#438): delegate multi-file / multi-entry
    // builds to `Bun.build(...)` when available, with single-file TS emit fallback.
    if (!compile) {
        const needs_full_bundler = entrypoints.items.len > 1 or
            splitting or
            externals.items.len > 0 or
            packages_opt != null or
            root_dir != null or
            entry_naming != null or
            sourcemap_opt != null or
            format_opt != null or
            sourceMayHaveModuleDependencies(raw_source);

        if (needs_full_bundler) {
            var script: std.ArrayListUnmanaged(u8) = .empty;
            defer script.deinit(allocator);
            try script.appendSlice(allocator, "(async () => { if (typeof Bun.build !== 'function') process.exit(91); const res = await Bun.build({ entrypoints: [");
            for (entrypoints.items, 0..) |ep, i| {
                if (i > 0) try script.append(allocator, ',');
                try appendJsonQuoted(&script, allocator, ep);
            }
            try script.appendSlice(allocator, "]");
            if (outdir) |od| {
                try script.appendSlice(allocator, ", outdir: ");
                try appendJsonQuoted(&script, allocator, od);
            }
            if (root_dir) |rd| {
                try script.appendSlice(allocator, ", root: ");
                try appendJsonQuoted(&script, allocator, rd);
            }
            try script.appendSlice(allocator, ", target: ");
            const js_target = if (target_opt) |t|
                (if (std.mem.eql(u8, t, "node") or std.mem.eql(u8, t, "browser") or std.mem.eql(u8, t, "bun")) t else "bun")
            else
                "bun";
            try appendJsonQuoted(&script, allocator, js_target);
            if (format_opt) |fmt| {
                try script.appendSlice(allocator, ", format: ");
                try appendJsonQuoted(&script, allocator, fmt);
            }
            if (packages_opt) |pk| {
                try script.appendSlice(allocator, ", packages: ");
                try appendJsonQuoted(&script, allocator, pk);
            }
            if (entry_naming) |en| {
                try script.appendSlice(allocator, ", naming: ");
                try appendJsonQuoted(&script, allocator, en);
            }
            if (sourcemap_opt) |sm| {
                try script.appendSlice(allocator, ", sourcemap: ");
                try appendJsonQuoted(&script, allocator, sm);
            }
            if (banner) |b| {
                try script.appendSlice(allocator, ", banner: ");
                try appendJsonQuoted(&script, allocator, b);
            }
            if (footer) |f| {
                try script.appendSlice(allocator, ", footer: ");
                try appendJsonQuoted(&script, allocator, f);
            }
            if (minify) try script.appendSlice(allocator, ", minify: true");
            if (splitting) try script.appendSlice(allocator, ", splitting: true");
            if (externals.items.len > 0) {
                try script.appendSlice(allocator, ", external: [");
                for (externals.items, 0..) |ex, i| {
                    if (i > 0) try script.append(allocator, ',');
                    try appendJsonQuoted(&script, allocator, ex);
                }
                try script.append(allocator, ']');
            }
            try script.appendSlice(allocator, " }); ");
            if (outfile) |of| {
                try script.appendSlice(allocator, "const fs = require('node:fs'), path = require('node:path'); const out = ");
                try appendJsonQuoted(&script, allocator, of);
                try script.appendSlice(allocator, "; fs.mkdirSync(path.dirname(path.resolve(out)), { recursive: true }); fs.writeFileSync(out, await res.outputs[0].text(), 'utf8'); ");
            } else if (outdir == null) {
                try script.appendSlice(allocator, "process.stdout.write(await res.outputs[0].text()); ");
            }
            try script.appendSlice(allocator, "})().catch(e => { console.error(e && e.message ? e.message : e); process.exit(1); });");

            const argv = [_][]const u8{ "home", "home:build-cli" };
            const rc = try runSource(allocator, script.items, "home:build-cli", &argv, false, false, &.{}, true);
            if (rc == 0) return;
            if (rc != 91) std.process.exit(rc);
        }

        const is_tsx = std.mem.endsWith(u8, entry_path, ".tsx") or std.mem.endsWith(u8, entry_path, ".jsx");
        const emitted = try emitTypeScript(allocator, raw_source, is_tsx);
        defer allocator.free(emitted);
        var out_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer out_buf.deinit(allocator);
        if (banner) |b| {
            try out_buf.appendSlice(allocator, b);
            try out_buf.append(allocator, '\n');
        }
        try out_buf.appendSlice(allocator, emitted);
        if (footer) |f| {
            try out_buf.append(allocator, '\n');
            try out_buf.appendSlice(allocator, f);
            try out_buf.append(allocator, '\n');
        }
        var owned_dest: ?[]u8 = null;
        defer if (owned_dest) |d| allocator.free(d);
        const dest_path: []const u8 = if (outfile) |o| o else if (outdir) |od| blk: {
            const stem = std.fs.path.stem(entry_path);
            const joined = try std.fmt.allocPrint(allocator, "{s}/{s}.js", .{ od, stem });
            owned_dest = joined;
            break :blk joined;
        } else {
            try std.Io.File.stdout().writeStreamingAll(g_io, out_buf.items);
            return;
        };
        if (std.fs.path.dirname(dest_path)) |parent| {
            std.Io.Dir.cwd().createDirPath(g_io, parent) catch {};
        }
        try std.Io.Dir.cwd().writeFile(g_io, .{ .sub_path = dest_path, .data = out_buf.items });
        return;
    }

    // For `--compile` on multi-module entrypoints (e.g. `bin/cli.ts` importing `../src/*`),
    // bundle the dependency graph into one self-contained CJS payload via `Bun.build`
    // so the standalone executable runs anywhere without needing source files on disk.
    var bundled_for_compile: ?[]u8 = null;
    defer if (bundled_for_compile) |b| allocator.free(b);
    if (sourceMayHaveModuleDependencies(raw_source)) {
        var rand_bytes: [8]u8 = undefined;
        g_io.random(&rand_bytes);
        const tmp_bundle_path = try std.fmt.allocPrint(
            allocator,
            "/tmp/home-compile-{x}.cjs",
            .{std.mem.readInt(u64, &rand_bytes, .little)},
        );
        defer {
            std.Io.Dir.deleteFileAbsolute(g_io, tmp_bundle_path) catch {};
            allocator.free(tmp_bundle_path);
        }
        var cscript: std.ArrayListUnmanaged(u8) = .empty;
        defer cscript.deinit(allocator);
        try cscript.appendSlice(allocator, "(async () => { if (typeof Bun.build !== 'function') process.exit(91); const res = await Bun.build({ entrypoints: [");
        try appendJsonQuoted(&cscript, allocator, entry_path);
        try cscript.appendSlice(allocator, "], target: 'bun', format: 'cjs'");
        if (minify) try cscript.appendSlice(allocator, ", minify: true");
        if (externals.items.len > 0) {
            try cscript.appendSlice(allocator, ", external: [");
            for (externals.items, 0..) |ex, i| {
                if (i > 0) try cscript.append(allocator, ',');
                try appendJsonQuoted(&cscript, allocator, ex);
            }
            try cscript.append(allocator, ']');
        }
        try cscript.appendSlice(allocator, " }); let txt = await res.outputs[0].text(); if (txt.startsWith('#!')) { const nl = txt.indexOf('\\n'); txt = nl === -1 ? '' : txt.slice(nl + 1); } const prelude = 'var __filename = process.execPath, __dirname = require(\"node:path\").dirname(process.execPath), module = { exports: {} }, exports = module.exports;\\n'; require('node:fs').writeFileSync(");
        try appendJsonQuoted(&cscript, allocator, tmp_bundle_path);
        try cscript.appendSlice(allocator, ", prelude + txt, 'utf8'); })().catch(e => { console.error(e && e.message ? e.message : e); process.exit(1); });");

        const argv = [_][]const u8{ "home", "home:compile-bundle" };
        const rc = try runSource(allocator, cscript.items, "home:compile-bundle", &argv, false, false, &.{}, true);
        if (rc == 0) {
            if (std.Io.Dir.openFileAbsolute(g_io, tmp_bundle_path, .{})) |f_handle| {
                var f = f_handle;
                defer f.close(g_io);
                const flen: usize = @intCast(try f.length(g_io));
                const buf = try allocator.alloc(u8, flen);
                _ = try f.readPositionalAll(g_io, buf, 0);
                bundled_for_compile = buf;
            } else |_| {}
        } else if (rc != 91) {
            std.process.exit(rc);
        }
    }

    var combined: std.ArrayListUnmanaged(u8) = .empty;
    defer combined.deinit(allocator);
    if (banner) |b| {
        try combined.appendSlice(allocator, b);
        try combined.append(allocator, '\n');
    }
    try combined.appendSlice(allocator, bundled_for_compile orelse raw_source);
    if (footer) |f| {
        try combined.append(allocator, '\n');
        try combined.appendSlice(allocator, f);
        try combined.append(allocator, '\n');
    }

    var payload: []u8 = undefined;
    var flags: u64 = 0;
    if (bytecode) {
        const emitted = if (bundled_for_compile != null)
            try allocator.dupe(u8, combined.items)
        else
            try emitTypeScript(allocator, combined.items, false);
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
    } else if (bundled_for_compile != null) {
        payload = try allocator.dupe(u8, combined.items);
        flags = STANDALONE_FLAG_PREEMITTED;
    } else {
        // Pre-emit plain JS/ESM inputs at compile time (skipping transpiler on cold start).
        // Keep .ts/.tsx source un-preemitted unless --bytecode is passed so `--compile --bytecode`
        // preserves its documented AOT-transpile cold-start contract over `--compile`.
        const is_ts = std.mem.endsWith(u8, entry_path, ".ts") or std.mem.endsWith(u8, entry_path, ".tsx");
        if (is_ts) {
            payload = try allocator.dupe(u8, combined.items);
            flags = 0;
        } else {
            payload = try emitTypeScript(allocator, combined.items, false);
            flags = STANDALONE_FLAG_PREEMITTED;
        }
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

fn configureScriptCache(ctx: *tool_runtime.opaques.JSContextRef) void {
    if (comptime !build_options.use_zig_js or is_windows) return;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const directory = tool_runtime.emit_cache.directory(&buffer, "home-js-ast") orelse return;
    _ = tool_runtime.extern_fns.ZJSContextSetScriptCacheDirectory(ctx, directory.ptr);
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
    return runSourceImpl(allocator, source, source_url, argv, print_result, module_completion, conditions, if (test_mode) .command else .reduced);
}

/// Which host APIs and which engine a script gets.
const RunProfile = enum {
    /// `home run-profile`: only the repository tool's pinned builtins.
    reduced,
    /// `home run`, `home eval`, `home test`: everything.
    command,
    /// `home build --compile` output: everything except the compat layer.
    standalone,
    /// A packaged app: as `standalone`, but bytecode only, since JIT pages need
    /// an entitlement that sandboxed and hardened apps do not have.
    packaged_app,

    fn isApp(self: RunProfile) bool {
        return self == .standalone or self == .packaged_app;
    }
};

const ToolZigString = extern struct {
    ptr: [*]const u8,
    len: usize,
};

extern fn JSGlobalObject__setTimeZone(
    global: *tool_runtime.opaques.JSContextRef,
    time_zone: *const ToolZigString,
) callconv(.c) bool;

fn isJsIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn hasEvalModuleSyntax(input: []const u8) bool {
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        const prev_is_ident = i > 0 and isJsIdentChar(input[i - 1]);
        if (prev_is_ident) continue;
        if (std.mem.startsWith(u8, input[i..], "import")) {
            const after = i + "import".len;
            if (after < input.len) {
                const next = input[after];
                if (std.ascii.isWhitespace(next) or next == '{' or next == '*' or next == '\'' or next == '"' or next == '(') {
                    return true;
                }
            }
        } else if (std.mem.startsWith(u8, input[i..], "export")) {
            const after = i + "export".len;
            if (after < input.len) {
                const next = input[after];
                if (std.ascii.isWhitespace(next) or next == '{' or next == '*') {
                    return true;
                }
            }
        } else if (std.mem.startsWith(u8, input[i..], "await")) {
            const after = i + "await".len;
            if (after < input.len) {
                const next = input[after];
                if (std.ascii.isWhitespace(next) or next == '(' or next == '\'' or next == '"' or next == '`' or next == '{' or next == '[' or next == '+' or next == '-' or next == '!' or next == '~') {
                    return true;
                }
            }
        }
    }
    return false;
}

var g_tsconfig_override: ?[]const u8 = null;
var g_test_default_utc: bool = false;
var g_exec_argv: []const []const u8 = &.{};
var g_eval_source: ?[]const u8 = null;

fn runSourceImpl(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_url: []const u8,
    argv: []const []const u8,
    print_result: bool,
    module_completion: bool,
    conditions: []const []const u8,
    profile: RunProfile,
) !u8 {
    const is_app = profile.isApp();
    if (comptime is_windows) return runSourceWindows(allocator, source, source_url, argv, print_result, module_completion, conditions, is_app);
    // A packaged app may be sandboxed or hardened, where JIT pages need an entitlement it lacks.
    var engine = try tool_runtime.Engine.initGarbageCollected(allocator, profile != .packaged_app);
    defer engine.deinit();

    const ctx = engine.currentContext();
    configureScriptCache(ctx);
    if (comptime build_options.use_zig_js) {
        if (g_test_default_utc) {
            const utc_tz: ToolZigString = .{ .ptr = "UTC", .len = 3 };
            _ = JSGlobalObject__setTimeZone(ctx, &utc_tz);
        }
    }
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
    tool_runtime.buffer_native.install(ctx, global);
    tool_runtime.crypto.install(ctx, global);
    tool_runtime.bun_hash.install(ctx, global);
    tool_runtime.source_map.install(ctx, global);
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
    defer tool_runtime.tls.deinit();
    databases.install(global);
    tool_runtime.util_types.install(ctx, global);
    const enable_app_host = profile != .reduced;
    const include_compat = profile == .command;
    if (enable_app_host) tool_runtime.sockets.install(ctx, global);
    if (include_compat) {
        tool_runtime.tls.install(ctx, global);
        if (g_exec_argv.len > 0) {
            const ea_json = try std.json.Stringify.valueAlloc(allocator, g_exec_argv, .{});
            defer allocator.free(ea_json);
            const ea_js = try std.fmt.allocPrint(allocator, "if (globalThis.process) globalThis.process.execArgv = {s};", .{ea_json});
            defer allocator.free(ea_js);
            const set_ea = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, ea_js, "home:tool-exec-argv", 1);
            set_ea.deinit(allocator);
        }
        const enable_test = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, "globalThis.__home_tool_test_mode = true;", "home:tool-test-mode", 1);
        enable_test.deinit(allocator);
    } else if (is_app) {
        const enable_app = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, "globalThis.__home_tool_app_mode = true;", "home:tool-app-mode", 1);
        enable_app.deinit(allocator);
    }
    tool_runtime.builtins.installWithMode(allocator, ctx, is_app, include_compat);
    if (g_eval_source) |eval_src| {
        const eval_json = try std.json.Stringify.valueAlloc(allocator, eval_src, .{});
        defer allocator.free(eval_json);
        const eval_js = try std.fmt.allocPrint(
            allocator,
            "if (globalThis.process) globalThis.process._eval = {s};" ++
            "(() => {{ const libs = ['assert','async_hooks','buffer','child_process','cluster','crypto','dgram','diagnostics_channel','dns','domain','events','fs','http','http2','https','inspector','module','net','os','path','perf_hooks','punycode','querystring','readline','repl','stream','string_decoder','timers','tls','trace_events','tty','url','util','v8','vm','worker_threads','zlib'];" ++
            "for (let i = 0; i < libs.length; i++) {{ const name = libs[i]; if (Object.prototype.hasOwnProperty.call(globalThis, name)) continue;" ++
            "Object.defineProperty(globalThis, name, {{ configurable: true, enumerable: false, get() {{ const m = typeof globalThis.require === 'function' ? globalThis.require(name) : (globalThis.__home_tool_builtins && globalThis.__home_tool_builtins[name]); Object.defineProperty(globalThis, name, {{ value: m, writable: true, enumerable: true, configurable: true }}); return m; }}, set(v) {{ Object.defineProperty(globalThis, name, {{ value: v, writable: true, enumerable: true, configurable: true }}); }} }}); }} }})();",
            .{eval_json},
        );
        defer allocator.free(eval_js);
        const set_eval = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, eval_js, "home:tool-process-eval", 1);
        set_eval.deinit(allocator);
    }
    var app_host: ?tool_runtime.app_host.Host = if (enable_app_host) tool_runtime.app_host.Host.init(allocator, ctx) else null;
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
    tool_runtime.ffi.install(allocator, ctx, global);
    var effective_conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer effective_conditions.deinit(allocator);
    try effective_conditions.appendSlice(allocator, conditions);
    if (include_compat) {
        var has_bun = false;
        for (conditions) |cond| {
            if (std.mem.eql(u8, cond, "bun")) {
                has_bun = true;
                break;
            }
        }
        if (!has_bun) try effective_conditions.append(allocator, "bun");
    }
    tool_runtime.modules.installWithOptions(allocator, ctx, global, effective_conditions.items, g_tsconfig_override);

    const evaluation = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, source, source_url, 1);
    defer evaluation.deinit(allocator);
    if (evaluation.exception) |thrown| {
        if (tool_runtime.extern_fns.JSValueToObject(ctx, uncaught_handler, null)) |uh| {
            const uargs = [_]?*tool_runtime.opaques.JSValue{thrown};
            var uexc: ?*tool_runtime.opaques.JSValue = null;
            _ = tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, uh, null, 1, &uargs, &uexc);
            if (uexc) |handler_err| {
                const msg = try tool_runtime.evaluate.formatExceptionUtf8(allocator, ctx, handler_err);
                defer allocator.free(msg);
                std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, msg });
                return 1;
            }
        } else {
            std.debug.print("home-tool ({s}): {s}\n", .{
                build_options.js_engine,
                evaluation.exception_message orelse "uncaught exception",
            });
            return 1;
        }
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
    if (module_completion and evaluation.exception == null) {
        // JSEvaluateScript performs the backend's microtask checkpoint. Keep
        // the returned private completion closure alive while checking that
        // the entry actually fulfilled (including rejection with undefined).
        const completion = evaluation.value orelse return error.MissingModuleCompletion;
        const function = tool_runtime.extern_fns.JSValueToObject(ctx, completion, null) orelse return error.InvalidModuleCompletion;
        if (!tool_runtime.extern_fns.JSObjectIsFunction(ctx, function)) return error.InvalidModuleCompletion;
        var exception: ?*tool_runtime.opaques.JSValue = null;
        _ = tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, function, null, 0, null, &exception);
        if (exception) |thrown| {
            if (tool_runtime.extern_fns.JSValueToObject(ctx, uncaught_handler, null)) |uh| {
                const uargs = [_]?*tool_runtime.opaques.JSValue{thrown};
                var uexc: ?*tool_runtime.opaques.JSValue = null;
                _ = tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, uh, null, 1, &uargs, &uexc);
                if (uexc) |handler_err| {
                    const message = try tool_runtime.evaluate.formatExceptionUtf8(allocator, ctx, handler_err);
                    defer allocator.free(message);
                    std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, message });
                    return 1;
                }
                const post_uncaught_diag = if (app_host) |*h|
                    try h.runEventLoop(&timers, uncaught_handler)
                else
                    try timers.drain(uncaught_handler);
                if (post_uncaught_diag) |diagnostic| {
                    defer allocator.free(diagnostic);
                    std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, diagnostic });
                    return 1;
                }
            } else {
                const message = try tool_runtime.evaluate.formatExceptionUtf8(allocator, ctx, thrown);
                defer allocator.free(message);
                std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, message });
                return 1;
            }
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
            var printed_via_inspect = false;
            if (tool_runtime.extern_fns.JSValueIsObject(ctx, value)) {
                const fn_name = tool_runtime.extern_fns.JSStringCreateWithUTF8CString("__home_print_inspect");
                defer tool_runtime.extern_fns.JSStringRelease(fn_name);
                const fn_val = tool_runtime.extern_fns.JSObjectGetProperty(ctx, @ptrCast(global), fn_name, null);
                if (fn_val != null and tool_runtime.extern_fns.JSValueIsObject(ctx, fn_val)) {
                    if (tool_runtime.extern_fns.JSValueToObject(ctx, fn_val, null)) |fn_obj| {
                        if (tool_runtime.extern_fns.JSObjectIsFunction(ctx, fn_obj)) {
                            const call_args = [_]?*tool_runtime.opaques.JSValue{value};
                            var call_exc: ?*tool_runtime.opaques.JSValue = null;
                            if (tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, fn_obj, null, 1, &call_args, &call_exc)) |inspected| {
                                if (call_exc == null) {
                                    const rendered = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, inspected);
                                    defer allocator.free(rendered);
                                    const stdout = std.Io.File.stdout();
                                    try stdout.writeStreamingAll(g_io, rendered);
                                    try stdout.writeStreamingAll(g_io, "\n");
                                    printed_via_inspect = true;
                                }
                            }
                        }
                    }
                }
            }
            if (!printed_via_inspect) {
                const rendered = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, value);
                defer allocator.free(rendered);
                const stdout = std.Io.File.stdout();
                try stdout.writeStreamingAll(g_io, rendered);
                try stdout.writeStreamingAll(g_io, "\n");
            }
        }
    }
    var natural_exit = try tool_runtime.process.emitNaturalExit(allocator, ctx);
    defer natural_exit.deinit(allocator);
    if (natural_exit.exception_message) |message| {
        std.debug.print("home-tool ({s}): {s}\n", .{ build_options.js_engine, message });
    }
    return natural_exit.exit_code;
}

/// The Win32 counterpart of `runSourceImpl`: same engine, module loader and
/// exit rules, on the host in `tool_app_host_win.zig`.
fn runSourceWindows(
    allocator: std.mem.Allocator,
    source: []const u8,
    source_url: []const u8,
    argv: []const []const u8,
    print_result: bool,
    module_completion: bool,
    conditions: []const []const u8,
    is_app: bool,
) !u8 {
    var engine = try tool_runtime.Engine.initGarbageCollected(allocator, false);
    defer engine.deinit();
    const ctx = engine.currentContext();
    const global = engine.currentGlobalObject();

    tool_runtime.crypto.install(ctx, global);
    tool_runtime.bun_hash.install(ctx, global);
    tool_runtime.source_map.install(ctx, global);
    tool_runtime.gzip.install(ctx, global);
    tool_runtime.glob.install(ctx, global);
    tool_runtime.markdown.install(ctx, global);
    tool_runtime.yaml.install(allocator, ctx, global);
    tool_runtime.util_types.install(ctx, global);
    var databases = tool_runtime.sqlite.Host.init(allocator, ctx);
    defer databases.deinit();
    databases.install(global);
    const sqlite_factory = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, tool_runtime.sqlite_js_source, "home:tool-sqlite-factory", 1);
    sqlite_factory.deinit(allocator);

    var host = tool_runtime.win_host.Host.init(allocator, ctx);
    defer host.deinit();
    host.install(global, argv);
    const uncaught_handler = host.uncaught_handler orelse return error.MissingUncaughtHandler;

    var effective_conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer effective_conditions.deinit(allocator);
    try effective_conditions.appendSlice(allocator, conditions);
    if (!is_app) try effective_conditions.append(allocator, "bun");
    tool_runtime.modules.installWithOptions(allocator, ctx, global, effective_conditions.items, g_tsconfig_override);

    const evaluation = try tool_runtime.evaluate.evaluateUtf8Detailed(allocator, ctx, source, source_url, 1);
    defer evaluation.deinit(allocator);
    if (evaluation.exception != null) {
        std.debug.print("home: {s}\n", .{evaluation.exception_message orelse "uncaught exception"});
        return 1;
    }
    if (evaluation.value) |value| tool_runtime.extern_fns.JSValueProtect(ctx, value);
    defer if (evaluation.value) |value| tool_runtime.extern_fns.JSValueUnprotect(ctx, value);

    if (try host.runEventLoop()) |diagnostic| {
        defer allocator.free(diagnostic);
        std.debug.print("home: {s}\n", .{diagnostic});
        return 1;
    }
    if (module_completion and evaluation.exception == null) {
        const completion = evaluation.value orelse return error.MissingModuleCompletion;
        const function = tool_runtime.extern_fns.JSValueToObject(ctx, completion, null) orelse return error.InvalidModuleCompletion;
        if (!tool_runtime.extern_fns.JSObjectIsFunction(ctx, function)) return error.InvalidModuleCompletion;
        var exception: ?*tool_runtime.opaques.JSValue = null;
        _ = tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, function, null, 0, null, &exception);
        if (exception) |thrown| {
            const message = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, thrown);
            defer allocator.free(message);
            std.debug.print("home: {s}\n", .{message});
            return 1;
        }
    }
    if (try tool_runtime.rejections.checkpoint(allocator, ctx, uncaught_handler)) |diagnostic| {
        defer allocator.free(diagnostic);
        std.debug.print("home: {s}\n", .{diagnostic});
        return 1;
    }
    if (print_result) {
        if (evaluation.value) |value| {
            var printed_via_inspect = false;
            if (tool_runtime.extern_fns.JSValueIsObject(ctx, value)) {
                const fn_name = tool_runtime.extern_fns.JSStringCreateWithUTF8CString("__home_print_inspect");
                defer tool_runtime.extern_fns.JSStringRelease(fn_name);
                const fn_val = tool_runtime.extern_fns.JSObjectGetProperty(ctx, @ptrCast(global), fn_name, null);
                if (fn_val != null and tool_runtime.extern_fns.JSValueIsObject(ctx, fn_val)) {
                    if (tool_runtime.extern_fns.JSValueToObject(ctx, fn_val, null)) |fn_obj| {
                        if (tool_runtime.extern_fns.JSObjectIsFunction(ctx, fn_obj)) {
                            const call_args = [_]?*tool_runtime.opaques.JSValue{value};
                            var call_exc: ?*tool_runtime.opaques.JSValue = null;
                            if (tool_runtime.extern_fns.JSObjectCallAsFunction(ctx, fn_obj, null, 1, &call_args, &call_exc)) |inspected| {
                                if (call_exc == null) {
                                    const rendered = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, inspected);
                                    defer allocator.free(rendered);
                                    const stdout = std.Io.File.stdout();
                                    try stdout.writeStreamingAll(g_io, rendered);
                                    try stdout.writeStreamingAll(g_io, "\n");
                                    printed_via_inspect = true;
                                }
                            }
                        }
                    }
                }
            }
            if (!printed_via_inspect) {
                const rendered = try tool_runtime.evaluate.valueToUtf8(allocator, ctx, value);
                defer allocator.free(rendered);
                const stdout = std.Io.File.stdout();
                try stdout.writeStreamingAll(g_io, rendered);
                try stdout.writeStreamingAll(g_io, "\n");
            }
        }
    }
    return host.naturalExit();
}

fn raiseNofileLimit() void {
    if (comptime is_windows) return;
    const lim = std.posix.getrlimit(.NOFILE) catch return;
    const max_cap: @TypeOf(lim.cur) = if (@import("builtin").os.tag == .macos) 10240 else (1 << 20);
    const target: @TypeOf(lim.cur) = @min(lim.max, max_cap);
    if (lim.cur != target) {
        std.posix.setrlimit(.NOFILE, .{ .cur = target, .max = lim.max }) catch {};
    }
}

fn appendResolvedPreloadsJson(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    cwd: []const u8,
    preloads: []const []const u8,
) !void {
    try buf.append(allocator, '[');
    for (preloads, 0..) |pre, idx| {
        if (idx > 0) try buf.append(allocator, ',');
        var owned_pre: ?[]u8 = null;
        defer if (owned_pre) |p| allocator.free(p);
        const resolved_pre: []const u8 = if (std.mem.startsWith(u8, pre, ".") or std.mem.startsWith(u8, pre, "/")) blk: {
            const rp = try std.fs.path.resolve(allocator, &.{ cwd, pre });
            owned_pre = rp;
            break :blk rp;
        } else blk: {
            const candidate = try std.fs.path.resolve(allocator, &.{ cwd, pre });
            if (std.Io.Dir.cwd().access(g_io, candidate, .{})) |_| {
                owned_pre = candidate;
                break :blk candidate;
            } else |_| {
                allocator.free(candidate);
                break :blk pre;
            }
        };
        try buf.append(allocator, '"');
        for (resolved_pre) |ch| {
            if (ch == '"' or ch == '\\') try buf.append(allocator, '\\');
            try buf.append(allocator, ch);
        }
        try buf.append(allocator, '"');
    }
    try buf.append(allocator, ']');
}

fn buildPreloadedEntryDriver(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    preloads: []const []const u8,
    start_entry_expr: []const u8,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, "(() => {\n  const preloads = ");
    try appendResolvedPreloadsJson(allocator, &buf, cwd, preloads);
    try buf.appendSlice(allocator,
        \\;
        \\  let settled = false;
        \\  let failure = undefined;
        \\  let hasFailure = false;
        \\  let check = null;
        \\  const startEntry = () => {
        \\    check = 
    );
    try buf.appendSlice(allocator, start_entry_expr);
    try buf.appendSlice(allocator,
        \\;
        \\    return Promise.resolve(check && check.promise).then(() => {
        \\      if (typeof check === 'function') check();
        \\    });
        \\  };
        \\  let ready;
        \\  try {
        \\    let chain = null;
        \\    for (let i = 0; i < preloads.length; i++) {
        \\      const spec = preloads[i];
        \\      if (chain) {
        \\        chain = chain.then(() => {
        \\          const pc = Home.startModule(spec);
        \\          return Promise.resolve(pc && pc.promise).then(() => {
        \\            if (typeof pc === 'function') pc();
        \\          });
        \\        });
        \\      } else {
        \\        const pc = Home.startModule(spec);
        \\        if (pc && pc.promise) {
        \\          chain = Promise.resolve(pc.promise).then(() => {
        \\            if (typeof pc === 'function') pc();
        \\          });
        \\        } else if (typeof pc === 'function') {
        \\          pc();
        \\        }
        \\      }
        \\    }
        \\    ready = chain ? chain.then(startEntry) : startEntry();
        \\  } catch (syncErr) {
        \\    ready = Promise.reject(syncErr);
        \\  }
        \\  ready.then(() => {
        \\    settled = true;
        \\  }, err => {
        \\    settled = true;
        \\    hasFailure = true;
        \\    failure = err;
        \\  });
        \\  return () => {
        \\    if (hasFailure) throw failure;
        \\    if (!settled) {
        \\      if (typeof check === 'function') check();
        \\      throw new Error('Preloaded entry did not settle before exit');
        \\    }
        \\  };
        \\})();
    );
    return try buf.toOwnedSlice(allocator);
}

fn isTestFileBasename(base: []const u8) bool {
    return std.mem.endsWith(u8, base, ".test.ts") or
        std.mem.endsWith(u8, base, ".test.tsx") or
        std.mem.endsWith(u8, base, ".test.js") or
        std.mem.endsWith(u8, base, ".test.jsx") or
        std.mem.endsWith(u8, base, ".test.mts") or
        std.mem.endsWith(u8, base, ".test.mjs") or
        std.mem.endsWith(u8, base, ".test.cts") or
        std.mem.endsWith(u8, base, ".test.cjs") or
        std.mem.endsWith(u8, base, ".spec.ts") or
        std.mem.endsWith(u8, base, ".spec.tsx") or
        std.mem.endsWith(u8, base, ".spec.js") or
        std.mem.endsWith(u8, base, ".spec.jsx") or
        std.mem.endsWith(u8, base, ".spec.mts") or
        std.mem.endsWith(u8, base, ".spec.mjs") or
        std.mem.endsWith(u8, base, ".spec.cts") or
        std.mem.endsWith(u8, base, ".spec.cjs");
}

fn discoverTestFilesInDir(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    out: *std.ArrayListUnmanaged([]u8),
) !void {
    var dir = std.Io.Dir.cwd().openDir(g_io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(g_io);
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(g_io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.path, "node_modules") != null or std.mem.indexOf(u8, entry.path, ".git") != null) continue;
        if (isTestFileBasename(entry.basename)) {
            const full = try std.fs.path.join(allocator, &.{ dir_path, entry.path });
            try out.append(allocator, full);
        }
    }
}

fn containsPathCaseInsensitive(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle.len;
    while (i <= limit) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            const hc = if (haystack[i + j] == '\\') '/' else std.ascii.toLower(haystack[i + j]);
            const nc = if (needle[j] == '\\') '/' else std.ascii.toLower(needle[j]);
            if (hc != nc) break;
        }
        if (j == needle.len) return true;
    }
    return false;
}

fn matchesTestPathFilter(cwd: []const u8, file_path: []const u8, raw_filter: []const u8) bool {
    var filter = raw_filter;
    while (std.mem.startsWith(u8, filter, "./") or std.mem.startsWith(u8, filter, ".\\")) {
        filter = filter[2..];
    }
    if (filter.len == 0) return true;
    var rel = file_path;
    if (std.mem.startsWith(u8, file_path, cwd)) {
        rel = file_path[cwd.len..];
        if (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) rel = rel[1..];
    }
    return containsPathCaseInsensitive(rel, filter) or containsPathCaseInsensitive(file_path, filter);
}

fn spawnIsolatedTestFile(
    allocator: std.mem.Allocator,
    exe_path: []const u8,
    env_map: *const std.process.Environ.Map,
    conditions: []const []const u8,
    exec_argv: []const []const u8,
    tsconfig_override: ?[]const u8,
    bail: bool,
    only_failures: bool,
    run_todo: bool,
    pass_with_no_tests: bool,
    test_no_env_file: bool,
    env_files: []const []const u8,
    no_config: bool,
    config_path: ?[]const u8,
    timeout_ms: u64,
    rerun_each: u32,
    name_pattern: ?[]const u8,
    reporter: ?[]const u8,
    reporter_outfile: ?[]const u8,
    outcome_file: ?[]const u8,
    preloads: []const []const u8,
    entry_path: []const u8,
) !u8 {
    var child_argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer child_argv.deinit(allocator);

    try child_argv.append(allocator, exe_path);
    for (conditions) |cond| {
        try child_argv.append(allocator, "--conditions");
        try child_argv.append(allocator, cond);
    }
    if (tsconfig_override) |ts| {
        try child_argv.append(allocator, "--tsconfig-override");
        try child_argv.append(allocator, ts);
    }
    var ea_idx: usize = 0;
    while (ea_idx < exec_argv.len) : (ea_idx += 1) {
        const ea = exec_argv[ea_idx];
        if (std.mem.eql(u8, ea, "--env-file")) {
            ea_idx += 1;
            continue;
        }
        if (std.mem.startsWith(u8, ea, "--env-file=")) continue;
        try child_argv.append(allocator, ea);
    }
    try child_argv.append(allocator, "test");
    if (bail) try child_argv.append(allocator, "--bail");
    if (only_failures) try child_argv.append(allocator, "--only-failures");
    if (run_todo) try child_argv.append(allocator, "--todo");
    if (pass_with_no_tests) try child_argv.append(allocator, "--pass-with-no-tests");
    if (test_no_env_file) try child_argv.append(allocator, "--no-env-file");
    for (env_files) |ef| {
        try child_argv.append(allocator, "--env-file");
        try child_argv.append(allocator, ef);
    }
    if (no_config) try child_argv.append(allocator, "--no-config");
    if (config_path) |cp| {
        try child_argv.append(allocator, "--config");
        try child_argv.append(allocator, cp);
    }
    var timeout_buf: [32]u8 = undefined;
    if (timeout_ms > 0) {
        try child_argv.append(allocator, "--timeout");
        try child_argv.append(allocator, try std.fmt.bufPrint(&timeout_buf, "{d}", .{timeout_ms}));
    }
    var rerun_buf: [16]u8 = undefined;
    if (rerun_each > 1) {
        try child_argv.append(allocator, "--rerun-each");
        try child_argv.append(allocator, try std.fmt.bufPrint(&rerun_buf, "{d}", .{rerun_each}));
    }
    if (name_pattern) |np| {
        try child_argv.append(allocator, "--test-name-pattern");
        try child_argv.append(allocator, np);
    }
    if (reporter) |rep| {
        try child_argv.append(allocator, "--reporter");
        try child_argv.append(allocator, rep);
    }
    if (reporter_outfile) |ro| {
        try child_argv.append(allocator, "--reporter-outfile");
        try child_argv.append(allocator, ro);
    }
    if (outcome_file) |of| {
        try child_argv.append(allocator, "--outcome-file");
        try child_argv.append(allocator, of);
    }
    for (preloads) |pre| {
        try child_argv.append(allocator, "--preload");
        try child_argv.append(allocator, pre);
    }
    try child_argv.append(allocator, entry_path);

    // The global single-threaded Io singleton has no process-spawn arena and
    // reports OutOfMemory from spawnPosix; use a scoped Threaded instance.
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const spawn_io = threaded.io();

    var child = if (comptime @hasField(std.process.SpawnOptions, "exe"))
        try std.process.spawn(spawn_io, .{
            .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe_path } },
            .argv = child_argv.items,
            .cwd = .inherit,
            .environ_map = env_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        })
    else
        try std.process.spawn(spawn_io, .{
            .argv = child_argv.items,
            .cwd = .inherit,
            .environ_map = env_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        });
    const term = try child.wait(spawn_io);
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

pub fn runUnifiedCli(init: std.process.Init) !void {
    raiseNofileLimit();
    const allocator = std.heap.smp_allocator;
    if (try tryRunEmbeddedStandalone(allocator, init)) return;
    var iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer iterator.deinit();
    const argv0 = iterator.next() orelse "home";
    const prog_base = std.fs.path.basename(argv0);
    const invoked_as_bunx = std.mem.eql(u8, prog_base, "bunx") or std.mem.eql(u8, prog_base, "bunx.exe") or
        std.mem.eql(u8, prog_base, "homex") or std.mem.eql(u8, prog_base, "homex.exe");
    var conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    defer conditions.deinit(allocator);
    var env_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer env_files.deinit(allocator);
    var top_preloads: std.ArrayListUnmanaged([]const u8) = .empty;
    defer top_preloads.deinit(allocator);
    // `--preload` is Bun's flag and may name an ES module with top-level await,
    // so its entry waits for it. Node's `-r`/`--require` stays synchronous.
    var top_preload_flag = false;
    var exec_argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer exec_argv.deinit(allocator);
    defer g_exec_argv = &.{};
    var top_no_env_file = false;
    var top_use_bun = false;
    var top_silent = false;
    var top_if_present = false;
    var top_cwd_override: ?[]const u8 = null;
    var check_cli: RunCheckCliOverrides = .{};
    var top_no_config = false;
    var top_config_path: ?[]const u8 = null;
    var interactive_mode = false;
    var implicit_stdin = false;
    if (invoked_as_bunx) {
        var bx_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer bx_argv.deinit(allocator);
        try bx_argv.appendSlice(allocator, &.{ "home", "x", "bunx" });
        while (iterator.next()) |a| try bx_argv.append(allocator, a);
        const code = try runSource(allocator, tool_scripts.package_script_driver_js, "home:bunx", bx_argv.items, false, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }
    var command = iterator.next() orelse blk: {
        if (!is_windows and std.c.isatty(0) == 0) {
            implicit_stdin = true;
            break :blk "-";
        }
        usage();
    };
    while (true) {
        if (std.mem.eql(u8, command, "--conditions")) {
            try conditions.append(allocator, iterator.next() orelse usage());
        } else if (std.mem.startsWith(u8, command, "--conditions=")) {
            try conditions.append(allocator, command["--conditions=".len..]);
        } else if (std.mem.eql(u8, command, "--env-file")) {
            const ef = iterator.next() orelse usage();
            try env_files.append(allocator, ef);
            try exec_argv.append(allocator, command);
            try exec_argv.append(allocator, ef);
        } else if (std.mem.startsWith(u8, command, "--env-file=")) {
            try env_files.append(allocator, command["--env-file=".len..]);
            try exec_argv.append(allocator, command);
        } else if (std.mem.eql(u8, command, "--no-env-file")) {
            top_no_env_file = true;
        } else if (std.mem.eql(u8, command, "--bun") or std.mem.eql(u8, command, "-b")) {
            top_use_bun = true;
            try exec_argv.append(allocator, command);
        } else if (std.mem.eql(u8, command, "--silent")) {
            top_silent = true;
        } else if (std.mem.eql(u8, command, "--if-present")) {
            top_if_present = true;
        } else if (std.mem.eql(u8, command, "--cwd")) {
            top_cwd_override = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, command, "--cwd=")) {
            top_cwd_override = command["--cwd=".len..];
        } else if (std.mem.eql(u8, command, "--no-config")) {
            top_no_config = true;
        } else if (std.mem.eql(u8, command, "-c") or std.mem.eql(u8, command, "--config")) {
            top_config_path = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, command, "--config=")) {
            top_config_path = command["--config=".len..];
        } else if (parseCheckFlag(command, &check_cli)) {
            // Handled via check_cli.
        } else if (std.mem.eql(u8, command, "--tsconfig-override")) {
            g_tsconfig_override = iterator.next() orelse usage();
        } else if (std.mem.startsWith(u8, command, "--tsconfig-override=")) {
            g_tsconfig_override = command["--tsconfig-override=".len..];
        } else if (std.mem.eql(u8, command, "-i") or std.mem.eql(u8, command, "--interactive")) {
            interactive_mode = true;
            try exec_argv.append(allocator, command);
        } else if (std.mem.eql(u8, command, "--preload")) {
            const preload = iterator.next() orelse usage();
            top_preload_flag = true;
            try top_preloads.append(allocator, preload);
            try exec_argv.append(allocator, command);
            try exec_argv.append(allocator, preload);
        } else if (std.mem.startsWith(u8, command, "--preload=")) {
            const preload = command["--preload=".len..];
            if (preload.len > 0) {
                top_preload_flag = true;
                try top_preloads.append(allocator, preload);
                try exec_argv.append(allocator, command);
            }
        } else if (std.mem.startsWith(u8, command, "-r=")) {
            const preload = command["-r=".len..];
            if (preload.len > 0) {
                try top_preloads.append(allocator, preload);
                try exec_argv.append(allocator, command);
            }
        } else if (std.mem.eql(u8, command, "-r") or std.mem.eql(u8, command, "--require")) {
            const preload = iterator.next() orelse usage();
            try top_preloads.append(allocator, preload);
            try exec_argv.append(allocator, command);
            try exec_argv.append(allocator, preload);
        } else if (std.mem.startsWith(u8, command, "--require=")) {
            const preload = command["--require=".len..];
            try top_preloads.append(allocator, preload);
            try exec_argv.append(allocator, command);
        } else if (std.mem.eql(u8, command, "--smol") or
            std.mem.eql(u8, command, "--no-warnings") or
            std.mem.eql(u8, command, "--expose-gc") or
            std.mem.eql(u8, command, "--expose_gc") or
            std.mem.eql(u8, command, "--expose-internals") or
            std.mem.eql(u8, command, "--no-deprecation") or
            std.mem.eql(u8, command, "--throw-deprecation") or
            std.mem.eql(u8, command, "--pending-deprecation") or
            std.mem.eql(u8, command, "--trace-warnings") or
            std.mem.eql(u8, command, "--trace-deprecation") or
            std.mem.eql(u8, command, "--zero-fill-buffers") or
            std.mem.eql(u8, command, "--enable-source-maps") or
            std.mem.eql(u8, command, "--preserve-symlinks") or
            std.mem.eql(u8, command, "--preserve-symlinks-main") or
            std.mem.eql(u8, command, "--use-system-ca") or
            std.mem.eql(u8, command, "--no-use-system-ca") or
            std.mem.eql(u8, command, "--use-openssl-ca") or
            std.mem.eql(u8, command, "--no-use-openssl-ca") or
            std.mem.eql(u8, command, "--use-bundled-ca") or
            std.mem.eql(u8, command, "--no-use-bundled-ca") or
            std.mem.eql(u8, command, "--use-env-proxy") or
            std.mem.eql(u8, command, "--js-source-phase-imports") or
            std.mem.eql(u8, command, "--enable-sharedarraybuffer-per-context") or
            std.mem.startsWith(u8, command, "--title=") or
            std.mem.startsWith(u8, command, "--no-warnings=") or
            std.mem.eql(u8, command, "--permission") or
            std.mem.eql(u8, command, "--no-addons") or
            std.mem.eql(u8, command, "--disallow-code-generation-from-strings") or
            std.mem.eql(u8, command, "--frozen-intrinsics") or
            std.mem.eql(u8, command, "--abort-on-uncaught-exception") or
            std.mem.eql(u8, command, "--no-global-search-paths") or
            std.mem.eql(u8, command, "--no-node-snapshot") or
            std.mem.eql(u8, command, "--predictable-gc-schedule") or
            std.mem.eql(u8, command, "--debug-arraybuffer-allocations") or
            std.mem.eql(u8, command, "--test") or
            std.mem.eql(u8, command, "--test-only") or
            std.mem.startsWith(u8, command, "--test-name-pattern") or
            std.mem.startsWith(u8, command, "--test-reporter") or
            std.mem.eql(u8, command, "--test-force-exit") or
            std.mem.startsWith(u8, command, "--experimental-") or
            std.mem.startsWith(u8, command, "--no-experimental-") or
            std.mem.startsWith(u8, command, "--harmony-") or
            std.mem.startsWith(u8, command, "--max-old-space-size") or
            std.mem.startsWith(u8, command, "--stack-size") or
            std.mem.startsWith(u8, command, "--max-http-header-size") or
            std.mem.startsWith(u8, command, "--dns-result-order") or
            std.mem.startsWith(u8, command, "--unhandled-rejections") or
            std.mem.startsWith(u8, command, "--tls-min-v1.") or
            std.mem.startsWith(u8, command, "--tls-max-v1.") or
            std.mem.startsWith(u8, command, "--tls-cipher-list") or
            std.mem.startsWith(u8, command, "--tls-keylog") or
            std.mem.startsWith(u8, command, "--allow-") or
            std.mem.startsWith(u8, command, "--disable-proto") or
            std.mem.startsWith(u8, command, "--input-type") or
            std.mem.startsWith(u8, command, "--v8-pool-size") or
            std.mem.eql(u8, command, "--no-network-family-autoselection") or
            std.mem.eql(u8, command, "--network-family-autoselection") or
            std.mem.startsWith(u8, command, "--network-family-autoselection-attempt-timeout"))
        {
            if (std.mem.startsWith(u8, command, "--unhandled-rejections=")) {
                const val = command["--unhandled-rejections=".len..];
                if (!std.mem.eql(u8, val, "strict") and
                    !std.mem.eql(u8, val, "throw") and
                    !std.mem.eql(u8, val, "warn") and
                    !std.mem.eql(u8, val, "none") and
                    !std.mem.eql(u8, val, "warn-with-error-code"))
                {
                    const stderr = std.Io.File.stderr();
                    var err_buf: [256]u8 = undefined;
                    const err_msg = std.fmt.bufPrint(&err_buf, "Invalid value for --unhandled-rejections: \"{s}\". Must be one of \"strict\", \"throw\", \"warn\", \"none\", \"warn-with-error-code\"\n", .{val}) catch "Invalid value for --unhandled-rejections\n";
                    stderr.writeStreamingAll(g_io, err_msg) catch {};
                    std.process.exit(9);
                }
            }
            try exec_argv.append(allocator, command);
        } else break;
        if (iterator.next()) |next_cmd| {
            command = next_cmd;
        } else if (interactive_mode) {
            command = "--interactive";
            break;
        } else if (!is_windows and std.c.isatty(0) == 0) {
            implicit_stdin = true;
            command = "-";
            break;
        } else {
            usage();
        }
    }
    g_exec_argv = exec_argv.items;

    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-v")) {
        const stdout = std.Io.File.stdout();
        try stdout.writeStreamingAll(g_io, "1.2.0\n");
        return;
    }

    if (std.mem.eql(u8, command, "eval") or std.mem.eql(u8, command, "-e") or std.mem.eql(u8, command, "--eval") or std.mem.eql(u8, command, "-p") or std.mem.eql(u8, command, "--print")) {
        const is_explicit_eval = std.mem.eql(u8, command, "eval");
        const print_flag_cmd = std.mem.eql(u8, command, "-p") or std.mem.eql(u8, command, "--print");
        const input = iterator.next() orelse usage();
        g_eval_source = input;
        defer g_eval_source = null;
        var eval_extra_args: std.ArrayListUnmanaged([]const u8) = .empty;
        defer eval_extra_args.deinit(allocator);
        var should_print = print_flag_cmd;
        if (is_explicit_eval) {
            const flag = iterator.next();
            if (flag != null and !std.mem.eql(u8, flag.?, "--print")) usage();
            should_print = should_print or (flag != null and std.mem.eql(u8, flag.?, "--print"));
        } else {
            while (iterator.next()) |arg| {
                if (std.mem.eql(u8, arg, "--print") and eval_extra_args.items.len == 0) {
                    should_print = true;
                } else {
                    try eval_extra_args.append(allocator, arg);
                }
            }
        }
        var eval_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer eval_argv.deinit(allocator);
        const has_worker_id = std.c.getenv("HOME_WORKER_THREAD_ID") != null;
        if (has_worker_id) {
            try eval_argv.appendSlice(allocator, &.{ argv0, "[worker eval]" });
        } else {
            try eval_argv.append(allocator, argv0);
        }
        try eval_argv.appendSlice(allocator, eval_extra_args.items);
        const eval_cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(eval_cwd);
        try tool_dotenv.loadAndApply(allocator, eval_cwd, .{
            .env_files = env_files.items,
            .no_env_file = top_no_env_file,
            .no_config = top_no_config,
            .config_path = top_config_path,
        });
        const uses_module_eval = !should_print and (hasEvalModuleSyntax(input) or top_preload_flag);
        if (uses_module_eval) {
            const virtual_path = try std.fs.path.join(allocator, &.{ eval_cwd, "[eval].ts" });
            defer allocator.free(virtual_path);
            const src_json = try std.json.Stringify.valueAlloc(allocator, input, .{});
            defer allocator.free(src_json);
            const path_json = try std.json.Stringify.valueAlloc(allocator, virtual_path, .{});
            defer allocator.free(path_json);
            const eval_call = try std.fmt.allocPrint(allocator, "Home.evalModule({s}, {s})", .{ src_json, path_json });
            defer allocator.free(eval_call);
            const driver = if (top_preloads.items.len > 0)
                try buildPreloadedEntryDriver(allocator, eval_cwd, top_preloads.items, eval_call)
            else
                try std.fmt.allocPrint(allocator, "{s};\n", .{eval_call});
            defer allocator.free(driver);
            const code = try runSource(allocator, driver, "home:tool-eval", eval_argv.items, false, true, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }
        const emitted = try emitTypeScript(allocator, input, false);
        defer allocator.free(emitted);
        const needs_top_level_await = !is_explicit_eval and !should_print and
            (std.mem.indexOf(u8, emitted, "await ") != null or
            std.mem.indexOf(u8, emitted, "await(") != null or
            std.mem.indexOf(u8, emitted, "await\n") != null);
        const eval_prelude =
            "for (const _m of ['assert','async_hooks','buffer','child_process','cluster','constants','crypto','dgram','diagnostics_channel','dns','domain','events','fs','http','http2','https','inspector','module','net','os','path','perf_hooks','punycode','querystring','readline','repl','stream','string_decoder','timers','tls','tty','url','util','v8','vm','wasi','worker_threads','zlib']) {" ++
            " if (!(_m in globalThis)) Object.defineProperty(globalThis, _m, { configurable: true, enumerable: false, get() { const v = require('node:' + _m); Object.defineProperty(globalThis, _m, { value: v, writable: true, configurable: true, enumerable: false }); return v; } });" ++
            " }\n";
        var preload_prefix: std.ArrayList(u8) = .empty;
        defer preload_prefix.deinit(allocator);
        if (top_preloads.items.len > 0) {
            try preload_prefix.appendSlice(allocator, "for (const __pre of ");
            try appendResolvedPreloadsJson(allocator, &preload_prefix, eval_cwd, top_preloads.items);
            try preload_prefix.appendSlice(allocator, ") { const __pc = Home.startModule(__pre); if (typeof __pc === 'function') __pc(); }\n");
        }
        var wrapped_eval: ?[]u8 = null;
        defer if (wrapped_eval) |w| allocator.free(w);
        const eval_source = if (needs_top_level_await) blk: {
            wrapped_eval = try std.fmt.allocPrint(
                allocator,
                "{s}{s}(async () => {{\n{s}\n}})().catch((e) => {{ console.error(e); if (typeof process !== 'undefined') process.exitCode = 1; }});\n",
                .{ eval_prelude, preload_prefix.items, emitted },
            );
            break :blk wrapped_eval.?;
        } else if (!is_explicit_eval or preload_prefix.items.len > 0) blk: {
            const prelude: []const u8 = if (is_explicit_eval) "" else eval_prelude;
            wrapped_eval = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prelude, preload_prefix.items, emitted });
            break :blk wrapped_eval.?;
        } else emitted;
        const code = try runSource(allocator, eval_source, "home:tool-eval", eval_argv.items, should_print, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "-")) {
        var stdin_buf: std.ArrayListUnmanaged(u8) = .empty;
        defer stdin_buf.deinit(allocator);
        if (!is_windows) {
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = std.c.read(0, &chunk, chunk.len);
                if (n <= 0) break;
                try stdin_buf.appendSlice(allocator, chunk[0..@intCast(n)]);
            }
        }
        if (implicit_stdin and stdin_buf.items.len == 0 and top_preloads.items.len == 0) {
            return;
        }
        var stdin_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer stdin_argv.deinit(allocator);
        if (implicit_stdin) {
            try stdin_argv.append(allocator, argv0);
        } else {
            try stdin_argv.appendSlice(allocator, &.{ argv0, "-" });
        }
        while (iterator.next()) |a| try stdin_argv.append(allocator, a);
        const emitted_stdin = try emitTypeScript(allocator, stdin_buf.items, false);
        defer allocator.free(emitted_stdin);
        const code = try runSource(allocator, emitted_stdin, "[stdin]", stdin_argv.items, false, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (interactive_mode or std.mem.eql(u8, command, "-i") or std.mem.eql(u8, command, "--interactive")) {
        if (comptime !is_windows) {
            const flags = std.c.fcntl(0, std.c.F.GETFL, @as(c_int, 0));
            if (flags >= 0) {
                const nonblock_bit: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
                _ = std.c.fcntl(0, std.c.F.SETFL, flags | nonblock_bit);
            }
        }
        const repl_driver_js =
            \\const repl = require('node:repl');
            \\const r = repl.start({ input: process.stdin, output: process.stdout, terminal: false, useGlobal: true });
            \\r.on('exit', () => process.exit(process.exitCode || 0));
        ;
        var repl_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer repl_argv.deinit(allocator);
        try repl_argv.append(allocator, argv0);
        const code = try runSource(allocator, repl_driver_js, "home:repl", repl_argv.items, false, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "x") or std.mem.eql(u8, command, "exec")) {
        var bx_argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer bx_argv.deinit(allocator);
        try bx_argv.appendSlice(allocator, &.{ "home", "x", "bunx" });
        if (top_use_bun) try bx_argv.append(allocator, "--bun");
        if (top_silent) try bx_argv.append(allocator, "--silent");
        if (top_cwd_override) |d| {
            try bx_argv.append(allocator, "--cwd");
            try bx_argv.append(allocator, d);
        }
        while (iterator.next()) |a| try bx_argv.append(allocator, a);
        const code = try runSource(allocator, tool_scripts.package_script_driver_js, "home:bunx", bx_argv.items, false, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "build")) {
        try runBuildCompileCommand(allocator, &iterator);
        return;
    }

    // Native dependency audit by resolved (name, version) package ID (#720, #721)
    if (std.mem.eql(u8, command, "audit")) {
        var argv_list: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv_list.deinit(allocator);
        try argv_list.append(allocator, "home");
        try argv_list.append(allocator, "audit");
        while (iterator.next()) |arg| try argv_list.append(allocator, arg);

        const audit_driver_js =
            \\(async () => {
            \\  const fs = require('node:fs');
            \\  const path = require('node:path');
            \\  const zlib = require('node:zlib');
            \\  const argv = process.argv.slice(2);
            \\  let prodOnly = false;
            \\  let jsonOut = false;
            \\  let auditLevel = null;
            \\  let registry = process.env.NPM_CONFIG_REGISTRY || 'https://registry.npmjs.org';
            \\  const ignoreIds = new Set();
            \\  for (let i = 0; i < argv.length; i++) {
            \\    const a = argv[i];
            \\    if (a === '--prod' || a === '--production') prodOnly = true;
            \\    else if (a === '--json') jsonOut = true;
            \\    else if (a === '--audit-level' && i + 1 < argv.length) auditLevel = argv[++i];
            \\    else if (a.startsWith('--audit-level=')) auditLevel = a.slice('--audit-level='.length);
            \\    else if (a === '--ignore' && i + 1 < argv.length) ignoreIds.add(String(argv[++i]));
            \\    else if (a.startsWith('--ignore=')) ignoreIds.add(a.slice('--ignore='.length));
            \\    else if (a === '--registry' && i + 1 < argv.length) registry = argv[++i];
            \\    else if (a.startsWith('--registry=')) registry = a.slice('--registry='.length);
            \\  }
            \\  const cwd = process.cwd();
            \\  const pkgPath = path.join(cwd, 'package.json');
            \\  if (!fs.existsSync(pkgPath)) {
            \\    console.error('error: No package.json was found in ' + cwd);
            \\    process.exitCode = 1;
            \\    return;
            \\  }
            \\  const pkg = JSON.parse(fs.readFileSync(pkgPath, 'utf8'));
            \\  // Parse package-lock.json (v2/v3) or bun.lock without modifying lockfile bytes (#720, #721)
            \\  const nodes = new Map(); // id = `${name}@${version}` -> { id, name, version, deps: Map<name, id>, devOnly: bool }
            \\  const lockPath = path.join(cwd, 'package-lock.json');
            \\  const bunLockPath = path.join(cwd, 'bun.lock');
            \\  const rootProdDeps = new Set([
            \\    ...Object.keys(pkg.dependencies || {}),
            \\    ...Object.keys(pkg.optionalDependencies || {}),
            \\    ...Object.keys(pkg.peerDependencies || {}),
            \\  ]);
            \\  const rootAllDeps = new Set([...rootProdDeps, ...Object.keys(pkg.devDependencies || {})]);
            \\  const rootEdges = []; // { name, id, isProd }
            \\  if (fs.existsSync(lockPath)) {
            \\    const lock = JSON.parse(fs.readFileSync(lockPath, 'utf8'));
            \\    const pkgs = lock.packages || {};
            \\    const pathToId = new Map();
            \\    for (const [loc, info] of Object.entries(pkgs)) {
            \\      if (loc === '' || !info || !info.version) continue;
            \\      const parts = loc.split('node_modules/');
            \\      const name = info.name || parts[parts.length - 1];
            \\      const id = `${name}@${info.version}`;
            \\      pathToId.set(loc, id);
            \\      if (!nodes.has(id)) nodes.set(id, { id, name, version: info.version, deps: new Map(), rawDeps: info });
            \\    }
            \\    const resolveChild = (parentLoc, depName) => {
            \\      const nested = parentLoc ? `${parentLoc}/node_modules/${depName}` : `node_modules/${depName}`;
            \\      if (pathToId.has(nested)) return pathToId.get(nested);
            \\      const top = `node_modules/${depName}`;
            \\      if (pathToId.has(top)) return pathToId.get(top);
            \\      return null;
            \\    };
            \\    for (const [loc, info] of Object.entries(pkgs)) {
            \\      if (loc === '') {
            \\        const pDeps = Object.assign({}, info.dependencies, info.optionalDependencies, info.peerDependencies);
            \\        const dDeps = info.devDependencies || {};
            \\        for (const name of Object.keys(pDeps)) { const cid = resolveChild('', name); if (cid) rootEdges.push({ name, id: cid, isProd: true }); }
            \\        for (const name of Object.keys(dDeps)) { if (!(name in pDeps)) { const cid = resolveChild('', name); if (cid) rootEdges.push({ name, id: cid, isProd: false }); } }
            \\      } else {
            \\        const pid = pathToId.get(loc);
            \\        const node = pid ? nodes.get(pid) : null;
            \\        if (!node) continue;
            \\        const childDeps = Object.assign({}, info.dependencies, info.optionalDependencies, info.peerDependencies);
            \\        for (const depName of Object.keys(childDeps)) {
            \\          const cid = resolveChild(loc, depName);
            \\          if (cid) node.deps.set(depName, cid);
            \\        }
            \\      }
            \\    }
            \\  } else if (fs.existsSync(bunLockPath)) {
            \\    // Strip trailing commas/comments from JSONC bun.lock
            \\    const raw = fs.readFileSync(bunLockPath, 'utf8').replace(/,\s*([}\]])/g, '$1');
            \\    const lock = JSON.parse(raw);
            \\    const pkgs = lock.packages || {};
            \\    for (const [key, tuple] of Object.entries(pkgs)) {
            \\      if (!Array.isArray(tuple) || typeof tuple[0] !== 'string') continue;
            \\      const spec = tuple[0];
            \\      const at = spec.lastIndexOf('@');
            \\      const name = at > 0 ? spec.slice(0, at) : key;
            \\      const version = at > 0 ? spec.slice(at + 1) : '0.0.0';
            \\      const id = `${name}@${version}`;
            \\      const meta = (tuple[2] && typeof tuple[2] === 'object') ? tuple[2] : {};
            \\      if (!nodes.has(id)) nodes.set(id, { id, name, version, deps: new Map(), meta });
            \\    }
            \\    const byName = new Map();
            \\    for (const n of nodes.values()) {
            \\      if (!byName.has(n.name)) byName.set(n.name, n.id);
            \\    }
            \\    for (const n of nodes.values()) {
            \\      const d = Object.assign({}, n.meta.dependencies, n.meta.optionalDependencies, n.meta.peerDependencies);
            \\      for (const depName of Object.keys(d)) {
            \\        const cid = byName.get(depName);
            \\        if (cid) n.deps.set(depName, cid);
            \\      }
            \\    }
            \\    for (const name of rootAllDeps) {
            \\      const cid = byName.get(name);
            \\      if (cid) rootEdges.push({ name, id: cid, isProd: rootProdDeps.has(name) });
            \\    }
            \\  }
            \\  // BFS by exact resolved package ID (name@version), never bare package name (#720, #721)
            \\  const visited = new Set();
            \\  const parentById = new Map(); // childId -> Set<parentId>
            \\  const queue = [];
            \\  for (const edge of rootEdges) {
            \\    if (prodOnly && !edge.isProd) continue;
            \\    if (!visited.has(edge.id)) { visited.add(edge.id); queue.push(edge.id); }
            \\  }
            \\  while (queue.length > 0) {
            \\    const curId = queue.shift();
            \\    const cur = nodes.get(curId);
            \\    if (!cur) continue;
            \\    for (const childId of cur.deps.values()) {
            \\      if (!parentById.has(childId)) parentById.set(childId, new Set());
            \\      parentById.get(childId).add(curId);
            \\      if (!visited.has(childId)) { visited.add(childId); queue.push(childId); }
            \\    }
            \\  }
            \\  const auditPayload = {};
            \\  for (const id of visited) {
            \\    const n = nodes.get(id);
            \\    if (!n) continue;
            \\    if (!auditPayload[n.name]) auditPayload[n.name] = [];
            \\    if (!auditPayload[n.name].includes(n.version)) auditPayload[n.name].push(n.version);
            \\  }
            \\  const url = registry.replace(/\/+$/, '') + '/-/npm/v1/security/audits/quick';
            \\  const headers = { 'content-type': 'application/json', 'content-encoding': 'gzip', 'accept': 'application/json' };
            \\  if (process.env.NPM_CONFIG_TOKEN) headers['authorization'] = `Bearer ${process.env.NPM_CONFIG_TOKEN}`;
            \\  const gzBody = zlib.gzipSync(Buffer.from(JSON.stringify(auditPayload), 'utf8'));
            \\  const resp = await fetch(url, { method: 'POST', headers, body: gzBody });
            \\  if (!resp.ok) {
            \\    console.error(`error: audit request failed with HTTP ${resp.status}`);
            \\    process.exitCode = 1;
            \\    return;
            \\  }
            \\  const rawResp = await resp.text();
            \\  let parsed;
            \\  try { parsed = rawResp ? JSON.parse(rawResp) : {}; }
            \\  catch {
            \\    console.error('error: audit request failed to parse json');
            \\    process.exitCode = 1;
            \\    return;
            \\  }
            \\  const sevRank = { low: 1, moderate: 2, high: 3, critical: 4 };
            \\  const minRank = auditLevel ? (sevRank[auditLevel] || 0) : 0;
            \\  const filtered = {};
            \\  let vulnCount = 0;
            \\  for (const [pkgName, advisories] of Object.entries(parsed)) {
            \\    if (!Array.isArray(advisories)) continue;
            \\    const kept = advisories.filter((adv) => {
            \\      if (ignoreIds.has(String(adv.id))) return false;
            \\      const r = sevRank[String(adv.severity || '').toLowerCase()] || 1;
            \\      return r >= minRank;
            \\    });
            \\    if (kept.length > 0) {
            \\      filtered[pkgName] = kept;
            \\      vulnCount += kept.length;
            \\    }
            \\  }
            \\  if (jsonOut) {
            \\    console.log(JSON.stringify(filtered));
            \\  } else if (vulnCount === 0) {
            \\    console.log('No vulnerabilities found');
            \\  } else {
            \\    for (const [pkgName, advisories] of Object.entries(filtered)) {
            \\      const versions = auditPayload[pkgName] || [];
            \\      for (const adv of advisories) {
            \\        // Trace exact path using resolved package IDs (never crossing unrelated versions, #721)
            \\        const matchingIds = versions.map((v) => `${pkgName}@${v}`);
            \\        const chains = matchingIds.map((id) => {
            \\          const chain = [id];
            \\          let cur = id;
            \\          const seen = new Set([id]);
            \\          while (parentById.has(cur)) {
            \\            const next = Array.from(parentById.get(cur)).find((p) => !seen.has(p));
            \\            if (!next) break;
            \\            chain.unshift(next);
            \\            seen.add(next);
            \\            cur = next;
            \\          }
            \\          return chain.join(' > ');
            \\        });
            \\        console.log(`${pkgName} (${adv.severity}): ${adv.title} [${chains.join(', ')}]`);
            \\      }
            \\    }
            \\  }
            \\  process.exitCode = vulnCount > 0 ? 1 : 0;
            \\})().catch((e) => { console.error(e && e.message ? e.message : String(e)); process.exitCode = 1; });
        ;
        const code = try runSource(allocator, audit_driver_js, "home:audit", argv_list.items, false, false, conditions.items, true);
        if (code != 0) std.process.exit(code);
        return;
    }

    const is_implicit_filter = std.mem.eql(u8, command, "--filter") or
        std.mem.eql(u8, command, "-F") or
        std.mem.startsWith(u8, command, "--filter=") or
        std.mem.eql(u8, command, "--workspaces");

    const is_reduced_profile = std.mem.eql(u8, command, "run-profile");
    if (is_implicit_filter or std.mem.eql(u8, command, "run") or is_reduced_profile) {
        var raw_run_args: std.ArrayListUnmanaged([]const u8) = .empty;
        defer raw_run_args.deinit(allocator);
        if (is_implicit_filter) try raw_run_args.append(allocator, command);
        while (iterator.next()) |a| try raw_run_args.append(allocator, a);

        var has_workspace_filter = is_implicit_filter;
        if (!has_workspace_filter) {
            for (raw_run_args.items) |a| {
                if (std.mem.eql(u8, a, "--")) break;
                if (std.mem.eql(u8, a, "--filter") or std.mem.eql(u8, a, "-F") or
                    std.mem.startsWith(u8, a, "--filter=") or std.mem.eql(u8, a, "--workspaces"))
                {
                    has_workspace_filter = true;
                    break;
                }
                if (!std.mem.startsWith(u8, a, "-")) break;
            }
        }

        if (has_workspace_filter) {
            // Package scripts must not inherit default .env* files; only
            // explicit --env-file arguments apply. Collect any --env-file
            // flags that appeared after `run` as well.
            var wf_i: usize = 0;
            while (wf_i < raw_run_args.items.len) : (wf_i += 1) {
                const a = raw_run_args.items[wf_i];
                if (std.mem.eql(u8, a, "--")) break;
                if (std.mem.eql(u8, a, "--env-file")) {
                    wf_i += 1;
                    if (wf_i < raw_run_args.items.len) {
                        try env_files.append(allocator, raw_run_args.items[wf_i]);
                    }
                } else if (std.mem.startsWith(u8, a, "--env-file=")) {
                    try env_files.append(allocator, a["--env-file=".len..]);
                }
            }
            if (env_files.items.len > 0) {
                const wf_cwd = try std.process.currentPathAlloc(g_io, allocator);
                defer allocator.free(wf_cwd);
                try tool_dotenv.loadAndApply(allocator, wf_cwd, .{
                    .env_files = env_files.items,
                    .skip_default_files = true,
                    .no_config = top_no_config,
                    .config_path = top_config_path,
                });
            }
            var wf_argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer wf_argv.deinit(allocator);
            try wf_argv.append(allocator, "home");
            try wf_argv.append(allocator, "run");
            for (raw_run_args.items) |a| try wf_argv.append(allocator, a);
            const workspace_filter_driver_js =
                \\(function() {
                \\  const fs = require('node:fs');
                \\  const path = require('node:path');
                \\  const cp = require('node:child_process');
                \\  const args = process.argv.slice(2);
                \\  const filters = [];
                \\  let allWorkspaces = false;
                \\  let ifPresent = false;
                \\  let rootCwd = process.cwd();
                \\  let scriptName = null;
                \\  const extraArgs = [];
                \\  for (let i = 0; i < args.length; i++) {
                \\    const a = args[i];
                \\    if (scriptName !== null) { extraArgs.push(a); continue; }
                \\    if (a === '--') {
                \\      if (i + 1 < args.length) { scriptName = args[++i]; for (let j = i + 1; j < args.length; j++) extraArgs.push(args[j]); }
                \\      break;
                \\    }
                \\    if (a === '--filter' || a === '-F') { if (i + 1 < args.length) filters.push(args[++i]); continue; }
                \\    if (a.startsWith('--filter=')) { filters.push(a.slice(9)); continue; }
                \\    if (a === '--workspaces') { allWorkspaces = true; continue; }
                \\    if (a === '--if-present') { ifPresent = true; continue; }
                \\    if (a === '--cwd' && i + 1 < args.length) { rootCwd = path.resolve(rootCwd, args[++i]); continue; }
                \\    if (a.startsWith('--cwd=')) { rootCwd = path.resolve(rootCwd, a.slice(6)); continue; }
                \\    if (a === '--env-file' && i + 1 < args.length) { i++; continue; }
                \\    if (a.startsWith('--env-file=') || a === '--no-env-file') continue;
                \\    if (a.startsWith('-')) continue;
                \\    if (a === 'run' && i + 1 < args.length) continue;
                \\    scriptName = a;
                \\  }
                \\  if (!scriptName) { console.error('error: missing script name for workspace --filter'); process.exitCode = 1; return; }
                \\  const rootPkgPath = path.join(rootCwd, 'package.json');
                \\  if (!fs.existsSync(rootPkgPath)) { console.error(`error: package.json not found at ${rootPkgPath}`); process.exitCode = 1; return; }
                \\  let rootPkg;
                \\  try { rootPkg = JSON.parse(fs.readFileSync(rootPkgPath, 'utf8')); }
                \\  catch (e) { console.error(`error: failed to parse ${rootPkgPath}: ${e.message}`); process.exitCode = 1; return; }
                \\  const wsRaw = Array.isArray(rootPkg.workspaces) ? rootPkg.workspaces : (rootPkg.workspaces && Array.isArray(rootPkg.workspaces.packages) ? rootPkg.workspaces.packages : []);
                \\  const pkgDirs = new Set();
                \\  const walkDirs = (baseDir, relBase) => {
                \\    let entries;
                \\    try { entries = fs.readdirSync(baseDir, { withFileTypes: true }); } catch { return; }
                \\    for (const ent of entries) {
                \\      if (!ent.isDirectory() || ent.name === 'node_modules' || ent.name === '.git') continue;
                \\      const full = path.join(baseDir, ent.name);
                \\      const rel = relBase ? `${relBase}/${ent.name}` : ent.name;
                \\      for (const pat of wsRaw) {
                \\        const cleanPat = String(pat).replace(/^\.\//, '').replace(/\/+$/, '');
                \\        if (cleanPat.startsWith('!')) continue;
                \\        if (path.matchesGlob(rel, cleanPat)) pkgDirs.add(full);
                \\      }
                \\      if (rel.split('/').length < 4) walkDirs(full, rel);
                \\    }
                \\  };
                \\  walkDirs(rootCwd, '');
                \\  const packages = [];
                \\  for (const dir of Array.from(pkgDirs).sort()) {
                \\    const pj = path.join(dir, 'package.json');
                \\    if (!fs.existsSync(pj)) continue;
                \\    let data;
                \\    try { data = JSON.parse(fs.readFileSync(pj, 'utf8')); }
                \\    catch (e) { console.error(`warn: malformed workspace package.json at ${pj}: ${e.message}`); continue; }
                \\    const relDir = path.relative(rootCwd, dir).replace(/\\/g, '/');
                \\    const deps = Object.assign({}, data.dependencies || {}, data.devDependencies || {}, data.peerDependencies || {});
                \\    packages.push({ name: data.name || relDir, dir, relDir, scripts: data.scripts || {}, deps: Object.keys(deps) });
                \\  }
                \\  const includes = filters.filter(f => !f.startsWith('!'));
                \\  const excludes = filters.filter(f => f.startsWith('!')).map(f => f.slice(1));
                \\  const matchesOne = (pkg, pat) => {
                \\    if (pat === '*' || pat === '**') return true;
                \\    if (pat.startsWith('./') || pat.includes('/')) {
                \\      const norm = pat.replace(/^\.\//, '').replace(/\/+$/, '');
                \\      if (pkg.relDir === norm || path.matchesGlob(pkg.relDir, norm)) return true;
                \\    }
                \\    return pkg.name === pat || path.matchesGlob(pkg.name, pat);
                \\  };
                \\  const selected = packages.filter((pkg) => {
                \\    const incOk = allWorkspaces || includes.length === 0 || includes.some(p => matchesOne(pkg, p));
                \\    const excHit = excludes.some(p => matchesOne(pkg, p));
                \\    return incOk && !excHit;
                \\  });
                \\  // Topological ordering: workspace dependencies run before dependents (cycle-safe)
                \\  const byName = new Map(selected.map(p => [p.name, p]));
                \\  const ordered = [];
                \\  const state = new Map();
                \\  const visit = (pkg) => {
                \\    const st = state.get(pkg.name) || 0;
                \\    if (st === 2 || st === 1) return;
                \\    state.set(pkg.name, 1);
                \\    for (const d of pkg.deps.slice().sort()) {
                \\      const target = byName.get(d);
                \\      if (target) visit(target);
                \\    }
                \\    state.set(pkg.name, 2);
                \\    ordered.push(pkg);
                \\  };
                \\  for (const pkg of selected) visit(pkg);
                \\  const shQuote = (s) => process.platform === 'win32' ? '"' + String(s).replace(/"/g, '\\"') + '"' : "'" + String(s).replace(/'/g, "'\\''") + "'";
                \\  const argSuffix = extraArgs.length > 0 ? ' ' + extraArgs.map(shQuote).join(' ') : '';
                \\  const rootBin = path.join(rootCwd, 'node_modules', '.bin');
                \\  for (const pkg of ordered) {
                \\    if (!Object.prototype.hasOwnProperty.call(pkg.scripts, scriptName)) {
                \\      if (ifPresent) continue;
                \\      console.error(`error: script "${scriptName}" not found in workspace "${pkg.name}" (${pkg.relDir})`);
                \\      process.exitCode = 1;
                \\      return;
                \\    }
                \\    const env = Object.assign({}, process.env);
                \\    const win = process.platform === 'win32';
                \\    const pathKey = win ? Object.keys(env).find(k => k.toUpperCase() === 'PATH') || 'Path' : 'PATH';
                \\    env[pathKey] = [path.join(pkg.dir, 'node_modules', '.bin'), rootBin, env[pathKey] || ''].join(path.delimiter);
                \\    const phases = [`pre${scriptName}`, scriptName, `post${scriptName}`];
                \\    for (const ph of phases) {
                \\      if (!Object.prototype.hasOwnProperty.call(pkg.scripts, ph)) continue;
                \\      const cmd = pkg.scripts[ph] + (ph === scriptName ? argSuffix : '');
                \\      const r = cp.spawnSync(win ? 'cmd.exe' : '/bin/sh', win ? ['/d', '/s', '/c', cmd] : ['-c', cmd], { cwd: pkg.dir, env, stdio: 'inherit' });
                \\      if (r.status !== 0) {
                \\        process.exitCode = r.status === null ? 1 : r.status;
                \\        return;
                \\      }
                \\    }
                \\  }
                \\})();
            ;
            const code = try runSource(allocator, workspace_filter_driver_js, "home:workspace-filter", wf_argv.items, false, false, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }

        var run_no_env_file = top_no_env_file;
        var run_use_bun = top_use_bun;
        var run_silent = top_silent;
        var run_if_present = top_if_present;
        var run_cwd_override = top_cwd_override;
        var run_preloads: std.ArrayListUnmanaged([]const u8) = .empty;
        defer run_preloads.deinit(allocator);
        try run_preloads.appendSlice(allocator, top_preloads.items);
        var arg_idx: usize = 0;
        var path = if (arg_idx < raw_run_args.items.len) blk: {
            const p = raw_run_args.items[arg_idx];
            arg_idx += 1;
            break :blk p;
        } else usage();
        while (true) {
            if (parseCheckFlag(path, &check_cli)) {
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--conditions")) {
                if (arg_idx >= raw_run_args.items.len) usage();
                try conditions.append(allocator, raw_run_args.items[arg_idx]);
                arg_idx += 1;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "--conditions=")) {
                try conditions.append(allocator, path["--conditions=".len..]);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--env-file")) {
                if (arg_idx >= raw_run_args.items.len) usage();
                const ef = raw_run_args.items[arg_idx];
                try env_files.append(allocator, ef);
                try exec_argv.append(allocator, path);
                try exec_argv.append(allocator, ef);
                arg_idx += 1;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "--env-file=")) {
                try env_files.append(allocator, path["--env-file=".len..]);
                try exec_argv.append(allocator, path);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--no-env-file")) {
                run_no_env_file = true;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--bun") or std.mem.eql(u8, path, "-b")) {
                run_use_bun = true;
                try exec_argv.append(allocator, path);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--silent") or std.mem.eql(u8, path, "-s")) {
                run_silent = true;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--if-present")) {
                run_if_present = true;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--cwd")) {
                if (arg_idx >= raw_run_args.items.len) usage();
                run_cwd_override = raw_run_args.items[arg_idx];
                arg_idx += 1;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "--cwd=")) {
                run_cwd_override = path["--cwd=".len..];
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--preload") or std.mem.eql(u8, path, "-r") or std.mem.eql(u8, path, "--require")) {
                if (arg_idx >= raw_run_args.items.len) usage();
                try run_preloads.append(allocator, raw_run_args.items[arg_idx]);
                arg_idx += 1;
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "--preload=")) {
                const v = path["--preload=".len..];
                if (v.len > 0) try run_preloads.append(allocator, v);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "-r=")) {
                const v = path["-r=".len..];
                if (v.len > 0) try run_preloads.append(allocator, v);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.startsWith(u8, path, "--require=")) {
                const v = path["--require=".len..];
                if (v.len > 0) try run_preloads.append(allocator, v);
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
            } else if (std.mem.eql(u8, path, "--")) {
                if (arg_idx >= raw_run_args.items.len) usage();
                path = raw_run_args.items[arg_idx];
                arg_idx += 1;
                break;
            } else break;
        }
        g_exec_argv = exec_argv.items;
        const base_cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(base_cwd);
        const cwd = if (run_cwd_override) |d| try std.fs.path.resolve(allocator, &.{ base_cwd, d }) else try allocator.dupe(u8, base_cwd);
        defer allocator.free(cwd);

        // Package scripts and `node_modules/.bin` executables take precedence
        // over bare names (matching Bun's `run_command.zig`), while explicit
        // path-like or JS/TS file targets run directly as modules (#1140).
        const is_explicit_file = tool_scripts.isExplicitPathLike(path) or
            (tool_scripts.hasJsTsExtension(path) and tool_scripts.regularFileExists(allocator, cwd, path));
        if (!is_reduced_profile and !is_explicit_file and
            (tool_scripts.hasPackageScriptOrBin(allocator, cwd, path) or !tool_scripts.regularFileExists(allocator, cwd, path)))
        {
            if (env_files.items.len > 0) {
                try tool_dotenv.loadAndApply(allocator, cwd, .{
                    .env_files = env_files.items,
                    .skip_default_files = true,
                    .no_config = top_no_config,
                    .config_path = top_config_path,
                });
            }
            var ps_argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer ps_argv.deinit(allocator);
            try ps_argv.appendSlice(allocator, &.{ "home", "run", "run" });
            if (run_use_bun) try ps_argv.append(allocator, "--bun");
            if (run_silent) try ps_argv.append(allocator, "--silent");
            if (run_if_present) try ps_argv.append(allocator, "--if-present");
            try ps_argv.appendSlice(allocator, &.{ "--cwd", cwd, "--", path });
            while (arg_idx < raw_run_args.items.len) : (arg_idx += 1) {
                try ps_argv.append(allocator, raw_run_args.items[arg_idx]);
            }
            const code = try runSource(allocator, tool_scripts.package_script_driver_js, "home:package-script", ps_argv.items, false, false, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }
        // Node/Bun expose a lexical absolute entry path, even when invoked
        // relatively. Entry guards compare argv[1] with the module filename.
        const entry_path = try std.fs.path.resolve(allocator, &.{ cwd, path });
        defer allocator.free(entry_path);
        try tool_dotenv.loadAndApply(allocator, cwd, .{
            .env_files = env_files.items,
            .no_env_file = run_no_env_file,
            .no_config = top_no_config,
            .config_path = top_config_path,
        });
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, &init.minimal.environ, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home");
        try argv.append(allocator, entry_path);
        while (arg_idx < raw_run_args.items.len) : (arg_idx += 1) {
            try argv.append(allocator, raw_run_args.items[arg_idx]);
        }

        const owned_driver: ?[]u8 = if (run_preloads.items.len > 0)
            try buildPreloadedEntryDriver(allocator, cwd, run_preloads.items, "Home.startModule(process.argv[1])")
        else
            null;
        defer if (owned_driver) |d| allocator.free(d);
        const driver_src = owned_driver orelse "Home.startModule(process.argv[1]);";
        const code = try runSource(allocator, driver_src, entry_path, argv.items, false, true, conditions.items, !is_reduced_profile);
        if (code != 0) std.process.exit(code);
        return;
    }

    if (std.mem.eql(u8, command, "test") or std.mem.eql(u8, command, "t")) {
        if (comptime is_windows) {
            std.debug.print("error: 'home test' does not run on Windows yet; 'home run', 'home eval' and packaged apps do\n", .{});
            std.process.exit(2);
        }
        const cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(cwd);
        var test_files: std.ArrayListUnmanaged([]const u8) = .empty;
        defer test_files.deinit(allocator);
        var preloads: std.ArrayListUnmanaged([]const u8) = .empty;
        defer preloads.deinit(allocator);
        try preloads.appendSlice(allocator, top_preloads.items);
        var bail = false;
        var only_failures = false;
        var run_todo = false;
        var pass_with_no_tests = false;
        var no_config = top_no_config;
        var config_path: ?[]const u8 = top_config_path;
        var test_no_env_file = top_no_env_file;
        var timeout_ms: u64 = 0;
        var rerun_each: u32 = 1;
        var name_pattern: ?[]const u8 = null;
        var reporter: ?[]const u8 = null;
        var reporter_outfile: ?[]const u8 = null;
        var outcome_file: ?[]const u8 = null;

        while (iterator.next()) |arg| {
            if (std.mem.eql(u8, arg, "--bail") or std.mem.eql(u8, arg, "-b")) {
                bail = true;
            } else if (std.mem.eql(u8, arg, "--only-failures")) {
                only_failures = true;
            } else if (std.mem.eql(u8, arg, "--todo")) {
                run_todo = true;
            } else if (std.mem.eql(u8, arg, "--pass-with-no-tests")) {
                pass_with_no_tests = true;
            } else if (std.mem.eql(u8, arg, "--env-file")) {
                if (iterator.next()) |v| try env_files.append(allocator, v);
            } else if (std.mem.startsWith(u8, arg, "--env-file=")) {
                try env_files.append(allocator, arg["--env-file=".len..]);
            } else if (std.mem.eql(u8, arg, "--no-env-file")) {
                test_no_env_file = true;
            } else if (std.mem.eql(u8, arg, "--no-config")) {
                no_config = true;
            } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
                config_path = iterator.next();
            } else if (std.mem.startsWith(u8, arg, "--config=")) {
                config_path = arg["--config=".len..];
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
            } else if (std.mem.eql(u8, arg, "--preload") or std.mem.eql(u8, arg, "-r") or std.mem.eql(u8, arg, "--require")) {
                if (iterator.next()) |v| try preloads.append(allocator, v);
            } else if (std.mem.startsWith(u8, arg, "--preload=")) {
                const v = arg["--preload=".len..];
                if (v.len > 0) try preloads.append(allocator, v);
            } else if (std.mem.startsWith(u8, arg, "-r=")) {
                const v = arg["-r=".len..];
                if (v.len > 0) try preloads.append(allocator, v);
            } else if (std.mem.startsWith(u8, arg, "--require=")) {
                const v = arg["--require=".len..];
                if (v.len > 0) try preloads.append(allocator, v);
            } else if (std.mem.eql(u8, arg, "--outcome-file")) {
                outcome_file = iterator.next();
            } else if (std.mem.startsWith(u8, arg, "--outcome-file=")) {
                outcome_file = arg["--outcome-file=".len..];
            } else if (std.mem.startsWith(u8, arg, "-")) {
                continue;
            } else {
                try test_files.append(allocator, arg);
            }
        }
        // When flags such as `--preload` are given with no explicit path, match
        // `bun test` by discovering test files under the current directory.
        if (test_files.items.len == 0) {
            try test_files.append(allocator, ".");
        }
        // Recursive native test file discovery when a directory target is passed (#703, #202),
        // with Bun-compatible case-insensitive substring path filtering when positional targets
        // are not existing files or directories.
        var discovered: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (discovered.items) |p| allocator.free(p);
            discovered.deinit(allocator);
        }
        var path_filters: std.ArrayListUnmanaged([]const u8) = .empty;
        defer path_filters.deinit(allocator);
        for (test_files.items) |target| {
            const resolved = try std.fs.path.resolve(allocator, &.{ cwd, target });
            if (std.Io.Dir.cwd().openDir(g_io, resolved, .{ .iterate = true })) |dir_handle| {
                var dir = dir_handle;
                dir.close(g_io);
                try discoverTestFilesInDir(allocator, resolved, &discovered);
                allocator.free(resolved);
            } else |_| if (std.Io.Dir.cwd().statFile(g_io, resolved, .{})) |_| {
                try discovered.append(allocator, resolved);
            } else |_| {
                allocator.free(resolved);
                try path_filters.append(allocator, target);
            }
        }
        if (path_filters.items.len > 0) {
            var all_tests: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (all_tests.items) |p| allocator.free(p);
                all_tests.deinit(allocator);
            }
            try discoverTestFilesInDir(allocator, cwd, &all_tests);
            for (all_tests.items) |cand| {
                for (path_filters.items) |flt| {
                    if (matchesTestPathFilter(cwd, cand, flt)) {
                        try discovered.append(allocator, try allocator.dupe(u8, cand));
                        break;
                    }
                }
            }
        }
        std.mem.sort([]u8, discovered.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        if (discovered.items.len > 1) {
            var write_idx: usize = 1;
            var read_idx: usize = 1;
            while (read_idx < discovered.items.len) : (read_idx += 1) {
                if (std.mem.eql(u8, discovered.items[write_idx - 1], discovered.items[read_idx])) {
                    allocator.free(discovered.items[read_idx]);
                } else {
                    discovered.items[write_idx] = discovered.items[read_idx];
                    write_idx += 1;
                }
            }
            discovered.items.len = write_idx;
        }
        if (discovered.items.len == 0) {
            if (pass_with_no_tests) return;
            if (path_filters.items.len > 0) {
                std.debug.print("home test: no test files matched\n", .{});
                std.process.exit(1);
            }
            usage();
        }

        // Isolate multi-file test suites into sequential per-file child processes so
        // the OS reclaims each file's allocator/MALLOC_LARGE memory and resets cwd/env/FDs.
        const force_in_process = if (std.c.getenv("HOME_TEST_IN_PROCESS")) |v|
            std.mem.eql(u8, std.mem.span(v), "1")
        else
            false;
        if (discovered.items.len > 1 and !force_in_process) {
            var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.process.executablePath(g_io, &exe_buf)) |exe_len| {
                const exe_path = exe_buf[0..exe_len];
                var any_failed = false;
                var tmp_outcome_buf: [128]u8 = undefined;
                const tmp_outcome_path: ?[]const u8 = if (outcome_file == null)
                    std.fmt.bufPrint(&tmp_outcome_buf, "/tmp/home-test-agg-{d}-{d}.jsonl", .{
                        std.c.getpid(),
                        @as(u64, @intCast(@max(0, std.Io.Timestamp.now(g_io, .real).nanoseconds))),
                    }) catch null
                else
                    null;
                defer if (tmp_outcome_path) |tp| {
                    std.Io.Dir.cwd().deleteFile(g_io, tp) catch {};
                };
                const effective_outcome = outcome_file orelse tmp_outcome_path;
                for (discovered.items) |entry_path| {
                    const code = try spawnIsolatedTestFile(
                        allocator,
                        exe_path,
                        init.environ_map,
                        conditions.items,
                        exec_argv.items,
                        g_tsconfig_override,
                        bail,
                        only_failures,
                        run_todo,
                        pass_with_no_tests,
                        test_no_env_file,
                        env_files.items,
                        no_config,
                        config_path,
                        timeout_ms,
                        rerun_each,
                        name_pattern,
                        reporter,
                        reporter_outfile,
                        effective_outcome,
                        // `exec_argv` already carries the preloads given before `test`.
                        preloads.items[top_preloads.items.len..],
                        entry_path,
                    );
                    if (code != 0) {
                        any_failed = true;
                        if (bail) break;
                    }
                }
                if (effective_outcome) |ef| {
                    if (std.Io.Dir.cwd().readFileAlloc(g_io, ef, allocator, .limited(8 * 1024 * 1024))) |raw| {
                        defer allocator.free(raw);
                        var total_pass: usize = 0;
                        var total_fail: usize = 0;
                        var lines_it = std.mem.splitScalar(u8, raw, '\n');
                        while (lines_it.next()) |line| {
                            if (line.len == 0) continue;
                            if (std.mem.indexOf(u8, line, "\"pass\":")) |pi| {
                                var idx = pi + 7;
                                var val: usize = 0;
                                while (idx < line.len and line[idx] >= '0' and line[idx] <= '9') : (idx += 1) {
                                    val = val * 10 + (line[idx] - '0');
                                }
                                total_pass += val;
                            }
                            if (std.mem.indexOf(u8, line, "\"fail\":")) |fi| {
                                var idx = fi + 7;
                                var val: usize = 0;
                                while (idx < line.len and line[idx] >= '0' and line[idx] <= '9') : (idx += 1) {
                                    val = val * 10 + (line[idx] - '0');
                                }
                                total_fail += val;
                            }
                        }
                        const total_ran = total_pass + total_fail;
                        const t_word: []const u8 = if (total_ran == 1) "test" else "tests";
                        const f_word: []const u8 = if (discovered.items.len == 1) "file" else "files";
                        std.debug.print("\n {d} pass\n {d} fail\nRan {d} {s} across {d} {s}.\n", .{
                            total_pass, total_fail, total_ran, t_word, discovered.items.len, f_word,
                        });
                    } else |_| {}
                }
                if (any_failed) std.process.exit(1);
                return;
            } else |_| {}
        }

        // Build per-run JSON options passed to __home_tool_test_options (#876, #901, #722)
        var opts_buf: std.ArrayList(u8) = .empty;
        defer opts_buf.deinit(allocator);
        try opts_buf.appendSlice(allocator, "globalThis.__home_tool_test_options = {");
        try opts_buf.print(allocator, "bail:{s},onlyFailures:{s},todo:{s},passWithNoTests:{s},noConfig:{s},timeout:{d},rerunEach:{d}", .{
            if (bail) "true" else "false",
            if (only_failures) "true" else "false",
            if (run_todo) "true" else "false",
            if (pass_with_no_tests) "true" else "false",
            if (no_config) "true" else "false",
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
        if (outcome_file) |of| {
            try opts_buf.appendSlice(allocator, ",outcomeFile:");
            try opts_buf.append(allocator, '"');
            for (of) |ch| {
                if (ch == '"' or ch == '\\') try opts_buf.append(allocator, '\\');
                try opts_buf.append(allocator, ch);
            }
            try opts_buf.append(allocator, '"');
        }
        if (config_path) |cfgp| {
            try opts_buf.appendSlice(allocator, ",configPath:");
            try opts_buf.append(allocator, '"');
            for (cfgp) |ch| {
                if (ch == '"' or ch == '\\') try opts_buf.append(allocator, '\\');
                try opts_buf.append(allocator, ch);
            }
            try opts_buf.append(allocator, '"');
        }
        if (preloads.items.len > 0) {
            try opts_buf.appendSlice(allocator, ",preloads:");
            try appendResolvedPreloadsJson(allocator, &opts_buf, cwd, preloads.items);
        }
        try opts_buf.appendSlice(allocator, "};\n");

        const test_driver_body =
            \\(() => {
            \\  let settled = false;
            \\  let failure = undefined;
            \\  let hasFailure = false;
            \\  const _origProcess = process;
            \\  const _entryPath = process.argv[1];
            \\  const opts = globalThis.__home_tool_test_options || {};
            \\  const discoverBunfig = globalThis.__home_tool_discover_bunfig_preloads;
            \\  delete globalThis.__home_tool_discover_bunfig_preloads;
            \\  const quiesceTestLoop = globalThis.__home_tool_quiesce_test_loop;
            \\  delete globalThis.__home_tool_quiesce_test_loop;
            \\  const runTests = globalThis.__home_tool_run_bun_tests;
            \\  delete globalThis.__home_tool_run_bun_tests;
            \\  const bunfigPreloads = typeof discoverBunfig === 'function' ? discoverBunfig(Boolean(opts.noConfig), opts.configPath || '') : [];
            \\  const cliPreloads = Array.isArray(opts.preloads) ? opts.preloads : [];
            \\  const allPreloads = [...bunfigPreloads, ...cliPreloads];
            \\  let check = null;
            \\  const startEntry = () => {
            \\    check = Home.startModule(_entryPath);
            \\    return Promise.resolve(check && check.promise).then(() => {
            \\      if (typeof check === 'function') check();
            \\    });
            \\  };
            \\  let ready;
            \\  try {
            \\    let chain = null;
            \\    for (let i = 0; i < allPreloads.length; i++) {
            \\      const spec = allPreloads[i];
            \\      if (chain) {
            \\        chain = chain.then(() => {
            \\          const pc = Home.startModule(spec);
            \\          return Promise.resolve(pc && pc.promise).then(() => {
            \\            if (typeof pc === 'function') pc();
            \\          });
            \\        });
            \\      } else {
            \\        const pc = Home.startModule(spec);
            \\        if (pc && pc.promise) {
            \\          chain = Promise.resolve(pc.promise).then(() => {
            \\            if (typeof pc === 'function') pc();
            \\          });
            \\        } else if (typeof pc === 'function') {
            \\          pc();
            \\        }
            \\      }
            \\    }
            \\    ready = chain ? chain.then(startEntry) : startEntry();
            \\  } catch (syncErr) {
            \\    if (_origProcess && typeof _origProcess._uncaughtExceptionCaptureCb === 'function') {
            \\      try {
            \\        _origProcess._uncaughtExceptionCaptureCb(syncErr);
            \\        ready = Promise.resolve();
            \\      } catch (handlerErr) {
            \\        ready = Promise.reject(handlerErr);
            \\      }
            \\    } else if (_origProcess && typeof _origProcess.listenerCount === 'function' && _origProcess.listenerCount('uncaughtException') > 0) {
            \\      try {
            \\        _origProcess.emit('uncaughtExceptionMonitor', syncErr, 'uncaughtException');
            \\        _origProcess.emit('uncaughtException', syncErr, 'uncaughtException');
            \\        ready = Promise.resolve();
            \\      } catch (handlerErr) {
            \\        ready = Promise.reject(handlerErr);
            \\      }
            \\    } else {
            \\      ready = Promise.reject(syncErr);
            \\    }
            \\  }
            \\  ready.then(() => runTests(opts)).then(stats => {
            \\    settled = true;
            \\    if (opts.reporter === 'junit' && typeof stats.formatJunitXml === 'function') {
            \\      const xml = stats.formatJunitXml(_entryPath);
            \\      if (opts.reporterOutfile) {
            \\        require('node:fs').writeFileSync(opts.reporterOutfile, xml);
            \\      } else {
            \\        console.log(xml);
            \\      }
            \\    }
            \\    const outFile = opts.outcomeFile || (_origProcess.env && _origProcess.env.HOME_TEST_OUTCOME_FILE);
            \\    if (outFile) {
            \\      const record = JSON.stringify({
            \\        file: _entryPath,
            \\        pass: stats.pass,
            \\        fail: stats.fail,
            \\        skip: stats.skip,
            \\        todo: stats.todo,
            \\        filtered: stats.filtered || 0,
            \\        durationMs: stats.durationMs || 0,
            \\        cases: stats.cases || [],
            \\      }) + '\n';
            \\      require('node:fs').appendFileSync(outFile, record);
            \\    }
            \\    const ranTotal = (stats.pass || 0) + (stats.fail || 0);
            \\    const ranLine = `Ran ${ranTotal} ${ranTotal === 1 ? 'test' : 'tests'} across 1 file.`;
            \\    if (stats.fail > 0) {
            \\      console.error(`FAIL ${_entryPath} (${stats.pass} pass, ${stats.fail} fail, ${stats.skip} skip)\n ${stats.pass} pass\n ${stats.fail} fail\n${ranLine}`);
            \\      _origProcess.exitCode = 1;
            \\    } else if (!opts.onlyFailures) {
            \\      const filt = stats.filtered ? `, ${stats.filtered} filtered` : '';
            \\      console.error(`PASS ${_entryPath} (${stats.pass} pass, 0 fail, ${stats.skip} skip, ${stats.todo} todo${filt})\n ${stats.pass} pass\n 0 fail\n${ranLine}`);
            \\    } else {
            \\      console.error(` ${stats.pass} pass\n 0 fail\n${ranLine}`);
            \\    }
            \\    const totalCases = (stats.pass || 0) + (stats.fail || 0) + (stats.skip || 0) + (stats.todo || 0);
            \\    const allowNodeTestDrain = stats.fail === 0 && _origProcess && _origProcess._homeNodeTestUsed;
            \\    if (totalCases > 0 && !allowNodeTestDrain && typeof quiesceTestLoop === 'function') quiesceTestLoop();
            \\  }, err => {
            \\    if (_origProcess && typeof _origProcess._uncaughtExceptionCaptureCb === 'function') {
            \\      try {
            \\        _origProcess._uncaughtExceptionCaptureCb(err);
            \\        settled = true;
            \\        return;
            \\      } catch (handlerErr) {
            \\        err = handlerErr;
            \\      }
            \\    } else if (_origProcess && typeof _origProcess.listenerCount === 'function' && _origProcess.listenerCount('uncaughtException') > 0) {
            \\      try {
            \\        _origProcess.emit('uncaughtExceptionMonitor', err, 'uncaughtException');
            \\        _origProcess.emit('uncaughtException', err, 'uncaughtException');
            \\        settled = true;
            \\        return;
            \\      } catch (handlerErr) {
            \\        err = handlerErr;
            \\      }
            \\    }
            \\    settled = true;
            \\    hasFailure = true;
            \\    failure = err;
            \\    if (typeof quiesceTestLoop === 'function') quiesceTestLoop();
            \\  });
            \\  return () => {
            \\    if (hasFailure) throw failure;
            \\    if (!settled) {
            \\      if (typeof check === 'function') check();
            \\      throw new Error('Test runner did not settle before exit');
            \\    }
            \\  };
            \\})();
        ;
        try opts_buf.appendSlice(allocator, test_driver_body);

        try tool_dotenv.loadAndApply(allocator, cwd, .{
            .env_files = env_files.items,
            .no_env_file = test_no_env_file,
            .no_config = no_config,
            .config_path = config_path,
            .forced_suffix = .@"test",
            .default_node_env_test = true,
        });

        const tz_env = std.c.getenv("TZ");
        g_test_default_utc = tz_env == null or std.mem.span(tz_env.?).len == 0;
        defer g_test_default_utc = false;

        var any_failed = false;
        for (discovered.items) |entry_path| {
            const argv = [_][]const u8{ "home", entry_path };
            const code = try runSource(allocator, opts_buf.items, entry_path, &argv, false, true, conditions.items, true);
            releaseAllocatorMemory();
            if (code != 0) {
                any_failed = true;
                if (bail) break;
            }
        }
        if (any_failed) std.process.exit(1);
        return;
    }

    // Direct script / package-script invocation: `home <script.js|ts|name> [args...]`
    // Used when Node/Bun test suites spawn `process.execPath` directly or when
    // invoking a `package.json` script / `node_modules/.bin` binary (#1140).
    if (!std.mem.startsWith(u8, command, "-")) {
        const base_cwd = try std.process.currentPathAlloc(g_io, allocator);
        defer allocator.free(base_cwd);
        const cwd = if (top_cwd_override) |d| try std.fs.path.resolve(allocator, &.{ base_cwd, d }) else try allocator.dupe(u8, base_cwd);
        defer allocator.free(cwd);
        const is_explicit_file = tool_scripts.isExplicitPathLike(command) or
            (tool_scripts.hasJsTsExtension(command) and tool_scripts.regularFileExists(allocator, cwd, command));
        var implicit_entry: ?[]u8 = null;
        defer if (implicit_entry) |p| allocator.free(p);
        if (!is_explicit_file and !tool_scripts.hasPackageScriptOrBin(allocator, cwd, command) and
            !tool_scripts.regularFileExists(allocator, cwd, command))
        {
            const implicit_suffixes = [_][]const u8{ ".js", ".mjs", ".cjs", ".ts", "/index.js", "/index.mjs", "/index.cjs", "/index.ts" };
            for (implicit_suffixes) |sfx| {
                const cand = try std.mem.concat(allocator, u8, &.{ command, sfx });
                defer allocator.free(cand);
                if (tool_scripts.regularFileExists(allocator, cwd, cand)) {
                    implicit_entry = try std.fs.path.resolve(allocator, &.{ cwd, cand });
                    break;
                }
            }
        }
        if (!is_explicit_file and implicit_entry == null and
            (tool_scripts.hasPackageScriptOrBin(allocator, cwd, command) or !tool_scripts.regularFileExists(allocator, cwd, command)))
        {
            if (env_files.items.len > 0) {
                try tool_dotenv.loadAndApply(allocator, cwd, .{
                    .env_files = env_files.items,
                    .skip_default_files = true,
                    .no_config = top_no_config,
                    .config_path = top_config_path,
                });
            }
            var ps_argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer ps_argv.deinit(allocator);
            try ps_argv.appendSlice(allocator, &.{ "home", "run", "run" });
            if (top_use_bun) try ps_argv.append(allocator, "--bun");
            if (top_silent) try ps_argv.append(allocator, "--silent");
            if (top_if_present) try ps_argv.append(allocator, "--if-present");
            try ps_argv.appendSlice(allocator, &.{ "--cwd", cwd, "--", command });
            while (iterator.next()) |arg| try ps_argv.append(allocator, arg);
            const code = try runSource(allocator, tool_scripts.package_script_driver_js, "home:package-script", ps_argv.items, false, false, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }
        const entry_path = if (implicit_entry) |p| try allocator.dupe(u8, p) else try std.fs.path.resolve(allocator, &.{ cwd, command });
        defer allocator.free(entry_path);
        try tool_dotenv.loadAndApply(allocator, cwd, .{
            .env_files = env_files.items,
            .no_env_file = top_no_env_file,
            .no_config = top_no_config,
            .config_path = top_config_path,
        });
        try maybeTypeCheckEntry(allocator, entry_path, check_cli, &init.minimal.environ, init.environ_map);
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "home");
        try argv.append(allocator, entry_path);
        while (iterator.next()) |arg| try argv.append(allocator, arg);
        if (top_preload_flag) {
            const driver = try buildPreloadedEntryDriver(allocator, cwd, top_preloads.items, "Home.startModule(process.argv[1])");
            defer allocator.free(driver);
            const code = try runSource(allocator, driver, entry_path, argv.items, false, true, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }
        if (top_preloads.items.len > 0) {
            var preload_driver: std.ArrayListUnmanaged(u8) = .empty;
            defer preload_driver.deinit(allocator);
            for (top_preloads.items) |mod_spec| {
                const mod_json = try std.json.Stringify.valueAlloc(allocator, mod_spec, .{});
                defer allocator.free(mod_json);
                try preload_driver.appendSlice(allocator, "Home.require(");
                try preload_driver.appendSlice(allocator, mod_json);
                try preload_driver.appendSlice(allocator, ");\n");
            }
            try preload_driver.appendSlice(allocator, "Home.runModule(process.argv[1]);\n");
            const code = try runSource(allocator, preload_driver.items, entry_path, argv.items, false, false, conditions.items, true);
            if (code != 0) std.process.exit(code);
            return;
        }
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
