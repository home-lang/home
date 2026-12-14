//! Home GitHub Releases target URL construction and fail-closed SHA-256 verification (#792).
//!
//! Shared by `CompileTarget.zig` and standalone unit tests so cross-compilation
//! (`home build --compile --target=...`) always fetches Home's own versioned
//! runtime templates from GitHub Releases and refuses to embed any artifact whose
//! SHA-256 digest does not match its `.sha256` sidecar.

const std = @import("std");

pub const default_release_base_url = "https://github.com/home-lang/home/releases/download";

pub const TargetOs = enum {
    linux,
    darwin,
    windows,
    freebsd,

    pub fn releaseSlug(self: TargetOs) []const u8 {
        return switch (self) {
            .linux => "linux",
            .darwin => "darwin",
            .windows => "windows",
            .freebsd => "freebsd",
        };
    }

    pub fn archiveExt(self: TargetOs) []const u8 {
        return switch (self) {
            .windows => ".zip",
            else => ".tar.gz",
        };
    }

    pub fn binaryFilename(self: TargetOs) []const u8 {
        return switch (self) {
            .windows => "home.exe",
            else => "home",
        };
    }

    pub fn formatAotRuntimeArchive(buf: []u8, self: TargetOs, arch: TargetArch) error{BufferTooSmall}![]const u8 {
        return std.fmt.bufPrint(buf, "libhome-aot-rt-{s}-{s}.tar.gz", .{ self.releaseSlug(), arch.releaseSlug() }) catch return error.BufferTooSmall;
    }
};

pub const TargetArch = enum {
    x64,
    arm64,

    pub fn releaseSlug(self: TargetArch) []const u8 {
        return switch (self) {
            .x64 => "x64",
            .arm64 => "arm64",
        };
    }
};

pub const VerifyError = error{
    InvalidChecksumFormat,
    ChecksumMismatch,
};

/// Build the Home GitHub Release archive URL for a cross-compilation target:
/// `https://github.com/home-lang/home/releases/download/v<M>.<m>.<p>/home-<os>-<arch>.(tar.gz|zip)`
pub fn formatReleaseUrl(
    buf: []u8,
    base_url: []const u8,
    os: TargetOs,
    arch: TargetArch,
    major: u32,
    minor: u32,
    patch: u32,
) error{BufferTooSmall}![]const u8 {
    const trimmed_base = std.mem.trimEnd(u8, base_url, "/");
    return std.fmt.bufPrint(
        buf,
        "{s}/v{d}.{d}.{d}/home-{s}-{s}{s}",
        .{ trimmed_base, major, minor, patch, os.releaseSlug(), arch.releaseSlug(), os.archiveExt() },
    ) catch return error.BufferTooSmall;
}

/// Build the `.sha256` sidecar URL corresponding to a Home release artifact URL.
pub fn formatChecksumUrl(buf: []u8, artifact_url: []const u8) error{BufferTooSmall}![]const u8 {
    return std.fmt.bufPrint(buf, "{s}.sha256", .{artifact_url}) catch return error.BufferTooSmall;
}

/// Parse a standard GNU/BSD sha256 sidecar line (`<64-hex-chars>  <filename>` or bare `<64-hex-chars>`).
pub fn parseSha256Hex(raw_text: []const u8) VerifyError![64]u8 {
    const trimmed = std.mem.trim(u8, raw_text, " \t\r\n");
    if (trimmed.len < 64) return error.InvalidChecksumFormat;
    if (trimmed.len > 64 and trimmed[64] != ' ' and trimmed[64] != '\t') {
        return error.InvalidChecksumFormat;
    }
    var out: [64]u8 = undefined;
    for (trimmed[0..64], 0..) |c, i| {
        if (c >= '0' and c <= '9') {
            out[i] = c;
        } else if (c >= 'a' and c <= 'f') {
            out[i] = c;
        } else if (c >= 'A' and c <= 'F') {
            out[i] = c - 'A' + 'a';
        } else {
            return error.InvalidChecksumFormat;
        }
    }
    return out;
}

