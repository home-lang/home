//! Node's `path.win32` for the AOT runtime, used by programs built for Windows.
//!
//! This follows `lib/path.js` of Node step by step, including the results that
//! look odd, so that a program prints the same as under Node. It has no system
//! calls and builds on every host. What depends on the machine comes in through
//! `host`, a value with these methods:
//!
//!   cwd(allocator) ?[]const u8             the current directory
//!   driveCwd(allocator, device) ?[]const u8  the one of a drive such as `C:`
//!   lower(units: []u16) void               lowercases in place
//!
//! Text is WTF-8. Separators, colons and dots are ASCII, so bytes will do for
//! nearly everything. Results may point into the arguments, and temporary
//! memory is not freed: pass an arena.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Error = Allocator.Error;

pub fn isSep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Whether `path` starts with a drive such as `C:`.
fn hasDrive(path: []const u8) bool {
    return path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':';
}

const Unc = struct {
    /// The server, or `.` and `?` for a device path.
    first: []const u8,
    share: []const u8,
    end: usize,
};

/// The `\\server\share` at the start of `path`.
fn uncRoot(path: []const u8) ?Unc {
    if (path.len < 2 or !isSep(path[0]) or !isSep(path[1])) return null;
    var i: usize = 2;
    while (i < path.len and !isSep(path[i])) i += 1;
    if (i == 2) return null;
    const first = path[2..i];
    while (i < path.len and isSep(path[i])) i += 1;
    if (i == path.len) return null;
    const start = i;
    while (i < path.len and !isSep(path[i])) i += 1;
    return .{ .first = first, .share = path[start..i], .end = i };
}

fn isDevicePrefix(first: []const u8) bool {
    return std.mem.eql(u8, first, ".") or std.mem.eql(u8, first, "?");
}

const reserved_names = [_][]const u8{
    "CON",  "PRN",  "AUX",  "NUL",
    "COM1", "COM2", "COM3", "COM4",
    "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3",
    "LPT4", "LPT5", "LPT6", "LPT7",
    "LPT8", "LPT9",
    "COM¹",
    "COM²",
    "COM³",
    "LPT¹",
    "LPT²",
    "LPT³",
};

fn isReserved(name: []const u8) bool {
    for (reserved_names) |reserved| {
        if (std.ascii.eqlIgnoreCase(name, reserved)) return true;
    }
    return false;
}

/// Node looks at `path.slice(0, path.indexOf(':'))`, which without a colon is
/// the path less its last UTF-16 unit.
fn isReservedBeforeColon(path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, ':')) |colon| return isReserved(path[0..colon]);
    if (path.len == 0) return false;
    var end = path.len - 1;
    while (end > 0 and path[end] & 0xC0 == 0x80) end -= 1;
    // Half of a surrogate pair stays behind.
    if (path[end] >= 0xF0) return false;
    return isReserved(path[0..end]);
}

/// Drops `.` and empty parts and takes back a part for each `..`.
fn normalizeParts(a: Allocator, path: []const u8, allow_above_root: bool) Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitAny(u8, path, "/\\");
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
    return std.mem.join(a, "\\", parts.items);
}

