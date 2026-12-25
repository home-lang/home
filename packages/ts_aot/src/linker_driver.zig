//! Parallel Content-Hash Cached Module Compiler & Native LLD Linker Driver (#1089, D017).
//!
//! Caches per-module `.o`/`.obj` outputs in `.home-cache/aot/` keyed by
//! `SHA-256(compiler_ver + target + opt_level + source)`, links them with
//! `libhome-aot-rt.a` using dead-section stripping (`-dead_strip` / `--gc-sections` / `/OPT:REF`),
//! ad-hoc signs Apple Silicon Mach-O binaries, and patches Windows PE GUI binaries (`--windows-gui`).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const ir = @import("ir.zig");
const opt_mod = @import("opt.zig");
const arm64_be = @import("backend_arm64.zig");
const x64_be = @import("backend_x64.zig");
const coff = @import("coff.zig");

pub const TargetTriple = enum {
    aarch64_macos,
    x86_64_macos,
    aarch64_linux,
    x86_64_linux,
    x86_64_windows,
    aarch64_windows,

    pub fn host() TargetTriple {
        return switch (builtin.os.tag) {
            .macos => if (builtin.cpu.arch == .aarch64) .aarch64_macos else .x86_64_macos,
            .windows => if (builtin.cpu.arch == .aarch64) .aarch64_windows else .x86_64_windows,
            else => if (builtin.cpu.arch == .aarch64) .aarch64_linux else .x86_64_linux,
        };
    }

    pub fn parse(s: []const u8) ?TargetTriple {
        if (std.mem.startsWith(u8, s, "aarch64-macos") or std.mem.startsWith(u8, s, "arm64-macos") or std.mem.startsWith(u8, s, "arm64-apple-darwin") or std.mem.startsWith(u8, s, "aarch64-apple-darwin")) return .aarch64_macos;
        if (std.mem.startsWith(u8, s, "x86_64-macos") or std.mem.startsWith(u8, s, "x86_64-apple-darwin") or std.mem.startsWith(u8, s, "x86_64-darwin")) return .x86_64_macos;
        if (std.mem.startsWith(u8, s, "aarch64-linux") or std.mem.startsWith(u8, s, "arm64-linux")) return .aarch64_linux;
        if (std.mem.startsWith(u8, s, "x86_64-linux") or std.mem.startsWith(u8, s, "amd64-linux")) return .x86_64_linux;
        if (std.mem.startsWith(u8, s, "x86_64-windows") or std.mem.startsWith(u8, s, "x86_64-pc-windows")) return .x86_64_windows;
        if (std.mem.startsWith(u8, s, "aarch64-windows") or std.mem.startsWith(u8, s, "arm64-windows")) return .aarch64_windows;
        return null;
    }

    pub fn zigTriple(self: TargetTriple) []const u8 {
        return switch (self) {
            .aarch64_macos => "aarch64-macos",
            .x86_64_macos => "x86_64-macos",
            .aarch64_linux => "aarch64-linux-gnu",
            .x86_64_linux => "x86_64-linux-gnu",
            .x86_64_windows => "x86_64-windows-msvc",
            .aarch64_windows => "aarch64-windows-msvc",
        };
    }

    pub fn objExt(self: TargetTriple) []const u8 {
        return if (self == .x86_64_windows or self == .aarch64_windows) "obj" else "o";
    }
};

pub const LinkOptions = struct {
    target: TargetTriple = TargetTriple.host(),
    opt_level: opt_mod.OptLevel = .O2,
    cache_dir: []const u8 = ".home-cache/aot",
    runtime_archive: ?[]const u8 = null,
    strip: bool = true,
    gc_sections: bool = true,
    windows_gui: bool = false,
};

pub const CachedObjectResult = struct {
    obj_path: []u8,
    content_hash: [64]u8,
    cache_hit: bool,

    pub fn deinit(self: *CachedObjectResult, allocator: std.mem.Allocator) void {
        allocator.free(self.obj_path);
    }
};

