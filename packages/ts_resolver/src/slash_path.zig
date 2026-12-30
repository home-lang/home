//! Path construction for compiler file names, which use `/` on every host.
//!
//! Like tsc, the compiler identifies files by `/`-separated names: programs,
//! the virtual filesystem, `tsconfig.json` and diagnostics all compare and
//! print them. The native Windows functions of `std.fs.path` accept `/` but
//! return `\`, so a name built with them matches none of the others. Use these
//! wherever the result names a source, a configuration or an output. On other
//! hosts they are exactly the `std.fs.path` functions, where `\` is an ordinary
//! character of a file name.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Replace native separators in place.
pub fn normalize(path: []u8) []u8 {
    if (comptime std.fs.path.sep != '/') std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
    return path;
}

pub fn join(allocator: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
    return normalize(try std.fs.path.join(allocator, paths));
}

/// Like tsc, a name rooted at `/` is complete: it does not gain the current
/// drive on Windows, where the native function would add it.
pub fn resolve(allocator: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
    if (comptime std.fs.path.sep != '/') {
        var root: usize = paths.len;
        for (paths, 0..) |path, index| {
            if (std.fs.path.isAbsolute(path)) root = index;
        }
        if (root != paths.len and isDriveless(paths[root])) {
            const joined = try join(allocator, paths[root..]);
            defer allocator.free(joined);
            return std.fs.path.resolvePosix(allocator, &.{joined});
        }
    }
    return normalize(try std.fs.path.resolve(allocator, paths));
}

/// `cwd` must be absolute. It decides the drive of rooted names on Windows.
pub fn relative(allocator: Allocator, cwd: []const u8, from: []const u8, to: []const u8) ![]u8 {
    if (comptime std.fs.path.sep != '/') {
        if (isDriveless(from) and isDriveless(to)) {
            const from_name = try resolve(allocator, &.{from});
            defer allocator.free(from_name);
            const to_name = try resolve(allocator, &.{to});
            defer allocator.free(to_name);
            return std.fs.path.relativePosix(allocator, "/", from_name, to_name);
        }
    }
    const native = if (comptime @hasDecl(std.fs.path, "relativeAlloc")) std.fs.path.relativeAlloc else std.fs.path.relative;
    return normalize(try native(allocator, cwd, null, from, to));
}

/// Whether `path` starts at `/` without naming a drive or a network share.
fn isDriveless(path: []const u8) bool {
    if (path.len == 0 or !isSeparator(path[0])) return false;
    return path.len == 1 or !isSeparator(path[1]);
}

fn isSeparator(byte: u8) bool {
    return byte == '/' or byte == std.fs.path.sep;
}

test "compiler file names use forward slashes on every host" {
    const t = std.testing;
    const joined = try join(t.allocator, &.{ "/libs", "lib.d.ts" });
    defer t.allocator.free(joined);
    try t.expectEqualStrings("/libs/lib.d.ts", joined);

    const resolved = try resolve(t.allocator, &.{ "/project/src", "../types/./index.d.ts" });
    defer t.allocator.free(resolved);
    try t.expectEqualStrings("/project/types/index.d.ts", resolved);

    const replaced = try resolve(t.allocator, &.{ if (std.fs.path.sep == '/') "/work" else "D:\\work", "/project/./src" });
    defer t.allocator.free(replaced);
    try t.expectEqualStrings("/project/src", replaced);

    const between = try relative(t.allocator, "/", "/project/src", "/project/types/index.d.ts");
    defer t.allocator.free(between);
    try t.expectEqualStrings("../types/index.d.ts", between);
}

test "names on a Windows drive keep it" {
    if (comptime std.fs.path.sep == '/') return error.SkipZigTest;
    const t = std.testing;
    const resolved = try resolve(t.allocator, &.{ "D:\\project\\src", "../types/index.d.ts" });
    defer t.allocator.free(resolved);
    try t.expectEqualStrings("D:/project/types/index.d.ts", resolved);
}

test "a backslash stays part of the name where it is not a separator" {
    if (comptime std.fs.path.sep != '/') return error.SkipZigTest;
    const t = std.testing;
    const joined = try join(t.allocator, &.{ "/project", "a\\b.ts" });
    defer t.allocator.free(joined);
    try t.expectEqualStrings("/project/a\\b.ts", joined);
}