pub fn normalize(a: Allocator, path: []const u8) Error![]const u8 {
    if (path.len == 0) return ".";
    if (path.len == 1) return if (isSep(path[0])) "\\" else path;

    var root_end: usize = 0;
    var device: ?[]const u8 = null;
    var is_abs = false;
    const first_colon = std.mem.indexOfScalar(u8, path, ':');
    if (isSep(path[0])) {
        is_abs = true;
        if (!isSep(path[1])) {
            root_end = 1;
        } else if (uncRoot(path)) |unc| {
            if (isDevicePrefix(unc.first)) {
                device = try std.mem.concat(a, u8, &.{ "\\\\", unc.first });
                root_end = 4;
                // `\\?\COM1:` and the like.
                if (first_colon) |colon| {
                    if (colon >= 4 and isReserved(path[4..colon])) {
                        device = try std.mem.concat(a, u8, &.{ "\\\\?\\", path[4 .. colon + 1] });
                        root_end = colon + 1;
                    }
                }
            } else if (unc.end == path.len) {
                return std.mem.concat(a, u8, &.{ "\\\\", unc.first, "\\", unc.share, "\\" });
            } else {
                device = try std.mem.concat(a, u8, &.{ "\\\\", unc.first, "\\", unc.share });
                root_end = unc.end;
            }
        }
    } else if (hasDrive(path)) {
        device = path[0..2];
        root_end = 2;
        if (path.len > 2 and isSep(path[2])) {
            is_abs = true;
            root_end = 3;
        }
    } else if (first_colon) |colon| {
        if (isReserved(path[0..colon])) {
            device = path[0 .. colon + 1];
            root_end = colon + 1;
        }
    }

    var tail: []const u8 = if (root_end < path.len) try normalizeParts(a, path[root_end..], !is_abs) else "";
    if (tail.len == 0 and !is_abs) tail = ".";
    if (tail.len > 0 and isSep(path[path.len - 1])) tail = try std.mem.concat(a, u8, &.{ tail, "\\" });
    if (!is_abs and device == null and first_colon != null) {
        // A relative path must not turn into one with a drive (CVE-2024-36139).
        if (hasDrive(tail)) return std.mem.concat(a, u8, &.{ ".\\", tail });
        for (path, 0..) |c, i| {
            if (c == ':' and (i == path.len - 1 or isSep(path[i + 1]))) {
                return std.mem.concat(a, u8, &.{ ".\\", tail });
            }
        }
    }
    const root = device orelse "";
    if (isReservedBeforeColon(path)) return std.mem.concat(a, u8, &.{ ".\\", root, tail });
    return std.mem.concat(a, u8, &.{ root, if (is_abs) "\\" else "", tail });
}

pub fn join(a: Allocator, args: []const []const u8) Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.len > 0) try parts.append(a, arg);
    }
    if (parts.items.len == 0) return ".";
    const first = parts.items[0];
    var joined: []const u8 = try std.mem.join(a, "\\", parts.items);

    // Only a first argument that starts with exactly two separators makes a UNC
    // path. In any other case they become one.
    if (!(first.len > 2 and isSep(first[0]) and isSep(first[1]) and !isSep(first[2]))) {
        var seps: usize = 0;
        while (seps < joined.len and isSep(joined[seps])) seps += 1;
        if (seps >= 2) joined = try std.mem.concat(a, u8, &.{ "\\", joined[seps..] });
    }

    // Reserved device names are left alone.
    var it = std.mem.splitScalar(u8, joined, '\\');
    while (it.next()) |part| {
        const colon = std.mem.indexOfScalar(u8, part, ':') orelse continue;
        if (!isReserved(part[0..colon])) continue;
        const out = try a.dupe(u8, joined);
        std.mem.replaceScalar(u8, out, '/', '\\');
        return out;
    }
    return normalize(a, joined);
}

pub fn isAbsolute(path: []const u8) bool {
    if (path.len == 0) return false;
    return isSep(path[0]) or (path.len > 2 and hasDrive(path) and isSep(path[2]));
}

