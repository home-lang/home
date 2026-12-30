//! Tells a packaged app that lost its script apart from the `home` command.
const std = @import("std");

/// What the executable's name and place say about how it was started.
pub const LaunchSite = struct {
    exe_path: []const u8,
    /// `argv[0]`, which differs from `exe_path` for `tsc`-style symlinks.
    invoked_as: []const u8,
    has_args: bool,
    /// A `resources` folder sits beside the executable.
    has_flat_resources: bool,
};

fn isHomeCommandName(path: []const u8, exact_only: bool) bool {
    var name = std.fs.path.basename(path);
    if (std.ascii.endsWithIgnoreCase(name, ".exe")) name = name[0 .. name.len - ".exe".len];
    for ([_][]const u8{ "home", "homex", "homecheck", "home-tsc", "tsc", "bun", "bunx", "node" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    if (exact_only) return false;
    // Side-by-side builds: `home-debug`, `home_release_safe`, `home.new`.
    return name.len > 4 and std.mem.startsWith(u8, name, "home") and std.mem.indexOfScalar(u8, "-_.", name[4]) != null;
}

fn isInsideMacAppBundle(exe_path: []const u8) bool {
    const macos_dir = std.fs.path.dirname(exe_path) orelse return false;
    const contents_dir = std.fs.path.dirname(macos_dir) orelse return false;
    const app_dir = std.fs.path.dirname(contents_dir) orelse return false;
    return std.mem.eql(u8, std.fs.path.basename(macos_dir), "MacOS") and
        std.mem.eql(u8, std.fs.path.basename(contents_dir), "Contents") and
        std.mem.endsWith(u8, app_dir, ".app");
}

/// Whether an executable with no app script is a broken app rather than the
/// `home` command. Falling through to the command line would open the REPL,
/// which exits 0 on an empty stdin, so a launch check would pass without
/// running any of the app.
pub fn isAppMissingItsBundle(site: LaunchSite) bool {
    const exact_name = isHomeCommandName(site.exe_path, true) or isHomeCommandName(site.invoked_as, true);
    // An app may ship `home` itself as a helper tool, always called with arguments.
    if (isInsideMacAppBundle(site.exe_path)) return !(exact_name and site.has_args);
    if (exact_name) return false;
    if (site.has_flat_resources) return true;
    return !site.has_args and !isHomeCommandName(site.exe_path, false) and !isHomeCommandName(site.invoked_as, false);
}

test "an app without its bundle is told apart from the home command" {
    const expect = std.testing.expect;
    const Case = struct { exe: []const u8, as: ?[]const u8 = null, args: bool = false, resources: bool = false, missing: bool };
    for ([_]Case{
        .{ .exe = "/Applications/Postline.app/Contents/MacOS/Postline", .missing = true },
        .{ .exe = "/Applications/Postline.app/Contents/MacOS/Postline", .args = true, .missing = true },
        .{ .exe = "/Applications/Postline.app/Contents/MacOS/home", .missing = true },
        .{ .exe = "/Applications/Postline.app/Contents/MacOS/home", .args = true, .missing = false },
        .{ .exe = "/opt/postline/postline", .missing = true },
        .{ .exe = "/opt/postline/postline", .args = true, .resources = true, .missing = true },
        .{ .exe = "/opt/postline/postline", .args = true, .missing = false },
        .{ .exe = "/opt/postline/Postline.exe", .resources = true, .missing = true },
        .{ .exe = "/opt/budget/home-budget", .resources = true, .missing = true },
        .{ .exe = "/usr/local/bin/home", .missing = false },
        .{ .exe = "/srv/site/home", .resources = true, .missing = false },
        .{ .exe = "/usr/local/bin/home.exe", .missing = false },
        .{ .exe = "/usr/local/bin/home-debug", .missing = false },
        .{ .exe = "/usr/local/bin/tsc", .args = true, .missing = false },
        .{ .exe = "/tmp/copy", .as = "bunx", .missing = false },
    }) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.exe});
        try expect(isAppMissingItsBundle(.{
            .exe_path = case.exe,
            .invoked_as = case.as orelse case.exe,
            .has_args = case.args,
            .has_flat_resources = case.resources,
        }) == case.missing);
    }
}
