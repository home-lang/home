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

var g_tmp_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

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

    pub fn isWindows(self: TargetTriple) bool {
        return self == .x86_64_windows or self == .aarch64_windows;
    }

    pub fn objExt(self: TargetTriple) []const u8 {
        return if (self.isWindows()) "obj" else "o";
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
    lto: bool = false,
    /// Additional cache-key discriminator (e.g. trim/eval/keep policies & ABI flags).
    cache_salt: []const u8 = "",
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
    return computeModuleHashWithSalt(target, level, "", source_bytes);
}

/// Compute deterministic SHA-256 cache key incorporating trim/eval/keep policy salt.
pub fn computeModuleHashWithSalt(
    target: TargetTriple,
    level: opt_mod.OptLevel,
    cache_salt: []const u8,
    source_bytes: []const u8,
) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("home-aot-v16\x00");
    hasher.update(target.zigTriple());
    hasher.update("\x00");
    hasher.update(@tagName(level));
    hasher.update("\x00");
    hasher.update(cache_salt);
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
    const hash = computeModuleHashWithSalt(opts.target, opts.opt_level, opts.cache_salt, source_bytes);
    Io.Dir.cwd().createDirPath(io, opts.cache_dir) catch {};
    // Use 32 hex chars (128 bits) of SHA-256 to eliminate birthday-collision risk in large caches.
    const obj_path = try std.fmt.allocPrint(allocator, "{s}/mod_{s}.{s}", .{
        opts.cache_dir,
        hash[0..32],
        opts.target.objExt(),
    });
    errdefer allocator.free(obj_path);

    if (Io.Dir.cwd().access(io, obj_path, .{})) |_| {
        return .{ .obj_path = obj_path, .content_hash = hash, .cache_hit = true };
    } else |_| {}

    const tmp_seq = g_tmp_seq.fetchAdd(1, .monotonic);
    const pid_tag: u64 = if (@import("builtin").os.tag != .windows)
        @intCast(@as(i64, std.c.getpid()))
    else
        0;
    const rand_tag: u64 = @truncate(@as(u96, @bitCast(std.Io.Timestamp.now(io, .real).nanoseconds)));
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{s}.{x}.{x}.{x}", .{
        obj_path,
        hash[32..40],
        pid_tag,
        tmp_seq,
        rand_tag,
    });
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

    Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), obj_path, io) catch |rename_err| {
        Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        // Only treat rename failure as benign if another concurrent process populated `obj_path`.
        Io.Dir.cwd().access(io, obj_path, .{}) catch return rename_err;
    };

    return .{ .obj_path = obj_path, .content_hash = hash, .cache_hit = false };
}

/// Inspect Mach-O 64-bit load commands in-process to check if `LC_CODE_SIGNATURE` (`0x1D`)
/// is already present (modern Apple `ld64` automatically ad-hoc signs arm64 binaries, letting
/// us skip spawning `codesign`).
pub fn hasMachoCodeSignature(bytes: []const u8) bool {
    if (bytes.len < 32) return false;
    const magic = std.mem.readInt(u32, bytes[0..4], .little);
    if (magic != 0xfeedfacf) return false;
    const ncmds = std.mem.readInt(u32, bytes[16..20], .little);
    const sizeofcmds = std.mem.readInt(u32, bytes[20..24], .little);
    if (32 + @as(usize, sizeofcmds) > bytes.len) return false;
    var off: usize = 32;
    const end: usize = 32 + @as(usize, sizeofcmds);
    var i: u32 = 0;
    while (i < ncmds and off + 8 <= end) : (i += 1) {
        const cmd = std.mem.readInt(u32, bytes[off..][0..4], .little);
        const cmdsize = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        if (cmd == 0x1d) return true; // LC_CODE_SIGNATURE
        if (cmdsize < 8) break;
        off += cmdsize;
    }
    return false;
}

/// Build the linker driver command-line arguments for `opts.target`.
pub fn buildLinkArgv(
    allocator: std.mem.Allocator,
    obj_paths: []const []const u8,
    out_exe: []const u8,
    opts: LinkOptions,
) !std.ArrayListUnmanaged([]const u8) {
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer argv.deinit(allocator);

    // Prefer host `cc` for native target (fast macOS/Linux link) or `zig cc` for cross-targets.
    const is_host = (opts.target == TargetTriple.host());
    if (is_host) {
        try argv.append(allocator, "cc");
        // `cc` builds for the machine, which differs from the host target when an x64 compiler
        // runs on Apple Silicon under Rosetta.
        switch (opts.target) {
            .aarch64_macos => try argv.appendSlice(allocator, &.{ "-arch", "arm64" }),
            .x86_64_macos => try argv.appendSlice(allocator, &.{ "-arch", "x86_64" }),
            else => {},
        }
    } else {
        try argv.append(allocator, "zig");
        try argv.append(allocator, "cc");
        try argv.append(allocator, "-target");
        try argv.append(allocator, opts.target.zigTriple());
    }

    for (obj_paths) |p| try argv.append(allocator, p);
    if (opts.runtime_archive) |rt_a| try argv.append(allocator, rt_a);
    // The runtime archive uses libm, which Linux keeps apart from libc. It goes after the archive.
    if (opts.target == .aarch64_linux or opts.target == .x86_64_linux) try argv.append(allocator, "-lm");

    const is_windows = (opts.target == .x86_64_windows or opts.target == .aarch64_windows);
    // What the runtime archive imports besides kernel32, which every Windows program gets.
    if (is_windows) try argv.appendSlice(allocator, &.{ "-lbcrypt", "-ladvapi32", "-luserenv", "-lntdll", "-lws2_32" });
    const is_macos = (opts.target == .aarch64_macos or opts.target == .x86_64_macos);
    const is_linux = (opts.target == .aarch64_linux or opts.target == .x86_64_linux);

    if (opts.gc_sections) {
        if (is_macos) {
            try argv.append(allocator, "-Wl,-dead_strip");
            try argv.append(allocator, "-Wl,-dead_strip_dylibs");
        } else if (is_linux) {
            try argv.append(allocator, "-Wl,--gc-sections");
        } else if (is_windows) {
            try argv.append(allocator, "-Wl,/OPT:REF");
            try argv.append(allocator, "-Wl,/OPT:ICF");
        }
    }
    if (opts.strip) {
        if (is_linux) {
            try argv.append(allocator, "-s");
        } else if (is_macos) {
            try argv.append(allocator, "-Wl,-S");
            try argv.append(allocator, "-Wl,-x");
        } else if (is_windows) {
            try argv.append(allocator, "-Wl,/DEBUG:NONE");
        }
    }
    if (opts.lto) {
        try argv.append(allocator, "-flto");
    }
    if (opts.windows_gui and is_windows) {
        try argv.append(allocator, "-Wl,/SUBSYSTEM:WINDOWS");
    }

    try argv.append(allocator, "-o");
    try argv.append(allocator, out_exe);
    return argv;
}

/// Link one or more module `.o` files with `libhome-aot-rt.a` into a standalone executable.
pub fn linkExecutable(
    allocator: std.mem.Allocator,
    io: Io,
    obj_paths: []const []const u8,
    out_exe: []const u8,
    opts: LinkOptions,
) !void {
    var argv = try buildLinkArgv(allocator, obj_paths, out_exe, opts);
    defer argv.deinit(allocator);

    const res = try std.process.run(allocator, io, .{ .argv = argv.items });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        if (res.stderr.len > 0) std.debug.print("[home-link] {s}\n", .{res.stderr});
        return error.LinkFailed;
    }

    if (opts.target == .aarch64_macos and builtin.os.tag == .macos) {
        // Modern Apple ld64 automatically emits an ad-hoc LC_CODE_SIGNATURE on arm64;
        // inspect the header first and only invoke `codesign` if the signature is absent.
        const already_signed = blk: {
            const f = Io.Dir.cwd().openFile(io, out_exe, .{}) catch break :blk false;
            defer f.close(io);
            var hdr_buf: [16384]u8 = undefined;
            const n = f.readPositionalAll(io, &hdr_buf, 0) catch break :blk false;
            break :blk hasMachoCodeSignature(hdr_buf[0..n]);
        };
        if (!already_signed) {
            const sign = try std.process.run(allocator, io, .{
                .argv = &.{ "codesign", "--sign", "-", "--force", out_exe },
            });
            defer allocator.free(sign.stdout);
            defer allocator.free(sign.stderr);
            if (sign.term != .exited or sign.term.exited != 0) {
                if (sign.stderr.len > 0) std.debug.print("[home-codesign] {s}\n", .{sign.stderr});
                return error.CodesignFailed;
            }
        }
    }

    if (opts.windows_gui and (opts.target == .x86_64_windows or opts.target == .aarch64_windows)) {
        const pe_bytes = try Io.Dir.cwd().readFileAlloc(io, out_exe, allocator, std.Io.Limit.limited(128 * 1024 * 1024));
        defer allocator.free(pe_bytes);
        if (coff.patchPeSubsystemGui(pe_bytes)) {
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = out_exe, .data = pe_bytes });
        }
    }
}

/// The end-to-end tests below build programs for `TargetTriple.host()` and run them, on both Macs.
/// Apple Silicon can run them as x64 under Rosetta, with a runtime archive built for x64:
///   zig build home-aot-rt -Dtarget=x86_64-macos
///   zig build test -Dtarget=x86_64-macos -frosetta -Dfilter=ts_aot
/// Build `home-aot-rt` again without the target afterwards: both use the same path.
const can_run_compiled_programs = builtin.os.tag == .macos;

