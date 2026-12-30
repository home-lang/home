const std = @import("std");
const builtin = @import("builtin");

/// The project root that owns `source_file`, for resolving its imports: the
/// folder above `src/`, else the file's own folder. Caller frees the result.
/// Windows names may use either separator; the result uses `/`.
pub fn sourceRootOf(allocator: std.mem.Allocator, source_file: []const u8) std.mem.Allocator.Error![]u8 {
    const name = try allocator.dupe(u8, source_file);
    defer allocator.free(name);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, name, '\\', '/');
    const root = if (std.mem.indexOf(u8, name, "/src/")) |src_pos|
        name[0..src_pos]
    else if (std.mem.startsWith(u8, name, "src/"))
        "."
    else if (std.mem.lastIndexOfScalar(u8, name, '/')) |last_slash|
        name[0..last_slash]
    else
        ".";
    return allocator.dupe(u8, root);
}

test "sourceRootOf finds the folder that imports start from" {
    const cases = [_][2][]const u8{
        .{ "/work/app/src/math/add.home", "/work/app" },
        .{ "src/main.home", "." },
        .{ "examples/server.home", "examples" },
        .{ "main.home", "." },
    };
    for (cases) |case| {
        const root = try sourceRootOf(std.testing.allocator, case[0]);
        defer std.testing.allocator.free(root);
        try std.testing.expectEqualStrings(case[1], root);
    }
    const native = try sourceRootOf(std.testing.allocator, "D:\\app\\main.home");
    defer std.testing.allocator.free(native);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "D:/app" else ".", native);
}

/// Native codegen target architecture for regular (non-kernel) builds (#795).
pub const NativeArch = enum {
    x86_64,
    aarch64,

    pub fn toString(self: NativeArch) []const u8 {
        return switch (self) {
            .x86_64 => "x86_64",
            .aarch64 => "aarch64",
        };
    }
};

/// Native codegen target operating system.
pub const NativeOs = enum {
    linux,
    macos,

    pub fn toString(self: NativeOs) []const u8 {
        return switch (self) {
            .linux => "linux",
            .macos => "macos",
        };
    }
};

/// Native codegen target ABI.
pub const NativeAbi = enum {
    gnu,
    musl,
    none,

    pub fn toString(self: NativeAbi) []const u8 {
        return switch (self) {
            .gnu => "gnu",
            .musl => "musl",
            .none => "none",
        };
    }
};

/// Binary container format for a target.
pub const ObjectFormat = enum {
    elf,
    macho,
};

