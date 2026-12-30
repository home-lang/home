//! What `path_posix.zig` and `path_win32.zig` have in common.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

pub const Parsed = struct {
    root: []const u8 = "",
    dir: []const u8 = "",
    base: []const u8 = "",
    ext: []const u8 = "",
    name: []const u8 = "",
};

pub const LastPart = struct {
    start: usize,
    end: usize,
    /// Where the extension starts, which is `end` when there is none.
    dot: usize,
};

pub const Flavor = enum { posix, win32 };

pub fn Parts(comptime flavor: Flavor) type {
    return struct {
        const separator = if (flavor == .win32) "\\" else "/";
        const separators = if (flavor == .win32) "/\\" else "/";

        pub fn isSep(c: u8) bool {
            return c == '/' or (flavor == .win32 and c == '\\');
        }

        /// Drops `.` and empty parts and takes back a part for each `..`.
        pub fn normalize(a: Allocator, path: []const u8, allow_above_root: bool) Error![]const u8 {
            var parts: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitAny(u8, path, separators);
            while (it.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
                if (!std.mem.eql(u8, part, "..")) {
                    try parts.append(a, part);
                } else if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                    _ = parts.pop();
                } else if (allow_above_root) {
                    try parts.append(a, "..");
                }
            }
            return std.mem.join(a, separator, parts.items);
        }

        /// `start` is where the parts start, after a drive.
        pub fn basename(path: []const u8, start: usize, suffix: []const u8) []const u8 {
            const part_at = last(path, start);
            if (suffix.len == 0 or utf16Len(suffix) > utf16Len(path)) return path[part_at.start..part_at.end];
            if (std.mem.eql(u8, suffix, path)) return "";
            const part = path[part_at.start..part_at.end];
            if (part.len > suffix.len and std.mem.endsWith(u8, part, suffix)) return part[0 .. part.len - suffix.len];
            // Node gives up on a part that is shorter than the suffix and ends it, and
            // takes the rest of the path as it is.
            if (part.len < suffix.len and std.mem.endsWith(u8, suffix, part)) return path[part_at.start..];
            return part;
        }

        /// The last part of `path` after `offset`, without separators that end it.
        pub fn last(path: []const u8, offset: usize) LastPart {
            var end = path.len;
            while (end > offset and isSep(path[end - 1])) end -= 1;
            // No part at all.
            if (end == offset) return .{ .start = offset, .end = offset, .dot = offset };
            var start = end;
            while (start > offset and !isSep(path[start - 1])) start -= 1;
            const part = path[start..end];
            const dot = std.mem.lastIndexOfScalar(u8, part, '.') orelse part.len;
            // Neither `.name` nor `..` has an extension.
            if (dot == 0 or std.mem.eql(u8, part, "..")) return .{ .start = start, .end = end, .dot = end };
            return .{ .start = start, .end = end, .dot = start + dot };
        }

        pub fn format(a: Allocator, parts: Parsed) Error![]const u8 {
            const dot = if (parts.ext.len > 0 and parts.ext[0] != '.') "." else "";
            const base = if (parts.base.len > 0) parts.base else try std.mem.concat(a, u8, &.{ parts.name, dot, parts.ext });
            const dir = if (parts.dir.len > 0) parts.dir else parts.root;
            if (dir.len == 0) return base;
            return std.mem.concat(a, u8, &.{ dir, if (std.mem.eql(u8, dir, parts.root)) "" else separator, base });
        }
    };
}

fn utf16Len(text: []const u8) usize {
    var len: usize = 0;
    for (text) |c| {
        if (c & 0xC0 != 0x80) len += if (c >= 0xF0) 2 else 1;
    }
    return len;
}

// ---- Tests ----

/// Runs one call on the arguments Node got.
fn call(comptime path: type, a: Allocator, host: anytype, name: []const u8, args: []const []const u8) ![]const u8 {
    const Fn = enum { normalize, join, resolve, relative, isAbsolute, dirname, basename, extname, root, dir, base, ext, name, format };
    return switch (std.meta.stringToEnum(Fn, name) orelse return error.UnknownCase) {
        .normalize => path.normalize(a, args[0]),
        .join => path.join(a, args),
        .resolve => path.resolve(a, host, args),
        .relative => path.relative(a, host, args[0], args[1]),
        .isAbsolute => if (path.isAbsolute(args[0])) "true" else "false",
        .dirname => path.dirname(args[0]),
        .basename => path.basename(args[0], if (args.len > 1) args[1] else ""),
        .extname => path.extname(args[0]),
        .root => path.parse(args[0]).root,
        .dir => path.parse(args[0]).dir,
        .base => path.parse(args[0]).base,
        .ext => path.parse(args[0]).ext,
        .name => path.parse(args[0]).name,
        .format => path.format(a, .{ .dir = args[0], .root = args[1], .base = args[2], .name = args[3], .ext = args[4] }),
    };
}

/// Compares the functions of `path` with what `scripts/gen-path-cases.mjs` got
/// from Node. `host` is the machine that script describes.
pub fn expectCases(comptime path: type, host: anytype, json: []const u8) !void {
    const testing = std.testing;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each case is the function, its arguments and the result.
    const cases = try std.json.parseFromSliceLeaky([]const []const []const u8, a, json, .{});
    try testing.expect(cases.len > 500);
    var wrong: usize = 0;
    for (cases) |case| {
        const expected = case[case.len - 1];
        const args = case[1 .. case.len - 1];
        const actual = try call(path, a, host, case[0], args);
        if (std.mem.eql(u8, expected, actual)) continue;
        wrong += 1;
        std.debug.print("{s}", .{case[0]});
        for (args) |arg| std.debug.print(" [{s}]", .{arg});
        std.debug.print(": Node gives [{s}], not [{s}]\n", .{ expected, actual });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