test "linker_driver caches module .o by SHA-256 and links a real executable with libhome-aot-rt.a (#1089)" {
    if (!can_run_compiled_programs) return error.SkipZigTest;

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

test "end-to-end AOT pipeline differential parity vs Node.js across fusion, NaN, scoping, classes, templates, for..of, Math, strings, closures, and multi-file init" {
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;
    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    // Ensure libhome-aot-rt.a is available for linking.
    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_diff_parity_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }

    const helper_src =
        \\console.log("init-helper");
        \\export function square(n: number): number {
        \\  return n * n;
        \\}
    ;
    const entry_src =
        \\import { square } from "./helper";
        \\
        \\class Box {
        \\  val = 10;
        \\  scale = 2.5;
        \\}
        \\
        \\function hypotSq(a: number, b: number): number {
        \\  return a * a + b * b;
        \\}
        \\
        \\function shiftSum(a: number, b: number): number {
        \\  return (a << 2) + (b << 3);
        \\}
        \\
        \\function fact(n: number): number {
        \\  if (n <= 1) return 1;
        \\  return n * fact(n - 1);
        \\}
        \\
        \\function scopingDemo(): number {
        \\  let x: number = 10;
        \\  {
        \\    let x: number = 20;
        \\    const y: number = x + 5;
        \\    console.log("inner", x, y);
        \\  }
        \\  {
        \\    const x: number = 99;
        \\    console.log("const-shadow", x);
        \\  }
        \\  let e: number = 7;
        \\  try {
        \\    throw 42;
        \\  } catch (e) {
        \\    console.log("caught", e);
        \\  }
        \\  return x + e;
        \\}
        \\
        \\function apply(cb: any, x: number): number {
        \\  return cb(x);
        \\}
        \\
        \\function addDef(a: number, b: number = 10): number {
        \\  return a + b;
        \\}
        \\
        \\function sumForOf(arr: number[]): number {
        \\  let s: number = 0;
        \\  for (const v of arr) {
        \\    s += v;
        \\  }
        \\  return s;
        \\}
        \\
        \\function nanDemo(x: number): number {
        \\  const nan = 0.0 / 0.0;
        \\  let bits: number = 0;
        \\  if (nan < x) bits += 1;
        \\  if (nan <= x) bits += 2;
        \\  if (nan > x) bits += 4;
        \\  if (nan >= x) bits += 8;
        \\  if (nan === nan) bits += 16;
        \\  if (nan !== nan) bits += 32;
        \\  if (nan) bits += 64;
        \\  const negZero = -0.0;
        \\  if (negZero) bits += 128;
        \\  return bits;
        \\}
        \\
        \\console.log("hypotSq", hypotSq(3, 4), "shiftSum", shiftSum(3, 5));
        \\console.log("fact", fact(10));
        \\console.log("scoping", scopingDemo());
        \\const b = new Box();
        \\console.log("box", b.val, b.scale);
        \\const nums = [10, 20, 30, 40, 50, 60, 70, 80, 90, 100];
        \\const last = nums.pop();
        \\console.log("forOf", sumForOf(nums), "popped", last, "len", nums.length);
        \\const sized = new Array(4).fill(5);
        \\sized[2] = 77;
        \\console.log("sized", sized.length, sized[0], sized[2]);
        \\const s1 = "hello " + "world";
        \\const s2 = `hello ${"world"}`;
        \\console.log("strEq", s1 === s2 ? 1 : 0, s1 !== s2 ? 1 : 0, s1.charCodeAt(0), s1.indexOf("world"), s1.slice(6, 11));
        \\console.log("strPred", s1.startsWith("hello") ? 1 : 0, s1.includes("orl") ? 1 : 0);
        \\console.log("floatOps", (3.7 | 0), (-4.8 | 0), 5.5 % 2.0);
        \\console.log("math", 2 ** 3, 3 ** 2, Math.hypot(3, 4), Math.round(3.5), Math.round(-3.5), Math.sign(-9), Math.min(9, 2, 7), Math.max(1, 8, 3));
        \\console.log("nanBits", nanDemo(1.5));
        \\console.log("defaults", addDef(5), addDef(5, 3));
        \\console.log("closures", apply((n: number) => n * 3, 14), apply(square, 7));
        \\const z0 = 0;
        \\console.log("nullish", z0 ?? 99);
        \\const fTern = 1 > 2 ? 10 : 2.5;
        \\console.log("mixedTern", fTern);
        \\
        \\// Wave 2 parity: BCE in-place array transform, pow2 mod, class extends/super, Number/Math, casts, rich string/array methods!
        \\function scaleInPlace(a: number[]): number {
        \\  for (let i = 0; i < a.length; i++) {
        \\    a[i] = a[i] * 2 + 1;
        \\  }
        \\  return a.length;
        \\}
        \\const bceArr = [1, 2, 3, 4, 5];
        \\scaleInPlace(bceArr);
        \\console.log("bce", bceArr.join(","), (-5) % 2, (-7) % 4, 7 % 4, (-16) / 4);
        \\
        \\class Animal {
        \\  legs = 4;
        \\  weight: number;
        \\  constructor(w: number) {
        \\    this.weight = w;
        \\  }
        \\  mass(): number {
        \\    return this.weight * 2;
        \\  }
        \\}
        \\class Dog extends Animal {
        \\  bonus = 3;
        \\  constructor(w: number) {
        \\    super(w + 1);
        \\  }
        \\  score(): number {
        \\    return super.mass() + this.legs + this.bonus;
        \\  }
        \\}
        \\const dog = new Dog(10);
        \\console.log("inherit", dog.legs, dog.weight, dog.mass(), dog.score());
        \\
        \\console.log("numPred",
        \\  Number.isNaN(NaN) ? 1 : 0, Number.isNaN(42) ? 1 : 0,
        \\  Number.isFinite(Infinity) ? 1 : 0, Number.isFinite(42.5) ? 1 : 0,
        \\  Number.isInteger(5.0) ? 1 : 0, Number.isInteger(5.25) ? 1 : 0,
        \\  isNaN(NaN) ? 1 : 0, isFinite(10.5) ? 1 : 0);
        \\console.log("math2", Math.fround(1.5), Math.cbrt(27), Math.expm1(0), Math.log1p(0));
        \\let pwr = 3;
        \\pwr **= 2;
        \\let greet = "hi";
        \\greet += "!";
        \\console.log("casts", String(42), String(true), Number("  12.5 "), +"3.25", Boolean(0) ? 1 : 0, Boolean(5) ? 1 : 0, pwr, greet, "ok=" + true);
        \\const rawStr = "  Home AOT  ";
        \\console.log("str2", rawStr.trim(), rawStr.trim().toUpperCase(), rawStr.trim().toLowerCase(), rawStr.trim().endsWith("AOT") ? 1 : 0, "ab".repeat(3), "abcdef".substring(4, 1));
        \\const xs = [10, 20, 30, 40];
        \\console.log("arr2", xs.indexOf(30), xs.indexOf(99), xs.includes(20) ? 1 : 0, xs.slice(1, 3).join("-"));
        \\xs.reverse();
        \\console.log("arrRev", xs.join(","));
        \\
        \\// Wave 3 parity: string switch/indexing/truthiness, field/elem ++/--, typed str/arr fields,
        \\// multi-arg push, spread, destructuring, capturing closures, curried calls, inline array HOFs,
        \\// parseInt/parseFloat, Array.isArray, rich str/arr built-ins, Math trig/hyp, Date/performance.now!
        \\const cmd = "st" + "art";
        \\let cmdCode = 0;
        \\switch (cmd) {
        \\  case "stop": cmdCode = 1; break;
        \\  case "start": cmdCode = 42; break;
        \\  default: cmdCode = -1; break;
        \\}
        \\class Profile {
        \\  name = "Alice";
        \\  count = 5;
        \\  tags = [10, 20];
        \\}
        \\const prof = new Profile();
        \\prof.count++;
        \\const oldCnt = prof.count--;
        \\prof.tags[1]++;
        \\prof.tags.push(30, 40);
        \\let charsOut = "";
        \\for (const ch of "hi!") charsOut += ch + "-";
        \\console.log("w3_str", cmdCode, prof.name.toUpperCase(), prof.count, oldCnt, prof.tags.join(","), "abc"[1], "abc".charAt(2), "abc".at(-1), charsOut, Boolean("") ? 1 : 0, Boolean("x") ? 1 : 0);
        \\
        \\const spreadArr = [...[1, 2], 99, ...[3, 4]];
        \\const [d0, d1, ...dRest] = spreadArr;
        \\const { name, count } = prof;
        \\console.log("w3_destr", d0, d1, dRest.join(":"), name, count);
        \\
        \\const factor = 7;
        \\function makeAdder(k: number) {
        \\  return (x: number) => x + k;
        \\}
        \\const add10 = makeAdder(10);
        \\const iifeVal = ((v: number) => v * 3)(14);
        \\console.log("w3_clo", apply((n: number) => n * factor, 6), add10(32), makeAdder(5)(12), iifeVal);
        \\
        \\const baseArr = [1, 2, 3, 4, 5, 6];
        \\const mapped = baseArr.map((v: number) => {
        \\  if (v % 2 === 0) return v * 10;
        \\  return v + factor;
        \\});
        \\const evens = baseArr.filter((v: number) => v % 2 === 0);
        \\const redSum = evens.reduce((acc: number, v: number) => acc + v * 2, 100);
        \\let feSum = 0;
        \\evens.forEach((v: number, idx: number) => { feSum += v + idx; });
        \\console.log("w3_hof", mapped.join(","), evens.join(","), redSum, feSum,
        \\  evens.every((v: number) => v > 0) ? 1 : 0,
        \\  evens.some((v: number) => v === 4) ? 1 : 0,
        \\  baseArr.find((v: number) => v > 3),
        \\  baseArr.findIndex((v: number) => v > 3));
        \\
        \\const shArr = [2, 3, 2, 4];
        \\const shifted = shArr.shift();
        \\shArr.unshift(8, 9);
        \\const catArr = shArr.concat([100, 200]);
        \\console.log("w3_arr", shifted, shArr.at(-1), shArr.lastIndexOf(2), catArr.join(","), Array.isArray(catArr) ? 1 : 0, Array.isArray(42) ? 1 : 0);
        \\console.log("w3_str2", "  hi ".trimStart(), "  hi ".trimEnd(), "banana".lastIndexOf("na"), "a-b-a".replace("a", "Z"), "a-b-a".replaceAll("a", "Z"), "7".padStart(3, "0"), "7".padEnd(3, "."));
        \\console.log("w3_num", parseInt("  0xffpx"), parseInt("101010", 2), parseFloat(" -3.25abc"), Number.parseInt("42"), Math.atan2(0, 1), Math.asin(0), Math.acos(1), Math.atan(0), Math.sinh(0), Math.cosh(0), Math.tanh(0));
        \\const bigN = 8192;
        \\console.log("w3_misc", Date.now() > 1700000000000 ? 1 : 0, performance.now() >= 0 ? 1 : 0, bigN === 8192 ? 1 : 0, bigN < 65536 ? 1 : 0);
        \\
        \\// Wave 4 parity: TS as/satisfies/! unwrapping, string lexicographical < <= > >= & localeCompare,
        \\// ||= &&= ??= short-circuiting, packed string[], str.split, sort (default + comparator), splice,
        \\// Map & Set, RFC-8259 JSON.stringify, Math.random, and build-time Thompson NFA /regex/.test()!
        \\const rawVal: unknown = 123;
        \\const unwrapped = ((rawVal as number)! satisfies number) + 7;
        \\console.log("w4_ts", unwrapped, "apple" < "banana" ? 1 : 0, "banana" > "apple" ? 1 : 0, "abc" <= "abc" ? 1 : 0, "zeta" >= "alpha" ? 1 : 0, "apple".localeCompare("banana") < 0 ? 1 : 0, "same".localeCompare("same"));
        \\
        \\class HitCounter {
        \\  hits = 0;
        \\  bump(v: number): number {
        \\    this.hits++;
        \\    return v;
        \\  }
        \\}
        \\const hc = new HitCounter();
        \\let la = 0;
        \\la ||= hc.bump(10);
        \\la ||= hc.bump(99);
        \\let lb = 5;
        \\lb &&= hc.bump(20);
        \\let lc = 0;
        \\lc &&= hc.bump(77);
        \\let ld = 42;
        \\ld ??= hc.bump(88);
        \\console.log("w4_logassign", la, lb, lc, ld, hc.hits);
        \\
        \\const words = "cherry,apple,banana,apple".split(",");
        \\const firstIdx = words.indexOf("apple");
        \\const lastIdx = words.lastIndexOf("apple");
        \\const hasBan = words.includes("banana") ? 1 : 0;
        \\words.sort();
        \\const upperWords = words.map((w: string) => w.toUpperCase());
        \\const splicedWords = words.splice(1, 2);
        \\console.log("w4_strarr", firstIdx, lastIdx, hasBan, upperWords.join("|"), splicedWords.join(","), words.join(","));
        \\
        \\const numsAsc = [40, 5, 100, -3, 12];
        \\numsAsc.sort((a: number, b: number) => a - b);
        \\const numsDesc = [40, 5, 100, -3, 12];
        \\numsDesc.sort((a: number, b: number) => b - a);
        \\const numsAbs = [-10, 3, -1, 7, -5];
        \\numsAbs.sort((a: number, b: number) => Math.abs(a) - Math.abs(b));
        \\const spNum = numsAsc.splice(1, 2);
        \\console.log("w4_sort", numsAsc.join(","), spNum.join(","), numsDesc.join(","), numsAbs.join(","));
        \\
        \\const m = new Map<string, number>();
        \\m.set("one", 10).set("two", 20).set("three", 30);
        \\const mDel = m.delete("two") ? 1 : 0;
        \\const mHas1 = m.has("one") ? 1 : 0;
        \\const mHas2 = m.has("two") ? 1 : 0;
        \\const s = new Set<number>();
        \\s.add(100);
        \\s.add(200);
        \\s.add(100);
        \\console.log("w4_mapset", m.get("one"), m.get("three"), m.size, mDel, mHas1, mHas2, s.size, s.has(200) ? 1 : 0, s.has(999) ? 1 : 0);
        \\m.clear();
        \\console.log("w4_mapclr", m.size);
        \\
        \\const rnd = Math.random();
        \\console.log("w4_json", JSON.stringify(42), JSON.stringify(true), JSON.stringify(NaN), JSON.stringify(Infinity), JSON.stringify("a\n\"b\"\\c"), JSON.stringify([1, 2, 3]), JSON.stringify(words), rnd >= 0 && rnd < 1 ? 1 : 0);
        \\
        \\const emailRx = /^[a-z0-9._-]+@[a-z0-9.-]+\.[a-z]{2,4}$/i;
        \\const wordRx = /\b(cat|dog|fox)\s+\d+\b/;
        \\const mlRx = /^beta$/m;
        \\const dotRx = /^a.+b$/s;
        \\const dynRx = new RegExp("^tool_\\d\\d$", "i");
        \\const redosRx = /^(a+)+b$/;
        \\console.log("w4_regex",
        \\  emailRx.test("Chris.Dev_1@Home-Lang.org") ? 1 : 0,
        \\  emailRx.test("bad@a.c") ? 1 : 0,
        \\  wordRx.test("the fox  99 jumps") ? 1 : 0,
        \\  wordRx.test("the fox99 jumps") ? 1 : 0,
        \\  mlRx.test("alpha\nbeta\ngamma") ? 1 : 0,
        \\  dotRx.test("a\nb") ? 1 : 0,
        \\  dynRx.test("TOOL_42") ? 1 : 0,
        \\  redosRx.test("aaaaaaaaaaaaaaaaaaaa") ? 1 : 0,
        \\  redosRx.test("aaaaaaaaaaaaaaaaaaaab") ? 1 : 0,
        \\  emailRx.ignoreCase ? 1 : 0,
        \\  mlRx.flags);
        \\
        \\// Wave 5 parity: mutable module globals across functions, compile-time typeof,
        \\// Object.keys/values/assign, recursive JSON.stringify(obj), object spread, in, for..in,
        \\// ES2023 immutable arrays, findLast/reduceRight, Set/Map insertion-order iteration,
        \\// regex search/replace, Number.toFixed/toString(radix), String.fromCharCode, ARM64 masks!
        \\let gCounter = 0;
        \\const gPrefix = "k_";
        \\const gMap = new Map<string, number>();
        \\function bumpGlobal(v: number): number {
        \\  gCounter++;
        \\  gMap.set(gPrefix + gCounter, v);
        \\  return gCounter;
        \\}
        \\function shadowGlobal(gCounter: number): number {
        \\  return gCounter * 10;
        \\}
        \\const gh1 = bumpGlobal(111);
        \\const gh2 = bumpGlobal(222);
        \\gCounter += 5;
        \\console.log("w5_glob", gh1, gh2, gCounter, shadowGlobal(3), gMap.get("k_1"), gMap.get("k_2"), Array.from(gMap.keys()).join(","), Array.from(gMap.values()).join(","));
        \\console.log("w5_typeof", typeof 42, typeof "hi", typeof true, typeof null, typeof undefined, typeof [1], typeof new Map(), typeof /abc/, typeof ((x: number) => x));
        \\
        \\const baseObj = { a: 10, b: 20 };
        \\const tag = "home";
        \\const extObj = { ...baseObj, b: 99, tag, nested: { ok: true, nums: [1, 2] } };
        \\const assignDst = { a: 1, b: 2, c: 3 };
        \\Object.assign(assignDst, baseObj);
        \\let inKeys = "";
        \\for (const k in extObj) inKeys += k + ":";
        \\console.log("w5_obj", Object.keys(extObj).join(","), Object.values(baseObj).join(","), assignDst.a, assignDst.b, assignDst.c, "tag" in extObj ? 1 : 0, "nope" in extObj ? 1 : 0, 1 in [10, 20] ? 1 : 0, 5 in [10, 20] ? 1 : 0, inKeys);
        \\console.log("w5_json_obj", JSON.stringify(extObj));
        \\
        \\const imm = [3, 1, 4, 1, 5, 9];
        \\const immRev = imm.toReversed();
        \\const immAsc = imm.toSorted((a: number, b: number) => a - b);
        \\const immSpl = imm.toSpliced(1, 3);
        \\const immWth = imm.with(-1, 99);
        \\const flVal = imm.findLast((v: number) => v % 2 === 1);
        \\const flIdx = imm.findLastIndex((v: number) => v % 2 === 1);
        \\const rrVal = [1, 2, 3].reduceRight((acc: number, v: number) => acc * 10 + v, 0);
        \\const uniqSet = new Set([5, 2, 5, 8, 2]);
        \\let setSum = 0;
        \\for (const sv of uniqSet) setSum = setSum * 10 + sv;
        \\const strSet = new Set(["beta", "alpha", "beta"]);
        \\console.log("w5_es2023", imm.join(","), immRev.join(","), immAsc.join(","), immSpl.join(","), immWth.join(","), flVal, flIdx, rrVal, setSum, Array.from(uniqSet).join(","), [...strSet].join("|"), Array.of(7, 8, 9).join(","), Array.from("abc").join("-"));
        \\
        \\console.log("w5_std",
        \\  String.fromCharCode(72, 105, 33),
        \\  "ab".concat("cd", "ef"),
        \\  "foo_123_bar".search(/\d+/),
        \\  "foo".search(/\d+/),
        \\  "a12b345c".replace(/\d+/, "#"),
        \\  "a12b345c".replace(/\d+/g, "#"),
        \\  "a12b345c".replaceAll(/\d+/g, "X"),
        \\  (3.14159).toFixed(2),
        \\  (255).toString(16),
        \\  (-42).toString(2),
        \\  Math.acosh(1),
        \\  Math.asinh(0),
        \\  Math.atanh(0),
        \\  Number.EPSILON > 0 ? 1 : 0);
        \\const optN = 255;
        \\console.log("w5_opt", Math.pow(7, 2), Math.pow(NaN, 0), Math.imul(6, 7), optN & -8, 12 | 3, 15 ^ 7, (1024 >> 2) >> 3);
        \\
        \\// Wave 6 parity: static class fields/methods, inherited getters/setters, instanceof,
        \\// rest params (...rest), labeled break/continue, optional chaining, nested arrays,
        \\// flat/flatMap, str.match(rx), TypedArrays, multi-block inlining, and ARM64 TBZ/TBNZ!
        \\class Rect {
        \\  static created = 0;
        \\  w: number;
        \\  h: number;
        \\  constructor(w: number, h: number) {
        \\    this.w = w;
        \\    this.h = h;
        \\  }
        \\  static make(w: number, h: number): Rect {
        \\    Rect.created++;
        \\    return new Rect(w, h);
        \\  }
        \\  get area(): number {
        \\    return this.w * this.h;
        \\  }
        \\  set width(v: number) {
        \\    this.w = v;
        \\  }
        \\}
        \\class Square extends Rect {
        \\  constructor(s: number) {
        \\    super(s, s);
        \\  }
        \\}
        \\const r1 = Rect.make(3, 4);
        \\const sq = new Square(5);
        \\const a1 = sq.area;
        \\sq.width = 7;
        \\console.log("w6_cls", Rect.created, r1.area, a1, sq.area,
        \\  sq instanceof Square ? 1 : 0,
        \\  sq instanceof Rect ? 1 : 0,
        \\  r1 instanceof Square ? 1 : 0,
        \\  [1] instanceof Array ? 1 : 0,
        \\  gMap instanceof Map ? 1 : 0,
        \\  uniqSet instanceof Set ? 1 : 0,
        \\  emailRx instanceof RegExp ? 1 : 0);
        \\class Untyped { v; constructor(v) { this.v = v; } }
        \\const u1 = new Untyped(7);
        \\console.log("w6_untyped", u1.v, u1.v + 1);
        \\
        \\function sumRest(base: number, ...nums: number[]): number {
        \\  let total = base;
        \\  for (const n of nums) total += n;
        \\  return total;
        \\}
        \\let lblAcc = 0;
        \\outer: for (let i = 0; i < 4; i++) {
        \\  for (let j = 0; j < 4; j++) {
        \\    if (j === 2) continue outer;
        \\    if (i === 2 && j === 1) break outer;
        \\    lblAcc = lblAcc * 10 + (i + j);
        \\  }
        \\}
        \\let blkVal = 1;
        \\doneBlk: {
        \\  blkVal = 42;
        \\  break doneBlk;
        \\  blkVal = 999;
        \\}
        \\const nullAny: any = null;
        \\const optArr = [10, 20, 30];
        \\console.log("w6_ctrl", sumRest(10, 1, 2, 3, 4), sumRest(50), lblAcc, blkVal, r1?.w, nullAny?.x ?? 99, optArr?.[1], nullAny?.[0] ?? 77);
        \\
        \\const mat = [[1, 2], [3, 4, 5]];
        \\let rowSum = 0;
        \\for (const row of mat) {
        \\  for (const cell of row) rowSum += cell;
        \\}
        \\const fm = [1, 2, 3].flatMap((x: number) => [x, x * 10]);
        \\const mAll = "x10y205z3".match(/\d+/g);
        \\const mOne = "x10y205".match(/\d+/);
        \\const i32a = new Int32Array(4);
        \\i32a[2] = 77;
        \\const f64a = new Float64Array([1.5, 2.5]);
        \\console.log("w6_arr", mat[1][2], rowSum, mat.flat().join(","), fm.join(","), mAll ? mAll.join(",") : "", mOne ? mOne.join(",") : "", i32a.join(","), f64a.join(","));
        \\
        \\function clampVal(x: number, lo: number, hi: number): number {
        \\  if (x < lo) return lo;
        \\  if (x > hi) return hi;
        \\  return x;
        \\}
        \\let bitScore = 0;
        \\for (let k = 0; k < 20; k++) {
        \\  if ((k & 1) === 0) bitScore += 1;
        \\  if ((k & 8) !== 0) bitScore += 10;
        \\}
        \\console.log("w6_opt", clampVal(-5, 0, 10), clampVal(5, 0, 10), clampVal(25, 0, 10), bitScore);
        \\
        \\// Wave 7 parity: spread call args (Math.min/max, arr.push, ...rest), for..of [k,v] Map/array destructuring,
        \\// inline Map/Set.forEach, typed & static JSON.parse, Object.is/hasOwn/freeze, 3-arg fill & copyWithin,
        \\// void op, Unicode codePointAt/fromCodePoint, toExponential/toPrecision, diamond if-conv, and sign-bit TBZ #63!
        \\const spNums = [42, -7, 19, 88, 3];
        \\const pushDst = [0];
        \\pushDst.push(1, ...[2, 3], 4);
        \\let mapIterOut = "";
        \\for (const [mk, mv] of gMap) mapIterOut += mk + "=" + mv + ";";
        \\let mapFeSum = 0;
        \\gMap.forEach((v: number) => { mapFeSum += v; });
        \\let setFeSum = 0;
        \\uniqSet.forEach((v: number) => { setFeSum += v; });
        \\let pairSum = 0;
        \\for (const [pa, pb] of [[10, 1], [20, 2], [30, 3]]) pairSum += pa * 10 + pb;
        \\console.log("w7_spread", Math.min(...spNums), Math.max(50, ...spNums), Math.min(...[2.5, -1.25, 4.0]), pushDst.join(","), sumRest(100, ...[5, 6, 7], 2), mapIterOut, mapFeSum, setFeSum, pairSum);
        \\
        \\const dynJsonArr = "[10, -2, 35]";
        \\const parsedNums: number[] = JSON.parse(dynJsonArr);
        \\const parsedStrs = JSON.parse("[\"hi\",\"bye\"]");
        \\const parsedText = JSON.parse("\"a\\nb\"") as string;
        \\const parsedNum = JSON.parse(" -42.5 ") as number;
        \\const fillArr = [1, 2, 3, 4, 5];
        \\fillArr.fill(9, 1, 4);
        \\const cwArr = [1, 2, 3, 4, 5];
        \\cwArr.copyWithin(0, 3, 5);
        \\const emoji = String.fromCodePoint(65, 0x1F600);
        \\console.log("w7_json", parsedNums.join(","), parsedStrs.join("|"), parsedText.length, parsedNum, JSON.parse("true") ? 1 : 0, fillArr.join(","), cwArr.join(","), emoji.codePointAt(1));
        \\
        \\const negZ = -0.0;
        \\const posZ = 0.0;
        \\const frozen = Object.freeze(baseObj);
        \\let signAcc = 0;
        \\for (let si = -3; si <= 3; si++) {
        \\  let pick = 0;
        \\  if (si < 0) { pick = -1; } else { pick = 1; }
        \\  signAcc += pick * (si >= 0 ? 10 : 1);
        \\}
        \\console.log("w7_misc", Object.is(NaN, NaN) ? 1 : 0, Object.is(posZ, negZ) ? 1 : 0, Object.is("hi", "hi") ? 1 : 0, Object.hasOwn(extObj, "tag") ? 1 : 0, Object.hasOwn(extObj, "nope") ? 1 : 0, frozen.a, typeof (void 0), (123456).toExponential(2), (3.14159).toPrecision(4), Math.floor(Math.floor(3.9)), signAcc);
        \\
        \\// Wave 8 parity: Error/TypeError/RangeError + instanceof + catch(e).name/message, ES2025 Set algebra,
        \\// Map([[k,v]]) & copy constructors, Object.entries/fromEntries, renamed/nested/rest destructuring + swap,
        \\// Thompson NFA str.split(rx, limit), float JSON.parse arrays, Number.isSafeInteger, BIC/ORN/EON/TST/CSETM!
        \\let errName = "";
        \\let errMsg = "";
        \\let errIsa = 0;
        \\try {
        \\  throw new TypeError("bad arg");
        \\} catch (e) {
        \\  errName = e.name;
        \\  errMsg = e.message;
        \\  errIsa = (e instanceof Error ? 1 : 0) * 10 + (e instanceof TypeError ? 1 : 0) * 2 + (e instanceof RangeError ? 1 : 0);
        \\}
        \\const setA = new Set([1, 2, 3]);
        \\const setB = new Set([3, 4, 5]);
        \\const setSub = new Set([1, 2]);
        \\const setDisj = new Set([8, 9]);
        \\const setCopy = new Set(setA);
        \\const initMap = new Map([["x", 11], ["y", 22]]);
        \\const copyMap = new Map(initMap);
        \\console.log("w8_err_set", errName, errMsg, errIsa, [...setA.union(setB)].join(","), [...setA.intersection(setB)].join(","), [...setA.difference(setB)].join(","), [...setA.symmetricDifference(setB)].join(","), setSub.isSubsetOf(setA) ? 1 : 0, setA.isSupersetOf(setSub) ? 1 : 0, setA.isDisjointFrom(setDisj) ? 1 : 0, setCopy.size, copyMap.get("x") + copyMap.get("y"));
        \\
        \\const richObj = { a: 10, b: 20, c: 30, inner: { u: 7, v: 8 } };
        \\const { a: renA, inner: { u: inU, v: inV }, missing = 99, ...restRich } = richObj;
        \\let swA = 100;
        \\let swB = 200;
        \\[swA, swB] = [swB, swA];
        \\let oeOut = "";
        \\for (const [ok, ov] of Object.entries({ tag: "hi", count: 5 })) oeOut += ok + ":" + ov + ";";
        \\const fromEnt = Object.fromEntries([["p", 3], ["q", 4]]);
        \\const rxParts = "a1b22c333d".split(/\d+/);
        \\const limParts = "one,two,three,four".split(",", 2);
        \\const fJson = JSON.parse("[1.5, -2.25, 4.0]");
        \\let bitTest = (10 & ~6) + (10 | ~6) + (10 ^ ~6) + (((10 & 6) !== 0) ? 1 : 0) + (!(3 < 2) ? 10 : 0);
        \\console.log("w8_dest_rx", renA, inU, inV, missing, restRich.b, restRich.c, swA, swB, oeOut, fromEnt.p + fromEnt.q, rxParts.join("-"), limParts.join("|"), fJson[0] + fJson[1] + fJson[2], Number.isSafeInteger(42) ? 1 : 0, Number.isSafeInteger(1.5) ? 1 : 0, bitTest, Number(" 12.5 "));
        \\
        \\// Wave 9 parity: stable ES2019 merge-insertion sort (>16 elems + string tie stability), splice/toSpliced insertion,
        \\// encodeURIComponent/decodeURIComponent/encodeURI/decodeURI/btoa/atob, Array.from(src, mapFn),
        \\// Map.groupBy, param & callback destructuring, non-neg div/mod strength reduction, and UBFX/FNMUL!
        \\function sumPair([pa, pb]: number[]): number { return pa + pb; }
        \\const bigSort = Array.from({ length: 20 }, (_: any, idx: number) => 20 - idx);
        \\bigSort.sort((a: number, b: number) => a - b);
        \\const w9Words = ["pear", "fig", "kiwi", "plum", "ape"];
        \\w9Words.sort((a: string, b: string) => a.length - b.length);
        \\const spIns = [1, 2, 3, 4];
        \\const spRemoved = spIns.splice(1, 2, 90, 91, 92);
        \\const toSp = [10, 20, 30].toSpliced(1, 1, 77, 88);
        \\const squares = Array.from({ length: 5 }, (_: any, idx: number) => idx * idx);
        \\const mappedFrom = Array.from([1, 2, 3], (v: number) => v * 10);
        \\const grouped = Map.groupBy([1, 2, 3, 4, 5, 6], (n: number) => (n % 2 === 0 ? "even" : "odd"));
        \\const pairMapped = [[1, 2], [3, 4], [5, 6]].map(([x, y]) => x * 10 + y);
        \\const encUri = encodeURIComponent("a b/c?x=1");
        \\const b64Val = btoa("Home AOT!");
        \\const rgbVal = 0x12AB34;
        \\const greenCh = (rgbVal >>> 8) & 0xFF;
        \\console.log("w9_std", bigSort[0], bigSort[19], w9Words.join(","), spIns.join(","), spRemoved.join(","), toSp.join(","), squares.join(","), mappedFrom.join(","), grouped.get("even").join(","), grouped.get("odd").join(","), sumPair([17, 25]), pairMapped.join(","), encUri, decodeURIComponent(encUri), encodeURI("https://x.io/a b"), b64Val, atob(b64Val), greenCh, -(3.5 * 4.0), Math.floor(bigSort.length / 4), bigSort.length % 4);
        \\
        \\// Wave 10 parity: native UTC Date, structuredClone deep isolation, RegExp.exec, multi-arg/scalar concat,
        \\// String startsWith/endsWith/includes/indexOf position arg, subarray, Object.getOwnPropertyNames,
        \\// static computed keys, opt.zig affine cmp / mask absorption, and ARM64 UBFIZ/MNEG/FNMSUB!
        \\function w10Run(x: number, b: number, fa: number, fb: number, fc: number): string {
        \\  const utcMs = Date.UTC(2026, 6, 4, 12, 34, 56, 789);
        \\  const d1 = new Date(utcMs);
        \\  const d2 = new Date("2024-02-29T23:59:59.500Z");
        \\  const parsedLeap = Date.parse("2024-02-29T23:59:59.500Z");
        \\  const orig = { tag: "orig", nums: [1, 2, 3], inner: { v: 10 } };
        \\  const cloned = structuredClone(orig);
        \\  cloned.nums.push(99);
        \\  cloned.inner.v = 777;
        \\  const mOrig = new Map<string, number>([["a", 1], ["b", 2]]);
        \\  const mClone = structuredClone(mOrig);
        \\  mClone.set("c", 3);
        \\  const exM = /[a-z]+\d+/.exec("123 foo99 bar");
        \\  const catMulti = [1, 2].concat([3, 4], 5, [6], 7);
        \\  const catEmpty = [10, 20].concat();
        \\  const s = "hello world";
        \\  const subArr = new Int32Array([10, 20, 30, 40, 50]).subarray(1, 4);
        \\  const ck = "alpha";
        \\  const dynObj = { [ck]: 10, ["x" + "y"]: 20 };
        \\  const ownNames = Object.getOwnPropertyNames(dynObj);
        \\  const ubfiz = (x & 0xF) << 4;
        \\  const mneg = -(x * b);
        \\  const fnmsub = fa * fb - fc;
        \\  const aff = ((x + 10) === 52 ? 1 : 0) + ((-x) !== -7 ? 2 : 0) + ((x | 0xFF) & 0x0F);
        \\  return [
        \\    d1.toISOString(),
        \\    String(d1.getTime() === utcMs ? 1 : 0),
        \\    String(d1 instanceof Date ? 1 : 0),
        \\    `${d1.getUTCFullYear()}-${d1.getUTCMonth()}-${d1.getUTCDate()}-${d1.getUTCDay()}-${d1.getUTCHours()}-${d1.getUTCMinutes()}-${d1.getUTCSeconds()}-${d1.getUTCMilliseconds()}`,
        \\    d2.toISOString(),
        \\    String(d2.valueOf() === parsedLeap ? 1 : 0),
        \\    `${orig.nums.length}/${cloned.nums.length}/${orig.inner.v}/${cloned.inner.v}/${mOrig.size}/${mClone.size}`,
        \\    exM ? exM[0] : "",
        \\    catMulti.join(","),
        \\    catEmpty.join(","),
        \\    `${s.startsWith("world", 6) ? 1 : 0}${s.startsWith("hello", 1) ? 1 : 0}${s.endsWith("hello", 5) ? 1 : 0}${s.endsWith("world", 5) ? 1 : 0}${s.includes("o", 5) ? 1 : 0}${s.includes("o", 8) ? 1 : 0}`,
        \\    `${s.indexOf("o", 5)}/${s.indexOf("o", 8)}/${"hello".indexOf("e", -3)}`,
        \\    `${subArr[0]},${subArr[1]},${subArr[2]}`,
        \\    `${ownNames.join(",")}:${dynObj.alpha + dynObj.xy}`,
        \\    `${ubfiz}/${mneg}/${fnmsub}/${aff}`,
        \\  ].join("|");
        \\}
        \\console.log("w10_all", w10Run(42, 3, 3.0, 7.0, 5.0));
        \\
        \\// TextEncoder/TextDecoder UTF-8, Math.f16round, RegExp.escape, isWellFormed/toWellFormed,
        \\// Date UTC setters, fromCharCode/fromCodePoint spread, zero-alloc entries/keys/values loops,
        \\// select distribution, bitwise factoring, and SBFX/CINC/CNEG/CINV/MVN-shifted codegen!
        \\function stdBuiltinsAndCodegen(x: number, y: number): string {
        \\  const enc = new TextEncoder();
        \\  const dec = new TextDecoder();
        \\  const bytes = enc.encode("Hi!€");
        \\  const roundTrip = dec.decode(bytes);
        \\  const f16 = Math.f16round(1.337);
        \\  const rxEsc = RegExp.escape("a.b+c? (1)");
        \\  const wf = "ok€".isWellFormed() ? 1 : 0;
        \\  const wfStr = "ok€".toWellFormed();
        \\  const codes = [72, 101, 108, 108, 111];
        \\  const fromSpread = String.fromCharCode(...codes) + ":" + String.fromCodePoint(...[72, 105, 33]);
        \\  const d = new Date(Date.UTC(2026, 6, 4, 12, 34, 56, 789));
        \\  d.setUTCFullYear(2030);
        \\  d.setUTCMonth(0);
        \\  d.setUTCDate(15);
        \\  d.setUTCHours(9);
        \\  d.setUTCMinutes(30);
        \\  d.setUTCSeconds(45);
        \\  d.setUTCMilliseconds(123);
        \\  let entOut = "";
        \\  for (const [idx, val] of ["a", "b", "c"].entries()) entOut += `${idx}=${val};`;
        \\  let keySum = 0;
        \\  for (const k of [10, 20, 30].keys()) keySum += k;
        \\  let valSum = 0;
        \\  for (const v of [10, 20, 30].values()) valSum += v;
        \\  const mp = new Map<string, number>([["p", 7], ["q", 8]]);
        \\  let mpOut = "";
        \\  for (const [mk, mv] of mp.entries()) mpOut += `${mk}:${mv};`;
        \\  const selDist = ((y > 0 ? 10 : 20) === 10 ? 1 : 0) + ((y > 0 ? 10 : 20) + 5);
        \\  const bitFac = ((x & 0x0F) | (x & 0xF0)) + (-(x - y));
        \\  const condAlu = (y > 0 ? y + 1 : y) + (y > 0 ? -y : y) + (y < 0 ? y : ~y) + (~(y << 2));
        \\  return [
        \\    `${enc instanceof TextEncoder ? 1 : 0}${dec instanceof TextDecoder ? 1 : 0}`,
        \\    `${bytes.length}:${roundTrip}`,
        \\    String(f16),
        \\    rxEsc,
        \\    `${wf}:${wfStr}`,
        \\    fromSpread,
        \\    d.toISOString(),
        \\    `${entOut}${keySum}/${valSum}/${mpOut}`,
        \\    `${selDist}/${bitFac}/${condAlu}`,
        \\  ].join("|");
        \\}
        \\console.log("std_builtins_codegen", stdBuiltinsAndCodegen(0x12A, 5));
        \\
        \\// URL, URLSearchParams, ArrayBuffer/DataView, multi-depth flat, two's-complement/absorption opt, and 2-reg CSINC/CSNEG/FCMP #0.0!
        \\function urlDataViewAndOpt(x: number, y: number, f: number): string {
        \\  const u = new URL("/api/v1?b=2&a=hello+world&a=3#sec", "https://user:pass@example.com:8443/old/page");
        \\  const up = u.searchParams;
        \\  const p = new URLSearchParams("b=2&a=hello+world&a=3");
        \\  p.append("c", "x y");
        \\  p.set("b", "99");
        \\  p.sort();
        \\  const pBefore = `${p.size}:${p.has("a") ? 1 : 0}:${p.get("a")}:${p.getAll("a").join(",")}:${p.toString()}`;
        \\  p.delete("a");
        \\  const pObj = new URLSearchParams({ k1: "v1", k2: "v2" });
        \\  const buf = new ArrayBuffer(16);
        \\  const dv = new DataView(buf);
        \\  dv.setInt8(0, -42);
        \\  dv.setUint8(1, 200);
        \\  dv.setInt16(2, -1234, false);
        \\  dv.setUint16(4, 0xABCD, true);
        \\  dv.setInt32(6, -100000, true);
        \\  dv.setFloat32(10, 1.5, true);
        \\  const buf2 = new ArrayBuffer(8);
        \\  const dv2 = new DataView(buf2);
        \\  dv2.setFloat64(0, 3.141592653589793, true);
        \\  const deepFlat = [[[1, 2], [3]], [[4, 5]]].flat(2);
        \\  const optVals = ((~x) + 1) + ((-y) - 1) + (x & (x | y)) + ((~x) ^ (~y)) + (x - (x - y)) + (Math.min(x, y) <= x ? 1 : 0);
        \\  const cs2 = (y > 0 ? x : y + 1) + (y < 0 ? -x : y) + (f > 0.0 ? 10 : 20);
        \\  return [
        \\    `${u instanceof URL ? 1 : 0}${p instanceof URLSearchParams ? 1 : 0}${buf instanceof ArrayBuffer ? 1 : 0}${dv instanceof DataView ? 1 : 0}${ArrayBuffer.isView(dv) ? 1 : 0}`,
        \\    `${u.protocol}|${u.username}|${u.password}|${u.hostname}|${u.port}|${u.host}|${u.origin}|${u.pathname}|${u.search}|${u.hash}|${u.href}|${up.get("a")}`,
        \\    `${pBefore}|${p.size}:${p.toString()}|${pObj.toString()}`,
        \\    `${buf.byteLength}:${dv.byteLength}:${dv.getInt8(0)}:${dv.getUint8(1)}:${dv.getInt16(2, false)}:${dv.getUint16(4, true)}:${dv.getInt32(6, true)}:${dv.getFloat32(10, true)}:${dv2.getFloat64(0, true)}`,
        \\    deepFlat.join(","),
        \\    `${optVals}/${cs2}`,
        \\  ].join("##");
        \\}
        \\console.log("url_dataview_opt", urlDataViewAndOpt(42, 7, 2.5));
    ;

    const helper_path = dir ++ "/helper.ts";
    const entry_path = dir ++ "/entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = helper_path, .data = helper_src });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = entry_src });

    // 1. Run with Node.js (needs .ts specifier for ESM import in Node)
    const node_entry_src = try std.mem.replaceOwned(u8, alloc, entry_src, "\"./helper\"", "\"./helper.ts\"");
    defer alloc.free(node_entry_src);
    const node_entry_path = dir ++ "/node_entry.mts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = node_entry_path, .data = node_entry_src });

    const node_run = try std.process.run(alloc, io, .{ .argv = &.{ "node", node_entry_path } });
    defer alloc.free(node_run.stdout);
    defer alloc.free(node_run.stderr);
    if (node_run.term != .exited or node_run.term.exited != 0) {
        std.debug.print("node failed: {s}\n", .{node_run.stderr});
    }
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, node_run.term);

    // 2. Compile with our full AOT pipeline and execute natively!
    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    var combined: std.ArrayListUnmanaged(u8) = .empty;
    defer combined.deinit(alloc);
    for (graph.init_order.items) |mid| {
        const m = &graph.modules.items[mid];
        try combined.appendSlice(alloc, m.path);
        try combined.append(alloc, 0);
        try combined.appendSlice(alloc, m.source);
        try combined.append(alloc, 0);
    }

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, combined.items, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/parity_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    // Byte-for-byte stdout differential parity against Node.js!
    try testing.expectEqualStrings(node_run.stdout, aot_run.stdout);
}

test "AOT end-to-end compile-time TypeScript enum folding (numeric, negative, and string enums)" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const dir = "/tmp/home_aot_enum_test";
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\enum Status {
        \\  Pending,
        \\  Active = 10,
        \\  Done,
        \\  Failed = -1,
        \\}
        \\enum Dir {
        \\  Up = "UP",
        \\  Down = "DOWN",
        \\}
        \\const redosRx = /^(a+)+b$/;
        \\console.log(Status.Pending, Status.Active, Status.Done, Status.Failed, Dir.Up, Dir.Down, Status.Done + Status.Active, redosRx.test("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") ? 1 : 0, redosRx.test("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab") ? 1 : 0);
    ;
    const entry_path = dir ++ "/enum_entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/enum_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);
    try testing.expectEqualStrings("0 10 11 -1 UP DOWN 21 0 1\n", aot_run.stdout);
}

test "AOT Wave 10 parity: mutable closure cells, try/finally, float div, 32-bit bitwise, polymorphic dispatch, and console.log" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_wave10_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\class Animal {
        \\  name: string;
        \\  constructor(name: string) { this.name = name; }
        \\  speak(): string { return this.name + ":..."; }
        \\}
        \\class Dog extends Animal {
        \\  constructor(name: string) { super(name); }
        \\  speak(): string { return this.name + ":woof"; }
        \\}
        \\function callSpeak(a: Animal): string {
        \\  return a.speak();
        \\}
        \\function isDog(a: Animal): boolean {
        \\  return a instanceof Dog;
        \\}
        \\function testTryFinally(): number {
        \\  let log = 0;
        \\  function inner(): number {
        \\    try {
        \\      log += 1;
        \\      return 42;
        \\    } finally {
        \\      log += 10;
        \\    }
        \\  }
        \\  const r = inner();
        \\  return r + log;
        \\}
        \\function testClosureCell(): number {
        \\  let c = 0;
        \\  const inc = () => { c += 1; return c; };
        \\  const a = inc();
        \\  const b = inc();
        \\  c += 10;
        \\  const d = inc();
        \\  return a * 1000 + b * 100 + d;
        \\}
        \\const a1 = new Animal("cat");
        \\const d1 = new Dog("rex");
        \\console.log(callSpeak(a1), callSpeak(d1), isDog(a1), isDog(d1));
        \\console.log(testTryFinally(), testClosureCell());
        \\console.log(5 / 2, (-1) >>> 0, (0x80000000 | 0), 1 << 32);
        \\console.log(true, false, [1, 2, 3], Object.keys([10, 20]));
        \\console.log(Math.sign(NaN), Math.sign(-5), Math.sign(0), Math.sign(5));
    ;
    const entry_path = dir ++ "/wave10_entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/wave10_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected =
        \\cat:... rex:woof false true
        \\53 1213
        \\2.5 4294967295 -2147483648 1
        \\true false [ 1, 2, 3 ] [ '0', '1' ]
        \\NaN -1 0 1
        \\
    ;
    try testing.expectEqualStrings(expected, aot_run.stdout);
}

