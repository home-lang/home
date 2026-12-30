//! Pre-execution TypeScript checking config & content-hash graph cache (#785).
//!
//! Shared between `home run --check` and `home-tool run --check`:
//! - Resolves opt-in checking from CLI flags (`--check`, `--no-check`,
//!   `--sound`, `--home-sound`, `--no-sound`, `--no-check-cache`),
//!   environment (`HOME_RUN_CHECK`, `HOME_RUN_SOUND`,
//!   `HOME_RUN_CHECK_CACHE_DIR`), and project config (`bunfig.toml` /
//!   `home.toml` `[run]` table).
//! - Persists clean type-check results keyed by the entry path, nearest
//!   `tsconfig.json`, and option fingerprint, recording the SHA-256 hash of
//!   every file in the checked module graph. Repeated runs over unchanged
//!   files verify the hashes and return immediately without invoking the
//!   parser, binder, or type checker.

const std = @import("std");
const slash_path = @import("ts_resolver").slash_path;

pub const CliOverrides = struct {
    check: ?bool = null,
    sound: ?bool = null,
    no_cache: bool = false,
};

pub const EffectiveSettings = struct {
    check: bool = false,
    sound: ?bool = null,
    no_cache: bool = false,
};

pub const TomlRunConfig = struct {
    check: ?bool = null,
    sound: ?bool = null,
};

pub const GraphFileDigest = struct {
    path: []const u8,
    sha256_hex: [64]u8,
};

const manifest_header = "HMRC1";

pub fn isTypeScriptPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".tsx") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn parseEnvBool(environ: ?*const std.process.Environ.Map, name: []const u8) ?bool {
    const map = environ orelse return null;
    const raw = map.get(name) orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(trimmed, "1") or
        std.ascii.eqlIgnoreCase(trimmed, "true") or
        std.ascii.eqlIgnoreCase(trimmed, "yes") or
        std.ascii.eqlIgnoreCase(trimmed, "on"))
    {
        return true;
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "0") or
        std.ascii.eqlIgnoreCase(trimmed, "false") or
        std.ascii.eqlIgnoreCase(trimmed, "no") or
        std.ascii.eqlIgnoreCase(trimmed, "off"))
    {
        return false;
    }
    return null;
}

/// Parse `[run]` keys (`check`, `typecheck`, `sound`) from `bunfig.toml` or
/// `home.toml`. Ignores comments, blank lines, and unrelated sections.
pub fn parseTomlRunConfig(source: []const u8) TomlRunConfig {
    var cfg: TomlRunConfig = .{};
    var in_run_section = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line_no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        // Strip inline `#` comments outside quotes.
        var comment_end = line_no_cr.len;
        var in_quotes: u8 = 0;
        for (line_no_cr, 0..) |ch, idx| {
            if (in_quotes == 0) {
                if (ch == '"' or ch == '\'') {
                    in_quotes = ch;
                } else if (ch == '#') {
                    comment_end = idx;
                    break;
                }
            } else if (ch == in_quotes) {
                in_quotes = 0;
            }
        }
        const trimmed = std.mem.trim(u8, line_no_cr[0..comment_end], " \t");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '[') {
            const close = std.mem.indexOfScalar(u8, trimmed, ']') orelse continue;
            const section = std.mem.trim(u8, trimmed[1..close], " \t");
            in_run_section = std.mem.eql(u8, section, "run");
            continue;
        }
        if (!in_run_section) continue;
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..eq], " \t");
        const val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        const parsed_bool: ?bool = if (std.mem.eql(u8, val, "true"))
            true
        else if (std.mem.eql(u8, val, "false"))
            false
        else
            null;
        if (parsed_bool) |b| {
            if (std.mem.eql(u8, key, "check") or std.mem.eql(u8, key, "typecheck")) {
                cfg.check = b;
            } else if (std.mem.eql(u8, key, "sound")) {
                cfg.sound = b;
            }
        }
    }
    return cfg;
}

fn readFileLimited(gpa: std.mem.Allocator, io: std.Io, path: []const u8, max_bytes: usize) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > max_bytes) return error.FileTooBig;
    const size: usize = @intCast(stat.size);
    const buf = try gpa.alloc(u8, size);
    errdefer gpa.free(buf);
    var read_total: usize = 0;
    while (read_total < size) {
        const n = try file.readPositionalAll(io, buf[read_total..], read_total);
        if (n == 0) break;
        read_total += n;
    }
    if (read_total < size) {
        return try gpa.realloc(buf, read_total);
    }
    return buf;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

