//! Sound 256-bit framed cache keys and external LRU cache pruning (RFC 0003 / INVARIANTS.md).
//!
//! Enforces every cache-key soundness invariant:
//! - Full 256-bit BLAKE3 digests (never truncated).
//! - Explicit domain separation (`home.<domain>.v<N>`).
//! - Length-framed byte/string fields (no raw concatenation ambiguity).
//! - Explicit variant tags for optionals (`0` = absent, `1` = present — never silent omission).
//! - External default cache root (`~/.cache/home` or `$XDG_CACHE_HOME/home`, overridden by `HOME_CACHE_DIR`).
//! - LRU pruning (`home cache prune [--max-gb N] [--dry-run]`, default 10 GiB target -> 85%).

const std = @import("std");
const Io = std.Io;

pub const ContentDigest = [32]u8;

pub const CacheKeyBuilder = struct {
    hasher: std.crypto.hash.Blake3,

    /// Start a domain-separated 256-bit key (`domain` e.g. `"home.ir.v1"`).
    pub fn init(domain: []const u8) CacheKeyBuilder {
        var h = std.crypto.hash.Blake3.init(.{});
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, domain.len, .little);
        h.update("HOME_KEY_V1\x00");
        h.update(&len_buf);
        h.update(domain);
        return .{ .hasher = h };
    }

    pub fn addTag(self: *CacheKeyBuilder, tag: u8) void {
        self.hasher.update(&[_]u8{tag});
    }

    pub fn addBool(self: *CacheKeyBuilder, v: bool) void {
        self.addTag(if (v) 1 else 0);
    }

    pub fn addU64(self: *CacheKeyBuilder, v: u64) void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .little);
        self.hasher.update(&buf);
    }

    /// Length-framed byte slice (prevents `"ab" + "c"` colliding with `"a" + "bc"`).
    pub fn addBytes(self: *CacheKeyBuilder, bytes: []const u8) void {
        self.addU64(bytes.len);
        self.hasher.update(bytes);
    }

    /// Variant-tagged optional bytes (always hashes `0` for null or `1` + framed bytes).
    pub fn addOptionalBytes(self: *CacheKeyBuilder, opt: ?[]const u8) void {
        if (opt) |b| {
            self.addTag(1);
            self.addBytes(b);
        } else {
            self.addTag(0);
        }
    }

    /// Incorporates an upstream 256-bit digest, rejecting the zero-digest sentinel.
    pub fn addDigest(self: *CacheKeyBuilder, digest: ContentDigest) error{ZeroDigestSentinel}!void {
        const zero: ContentDigest = @splat(0);
        if (std.mem.eql(u8, &digest, &zero)) return error.ZeroDigestSentinel;
        self.hasher.update(&digest);
    }

    pub fn finish(self: *CacheKeyBuilder) ContentDigest {
        var out: ContentDigest = undefined;
        self.hasher.final(&out);
        return out;
    }

    pub fn formatHex(digest: ContentDigest) [64]u8 {
        return std.fmt.bytesToHex(digest, .lower);
    }
};

/// Resolve the external Home cache directory:
/// `HOME_CACHE_DIR` > `$XDG_CACHE_HOME/home` > `$HOME/.cache/home` > `.home-cache`.
pub fn resolveCacheRootAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("HOME_CACHE_DIR")) |raw| {
        const s = std.mem.span(raw);
        if (s.len > 0) return allocator.dupe(u8, s);
    }
    if (std.c.getenv("XDG_CACHE_HOME")) |raw| {
        const s = std.mem.span(raw);
        if (s.len > 0) return std.fs.path.join(allocator, &.{ s, "home" });
    }
    if (std.c.getenv("HOME")) |raw| {
        const s = std.mem.span(raw);
        if (s.len > 0) return std.fs.path.join(allocator, &.{ s, ".cache", "home" });
    }
    return allocator.dupe(u8, ".home-cache");
}

pub const PruneStats = struct {
    total_bytes_before: u64 = 0,
    bytes_reclaimed: u64 = 0,
    files_scanned: usize = 0,
    files_removed: usize = 0,
};

const CacheFileEntry = struct {
    path: []u8,
    size: u64,
    mtime_ns: i96,
};

fn collectCacheFiles(
    allocator: std.mem.Allocator,
    io: Io,
    dir_path: []const u8,
    out: *std.ArrayList(CacheFileEntry),
) !void {
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        if (entry.kind == .directory) {
            defer allocator.free(child);
            try collectCacheFiles(allocator, io, child, out);
        } else if (entry.kind == .file) {
            const st = Io.Dir.cwd().statFile(io, child, .{}) catch {
                allocator.free(child);
                continue;
            };
            try out.append(allocator, .{
                .path = child,
                .size = st.size,
                .mtime_ns = st.mtime.nanoseconds,
            });
        } else {
            allocator.free(child);
        }
    }
}

/// Prune oldest files in `cache_root` until total size is `<= target_bytes`
/// (or removes all eligible files when `max_bytes == 0`).
pub fn pruneCacheDir(
    allocator: std.mem.Allocator,
    io: Io,
    cache_root: []const u8,
    max_bytes: u64,
    dry_run: bool,
) !PruneStats {
    var files = std.ArrayList(CacheFileEntry).empty;
    defer {
        for (files.items) |f| allocator.free(f.path);
        files.deinit(allocator);
    }
    try collectCacheFiles(allocator, io, cache_root, &files);

    var stats = PruneStats{ .files_scanned = files.items.len };
    for (files.items) |f| stats.total_bytes_before += f.size;

    if (max_bytes > 0 and stats.total_bytes_before <= max_bytes) return stats;

    // Trim to 85% of `max_bytes` once exceeded (matching Blood's cache hysteresis).
    const target_bytes: u64 = if (max_bytes == 0) 0 else (max_bytes * 85) / 100;

    std.mem.sort(CacheFileEntry, files.items, {}, struct {
        fn lessThan(_: void, a: CacheFileEntry, b: CacheFileEntry) bool {
            return a.mtime_ns < b.mtime_ns;
        }
    }.lessThan);

    var current = stats.total_bytes_before;
    for (files.items) |f| {
        if (current <= target_bytes) break;
        if (!dry_run) {
            Io.Dir.cwd().deleteFile(io, f.path) catch continue;
        }
        current -|= f.size;
        stats.bytes_reclaimed += f.size;
        stats.files_removed += 1;
    }
    return stats;
}

test "CacheKeyBuilder: length framing and optional tagging prevent collisions" {
    var k1 = CacheKeyBuilder.init("home.ir.v1");
    k1.addBytes("ab");
    k1.addBytes("c");
    const d1 = k1.finish();

    var k2 = CacheKeyBuilder.init("home.ir.v1");
    k2.addBytes("a");
    k2.addBytes("bc");
    const d2 = k2.finish();
    try std.testing.expect(!std.mem.eql(u8, &d1, &d2));

    // Optional null vs empty string must produce distinct digests.
    var k3 = CacheKeyBuilder.init("home.ir.v1");
    k3.addOptionalBytes(null);
    const d3 = k3.finish();

    var k4 = CacheKeyBuilder.init("home.ir.v1");
    k4.addOptionalBytes("");
    const d4 = k4.finish();
    try std.testing.expect(!std.mem.eql(u8, &d3, &d4));

    // Zero digest sentinel must be rejected.
    var k5 = CacheKeyBuilder.init("home.ir.v1");
    const zero_digest: ContentDigest = @splat(0);
    try std.testing.expectError(error.ZeroDigestSentinel, k5.addDigest(zero_digest));
    try k5.addDigest(d1);
}