pub fn resolve(a: Allocator, host: anytype, args: []const []const u8) Error![]const u8 {
    var device: []const u8 = "";
    var tail: []const u8 = "";
    var is_abs = false;

    var left = args.len + 1;
    while (left > 0) {
        left -= 1;
        // The arguments from last to first, then the current directory.
        var path: []const u8 = undefined;
        if (left > 0) {
            path = args[left - 1];
            if (path.len == 0) continue;
        } else if (device.len == 0) {
            path = host.cwd(a) orelse "";
            if (args.len == 0) return path;
            if (args.len == 1 and (args[0].len == 0 or std.mem.eql(u8, args[0], ".")) and path.len > 0 and isSep(path[0])) return path;
        } else {
            // A drive has a current directory of its own. Only a drive gets
            // here, as UNC paths are absolute.
            path = host.driveCwd(a, device) orelse host.cwd(a) orelse "";
            if (path.len == 0 or (path.len > 2 and path[2] == '\\' and !std.ascii.eqlIgnoreCase(path[0..2], device))) {
                path = try std.mem.concat(a, u8, &.{ device, "\\" });
            }
        }

        var root_end: usize = 0;
        var path_device: []const u8 = "";
        var path_abs = false;
        if (path.len > 0 and isSep(path[0])) {
            path_abs = true;
            if (path.len == 1 or !isSep(path[1])) {
                root_end = 1;
            } else if (uncRoot(path)) |unc| {
                if (isDevicePrefix(unc.first)) {
                    path_device = try std.mem.concat(a, u8, &.{ "\\\\", unc.first });
                    root_end = 4;
                } else {
                    path_device = try std.mem.concat(a, u8, &.{ "\\\\", unc.first, "\\", unc.share });
                    root_end = unc.end;
                }
            }
        } else if (hasDrive(path)) {
            path_device = path[0..2];
            root_end = 2;
            if (path.len > 2 and isSep(path[2])) {
                path_abs = true;
                root_end = 3;
            }
        }

        if (path_device.len > 0) {
            if (device.len == 0) {
                device = path_device;
            } else if (!try eqlFold(a, host, path_device, device)) {
                // On another device.
                continue;
            }
        }
        if (!is_abs) {
            tail = try std.mem.concat(a, u8, &.{ path[root_end..], "\\", tail });
            is_abs = path_abs;
        }
        if (is_abs and device.len > 0) break;
    }

    tail = try normalizeParts(a, tail, !is_abs);
    const out = try std.mem.concat(a, u8, &.{ device, if (is_abs) "\\" else "", tail });
    return if (out.len == 0) "." else out;
}

/// Compares without case. Lengths may differ in bytes: `Ⱥ` is shorter than `ⱥ`.
fn eqlFold(a: Allocator, host: anytype, x: []const u8, y: []const u8) Error!bool {
    if (std.ascii.eqlIgnoreCase(x, y)) return true;
    const wide_x = try toWide(a, x) orelse return false;
    const wide_y = try toWide(a, y) orelse return false;
    host.lower(wide_x);
    host.lower(wide_y);
    return std.mem.eql(u16, wide_x, wide_y);
}