test "AOT native binary matches Node.js on fractional constructor arguments and number-returning methods" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_ctor_args_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\class Rect {
        \\  w: number;
        \\  h: number;
        \\  constructor(w: number, h: number) { this.w = w; this.h = h; }
        \\  get area(): number { return this.w * this.h; }
        \\  perimeter(): number { return 2 * (this.w + this.h); }
        \\}
        \\class Square extends Rect {
        \\  constructor(s: number) { super(s, s); }
        \\}
        \\class Plain extends Rect {}
        \\class Untyped { v; constructor(v) { this.v = v; } }
        \\class Base {
        \\  k: number;
        \\  constructor(k: number) { this.k = k; }
        \\  score(): number { return 3; }
        \\}
        \\class Scaled extends Base {
        \\  constructor(k: number) { super(k); }
        \\  score(): number { return this.k * 2; }
        \\}
        \\class Uses {
        \\  item: number;
        \\  ch: string;
        \\  code: number;
        \\  rep: string;
        \\  part: string;
        \\  bits: number;
        \\  sum: number;
        \\  label: string;
        \\  len: number;
        \\  constructor(i: number, xs: number[], s: string) {
        \\    this.item = xs[i];
        \\    xs[i] = 90;
        \\    this.ch = s[i] + s.charAt(i);
        \\    this.code = s.charCodeAt(i);
        \\    this.rep = "ab".repeat(i);
        \\    this.part = s.slice(i) + "|" + s.substring(i, i + 1);
        \\    this.bits = (i << 2) | 1;
        \\    let t = 0;
        \\    for (let j = 0; j < i; j++) t += j + i;
        \\    this.sum = t;
        \\    this.label = `i=${i}`;
        \\    this.len = new Array(i).length;
        \\  }
        \\  index(): number { return this.sum - 4; }
        \\}
        \\function outer(b: Base): number { return scoreOf(b) + 1; }
        \\function scoreOf(b: Base): number { return b.score(); }
        \\function widthOf(r: Rect): number { return r.w; }
        \\const r = new Rect(1.5, 3);
        \\console.log(r.w, r.h, r.area, r.perimeter(), widthOf(r));
        \\const side = 2.5;
        \\const sq = new Square(side);
        \\console.log(sq.w, sq.area, new Plain(0.5, 4).area, new Square(1.25).perimeter());
        \\console.log(new Rect(3, 4).area, new Rect(-7, 2).w, new Rect(1 / 4, 8).area);
        \\console.log(new Untyped(1.5).v, new Untyped(7).v);
        \\console.log(scoreOf(new Base(1)), scoreOf(new Scaled(1.25)), outer(new Scaled(0.25)));
        \\const xs = [10, 20, 30, 40];
        \\const u = new Uses(2, xs, "hello");
        \\console.log(u.item, xs[2], u.ch, u.code, u.rep, u.part, u.bits, u.sum, u.label, u.len);
        \\console.log(xs[u.index()], "hello"[u.index()], xs[u.len]);
        \\function heightOf(r: Rect): number { return r.h; }
        \\function applyTo(cb: (r: Rect) => number, r: Rect): number { return cb(r); }
        \\function doubled(r: Rect): number { const k = 2; const g = (q: Rect): number => q.h * k; return g(r); }
        \\console.log(heightOf(new Rect(1, 2.5)), applyTo(heightOf, new Rect(1, 5)), doubled(new Rect(1, 3)));
        \\class Vec {
        \\  x: number;
        \\  constructor(x: number) { this.x = x; }
        \\  scale(k: number): number { return this.x * k; }
        \\  echo(k: number): number { return k; }
        \\  static twice(k: number): number { return k * 2; }
        \\  set val(v: number) { this.x = v; }
        \\  get raw() { return this.x; }
        \\  plus(k: number): Vec { return new Vec(this.x + k); }
        \\}
        \\function same(n: number): number { return n; }
        \\function through(n: number): number { return same(n); }
        \\function preset(n: number = 1.5): number { return n; }
        \\function countdown(n: number, acc: number): number { return n === 0 ? acc : countdown(n - 1, acc + 0.5); }
        \\function upTo(n: number): number { let s = 0; for (let i = 0; i < n; i++) s += i; return s; }
        \\function label(n: number): string { switch (n) { case 1: return "one"; case 2.5: return "half"; default: return "no" + n; } }
        \\function letter(s: string, n: number): string { return s.repeat(n) + s.charAt(n) + s.slice(n); }
        \\function call(cb: (n: number) => number, n: number): number { return cb(n); }
        \\function inc(n: number): number { return n + 1; }
        \\function capture(): number { const k = 2; const g = (n: number) => n * k; const y = 1.5; return g(y) + g(1); }
        \\const third = 1.25;
        \\const fracs = [1.5, 2.5];
        \\const dbl = (n: number): number => n * 2;
        \\const vec = new Vec(2);
        \\console.log(vec.scale(1.5), vec.scale(third), vec.echo(2.5), Vec.twice(third), vec.plus(0.25).x);
        \\vec.val = 7; console.log(vec.x, vec.raw); vec.val = 0.5; console.log(vec.x, vec.raw);
        \\console.log(through(third), same(fracs[1]), preset(), preset(2), countdown(4, 0), upTo(4.5), upTo(3));
        \\for (const f of fracs) console.log(same(f));
        \\console.log(label(1), label(2.5), label(7), letter("xyz", 4 / 2));
        \\console.log(dbl(third), call(dbl, 4), inc(third), call(inc, 4), capture());
    ;
    const entry_path = dir ++ "/ctor_args_entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/ctor_args_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected =
        \\1.5 3 4.5 9 1.5
        \\2.5 6.25 2 5
        \\12 -7 2
        \\1.5 7
        \\3 2.5 1.5
        \\30 90 ll 108 abab llo|l 9 5 i=2 2
        \\20 e 90
        \\2.5 5 6
        \\3 2.5 2.5 2.5 2.25
        \\7 7
        \\0.5 0.5
        \\1.25 2.5 1.5 2 2 10 3
        \\1.5
        \\2.5
        \\one half no7 xyzxyzzz
        \\2.5 8 2.25 5 5
        \\
    ;
    try testing.expectEqualStrings(expected, aot_run.stdout);
}

/// Compile `src` for this machine, run it, and compare what it prints with `expected`.
fn expectNativeOutput(name: []const u8, src: []const u8, expected: []const u8) !void {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_native_output_test";
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const exe_out = try compileNative(dir, src);
    const run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(run.stdout);
    defer alloc.free(run.stderr);
    testing.expectEqualStrings(expected, run.stdout) catch |err| {
        std.debug.print("program: {s}, ended with {any}\n", .{ name, run.term });
        return err;
    };
    try testing.expect(run.term == .exited and run.term.exited == 0);
}

/// Compiles a program in the new directory `dir`, and returns the path of the executable.
fn compileNative(comptime dir: []const u8, src: []const u8) ![]const u8 {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    const entry_path = dir ++ "/entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");
    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{ .cache_dir = dir ++ "/cache", .runtime_archive = "zig-out/lib/libhome-aot-rt.a" };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);
    const exe_out = dir ++ "/bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);
    return exe_out;
}

test "AOT native binary matches Node.js on timers and parameters taken apart" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    try expectNativeOutput("timers",
        \\function tick() { console.log("tick"); }
        \\const never = setTimeout(() => console.log("never"), 5);
        \\setTimeout(() => { console.log("c"); setTimeout(tick, 1); }, 40.5);
        \\setTimeout(() => console.log("b"), 20);
        \\setTimeout(() => console.log("a"));
        \\queueMicrotask(() => console.log("micro"));
        \\clearTimeout(never);
        \\const wait = { ms: 30 };
        \\let n = 0;
        \\setTimeout(() => { n++; console.log("n", n); }, wait.ms);
        \\console.log("start");
    , "start\nmicro\na\nb\nn 1\nc\ntick\n");
    try expectNativeOutput("parameters",
        \\function f({ a, b }: any, c: string, d: string) { return a + ":" + b + ":" + c + ":" + d; }
        \\console.log(f(JSON.parse('{"a":"x","b":"y"}'), "c", "d"));
    , "x:y:c:d\n");
}

test "AOT native binary matches Node.js on functions in constants that other functions call" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const io = std.testing.io;
    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    try expectNativeOutput("function constants",
        \\const twice = (x: number) => x * 2;
        \\function run(n: number) { return twice(n) + 1; }
        \\const half = (n: number) => n / 2;
        \\const shout = (s: string, mark = "!") => s + mark;
        \\class Greeter {
        \\  name: string;
        \\  constructor(name: string) { this.name = name; }
        \\  greet() { return shout(this.name) + shout("ho", "?"); }
        \\}
        \\const factorial = (n: number): number => n <= 1 ? 1 : n * factorial(n - 1);
        \\const early = (n: number) => late(n) + 1;
        \\const late = function (n: number) { return n * 3; };
        \\let calls = 0;
        \\const prefix = "#" + String(calls);
        \\const note = (text: string) => { calls++; return prefix + text; };
        \\function noteTwice(text: string) { return note(text) + note(text); }
        \\const sum = (...ns: number[]) => { let t = 0; for (const n of ns) t += n; return t; };
        \\const size: (s: string) => number = (s) => s.length;
        \\function all() { return [run(4), half(3), factorial(5), sum(1, 2, 3.5), size("four")].join(" "); }
        \\console.log(all());
        \\console.log(new Greeter("hi").greet(), early(2), ["a", "b"].map(note).join(), noteTwice("c"), calls);
        \\const local = (n: number) => n + 100;
        \\function useLocal(local: (n: number) => number) { return local(1); }
        \\console.log(useLocal((n) => n * 3), local(1));
    , "9 1.5 120 6.5 4\nhi!ho? 7 #0a,#0b #0c#0c 4\n3 101\n");

    const library = "/tmp/home_aot_native_output_lib.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = library, .data =
        \\let made = 0;
        \\const step = (n: number) => n + 1;
        \\export const make = (name: string) => { made = step(made); return name + made; };
        \\export const count = () => made;
        \\export const internal = (n: number) => n * 10;
        \\export function big(n: number) { return internal(n) + 1; }
    });
    defer Io.Dir.cwd().deleteFile(io, library) catch {};
    try expectNativeOutput("function constants of another module",
        \\import { make, count, big } from "../home_aot_native_output_lib.ts";
        \\const show = (s: string) => { console.log(s, count()); };
        \\function run() { show(make("a") + make("b")); }
        \\run();
        \\console.log(big(2));
    , "a1b2 2\n21\n");
}

test "AOT native binary matches Node.js on parameters and variables named like a function" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    try expectNativeOutput("hidden functions",
        \\function cb(n: number) { return n + 100; }
        \\function label(n: number) { return n + 200; }
        \\function list(xs: (string | number)[]) { return xs.length; }
        \\function viaParam(cb: (n: number) => number) { return cb(1); }
        \\function viaMap(cb: (n: number) => number) { return [1, 2].map(cb).join(); }
        \\function viaInner(cb: (n: number) => number) { const go = () => cb(1); return go(); }
        \\function viaText(label: (s: string) => string) { return label("a") + "!"; }
        \\function viaList(list: (xs: number[]) => number) { return list([1, 2, 3]); }
        \\function viaConst() { const cb = (n: number) => n * 5; return cb(1); }
        \\function viaNested() { function cb(n: number) { return n * 7; } return cb(1); }
        \\function viaNumber(cb: number) { return cb * 2; }
        \\console.log(viaParam((n) => n * 3), viaMap((n) => n * 3), viaInner((n) => n * 4), viaText((s) => s + s));
        \\console.log(viaList((xs) => xs[0] + xs[2]), viaConst(), viaNested(), viaNumber(4));
        \\console.log(cb(1), [1].map(cb).join(), label(1), list(["a", 1]));
    , "3 3,6 4 aa!\n4 5 7 8\n101 101 201 2\n");
    // A fraction changes how numbers are passed.
    try expectNativeOutput("hidden functions with fractions",
        \\function cb(n: number) { return n + 100; }
        \\function viaParam(cb: (n: number) => number) { return cb(1); }
        \\console.log(viaParam((n) => n * 1.5), viaParam((n) => n + 1), cb(1));
    , "1.5 2 101\n");
}

test "AOT native binary matches Node.js on variables that get another function" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    try expectNativeOutput("changed functions",
        \\function six(n: number) { return n * 6; }
        \\function inside() { let cb = (n: number) => n * 5; const a = cb(1); cb = (n: number) => n * 6; return a + "," + cb(1); }
        \\function branch(x: boolean) { let cb = (n: number) => n * 5; if (x) cb = six; return cb(1); }
        \\function loop() { let cb = (n: number) => n + 1; let out = ""; for (let i = 0; i < 3; i++) { out += cb(i) + ","; cb = (n: number) => n * 10; } return out; }
        \\function shared() { let cb = (n: number) => n * 5; const swap = () => { cb = (n: number) => n * 6; }; const use = () => cb(1); const a = use(); swap(); return a + "," + use() + "," + cb(1); }
        \\function text() { let cb = (s: string) => s + "a"; cb = (s: string) => s + "b"; return cb("x"); }
        \\function captured(k: number) { let cb = (n: number) => n * k; cb = (n: number) => n + k; return [1, 2].map(cb).join("-"); }
        \\function optional() { let cb = (n: number, k = 2) => n * k; return cb(3) + cb(3, 5); }
        \\function nullable(x: boolean) { let cb: ((s: string) => string) | null = null; if (x) cb = (s: string) => s + "c"; return cb ? cb("x") : "none"; }
        \\console.log(inside(), branch(true), branch(false), loop(), shared());
        \\console.log(text(), captured(4), optional(), nullable(true), nullable(false));
    , "5,6 6 5 1,10,20, 5,6,6\nxb 5-6 21 xc none\n");
    try expectNativeOutput("changed functions of a module",
        \\let cb = (n: number) => n * 5;
        \\let hook: ((s: string) => string) | null = null;
        \\const make = (k: number) => (n: number) => n * k;
        \\const triple = make(3);
        \\class Box { swap() { cb = (n: number) => n * 7; } }
        \\function swap() { cb = (n: number) => n * 6; }
        \\function use() { return cb(1) + ":" + [1, 2].map(cb).join("-"); }
        \\function listen() { hook = (s: string) => s + "!"; }
        \\function emit(s: string) { return hook ? hook(s) : "none"; }
        \\function tripled() { return triple(2); }
        \\console.log(use(), cb(1), emit("a"), tripled());
        \\swap();
        \\listen();
        \\console.log(use(), cb(1), emit("a"));
        \\cb = (n: number) => n * 8;
        \\console.log(use(), cb(1));
        \\new Box().swap();
        \\console.log(use(), cb(1));
    , "5:5-10 5 none 6\n6:6-12 6 a!\n8:8-16 8\n7:7-14 7\n");
    try expectNativeOutput("changed functions with fractions",
        \\let scale = (n: number) => n * 2;
        \\function halve() { scale = (n: number) => n * 0.5; }
        \\function inside() { let cb = (n: number) => n * 5; const a = cb(1.5); cb = (n: number) => n + 0.25; return a + "," + cb(1); }
        \\console.log(scale(1), inside());
        \\halve();
        \\console.log(scale(1), scale(4));
    , "2 7.5,1.25\n0.5 2\n");
}

test "AOT native binary matches Node.js on arguments left out of calls through variables" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    try expectNativeOutput("left out arguments",
        \\function twice(n: number, k = 2) { return n * k; }
        \\function changed() { let cb = (n: number, k = 2) => n * k; const a = cb(3); cb = (n: number, k = 4) => n + k; return a + "," + cb(3) + "," + cb(3, 5) + "," + cb(3, undefined); }
        \\function shared() { let cb = (n: number, k = 2) => n * k; const swap = () => { cb = (n: number) => n; }; const a = cb(3); swap(); return a + "," + cb(3); }
        \\function text() { let cb = (s: string, t = "z") => s + t; const a = cb("a"); cb = (s: string, t?: string) => t ? s + t : s + "-"; return a + "," + cb("a") + "," + cb("a", "b"); }
        \\function earlier() { let cb = (n: number, k = n + 1) => n * k; const a = cb(3); cb = (n: number, k = n + 2) => n * k; return a + "," + cb(3); }
        \\function captured(j: number) { const cb = (n: number, k = 2) => n * k + j; return cb(3) + "," + cb(3, 5); }
        \\function use(cb: (n: number, k?: number) => number) { return cb(3) + "," + cb(3, 5); }
        \\let mark = (s: string, end = "!") => s + end;
        \\function remark() { mark = (s: string, end = "?") => s + end; }
        \\function marked(s: string) { return mark(s) + mark(s, "."); }
        \\console.log(changed(), shared(), text(), earlier(), captured(100));
        \\console.log(use(twice), use((n, k = 3) => n * k), use((n) => n), [1, 2].map(twice).join());
        \\console.log(marked("a"), mark("b"));
        \\remark();
        \\console.log(marked("a"), mark("b"));
    , "6,7,8,7 6,3 az,a-,ab 12,15 106,115\n6,15 9,15 3,3 0,2\na!a. b!\na?a. b?\n");
    try expectNativeOutput("left out arguments with fractions",
        \\function use(cb: (n: number, k?: number) => number) { return cb(1.5) + "," + cb(1, 2.5); }
        \\function changed() { let cb = (n: number, k = 2) => n * k; const a = cb(1.5); cb = (n: number, k = 0.5) => n * k; return a + "," + cb(3) + "," + cb(3, 1.5); }
        \\console.log(use((n, k = 0.5) => n * k), changed());
    , "0.75,2.5 3,1.5,4.5\n");
}

test "AOT native HTTP server answers from handlers by name and after they returned" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const io = std.testing.io;
    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    const dir = "/tmp/home_aot_native_http_test";
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    const exe = try compileNative(dir,
        \\import http from "node:http";
        \\// Ends the program if a response or a server is lost.
        \\const guard = setTimeout(() => process.exit(3), 20000);
        \\let late = 0;
        \\const server = http.createServer((req, res) => {
        \\  const delay = 1.5 * 100;
        \\  if (req.url === "/now") { res.end(req.url); return; }
        \\  if (req.url === "/stop") { res.end("bye"); parts.close(); named.close(); short.close(); server.close(() => { console.log("closed", late); clearTimeout(guard); }); return; }
        \\  setTimeout(() => {
        \\    late++;
        \\    res.writeHead(201, { "X-Url": req.url });
        \\    res.end(req.method + " " + req.url);
        \\    res.end("again");
        \\  }, delay);
        \\});
        \\// Handlers and helpers that get `req` and `res` by name. Fractions change how numbers are passed.
        \\function send(out: http.ServerResponse, status: number, text: string) { const half = 1.5; out.writeHead(status, { "X-Half": String(half) }); out.end(text); }
        \\const notFound = (request, response) => send(response, 404, request.url);
        \\const named = http.createServer(route);
        \\function route(req: http.IncomingMessage, res: http.ServerResponse) {
        \\  if (req.url === "/none") return notFound(req, res);
        \\  setTimeout(() => send(res, 200, req.method + " " + req.url), 1);
        \\}
        \\const finish = (out: http.ServerResponse, text: string) => { out.end(text); };
        \\const arrow = (req, res) => { const half = 0.5; finish(res, req.url + half); };
        \\const short = http.createServer(arrow);
        \\const parts = http.createServer(({ url }, res) => { setTimeout(() => res.end(url), 1); });
        \\parts.listen(0, () => {
        \\  const address = parts.address();
        \\  console.log(typeof address === "object" && address ? address.port : 0);
        \\});
        \\named.listen(0, () => {
        \\  const address = named.address();
        \\  console.log(typeof address === "object" && address ? address.port : 0);
        \\});
        \\short.listen(0, () => {
        \\  const address = short.address();
        \\  console.log(typeof address === "object" && address ? address.port : 0);
        \\});
        \\server.listen(0, () => {
        \\  const address = server.address();
        \\  console.log(typeof address === "object" && address ? address.port : 0);
        \\});
    );
    var child = try std.process.spawn(io, .{ .argv = &.{exe}, .stdout = .pipe });
    defer child.kill(io);
    var out_buf: [256]u8 = undefined;
    var out = child.stdout.?.reader(io, &out_buf);

    const Client = struct {
        stream: Io.net.Stream,

        fn connect(port_line: []const u8) !@This() {
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(try std.fmt.parseInt(u16, port_line, 10)) };
            return .{ .stream = try address.connect(std.testing.io, .{ .mode = .stream }) };
        }

        fn send(self: @This(), path: []const u8) !void {
            var writer = self.stream.writer(std.testing.io, &.{});
            try writer.interface.print("GET {s} HTTP/1.1\r\n\r\n", .{path});
        }

        fn expect(self: @This(), comptime expected: []const u8) !void {
            var buf: [expected.len]u8 = undefined;
            var reader = self.stream.reader(std.testing.io, &.{});
            try reader.interface.readSliceAll(&buf);
            try std.testing.expectEqualStrings(expected, &buf);
        }
    };
    const parts = try Client.connect(try out.interface.takeDelimiter('\n') orelse return error.EndOfStream);
    defer parts.stream.close(io);
    const named = try Client.connect(try out.interface.takeDelimiter('\n') orelse return error.EndOfStream);
    defer named.stream.close(io);
    const short = try Client.connect(try out.interface.takeDelimiter('\n') orelse return error.EndOfStream);
    defer short.stream.close(io);
    const port = try out.interface.takeDelimiter('\n') orelse return error.EndOfStream;
    const slow = try Client.connect(port);
    defer slow.stream.close(io);
    const quick = try Client.connect(port);
    defer quick.stream.close(io);

    try slow.send("/late");
    try quick.send("/now");
    try parts.send("/parts");
    try quick.expect("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n/now");
    try parts.expect("HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n/parts");
    try slow.expect("HTTP/1.1 201 Created\r\nX-Url: /late\r\nContent-Length: 9\r\n\r\nGET /late");

    try named.send("/none");
    try named.expect("HTTP/1.1 404 Not Found\r\nX-Half: 1.5\r\nContent-Length: 5\r\n\r\n/none");
    try named.send("/some");
    try named.expect("HTTP/1.1 200 OK\r\nX-Half: 1.5\r\nContent-Length: 9\r\n\r\nGET /some");
    try short.send("/arrow");
    try short.expect("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n/arrow0.5");

    try slow.send("/stop");
    try slow.expect("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nbye");
    try std.testing.expectEqualStrings("closed 1", try out.interface.takeDelimiter('\n') orelse return error.EndOfStream);
    const term = try child.wait(io);
    try std.testing.expect(term == .exited and term.exited == 0);
}