/// Compute deterministic SHA-256 cache key for a module or multi-file program object.
pub fn computeModuleHash(target: TargetTriple, level: opt_mod.OptLevel, source_bytes: []const u8) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("home-aot-v13\x00");
    hasher.update(target.zigTriple());
    hasher.update("\x00");
    hasher.update(@tagName(level));
    hasher.update("\x00");
    hasher.update(source_bytes);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0f];
    }
    return out;
}

/// Emit or restore a content-hashed `.o`/`.obj` file for `mod_ir` (atomic tmp+rename write).
pub fn emitCachedObject(
    allocator: std.mem.Allocator,
    io: Io,
    mod_ir: *const ir.ModuleIr,
    source_bytes: []const u8,
    source_file: []const u8,
    opts: LinkOptions,
) !CachedObjectResult {
    const hash = computeModuleHash(opts.target, opts.opt_level, source_bytes);
    Io.Dir.cwd().createDirPath(io, opts.cache_dir) catch {};
    const obj_path = try std.fmt.allocPrint(allocator, "{s}/mod_{s}.{s}", .{
        opts.cache_dir,
        hash[0..16],
        opts.target.objExt(),
    });
    errdefer allocator.free(obj_path);

    if (Io.Dir.cwd().access(io, obj_path, .{})) |_| {
        return .{ .obj_path = obj_path, .content_hash = hash, .cache_hit = true };
    } else |_| {}

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{s}", .{ obj_path, hash[16..24] });
    defer allocator.free(tmp_path);
    errdefer Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    switch (opts.target) {
        .aarch64_macos => {
            var be = arm64_be.Arm64SsaBackend.init(allocator, .macho);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
        .aarch64_linux => {
            var be = arm64_be.Arm64SsaBackend.init(allocator, .elf);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
        .aarch64_windows => {
            var be = arm64_be.Arm64SsaBackend.init(allocator, .coff);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
        .x86_64_linux => {
            var be = x64_be.X64SsaBackend.init(allocator, .sysv, .elf);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
        .x86_64_macos => {
            var be = x64_be.X64SsaBackend.init(allocator, .sysv, .macho);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
        .x86_64_windows => {
            var be = x64_be.X64SsaBackend.init(allocator, .win64, .coff);
            defer be.deinit();
            var r = try be.emitModuleObject(io, mod_ir, tmp_path, source_file);
            r.deinit(allocator);
        },
    }

    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), obj_path, io) catch {
        // Fallback if another concurrent process populated `obj_path` simultaneously.
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    };

    return .{ .obj_path = obj_path, .content_hash = hash, .cache_hit = false };
}

/// Link one or more module `.o` files with `libhome-aot-rt.a` into a standalone executable.
pub fn linkExecutable(
    allocator: std.mem.Allocator,
    io: Io,
    obj_paths: []const []const u8,
    out_exe: []const u8,
    opts: LinkOptions,
) !void {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);

    // Prefer host `cc` for native target (fast macOS/Linux link) or `zig cc` for cross-targets.
    const is_host = (opts.target == TargetTriple.host());
    if (is_host) {
        try argv.append(allocator, "cc");
    } else {
        try argv.append(allocator, "zig");
        try argv.append(allocator, "cc");
        try argv.append(allocator, "-target");
        try argv.append(allocator, opts.target.zigTriple());
    }

    for (obj_paths) |p| try argv.append(allocator, p);
    if (opts.runtime_archive) |rt_a| try argv.append(allocator, rt_a);

    if (opts.gc_sections) {
        if (opts.target == .aarch64_macos or opts.target == .x86_64_macos) {
            try argv.append(allocator, "-Wl,-dead_strip");
            try argv.append(allocator, "-Wl,-dead_strip_dylibs");
        } else if (opts.target == .aarch64_linux or opts.target == .x86_64_linux) {
            try argv.append(allocator, "-Wl,--gc-sections");
        }
    }
    if (opts.strip) {
        if (opts.target == .aarch64_linux or opts.target == .x86_64_linux) {
            try argv.append(allocator, "-s");
        } else if (opts.target == .aarch64_macos or opts.target == .x86_64_macos) {
            try argv.append(allocator, "-Wl,-S");
            try argv.append(allocator, "-Wl,-x");
        }
    }

    try argv.append(allocator, "-o");
    try argv.append(allocator, out_exe);

    const res = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        if (res.stderr.len > 0) std.debug.print("[home-link] {s}\n", .{res.stderr});
        return error.LinkFailed;
    }

    if (opts.target == .aarch64_macos and builtin.os.tag == .macos) {
        const sign = try std.process.run(allocator, io, .{
            .argv = &.{ "codesign", "--sign", "-", "--force", out_exe },
        });
        defer allocator.free(sign.stdout);
        defer allocator.free(sign.stderr);
    }

    if (opts.windows_gui and (opts.target == .x86_64_windows or opts.target == .aarch64_windows)) {
        const pe_bytes = try Io.Dir.cwd().readFileAlloc(io, out_exe, allocator, std.Io.Limit.limited(128 * 1024 * 1024));
        defer allocator.free(pe_bytes);
        if (coff.patchPeSubsystemGui(pe_bytes)) {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_exe, .data = pe_bytes });
        }
    }
}