/// Explicit target triple (arch + OS + ABI) threaded through `NativeCodegen`
/// and `Aarch64NativeCodegen` so cross-compilation never depends on `builtin.target`.
pub const NativeTarget = struct {
    arch: NativeArch,
    os: NativeOs,
    abi: NativeAbi = .none,

    /// Default target matching the compiler's host machine.
    pub fn host() NativeTarget {
        const arch: NativeArch = switch (builtin.target.cpu.arch) {
            .aarch64 => .aarch64,
            else => .x86_64,
        };
        const os: NativeOs = switch (builtin.os.tag) {
            .macos => .macos,
            else => .linux,
        };
        return .{
            .arch = arch,
            .os = os,
            .abi = if (os == .linux) .gnu else .none,
        };
    }

    /// Parse standard cross-compilation triples such as:
    /// - `x86_64-linux`, `x86_64-linux-gnu`, `x86_64-linux-musl`, `x86_64-unknown-linux-gnu`
    /// - `aarch64-linux`, `arm64-linux`, `aarch64-linux-gnu`, `aarch64-linux-musl`, `aarch64-unknown-linux-gnu`
    /// - `x86_64-macos`, `x86_64-apple-darwin`, `x86_64-darwin`
    /// - `aarch64-macos`, `arm64-macos`, `arm64-apple-darwin`, `aarch64-apple-darwin`
    ///
    /// Returns `null` for non-native / unrecognized targets (e.g. `browser`, `bun`, `node`, `wasm32`).
    pub fn parse(triple: []const u8) ?NativeTarget {
        // Match architecture prefix (allowing `x86-64-...` as well as `x86_64-...`).
        const arch_prefixes = [_]struct { text: []const u8, arch: NativeArch }{
            .{ .text = "x86_64-", .arch = .x86_64 },
            .{ .text = "x86-64-", .arch = .x86_64 },
            .{ .text = "amd64-", .arch = .x86_64 },
            .{ .text = "aarch64-", .arch = .aarch64 },
            .{ .text = "arm64-", .arch = .aarch64 },
        };

        var arch: ?NativeArch = null;
        var rest: []const u8 = "";
        for (arch_prefixes) |p| {
            if (std.mem.startsWith(u8, triple, p.text)) {
                arch = p.arch;
                rest = triple[p.text.len..];
                break;
            }
        }
        const resolved_arch = arch orelse return null;
        if (rest.len == 0) return null;

        // Parse remaining `-`-separated tokens: optional vendor (`unknown`, `apple`, `pc`),
        // required OS (`linux`, `macos`, `darwin`), optional ABI (`gnu`, `musl`, `none`).
        var os: ?NativeOs = null;
        var abi: NativeAbi = .none;
        var abi_set = false;
        var it = std.mem.splitScalar(u8, rest, '-');
        while (it.next()) |tok| {
            if (tok.len == 0) return null;
            if (os == null) {
                if (std.mem.eql(u8, tok, "unknown") or std.mem.eql(u8, tok, "apple") or std.mem.eql(u8, tok, "pc")) {
                    continue;
                }
                if (std.mem.eql(u8, tok, "linux")) {
                    os = .linux;
                    abi = .gnu;
                    continue;
                }
                if (std.mem.eql(u8, tok, "macos") or std.mem.eql(u8, tok, "darwin")) {
                    os = .macos;
                    abi = .none;
                    continue;
                }
                return null;
            } else {
                if (abi_set) return null;
                if (std.mem.eql(u8, tok, "gnu")) {
                    abi = .gnu;
                    abi_set = true;
                } else if (std.mem.eql(u8, tok, "musl")) {
                    abi = .musl;
                    abi_set = true;
                } else if (std.mem.eql(u8, tok, "none")) {
                    abi = .none;
                    abi_set = true;
                } else {
                    return null;
                }
            }
        }

        const resolved_os = os orelse return null;
        return .{
            .arch = resolved_arch,
            .os = resolved_os,
            .abi = abi,
        };
    }

    pub fn objectFormat(self: NativeTarget) ObjectFormat {
        return switch (self.os) {
            .linux => .elf,
            .macos => .macho,
        };
    }

    // ---- x86-64 syscall numbers & flags per target OS ----

    pub fn x64SyscallWrite(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000004,
            .linux => 1,
        };
    }

    pub fn x64SyscallExit(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000001,
            .linux => 60,
        };
    }

    pub fn x64SyscallMmap(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x20000C5,
            .linux => 9,
        };
    }

    pub fn x64SyscallMunmap(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000049,
            .linux => 11,
        };
    }

    pub fn x64MmapFlags(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x1002, // MAP_ANON | MAP_PRIVATE
            .linux => 0x22, // MAP_ANONYMOUS | MAP_PRIVATE
        };
    }

    pub fn x64SyscallYield(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x100003b, // Mach trap swtch_pri
            .linux => 24, // __NR_sched_yield
        };
    }

    pub fn x64SyscallRead(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000003,
            .linux => 0,
        };
    }

    pub fn x64SyscallClose(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000006,
            .linux => 3,
        };
    }

    pub fn x64SyscallSocket(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000061,
            .linux => 41,
        };
    }

    pub fn x64SyscallSetsockopt(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000069,
            .linux => 54,
        };
    }

    pub fn x64SyscallBind(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x2000068,
            .linux => 49,
        };
    }

    pub fn x64SyscallListen(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x200006A,
            .linux => 50,
        };
    }

    pub fn x64SyscallAccept(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x200001E,
            .linux => 43,
        };
    }

    pub fn solSocket(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0xFFFF,
            .linux => 1,
        };
    }

    pub fn soReuseAddr(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 4,
            .linux => 2,
        };
    }

    /// Low 16 bits of `struct sockaddr_in` (AF_INET=2; macOS includes sin_len=16 in byte 0).
    pub fn sockaddrInHeader(self: NativeTarget) i64 {
        return switch (self.os) {
            .macos => 0x0210, // sin_len=16, sin_family=AF_INET(2)
            .linux => 0x0002, // sin_family=AF_INET(2)
        };
    }
};

test "NativeTarget parses Linux and macOS cross-compilation triples" {
    const testing = std.testing;

    const lx = NativeTarget.parse("x86_64-linux").?;
    try testing.expectEqual(NativeArch.x86_64, lx.arch);
    try testing.expectEqual(NativeOs.linux, lx.os);
    try testing.expectEqual(NativeAbi.gnu, lx.abi);
    try testing.expectEqual(@as(i64, 60), lx.x64SyscallExit());
    try testing.expectEqual(@as(i64, 1), lx.x64SyscallWrite());

    const lxm = NativeTarget.parse("x86_64-unknown-linux-musl").?;
    try testing.expectEqual(NativeArch.x86_64, lxm.arch);
    try testing.expectEqual(NativeOs.linux, lxm.os);
    try testing.expectEqual(NativeAbi.musl, lxm.abi);

    const la = NativeTarget.parse("aarch64-linux-gnu").?;
    try testing.expectEqual(NativeArch.aarch64, la.arch);
    try testing.expectEqual(NativeOs.linux, la.os);

    const mx = NativeTarget.parse("x86_64-apple-darwin").?;
    try testing.expectEqual(NativeArch.x86_64, mx.arch);
    try testing.expectEqual(NativeOs.macos, mx.os);
    try testing.expectEqual(@as(i64, 0x2000001), mx.x64SyscallExit());

    const ma = NativeTarget.parse("arm64-macos").?;
    try testing.expectEqual(NativeArch.aarch64, ma.arch);
    try testing.expectEqual(NativeOs.macos, ma.os);

    try testing.expect(NativeTarget.parse("browser") == null);
    try testing.expect(NativeTarget.parse("bun") == null);
    try testing.expect(NativeTarget.parse("x86_64-freestanding") == null);
    try testing.expect(NativeTarget.parse("bogus-target") == null);
}