/// Null when the text is not WTF-8.
fn toWide(a: Allocator, text: []const u8) Error!?[]u16 {
    return std.unicode.wtf8ToWtf16LeAlloc(a, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// Node lowercases both paths with `toLowerCase`. `host.lower` maps one unit to
/// one unit instead, so only `İ`, which JavaScript turns into two, may differ.
pub fn relative(a: Allocator, host: anytype, from_arg: []const u8, to_arg: []const u8) Error![]const u8 {
    if (std.mem.eql(u8, from_arg, to_arg)) return "";
    const from_path = try resolve(a, host, &.{from_arg});
    const to_path = try resolve(a, host, &.{to_arg});
    if (std.mem.eql(u8, from_path, to_path)) return "";

    // Lowercase text can have another length in bytes, but not in units.
    const from = try toWide(a, from_path) orelse return to_path;
    const to_orig = try toWide(a, to_path) orelse return to_path;
    const to = try a.dupe(u16, to_orig);
    host.lower(from);
    host.lower(to);
    if (std.mem.eql(u16, from, to)) return "";

    const from_start, const from_end = trimmedRange(from);
    var to_start, const to_end = trimmedRange(to);
    const from_len = from_end - from_start;
    const to_len = to_end - to_start;

    const length = @min(from_len, to_len);
    var last_common_sep: ?usize = null;
    var i: usize = 0;
    while (i < length) : (i += 1) {
        const c = from[from_start + i];
        if (c != to[to_start + i]) break;
        if (c == '\\') last_common_sep = i;
    }
    if (i != length) {
        // Not even the drive or the server is the same.
        if (last_common_sep == null) return to_path;
    } else {
        if (to_len > length) {
            // `from` is a parent of `to`, or its drive.
            if (to[to_start + i] == '\\') return toNarrow(a, to_orig[to_start + i + 1 ..]);
            if (i == 2) return toNarrow(a, to_orig[to_start + i ..]);
        }
        if (from_len > length) {
            // `to` is a parent of `from`, or its drive.
            if (from[from_start + i] == '\\') {
                last_common_sep = i;
            } else if (i == 2) {
                last_common_sep = 3;
            }
        }
    }
    const common = last_common_sep orelse 0;

    var out: std.ArrayList(u8) = .empty;
    i = from_start + common + 1;
    while (i <= from_end) : (i += 1) {
        if (i == from_end or from[i] == '\\') try out.appendSlice(a, if (out.items.len == 0) ".." else "\\..");
    }
    to_start += common;
    if (out.items.len == 0 and to_start < to_orig.len and to_orig[to_start] == '\\') to_start += 1;
    if (to_start < to_end) try out.appendSlice(a, try toNarrow(a, to_orig[to_start..to_end]));
    return out.items;
}

/// Without the separators around it, which UNC paths have.
fn trimmedRange(path: []const u16) struct { usize, usize } {
    var start: usize = 0;
    while (start < path.len and path[start] == '\\') start += 1;
    var end = path.len;
    while (end > start + 1 and path[end - 1] == '\\') end -= 1;
    return .{ start, end };
}

fn toNarrow(a: Allocator, units: []const u16) Error![]const u8 {
    return std.unicode.wtf16LeToWtf8Alloc(a, units);
}

pub fn dirname(path: []const u8) []const u8 {
    if (path.len == 0) return ".";
    if (path.len == 1) return if (isSep(path[0])) path else ".";

    var root_end: ?usize = null;
    if (isSep(path[0])) {
        root_end = 1;
        if (uncRoot(path)) |unc| {
            if (unc.end == path.len) return path;
            // With the separator after it.
            root_end = unc.end + 1;
        }
    } else if (hasDrive(path)) {
        root_end = if (path.len > 2 and isSep(path[2])) 3 else 2;
    }

    const offset = root_end orelse 0;
    var in_part = false;
    var i = path.len;
    while (i > offset) {
        i -= 1;
        if (!isSep(path[i])) {
            in_part = true;
        } else if (in_part) {
            return path[0..i];
        }
    }
    return if (root_end) |end| path[0..end] else ".";
}

pub fn basename(path: []const u8, suffix: []const u8) []const u8 {
    const start: usize = if (hasDrive(path)) 2 else 0;
    const last = lastPart(path, start);
    if (suffix.len == 0 or utf16Len(suffix) > utf16Len(path)) return path[last.start..last.end];
    if (std.mem.eql(u8, suffix, path)) return "";
    const part = path[last.start..last.end];
    if (part.len > suffix.len and std.mem.endsWith(u8, part, suffix)) return part[0 .. part.len - suffix.len];
    // Node gives up on a part that is shorter than the suffix and ends it, and
    // takes the rest of the path as it is.
    if (part.len < suffix.len and std.mem.endsWith(u8, suffix, part)) return path[last.start..];
    return part;
}

fn utf16Len(text: []const u8) usize {
    var len: usize = 0;
    for (text) |c| {
        if (c & 0xC0 != 0x80) len += if (c >= 0xF0) 2 else 1;
    }
    return len;
}

const LastPart = struct {
    start: usize,
    end: usize,
    /// Where the extension starts, which is `end` when there is none.
    dot: usize,
};

/// The last part of `path` after `offset`, without separators that end it.
fn lastPart(path: []const u8, offset: usize) LastPart {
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

pub fn extname(path: []const u8) []const u8 {
    const last = lastPart(path, if (hasDrive(path)) 2 else 0);
    return path[last.dot..last.end];
}

pub const Parsed = struct {
    root: []const u8 = "",
    dir: []const u8 = "",
    base: []const u8 = "",
    ext: []const u8 = "",
    name: []const u8 = "",
};

pub fn parse(path: []const u8) Parsed {
    if (path.len == 0) return .{};
    var root_end: usize = 0;
    if (isSep(path[0])) {
        root_end = 1;
        if (uncRoot(path)) |unc| root_end = @min(unc.end + 1, path.len);
    } else if (hasDrive(path)) {
        root_end = if (path.len > 2 and isSep(path[2])) 3 else 2;
    }
    const root = path[0..root_end];
    const last = lastPart(path, root_end);
    return .{
        .root = root,
        .dir = if (last.start > root_end) path[0 .. last.start - 1] else root,
        .base = path[last.start..last.end],
        .ext = path[last.dot..last.end],
        .name = path[last.start..last.dot],
    };
}

pub fn format(a: Allocator, parts: Parsed) Error![]const u8 {
    const dot = if (parts.ext.len > 0 and parts.ext[0] != '.') "." else "";
    const base = if (parts.base.len > 0) parts.base else try std.mem.concat(a, u8, &.{ parts.name, dot, parts.ext });
    const dir = if (parts.dir.len > 0) parts.dir else parts.root;
    if (dir.len == 0) return base;
    return std.mem.concat(a, u8, &.{ dir, if (std.mem.eql(u8, dir, parts.root)) "" else "\\", base });
}

// ---- Tests ----

const testing = std.testing;

/// The machine `scripts/gen-path-win32-cases.mjs` describes to Node.
const TestHost = struct {
    fn cwd(_: TestHost, _: Allocator) ?[]const u8 {
        return "C:\\work\\dir";
    }

    fn driveCwd(_: TestHost, _: Allocator, device: []const u8) ?[]const u8 {
        return if (std.ascii.eqlIgnoreCase(device, "D:")) "D:\\other" else null;
    }

    fn lower(_: TestHost, units: []u16) void {
        for (units) |*unit| {
            if (unit.* < 0x80) unit.* = std.ascii.toLower(@intCast(unit.*));
        }
    }
};

/// Runs one call on the arguments Node got.
fn callForTest(a: Allocator, name: []const u8, args: []const []const u8) ![]const u8 {
    const Fn = enum { normalize, join, resolve, relative, isAbsolute, dirname, basename, extname, root, dir, base, ext, name, format };
    return switch (std.meta.stringToEnum(Fn, name) orelse return error.UnknownCase) {
        .normalize => normalize(a, args[0]),
        .join => join(a, args),
        .resolve => resolve(a, TestHost{}, args),
        .relative => relative(a, TestHost{}, args[0], args[1]),
        .isAbsolute => if (isAbsolute(args[0])) "true" else "false",
        .dirname => dirname(args[0]),
        .basename => basename(args[0], if (args.len > 1) args[1] else ""),
        .extname => extname(args[0]),
        .root => parse(args[0]).root,
        .dir => parse(args[0]).dir,
        .base => parse(args[0]).base,
        .ext => parse(args[0]).ext,
        .name => parse(args[0]).name,
        .format => format(a, .{ .dir = args[0], .root = args[1], .base = args[2], .name = args[3], .ext = args[4] }),
    };
}

test "path.win32 gives what Node gives" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each case is the function, its arguments and the result.
    const cases = try std.json.parseFromSliceLeaky([]const []const []const u8, a, @embedFile("path_win32_cases.json"), .{});
    try testing.expect(cases.len > 500);
    var wrong: usize = 0;
    for (cases) |case| {
        const expected = case[case.len - 1];
        const args = case[1 .. case.len - 1];
        const actual = try callForTest(a, case[0], args);
        if (std.mem.eql(u8, expected, actual)) continue;
        wrong += 1;
        std.debug.print("path.win32.{s}", .{case[0]});
        for (args) |arg| std.debug.print(" [{s}]", .{arg});
        std.debug.print(": Node gives [{s}], not [{s}]\n", .{ expected, actual });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "path.win32 works below a current directory on a server" {
    const Server = struct {
        fn cwd(_: @This(), _: Allocator) ?[]const u8 {
            return "\\\\server\\share\\dir";
        }
        fn driveCwd(_: @This(), _: Allocator, _: []const u8) ?[]const u8 {
            return null;
        }
        fn lower(_: @This(), units: []u16) void {
            (TestHost{}).lower(units);
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = Server{};
    try testing.expectEqualStrings("\\\\server\\share\\dir", try resolve(a, host, &.{"."}));
    try testing.expectEqualStrings("\\\\server\\share\\dir\\a", try resolve(a, host, &.{"a"}));
    try testing.expectEqualStrings("\\\\server\\share\\x", try resolve(a, host, &.{"/x"}));
    // Node leaves this one without a directory.
    try testing.expectEqualStrings("C:a", try resolve(a, host, &.{"C:a"}));
}