// Every expected output below is what Node.js prints for the program.
test "AOT native binary matches Node.js on callbacks, default arguments, undeclared results and plain objects" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    const programs = [_]struct { name: []const u8, src: []const u8, expected: []const u8 }{
        .{
            .name = "callbacks",
            .src =
            \\function inc(n: number): number { return n + 1; }
            \\function half(n: number): number { return n / 2; }
            \\function even(n: number): boolean { return n % 2 === 0; }
            \\function tag(n: number): string { return "#" + n; }
            \\function add(a: number, b: number): number { return a + b; }
            \\function show(n: number): void { console.log("each", n); }
            \\const dbl = (n: number): number => n * 2;
            \\const xs = [1, 2, 3];
            \\console.log("map", xs.map(inc)); console.log("dbl", xs.map(dbl)); console.log("half", xs.map(half));
            \\console.log("filter", xs.filter(even)); console.log("tag", xs.map(tag)); console.log("reduce", xs.reduce(add, 0), xs.reduce(add));
            \\xs.forEach(show); console.log("some", xs.some(even), xs.every(even), xs.find(even), xs.findIndex(even));
            \\function run(cb: (n: number) => number): number[] { return xs.map(cb); }
            \\console.log("param", run(inc));
            ,
            .expected =
            \\map [ 2, 3, 4 ]
            \\dbl [ 2, 4, 6 ]
            \\half [ 0.5, 1, 1.5 ]
            \\filter [ 2 ]
            \\tag [ '#1', '#2', '#3' ]
            \\reduce 6 6
            \\each 1
            \\each 2
            \\each 3
            \\some true false 2 1
            \\param [ 2, 3, 4 ]
            \\
            ,
        },
        .{
            .name = "instances",
            .src =
            \\class R { w: number; name: string; constructor(w: number, name: string) { this.w = w; this.name = name; } area(): number { return this.w * 2; } }
            \\const rs = [new R(1.5, "a"), new R(2, "b")];
            \\console.log("w", rs.map((r) => r.w)); console.log("n", rs.map((r) => r.name)); console.log("m", rs.map((r) => r.area()));
            \\console.log("typed", rs.map((r: R) => r.w), rs[1].w, rs[0].name);
            \\console.log("sum", rs.reduce((s, r) => s + r.w, 0)); console.log("flt", rs.filter((r) => r.w > 1.6).length);
            \\for (const r of rs) console.log("of", r.w, r.name);
            \\rs.forEach((r) => console.log("fe", r.name)); const f = rs.find((r) => r.name === "b"); console.log("find", f!.w);
            \\function total(list: R[]): number { let t = 0; for (const r of list) t += r.w; return t; }
            \\console.log("param", total(rs)); const objs = [{ a: 1, b: "x" }, { a: 2, b: "y" }]; console.log("objs", objs.map((o) => o.a), objs.map((o) => o.b));
            ,
            .expected =
            \\w [ 1.5, 2 ]
            \\n [ 'a', 'b' ]
            \\m [ 3, 4 ]
            \\typed [ 1.5, 2 ] 2 a
            \\sum 3.5
            \\flt 1
            \\of 1.5 a
            \\of 2 b
            \\fe a
            \\fe b
            \\find 2
            \\param 3.5
            \\objs [ 1, 2 ] [ 'x', 'y' ]
            \\
            ,
        },
        .{
            .name = "defaults",
            .src =
            \\class C { n: number; s: string; constructor(n: number = 2, s: string = "d") { this.n = n; this.s = s; } }
            \\class D extends C { k: number; constructor(k: number = 0.5) { super(); this.k = k; } }
            \\class E extends C {}
            \\class O { v: number; constructor(a: number, b: number = a * 2) { this.v = b; } add(d: number = 1): number { return this.v + d; } static mk(q: number = 4): O { return new O(q); } }
            \\console.log(new C().n, new C().s, new C(5).n, new C(5).s, new C(1.5, "z").s);
            \\const d = new D(); console.log(d.n, d.s, d.k, new E().n, new E(7).s);
            \\console.log(new O(3).v, new O(3, 1).v, new O(1).add(), new O(1).add(5), O.mk().v, O.mk(1).v);
            ,
            .expected =
            \\2 d 5 d z
            \\2 d 0.5 2 d
            \\6 1 3 7 8 2
            \\
            ,
        },
        .{
            .name = "results",
            .src =
            \\const bang = (s: string) => s + "!"; const tpl = (n: number) => `n=${n}`; const yes = (n: number) => n > 2;
            \\console.log(bang("a"), tpl(3), yes(3), yes(1));
            \\function greet(s: string) { return "hi " + s; } function pick(b: boolean) { if (b) return "t"; return "f"; }
            \\console.log(greet("x"), pick(true), pick(false), greet("y").length, bang("b").length);
            \\class N { s: string; constructor(s: string) { this.s = s; } up() { return this.s.toUpperCase(); } get ex() { return this.s + "?"; } }
            \\console.log(new N("q").up(), new N("q").ex); function arr() { return [1, 2, 3]; } console.log(arr(), arr().length);
            \\const k = "z"; function out(): string { const g = (s: string) => s + k; return g("a"); } console.log(out());
            \\function none(n: number) { console.log("none", n); } none(1); function mkN() { return new N("r"); } console.log(mkN().s);
            ,
            .expected =
            \\a! n=3 true false
            \\hi x t f 4 2
            \\Q q?
            \\[ 1, 2, 3 ] 3
            \\az
            \\none 1
            \\r
            \\
            ,
        },
        .{
            .name = "objects",
            .src =
            \\function area(p: { w: number; h: number }): number { return p.w * p.h; } console.log("lit", area({ w: 2, h: 3 }), area({ w: 1.5, h: 2 }));
            \\interface P { x: number; name: string; } type Q = { y: number; s: string };
            \\function px(p: P): number { return p.x; } function pn(p: P): string { return p.name; } function qy(q: Q): string { return q.s + q.y; }
            \\console.log("if", px({ x: 1.5, name: "n" }), pn({ x: 1, name: "n" }), qy({ y: 2, s: "s" }));
            \\function order(p: P): string { return p.name + p.x; } console.log("order", order({ name: "o", x: 4 }));
            \\function mk(w: number) { return { w: w, t: "k" }; } console.log("mk", mk(2.5).w, mk(1).w, mk(1).t);
            \\function mkP(x: number): P { return { x, name: "p" }; } const v = mkP(3); console.log("mkP", v.x, v.name, mkP(0.5).x);
            \\const o = { w: 4, h: 5 }; console.log("var", area(o), o.w); const ps: P[] = [{ x: 1, name: "a" }, { x: 2, name: "b" }]; console.log("arr", ps.map((p) => p.name), ps[1].x);
            ,
            .expected =
            \\lit 6 3
            \\if 1.5 n s2
            \\order o4
            \\mk 2.5 1 k
            \\mkP 3 p 0.5
            \\var 20 4
            \\arr [ 'a', 'b' ] 2
            \\
            ,
        },
        .{
            .name = "properties",
            .src =
            \\const o = { w: 4, h: 5 }; o.w = 1.5; console.log("static set", o.w);
            \\function setw(p: { w: number }): void { p.w = 7; p.w += 0.5; } const q = { w: 1.5, n: "a" }; setw(q); console.log("dyn set", q.w);
            \\function ren(p: { n: string }): void { p.n = p.n + "z"; } ren(q); console.log("dyn str", q.n);
            \\const a: any = {}; a.x = 5; a.s = "hey"; console.log("any", a.x, a.s);
            \\function des({ w, n }: { w: number; n: string }): string { return n + w; } console.log("des", des(q), des({ n: "k", w: 2 }));
            \\function opt({ w = 3 }: { w?: number }): number { return w * 2; } console.log("opt", opt({}), opt({ w: 1.5 }));
            \\type Node2 = { v: number; next: Node2 | null }; interface Deep { p: { q: string }; xs: string[] }
            \\function deep(d: Deep): string { return d.p.q + d.xs[1] + d.xs.length; } console.log("deep", deep({ xs: ["a", "b"], p: { q: "q" } }));
            \\function flag(p: { on: boolean }): string { return p.on ? "on" : "off"; } console.log("flag", flag({ on: true }), flag({ on: false }));
            ,
            .expected =
            \\static set 1.5
            \\dyn set 7.5
            \\dyn str az
            \\any 5 hey
            \\des az7.5 k2
            \\opt 6 3
            \\deep qb2
            \\flag on off
            \\
            ,
        },
        .{
            .name = "containers",
            .src =
            \\class A { n: number; constructor(n: number) { this.n = n; } who() { return "A" + this.n; } } class B extends A { who() { return "B" + this.n; } }
            \\const as = [new A(1), new B(2)]; console.log("poly", as.map((a) => a.who()), as[1].who());
            \\class Bag { items: A[] = []; add(a: A): void { this.items.push(a); } names() { return this.items.map((i) => i.who()); } total(): number { return this.items.reduce((s, i) => s + i.n, 0); } }
            \\const bag = new Bag(); bag.add(new A(1.5)); bag.add(new B(2)); console.log("bag", bag.names(), bag.total(), bag.items[0].n);
            \\const r = 5; { const as = "in"; console.log("shadow", as, r); } function sh(as: string): string { return as + "!"; } console.log(sh("s"), as.length);
            \\const nested = [[1, 2], [3]]; console.log("nest", nested.map((x) => x.length), nested[0][1]);
            \\const words = "a b".split(" ").map((w) => w.toUpperCase()); console.log("words", words, words.map((w, i) => w + i));
            \\let t = 0; for (const { n } of as) t += n; console.log("ofd", t); const m = as.filter((a) => a.n > 1).map((a) => a.n); console.log("chain", m);
            \\const c = [3, 1].map((x) => ({ k: x })); console.log("objs", c.map((x) => x.k), c[0].k); const gs = as.map((a) => a); function gf(): number { return gs[1].n; } console.log("glob", gf());
            ,
            .expected =
            \\poly [ 'A1', 'B2' ] B2
            \\bag [ 'A1.5', 'B2' ] 3.5 1.5
            \\shadow in 5
            \\s! 2
            \\nest [ 2, 1 ] 2
            \\words [ 'A', 'B' ] [ 'A0', 'B1' ]
            \\ofd 3
            \\chain [ 2 ]
            \\objs [ 3, 1 ] 3
            \\glob 2
            \\
            ,
        },
        .{
            .name = "hierarchy",
            .src =
            \\class Shape { name: string; constructor(name = "shape") { this.name = name; } area(): number { return 0; } label() { return this.name + ":" + this.area(); } }
            \\class Sq extends Shape { s: number; constructor(s = 2) { super("sq"); this.s = s; } area(): number { return this.s * this.s; } }
            \\class Ci extends Shape { r: number; constructor(r: number, name?: string) { super(name); this.r = r; } area(): number { return this.r * 3; } }
            \\const list: Shape[] = [new Sq(), new Sq(1.5), new Ci(2), new Ci(1, "c")];
            \\console.log(list.map((s) => s.label())); console.log(list.map((s) => s.area()).reduce((a, b) => a + b, 0));
            \\function mk(k: number) { if (k > 1) { return new Sq(k); } return new Ci(k); } console.log(mk(3).label(), mk(1).label());
            \\function longest(xs: string[]) { let best = ""; for (const x of xs) { if (x.length > best.length) best = x; } return best; } console.log(longest(["a", "ccc", "bb"]));
            \\function count(xs: string[]) { let n = 0; for (const x of xs) n += x.length; return n; } console.log(count(["a", "bcd"]));
            \\function has(xs: number[], v: number) { return xs.indexOf(v) >= 0; } console.log(has([1, 2], 2), has([1, 2], 5));
            \\function early(n: number) { if (n < 0) return "neg"; else if (n === 0) return "zero"; else return "pos"; } console.log(early(-1), early(0), early(4));
            \\function sw(n: number) { switch (n) { case 1: return "one"; case 2: return "two"; default: return "many"; } } console.log(sw(1), sw(2), sw(9));
            \\const outer = (s: string) => { const inner = (t: string) => s + t; return inner("!") + inner("?"); }; console.log(outer("a"));
            ,
            .expected =
            \\[ 'sq:4', 'sq:2.25', 'shape:6', 'c:3' ]
            \\15.25
            \\sq:9 shape:3
            \\ccc
            \\4
            \\true false
            \\neg zero pos
            \\one two many
            \\a!a?
            \\
            ,
        },
        .{
            .name = "interfaces",
            .src =
            \\interface User { id: number; name: string; tags: string[]; address: { city: string; zip: number } }
            \\function show(u: User): string { const { name, address } = u; return name + "@" + address.city + "#" + address.zip + ":" + u.tags.join("|"); }
            \\const users: User[] = [{ id: 1, name: "ann", tags: ["x", "y"], address: { city: "rome", zip: 10 } }, { address: { zip: 20, city: "oslo" }, tags: [], name: "bob", id: 2 }];
            \\for (const u of users) console.log(show(u)); console.log(users.map((u) => u.name), users.find((u) => u.id === 2)!.name, users.filter((u) => u.tags.length > 0).length);
            \\function bump(u: User): void { u.id += 1; u.name = u.name.toUpperCase(); u.address.zip = 99; } bump(users[0]); console.log(users[0].id, users[0].name, users[0].address.zip);
            \\function make(id: number, name: string): User { return { id: id, name: name, tags: [name], address: { city: "c" + id, zip: id * 2 } }; } console.log(show(make(3, "cy")), make(4, "d").address.city);
            \\type Pt = { x: number; y: number }; function add(a: Pt, b: Pt): Pt { return { x: a.x + b.x, y: a.y + b.y }; } const p = add({ x: 1.5, y: 2 }, { y: 1, x: 1 }); console.log(p.x, p.y);
            \\function origin() { return { x: 0, y: 0 }; } const o = origin(); o.x += 5; console.log(o.x, o.y); const ps: Pt[] = [origin(), p]; console.log(ps.map((q) => q.x)); let sum = 0; for (const { x, y } of ps) sum += x * y; console.log(sum);
            \\function idx(ps: Pt[], i: number): number { return ps[i].x; } console.log(idx(ps, 1)); const m = ps.map((q, i) => ({ x: q.x + i, y: i })); console.log(m[1].x, m.length); console.log(ps.some((q) => q.x > 1), ps.every((q) => q.y > 0));
            \\class Holder { p: Pt; constructor(p: Pt = { x: 7, y: 8 }) { this.p = p; } sum() { return this.p.x + this.p.y; } } console.log(new Holder().sum(), new Holder({ y: 0.5, x: 1 }).sum());
            ,
            .expected =
            \\ann@rome#10:x|y
            \\bob@oslo#20:
            \\[ 'ann', 'bob' ] bob 1
            \\2 ANN 99
            \\cy@c3#6:cy c4
            \\2.5 3
            \\5 0
            \\[ 0, 2.5 ]
            \\7.5
            \\2.5
            \\3.5 2
            \\true false
            \\15 1.5
            \\
            ,
        },
        .{
            .name = "arguments",
            .src =
            \\function join(a: string, b = "-", c = a + b): string { return a + b + c; } console.log(join("x"), join("x", "y"), join("x", undefined, "z"));
            \\class M { v: number; constructor(v: number) { this.v = v; } mul(n = 2, s = "m"): string { return s + this.v * n; } plus(n = this.v): number { return this.v + n; } static of(v = 9): M { return new M(v); } }
            \\const m = new M(1.5); console.log(m.mul(), m.mul(4), m.mul(1, "q"), m.plus(), m.plus(1), M.of().v, M.of(0.5).v); const f = (a: number, b = 10) => a * b; console.log(f(2), f(2, 3), f(1.5));
            \\const a = 100; function shadow(a: number, b = a + 1): number { return a + b; } console.log(shadow(1), a); function dbl(n: number, i: number): number { return n * 2 + i; } console.log([1, 2, 3].map(dbl), [5, 6].filter(isBig), ["b", "a"].map(up)); function isBig(n: number): boolean { return n > 5; } function up(s: string): string { return s.toUpperCase(); }
            \\function addAll(a: number, b: number): number { return a + b; } console.log([1, 2, 3].reduce(addAll), [1, 2, 3].reduce(addAll, 0.5)); const cb = (n: number) => n + 100; console.log([1].map(cb));
            \\let t = 0; const addT = (n: number): void => { t += n; }; [1, 2, 3].forEach(addT); console.log(t); console.log([3, 4].map((x) => x / 2)); function fib(n: number): number { return n < 2 ? n : fib(n - 1) + fib(n - 2); } console.log(fib(20)); const big = [3, 1, 2]; big.sort((a, b) => a - b); console.log(big);
            \\function nn(s: string | null): string { return s === null ? "null" : s; } console.log(nn(null), nn("v"));
            ,
            .expected =
            \\x-x- xyxy x-z
            \\m3 m6 q1.5 3 2.5 9 0.5
            \\20 6 15
            \\3 100
            \\[ 2, 5, 8 ] [ 6 ] [ 'B', 'A' ]
            \\6 6.5
            \\[ 101 ]
            \\6
            \\[ 1.5, 2 ]
            \\6765
            \\[ 1, 2, 3 ]
            \\null v
            \\
            ,
        },
    };
    for (programs) |program| try expectNativeOutput(program.name, program.src, program.expected);
}

test "AOT native binary matches Node.js on fractions in callbacks and arrays, nullable variables and closures" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    const programs = [_]struct { name: []const u8, src: []const u8, expected: []const u8 }{
        .{
            .name = "fractions-through-callbacks",
            .src =
            \\function apply(cb: (n: number) => number, x: number): number { return cb(x); }
            \\function half(n: number): number { return n / 2; }
            \\function inc(n: number): number { return n + 1; }
            \\console.log(apply(half, 3), apply(inc, 1), apply((n) => n * 1.5, 3), apply(half, 0.5));
            \\const add = 0.25;
            \\console.log(apply((n) => n + add, 2));
            \\function twice(f: (n: number) => number): (n: number) => number { return (n: number) => f(f(n)); }
            \\console.log(twice(half)(5), twice(inc)(5));
            \\function test(p: (n: number) => boolean, x: number): boolean { return p(x); }
            \\console.log(test((n) => n > 1.2, 1.5), test((n) => n > 1.2, 1));
            \\function name(f: (n: number) => string, x: number): string { return f(x); }
            \\console.log(name((n) => "v" + n, 2.5), name(function (n) { return n.toFixed(1); }, 2));
            \\function mapAll<T, U>(xs: T[], f: (x: T) => U): U[] { const out: U[] = []; for (const x of xs) out.push(f(x)); return out; }
            \\const doubled: number[] = mapAll([1, 2, 3], (x: number) => x * 2.5);
            \\console.log(doubled[0], doubled[1] + doubled[2], doubled.length);
            \\const names: string[] = mapAll(["a", "b"], (s: string) => s + "!");
            \\console.log(names[0], names.join(","));
            \\class R { w: number; constructor(w: number) { this.w = w; } }
            \\function pick(f: (r: R) => number, r: R): number { return f(r); }
            \\console.log(pick((r) => r.w, new R(1.5)), pick((r) => r.w * 2, new R(3)));
            \\function fold(xs: number[], f: (a: number, b: number) => number, init: number): number { let a = init; for (const x of xs) a = f(a, x); return a; }
            \\console.log(fold([1, 2, 3], (a, b) => a + b, 0), fold([1.5, 2], (a, b) => a * b, 1));
            \\const cmp = (a: number, b: number) => b - a;
            \\console.log([1.5, 3, 2].sort(cmp).join(" "), [1, 3, 2].sort((a, b) => { return a - b; }).join(" "));
            \\const words = ["pear", "fig", "banana"];
            \\words.sort((a, b) => { const d = a.length - b.length; return d; });
            \\console.log(words.join(" "));
            \\let calls = 0;
            \\function each(f: (n: number) => void): void { f(0.5); f(2); }
            \\each((n) => { calls += n; });
            \\console.log(calls);
            ,
            .expected =
            \\1.5 2 4.5 0.25
            \\2.25
            \\1.25 7
            \\true false
            \\v2.5 2.0
            \\2.5 12.5 3
            \\a! a!,b!
            \\1.5 6
            \\6 3
            \\3 2 1.5 1 2 3
            \\fig pear banana
            \\2.5
            \\
            ,
        },
        .{
            .name = "fractions-in-arrays",
            .src =
            \\function frac(xs: number[]): number { return xs[0]; }
            \\function sum(xs: number[]): number { let s = 0; for (const x of xs) s += x; return s; }
            \\function mean(xs: number[]): number { return sum(xs) / xs.length; }
            \\function scale(xs: number[], k: number): number[] { return xs.map((x) => x * k); }
            \\console.log(frac([1.5]), frac([2]), sum([1.5, 2]), sum([1, 2, 3]), mean([1, 2]));
            \\const s = scale([1, 2, 3], 0.5);
            \\console.log(s[0], s[1], s.length, s.join(","));
            \\const ints = [3, 1, 2];
            \\ints.push(4);
            \\console.log(ints[ints[1]], sum(ints), ints.indexOf(4), ints.includes(2), Math.max(...ints));
            \\ints.sort();
            \\console.log(ints.join(" "), ints.slice(1, 3).join(" "), ints.concat([9, 8.5]).join(" "));
            \\const grid: number[][] = [[1, 2], [3, 4.5]];
            \\function trace(m: number[][]): number { let t = 0; for (let i = 0; i < m.length; i++) t += m[i][i]; return t; }
            \\console.log(trace(grid), grid[1][1], trace([[1, 0], [0, 1]]));
            \\const filled: number[] = new Array(3).fill(0);
            \\filled[1] = 2.5; filled[2] += 7;
            \\console.log(filled.join(" "), sum(filled));
            \\const out: number[] = [];
            \\for (let i = 0; i < 3; i++) out.push(i);
            \\console.log(sum(out), out[2], out.reduce((a, b) => a + b, 0), out.pop());
            \\class Box { xs: number[] = []; total: number = 0; add(v: number): void { this.xs.push(v); this.total += v; } avg(): number { return sum(this.xs) / this.xs.length; } }
            \\const b = new Box(); b.add(1); b.add(2.5); b.add(3);
            \\console.log(b.xs[1], b.avg(), b.total, b.xs.length);
            \\const m = new Map<number, string>();
            \\for (const x of ints) m.set(x, "k" + x);
            \\console.log(m.get(1), m.has(3), m.has(7), m.size);
            \\const st = new Set([1, 2, 3]);
            \\console.log(st.has(2), st.has(5)); for (const v of st) console.log(v);
            \\const counts = new Map<string, number>();
            \\for (const w of ["a", "b", "a"]) counts.set(w, (counts.get(w) ?? 0) + 1);
            \\console.log(counts.get("a"), counts.get("b")); for (const [k, v] of counts) console.log(k, v);
            \\const byName = new Map([["x", 1.5], ["y", 2]]); console.log(byName.get("x"), byName.get("y"));
            \\function rest(...xs: number[]): number { return xs[0] + xs.length; }
            \\console.log(rest(1.5, 2), rest(1));
            \\const p: [number, number] = [1, 2]; console.log(p[0] + p[1]);
            \\console.log(String.fromCharCode(...[72, 105]), Buffer.from([72, 105]).toString());
            \\const u = new Uint8Array([1, 2, 200]); console.log(u[0], u[2]);
            \\const [q, r] = [5, 6]; console.log(q, r, [...ints, 1.5].length, [...ints, 7].join(""));
            \\console.log(ints, [1.5, 2]);
            \\let idx = ints[0]; console.log(ints[idx], "abc"[idx], "abc".charAt(ints[0]), ints.at(-1), "x".repeat(ints[1]));
            \\const evens = ints.filter((x) => x % 2 === 0).map((x) => x / 4); console.log(evens.join(" "), ints.find((x) => x > 1), ints.findIndex((x) => x === 3));
            \\switch (ints[0]) { case 1: console.log("one"); break; default: console.log("other"); }
            ,
            .expected =
            \\1.5 2 3.5 6 1.5
            \\0.5 1 3 0.5,1,1.5
            \\1 10 3 true 4
            \\1 2 3 4 2 3 1 2 3 4 9 8.5
            \\5.5 4.5 2
            \\0 2.5 7 9.5
            \\3 2 3 2
            \\2.5 2.1666666666666665 6.5 3
            \\k1 true false 4
            \\true false
            \\1
            \\2
            \\3
            \\2 1
            \\a 2
            \\b 1
            \\1.5 2
            \\3.5 2
            \\3
            \\Hi Hi
            \\1 200
            \\5 6 5 12347
            \\[ 1, 2, 3, 4 ] [ 1.5, 2 ]
            \\2 b b 4 xx
            \\0.5 1 2 2
            \\one
            \\
            ,
        },
        .{
            .name = "built-in-callbacks",
            .src =
            \\const a = ["1", "2.5", "x"].map(Number); console.log(a[0], a[1], a[2]);
            \\const b = [1, 2].map(String); console.log(b[0] + b[1], b.join("-"));
            \\console.log([0, 1, 2].filter(Boolean).length, ["", "a"].map(Boolean).join(" "));
            \\console.log(["1", "2", "3"].map(parseInt).join(" "), ["1.5", "2"].map(parseFloat).join(" "));
            \\console.log([1.5, 2.7].map(Math.floor).join(" "), [4, 9].map(Math.sqrt).join(" "), [-1.5, 2].map(Math.abs).join(" "));
            \\console.log([1, 2].every(isFinite), ["1", "x"].some(isNaN));
            \\const t = "3,4,5".split(",").map(Number).reduce((x, y) => x + y, 0); console.log(t);
            \\function parse(s: string): number[] { return s.split(" ").map(Number); }
            \\const n = parse("7 8.5"); console.log(n[0], n[1], n[0] + n[1]);
            \\["a", "b"].forEach((s) => console.log(s)); [1.5, 2].map(String).forEach((s) => console.log(s + "!"));
            ,
            .expected =
            \\1 2.5 NaN
            \\12 1-2
            \\2 false true
            \\1 NaN NaN 1.5 2
            \\1 2 2 3 1.5 2
            \\true true
            \\12
            \\7 8.5 15.5
            \\a
            \\b
            \\1.5!
            \\2!
            \\
            ,
        },
        .{
            .name = "variables-that-start-empty",
            .src =
            \\let u: number | null = null; console.log(u); u = 4; console.log(u); u = 2.5; console.log(u, u + 1);
            \\let s: string | null = null; s = "x"; console.log(s, s + "y");
            \\let b: boolean | null = null; b = true; console.log(b); if (b) console.log("yes");
            \\let z; z = 5; console.log(z);
            \\let w: number | undefined; console.log(w); w = 7; console.log(w, w * 2);
            \\function best(xs: number[]): number | null { let m: number | null = null; for (const x of xs) if (m === null || x > m) m = x; return m; }
            \\console.log(best([3, 9, 4]), best([]), best([1.5, 0.5]));
            \\function f(): void { let k: number | null = null; for (let i = 0; i < 3; i++) { k = i; } console.log(k); let t: string | null = null; console.log(t === null); t = "q"; console.log(t.length, t); }
            \\f();
            \\let g: number | null = null; function setG(v: number): void { g = v; } function getG(): number | null { return g; }
            \\console.log(getG(), g); setG(6); console.log(getG(), g); setG(1.25); console.log(g);
            \\class N { v: number; next: N | null; constructor(v: number, next: N | null) { this.v = v; this.next = next; } }
            \\let head: N | null = null; for (let i = 0; i < 3; i++) head = new N(i, head);
            \\let c: N | null = head; let total = 0; while (c !== null) { total += c.v; c = c.next; } console.log(total);
            \\function len(n: N | null): number { let k = 0; while (n) { k++; n = n.next; } return k; } console.log(len(head));
            \\function count(n: number): number { let k = 0; while (n > 0) { n--; k++; } return k; } console.log(count(5));
            \\function halve(n: number): number { let k = 0; while (n > 1) { n = n / 2; k++; } return n + k; } console.log(halve(5), halve(8));
            \\function clamp(n: number): number { if (n < 0) { n = 0; } return n; } console.log(clamp(-3), clamp(4));
            \\function gcd(a: number, b: number): number { while (b) { const t = b; b = a % b; a = t; } return a; } console.log(gcd(48, 18));
            ,
            .expected =
            \\null
            \\4
            \\2.5 3.5
            \\x xy
            \\true
            \\yes
            \\5
            \\undefined
            \\7 14
            \\9 null 1.5
            \\2
            \\true
            \\1 q
            \\null null
            \\6 6
            \\1.25
            \\3
            \\3
            \\5
            \\3.625 4
            \\0 4
            \\6
            \\
            ,
        },
        .{
            .name = "closures-over-changing-variables",
            .src =
            \\let k = 3; const cap = (n: number) => n * k; k = 4; console.log([1, 2].map(cap).join(" "), cap(1));
            \\function f(): void { let a = 1; const g = () => a; a = 2; console.log(g()); a += 1.5; console.log(g(), a); const h = () => { a = 10; }; h(); console.log(a, g()); }
            \\f();
            \\function counter(): () => number { let n = 0; return () => { n += 1; return n; }; }
            \\const c1 = counter(); const c2 = counter(); c1(); console.log(c1(), c2(), c1());
            \\const fs: (() => number)[] = []; for (let i = 0; i < 3; i++) { let j = i; j = j * 2; fs.push(() => i + j); } console.log(fs.length);
            \\function shadow(): void { let x = 1; const g = () => x; { let x = 5; const h = () => x; x = 6; console.log(h()); } x = 2; console.log(g(), x); } shadow();
            \\function late(): string { let s = "a"; const g = () => s; s = "b"; s += "c"; return g(); } console.log(late());
            \\function arr(): number { let xs = [1, 2]; const g = () => xs.length + xs[0]; xs = [5, 6, 7]; return g(); } console.log(arr());
            \\function sumTo(n: number): number { let t = 0; [1, 2, 3].forEach((x) => { t += x * n; }); return t; } console.log(sumTo(2));
            \\function par(n: number): number { const g = () => n; n = n + 1; return g(); } console.log(par(4));
            \\function m(): number { let mp = new Map<string, number>(); const g = (q: string) => mp.get(q) ?? 0; mp.set("a", 1); mp = new Map<string, number>(); mp.set("a", 7); return g("a"); } console.log(m());
            \\function tern(): number { let v = 1; const g = () => v; const o = { q: (v = 9) }; return g() + o.q; } console.log(tern());
            \\function opt(): number | null { let v: number | null = null; const g = () => v; v = 8; return g(); } console.log(opt());
            ,
            .expected =
            \\4 8 4
            \\2
            \\3.5 3.5
            \\10 10
            \\2 1 3
            \\3
            \\6
            \\2 2
            \\bc
            \\8
            \\12
            \\5
            \\7
            \\18
            \\8
            \\
            ,
        },
        .{
            .name = "nullable-values",
            .src =
            \\function show(u: number | null): void { console.log(u); }
            \\show(4); show(null); show(2.5);
            \\function showS(s: string | null): void { console.log(s); if (s) console.log(s.length, s.toUpperCase()); }
            \\showS("ab"); showS(null);
            \\let a: number | null = 4; console.log(a); a = null; console.log(a, a === null); a = 3; console.log(a + 1);
            \\let b: string | null = "x"; console.log(b); b = null; console.log(b, b === null); b = "yz"; console.log(b.length, b === "yz", b + "!");
            \\let c: boolean | undefined = true; c = undefined; console.log(c); c = false; console.log(c);
            \\function find(xs: string[], q: string): string | null { let r: string | null = null; for (const x of xs) { if (x === q) { r = x; } } return r; }
            \\console.log(find(["a", "b"], "b"), find(["a"], "z"), find(["a"], "a") === "a");
            \\function withDefault(n: number | null): number { return n === null ? -1 : n * 2; } console.log(withDefault(null), withDefault(4), withDefault(1.5));
            \\let d: number[] | null = null; d = [1, 2, 3]; console.log(d.length, d[1]);
            \\const g: number | null = 7; console.log(g);
            \\let e: number | null = null; e ??= 5; console.log(e); e += 2; console.log(e); const h = e; console.log(h);
            \\let t: string | undefined; const lines: string[] = ["q", "r"]; for (const l of lines) { t = l; } console.log(t);
            ,
            .expected =
            \\4
            \\null
            \\2.5
            \\ab
            \\2 AB
            \\null
            \\4
            \\null true
            \\4
            \\x
            \\null true
            \\2 true yz!
            \\undefined
            \\false
            \\b null true
            \\-1 8 3
            \\3 2
            \\7
            \\5
            \\7
            \\7
            \\r
            \\
            ,
        },
        .{
            .name = "nullable-strings",
            .src =
            \\let s: string | null = null; console.log(s ?? "none", (s ?? "none").length); s = "abc"; console.log(s ?? "none", (s ?? "x").length, s || "e"); const d = s ?? "z"; console.log(d.toUpperCase());
            \\let n: number | null = null; console.log(n ?? 7); n = 2.5; console.log(n ?? 7, n !== null ? n * 2 : 0); console.log([1, 2].map((x) => x > 1), [1, 2].map((x) => x > 1).join("|"));
            \\class U { name: string | null = null; age: number | null = null; tags: string[] | null = null; }
            \\const u = new U(); console.log(u.name, u.age); u.age = 4; console.log(u.age);
            \\function pick(c: boolean): string | null { return c ? "yes" : null; } console.log(pick(true), pick(false)); const y = pick(true); if (y !== null) console.log(y.length, y + "!");
            \\function both(a: string | null, b: string | null): boolean { return a === b; } console.log(both("q", "q"), both("q", null), both(null, null), both("q", "r"));
            \\let last: string | null = null; for (const w of ["k", "k", "l"]) { if (w === last) console.log("same"); last = w; } console.log(last);
            \\let a: number[] | null = null; function setA(): void { a = [1, 2]; } setA(); if (a) { let t = 0; for (const x of a as number[]) t += x; console.log(t); }
            \\const run = (f: (() => number) | null): number => f ? f() : -1; console.log(run(null), run(() => 3));
            \\let e = ""; let q: string | undefined; if (!q) console.log("empty"); q = ""; if (!q) console.log("still"); q = "w"; if (q) console.log(q, e === "", q === "w", q !== "v");
            \\switch (q) { case "w": console.log("W"); break; default: console.log("D"); }
            \\let i = 0; let step: (() => void) | null = null; step = () => { i++; }; step(); step(); console.log(i);
            ,
            .expected =
            \\none 4
            \\abc 3 abc
            \\ABC
            \\7
            \\2.5 5
            \\[ false, true ] false|true
            \\null null
            \\4
            \\yes null
            \\3 yes!
            \\true false true false
            \\same
            \\l
            \\3
            \\-1 3
            \\empty
            \\still
            \\w true true true
            \\W
            \\2
            \\
            ,
        },
        .{
            .name = "nullable-values-in-plain-places",
            .src =
            \\let u: number | null = null; u = 4; console.log(u === 4, u !== 5, u == 4, u === 5, 4 === u); let z; z = 5; console.log(z === 5, z === 6);
            \\let s: string | null = null; s = "b"; const list = ["a", "b"]; console.log(list.includes(s), list.indexOf(s), "abc".includes(s), "abc".indexOf(s), "b".startsWith(s)); list.push(s); console.log(list.join(""), [s, "c"].join("-")); list[0] = s; console.log(list[0], list.length);
            \\const nums: number[] = []; nums.push(u); nums.push(1); console.log(nums[0], nums.join(","), "x".repeat(u), "abcdef".slice(u), Math.max(u, 9), [u, 2][0]);
            \\const m = new Map<string, number>(); m.set(s, u); console.log(m.get("b"), m.get(s), m.has(s));
            \\class P { name: string; age: number; constructor(name: string, age: number) { this.name = name; this.age = age; } rename(n: string | null): void { if (n) this.name = n; } }
            \\const p = new P(s, u); console.log(p.name, p.age); p.rename("zz"); console.log(p.name, p.name.length); p.rename(null); console.log(p.name); p.name = s; console.log(p.name + "!");
            \\const o = { k: s, v: u }; console.log(o.k, o.v); try { throw new Error(s); } catch (e) { console.log((e as Error).message); }
            \\switch (u) { case 3: console.log("three"); break; case 4: console.log("four"); break; } function pad(q: string): string { return q.padStart(3, "."); } console.log(pad(s), `${s}${u}`, s.length + u, s < "c");
            \\function first(xs: string[]): string | undefined { return xs.length > 0 ? xs[0] : undefined; } console.log(first(["k"]), first([])); const f = first(["w"]); if (f !== undefined) console.log(f.toUpperCase(), f === "w"); console.log(JSON.stringify(s), typeof s);
            \\function twice(n: number): number { return n * 2; } function maybeTwice(n: number | null): number { if (n === null) return 0; return twice(n) + n; } console.log(maybeTwice(4), maybeTwice(null), maybeTwice(1.5), twice(u)); console.log(JSON.stringify({ a: s, b: u, c: null, d: true }), s >= "b", s > "zz");
            ,
            .expected =
            \\true true true false true
            \\true false
            \\true 1 true 1 true
            \\abb b-c
            \\b 3
            \\4 4,1 xxxx ef 9 4
            \\4 4 true
            \\b 4
            \\zz 2
            \\zz
            \\b!
            \\b 4
            \\b
            \\four
            \\..b b4 5 true
            \\k undefined
            \\W true
            \\"b" string
            \\12 0 4.5 8
            \\{"a":"b","b":4,"c":null,"d":true} true false
            \\
            ,
        },
    };
    for (programs) |program| try expectNativeOutput(program.name, program.src, program.expected);
}

