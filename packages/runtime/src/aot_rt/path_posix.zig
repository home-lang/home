//! Node's `path.posix` for the AOT runtime, used by programs built for every
//! system but Windows.
//!
//! Like `path_win32.zig`, this follows `lib/path.js` of Node including the
//! results that look odd, and takes the current directory from `host`:
//!
//!   cwd(allocator) ?[]const u8             the current directory
//!
//! Results may point into the arguments, and temporary memory is not freed:
//! pass an arena.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

const path_parts = @import("path_parts.zig");
const parts_of = path_parts.Parts(.posix);

pub const Parsed = path_parts.Parsed;
pub const format = parts_of.format;

pub fn normalize(a: Allocator, path: []const u8) Error![]const u8 {
    if (path.len == 0) return ".";
    const is_abs = isAbsolute(path);
    const ends_in_slash = path[path.len - 1] == '/';
    const parts = try parts_of.normalize(a, path, !is_abs);
    if (parts.len == 0) return if (is_abs) "/" else if (ends_in_slash) "./" else ".";
    return std.mem.concat(a, u8, &.{ if (is_abs) "/" else "", parts, if (ends_in_slash) "/" else "" });
}

pub fn join(a: Allocator, args: []const []const u8) Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.len > 0) try parts.append(a, arg);
    }
    return normalize(a, try std.mem.join(a, "/", parts.items));
}

pub fn isAbsolute(path: []const u8) bool {
    return path.len > 0 and path[0] == '/';
}

pub fn resolve(a: Allocator, host: anytype, args: []const []const u8) Error![]const u8 {
    // The last absolute argument and all after it.
    var first = args.len;
    var is_abs = false;
    while (first > 0 and !is_abs) {
        first -= 1;
        is_abs = isAbsolute(args[first]);
    }
    var path = try std.mem.join(a, "/", args[first..]);
    if (!is_abs) {
        const cwd: []const u8 = host.cwd(a) orelse "/";
        is_abs = isAbsolute(cwd);
        path = try std.mem.concat(a, u8, &.{ cwd, "/", path });
    }
    const parts = try parts_of.normalize(a, path, !is_abs);
    if (is_abs) return std.mem.concat(a, u8, &.{ "/", parts });
    return if (parts.len == 0) "." else parts;
}

pub fn relative(a: Allocator, host: anytype, from_arg: []const u8, to_arg: []const u8) Error![]const u8 {
    const from = try resolve(a, host, &.{from_arg});
    const to = try resolve(a, host, &.{to_arg});
    var from_parts = std.mem.tokenizeScalar(u8, from, '/');
    var to_parts = std.mem.tokenizeScalar(u8, to, '/');
    while (from_parts.peek()) |part| {
        if (!std.mem.eql(u8, part, to_parts.peek() orelse break)) break;
        _ = from_parts.next();
        _ = to_parts.next();
    }
    var out: std.ArrayList([]const u8) = .empty;
    while (from_parts.next()) |_| try out.append(a, "..");
    while (to_parts.next()) |part| try out.append(a, part);
    return std.mem.join(a, "/", out.items);
}

pub fn dirname(path: []const u8) []const u8 {
    const is_abs = isAbsolute(path);
    var in_part = false;
    var i = path.len;
    while (i > 1) {
        i -= 1;
        if (path[i] != '/') {
            in_part = true;
        } else if (in_part) {
            // Node keeps both slashes of `//a`.
            return if (is_abs and i == 1) "//" else path[0..i];
        }
    }
    return if (is_abs) "/" else ".";
}

pub fn basename(path: []const u8, suffix: []const u8) []const u8 {
    return parts_of.basename(path, 0, suffix);
}

pub fn extname(path: []const u8) []const u8 {
    const last = parts_of.last(path, 0);
    return path[last.dot..last.end];
}

pub fn parse(path: []const u8) Parsed {
    const root_end: usize = if (isAbsolute(path)) 1 else 0;
    const root = path[0..root_end];
    var last = parts_of.last(path, root_end);
    // Node takes the second dot of `/..` for the start of an extension.
    if (root_end == 1 and last.start == 1 and std.mem.eql(u8, path[1..last.end], "..")) last.dot = 2;
    return .{
        .root = root,
        .dir = if (last.start > root_end) path[0 .. last.start - 1] else root,
        .base = path[last.start..last.end],
        .ext = path[last.dot..last.end],
        .name = path[last.start..last.dot],
    };
}

// ---- Tests ----

/// The machine `scripts/gen-path-cases.mjs` describes to Node.
const TestHost = struct {
    fn cwd(_: TestHost, _: Allocator) ?[]const u8 {
        return "/work/dir";
    }
};

test "path.posix gives what Node gives" {
    try path_parts.expectCases(@This(), TestHost{}, @embedFile("path_posix_cases.json"));
}