/// Walk up from `start_dir` to find the nearest `bunfig.toml` or `home.toml`
/// containing `[run]` settings (`home.toml` overrides `bunfig.toml` in the
/// same directory).
pub fn discoverTomlRunConfig(gpa: std.mem.Allocator, io: std.Io, start_dir: []const u8) TomlRunConfig {
    var dir = gpa.dupe(u8, start_dir) catch return .{};
    defer gpa.free(dir);
    var merged: TomlRunConfig = .{};
    while (true) {
        var dir_cfg: TomlRunConfig = .{};
        for ([_][]const u8{ "bunfig.toml", "home.toml" }) |name| {
            const candidate = slash_path.join(gpa, &.{ dir, name }) catch continue;
            defer gpa.free(candidate);
            const bytes = readFileLimited(gpa, io, candidate, 1024 * 1024) catch continue;
            defer gpa.free(bytes);
            const parsed = parseTomlRunConfig(bytes);
            if (parsed.check) |v| dir_cfg.check = v;
            if (parsed.sound) |v| dir_cfg.sound = v;
        }
        // Nearest directory wins per key, but keep walking upward if a closer
        // home.toml/bunfig.toml did not specify [run] keys.
        if (merged.check == null) merged.check = dir_cfg.check;
        if (merged.sound == null) merged.sound = dir_cfg.sound;
        if (merged.check != null and merged.sound != null) return merged;
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        const next = gpa.dupe(u8, parent) catch break;
        gpa.free(dir);
        dir = next;
    }
    return merged;
}

/// Walk up from `start_dir` to locate the nearest `tsconfig.json`.
pub fn findNearestTsConfig(gpa: std.mem.Allocator, io: std.Io, start_dir: []const u8) !?[]u8 {
    var dir = try gpa.dupe(u8, start_dir);
    defer gpa.free(dir);
    while (true) {
        const candidate = try slash_path.join(gpa, &.{ dir, "tsconfig.json" });
        if (fileExists(io, candidate)) return candidate;
        gpa.free(candidate);
        const parent = std.fs.path.dirname(dir) orelse break;
        if (std.mem.eql(u8, parent, dir)) break;
        const next = try gpa.dupe(u8, parent);
        gpa.free(dir);
        dir = next;
    }
    return null;
}

/// Resolve effective check settings with precedence:
/// CLI flags > environment (`HOME_RUN_CHECK`/`HOME_RUN_SOUND`) > `home.toml`/`bunfig.toml` `[run]`.
pub fn resolveSettings(
    gpa: std.mem.Allocator,
    io: std.Io,
    entry_abs_path: []const u8,
    cli: CliOverrides,
    environ: ?*const std.process.Environ.Map,
) EffectiveSettings {
    const start_dir = std.fs.path.dirname(entry_abs_path) orelse ".";
    const config = discoverTomlRunConfig(gpa, io, start_dir);
    const env_check = parseEnvBool(environ, "HOME_RUN_CHECK");
    const env_sound = parseEnvBool(environ, "HOME_RUN_SOUND");
    return .{
        .check = cli.check orelse env_check orelse config.check orelse false,
        .sound = cli.sound orelse env_sound orelse config.sound,
        .no_cache = cli.no_cache,
    };
}

pub fn resolveCacheDir(
    gpa: std.mem.Allocator,
    explicit_dir: ?[]const u8,
    environ: ?*const std.process.Environ.Map,
) ![]u8 {
    if (explicit_dir) |d| {
        if (d.len > 0) return gpa.dupe(u8, d);
    }
    if (environ) |map| {
        if (map.get("HOME_RUN_CHECK_CACHE_DIR")) |dir| {
            if (dir.len > 0) return gpa.dupe(u8, dir);
        }
        if (map.get("XDG_CACHE_HOME")) |xdg| {
            if (xdg.len > 0) return slash_path.join(gpa, &.{ xdg, "home", "run-check" });
        }
        if (map.get("HOME")) |home| {
            if (home.len > 0) return slash_path.join(gpa, &.{ home, ".cache", "home", "run-check" });
        }
        if (map.get("TMPDIR")) |tmp| {
            if (tmp.len > 0) return slash_path.join(gpa, &.{ tmp, "home-run-check" });
        }
    }
    return gpa.dupe(u8, "/tmp/home-run-check");
}

fn updateLenPrefixed(hasher: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var len_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &len_buf, @intCast(bytes.len), .little);
    hasher.update(&len_buf);
    hasher.update(bytes);
}

const builtin = @import("builtin");