test "AOT native binary matches Node.js on typed arrays and nested arrays" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    const programs = [_]struct { name: []const u8, src: []const u8, expected: []const u8 }{
        .{
            .name = "typed-arrays",
            .src =
            \\const a = new Uint8Array([1, 2, 300]); console.log(a[2], a.length); a[0] = 257; a[1] = -1; console.log(a[0], a[1]);
            \\const b = new Int8Array([127, 128, 255, -129]); console.log(b[0], b[1], b[2], b[3]);
            \\const c = new Uint16Array([65536, 65537, -1]); console.log(c[0], c[1], c[2]); const d = new Int16Array([32768, 40000]); console.log(d[0], d[1]);
            \\const e = new Int32Array([2147483648, 4294967297]); console.log(e[0], e[1]); const f = new Uint32Array([-1, 4294967296]); console.log(f[0], f[1]);
            \\const g = new Uint8ClampedArray([300, -5, 1.5, 2.5, 0.4]); console.log(g[0], g[1], g[2], g[3], g[4]);
            \\const h = new Float32Array([0.1, 1.5]); console.log(h[0], h[1]); const i = new Float64Array([0.1]); console.log(i[0]);
            \\const j = new Uint8Array(4); j[0] = 1.9; j[1] = 255; j[1]++; j[2] += 513; j[3] = 256.7; console.log(j[0], j[1], j[2], j[3]);
            \\j.fill(260); console.log(j[0], j[3]); j.set([1000, 7], 1); console.log(j[1], j[2]); const k = j.map((x) => x * 100); console.log(k[0], k[1], k[2]);
            \\const l = Uint8Array.from([256, 511]); console.log(l[0], l[1]); const m = Uint8Array.of(258, 3); console.log(m[0], m[1]);
            \\function put(buf: Uint8Array, at: number, v: number): void { buf[at] = v; } put(a, 2, 1023); console.log(a[2]);
            \\class Box { data: Uint8Array; constructor(n: number) { this.data = new Uint8Array(n); } add(v: number): void { this.data[0] += v; } } const x = new Box(2); x.add(200); x.add(100); console.log(x.data[0]);
            \\let sum = 0; for (const v of new Uint8Array([255, 256, 257])) sum += v; console.log(sum); const n = new Uint8Array(a); console.log(n[2]); const o = new Uint8Array(new Int32Array([700])); console.log(o[0]);
            \\console.log((j[0] = 999), j[0], NaN); j[0] = NaN; j[1] = Infinity; console.log(j[0], j[1]);
            ,
            .expected =
            \\44 3
            \\1 255
            \\127 -128 -1 127
            \\0 1 65535
            \\-32768 -25536
            \\-2147483648 1
            \\4294967295 0
            \\255 0 2 2 0
            \\0.10000000149011612 1.5
            \\0.1
            \\1 0 1 0
            \\4 4
            \\232 7
            \\144 160 188
            \\0 255
            \\2 3
            \\255
            \\44
            \\256
            \\255
            \\188
            \\999 231 NaN
            \\0 0
            \\
            ,
        },
        .{
            .name = "typed-arrays-everywhere",
            .src =
            \\function first(a: Float64Array): number { return a[0]; } console.log(first(new Float64Array([1.5, 2])));
            \\function total(a: Float32Array): number { let t = 0; for (const v of a) t += v; return t; } console.log(total(new Float32Array([0.5, 0.25])));
            \\function sumOf(a: Uint8Array) { let t = 0; for (let i = 0; i < a.length; i++) t += a[i]; return t; } console.log(sumOf(new Uint8Array([250, 260])));
            \\function make(n: number): Uint16Array { const r = new Uint16Array(n); for (let i = 0; i < n; i++) r[i] = 65530 + i * 3; return r; } console.log(make(4)); const mk = make(3); mk[0] -= 65531; console.log(mk[0]);
            \\const G = new Uint8Array(4); function setG(i: number, v: number) { G[i] = v; } setG(1, 256 + 7); setG(2, 3.99); console.log(G); G[3] = -1; console.log(G[3], G);
            \\let maybe: Uint8Array | null = null; maybe = new Uint8Array([1, 2]); maybe[0] = 511; console.log(maybe[0], maybe.length);
            \\const s = new Uint8Array([10, 9, 1]); s.sort(); console.log(s); console.log(s.reverse(), s.indexOf(9), s.includes(10)); console.log(s.join("-"), String(s), `${s}`, JSON.stringify(s));
            \\const spread = [...new Uint8Array([1, 257])]; console.log(spread, spread.length); const w = s.with(0, 300); console.log(w, s);
            \\const f32 = new Float32Array(3); f32[0] = 0.1; f32[1] += 0.2; f32.fill(1.1, 2); console.log(f32); f32.set([9.9], 1); console.log(f32[1]);
            \\const i8 = Int8Array.from([1, 2, 3], (x) => x * 100); console.log(i8); const c = Uint8ClampedArray.from([1, 2, 3], (x) => x * 100.5); console.log(c); c[0] += 1000; c[1] -= 5000; console.log(c[0], c[1]);
            \\console.log(Uint8Array.from("123"), Uint8Array.from(new Set([1, 300])), new Uint8Array(new Set([5]))); console.log(Array.isArray(s), Array.from(s)); [s[0], s[1]] = [1000, 2000]; console.log(s);
            \\const u32 = new Uint32Array(2); u32[0] = 4294967295; u32[0]++; u32[1]--; console.log(u32); u32[0] = 5; u32[0] <<= 31; console.log(u32[0]); const x32 = new Int32Array(1); x32[0] = 2147483647; x32[0]++; console.log(x32[0], ++x32[0]);
            \\class Img { px = new Uint8ClampedArray(4); w: Uint8Array = new Uint8Array(2); set(i: number, v: number) { this.px[i] = v; this.w[i] = v; } } const im = new Img(); im.set(0, 300); im.set(1, -20); console.log(im.px, im.w);
            \\const t2: Uint8Array[] = [new Uint8Array([1]), new Uint8Array([2, 3])]; t2[1][0] = 260; console.log(t2, t2[1][0]); console.log(s.map((v, i) => v + i).filter((v) => v > 1), s.reduce((a, b) => a + b, 0)); console.log(new TextEncoder().encode("hi"));
            ,
            .expected =
            \\1.5
            \\0.75
            \\254
            \\Uint16Array(4) [ 65530, 65533, 0, 3 ]
            \\65535
            \\Uint8Array(4) [ 0, 7, 3, 0 ]
            \\255 Uint8Array(4) [ 0, 7, 3, 255 ]
            \\255 2
            \\Uint8Array(3) [ 1, 9, 10 ]
            \\Uint8Array(3) [ 10, 9, 1 ] 1 true
            \\10-9-1 10,9,1 10,9,1 {"0":10,"1":9,"2":1}
            \\[ 1, 1 ] 2
            \\Uint8Array(3) [ 44, 9, 1 ] Uint8Array(3) [ 10, 9, 1 ]
            \\Float32Array(3) [
            \\  0.10000000149011612,
            \\  0.20000000298023224,
            \\  1.100000023841858
            \\]
            \\9.899999618530273
            \\Int8Array(3) [ 100, -56, 44 ]
            \\Uint8ClampedArray(3) [ 100, 201, 255 ]
            \\255 0
            \\Uint8Array(3) [ 1, 2, 3 ] Uint8Array(2) [ 1, 44 ] Uint8Array(1) [ 5 ]
            \\false [ 10, 9, 1 ]
            \\Uint8Array(3) [ 232, 208, 1 ]
            \\Uint32Array(2) [ 0, 4294967295 ]
            \\2147483648
            \\-2147483648 -2147483647
            \\Uint8ClampedArray(4) [ 255, 0, 0, 0 ] Uint8Array(2) [ 44, 236 ]
            \\[ Uint8Array(1) [ 1 ], Uint8Array(2) [ 4, 3 ] ] 4
            \\Uint8Array(3) [ 232, 209, 3 ] 441
            \\Uint8Array(2) [ 104, 105 ]
            \\
            ,
        },
        .{
            .name = "typed-arrays-printed",
            .src =
            \\console.log(new Uint8Array([1, 2, 300])); console.log(new Float64Array([0.5])); console.log(new Uint8Array(0)); console.log([new Uint8Array([1])]); console.log(new Uint8Array(3).map((x) => x + 257)); const u = new Uint8Array([5, 6, 7]); console.log(u.slice(1), u.subarray(0, 2), u.filter((x) => x > 5));
            ,
            .expected =
            \\Uint8Array(3) [ 1, 2, 44 ]
            \\Float64Array(1) [ 0.5 ]
            \\Uint8Array(0) []
            \\[ Uint8Array(1) [ 1 ] ]
            \\Uint8Array(3) [ 1, 1, 1 ]
            \\Uint8Array(2) [ 6, 7 ] Uint8Array(2) [ 5, 6 ] Uint8Array(2) [ 6, 7 ]
            \\
            ,
        },
        .{
            .name = "nested-arrays-printed",
            .src =
            \\console.log([[1, 2], [3, 4]]); console.log([["a"], ["b", "c"]]); console.log([[1.5, 2], [3]]); console.log([[true], [false, true]]);
            \\console.log([[], [1]]); console.log([[[1, 2]], [[3], [4]]]); console.log([[[[1]]]]); const g: number[][] = []; console.log(g); g.push([1, 2]); g.push([]); console.log(g, g.length);
            \\const r = [1, 2, 3].map((x) => [x, x * 2]); console.log(r); function show(m: number[][]): void { console.log("m", m, "end"); } show([[1], [2, 3]]);
            \\console.log([[1, 2, 3, 4, 5, 6, 7], [8]]); console.log([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]); console.log(["it's", 'say "hi"', "a\nb"]);
            \\const big: number[][] = []; for (let i = 0; i < 10; i++) big.push([i, i * 10, i * 100]); console.log(big);
            \\const words = [["alpha", "beta", "gamma"], ["delta", "epsilon", "zeta"], ["eta", "theta", "iota"], ["kappa", "lambda", "mu"]]; console.log(words);
            \\const long: number[] = []; for (let i = 0; i < 120; i++) long.push(i); console.log(long); console.log([long]);
            \\console.log(Object.entries({ a: 1, b: 2 })); class M { rows: string[][] = [["x"]]; } console.log(new M().rows);
            ,
            .expected =
            \\[ [ 1, 2 ], [ 3, 4 ] ]
            \\[ [ 'a' ], [ 'b', 'c' ] ]
            \\[ [ 1.5, 2 ], [ 3 ] ]
            \\[ [ true ], [ false, true ] ]
            \\[ [], [ 1 ] ]
            \\[ [ [ 1, 2 ] ], [ [ 3 ], [ 4 ] ] ]
            \\[ [ [ [Array] ] ] ]
            \\[]
            \\[ [ 1, 2 ], [] ] 2
            \\[ [ 1, 2 ], [ 2, 4 ], [ 3, 6 ] ]
            \\m [ [ 1 ], [ 2, 3 ] ] end
            \\[
            \\  [
            \\    1, 2, 3, 4,
            \\    5, 6, 7
            \\  ],
            \\  [ 8 ]
            \\]
            \\[
            \\  1, 2, 3, 4,  5,
            \\  6, 7, 8, 9, 10
            \\]
            \\[ "it's", 'say "hi"', 'a\nb' ]
            \\[
            \\  [ 0, 0, 0 ],
            \\  [ 1, 10, 100 ],
            \\  [ 2, 20, 200 ],
            \\  [ 3, 30, 300 ],
            \\  [ 4, 40, 400 ],
            \\  [ 5, 50, 500 ],
            \\  [ 6, 60, 600 ],
            \\  [ 7, 70, 700 ],
            \\  [ 8, 80, 800 ],
            \\  [ 9, 90, 900 ]
            \\]
            \\[
            \\  [ 'alpha', 'beta', 'gamma' ],
            \\  [ 'delta', 'epsilon', 'zeta' ],
            \\  [ 'eta', 'theta', 'iota' ],
            \\  [ 'kappa', 'lambda', 'mu' ]
            \\]
            \\[
            \\   0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11,
            \\  12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23,
            \\  24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
            \\  36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
            \\  48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59,
            \\  60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71,
            \\  72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83,
            \\  84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95,
            \\  96, 97, 98, 99,
            \\  ... 20 more items
            \\]
            \\[
            \\  [
            \\     0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11,
            \\    12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23,
            \\    24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
            \\    36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
            \\    48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59,
            \\    60, 61, 62, 63, 64, 65, 66, 67, 68, 69, 70, 71,
            \\    72, 73, 74, 75, 76, 77, 78, 79, 80, 81, 82, 83,
            \\    84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95,
            \\    96, 97, 98, 99,
            \\    ... 20 more items
            \\  ]
            \\]
            \\[ [ 'a', 1 ], [ 'b', 2 ] ]
            \\[ [ 'x' ] ]
            \\
            ,
        },
        .{
            .name = "nested-arrays-as-text",
            .src =
            \\const m = [[1, 2], [3]]; console.log(JSON.stringify(m)); console.log(String(m)); console.log(`${m}`); console.log(m.join(";")); console.log(JSON.stringify([["a"], []])); console.log(m.toString());
            \\console.log(JSON.stringify([[[1.5]], [[2]]])); console.log(JSON.stringify([true, false])); console.log(JSON.stringify({ m }));
            ,
            .expected =
            \\[[1,2],[3]]
            \\1,2,3
            \\1,2,3
            \\1,2;3
            \\[["a"],[]]
            \\1,2,3
            \\[[[1.5]],[[2]]]
            \\[true,false]
            \\{"m":[[1,2],[3]]}
            \\
            ,
        },
        .{
            .name = "nested-arrays-everywhere",
            .src =
            \\const e: string[][] = []; e.push(["a", "b"]); e.push([]); console.log(e, JSON.stringify(e), String(e)); console.log([[], []], [[[]]], [[["a"]], []]);
            \\const three: string[][][] = [[["x", "y"], ["z"]], [[]]]; console.log(three); console.log(JSON.stringify(three)); console.log(three[0], three[0][1], three.length); const deep = [[[["q"]]]]; console.log(deep); console.log(JSON.stringify(deep)); console.log(String(deep));
            \\class T { cells: number[][] = [[1, 2], [3, 4]]; names: string[][]; constructor() { this.names = [["n"]]; } show() { console.log(this.cells, this.names); return JSON.stringify(this.cells); } } const t = new T(); console.log(t.show()); console.log(JSON.stringify(t)); t.cells[0][1] = 9; t.cells.push([5]); console.log(t.cells);
            \\function grid(w: number, h: number): number[][] { const g: number[][] = []; for (let y = 0; y < h; y++) { const row: number[] = []; for (let x = 0; x < w; x++) row.push(x * y); g.push(row); } return g; } console.log(grid(3, 3)); console.log(grid(8, 4)); console.log(grid(2, 12));
            \\console.log(Array.from({ length: 2 }, () => [0, 0])); console.log(Array.from({ length: 2 }, (_, i) => ["r" + i])); const z = new Array(2).fill(0).map(() => new Array(3).fill(0)); z[0][1] = 5; console.log(z);
            \\function dump(o: { rows: string[][]; id: number }): void { console.log(o.rows, JSON.stringify(o.rows)); } dump({ rows: [["a"], ["b"]], id: 1 }); dump({ rows: [], id: 2 }); console.log(JSON.stringify({ a: [[1.5]], b: { c: [["s"]] }, d: [true] }));
            \\const a1 = [[1], [2]]; const b1 = a1.concat([[3]]); console.log(b1, a1.slice(1), [...a1, [7]], a1.flat(), a1.filter((r) => r[0] > 1)); console.log("" + a1, a1 + "!", [1, 2] + "", "x" + ["p", "q"]); let acc = "s:"; acc += [1, 2]; console.log(acc);
            \\console.log(["a".repeat(30), "b".repeat(30), "c".repeat(30), "d".repeat(30)]); console.log(["é", "日本", "😀", "tab\t", "back\\slash", "null\0", "\x1b[0m"]); console.log(["it's \"both\"", "`all` ' \""]); console.log([["line one that is fairly long and has\na break in it ".repeat(3)]]);
            \\console.log([0.1, -0, 1e21, NaN, Infinity]); console.log([1.5, 2.25, 3, 4, 5, 6, 7.125]); console.log([true, false, true, true, false, true, true, false]); console.log(["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"]); console.log(["apple", "fig", "banana", "kiwi", "cherry", "date", "elderberry", "grape"]);
            \\const pairs: [string, number][] = [["a", 1], ["b", 2]]; console.log(pairs.length); console.log("ab cd".split(" ").map((s) => s.split(""))); console.log(Object.entries({ x: "1", y: "2" }), JSON.stringify(Object.entries({ x: 1.5 })));
            \\const words = ["one", null, "two"]; console.log(words.length); const cp = structuredClone(a1); cp[0][0] = 50; console.log(cp, a1); const cond = a1.length > 1 ? [[1]] : [[2]]; console.log(cond); for (const row of a1) console.log(row, `${row}`); const [r0, r1] = a1; console.log(r0, r1); const { rows } = { rows: [["d"]] }; console.log(rows);
            ,
            .expected =
            \\[ [ 'a', 'b' ], [] ] [["a","b"],[]] a,b,
            \\[ [], [] ] [ [ [] ] ] [ [ [ 'a' ] ], [] ]
            \\[ [ [ 'x', 'y' ], [ 'z' ] ], [ [] ] ]
            \\[[["x","y"],["z"]],[[]]]
            \\[ [ 'x', 'y' ], [ 'z' ] ] [ 'z' ] 2
            \\[ [ [ [Array] ] ] ]
            \\[[[["q"]]]]
            \\q
            \\[ [ 1, 2 ], [ 3, 4 ] ] [ [ 'n' ] ]
            \\[[1,2],[3,4]]
            \\{"cells":[[1,2],[3,4]],"names":[["n"]]}
            \\[ [ 1, 9 ], [ 3, 4 ], [ 5 ] ]
            \\[ [ 0, 0, 0 ], [ 0, 1, 2 ], [ 0, 2, 4 ] ]
            \\[
            \\  [
            \\    0, 0, 0, 0,
            \\    0, 0, 0, 0
            \\  ],
            \\  [
            \\    0, 1, 2, 3,
            \\    4, 5, 6, 7
            \\  ],
            \\  [
            \\    0,  2,  4,  6,
            \\    8, 10, 12, 14
            \\  ],
            \\  [
            \\     0,  3,  6,  9,
            \\    12, 15, 18, 21
            \\  ]
            \\]
            \\[
            \\  [ 0, 0 ],  [ 0, 1 ],
            \\  [ 0, 2 ],  [ 0, 3 ],
            \\  [ 0, 4 ],  [ 0, 5 ],
            \\  [ 0, 6 ],  [ 0, 7 ],
            \\  [ 0, 8 ],  [ 0, 9 ],
            \\  [ 0, 10 ], [ 0, 11 ]
            \\]
            \\[ [ 0, 0 ], [ 0, 0 ] ]
            \\[ [ 'r0' ], [ 'r1' ] ]
            \\[ [ 0, 5, 0 ], [ 0, 0, 0 ] ]
            \\[ [ 'a' ], [ 'b' ] ] [["a"],["b"]]
            \\[] []
            \\{"a":[[1.5]],"b":{"c":[["s"]]},"d":[true]}
            \\[ [ 1 ], [ 2 ], [ 3 ] ] [ [ 2 ] ] [ [ 1 ], [ 2 ], [ 7 ] ] [ 1, 2 ] [ [ 2 ] ]
            \\1,2 1,2! 1,2 xp,q
            \\s:1,2
            \\[
            \\  'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            \\  'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            \\  'cccccccccccccccccccccccccccccc',
            \\  'dddddddddddddddddddddddddddddd'
            \\]
            \\[ 'é', '日本', '😀', 'tab\t', 'back\\slash', 'null\x00', '\x1B[0m' ]
            \\[ `it's "both"`, '`all` \' "' ]
            \\[
            \\  [
            \\    'line one that is fairly long and has\n' +
            \\      'a break in it line one that is fairly long and has\n' +
            \\      'a break in it line one that is fairly long and has\n' +
            \\      'a break in it '
            \\  ]
            \\]
            \\[ 0.1, -0, 1e+21, NaN, Infinity ]
            \\[
            \\    1.5, 2.25, 3,
            \\      4,    5, 6,
            \\  7.125
            \\]
            \\[
            \\  true,  false,
            \\  true,  true,
            \\  false, true,
            \\  true,  false
            \\]
            \\[
            \\  'a', 'b', 'c', 'd',
            \\  'e', 'f', 'g', 'h',
            \\  'i', 'j'
            \\]
            \\[
            \\  'apple',      'fig',
            \\  'banana',     'kiwi',
            \\  'cherry',     'date',
            \\  'elderberry', 'grape'
            \\]
            \\2
            \\[ [ 'a', 'b' ], [ 'c', 'd' ] ]
            \\[ [ 'x', '1' ], [ 'y', '2' ] ] [["x",1.5]]
            \\3
            \\[ [ 50 ], [ 2 ] ] [ [ 1 ], [ 2 ] ]
            \\[ [ 1 ] ]
            \\[ 1 ] 1
            \\[ 2 ] 2
            \\[ 1 ] [ 2 ]
            \\[ [ 'd' ] ]
            \\
            ,
        },
        .{
            .name = "null-among-strings",
            .src =
            \\const y = ["a", undefined, null]; console.log(y, y.join("|")); console.log(JSON.stringify(y), String(y));
            \\const x = [["a", null], ["b"]]; console.log(x, JSON.stringify(x), `${x}`);
            ,
            .expected =
            \\[ 'a', undefined, null ] a||
            \\["a",null,null] a,,
            \\[ [ 'a', null ], [ 'b' ] ] [["a",null],["b"]] a,,b
            \\
            ,
        },
    };
    for (programs) |program| try expectNativeOutput(program.name, program.src, program.expected);
}

