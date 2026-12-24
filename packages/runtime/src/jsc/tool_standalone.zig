//! Writes `home build --compile` / `Bun.build({ compile })` executables: a copy
//! of a Home executable followed by the program payload and a fixed trailer.
const std = @import("std");
const builtin = @import("builtin");

const g_io = std.Io.Threaded.global_single_threaded.io();

pub const TRAILER_MAGIC = "HOMESTA1";
pub const TRAILER_SIZE: usize = 24; // payload_len(u64) + flags(u64) + magic(8)
pub const FLAG_BYTECODE: u64 = 1;
pub const FLAG_PREEMITTED: u64 = 2;

pub const BYTECODE_MAGIC = "HOMEBC01";
pub const BYTECODE_HEADER_SIZE: usize = 52; // magic(8) + version(u32) + sha256(32) + code_len(u64)

/// Wraps already emitted JavaScript in a checksummed `HOMEBC01` section.
pub fn bytecodeSection(allocator: std.mem.Allocator, emitted: []const u8) ![]u8 {
    const section = try allocator.alloc(u8, BYTECODE_HEADER_SIZE + emitted.len);
    @memcpy(section[0..8], BYTECODE_MAGIC);
    std.mem.writeInt(u32, section[8..12], 1, .little);
    std.crypto.hash.sha2.Sha256.hash(emitted, section[12..44], .{});
    std.mem.writeInt(u64, section[44..52], @intCast(emitted.len), .little);
    @memcpy(section[BYTECODE_HEADER_SIZE..], emitted);
    return section;
}

/// Whether a `--target` names the running platform; other platforms need a
/// Home executable built for them.
pub fn isHostCompileTargetSupported(target_str: []const u8) bool {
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

/// Length of the plain executable in `file`, without a payload appended by an
/// earlier `--compile`.
fn executableLength(file: *std.Io.File) !u64 {
    const total = try file.length(g_io);
    if (total < TRAILER_SIZE) return total;
    var trailer: [TRAILER_SIZE]u8 = undefined;
    if (try file.readPositionalAll(g_io, &trailer, total - TRAILER_SIZE) != TRAILER_SIZE) return total;
    if (!std.mem.eql(u8, trailer[16..24], TRAILER_MAGIC)) return total;
    const payload_len = std.mem.readInt(u64, trailer[0..8], .little);
    if (payload_len > total - TRAILER_SIZE) return total;
    return total - TRAILER_SIZE - payload_len;
}

/// `executable` is the Home executable to copy; null uses the running one.
pub fn write(out_path: []const u8, payload: []const u8, flags: u64, executable: ?[]const u8) !void {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const source_path = executable orelse exe_buf[0..try std.process.executablePath(g_io, &exe_buf)];
    var source = try std.Io.Dir.cwd().openFile(g_io, source_path, .{});
    defer source.close(g_io);
    const source_len = try executableLength(&source);

    if (std.fs.path.dirname(out_path)) |parent| {
        if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(g_io, parent);
    }
    var destination = try std.Io.Dir.cwd().createFile(g_io, out_path, .{});
    defer destination.close(g_io);

    var buffer: [65536]u8 = undefined;
    var offset: u64 = 0;
    while (offset < source_len) {
        const want: usize = @intCast(@min(@as(u64, buffer.len), source_len - offset));
        const read = try source.readPositionalAll(g_io, buffer[0..want], offset);
        if (read == 0) return error.UnexpectedEndOfFile;
        try destination.writeStreamingAll(g_io, buffer[0..read]);
        offset += read;
    }

    try destination.writeStreamingAll(g_io, payload);
    var trailer: [TRAILER_SIZE]u8 = undefined;
    std.mem.writeInt(u64, trailer[0..8], @intCast(payload.len), .little);
    std.mem.writeInt(u64, trailer[8..16], flags, .little);
    @memcpy(trailer[16..24], TRAILER_MAGIC);
    try destination.writeStreamingAll(g_io, &trailer);

    if (builtin.os.tag != .windows) {
        try std.Io.Dir.cwd().setFilePermissions(g_io, out_path, std.Io.File.Permissions.fromMode(0o755), .{});
    }
}