pub fn computeCacheKey(
    entry_abs_path: []const u8,
    tsconfig_path: ?[]const u8,
    sound_override: ?bool,
) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("Home run --check graph cache v2\x00");
    updateLenPrefixed(&h, builtin.zig_version_string);
    updateLenPrefixed(&h, entry_abs_path);
    updateLenPrefixed(&h, tsconfig_path orelse "");
    const sound_tag: []const u8 = if (sound_override) |s| (if (s) "sound=1" else "sound=0") else "sound=auto";
    updateLenPrefixed(&h, sound_tag);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// Hash a tsconfig and any local relative `extends` chain so edits to base
/// configs invalidate cached check manifests.
fn hashTsConfigWithExtends(gpa: std.mem.Allocator, io: std.Io, tsconfig_path: []const u8, initial_bytes: []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = visited.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        visited.deinit(gpa);
    }
    hashTsConfigRecursive(gpa, io, &h, &visited, tsconfig_path, initial_bytes, 0);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn hashTsConfigRecursive(
    gpa: std.mem.Allocator,
    io: std.Io,
    h: *std.crypto.hash.sha2.Sha256,
    visited: *std.StringHashMapUnmanaged(void),
    path: []const u8,
    bytes: []const u8,
    depth: usize,
) void {
    if (depth > 16) return;
    if (visited.contains(path)) return;
    const owned = gpa.dupe(u8, path) catch return;
    visited.put(gpa, owned, {}) catch {
        gpa.free(owned);
        return;
    };
    updateLenPrefixed(h, path);
    updateLenPrefixed(h, bytes);

    // Lightweight scan for `"extends"` string/array values referencing relative files.
    const dir = std.fs.path.dirname(path) orelse ".";
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, idx, "\"extends\"")) |pos| {
        idx = pos + "\"extends\"".len;
        while (idx < bytes.len and (bytes[idx] == ' ' or bytes[idx] == '\t' or bytes[idx] == '\r' or bytes[idx] == '\n')) : (idx += 1) {}
        if (idx >= bytes.len or bytes[idx] != ':') continue;
        idx += 1;
        while (idx < bytes.len and (bytes[idx] == ' ' or bytes[idx] == '\t' or bytes[idx] == '\r' or bytes[idx] == '\n')) : (idx += 1) {}
        if (idx >= bytes.len) break;
        if (bytes[idx] == '"') {
            idx += 1;
            const start = idx;
            while (idx < bytes.len and bytes[idx] != '"') : (idx += 1) {}
            if (idx < bytes.len) {
                hashExtendsTarget(gpa, io, h, visited, dir, bytes[start..idx], depth + 1);
            }
        } else if (bytes[idx] == '[') {
            idx += 1;
            while (idx < bytes.len and bytes[idx] != ']') {
                if (bytes[idx] == '"') {
                    idx += 1;
                    const start = idx;
                    while (idx < bytes.len and bytes[idx] != '"') : (idx += 1) {}
                    if (idx < bytes.len) {
                        hashExtendsTarget(gpa, io, h, visited, dir, bytes[start..idx], depth + 1);
                    }
                }
                idx += 1;
            }
        }
    }
}

fn hashExtendsTarget(
    gpa: std.mem.Allocator,
    io: std.Io,
    h: *std.crypto.hash.sha2.Sha256,
    visited: *std.StringHashMapUnmanaged(void),
    base_dir: []const u8,
    spec: []const u8,
    depth: usize,
) void {
    if (spec.len == 0) return;
    if (!std.mem.startsWith(u8, spec, ".") and !std.fs.path.isAbsolute(spec)) return;
    const candidate = if (std.fs.path.isAbsolute(spec))
        gpa.dupe(u8, spec) catch return
    else
        slash_path.resolve(gpa, &.{ base_dir, spec }) catch return;
    defer gpa.free(candidate);

    if (readFileLimited(gpa, io, candidate, 4 * 1024 * 1024)) |child_bytes| {
        defer gpa.free(child_bytes);
        hashTsConfigRecursive(gpa, io, h, visited, candidate, child_bytes, depth);
        return;
    } else |_| {}

    if (!std.mem.endsWith(u8, candidate, ".json")) {
        const with_json = std.fmt.allocPrint(gpa, "{s}.json", .{candidate}) catch return;
        defer gpa.free(with_json);
        if (readFileLimited(gpa, io, with_json, 4 * 1024 * 1024)) |child_bytes| {
            defer gpa.free(child_bytes);
            hashTsConfigRecursive(gpa, io, h, visited, with_json, child_bytes, depth);
        } else |_| {}
    }
}