/// Compute lowercase hex SHA-256 digest of `bytes`.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

/// Verify `bytes` against an expected SHA-256 sidecar text or hex digest.
/// Fails closed with `error.ChecksumMismatch` on any mismatch.
pub fn verifySha256Bytes(bytes: []const u8, expected_checksum_text: []const u8) VerifyError![64]u8 {
    const expected = try parseSha256Hex(expected_checksum_text);
    const actual = sha256Hex(bytes);
    if (!std.mem.eql(u8, &actual, &expected)) {
        return error.ChecksumMismatch;
    }
    return actual;
}

// ============================================================================
// Unit Tests (#792)
// ============================================================================

test "compile_target #792: release URLs point to Home GitHub Releases, never Bun npm registry" {
    const testing = std.testing;
    const cases = [_]struct { os: TargetOs, arch: TargetArch, expected_suffix: []const u8 }{
        .{ .os = .linux, .arch = .x64, .expected_suffix = "/v0.1.0/home-linux-x64.tar.gz" },
        .{ .os = .linux, .arch = .arm64, .expected_suffix = "/v0.1.0/home-linux-arm64.tar.gz" },
        .{ .os = .darwin, .arch = .arm64, .expected_suffix = "/v0.1.0/home-darwin-arm64.tar.gz" },
        .{ .os = .darwin, .arch = .x64, .expected_suffix = "/v0.1.0/home-darwin-x64.tar.gz" },
        .{ .os = .windows, .arch = .x64, .expected_suffix = "/v0.1.0/home-windows-x64.zip" },
        .{ .os = .windows, .arch = .arm64, .expected_suffix = "/v0.1.0/home-windows-arm64.zip" },
    };

    var url_buf: [512]u8 = undefined;
    var sha_buf: [512]u8 = undefined;
    for (cases) |c| {
        const url = try formatReleaseUrl(&url_buf, default_release_base_url, c.os, c.arch, 0, 1, 0);
        try testing.expect(std.mem.startsWith(u8, url, "https://github.com/home-lang/home/releases/download/"));
        try testing.expect(std.mem.endsWith(u8, url, c.expected_suffix));
        try testing.expect(std.mem.indexOf(u8, url, "registry.npmjs.org") == null);
        try testing.expect(std.mem.indexOf(u8, url, "@oven/bun") == null);

        const sha_url = try formatChecksumUrl(&sha_buf, url);
        try testing.expect(std.mem.endsWith(u8, sha_url, ".sha256"));
        try testing.expect(std.mem.startsWith(u8, sha_url, url));
    }
}

test "compile_target #792: SHA-256 verification succeeds on valid artifact and fails closed on mismatch" {
    const testing = std.testing;
    const payload = "home-runtime-template-binary-bytes-v0.1.0";
    const digest = sha256Hex(payload);

    var sidecar_buf: [128]u8 = undefined;
    const sidecar = try std.fmt.bufPrint(&sidecar_buf, "{s}  home-linux-x64.tar.gz\n", .{&digest});
    const verified = try verifySha256Bytes(payload, sidecar);
    try testing.expectEqualStrings(&digest, &verified);

    // Uppercase hex sidecar also verifies cleanly.
    var upper_buf: [64]u8 = undefined;
    for (digest, 0..) |ch, i| upper_buf[i] = std.ascii.toUpper(ch);
    const verified_upper = try verifySha256Bytes(payload, &upper_buf);
    try testing.expectEqualStrings(&digest, &verified_upper);

    // Tampered payload MUST fail closed with ChecksumMismatch.
    try testing.expectError(error.ChecksumMismatch, verifySha256Bytes("tampered-bytes", sidecar));

    // Corrupt checksum file MUST fail closed with InvalidChecksumFormat.
    try testing.expectError(error.InvalidChecksumFormat, verifySha256Bytes(payload, "not-a-sha256"));
}
