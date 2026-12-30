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

pub fn resolve(allocator: Allocator, paths: []const []const u8) Allocator.Error![]u8 {
    return normalize(try std.fs.path.resolve(allocator, paths));
}

/// `cwd` must be absolute. It decides the drive of rooted names on Windows.
pub fn relative(allocator: Allocator, cwd: []const u8, from: []const u8, to: []const u8) ![]u8 {
    const native = if (comptime @hasDecl(std.fs.path, "relativeAlloc")) std.fs.path.relativeAlloc else std.fs.path.relative;
    return normalize(try native(allocator, cwd, null, from, to));
}

test "compiler file names use forward slashes on every host" {
    const t = std.testing;
    const joined = try join(t.allocator, &.{ "/libs", "lib.d.ts" });
    defer t.allocator.free(joined);
    try t.expectEqualStrings("/libs/lib.d.ts", joined);

    const resolved = try resolve(t.allocator, &.{ "/project/src", "../types/./index.d.ts" });
    defer t.allocator.free(resolved);
    try t.expectEqualStrings("/project/types/index.d.ts", resolved);

    const between = try relative(t.allocator, "/", "/project/src", "/project/types/index.d.ts");
    defer t.allocator.free(between);
    try t.expectEqualStrings("../types/index.d.ts", between);
}

test "a backslash stays part of the name where it is not a separator" {
    if (comptime std.fs.path.sep != '/') return error.SkipZigTest;
    const t = std.testing;
    const joined = try join(t.allocator, &.{ "/project", "a\\b.ts" });
    defer t.allocator.free(joined);
    try t.expectEqualStrings("/project/a\\b.ts", joined);
}