test "linker_driver caches module .o by SHA-256 and links a real executable with libhome-aot-rt.a (#1089)" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const testing = std.testing;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    const cache_dir = "/tmp/home_aot_cache_1089";
    defer {
        const rm = std.process.run(testing.allocator, io, .{ .argv = &.{ "rm", "-rf", cache_dir } }) catch null;
        if (rm) |r| {
            testing.allocator.free(r.stdout);
            testing.allocator.free(r.stderr);
        }
    }
    {
        const rm = try std.process.run(testing.allocator, io, .{ .argv = &.{ "rm", "-rf", cache_dir } });
        testing.allocator.free(rm.stdout);
        testing.allocator.free(rm.stderr);
    }

    // Build minimal SSA `main()` returning 0.
    var mod = ir.ModuleIr.init(testing.allocator);
    defer mod.deinit();
    var f = try ir.FunctionIr.init(testing.allocator, "main", .i64_t);
    const bb0 = try f.addBlock();
    const z = try f.emit(bb0, .{ .id = 0, .op = .const_i64, .ty = .i64_t, .imm_i64 = 0 });
    _ = try f.emit(bb0, .{ .id = 0, .op = .ret, .ty = .void_t, .a = z });
    try mod.functions.append(testing.allocator, f);

    const opts = LinkOptions{ .cache_dir = cache_dir };
    var first = try emitCachedObject(testing.allocator, io, &mod, "return 0;", "main.ts", opts);
    defer first.deinit(testing.allocator);
    try testing.expect(!first.cache_hit);

    var second = try emitCachedObject(testing.allocator, io, &mod, "return 0;", "main.ts", opts);
    defer second.deinit(testing.allocator);
    try testing.expect(second.cache_hit);
    try testing.expectEqualStrings(&first.content_hash, &second.content_hash);

    // Link with dead-stripping against libhome-aot-rt.a if built, and execute!
    const rt_lib: ?[]const u8 = if (Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{})) |_|
        "zig-out/lib/libhome-aot-rt.a"
    else |_|
        null;

    const exe_out = "/tmp/home_aot_linked_1089";
    defer Io.Dir.cwd().deleteFile(io, exe_out) catch {};
    var link_opts = opts;
    link_opts.runtime_archive = rt_lib;
    try linkExecutable(testing.allocator, io, &.{first.obj_path}, exe_out, link_opts);

    const run = try std.process.run(testing.allocator, io, .{ .argv = &.{exe_out} });
    defer testing.allocator.free(run.stdout);
    defer testing.allocator.free(run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run.term);
}