pub fn manifestPath(gpa: std.mem.Allocator, cache_dir: []const u8, key_hex: *const [64]u8) ![]u8 {
    const filename = try std.fmt.allocPrint(gpa, "{s}.manifest", .{key_hex[2..]});
    defer gpa.free(filename);
    return slash_path.join(gpa, &.{ cache_dir, key_hex[0..2], filename });
}

/// Returns true iff a cached clean check manifest exists for `key_hex` AND
/// `tsconfig.json` plus every recorded file in the module graph still has the
/// exact same SHA-256 content hash on disk.
pub fn isCacheHit(
    gpa: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    key_hex: *const [64]u8,
    current_tsconfig_path: ?[]const u8,
) bool {
    const mpath = manifestPath(gpa, cache_dir, key_hex) catch return false;
    defer gpa.free(mpath);
    const content = readFileLimited(gpa, io, mpath, 8 * 1024 * 1024) catch return false;
    defer gpa.free(content);

    var lines = std.mem.splitScalar(u8, content, '\n');
    const header = std.mem.trimEnd(u8, lines.next() orelse return false, "\r");
    if (!std.mem.eql(u8, header, manifest_header)) return false;

    var saw_tsconfig = false;
    var verified_files: usize = 0;
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = parts.next() orelse return false;
        const path = parts.next() orelse return false;
        const expected_hex = parts.next() orelse return false;
        if (parts.next() != null) return false;

        if (std.mem.eql(u8, kind, "tsconfig")) {
            saw_tsconfig = true;
            if (std.mem.eql(u8, expected_hex, "none")) {
                if (current_tsconfig_path != null) return false;
            } else {
                const cur = current_tsconfig_path orelse return false;
                if (!std.mem.eql(u8, cur, path)) return false;
                if (expected_hex.len != 64) return false;
                const bytes = readFileLimited(gpa, io, cur, 4 * 1024 * 1024) catch return false;
                defer gpa.free(bytes);
                const actual_hex = hashTsConfigWithExtends(gpa, io, cur, bytes);
                if (!std.mem.eql(u8, &actual_hex, expected_hex)) return false;
            }
        } else if (std.mem.eql(u8, kind, "file")) {
            if (expected_hex.len != 64) return false;
            const bytes = readFileLimited(gpa, io, path, 32 * 1024 * 1024) catch return false;
            defer gpa.free(bytes);
            const actual_hex = sha256Hex(bytes);
            if (!std.mem.eql(u8, &actual_hex, expected_hex)) return false;
            verified_files += 1;
        } else {
            return false;
        }
    }
    return saw_tsconfig and verified_files > 0;
}

pub fn writeManifest(
    gpa: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    key_hex: *const [64]u8,
    tsconfig_path: ?[]const u8,
    tsconfig_bytes: ?[]const u8,
    files: []const GraphFileDigest,
) !void {
    const mpath = try manifestPath(gpa, cache_dir, key_hex);
    defer gpa.free(mpath);
    if (std.fs.path.dirname(mpath)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    try buf.appendSlice(gpa, manifest_header ++ "\n");
    if (tsconfig_path) |tp| {
        const ts_hex = hashTsConfigWithExtends(gpa, io, tp, tsconfig_bytes orelse "");
        try buf.appendSlice(gpa, "tsconfig\t");
        try buf.appendSlice(gpa, tp);
        try buf.append(gpa, '\t');
        try buf.appendSlice(gpa, &ts_hex);
        try buf.append(gpa, '\n');
    } else {
        try buf.appendSlice(gpa, "tsconfig\t\tnone\n");
    }
    for (files) |f| {
        // Paths containing tabs/newlines cannot be safely represented in our TSV manifest.
        if (std.mem.indexOfAny(u8, f.path, "\t\r\n") != null) return;
        try buf.appendSlice(gpa, "file\t");
        try buf.appendSlice(gpa, f.path);
        try buf.append(gpa, '\t');
        try buf.appendSlice(gpa, &f.sha256_hex);
        try buf.append(gpa, '\n');
    }

    // Write to a unique sibling temp file and atomically rename into place
    // so concurrent readers never observe a truncated manifest.
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
    const tmp_path = try std.fmt.allocPrint(gpa, "{s}.{s}.tmp", .{ mpath, suffix });
    defer gpa.free(tmp_path);
    {
        var file = try std.Io.Dir.cwd().createFile(io, tmp_path, .{ .exclusive = true });
        errdefer {
            file.close(io);
            std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        }
        try file.writeStreamingAll(io, buf.items);
        file.close(io);
    }
    std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), mpath, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
        return err;
    };
}