test "AOT native binary matches Node.js on printed objects, mixed arrays, tuples, maps of arrays and array lengths" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    Io.Dir.cwd().access(std.testing.io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;
    const programs = [_]struct { name: []const u8, src: []const u8, expected: []const u8 }{
        .{
            .name = "printing-objects",
            .src =
            \\const o = { a: 1, b: "x" };
            \\console.log(o);
            \\console.log("v:", o, 5);
            \\console.log({ m: [[1, 2]], t: true, n: null, u: undefined, f: 1.5 });
            \\console.log([{ a: 1 }, { a: 2 }]);
            \\console.log({});
            \\console.log({ in: { x: { y: { z: 1 } } } });
            \\class Rect { w: number; h: number; name = "r"; constructor(w: number, h: number) { this.w = w; this.h = h; } area() { return this.w * this.h; } }
            \\const r = new Rect(1.5, 2);
            \\console.log(r);
            \\console.log([r, new Rect(3, 4)]);
            \\console.log({ r });
            \\class Sq extends Rect { tags: string[] = ["a", "b"]; }
            \\console.log(new Sq(2, 2));
            \\class Empty {}
            \\console.log(new Empty(), [new Empty()]);
            \\function show(x: { a: number; b: string }) { console.log(x); console.log(JSON.stringify(x)); }
            \\show(o);
            \\show({ a: 5, b: "q" });
            \\function showR(q: Rect) { console.log(q, JSON.stringify(q)); }
            \\showR(r);
            \\function any2(z) { console.log(z); }
            \\any2(o);
            \\interface P { name: string; tags: string[]; pos: { x: number; y: number } }
            \\const p: P = { name: "n", tags: ["t1", "t2"], pos: { x: 1, y: -2.5 } };
            \\console.log(p);
            \\function pr(p: P) { console.log(p, p.pos); return JSON.stringify(p); }
            \\console.log(pr(p));
            \\console.log({ "a-b": 1, $x: 2, "3d": 3, ok_1: 4 });
            \\console.log({ long1: "aaaaaaaaaaaaaaaaaaaaaaaa", long2: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbb", long3: "ccccccccccccccccc", d: 1 });
            \\console.log({ list: [{ id: 1, name: "one" }, { id: 2, name: "two" }], total: 2 });
            \\const list = [{ id: 1, tags: ["x"] }, { id: 2, tags: [] }];
            \\console.log(list);
            \\for (const l of list) console.log(l);
            \\console.log(list.map((l) => ({ id: l.id * 2 })));
            \\console.log(list[0], list.find((l) => l.id === 2));
            \\const { id, ...rest } = { id: 1, tags: ["x"] };
            \\console.log(id, rest);
            \\console.log({ ...o, c: [1] });
            \\function mk(i: number) { return { i, sq: i * i }; }
            \\console.log(mk(3));
            \\console.log([1, 2].map(mk));
            \\const maybe: Rect | null = r.w > 1 ? r : null;
            \\console.log(maybe);
            \\let nothing: Rect | null = null;
            \\console.log(nothing);
            \\nothing = r;
            \\console.log(nothing);
            ,
            .expected =
            \\{ a: 1, b: 'x' }
            \\v: { a: 1, b: 'x' } 5
            \\{ m: [ [ 1, 2 ] ], t: true, n: null, u: undefined, f: 1.5 }
            \\[ { a: 1 }, { a: 2 } ]
            \\{}
            \\{ in: { x: { y: [Object] } } }
            \\Rect { w: 1.5, h: 2, name: 'r' }
            \\[ Rect { w: 1.5, h: 2, name: 'r' }, Rect { w: 3, h: 4, name: 'r' } ]
            \\{ r: Rect { w: 1.5, h: 2, name: 'r' } }
            \\Sq { w: 2, h: 2, name: 'r', tags: [ 'a', 'b' ] }
            \\Empty {} [ Empty {} ]
            \\{ a: 1, b: 'x' }
            \\{"a":1,"b":"x"}
            \\{ a: 5, b: 'q' }
            \\{"a":5,"b":"q"}
            \\Rect { w: 1.5, h: 2, name: 'r' } {"w":1.5,"h":2,"name":"r"}
            \\{ a: 1, b: 'x' }
            \\{ name: 'n', tags: [ 't1', 't2' ], pos: { x: 1, y: -2.5 } }
            \\{ name: 'n', tags: [ 't1', 't2' ], pos: { x: 1, y: -2.5 } } { x: 1, y: -2.5 }
            \\{"name":"n","tags":["t1","t2"],"pos":{"x":1,"y":-2.5}}
            \\{ 'a-b': 1, '$x': 2, '3d': 3, ok_1: 4 }
            \\{
            \\  long1: 'aaaaaaaaaaaaaaaaaaaaaaaa',
            \\  long2: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
            \\  long3: 'ccccccccccccccccc',
            \\  d: 1
            \\}
            \\{ list: [ { id: 1, name: 'one' }, { id: 2, name: 'two' } ], total: 2 }
            \\[ { id: 1, tags: [ 'x' ] }, { id: 2, tags: [] } ]
            \\{ id: 1, tags: [ 'x' ] }
            \\{ id: 2, tags: [] }
            \\[ { id: 2 }, { id: 4 } ]
            \\{ id: 1, tags: [ 'x' ] } { id: 2, tags: [] }
            \\1 { tags: [ 'x' ] }
            \\{ a: 1, b: 'x', c: [ 1 ] }
            \\{ i: 3, sq: 9 }
            \\[ { i: 1, sq: 1 }, { i: 2, sq: 4 } ]
            \\Rect { w: 1.5, h: 2, name: 'r' }
            \\null
            \\Rect { w: 1.5, h: 2, name: 'r' }
            \\
            ,
        },
        .{
            .name = "circular-objects",
            .src =
            \\interface N { v: number; next: N | null }
            \\const a: N = { v: 1, next: null };
            \\const b: N = { v: 2, next: a };
            \\console.log(b);
            \\console.log(JSON.stringify(b));
            \\a.next = b;
            \\console.log(a);
            \\class Tree { kids: Tree[] = []; name: string; constructor(name: string) { this.name = name; } add(t: Tree) { this.kids.push(t); return this; } }
            \\const t = new Tree("root").add(new Tree("l").add(new Tree("ll").add(new Tree("lll")))).add(new Tree("r"));
            \\console.log(t);
            \\console.log(JSON.stringify(t));
            ,
            .expected =
            \\{ v: 2, next: { v: 1, next: null } }
            \\{"v":2,"next":{"v":1,"next":null}}
            \\<ref *1> { v: 1, next: { v: 2, next: [Circular *1] } }
            \\Tree {
            \\  kids: [ Tree { kids: [Array], name: 'l' }, Tree { kids: [], name: 'r' } ],
            \\  name: 'root'
            \\}
            \\{"kids":[{"kids":[{"kids":[{"kids":[],"name":"lll"}],"name":"ll"}],"name":"l"},{"kids":[],"name":"r"}],"name":"root"}
            \\
            ,
        },
        .{
            .name = "mixed-arrays",
            .src =
            \\console.log([1, "a"]);
            \\console.log([null, undefined]);
            \\console.log([1, null, "a", true, 2.5]);
            \\console.log([1, null]);
            \\console.log([[1, "a"], ["b", 2]]);
            \\console.log(JSON.stringify([1, "a", null, true]), [1, "a", null].join("-"), String([1, "a"]));
            \\console.log([undefined, 1]);
            \\const m = [1, "two", true, null];
            \\for (const x of m) console.log(x, typeof x);
            \\console.log(m[0], m[1], m.length, m[3] === null, m[1] === "two");
            \\m.push("z");
            \\m.push(9);
            \\m[0] = "first";
            \\console.log(m);
            \\m.forEach((x, i) => console.log(i, x));
            \\const tup: [string, number] = ["age", 41];
            \\console.log(tup[0], tup[1], tup[1] + 1);
            \\console.log(tup);
            \\const [k, v] = tup;
            \\console.log(k, v, v * 2, k.toUpperCase());
            \\function pair(): [string, number] { return ["p", 7]; }
            \\const [pk, pv] = pair();
            \\console.log(pk, pv + 1);
            \\function f(xs: (string | number)[]) { for (const x of xs) { if (typeof x === "number") console.log(x + 1); else console.log(x.length); } return xs.length; }
            \\console.log(f([1, "abc", 2.5]));
            \\console.log(m.map((x) => typeof x));
            \\console.log(m.filter((x) => typeof x === "string"));
            \\console.log(m.includes("two"), m.indexOf(true));
            \\const objs = [{ a: 1 }, null, { a: 2 }];
            \\console.log(objs);
            \\console.log(["s", { a: 1 }, [1, 2], 3]);
            \\const nn = [1, 2, null, 4];
            \\let sum = 0;
            \\for (const n of nn) if (n !== null) sum += n;
            \\console.log(sum);
            \\console.log([true, 1], [1.5, "x"], ["x", 1.5]);
            \\console.log([...[1, 2], "c"]);
            \\console.log([[1], null, "x"]);
            ,
            .expected =
            \\[ 1, 'a' ]
            \\[ null, undefined ]
            \\[ 1, null, 'a', true, 2.5 ]
            \\[ 1, null ]
            \\[ [ 1, 'a' ], [ 'b', 2 ] ]
            \\[1,"a",null,true] 1-a- 1,a
            \\[ undefined, 1 ]
            \\1 number
            \\two string
            \\true boolean
            \\null object
            \\1 two 4 true true
            \\[ 'first', 'two', true, null, 'z', 9 ]
            \\0 first
            \\1 two
            \\2 true
            \\3 null
            \\4 z
            \\5 9
            \\age 41 42
            \\[ 'age', 41 ]
            \\age 41 82 AGE
            \\p 8
            \\2
            \\3
            \\3.5
            \\3
            \\[ 'string', 'string', 'boolean', 'object', 'string', 'number' ]
            \\[ 'first', 'two', 'z' ]
            \\true 2
            \\[ { a: 1 }, null, { a: 2 } ]
            \\[ 's', { a: 1 }, [ 1, 2 ], 3 ]
            \\7
            \\[ true, 1 ] [ 1.5, 'x' ] [ 'x', 1.5 ]
            \\[ 1, 2, 'c' ]
            \\[ [ 1 ], null, 'x' ]
            \\
            ,
        },
        .{
            .name = "arrays-in-maps",
            .src =
            \\const m = new Map<string, number[]>();
            \\m.set("k", [1, 2]);
            \\console.log(m.get("k"));
            \\m.get("k")!.push(3);
            \\console.log(m.get("k"), m.get("k")!.length, m.get("k")![0] + 0.5);
            \\for (const [k, v] of m) console.log(k, v);
            \\m.forEach((v, k) => console.log(k, v));
            \\for (const v of m.values()) console.log(v);
            \\console.log([...m.values()]);
            \\const w = new Map<string, string[]>();
            \\w.set("a", ["x"]);
            \\if (!w.has("b")) w.set("b", []);
            \\w.get("b")!.push("y");
            \\console.log(w.get("a"), w.get("b"), w.get("a")![0].toUpperCase());
            \\const u = new Map();
            \\u.set(1, [1.5, 2]);
            \\console.log(u.get(1));
            \\const init = new Map([["q", [1, 2.5]], ["r", [3]]]);
            \\console.log(init.get("q"), init.get("r"));
            \\function total(m: Map<string, number[]>): number { let t = 0; for (const xs of m.values()) for (const x of xs) t += x; return t; }
            \\console.log(total(m), total(new Map([["z", [0.5, 1]]])));
            \\class G { adj: Map<number, number[]> = new Map(); add(a: number, b: number) { if (!this.adj.has(a)) this.adj.set(a, []); this.adj.get(a)!.push(b); } show(a: number) { console.log(this.adj.get(a)); } }
            \\const g = new G();
            \\g.add(1, 2);
            \\g.add(1, 3.5);
            \\g.show(1);
            \\const groups = new Map<string, number[]>();
            \\for (const n of [1, 2, 3, 4.5]) { const key = n % 2 === 0 ? "even" : "odd"; const cur = groups.get(key) ?? []; cur.push(n); groups.set(key, cur); }
            \\console.log(groups.get("even"), groups.get("odd"));
            \\const mo = new Map<string, { n: number }>();
            \\mo.set("a", { n: 1 });
            \\console.log(mo.get("a"));
            \\const nested = new Map<string, number[][]>();
            \\nested.set("g", [[1], [2, 3]]);
            \\console.log(nested.get("g"), nested.get("zz"));
            ,
            .expected =
            \\[ 1, 2 ]
            \\[ 1, 2, 3 ] 3 1.5
            \\k [ 1, 2, 3 ]
            \\k [ 1, 2, 3 ]
            \\[ 1, 2, 3 ]
            \\[ [ 1, 2, 3 ] ]
            \\[ 'x' ] [ 'y' ] X
            \\[ 1.5, 2 ]
            \\[ 1, 2.5 ] [ 3 ]
            \\6 1.5
            \\[ 2, 3.5 ]
            \\[ 2 ] [ 1, 3, 4.5 ]
            \\{ n: 1 }
            \\[ [ 1 ], [ 2, 3 ] ] undefined
            \\
            ,
        },
        .{
            .name = "typed-array-length",
            .src =
            \\const a = new Uint8Array(2);
            \\a[5] = 1;
            \\console.log(a.length);
            \\a[-1] = 3;
            \\console.log(a);
            \\const f = new Float64Array([1, 2]);
            \\let i = 2;
            \\f[i] = 9;
            \\console.log(f.length, f);
            \\for (let j = 0; j < 5; j++) a[j] = j + 1;
            \\console.log(a, a.length);
            \\a[1]++;
            \\a[7]++;
            \\a[8] += 2;
            \\console.log(a, a.length);
            \\const s = a.slice(0, 1);
            \\s[3] = 1;
            \\console.log(s);
            \\const m = a.map((x) => x * 2);
            \\m[9] = 1;
            \\console.log(m.length);
            \\const o = Uint8Array.of(1, 2);
            \\o[2] = 3;
            \\console.log(o);
            \\const fr = Uint16Array.from([1]);
            \\fr[1] = 1;
            \\console.log(fr);
            \\function put(t: Int32Array, i: number, v: number) { t[i] = v; return t.length; }
            \\console.log(put(new Int32Array(3), 3, 1), put(new Int32Array(3), 2, 1));
            \\const e = new Uint8Array(0);
            \\e[0] = 1;
            \\console.log(e, e.length);
            \\const w = new Uint8Array([3, 1, 2]).toSorted();
            \\w[3] = 1;
            \\console.log(w);
            \\const plain = [1, 2];
            \\plain[3] = 5;
            \\console.log(plain.length);
            \\const c = new Uint8Array(a);
            \\c[2] = 9;
            \\console.log(c);
            \\class B { d = new Uint8Array(2); put(i: number) { this.d[i] = 7; } }
            \\const b = new B();
            \\b.put(4);
            \\b.put(1);
            \\console.log(b.d);
            ,
            .expected =
            \\2
            \\Uint8Array(2) [ 0, 0 ]
            \\2 Float64Array(2) [ 1, 2 ]
            \\Uint8Array(2) [ 1, 2 ] 2
            \\Uint8Array(2) [ 1, 3 ] 2
            \\Uint8Array(1) [ 1 ]
            \\2
            \\Uint8Array(2) [ 1, 2 ]
            \\Uint16Array(1) [ 1 ]
            \\3 3
            \\Uint8Array(0) [] 0
            \\Uint8Array(3) [ 1, 2, 3 ]
            \\4
            \\Uint8Array(2) [ 1, 3 ]
            \\Uint8Array(2) [ 0, 7 ]
            \\
            ,
        },
        .{
            .name = "array-without-new",
            .src =
            \\const z = Array(2).fill(0);
            \\console.log(z, z.length);
            \\const g = Array(2).fill(0).map(() => Array(3).fill(0));
            \\g[0][1] = 5;
            \\console.log(g);
            \\console.log(Array(1, 2, 3), Array("a", "b"));
            \\const s = Array(3).fill("x");
            \\console.log(s.join(""));
            \\function zeros(n: number): number[] { return Array(n).fill(0); }
            \\const q = zeros(3);
            \\q[1] = 1.5;
            \\console.log(q);
            \\console.log(Array(3).fill(null).map((_, i) => i * i));
            \\const e = Array();
            \\e.push(1);
            \\console.log(e);
            \\class H { b: number[] = Array(2).fill(1); }
            \\console.log(new H().b);
            \\console.log(new Array(2).fill(true), new Array("q"), new Array(1, "b"));
            ,
            .expected =
            \\[ 0, 0 ] 2
            \\[ [ 0, 5, 0 ], [ 0, 0, 0 ] ]
            \\[ 1, 2, 3 ] [ 'a', 'b' ]
            \\xxx
            \\[ 0, 1.5, 0 ]
            \\[ 0, 1, 4 ]
            \\[ 1 ]
            \\[ 1, 1 ]
            \\[ true, true ] [ 'q' ] [ 1, 'b' ]
            \\
            ,
        },
        .{
            .name = "missing-map-values",
            .src =
            \\const g = new Map<string, number[]>();
            \\function add(k: string, v: number) { const cur = g.get(k); if (cur) cur.push(v); else g.set(k, [v]); }
            \\add("a", 1);
            \\add("a", 2);
            \\add("b", 3);
            \\console.log(g.get("a"), g.get("b"), g.get("c"));
            \\function add2(k: string, v: number) { let cur = g.get(k); if (cur === undefined) { cur = []; g.set(k, cur); } cur.push(v); }
            \\add2("d", 1.5);
            \\add2("d", 2);
            \\console.log(g.get("d"));
            \\if (!g.get("zz")) console.log("none");
            \\console.log(g.get("zz") === undefined, g.get("a") !== undefined, g.get("zz") == null);
            \\const names = new Map<string, string>();
            \\names.set("k", "v");
            \\console.log(names.get("k") ?? "none", names.get("q") ?? "none", names.get("q") || "or");
            \\const c = new Map<string, number>();
            \\for (const w of ["x", "y", "x"]) c.set(w, (c.get(w) ?? 0) + 1);
            \\console.log(c.get("x"), c.get("y"));
            \\for (const [k, v] of c) console.log(k, v, v / 2);
            \\class N { next: N | null = null; v: number; constructor(v: number) { this.v = v; } }
            \\const n1 = new N(1);
            \\const n2 = new N(2);
            \\n1.next = n2;
            \\let p: N | null = n1;
            \\let s = 0;
            \\while (p) { s += p.v; p = p.next; }
            \\console.log(s, n2.next === null, n1.next !== null);
            \\const reg = new Map<string, N>();
            \\reg.set("a", n1);
            \\const f = reg.get("a");
            \\if (f) console.log(f.v);
            \\const miss = reg.get("b");
            \\console.log(miss ? 1 : 0, miss === undefined);
            \\for (const [k, o] of reg) console.log(k, o.v);
            \\reg.forEach((o, k) => console.log(k, o.v));
            ,
            .expected =
            \\[ 1, 2 ] [ 3 ] undefined
            \\[ 1.5, 2 ]
            \\none
            \\true true true
            \\v none or
            \\2 1
            \\x 2 1
            \\y 1 0.5
            \\3 true true
            \\1
            \\0 true
            \\a 1
            \\a 1
            \\
            ,
        },
        .{
            .name = "tuples",
            .src =
            \\function pair(): [string, number] { return ["p", 7]; }
            \\const [pk, pv] = pair();
            \\console.log(pk, pv + 1);
            \\function swap(t: [string, number]): [number, string] { return [t[1], t[0]]; }
            \\const sw = swap(["a", 2.5]);
            \\console.log(sw, sw[0] * 2, sw[1].length);
            \\class C { p: [string, number] = ["z", 1]; get() { return this.p; } }
            \\console.log(new C().p[0], new C().p[1] + 1);
            \\console.log(new C());
            \\const rows: [string, number][] = [["a", 1], ["b", 2.5]];
            \\for (const [k, v] of rows) console.log(k, v + 1);
            \\console.log(rows, rows[1][1] + 1);
            \\console.log(rows.map(([k, v]) => k + v));
            \\console.log(rows.map((r) => r[0]));
            \\const same: [number, number] = [1, 2];
            \\const [x, y] = same;
            \\console.log(x + y, same);
            ,
            .expected =
            \\p 8
            \\[ 2.5, 'a' ] 5 1
            \\z 2
            \\C { p: [ 'z', 1 ] }
            \\a 2
            \\b 3.5
            \\[ [ 'a', 1 ], [ 'b', 2.5 ] ] 3.5
            \\[ 'a1', 'b2.5' ]
            \\[ 'a', 'b' ]
            \\3 [ 1, 2 ]
            \\
            ,
        },
        .{
            .name = "mixed-array-methods",
            .src =
            \\function f(xs: (string | number)[]) { for (const x of xs) { if (typeof x === "number") console.log(x + 1); else console.log(x.length); } return xs.length; }
            \\console.log(f([1, "abc", 2.5]));
            \\const u: (string | number)[] = [];
            \\u.push(1);
            \\u.push("b");
            \\console.log(u, u.length, u.indexOf("b"), u.includes(1), u.includes("z"));
            \\u[0] = "k";
            \\console.log(u.join("|"), u.slice(1), u.concat(["q"]));
            \\console.log(u.map((x) => x + "!"));
            \\let t = "";
            \\for (const x of u) t += x;
            \\console.log(t);
            \\console.log(u.pop(), u.shift(), u.length);
            \\console.log([1, "a"].reverse(), [3, "b"].at(0), [..."ab", 1]);
            \\const e: (number | null)[] = [1, null, 2.5];
            \\for (const x of e) if (x !== null) console.log(x * 2);
            \\console.log(e.filter((x) => x !== null));
            \\function g(v: string | number) { console.log(v); }
            \\g(1);
            \\g("s");
            \\for (const v of [1, "a"]) g(v);
            ,
            .expected =
            \\2
            \\3
            \\3.5
            \\3
            \\[ 1, 'b' ] 2 1 true false
            \\k|b [ 'b' ] [ 'k', 'b', 'q' ]
            \\[ 'k!', 'b!' ]
            \\kb
            \\b k 0
            \\[ 'a', 1 ] 3 [ 'a', 'b', 1 ]
            \\2
            \\5
            \\[ 1, 2.5 ]
            \\1
            \\s
            \\1
            \\a
            \\
            ,
        },
        .{
            .name = "nested-objects",
            .src =
            \\const o = { a: 1, f: () => 1, n: { list: [1, 2, 3], s: "it's" } };
            \\console.log(o.n);
            \\console.log([[{ a: 1 }]], { a: [{ b: [1.5, 2] }] });
            \\console.log("x", { y: "z" }, [1, "2"], null, undefined, true);
            \\console.log({ a: null, b: undefined, c: NaN, d: -0, e: 1e21, f: "" });
            \\console.log({ a: "line\nbreak", b: 'q"uote' });
            \\console.log([{ name: "aaaaaaaaaaaaaaaaaaaaaaaaa", v: 1 }, { name: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", v: 2 }]);
            \\console.log({ a: { b: { c: {} } }, z: { q: { w: [] } } });
            \\console.log(`${[1, "a"]}`, String({ a: 1 }));
            \\class A { x = 1; }
            \\class B extends A { y = "b"; }
            \\const l: A[] = [new A(), new B()];
            \\console.log(l);
            \\for (const q of l) console.log(q);
            ,
            .expected =
            \\{ list: [ 1, 2, 3 ], s: "it's" }
            \\[ [ { a: 1 } ] ] { a: [ { b: [Array] } ] }
            \\x { y: 'z' } [ 1, '2' ] null undefined true
            \\{ a: null, b: undefined, c: NaN, d: -0, e: 1e+21, f: '' }
            \\{ a: 'line\nbreak', b: 'q"uote' }
            \\[
            \\  { name: 'aaaaaaaaaaaaaaaaaaaaaaaaa', v: 1 },
            \\  { name: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb', v: 2 }
            \\]
            \\{ a: { b: { c: {} } }, z: { q: { w: [] } } }
            \\1,a [object Object]
            \\[ A { x: 1 }, B { x: 1, y: 'b' } ]
            \\A { x: 1 }
            \\B { x: 1, y: 'b' }
            \\
            ,
        },
        .{
            .name = "maps-of-numbers",
            .src =
            \\const m = new Map();
            \\m.set("a", 1);
            \\m.set("b", 2);
            \\console.log(m.get("a") + m.get("b"), m.size);
            \\const c = new Map(new Map([["x", 11], ["y", 22]]));
            \\console.log(c.get("x") + c.get("y"));
            \\const h = 1.5;
            \\console.log([h, 2]);
            \\const k = new Map([["x", 11], ["y", 22]]);
            \\let t = 0;
            \\for (const v of k.values()) t += v;
            \\console.log(t, k.get("x"));
            \\const mm = new Map([[1, "one"], [2, "two"]]);
            \\console.log(mm.get(1), mm.get(2));
            \\console.log([...k.keys()], [...k.values()], Array.from(k.values()));
            \\function mk(): Map<string, number> { const r = new Map<string, number>(); r.set("q", 3); return r; }
            \\console.log(mk().get("q"));
            ,
            .expected =
            \\3 2
            \\33
            \\[ 1.5, 2 ]
            \\33 11
            \\one two
            \\[ 'x', 'y' ] [ 11, 22 ] [ 11, 22 ]
            \\3
            \\
            ,
        },
        .{
            .name = "more-mixed-array-methods",
            .src =
            \\const m = [3, "a", 1, true];
            \\console.log(m.find((x) => x === "a"), m.some((x) => x === true), m.every((x) => x !== 9), m.findIndex((x) => x === 1));
            \\console.log(m.reduce((s, x) => s + x, ""));
            \\console.log(m.slice().reverse(), m.slice(-2));
            \\const c = [...m];
            \\c[1] = 2;
            \\console.log(m, c);
            \\console.log([[1, "a"], ["b"]].flat());
            \\const [a, b, ...r] = m;
            \\console.log(a, b, r);
            \\for (const [i, x] of m.entries()) console.log(i, x);
            \\console.log([1, "b"].concat([2], "c"));
            \\console.log(m.lastIndexOf("a"), [null, 1].indexOf(null));
            \\m.splice(0, 1, "in", 8);
            \\console.log(m);
            \\console.log(JSON.stringify({ k: [1, "z", { q: null }] }));
            \\let v = [1, "x"];
            \\v = ["y", 2, 3];
            \\console.log(v);
            \\console.log([1, "a"].toString(), "" + [1, "b"]);
            ,
            .expected =
            \\a true true 2
            \\3a1true
            \\[ true, 1, 'a', 3 ] [ 1, true ]
            \\[ 3, 'a', 1, true ] [ 3, 2, 1, true ]
            \\[ 1, 'a', 'b' ]
            \\3 a [ 1, true ]
            \\0 3
            \\1 a
            \\2 1
            \\3 true
            \\[ 1, 'b', 2, 'c' ]
            \\1 0
            \\[ 'in', 8, 'a', 1, true ]
            \\{"k":[1,"z",{"q":null}]}
            \\[ 'y', 2, 3 ]
            \\1,a 1,b
            \\
            ,
        },
    };
    for (programs) |program| try expectNativeOutput(program.name, program.src, program.expected);
}

test "linker_driver Wave 12A: cache_salt invalidation, Windows /OPT:REF /SUBSYSTEM:WINDOWS, and Mach-O LC_CODE_SIGNATURE detection" {
    const testing = std.testing;
    const h1 = computeModuleHashWithSalt(.aarch64_macos, .O2, "t=0;e=0;", "console.log(1);");
    const h2 = computeModuleHashWithSalt(.aarch64_macos, .O2, "t=1;e=0;", "console.log(1);");
    try testing.expect(!std.mem.eql(u8, &h1, &h2));

    // Verify Windows linker flags include /OPT:REF, /OPT:ICF, /DEBUG:NONE, and /SUBSYSTEM:WINDOWS.
    var argv = try buildLinkArgv(testing.allocator, &.{"a.obj"}, "app.exe", .{
        .target = .x86_64_windows,
        .gc_sections = true,
        .strip = true,
        .windows_gui = true,
    });
    defer argv.deinit(testing.allocator);
    var has_opt_ref = false;
    var has_opt_icf = false;
    var has_debug_none = false;
    var has_subsys_win = false;
    for (argv.items) |arg| {
        if (std.mem.eql(u8, arg, "-Wl,/OPT:REF")) has_opt_ref = true;
        if (std.mem.eql(u8, arg, "-Wl,/OPT:ICF")) has_opt_icf = true;
        if (std.mem.eql(u8, arg, "-Wl,/DEBUG:NONE")) has_debug_none = true;
        if (std.mem.eql(u8, arg, "-Wl,/SUBSYSTEM:WINDOWS")) has_subsys_win = true;
    }
    try testing.expect(has_opt_ref and has_opt_icf and has_debug_none and has_subsys_win);
    for ([_][]const u8{ "-lbcrypt", "-ladvapi32", "-luserenv", "-lntdll", "-lws2_32" }) |lib| {
        for (argv.items) |arg| {
            if (std.mem.eql(u8, arg, lib)) break;
        } else return error.MissingSystemLibrary;
    }

    // Verify a macOS host link names the architecture, so `cc` does not pick the machine's.
    if (builtin.os.tag == .macos) {
        var host_argv = try buildLinkArgv(testing.allocator, &.{"a.o"}, "app", .{});
        defer host_argv.deinit(testing.allocator);
        try testing.expectEqualStrings("-arch", host_argv.items[1]);
        try testing.expectEqualStrings(if (builtin.cpu.arch == .aarch64) "arm64" else "x86_64", host_argv.items[2]);
    }

    // Verify in-process Mach-O LC_CODE_SIGNATURE detection.
    var fake_macho: [64]u8 = @splat(0);
    std.mem.writeInt(u32, fake_macho[0..4], 0xfeedfacf, .little);
    std.mem.writeInt(u32, fake_macho[16..20], 1, .little); // ncmds = 1
    std.mem.writeInt(u32, fake_macho[20..24], 16, .little); // sizeofcmds = 16
    std.mem.writeInt(u32, fake_macho[32..36], 0x1d, .little); // LC_CODE_SIGNATURE
    std.mem.writeInt(u32, fake_macho[36..40], 16, .little);
    try testing.expect(hasMachoCodeSignature(&fake_macho));

    std.mem.writeInt(u32, fake_macho[32..36], 0x19, .little); // LC_SEGMENT_64 only
    try testing.expect(!hasMachoCodeSignature(&fake_macho));
}

test "AOT Wave 12C native parity: ECMA toFixed/toExp/toPrec, UTF-16 strings, console.error stderr, process, and crypto.randomUUID" {
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_wave12c_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\console.log((1e150).toFixed(0), (3.14).toFixed(25));
        \\console.log((123456).toExponential(2), (123.456).toPrecision(4));
        \\const euro = "Hi!€";
        \\const emo = "a😀b";
        \\console.log(euro.length, euro.charCodeAt(3), euro.slice(3, 4));
        \\console.log(emo.length, emo.charCodeAt(1), emo.charCodeAt(2), emo.indexOf("b"));
        \\console.log(process.platform, process.arch, process.cwd().length > 0);
        \\const u = crypto.randomUUID();
        \\console.log(u.length, u.charCodeAt(8), u.charCodeAt(14));
        \\console.error("stderr-ok", 42);
    ;
    const entry_path = dir ++ "/w12c_entry.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/w12c_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout = std.fmt.comptimePrint(
        \\1e+150 3.1400000000000001243449788
        \\1.23e+5 123.5
        \\4 8364 €
        \\4 55357 56832 3
        \\darwin {s} true
        \\36 45 52
        \\
    , .{if (builtin.cpu.arch == .aarch64) "arm64" else "x64"});
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
    try testing.expectEqualStrings("stderr-ok 42\n", aot_run.stderr);
}

test "AOT end-to-end compiles and runs BigInt, String.raw, materialized Object.entries, crypto.getRandomValues, process.argv/env/hrtime, and codegen opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_bigint_raw_entries_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function testBigIntRawEntries(x: number, y: number): string {
        \\  const a = 1_000_000n;
        \\  const b = 0xffn;
        \\  const c = BigInt("9007199254740993");
        \\  const d = (a + b) * 2n - 5n;
        \\  const q = 17n / 5n;
        \\  const bw = (1n << 40n) | 0x55n;
        \\  const s8 = BigInt.asIntN(8, 255n);
        \\  const u8 = BigInt.asUintN(8, -1n);
        \\  const dynBits = y + 3;
        \\  const dynS = BigInt.asIntN(dynBits, 250n);
        \\  const rawTag = String.raw`a\nb${y}c\td`;
        \\  const rawObj = String.raw({ raw: ["p\\n", "q"] }, 9);
        \\  const rawStr = String.raw({ raw: "test" }, 0, 1, 2);
        \\  const ents = Object.entries({ alpha: 10, beta: 25 });
        \\  const [ek1, ev1] = ents[1];
        \\  const ab = new ArrayBuffer(16);
        \\  const filled = crypto.getRandomValues(ab);
        \\  const dv = new DataView(filled);
        \\  const anyNonZero = (dv.getInt32(0, true) !== 0 || dv.getInt32(4, true) !== 0 || dv.getInt32(8, true) !== 0 || dv.getInt32(12, true) !== 0) ? 1 : 0;
        \\  const t0 = process.hrtime.bigint();
        \\  const hrOk = (typeof t0 === "bigint" && t0 > 0n) ? 1 : 0;
        \\  const envOk = (process.env.PATH.length > 0 && process.env["PATH"].length > 0 && process.argv.length >= 1) ? 1 : 0;
        \\  const mulFac = (x * 3 + x * 4) + (x * 4 + x) + (x - x * 4) + (y * -7);
        \\  const compBit = (x & ~x) + (x | ~x);
        \\  const cmnSel = (x === -y ? 10 : 11) + (y > 0 ? 42 : -42);
        \\  return [
        \\    `${typeof a}:${(a as unknown) === 1000000 ? 1 : 0}:${String(d)}:${String(q)}:${String(c)}:${String(bw)}`,
        \\    `${String(s8)}:${String(u8)}:${String(dynS)}`,
        \\    `${rawTag}|${rawObj}|${rawStr}`,
        \\    `${ents.length}:${ents[0][0]}=${ents[0][1]}:${ek1}=${ev1}`,
        \\    `${filled.byteLength}:${anyNonZero}:${hrOk}:${envOk}`,
        \\    `${mulFac}:${compBit}:${cmnSel}`,
        \\  ].join("##");
        \\}
        \\console.log(testBigIntRawEntries(12, 5));
        \\console.log(123n, -7n);
    ;
    const entry_path = dir ++ "/bigint_raw_entries.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/bigint_raw_entries_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\bigint:0:2000505:3:9007199254740993:1099511627861##-1:255:-6##a\nb5c\td|p\n9q|t0e1s2t##2:alpha=10:beta=25##16:1:1:1##73:-1:53
        \\123n -7n
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT end-to-end compiles and runs crypto SHA-256/HMAC, DataView BigInt64, ArrayBuffer.slice, URLSearchParams keys/values, overflow-safe hypot, and UBFX/string opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_crypto_dv64_ubfx_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function cryptoDataViewHypotAndOpt(x: number, y: number, s: string): string {
        \\  const sha = crypto.createHash("sha256").update("hello ").update("world").digest("hex");
        \\  const hmac = crypto.createHmac("sha256", "secret").update("message").digest("hex");
        \\  const ab = new ArrayBuffer(16);
        \\  const dv = new DataView(ab);
        \\  dv.setBigInt64(0, 0x0102030405060708n, false);
        \\  dv.setBigInt64(8, -9876543210123n, true);
        \\  const be64 = dv.getBigInt64(0, false);
        \\  const le64 = dv.getBigInt64(8, true);
        \\  const sl = ab.slice(8, 16);
        \\  const dvSl = new DataView(sl);
        \\  const abCl = structuredClone(ab);
        \\  const dvCl = new DataView(abCl);
        \\  dvCl.setBigInt64(0, 99n, false);
        \\  const p = new URLSearchParams("k1=v1&k2=v2&k1=v3");
        \\  const pKeys = [...p.keys()].join(",");
        \\  const pVals = [...p.values()].join(",");
        \\  const d = new Date(Date.UTC(2026, 0, 15, 12, 0, 0));
        \\  const dCl = structuredClone(d);
        \\  const h0 = Math.hypot();
        \\  const h1 = Math.hypot(-7);
        \\  const h3 = Math.hypot(3, 4, 12);
        \\  const hBig = Math.hypot(1e200, 1e200) > 1e200 && Number.isFinite(Math.hypot(1e200, 1e200)) ? 1 : 0;
        \\  const absV = (x < 0 ? -x : x) + Math.abs(-y);
        \\  const optV = (x * 7 === 0 ? 1 : 0) + (x - (x + y)) + ((x & 0x0F) ^ (x & 0x33)) + ((x ^ 0xF0) & 0x0F);
        \\  const ubfxV = ((x >>> 4) & 0xF) + ((x >> 8) & 0xFF) + Math.max(y, 0) + Math.min(y, 1) + Math.max(-15, -1);
        \\  const strV = `${s.endsWith("") ? 1 : 0}:${s.indexOf(s)}:${"a" + ("b" + s.slice(0, s.length).toLowerCase().toUpperCase())}`;
        \\  return [
        \\    `${sha}:${hmac}`,
        \\    `${typeof be64}:${String(be64)}:${String(le64)}:${sl.byteLength}:${String(dvSl.getBigInt64(0, true))}:${String(dv.getBigInt64(0, false))}:${String(dvCl.getBigInt64(0, false))}`,
        \\    `${pKeys}|${pVals}|${dCl.toISOString()}`,
        \\    `${h0}:${h1}:${h3}:${hBig}:${(255n).toString(16)}:${(42).valueOf()}:${"ok".valueOf()}`,
        \\    `${absV}:${optV}:${ubfxV}:${strV}`,
        \\  ].join("##");
        \\}
        \\console.log(cryptoDataViewHypotAndOpt(0x1FE, 5, "Home"));
    ;
    const entry_path = dir ++ "/crypto_dv64_ubfx.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/crypto_dv64_ubfx_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9:8b5f48702995c1598c573db1e21866a9b825d4a794d169d7060a03605796360b##bigint:72623859790382856:-9876543210123:8:-9876543210123:72623859790382856:99##k1,k2,k1|v1,v2,v3|2026-01-15T12:00:00.000Z##0:7:13:1:ff:42:ok##515:69:21:1:0:abHOME
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT end-to-end compiles and runs Error.isError, Set(str), BYTES_PER_ELEMENT, RegExp.toString, Date.toJSON, Array keys/values, substr, and shift-align/bijection/pow2-mul opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_error_set_substr_pow2_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function stdlibAndCodegenOpts(x: number, y: number, fx: number, fy: number, s: string): string {
        \\  const errChecks = `${Error.isError(new TypeError("x")) ? 1 : 0}:${Error.isError(new Error("e")) ? 1 : 0}:${Error.isError({ a: 1 }) ? 1 : 0}:${Error.isError(42) ? 1 : 0}`;
        \\  const setFromStr = new Set("abracadabra");
        \\  const setInfo = `${setFromStr.size}:${[...setFromStr].join("")}`;
        \\  const bpe = `${Uint8Array.BYTES_PER_ELEMENT}:${Int16Array.BYTES_PER_ELEMENT}:${Int32Array.BYTES_PER_ELEMENT}:${Float64Array.BYTES_PER_ELEMENT}:${BigInt64Array.BYTES_PER_ELEMENT}`;
        \\  const reStr = (/abc\d+/gi).toString();
        \\  const dateJson = new Date(Date.UTC(2026, 5, 1, 8, 30, 0)).toJSON();
        \\  const arr = ["p", "q", "r"];
        \\  const arrIter = `${[...arr.keys()].join(",")}|${[...arr.values()].join(",")}`;
        \\  const sub = `${"abcdef".substr(2, 3)}:${"abcdef".substr(-3, 2)}:${"abcdef".substr(3)}:${"abcdef".substr(2, 0)}`;
        \\  const alignV = ((x >>> 4) << 4) + ((x >> 3) << 3);
        \\  const negV = ((-x) * (-y)) + ((-x) * 5);
        \\  const fnegV = (fx + (-fy)) + ((-fx) * (-fy));
        \\  const bijV = ((~x) < (~y) ? 1 : 0) + (((-x) < (-y)) ? 2 : 0) + ((x + y) === (x + 5) ? 4 : 0) + (((x ^ 0x55) === (y ^ 0x55)) ? 8 : 0);
        \\  const strCse = (s === "hi" ? 1 : 0) + ("hi" === s ? 2 : 0);
        \\  const pow2Mul = (x + y * 8) + (x - y * 16) + (-(y * 4)) + (~(y * 8)) + (x & (y * 4)) + (x < y * 8 ? 1 : 0);
        \\  const imulMinMax = Math.imul(x, y) + Math.min(x, y) + Math.max(x, y);
        \\  return [errChecks, setInfo, bpe, reStr, dateJson, arrIter, sub, `${alignV}:${negV}:${fnegV}:${bijV}:${strCse}:${pow2Mul}:${imulMinMax}`].join("##");
        \\}
        \\console.log(stdlibAndCodegenOpts(0x137, 5, 3.5, 1.5, "hi"));
    ;
    const entry_path = dir ++ "/error_set_substr_pow2.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/error_set_substr_pow2_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\1:1:0:0##5:abrcd##1:2:4:8:8##/abc\d+/gi##2026-06-01T08:30:00.000Z##0,1,2|p,q,r##cde:de:def:##608:0:7.25:7:3:541:1871
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT end-to-end compiles and runs multi-alg crypto/HMAC, randomInt, timingSafeEqual, Uint8Array hex/base64, URL.canParse, Map.getOrInsert, and bitwise/math/ARM64 shifted opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_crypto_hex_upsert_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function cryptoHexUrlUpsertAndOpt(x: number, y: number, fx: number, s: string): string {
        \\  const sha512 = crypto.createHash("sha512").update("hello").digest("hex").slice(0, 16);
        \\  const sha384 = crypto.createHash("sha384").update("hello").digest("hex").slice(0, 16);
        \\  const sha1 = crypto.createHash("sha1").update("hello").digest("hex");
        \\  const md5 = crypto.createHash("md5").update("hello").digest("hex");
        \\  const b64 = crypto.createHash("sha256").update("hello").digest("base64");
        \\  const b64u = crypto.createHash("sha256").update("hello").digest("base64url");
        \\  const hm512 = crypto.createHmac("sha512", "secret").update("msg").digest("base64url").slice(0, 16);
        \\  const ri = crypto.randomInt(10, 20);
        \\  const riOk = (ri >= 10 && ri < 20) ? 1 : 0;
        \\  const u8a = Uint8Array.fromHex("486f6d65");
        \\  const u8b = Uint8Array.fromBase64("SG9tZQ==");
        \\  const u8c = Uint8Array.fromBase64("SG9tZQ", { alphabet: "base64url" });
        \\  const eq1 = crypto.timingSafeEqual(u8a, u8b) ? 1 : 0;
        \\  const u8d = Uint8Array.fromHex("486f6d66");
        \\  const eq2 = crypto.timingSafeEqual(u8a, u8d) ? 1 : 0;
        \\  const u8Hex = `${u8a.toHex()}:${u8b.toBase64()}:${u8c.toBase64({ alphabet: "base64url" })}:${u8c.toBase64({ alphabet: "base64url", omitPadding: true })}`;
        \\  const urlOk = `${URL.canParse("https://example.com/a") ? 1 : 0}:${URL.canParse("not-a-url") ? 1 : 0}:${URL.canParse("/rel", "https://example.com") ? 1 : 0}:${URL.canParse("https://example.com:99999") ? 1 : 0}`;
        \\  const mp = new Map([["a", 10]]);
        \\  const m1 = mp.getOrInsert("a", 99);
        \\  const m2 = mp.getOrInsert("b", 42);
        \\  const m3 = mp.getOrInsert("b", 77);
        \\  const rx = /abc/uy;
        \\  const rxFlags = `${rx.unicode ? 1 : 0}:${rx.sticky ? 1 : 0}`;
        \\  const hdV = (((x & ~y) | y) + ((x | y) + (x & y)) + ((x ^ y) + (x & y)) + ((x | y) - (x & y)));
        \\  const mathOpt = (Math.abs(x) * Math.abs(x)) + Math.min(x, Math.max(x, y)) + Math.floor(Math.ceil(fx)) + Math.pow(fx, -1) + s.indexOf("") + s.slice(y, y).length;
        \\  const armSh = (x & ~(y << 4)) + (((x & (y << 4)) !== 0) ? 1 : 0) + ((x === -(y << 4)) ? 2 : 0) + Math.imul(y, 8);
        \\  return [
        \\    `${sha512}:${sha384}:${sha1}:${md5}`,
        \\    `${b64}:${b64u}:${hm512}:${riOk}`,
        \\    `${u8Hex}:${eq1}:${eq2}`,
        \\    `${urlOk}|${m1}:${m2}:${m3}:${mp.size}|${rxFlags}`,
        \\    `${hdV}:${mathOpt}:${armSh}`,
        \\  ].join("##");
        \\}
        \\console.info(cryptoHexUrlUpsertAndOpt(0x1FE, 5, 4.0, "Home"));
    ;
    const entry_path = dir ++ "/crypto_hex_upsert.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/crypto_hex_upsert_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\9b71d224bd62f378:59e1748777448c69:aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d:5d41402abc4b2a76b9719d911017c592##LPJNul+wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ=:LPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ:HNq0vPV9YPq13umv:1##486f6d65:SG9tZQ==:SG9tZQ==:SG9tZQ:1:0##1:0:1:0|10:42:42:2|1:1##2044:260614.25:471
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT end-to-end compiles and runs Buffer, URL.parse, Map.getOrInsertComputed, Date.toUTCString, VRP intervals, and Granlund-Montgomery magic div/mod" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_buf_url_vrp_magicdiv_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function bufUrlUpsertVrpAndMagicDiv(x: number, y: number): string {
        \\  const b1 = Buffer.from("Home€", "utf8");
        \\  const b2 = Buffer.from("486f6d65", "hex");
        \\  const b3 = Buffer.from("SG9tZQ==", "base64");
        \\  const b4 = Buffer.alloc(4, 0x41);
        \\  const bc = Buffer.concat([b2, b4]);
        \\  const bufInfo = `${b1.length}:${Buffer.byteLength("Home€")}:${b1.toString("utf8")}:${b2.toString("hex")}:${b2.toString("base64")}:${b2.toString("base64url")}:${b3.toString()}:${bc.toString()}:${Buffer.isBuffer(b1) ? 1 : 0}:${Buffer.isBuffer([1, 2]) ? 1 : 0}`;
        \\  const uOk = URL.parse("https://example.com:8443/api?x=1");
        \\  const uBad = URL.parse("not-a-url");
        \\  const urlInfo = `${uOk !== null ? uOk.host : "none"}:${uBad === null ? 1 : 0}`;
        \\  const mp = new Map([["a", 10]]);
        \\  let cbCalls = 0;
        \\  const g1 = mp.getOrInsertComputed("a", (k: string) => { cbCalls = cbCalls + 1; return k.length * 100; });
        \\  const g2 = mp.getOrInsertComputed("hello", (k: string) => { cbCalls = cbCalls + 1; return k.length * 100; });
        \\  const mapInfo = `${g1}:${g2}:${cbCalls}:${mp.size}`;
        \\  const utcStr = new Date(Date.UTC(2026, 5, 1, 8, 30, 5)).toUTCString();
        \\  const sm = x & 7;
        \\  const vrpV = Math.min(sm, 100) + Math.max(sm, -1) + (sm % 10) + ((sm + 1) & 0xFF) + Math.abs(-1 - sm) + ((x % 10) < 10 ? 1 : 0);
        \\  const magicV = (x % 3) + (x % 7) + ((-x) % 7) + (x % 10) + ((x + y) % 100) + ((-100) % 7) + Math.trunc(x / 7) + Math.trunc((-x) / 7) + Math.trunc(x / 10);
        \\  return [bufInfo, urlInfo, mapInfo, utcStr, `${vrpV}:${magicV}`].join("##");
        \\}
        \\console.log(bufUrlUpsertVrpAndMagicDiv(510, 17));
    ;
    const entry_path = dir ++ "/buf_url_vrp_magicdiv.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/buf_url_vrp_magicdiv_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\7:7:Home€:486f6d65:SG9tZQ==:SG9tZQ:Home:HomeAAAA:1:0##example.com:8443:1##10:500:1:2##Mon, 01 Jun 2026 08:30:05 GMT##33:76
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT end-to-end compiles and runs path.*, Buffer binary read/write/compare, Object.isFrozen/isSealed, mod/neg-mul opts, and shifted-mul/neg-div codegen" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const alloc = testing.allocator;
    var threaded = Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return error.SkipZigTest;

    const dir = "/tmp/home_aot_path_buf_rw_mod_mul_e2e";
    {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    defer {
        const rm = std.process.run(alloc, io, .{ .argv = &.{ "rm", "-rf", dir } }) catch null;
        if (rm) |r| {
            alloc.free(r.stdout);
            alloc.free(r.stderr);
        }
    }
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\function pathBufFreezeModAndMul(x: number, y: number, fa: number, fb: number): string {
        \\  const pInfo = [
        \\    path.join("/a", "b", "../c", "file.ts"),
        \\    path.normalize("//a//b/../c/./d/"),
        \\    path.basename("/a/b/file.ts", ".ts"),
        \\    path.dirname("/a/b/c.ts"),
        \\    path.extname("index.coffee.md"),
        \\    path.extname(".hidden"),
        \\    `${path.isAbsolute("/x") ? 1 : 0}:${path.isAbsolute("rel") ? 1 : 0}:${path.sep}:${path.delimiter}`,
        \\  ].join("|");
        \\  const bw = Buffer.alloc(10, 0);
        \\  const w1 = bw.writeUInt8(200, 0);
        \\  const w2 = bw.writeInt8(-42, 1);
        \\  const w3 = bw.writeUInt16BE(0x1234, 2);
        \\  const w4 = bw.writeInt16LE(-1234, 4);
        \\  const w5 = bw.writeUInt32BE(0x11223344, 6);
        \\  const bRead = `${w1}:${w2}:${w3}:${w4}:${w5}|${bw.readUInt8(0)}:${bw.readInt8(1)}:${bw.readUInt16BE(2)}:${bw.readInt16LE(4)}:${bw.readUInt32BE(6)}`;
        \\  const ba = Buffer.from("abc");
        \\  const bb = Buffer.from("abd");
        \\  const bc = Buffer.from("abc");
        \\  const bCmp = `${Buffer.compare(ba, bb)}:${ba.compare(bc)}:${ba.equals(bc) ? 1 : 0}:${ba.equals(bb) ? 1 : 0}`;
        \\  const o1 = Object.freeze({ k: 1 });
        \\  const o2 = Object.seal({ k: 2 });
        \\  const o3 = { k: 3 };
        \\  const fz = `${Object.isFrozen(o1) ? 1 : 0}:${Object.isSealed(o1) ? 1 : 0}:${Object.isExtensible(o1) ? 1 : 0}:${Object.isFrozen(o2) ? 1 : 0}:${Object.isSealed(o2) ? 1 : 0}:${Object.isExtensible(o3) ? 1 : 0}:${Object.isFrozen(42) ? 1 : 0}`;
        \\  const modOpt = (x % -7) + ((x % 100) % 10) + ((x * 12) % 4) + (-(y * 7)) + ((x + 10) - (x + 3));
        \\  const mulDiv = (y * 10) + (y * 14) + (y * 24) + Math.trunc(x / -7) + Math.trunc(x / -4);
        \\  const fMinCse = Math.min(fa, fb) + Math.min(fb, fa);
        \\  return [pInfo, bRead, bCmp, fz, `${modOpt}:${mulDiv}:${fMinCse}`].join("##");
        \\}
        \\console.log(pathBufFreezeModAndMul(510, 5, 3.5, 1.25));
    ;
    const entry_path = dir ++ "/path_buf_rw_mod_mul.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/path_buf_rw_mod_mul_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\/a/c/file.ts|/a/c/d/|file|/a/b|.md||1:0:/::##1:2:4:6:10|200:-42:4660:-1234:287454020##-1:0:1:0##1:1:0:0:1:1:1##-22:41:2.5
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native binary matches Node.js on fs sync I/O, os.*, path.resolve/relative, Buffer float/BigInt64, cmp-combining, and const-index array codegen" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_fs_os_buf64_cmp_test";
    if (Io.Dir.cwd().openDir(io, dir, .{})) |d| {
        var mut_d = d;
        mut_d.close(io);
        Io.Dir.cwd().deleteTree(io, dir) catch {};
    } else |_| {}
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\import fs from "node:fs";
        \\import os from "node:os";
        \\import path from "node:path";
        \\function fsOsBufCmpAndArr(a: number, b: number, fa: number): string {
        \\  const base = "/tmp/home_aot_fs_os_buf64_cmp_test/fsroot";
        \\  const sub = path.join(base, "sub");
        \\  fs.mkdirSync(sub, { recursive: true });
        \\  const f1 = path.join(sub, "a.txt");
        \\  const f2 = path.join(sub, "b.txt");
        \\  const f3 = path.join(sub, "c.txt");
        \\  const fb = path.join(sub, "raw.bin");
        \\  fs.writeFileSync(f1, "hello");
        \\  fs.appendFileSync(f1, " world");
        \\  const ex1 = fs.existsSync(f1) ? 1 : 0;
        \\  const s1 = fs.readFileSync(f1, "utf8");
        \\  const s2 = fs.readFileSync(f1, { encoding: "utf8" });
        \\  fs.copyFileSync(f1, f2);
        \\  fs.renameSync(f2, f3);
        \\  const s3 = fs.readFileSync(f3, "utf8");
        \\  fs.writeFileSync(fb, Buffer.from("Home"));
        \\  const rb = fs.readFileSync(fb);
        \\  const binInfo = `${Buffer.isBuffer(rb) ? 1 : 0}:${rb.length}:${rb.toString("utf8")}`;
        \\  const entries = fs.readdirSync(sub);
        \\  entries.sort();
        \\  const listStr = entries.join(",");
        \\  fs.unlinkSync(f1);
        \\  fs.unlinkSync(f3);
        \\  fs.unlinkSync(fb);
        \\  const exAfter = fs.existsSync(f1) ? 1 : 0;
        \\  const osInfo = `${os.platform().length > 0 ? 1 : 0}:${os.arch().length > 0 ? 1 : 0}:${os.EOL.length}:${os.availableParallelism() >= 1 ? 1 : 0}:${os.homedir().length > 0 ? 1 : 0}:${os.tmpdir().length > 0 ? 1 : 0}:${os.hostname().length > 0 ? 1 : 0}`;
        \\  const pInfo = `${path.resolve("/a/b", "c", "../d")}|${path.resolve("/a/b", "/x/y")}|${path.relative("/data/orandea/test/aaa", "/data/orandea/impl/bbb")}|${path.relative("/a/b", "/a/b")}|${path.relative("/a/b", "/a/b/c/d")}`;
        \\  let buf = Buffer.alloc(40, 0);
        \\  const o1 = buf.writeFloatBE(1.5, 0);
        \\  const o2 = buf.writeFloatLE(-2.25, 4);
        \\  const o3 = buf.writeDoubleBE(3.5, 8);
        \\  const o4 = buf.writeDoubleLE(-12.75, 16);
        \\  const o5 = buf.writeBigInt64BE(-1234567890123n, 24);
        \\  const o6 = buf.writeBigInt64LE(9876543210987n, 32);
        \\  const bi1 = buf.readBigInt64BE(24);
        \\  const bi2 = buf.readBigInt64LE(32);
        \\  const bufInfo = `${o1}:${o2}:${o3}:${o4}:${o5}:${o6}|${buf.readFloatBE(0)}:${buf.readFloatLE(4)}:${buf.readDoubleBE(8)}:${buf.readDoubleLE(16)}|${typeof bi1}:${String(bi1)}:${String(bi2)}`;
        \\  const cmpOpt = ((a < b || a === b) ? 1 : 0) + ((a <= b && a >= b) ? 2 : 0) + ((a < 10 && a < 20) ? 4 : 0) + ((a === 5 && a === 6) ? 8 : 0) + (((a | 4) === 0) ? 16 : 0) + (((a & 7) !== 8) ? 32 : 0) + (((a + b) === a) ? 64 : 0) + (((a ^ b) === a) ? 128 : 0);
        \\  const rndOpt = (a > 0 ? Math.floor(fa) : Math.ceil(fa)) + (b === 0 ? Math.trunc(fa) : Math.fround(fa));
        \\  const iarr = [10, 20, 30, 40];
        \\  iarr[2] = 99;
        \\  const farr = [1.5, 2.5, 3.5];
        \\  const arrInfo = `${iarr[0]}:${iarr[2]}:${iarr[3]}:${farr[0] + farr[2]}`;
        \\  return [`${ex1}:${s1}:${s2}:${s3}:${binInfo}:${listStr}:${exAfter}`, osInfo, pInfo, bufInfo, `${cmpOpt}:${rndOpt}:${arrInfo}`].join("##");
        \\}
        \\console.log(fsOsBufCmpAndArr(5, 5, 3.75));
        \\console.log(fsOsBufCmpAndArr(7, 0, -2.25));
    ;
    const entry_path = dir ++ "/fs_os_buf64_cmp.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/fs_os_buf64_cmp_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\1:hello world:hello world:hello world:1:4:Home:a.txt,c.txt,raw.bin:0##1:1:1:1:1:1:1##/a/b/d|/x/y|../../impl/bbb||c/d##4:8:16:24:32:40|1.5:-2.25:3.5:-12.75|bigint:-1234567890123:9876543210987##39:6.75:10:99:40:5
        \\1:hello world:hello world:hello world:1:4:Home:a.txt,c.txt,raw.bin:0##1:1:1:1:1:1:1##/a/b/d|/x/y|../../impl/bbb||c/d##4:8:16:24:32:40|1.5:-2.25:3.5:-12.75|bigint:-1234567890123:9876543210987##228:-5:10:99:40:5
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native binary matches Node.js on fs stat/mkdtemp/rm-recursive, path.parse/format, Array.with, crypto.randomBytes, and bitwise/imul opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_stat_parse_with_test";
    if (Io.Dir.cwd().openDir(io, dir, .{})) |d| {
        var mut_d = d;
        mut_d.close(io);
        Io.Dir.cwd().deleteTree(io, dir) catch {};
    } else |_| {}
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\import fs from "node:fs";
        \\import path from "node:path";
        \\import crypto from "node:crypto";
        \\function fsStatPathParseWithAndCodegen(x: number, fx: number): string {
        \\  const td = fs.mkdtempSync("/tmp/home_aot_stat_native_");
        \\  const nested = path.join(td, "nested");
        \\  const emptyDir = path.join(td, "empty");
        \\  fs.mkdirSync(nested, { recursive: true });
        \\  fs.mkdirSync(emptyDir);
        \\  const fp = path.join(nested, "data.txt");
        \\  fs.writeFileSync(fp, "Hello Home!");
        \\  const stF = fs.statSync(fp);
        \\  const stD = fs.lstatSync(nested);
        \\  const rpOk = fs.realpathSync(fp).endsWith("data.txt") ? 1 : 0;
        \\  fs.rmdirSync(emptyDir);
        \\  const emptyGone = fs.existsSync(emptyDir) ? 0 : 1;
        \\  fs.rmSync(td, { recursive: true });
        \\  const treeGone = fs.existsSync(td) ? 0 : 1;
        \\  const fsInfo = `${stF.size}:${stF.isFile() ? 1 : 0}:${stF.isDirectory() ? 1 : 0}:${stF.isSymbolicLink() ? 1 : 0}:${stF.mtimeMs > 0 ? 1 : 0}|${stD.isDirectory() ? 1 : 0}:${stD.isFile() ? 1 : 0}|${rpOk}:${emptyGone}:${treeGone}`;
        \\  const p1 = path.parse("/home/user/dir/file.txt");
        \\  const p2 = path.parse("/a/b/.hidden");
        \\  const p3 = path.parse("/");
        \\  const pInfo = `${p1.root}|${p1.dir}|${p1.base}|${p1.ext}|${p1.name}|${p2.base}:${p2.ext}:${p2.name}|${p3.root}:${p3.dir}:${p3.base}|${path.format(p1)}|${path.format({ root: "/", name: "app", ext: ".ts" })}|${path.format({ dir: "/opt/bin", base: "run" })}`;
        \\  const ia = [10, 20, 30];
        \\  const iaW = ia.with(-1, 77).with(0, 5);
        \\  const fa = [1.5, 2.5, 3.5];
        \\  const faW = fa.with(1, 9.25);
        \\  const withInfo = `${ia.join(",")}|${iaW.join(",")}|${fa.join(",")}|${faW.join(",")}`;
        \\  const rb = crypto.randomBytes(16);
        \\  let nonZero = 0;
        \\  for (let i = 0; i < rb.length; i++) { if (rb[i] !== 0) nonZero = 1; }
        \\  const rndInfo = `${Buffer.isBuffer(rb) ? 1 : 0}:${rb.length}:${rb.toString("hex").length}:${nonZero}`;
        \\  const optV = (((x & 16) === 16) ? 1 : 0) + (((x & 32) !== 32) ? 2 : 0) + (((x | 0xF0) & 0x0F) + ((x & 0x0F) | 0xFF)) + (x < 0 ? 0 : x) + (x === 7 ? 7 : x);
        \\  const fOpt = -(fx / 4.0);
        \\  const aluV = ((x + 100000) - 100000) + (x * -10) + (x * -14) + Math.imul(x, 5) + Math.imul(x, -4) + Math.imul(x, -7);
        \\  return [fsInfo, pInfo, withInfo, rndInfo, `${optV}:${fOpt}:${aluV}`].join("##");
        \\}
        \\console.log(fsStatPathParseWithAndCodegen(23, 12.0));
        \\console.log(fsStatPathParseWithAndCodegen(-5, -8.0));
    ;
    const entry_path = dir ++ "/stat_parse_with.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/stat_parse_with_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\11:1:0:0:1|1:0|1:1:1##/|/home/user/dir|file.txt|.txt|file|.hidden::.hidden|/:/:|/home/user/dir/file.txt|/app.ts|/opt/bin/run##10,20,30|5,20,77|1.5,2.5,3.5|1.5,9.25,3.5##1:16:32:1##311:-3:-667
        \\11:1:0:0:1|1:0|1:1:1##/|/home/user/dir|file.txt|.txt|file|.hidden::.hidden|/:/:|/home/user/dir/file.txt|/app.ts|/opt/bin/run##10,20,30|5,20,77|1.5,2.5,3.5|1.5,9.25,3.5##1:16:32:1##262:2:145
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native binary matches Node.js on Buffer swap/copy/write/indexOf, fs symlink/chmod/truncate, os/process sysinfo, and De Morgan/telescoping/VRP opts" {
    const testing = std.testing;
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const alloc = testing.allocator;
    const io = testing.io;
    const dir = "/tmp/home_aot_buf_link_demorgan_test";
    if (Io.Dir.cwd().openDir(io, dir, .{})) |d| {
        var mut_d = d;
        mut_d.close(io);
        Io.Dir.cwd().deleteTree(io, dir) catch {};
    } else |_| {}
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\import fs from "node:fs";
        \\import os from "node:os";
        \\import path from "node:path";
        \\function bufFsOsDemorganAndCodegen(a: number, b: number, c: number): string {
        \\  const s16 = Buffer.from([1, 2, 3, 4]).swap16();
        \\  const s32 = Buffer.from([1, 2, 3, 4]).swap32();
        \\  const s64 = Buffer.from([1, 2, 3, 4, 5, 6, 7, 8]).swap64();
        \\  const dst = Buffer.alloc(6, 0x2e);
        \\  const cpN = Buffer.from("abcdef").copy(dst, 1, 2, 5);
        \\  const wr = Buffer.alloc(6, 0x5f);
        \\  const wrN = wr.write("Hi!", 2);
        \\  const hay = Buffer.from("hello world hello");
        \\  const subHex = hay.subarray(0, 5).toString("hex");
        \\  const needle = Buffer.from("world");
        \\  const bufInfo = `${s16.toString("hex")}:${s32.toString("hex")}:${s64.toString("hex")}|${cpN}:${dst.toString("utf8")}:${wrN}:${wr.toString("utf8")}|${hay.indexOf("world")}:${hay.indexOf("hello", -5)}:${hay.indexOf(111)}:${hay.indexOf(needle)}:${hay.includes("world") ? 1 : 0}:${hay.includes("xyz") ? 1 : 0}:${subHex}`;
        \\  const td = fs.mkdtempSync("/tmp/home_aot_link_native_");
        \\  const tf = path.join(td, "target.txt");
        \\  const lf = path.join(td, "sym.txt");
        \\  fs.writeFileSync(tf, "0123456789");
        \\  fs.chmodSync(tf, 420);
        \\  fs.truncateSync(tf, 5);
        \\  const truncStr = fs.readFileSync(tf, "utf8");
        \\  fs.symlinkSync(tf, lf);
        \\  const linkTarget = fs.readlinkSync(lf);
        \\  const isSym = fs.lstatSync(lf).isSymbolicLink() ? 1 : 0;
        \\  const linkBody = fs.readFileSync(lf, "utf8");
        \\  fs.rmSync(td, { recursive: true });
        \\  const fsInfo = `${truncStr}:${isSym}:${linkTarget === tf ? 1 : 0}:${linkBody}`;
        \\  const sysInfo = `${os.endianness()}:${os.type().length > 0 ? 1 : 0}:${os.totalmem() > 0 ? 1 : 0}:${process.pid > 0 ? 1 : 0}:${process.ppid > 0 ? 1 : 0}`;
        \\  const obj = { x: 42, y: 7 };
        \\  obj.x = 0;
        \\  const dmV = (~((~a) & (~b))) + (~((~a) | 7));
        \\  const teleV = ((a - b) + (b - c)) + ((a ^ b) ^ (b ^ c));
        \\  const vrpSh = (((((a & 7) << 3) | 1) < 100) ? 1 : 0) + (((((a & 7) << 3) | 1) > 0) ? 2 : 0);
        \\  const optInfo = `${obj.x}:${obj.y}:${dmV}:${teleV}:${vrpSh}`;
        \\  return [bufInfo, fsInfo, sysInfo, optInfo].join("##");
        \\}
        \\console.log(bufFsOsDemorganAndCodegen(25, 13, 6));
        \\console.log(bufFsOsDemorganAndCodegen(-10, 4, 9));
    ;
    const entry_path = dir ++ "/buf_link_demorgan.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/buf_link_demorgan_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\02010403:04030201:0807060504030201|3:.cde..:3:__Hi!_|6:12:4:6:1:0:68656c6c6f##01234:1:1:01234##LE:1:1:1:1##0:7:53:50:3
        \\02010403:04030201:0807060504030201|3:.cde..:3:__Hi!_|6:12:4:6:1:0:68656c6c6f##01234:1:1:01234##LE:1:1:1:1##0:7:-26:-20:3
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native ARM64 E2E matches Node.js on zlib gzip/deflate/crc32, crypto PBKDF2/HKDF, Buffer lastIndexOf/varInt, string/min-max opts, and zero/imm32 stores" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return;

    const dir = "/tmp/home_aot_zlib_kdf_e2e_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\import zlib from "node:zlib";
        \\import crypto from "node:crypto";
        \\
        \\function zlibKdfBufAndOpts(a: number, b: number, sa: string, sb: string): string {
        \\  const payload = Buffer.from("Home AOT native zlib compression round-trip payload! ".repeat(6));
        \\  const gz = zlib.gzipSync(payload);
        \\  const gzOut = zlib.gunzipSync(gz).toString("utf8");
        \\  const df = zlib.deflateSync(payload);
        \\  const dfOut = zlib.inflateSync(df).toString("utf8");
        \\  const dr = zlib.deflateRawSync(payload);
        \\  const drOut = zlib.inflateRawSync(dr).toString("utf8");
        \\  const c1 = zlib.crc32("hello");
        \\  const c2 = zlib.crc32(" world", c1);
        \\  const c3 = zlib.crc32(Buffer.from("hello"));
        \\  const zInfo = `${gz.length < payload.length ? 1 : 0}:${gzOut === payload.toString("utf8") ? 1 : 0}:${dfOut === payload.toString("utf8") ? 1 : 0}:${drOut === payload.toString("utf8") ? 1 : 0}|${c1}:${c2}:${c3}`;
        \\
        \\  const pbk = crypto.pbkdf2Sync("password", "salt", 100, 16, "sha256").toString("hex");
        \\  const hk = Buffer.from(crypto.hkdfSync("sha256", "secret", "salt", "info", 16)).toString("hex");
        \\  const kdfInfo = `${pbk}:${hk}`;
        \\
        \\  const raw = Buffer.from([0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc]);
        \\  const abra = Buffer.from("abracadabra");
        \\  const bufNeedle = Buffer.from("bra");
        \\  const bufInfo = `${raw.readUIntBE(0, 3)}:${raw.readIntBE(3, 3)}:${raw.readUIntLE(0, 3)}:${raw.readIntLE(3, 3)}|${abra.lastIndexOf("abra")}:${abra.lastIndexOf("abra", 6)}:${abra.lastIndexOf(97)}:${abra.lastIndexOf(97, 5)}:${abra.lastIndexOf(bufNeedle)}:${abra.lastIndexOf("xyz")}`;
        \\
        \\  const oddEq = (a * 3 === b * 3) ? 1 : 0;
        \\  const notSub = (~a) - (~b);
        \\  const negSub = (-a) - (-b);
        \\  const clampA = Math.min(Math.min(a, 100), 50);
        \\  const clampB = Math.min(Math.max(a, 100), 50);
        \\  const clampC = Math.max(Math.max(b, -10), 20);
        \\  const repLen = sa.repeat(3).length + sa.repeat(0).length;
        \\  const catChecks = ((sa + sb).endsWith(sb) ? 1 : 0) + ((sa + sb).indexOf(sa) === 0 ? 2 : 0);
        \\  const arr = [10, 20, 30, 40];
        \\  arr[1] = 0;
        \\  for (let i = 2; i < arr.length; i++) {
        \\    arr[i] = 0;
        \\  }
        \\  const obj = { count: 99, flag: 1 };
        \\  obj.count = 0;
        \\  obj.flag = 42;
        \\  const optInfo = `${oddEq}:${notSub}:${negSub}:${clampA}:${clampB}:${clampC}:${repLen}:${catChecks}:${arr[0]},${arr[1]},${arr[2]},${arr[3]}:${obj.count},${obj.flag}`;
        \\  return [zInfo, kdfInfo, bufInfo, optInfo].join("##");
        \\}
        \\console.log(zlibKdfBufAndOpts(75, 75, "home", "aot"));
        \\console.log(zlibKdfBufAndOpts(-12, 5, "xy", "z"));
    ;
    const entry_path = dir ++ "/zlib_kdf_buf.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/zlib_kdf_buf_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\1:1:1:1|907060870:222957957:907060870##07e6997180cf7f12904f04100d405d34:f6d2fcc47cb939deafe3853a1e641a27##1193046:7903932:5649426:-4416904|7:0:10:5:8:-1##1:0:0:50:50:75:12:3:10,0,0,0:0,42
        \\1:1:1:1|907060870:222957957:907060870##07e6997180cf7f12904f04100d405d34:f6d2fcc47cb939deafe3853a1e641a27##1193046:7903932:5649426:-4416904|7:0:10:5:8:-1##0:17:17:-12:50:20:6:3:10,0,0,0:0,42
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native ARM64 E2E matches Node.js on Buffer writeVarInt/byteLength/equals, crypto hash/scryptSync, fs access/utimes, os release/machine/uptime, and distributive/bounds opts" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return;

    const dir = "/tmp/home_aot_scrypt_fs_opts_e2e_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\import crypto from "node:crypto";
        \\import fs from "node:fs";
        \\import os from "node:os";
        \\import path from "node:path";
        \\
        \\function scryptBufFsOsAndOpts(a: number, b: number, sa: string, sb: string): string {
        \\  const wb = Buffer.alloc(6);
        \\  const w1 = wb.writeUIntBE(0x123456, 0, 3);
        \\  const w2 = wb.writeIntLE(-4416904, 3, 3);
        \\  const eq1 = wb.equals(Buffer.from("123456789abc", "hex")) ? 1 : 0;
        \\  const cmp1 = Buffer.from("abc").compare(Buffer.from("abd"));
        \\  const bl = `${Buffer.byteLength("hi€")}:${Buffer.byteLength("hi€", "latin1")}:${Buffer.byteLength("hi€", "utf16le")}:${Buffer.byteLength("4869", "hex")}:${Buffer.byteLength("SGk=", "base64")}`;
        \\  const bufInfo = `${w1}:${w2}:${wb.toString("hex")}:${eq1}:${cmp1}|${bl}`;
        \\
        \\  const hHex = crypto.hash("sha256", "hello", "hex");
        \\  const hBuf = crypto.hash("sha256", Buffer.from("hello")).toString("hex");
        \\  const sc = crypto.scryptSync("password", "salt", 16, { N: 1024, r: 8, p: 1 }).toString("hex");
        \\  const cryptoInfo = `${hHex === hBuf ? 1 : 0}:${hHex.slice(0, 12)}:${sc}`;
        \\
        \\  const td = fs.mkdtempSync("/tmp/home_aot_access_utimes_");
        \\  const tf = path.join(td, "f.txt");
        \\  fs.writeFileSync(tf, "ok");
        \\  fs.accessSync(tf);
        \\  let accessThrew = 0;
        \\  try {
        \\    fs.accessSync(path.join(td, "missing.txt"));
        \\  } catch {
        \\    accessThrew = 1;
        \\  }
        \\  fs.utimesSync(tf, 1700000000, 1700000100);
        \\  const mtimeSec = Math.floor(fs.statSync(tf).mtimeMs / 1000);
        \\  fs.rmSync(td, { recursive: true });
        \\  const fsOsInfo = `${accessThrew}:${mtimeSec}:${os.release().length > 0 ? 1 : 0}:${os.machine().length > 0 ? 1 : 0}:${os.uptime() > 0 ? 1 : 0}`;
        \\
        \\  const xorPair = (a & b) ^ (a | b);
        \\  const distBit = ((a & 3) | (a & 12)) + ((b | 5) & (b | 3)) + ((a & 7) ^ (a & 3));
        \\  const distMul = ((b * 3) + (b * 5)) + ((a * 5) + a) + ((a * 7) - a);
        \\  const idxVrp = (sa.indexOf(sb) >= -1) ? 1 : 0;
        \\  const catEq1 = ((sa + sb) === sa) ? 1 : 0;
        \\  const catEq2 = ((sa + "") === sa) ? 1 : 0;
        \\  const repCheck = (sa.repeat(3).endsWith(sa) ? 1 : 0) + (sa.repeat(2).indexOf(sa) === 0 ? 2 : 0);
        \\  const arr = [10, 20, 30];
        \\  arr[0] = a + b;
        \\  const e0 = arr[0];
        \\  const optInfo = `${xorPair}:${distBit}:${distMul}:${idxVrp}:${catEq1}:${catEq2}:${repCheck}:${e0}`;
        \\  return [bufInfo, cryptoInfo, fsOsInfo, optInfo].join("##");
        \\}
        \\console.log(scryptBufFsOsAndOpts(19, 7, "home", "aot"));
        \\console.log(scryptBufFsOsAndOpts(-8, 12, "xy", ""));
    ;
    const entry_path = dir ++ "/scrypt_fs_opts.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/scrypt_fs_opts_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\3:6:123456789abc:1:-1|5:3:6:2:2##1:2cf24dba5fb0:16dbc8906763c7f048977a68f9d305f7##1:1700000100:1:1:1##20:10:284:1:0:1:3:26
        \\3:6:123456789abc:1:-1|5:3:6:2:2##1:2cf24dba5fb0:16dbc8906763c7f048977a68f9d305f7##1:1700000100:1:1:1##-12:21:0:1:1:1:3:4
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native ARM64 E2E matches Node.js on AEAD ciphers, assert, querystring, os version/loadavg, neg-flip/shift-chain/repeat/endsWith opts, and LDP/imm push" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return;

    const dir = "/tmp/home_aot_aead_assert_e2e_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\import assert from "node:assert";
        \\import crypto from "node:crypto";
        \\import os from "node:os";
        \\import querystring from "node:querystring";
        \\
        \\function aeadAssertQsAndOpts(x: number, fa: number, fb: number, s: string): string {
        \\  const key32 = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
        \\  const key16 = Buffer.from("000102030405060708090a0b0c0d0e0f", "hex");
        \\  const iv12 = Buffer.from("a0a1a2a3a4a5a6a7a8a9aaab", "hex");
        \\
        \\  const c256 = crypto.createCipheriv("aes-256-gcm", key32, iv12);
        \\  c256.setAAD(Buffer.from("hdr"));
        \\  const ct256 = Buffer.concat([c256.update(Buffer.from("hello aead")), c256.final()]);
        \\  const tag256 = c256.getAuthTag();
        \\  const d256 = crypto.createDecipheriv("aes-256-gcm", key32, iv12);
        \\  d256.setAAD(Buffer.from("hdr"));
        \\  d256.setAuthTag(tag256);
        \\  const pt256 = Buffer.concat([d256.update(ct256), d256.final()]).toString("utf8");
        \\
        \\  let tamperedThrew = 0;
        \\  try {
        \\    const bad = crypto.createDecipheriv("aes-256-gcm", key32, iv12);
        \\    bad.setAuthTag(tag256);
        \\    bad.update(ct256);
        \\    bad.final();
        \\  } catch {
        \\    tamperedThrew = 1;
        \\  }
        \\
        \\  const c128 = crypto.createCipheriv("aes-128-gcm", key16, iv12);
        \\  const ct128 = Buffer.concat([c128.update(Buffer.from("short")), c128.final()]);
        \\  const tag128 = c128.getAuthTag();
        \\
        \\  const cCha = crypto.createCipheriv("chacha20-poly1305", key32, iv12, { authTagLength: 16 });
        \\  cCha.setAAD(Buffer.from("aad"));
        \\  const ctCha = Buffer.concat([cCha.update(Buffer.from("poly1305!")), cCha.final()]);
        \\  const tagCha = cCha.getAuthTag();
        \\  const aeadInfo = `${ct256.toString("hex")}:${tag256.toString("hex")}:${pt256}:${tamperedThrew}|${ct128.toString("hex")}:${tag128.toString("hex")}|${ctCha.toString("hex")}:${tagCha.toString("hex")}`;
        \\
        \\  assert.ok(x !== 0);
        \\  assert.strictEqual(pt256, "hello aead");
        \\  assert.notStrictEqual(x, 0);
        \\  let assertThrew = 0;
        \\  try {
        \\    assert.strictEqual(1, 2);
        \\  } catch {
        \\    assertThrew = 1;
        \\  }
        \\  const qsInfo = `${querystring.escape("a b&c=1")}|${querystring.unescape("a+b%26c%3D1")}`;
        \\  const sysInfo = `${assertThrew}:${os.version().length > 0 ? 1 : 0}:${os.loadavg().length}:${process.hrtime.bigint() > 0n ? 1 : 0}`;
        \\
        \\  const fSub = (-fa) - (-fb);
        \\  const fAdd = (-fa) + fb;
        \\  const shL = (x << 2) << 3;
        \\  const shR = (x >> 1) >> 2;
        \\  const repLen = s.repeat(2).repeat(3).length;
        \\  const sufOk = (s + ".json").endsWith("json") ? 1 : 0;
        \\  const sufNo = (s + ".json").endsWith(".toml") ? 1 : 0;
        \\  const arr = [0, 42, 0];
        \\  arr.push(0);
        \\  arr.push(99);
        \\  const optInfo = `${fSub}:${fAdd}:${shL}:${shR}:${repLen}:${sufOk}:${sufNo}:${arr[0]},${arr[1]},${arr[3]},${arr[4]},${arr[9] ?? 0}`;
        \\  return [aeadInfo, qsInfo, sysInfo, optInfo].join("##");
        \\}
        \\console.log(aeadAssertQsAndOpts(16, 2.5, 6.0, "cfg"));
        \\console.log(aeadAssertQsAndOpts(-24, -1.5, 3.5, "ab"));
    ;
    const entry_path = dir ++ "/aead_assert_opts.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/aead_assert_opts_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\8e7d10412aeb63da0301:68e946bcca353a729e939c465ef8a933:hello aead:1|d9ee57c90a:d906b04ab593047fd213c7e053b68d3e|7cc414267cd5f29881:531f4b4b11cd18a0b69cf610978c9d95##a%20b%26c%3D1|a+b&c=1##1:1:3:1##3.5:3.5:512:2:18:1:0:0,42,0,99,0
        \\8e7d10412aeb63da0301:68e946bcca353a729e939c465ef8a933:hello aead:1|d9ee57c90a:d906b04ab593047fd213c7e053b68d3e|7cc414267cd5f29881:531f4b4b11cd18a0b69cf610978c9d95##a%20b%26c%3D1|a+b&c=1##1:1:3:1##5:5:-768:-3:12:1:0:0,42,0,99,0
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "AOT native ARM64 E2E matches Node.js on AES-CBC/CTR, Ed25519, util.format/types, neg-fp/shift-mod/range/concat-head opts, and inline NaN-boxing" {
    if (!can_run_compiled_programs) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var threaded = std.Io.Threaded.init(alloc, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();

    Io.Dir.cwd().access(io, "zig-out/lib/libhome-aot-rt.a", .{}) catch return;

    const dir = "/tmp/home_aot_cbc_ed25519_util_e2e_test";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};

    const src =
        \\import crypto from "node:crypto";
        \\import util from "node:util";
        \\
        \\function cbcCtrEd25519UtilAndBox(x: number, fa: number, fb: number, s: string): string {
        \\  const key32 = Buffer.from("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", "hex");
        \\  const key16 = Buffer.from("000102030405060708090a0b0c0d0e0f", "hex");
        \\  const iv16 = Buffer.from("00112233445566778899aabbccddeeff", "hex");
        \\
        \\  const c256 = crypto.createCipheriv("aes-256-cbc", key32, iv16);
        \\  const ct256 = Buffer.concat([c256.update(Buffer.from("hello cbc mode!")), c256.final()]);
        \\  const d256 = crypto.createDecipheriv("aes-256-cbc", key32, iv16);
        \\  const pt256 = Buffer.concat([d256.update(ct256), d256.final()]).toString("utf8");
        \\
        \\  const c128 = crypto.createCipheriv("aes-128-cbc", key16, iv16);
        \\  const ct128 = Buffer.concat([c128.update(Buffer.from("0123456789abcdef")), c128.final()]);
        \\  const d128 = crypto.createDecipheriv("aes-128-cbc", key16, iv16);
        \\  const pt128 = Buffer.concat([d128.update(ct128), d128.final()]).toString("utf8");
        \\
        \\  const ctr256 = crypto.createCipheriv("aes-256-ctr", key32, iv16);
        \\  const ctrCt = Buffer.concat([ctr256.update(Buffer.from("stream ctr payload 12345")), ctr256.final()]);
        \\  const ctrD = crypto.createDecipheriv("aes-256-ctr", key32, iv16);
        \\  const ctrPt = Buffer.concat([ctrD.update(ctrCt), ctrD.final()]).toString("utf8");
        \\
        \\  const ctr128 = crypto.createCipheriv("aes-128-ctr", key16, iv16);
        \\  const ctr128Ct = Buffer.concat([ctr128.update(Buffer.from("ctr128")), ctr128.final()]);
        \\
        \\  const kp = crypto.generateKeyPairSync("ed25519");
        \\  const sig = crypto.sign(null, Buffer.from("sign me"), kp.privateKey);
        \\  const vOk = crypto.verify(null, Buffer.from("sign me"), kp.publicKey, sig) ? 1 : 0;
        \\  const vBad = crypto.verify(null, Buffer.from("tampered"), kp.publicKey, sig) ? 1 : 0;
        \\  const cryptoInfo = `${ct256.toString("hex")}:${pt256}|${ct128.toString("hex")}:${pt128}|${ctrCt.toString("hex")}:${ctrPt}|${ctr128Ct.toString("hex")}|${sig.length}:${vOk}:${vBad}`;
        \\
        \\  const slowB = Buffer.allocUnsafeSlow(4);
        \\  const fmtS = util.format("hi %s n=%d f=%f %%", "home", 42, 3.5, "extra");
        \\  const uTypes = `${util.types.isUint8Array(slowB) ? 1 : 0}:${util.types.isDate(new Date(0)) ? 1 : 0}:${util.types.isMap(new Map()) ? 1 : 0}:${util.types.isSet(new Set()) ? 1 : 0}:${util.types.isRegExp(/ab/) ? 1 : 0}`;
        \\  const utilInfo = `${fmtS}|${slowB.length}|${uTypes}`;
        \\
        \\  const fCmp = ((-fa) < (-fb) ? 1 : 0) + ((-fa) >= (-fb) ? 2 : 0);
        \\  const zMod = ((x << 3) % 8) + ((x * 8) % 4);
        \\  const rCmp = ((x >= 10 && x <= 5) ? 1 : 0) + ((x >= 5 && x <= 5) ? 2 : 0);
        \\  const sOpt = `${("prefix:" + s).indexOf("fix")}:${("prefix:" + s).charCodeAt(0)}:${s.slice(0, 5).length}`;
        \\  let boxRes = "";
        \\  try { throw x; } catch (e1) { boxRes += `${e1},`; }
        \\  try { throw (x > 0); } catch (e2) { boxRes += `${e2},`; }
        \\  try { throw (fa + fb); } catch (e3) { boxRes += `${e3}`; }
        \\  const optInfo = `${fCmp}:${zMod}:${rCmp}:${sOpt}|${boxRes}`;
        \\  return [cryptoInfo, utilInfo, optInfo].join("##");
        \\}
        \\console.log(cbcCtrEd25519UtilAndBox(5, 2.5, 6.0, "hello world"));
        \\console.log(cbcCtrEd25519UtilAndBox(-7, 8.0, 1.5, "ab"));
    ;
    const entry_path = dir ++ "/cbc_ed25519_util.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/cbc_ed25519_util_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\ca1e058d1e4db400bcd80fdc388e93e2:hello cbc mode!|c85ddd42116e27b8e80df1f0c9d7edebef9c30d350b976c493a53abc02b0a551:0123456789abcdef|fdd6c5af300a65dc9e8e69e02a300ce6971baec37ec2b8ff:stream ctr payload 12345|0ab092e95843|64:1:0##hi home n=42 f=3.5 % extra|4|1:1:1:1:1##2:0:2:3:112:5|5,true,8.5
        \\ca1e058d1e4db400bcd80fdc388e93e2:hello cbc mode!|c85ddd42116e27b8e80df1f0c9d7edebef9c30d350b976c493a53abc02b0a551:0123456789abcdef|fdd6c5af300a65dc9e8e69e02a300ce6971baec37ec2b8ff:stream ctr payload 12345|0ab092e95843|64:1:0##hi home n=42 f=3.5 % extra|4|1:1:1:1:1##1:0:0:3:112:2|-7,false,9.5
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}

test "end-to-end native AOT matches Node.js on X25519 DH, stateful hash/HMAC, Buffer.write encodings, util.stripVTControlCharacters, os.freemem, and inline unbox" {
    if (!can_run_compiled_programs) return error.SkipZigTest;

    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    const dir = ".zig-cache/aot_e2e_x25519_hash_unbox";
    Io.Dir.cwd().deleteTree(io, dir) catch {};
    defer Io.Dir.cwd().deleteTree(io, dir) catch {};
    try Io.Dir.cwd().createDirPath(io, dir);

    const src =
        \\import crypto from "node:crypto";
        \\import util from "node:util";
        \\import os from "node:os";
        \\
        \\function x25519StreamHashWriteAndUnbox(x: number, y: number, m: number, fx: number, s: string, t: string): string {
        \\  const alice = crypto.generateKeyPairSync("x25519");
        \\  const { publicKey: bobPub, privateKey: bobPriv } = crypto.generateKeyPairSync("x25519");
        \\  const sAB = crypto.diffieHellman({ privateKey: alice.privateKey, publicKey: bobPub });
        \\  const sBA = crypto.diffieHellman({ privateKey: bobPriv, publicKey: alice.publicKey });
        \\  const dhOk = sAB.length === 32 && sAB.equals(sBA) ? 1 : 0;
        \\
        \\  const h = crypto.createHash("sha256");
        \\  h.update("hel");
        \\  h.update(Buffer.from("lo"));
        \\  const hHex = h.digest("hex");
        \\
        \\  const hRaw = crypto.createHash("sha256");
        \\  hRaw.update(Buffer.from("hello"));
        \\  const hBuf = hRaw.digest();
        \\
        \\  const hm = crypto.createHmac("sha256", Buffer.from("key"));
        \\  hm.update("m");
        \\  hm.update(Buffer.from("sg"));
        \\  const hmHex = hm.digest("hex");
        \\
        \\  const wb = Buffer.alloc(6, 0x2e);
        \\  const w1 = wb.write("4869", 1, 4, "hex");
        \\  const w2 = wb.write("SGk=", 3, 2, "base64");
        \\  const u8b = Buffer.alloc(4, 0x5f);
        \\  const w3 = u8b.write("hi\u20ac", 0, 4, "utf8");
        \\
        \\  const stripped = util.stripVTControlCharacters("\x1b[31mhello\x1b[0m \x1b]0;title\x07world");
        \\  const fmOk = os.freemem() > 0 ? 1 : 0;
        \\
        \\  const absZ = (Math.abs(x) === 0 ? 1 : 0) + (Math.abs(fx) < 0.0 ? 2 : 0);
        \\  const dBit = ((x & m) ^ (y & m)) + ((x & m) | (y & m)) + ((x | m) & (y | m));
        \\  const repOpt = `${s.repeat(3).charCodeAt(0)}:${t.repeat(2) === t.repeat(3) ? 1 : 0}`;
        \\
        \\  let ubSum = 0;
        \\  try { throw x; } catch (e: any) { ubSum += (e + 1); }
        \\  try { throw (x !== 0); } catch (e: any) { ubSum += (e ? 10 : 0); }
        \\  try { throw (fx + 1.25); } catch (e: any) { ubSum += Math.trunc(e * 4); }
        \\  return `${dhOk}|${hHex}:${hBuf.length}:${hBuf.toString("hex") === hHex ? 1 : 0}|${hmHex}|${w1}:${w2}:${wb.toString("utf8")}|${w3}:${u8b.toString("utf8")}|${stripped}|${fmOk}|${absZ}:${dBit}:${repOpt}|${ubSum}`;
        \\}
        \\console.log(x25519StreamHashWriteAndUnbox(0, 13, 0x0f, -3.5, "home", "abc"));
        \\console.log(x25519StreamHashWriteAndUnbox(-7, 25, 0x1f, 2.25, "Z", ""));
    ;
    const entry_path = dir ++ "/x25519_hash_unbox.ts";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = src });

    const mg = @import("module_graph.zig");
    const sema_mod = @import("sema.zig");
    const cp_mod = @import("const_pool.zig");
    const lower_mod = @import("lower.zig");

    var graph = try mg.ModuleGraph.loadFromEntry(alloc, io, entry_path);
    defer graph.deinit();
    var sema = try sema_mod.ProgramSema.analyze(alloc, &graph);
    defer sema.deinit();
    var pool = cp_mod.ConstPool.init(alloc);
    defer pool.deinit();
    var mod_ir = try lower_mod.LowerContext.lowerGraph(alloc, &graph, &sema, &pool);
    defer mod_ir.deinit();
    _ = try opt_mod.optimizeModule(alloc, &mod_ir, .O2);
    try mod_ir.verify();

    const opts = LinkOptions{
        .cache_dir = dir ++ "/cache",
        .runtime_archive = "zig-out/lib/libhome-aot-rt.a",
    };
    var cached = try emitCachedObject(alloc, io, &mod_ir, src, entry_path, opts);
    defer cached.deinit(alloc);

    const exe_out = dir ++ "/x25519_hash_unbox_bin";
    try linkExecutable(alloc, io, &.{cached.obj_path}, exe_out, opts);

    const aot_run = try std.process.run(alloc, io, .{ .argv = &.{exe_out} });
    defer alloc.free(aot_run.stdout);
    defer alloc.free(aot_run.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, aot_run.term);

    const expected_stdout =
        \\1|2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824:32:1|2d93cbc1be167bcb1637a4a23cbff01a7878f0c50ee833954ea5221bb1b8c628|2:2:.HiHi.|2:hi__|hello world|1|1:41:104:0|-8
        \\1|2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824:32:1|2d93cbc1be167bcb1637a4a23cbff01a7878f0c50ee833954ea5221bb1b8c628|2:2:.HiHi.|2:hi__|hello world|1|0:56:90:1|18
        \\
    ;
    try testing.expectEqualStrings(expected_stdout, aot_run.stdout);
}