pub fn invalidateManifest(
    gpa: std.mem.Allocator,
    io: std.Io,
    cache_dir: []const u8,
    key_hex: *const [64]u8,
) void {
    const mpath = manifestPath(gpa, cache_dir, key_hex) catch return;
    defer gpa.free(mpath);
    std.Io.Dir.cwd().deleteFile(io, mpath) catch {};
}

test "run_check: parseTomlRunConfig reads [run] check/typecheck/sound and ignores other sections" {
    const sample =
        \\# global comment
        \\[install]
        \\check = false
        \\
        \\[run]
        \\check = true # inline comment
        \\sound = true
        \\
        \\[test]
        \\check = false
        \\sound = false
    ;
    const cfg = parseTomlRunConfig(sample);
    try std.testing.expectEqual(@as(?bool, true), cfg.check);
    try std.testing.expectEqual(@as(?bool, true), cfg.sound);

    const alias_sample =
        \\[run]
        \\typecheck = true
        \\sound = false
    ;
    const alias_cfg = parseTomlRunConfig(alias_sample);
    try std.testing.expectEqual(@as(?bool, true), alias_cfg.check);
    try std.testing.expectEqual(@as(?bool, false), alias_cfg.sound);
}

test "run_check: computeCacheKey distinguishes entry, tsconfig, and sound override" {
    const k1 = computeCacheKey("/proj/a.ts", null, null);
    const k2 = computeCacheKey("/proj/a.ts", null, true);
    const k3 = computeCacheKey("/proj/a.ts", "/proj/tsconfig.json", null);
    const k4 = computeCacheKey("/proj/b.ts", null, null);
    try std.testing.expect(!std.mem.eql(u8, &k1, &k2));
    try std.testing.expect(!std.mem.eql(u8, &k1, &k3));
    try std.testing.expect(!std.mem.eql(u8, &k1, &k4));
}

test "run_check: manifest cache hits on unchanged graph and invalidates on file or tsconfig edits" {
    const gpa = std.testing.allocator;
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_root);

    const cache_dir = try slash_path.join(gpa, &.{ tmp_root, "cache" });
    defer gpa.free(cache_dir);
    const entry_path = try slash_path.join(gpa, &.{ tmp_root, "main.ts" });
    defer gpa.free(entry_path);
    const dep_path = try slash_path.join(gpa, &.{ tmp_root, "dep.ts" });
    defer gpa.free(dep_path);
    const tsconfig_path = try slash_path.join(gpa, &.{ tmp_root, "tsconfig.json" });
    defer gpa.free(tsconfig_path);

    const entry_v1 = "import { x } from './dep';\nexport const y: number = x;\n";
    const dep_v1 = "export const x: number = 1;\n";
    const tsconfig_v1 = "{ \"compilerOptions\": { \"strict\": true } }\n";

    {
        var f = try std.Io.Dir.cwd().createFile(io, entry_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, entry_v1);
    }
    {
        var f = try std.Io.Dir.cwd().createFile(io, dep_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, dep_v1);
    }
    {
        var f = try std.Io.Dir.cwd().createFile(io, tsconfig_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, tsconfig_v1);
    }

    const key = computeCacheKey(entry_path, tsconfig_path, null);
    try std.testing.expect(!isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));

    const digests = [_]GraphFileDigest{
        .{ .path = entry_path, .sha256_hex = sha256Hex(entry_v1) },
        .{ .path = dep_path, .sha256_hex = sha256Hex(dep_v1) },
    };
    try writeManifest(gpa, io, cache_dir, &key, tsconfig_path, tsconfig_v1, &digests);
    try std.testing.expect(isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));

    // Editing a transitive dependency invalidates the cache hit.
    {
        var f = try std.Io.Dir.cwd().createFile(io, dep_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "export const x: string = 'oops';\n");
    }
    try std.testing.expect(!isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));

    // Restoring dep_v1 restores the hit; editing tsconfig invalidates it.
    {
        var f = try std.Io.Dir.cwd().createFile(io, dep_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, dep_v1);
    }
    try std.testing.expect(isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));
    {
        var f = try std.Io.Dir.cwd().createFile(io, tsconfig_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "{ \"home\": { \"sound\": true } }\n");
    }
    try std.testing.expect(!isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));

    // Explicit invalidation removes the manifest.
    invalidateManifest(gpa, io, cache_dir, &key);
    {
        var f = try std.Io.Dir.cwd().createFile(io, tsconfig_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, tsconfig_v1);
    }
    try std.testing.expect(!isCacheHit(gpa, io, cache_dir, &key, tsconfig_path));
}
