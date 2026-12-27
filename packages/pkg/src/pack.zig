//! `home pm pack`: create an npm tarball of the current package.
//!
//! Port of Bun's `src/cli/pack_command.zig` on top of `std`, so the command
//! works in builds without Bun's install stack and native JavaScriptCore.

const std = @import("std");
const builtin = @import("builtin");
const glob = @import("glob_match.zig");
const package_json = @import("package_json.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = package_json.Value;

pub const Options = struct {
    /// Directory the command runs in.
    cwd: []const u8,
    dry_run: bool = false,
    quiet: bool = false,
    silent: bool = false,
    verbose: bool = false,
    ignore_scripts: bool = false,
    destination: []const u8 = "",
    filename: []const u8 = "",
    gzip_level: []const u8 = "9",
    /// Print ANSI colors.
    color: bool = false,
    help: bool = false,
};

pub const Error = Allocator.Error || Io.Writer.Error || error{
    /// The failure was already reported; `Packer.exit_code` holds the status.
    Reported,
};

pub const usage =
    \\Usage: home pm pack [flags]
    \\
    \\  Create a tarball of the current package.
    \\
    \\Flags:
    \\  --dry-run              do everything except for writing the tarball to disk
    \\  --destination <dir>    the directory the tarball will be saved in
    \\  --filename <path>      the name of the tarball
    \\  --ignore-scripts       don't run pre/postpack and prepare scripts
    \\  --gzip-level <0-9>     compression level for gzip (default is 9)
    \\  --quiet                only output the tarball filename
    \\  --silent               print nothing except errors
    \\  --verbose              also print ignored files
    \\  --cwd <dir>            run as if started in <dir>
    \\  -h, --help             print this help
    \\
;

/// Parses flags, reporting the first invalid one to `err`.
pub fn parseArgs(cwd: []const u8, args: []const []const u8, err: *Io.Writer) (Io.Writer.Error || error{InvalidArgument})!Options {
    var options: Options = .{ .cwd = cwd };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            options.help = true;
            continue;
        }
        const switches = .{
            .{ "--dry-run", "dry_run" }, .{ "--quiet", "quiet" },                   .{ "--silent", "silent" },
            .{ "--verbose", "verbose" }, .{ "--ignore-scripts", "ignore_scripts" },
        };
        const matched_switch = inline for (switches) |entry| {
            if (std.mem.eql(u8, arg, entry[0])) {
                @field(options, entry[1]) = true;
                break true;
            }
        } else false;
        if (matched_switch) continue;

        const values = .{
            .{ "--destination", "destination" }, .{ "--filename", "filename" },
            .{ "--gzip-level", "gzip_level" },   .{ "--cwd", "cwd" },
        };
        const matched_value = inline for (values) |entry| {
            if (std.mem.eql(u8, arg, entry[0])) {
                i += 1;
                if (i == args.len) {
                    try err.print("error: The argument '{s}' requires a value but none was supplied.\n", .{arg});
                    return error.InvalidArgument;
                }
                @field(options, entry[1]) = args[i];
                break true;
            }
            if (std.mem.startsWith(u8, arg, entry[0] ++ "=")) {
                @field(options, entry[1]) = arg[entry[0].len + 1 ..];
                break true;
            }
        } else false;
        if (matched_value) continue;

        try err.print("error: Invalid Argument '{s}'\n", .{arg});
        return error.InvalidArgument;
    }
    return options;
}

const Bin = struct {
    path: []const u8,
    type: enum { file, dir },
};

const QueueItem = struct {
    path: []const u8,
    /// `bin` files may be missing; they are then left out.
    optional: bool = false,

    fn lessThan(_: void, a: QueueItem, b: QueueItem) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

const Queue = std.ArrayListUnmanaged(QueueItem);

const DirInfo = struct {
    subpath: []const u8,
    /// Used to pop ignore files when the walk leaves their directory.
    depth: usize,
};

const BundledDep = struct {
    name: []const u8,
    was_packed: bool = false,
};

/// A glob used to ignore or include files in the project tree. Comes from
/// .npmignore, .gitignore, or `files` in package.json.
const Pattern = struct {
    text: []const u8,
    /// Beginning or middle slash (a leading slash is trimmed).
    rel_path: bool,
    /// Had an ending slash (trimmed), so it only matches directories.
    dirs_only: bool,
    leading_globstar: bool,
    negated: bool,

    fn parse(arena: Allocator, source: []const u8) Allocator.Error!?Pattern {
        var remain = std.mem.trimStart(u8, source, "!");
        const negated = remain.len != source.len;
        if (remain.len == 0) return null;

        // `**/foo` matches the same as `foo`
        const leading_globstar = std.mem.startsWith(u8, remain, "**/");
        if (leading_globstar) remain = remain["**/".len..];
        if (remain.len == 0) return null;

        const dirs_only = remain[remain.len - 1] == '/';
        if (dirs_only) remain = remain[0 .. remain.len - 1];
        if (remain.len == 0) return null;

        const rel_path = std.mem.indexOfScalar(u8, remain, '/') != null and
            (remain[0] == '/' or std.mem.indexOfScalar(u8, remain, '/').? != remain.len - 1);
        if (remain[0] == '/') remain = remain[1..];
        if (remain.len == 0) return null;

        return .{
            .text = if (negated) try std.mem.concat(arena, u8, &.{ "!", remain }) else try arena.dupe(u8, remain),
            .rel_path = rel_path,
            .dirs_only = dirs_only,
            .leading_globstar = leading_globstar,
            .negated = negated,
        };
    }

    fn asPositive(self: Pattern) Pattern {
        var positive = self;
        positive.text = self.text[1..];
        positive.negated = false;
        return positive;
    }
};

const IgnoreFile = struct {
    patterns: []const Pattern,
    kind: []const u8,
    depth: usize,
    /// At least one pattern needs the path relative to the ignore file.
    has_rel_path: bool,
};

const Exclusion = struct {
    pattern: []const u8,
    kind: []const u8,
};

const root_default_ignore_patterns = [_][]const u8{
    "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "bun.lock",
};

/// Pattern and whether an ignore file can override it.
const default_ignore_patterns = [_]struct { []const u8, bool }{
    .{ ".*.swp", true },
    .{ "._*", true },
    .{ ".DS_Store", true },
    .{ ".git", false },
    .{ ".gitignore", true },
    .{ ".hg", false },
    .{ ".npmignore", true },
    .{ ".npmrc", false },
    .{ ".lock-wscript", true },
    .{ ".svn", true },
    .{ ".wafpickle-*", true },
    .{ "CVS", true },
    .{ "npm-debug.log", true },
    .{ ".env.production", true },
    .{ "bunfig.toml", true },
};

/// 1985-10-26T08:15:00.000Z, the timestamp npm gives every entry.
const entry_mtime = 499162500;

const package_prefix = "package/";
const max_file_size = 1 << 32;

pub const Packer = struct {
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    options: Options,
    out: *Io.Writer,
    err: *Io.Writer,
    exit_code: u8 = 1,

    /// Absolute directory of the package being packed.
    package_dir: []const u8 = "",
    root: Io.Dir = undefined,
    bundled_deps: std.ArrayListUnmanaged(BundledDep) = .empty,
    unpacked_size: u64 = 0,
    total_files: usize = 0,
    bundled_count: usize = 0,

    fn fail(self: *Packer, comptime format: []const u8, args: anytype) Error {
        try self.out.flush();
        try self.err.writeAll(self.paint("\x1b[31m", "error"));
        try self.err.print(": " ++ format ++ "\n", args);
        try self.err.flush();
        return error.Reported;
    }

    fn paint(self: *Packer, comptime code: []const u8, comptime text: []const u8) []const u8 {
        return if (self.options.color) code ++ text ++ "\x1b[0m" else text;
    }

    fn prints(self: *const Packer) bool {
        return !self.options.quiet and !self.options.silent;
    }

    pub fn run(self: *Packer) Error!void {
        const arena = self.arena;
        self.package_dir = try self.findPackageDir();
        self.root = Io.Dir.openDirAbsolute(self.io, self.package_dir, .{ .iterate = true }) catch |e|
            return self.fail("failed to open root directory: {s}: {s}", .{ self.package_dir, @errorName(e) });
        defer self.root.close(self.io);

        if (self.prints()) {
            try self.out.writeAll(self.paint("\x1b[1m", "home pack"));
            try self.out.writeByte('\n');
            try self.out.flush();
        }

        const level = std.fmt.parseInt(u4, self.options.gzip_level, 10) catch 10;
        if (level > 9) return self.fail("compression level must be between 0 and 9, received {s}", .{self.options.gzip_level});
        if (self.options.filename.len != 0 and self.options.destination.len != 0) {
            return self.fail("cannot use both filename and destination at the same time with tarball: filename \"{s}\" and destination \"{s}\"", .{
                self.options.filename, self.options.destination,
            });
        }

        var document = try self.readPackageJson();
        _ = try self.nameAndVersion(document.root);

        var postpack: ?[]const u8 = null;
        if (!self.options.ignore_scripts) {
            if (document.root.get("scripts")) |scripts| {
                var ran = false;
                for ([_][]const u8{ "prepack", "prepare" }) |name| {
                    const script = scripts.getString(name) orelse continue;
                    ran = true;
                    try self.runScript(name, script);
                }
                postpack = scripts.getString("postpack");
                // Lifecycle scripts may have rewritten package.json.
                if (ran) document = try self.readPackageJson();
            }
        }
        const name, const version = try self.nameAndVersion(document.root);

        try self.resolveDependencySpecs(document.root);
        var edited = Io.Writer.Allocating.init(arena);
        try package_json.print(document, &edited.writer);

        try self.collectBundledDeps(document.root);
        const bins = try self.packageBins(document.root);
        var queue: Queue = .empty;
        for (bins) |bin| switch (bin.type) {
            .file => {
                // `"bin": ""` and the like name a directory, or a symlink escaping the package root.
                if (self.root.statFile(self.io, bin.path, .{ .follow_symlinks = false })) |stat| {
                    if (stat.kind != .file) continue;
                    const resolved = self.root.realPathFileAlloc(self.io, bin.path, arena) catch continue;
                    if (!isStrictlyInsideDir(resolved, self.package_dir)) continue;
                } else |_| {}
                try queue.append(arena, .{ .path = bin.path, .optional = true });
            },
            .dir => {
                // non-existent bins are ignored
                var dir = self.root.openDir(self.io, bin.path, .{}) catch continue;
                dir.close(self.io);
                try self.walkProject(&queue, &.{}, .{ .subpath = bin.path, .depth = 2 });
            },
        };

        if (document.root.get("files")) |files| {
            const entries = switch (files) {
                .array => |array| array.items,
                else => return self.fail("expected `files` to be an array of string values", .{}),
            };
            var includes: std.ArrayListUnmanaged(Pattern) = .empty;
            var excludes: std.ArrayListUnmanaged(Pattern) = .empty;
            for (entries) |entry| {
                const text = entry.asString() orelse return self.fail("expected `files` to be an array of string values", .{});
                const pattern = try Pattern.parse(arena, try normalizePath(arena, text)) orelse continue;
                try (if (pattern.negated) &excludes else &includes).append(arena, pattern);
            }
            try self.walkIncluded(&queue, bins, includes.items, excludes.items);
        } else {
            try self.walkProject(&queue, bins, .{ .subpath = "", .depth = 1 });
        }
        std.mem.sort(QueueItem, queue.items, {}, QueueItem.lessThan);

        const bundled = try self.walkBundledDeps();
        std.mem.sort(QueueItem, bundled.items, {}, QueueItem.lessThan);

        // +1 for package.json
        self.total_files = queue.items.len + bundled.items.len + 1;

        const tarball_name = try tarballFilename(arena, name, version);
        const tarball_path = if (self.options.filename.len != 0)
            try std.fs.path.resolve(arena, &.{ self.package_dir, self.options.filename })
        else
            try std.fs.path.resolve(arena, &.{ self.package_dir, self.options.destination, tarball_name });
        const shown_name = if (self.options.filename.len != 0 or self.options.destination.len != 0) tarball_path else tarball_name;

        if (self.options.dry_run) {
            try self.printDryRun(queue.items);
            try self.printTarballName(shown_name);
            try self.printSummary(null);
        } else {
            const digests = try self.writeTarball(tarball_path, level, edited.written(), queue.items, bundled.items, bins);
            try self.printTarballName(shown_name);
            try self.printSummary(digests);
        }

        if (postpack) |script| {
            if (!self.options.dry_run and !self.options.silent) try self.out.writeByte('\n');
            try self.runScript("postpack", script);
        }
        try self.out.flush();
    }

    fn findPackageDir(self: *Packer) Error![]const u8 {
        const start = try self.absoluteCwd();
        var dir: ?[]const u8 = start;
        while (dir) |path| : (dir = std.fs.path.dirname(path)) {
            const candidate = try std.fs.path.join(self.arena, &.{ path, "package.json" });
            Io.Dir.accessAbsolute(self.io, candidate, .{}) catch continue;
            return path;
        }
        return self.fail("No package.json was found for directory \"{s}\"", .{start});
    }

    fn absoluteCwd(self: *Packer) Error![]const u8 {
        return Io.Dir.cwd().realPathFileAlloc(self.io, self.options.cwd, self.arena) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.fail("failed to open directory \"{s}\": {s}", .{ self.options.cwd, @errorName(e) }),
        };
    }

    fn readPackageJson(self: *Packer) Error!package_json.Document {
        const path = try std.fs.path.join(self.arena, &.{ self.package_dir, "package.json" });
        return self.readJson(path, "package.json");
    }

    fn readJson(self: *Packer, path: []const u8, what: []const u8) Error!package_json.Document {
        const source = Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .limited(max_file_size)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("failed to read {s}: {s}: {s}", .{ what, path, @errorName(e) }),
        };
        var parser = package_json.Parser.init(self.arena, source);
        return parser.parseDocument() catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidJson => self.fail("failed to parse {s}: {s}:{d}", .{ what, path, parser.line() }),
        };
    }

    fn nameAndVersion(self: *Packer, root: Value) Error!struct { []const u8, []const u8 } {
        const name = root.get("name") orelse return self.fail("package.json must have `name` and `version` fields", .{});
        const version = root.get("version") orelse return self.fail("package.json must have `name` and `version` fields", .{});
        const name_text = name.asString() orelse "";
        const version_text = version.asString() orelse "";
        if (!isSafePackageName(name_text) or !isSafeVersionPart(version_text)) {
            return self.fail("package.json `name` and `version` fields must be non-empty strings", .{});
        }
        return .{ name_text, version_text };
    }

    fn runScript(self: *Packer, name: []const u8, script: []const u8) Error!void {
        const arena = self.arena;
        try self.out.flush();
        if (!self.options.silent) {
            try self.err.print("{s} {s}\n", .{ self.paint("\x1b[2m", "$"), script });
            try self.err.flush();
        }

        var environ = try self.environ.clone(arena);
        try environ.put("npm_command", "pack");
        try environ.put("npm_lifecycle_event", name);
        try environ.put("npm_lifecycle_script", script);
        // Package binaries of this directory and every parent come first.
        var search_path: std.ArrayListUnmanaged(u8) = .empty;
        var dir: ?[]const u8 = self.package_dir;
        while (dir) |path| : (dir = std.fs.path.dirname(path)) {
            try search_path.print(arena, "{s}{c}", .{ try std.fs.path.join(arena, &.{ path, "node_modules", ".bin" }), std.fs.path.delimiter });
        }
        try search_path.appendSlice(arena, environ.get("PATH") orelse "");
        try environ.put("PATH", search_path.items);

        const shell: []const []const u8 = if (builtin.os.tag == .windows) &.{ "cmd.exe", "/c", script } else &.{ "/bin/sh", "-c", script };
        var child = std.process.spawn(self.io, .{
            .argv = shell,
            .cwd = .{ .path = self.package_dir },
            .environ_map = &environ,
        }) catch |e| return self.fail("Failed to run script {s} due to error {s}", .{ name, @errorName(e) });
        const term = child.wait(self.io) catch |e| return self.fail("Failed to run script {s} due to error {s}", .{ name, @errorName(e) });
        switch (term) {
            .exited => |code| if (code != 0) {
                self.exit_code = code;
                return self.fail("script \"{s}\" exited with code {d}", .{ name, code });
            },
            else => return self.fail("script \"{s}\" was terminated", .{name}),
        }
    }

    /// Replaces `workspace:` and `catalog:` specs with the published version.
    fn resolveDependencySpecs(self: *Packer, root: Value) Error!void {
        var lockfile: ?Value = null;
        for ([_][]const u8{ "dependencies", "devDependencies", "peerDependencies", "optionalDependencies" }) |group| {
            const dependencies = (root.get(group) orelse continue).asObject() orelse continue;
            for (dependencies.properties.items) |*dependency| {
                const spec = dependency.value.asString() orelse continue;
                if (std.mem.cutPrefix(u8, spec, "workspace:")) |range| {
                    if (range.len != 1 or std.mem.indexOfScalar(u8, "^~*", range[0]) == null) {
                        dependency.value = .{ .string = range };
                        continue;
                    }
                    if (lockfile == null) lockfile = try self.readLockfile();
                    const version = workspaceVersion(lockfile.?, dependency.key) orelse
                        return self.fail("Failed to resolve workspace version for \"{s}\" in `{s}`. Run `home install` and try again.", .{ dependency.key, group });
                    const prefix = if (range[0] == '*') "" else range;
                    dependency.value = .{ .string = try std.mem.concat(self.arena, u8, &.{ prefix, version }) };
                } else if (std.mem.cutPrefix(u8, spec, "catalog:")) |catalog_name| {
                    if (lockfile == null) lockfile = try self.readLockfile();
                    if (lockfile.? == .null)
                        return self.fail("Failed to resolve catalog version for \"{s}\" in `{s}` (catalogs require a lockfile).", .{ dependency.key, group });
                    const catalog = (if (catalog_name.len == 0)
                        lockfile.?.get("catalog")
                    else
                        (lockfile.?.get("catalogs") orelse @as(Value, .null)).get(catalog_name)) orelse
                        return self.fail("Failed to resolve catalog version for \"{s}\" in `{s}` (no matching catalog).", .{ dependency.key, group });
                    dependency.value = .{ .string = catalog.getString(dependency.key) orelse
                        return self.fail("Failed to resolve catalog version for \"{s}\" in `{s}` (no matching catalog dependency).", .{ dependency.key, group }) };
                }
            }
        }
    }

    /// The `bun.lock` of this package or of the workspace that contains it.
    /// `null` when there is none.
    fn readLockfile(self: *Packer) Error!Value {
        var dir: ?[]const u8 = self.package_dir;
        while (dir) |path| : (dir = std.fs.path.dirname(path)) {
            const candidate = try std.fs.path.join(self.arena, &.{ path, "bun.lock" });
            Io.Dir.accessAbsolute(self.io, candidate, .{}) catch continue;
            return (try self.readJson(candidate, "lockfile")).root;
        }
        return .null;
    }

    fn collectBundledDeps(self: *Packer, root: Value) Error!void {
        for ([_][]const u8{ "bundledDependencies", "bundleDependencies" }) |field| {
            const value = root.get(field) orelse continue;
            switch (value) {
                .array => |array| for (array.items) |item| {
                    const name = item.asString() orelse return self.fail("expected `{s}` to be a boolean or an array of strings", .{field});
                    if (!isSafePackageName(name)) return self.fail("unsafe bundled dependency name: \"{s}\"", .{name});
                    try self.bundled_deps.append(self.arena, .{ .name = name });
                },
                .bool => |all| if (all) {
                    const dependencies = (root.get("dependencies") orelse return).asObject() orelse return;
                    for (dependencies.properties.items) |dependency| {
                        if (!isSafePackageName(dependency.key)) return self.fail("unsafe bundled dependency name: \"{s}\"", .{dependency.key});
                        try self.bundled_deps.append(self.arena, .{ .name = dependency.key });
                    }
                },
                else => return self.fail("expected `{s}` to be a boolean or an array of strings", .{field}),
            }
            return;
        }
    }

    fn packageBins(self: *Packer, root: Value) Error![]const Bin {
        var bins: std.ArrayListUnmanaged(Bin) = .empty;
        if (root.get("bin")) |bin| {
            switch (bin) {
                .string => |raw_path| {
                    const path = try normalizePath(self.arena, raw_path);
                    if (!isSafeRelativePackagePath(path)) return self.fail("unsafe `bin` path outside package root: \"{s}\"", .{raw_path});
                    try bins.append(self.arena, .{ .path = path, .type = .file });
                },
                .object => |object| for (object.properties.items) |property| {
                    const raw_path = property.value.asString() orelse continue;
                    const path = try normalizePath(self.arena, raw_path);
                    if (!isSafeRelativePackagePath(path)) return self.fail("unsafe `bin` path outside package root: \"{s}\"", .{raw_path});
                    // Several commands may share one file.
                    for (bins.items) |existing| {
                        if (std.mem.eql(u8, existing.path, path)) break;
                    } else try bins.append(self.arena, .{ .path = path, .type = .file });
                },
                else => {},
            }
        } else if (root.get("directories")) |directories| {
            if (directories.getString("bin")) |raw_path| {
                const normalized = std.mem.trimEnd(u8, try normalizePath(self.arena, raw_path), "/");
                if (!isSafeRelativePackagePath(normalized)) return self.fail("unsafe `directories.bin` path outside package root: \"{s}\"", .{raw_path});
                try bins.append(self.arena, .{ .path = normalized, .type = .dir });
            }
        }
        return bins.items;
    }

    fn openDir(self: *Packer, subpath: []const u8) Error!Io.Dir {
        return self.root.openDir(self.io, if (subpath.len == 0) "." else subpath, .{ .iterate = true }) catch |e|
            self.fail("failed to open directory \"{s}\" for packing: {s}", .{ subpath, @errorName(e) });
    }

    fn nextEntry(self: *Packer, iterator: *Io.Dir.Iterator, subpath: []const u8) Error!?Io.Dir.Entry {
        while (iterator.next(self.io) catch |e| return self.fail("failed to read directory \"{s}\": {s}", .{ subpath, @errorName(e) })) |entry| {
            if (entry.kind == .file or entry.kind == .directory) return entry;
        }
        return null;
    }

    /// Walks `start`, applying the default ignores and every ignore file.
    fn walkProject(self: *Packer, queue: *Queue, bins: []const Bin, start: DirInfo) Error!void {
        var ignores: std.ArrayListUnmanaged(IgnoreFile) = .empty;
        try self.walkTree(queue, bins, start, &ignores, null);
    }

    fn walkTree(
        self: *Packer,
        queue: *Queue,
        bins: []const Bin,
        start: DirInfo,
        ignores: *std.ArrayListUnmanaged(IgnoreFile),
        maybe_seen: ?*std.StringHashMapUnmanaged(void),
    ) Error!void {
        const arena = self.arena;
        var dirs: std.ArrayListUnmanaged(DirInfo) = .empty;
        try dirs.append(arena, start);
        while (dirs.pop()) |info| {
            var dir = try self.openDir(info.subpath);
            defer dir.close(self.io);

            while (ignores.items.len > 0 and ignores.items[ignores.items.len - 1].depth >= info.depth) ignores.items.len -= 1;
            if (try self.readIgnoreFile(dir, info)) |ignore| try ignores.append(arena, ignore);

            var iterator = dir.iterate();
            while (try self.nextEntry(&iterator, info.subpath)) |entry| {
                const is_dir = entry.kind == .directory;
                const subpath = try joinSubpath(arena, info.subpath, entry.name);
                if (info.depth == 1) {
                    // The root package.json is always packed and may be edited.
                    if (std.mem.eql(u8, entry.name, "package.json")) continue;
                    // Bundled dependencies are handled separately.
                    if (std.mem.eql(u8, entry.name, "node_modules")) continue;
                } else if (maybe_seen != null and info.depth == start.depth and is_dir and std.mem.eql(u8, entry.name, "node_modules")) continue;

                const name = subpath[subpath.len - entry.name.len ..];
                if (isExcluded(name, is_dir, subpath, info.depth, ignores.items)) |exclusion| {
                    try self.printIgnored(exclusion, subpath, is_dir);
                    continue;
                }
                if (isBinEntry(bins, subpath, is_dir)) continue;
                if (is_dir) {
                    try dirs.append(arena, .{ .subpath = subpath, .depth = info.depth + 1 });
                    continue;
                }
                if (maybe_seen) |seen| {
                    if ((try seen.getOrPut(arena, subpath)).found_existing) continue;
                }
                try queue.append(arena, .{ .path = subpath });
            }
        }
    }

    /// Packs what `files` in package.json names.
    fn walkIncluded(self: *Packer, queue: *Queue, bins: []const Bin, includes: []const Pattern, excludes: []const Pattern) Error!void {
        const arena = self.arena;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var included_dirs: std.ArrayListUnmanaged(DirInfo) = .empty;
        var dirs: std.ArrayListUnmanaged(DirInfo) = .empty;
        try dirs.append(arena, .{ .subpath = "", .depth = 1 });

        while (dirs.pop()) |info| {
            var dir = try self.openDir(info.subpath);
            defer dir.close(self.io);
            var iterator = dir.iterate();
            while (try self.nextEntry(&iterator, info.subpath)) |entry| {
                const is_dir = entry.kind == .directory;
                const subpath = try joinSubpath(arena, info.subpath, entry.name);
                var included = false;
                if (info.depth == 1) {
                    if (std.mem.eql(u8, entry.name, "package.json")) continue;
                    if (std.mem.eql(u8, entry.name, "node_modules")) continue;
                    included = !is_dir and isUnconditionallyIncluded(entry.name);
                }
                if (!included) {
                    for (includes) |include| {
                        if (include.dirs_only and !is_dir) continue;
                        // Includes are not recursive unless they start with `**/`.
                        const path = if (include.leading_globstar) entry.name else subpath;
                        if (glob.match(include.text, path) == .match) included = true;
                    }
                    if (included) for (excludes) |exclude| {
                        if (exclude.dirs_only and !is_dir) continue;
                        const path = if (exclude.leading_globstar) entry.name else subpath;
                        if (glob.match(exclude.text, path) == .negate_no_match) included = false;
                    };
                }

                if (isBinEntry(bins, subpath, is_dir)) continue;
                if (is_dir) {
                    const target = if (included) &included_dirs else &dirs;
                    try target.append(arena, .{ .subpath = subpath, .depth = info.depth + 1 });
                } else if (included) {
                    try seen.put(arena, subpath, {});
                    try queue.append(arena, .{ .path = subpath });
                }
            }
        }

        var positive_excludes: std.ArrayListUnmanaged(Pattern) = .empty;
        for (excludes) |exclude| try positive_excludes.append(arena, exclude.asPositive());
        for (included_dirs.items) |info| {
            var ignores: std.ArrayListUnmanaged(IgnoreFile) = .empty;
            // Matched from the package root, so never relative to a directory.
            if (excludes.len > 0) try ignores.append(arena, .{
                .patterns = positive_excludes.items,
                .kind = "package.json",
                .depth = 1,
                .has_rel_path = false,
            });
            try self.walkTree(queue, bins, info, &ignores, &seen);
        }
    }

    fn walkBundledDeps(self: *Packer) Error!Queue {
        const arena = self.arena;
        var queue: Queue = .empty;
        var pending: std.ArrayListUnmanaged(DirInfo) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;

        const root_count = self.bundled_deps.items.len;
        for (self.bundled_deps.items[0..root_count]) |*dep| {
            const subpath = try std.mem.concat(arena, u8, &.{ "node_modules/", dep.name });
            if (!self.isRealDir(subpath)) continue;
            dep.was_packed = true;
            if ((try seen.getOrPut(arena, subpath)).found_existing) continue;
            try pending.append(arena, .{ .subpath = subpath, .depth = 2 });
        }

        const direct = try pending.toOwnedSlice(arena);
        for (direct) |info| try self.walkBundledDep(info, &queue, &pending, &seen);
        while (pending.pop()) |info| {
            const name = info.subpath[std.mem.lastIndexOf(u8, info.subpath, "node_modules/").? + "node_modules/".len ..];
            try self.bundled_deps.append(arena, .{ .name = name, .was_packed = true });
            try self.walkBundledDep(info, &queue, &pending, &seen);
        }
        return queue;
    }

    fn isRealDir(self: *Packer, subpath: []const u8) bool {
        const stat = self.root.statFile(self.io, subpath, .{ .follow_symlinks = false }) catch return false;
        return stat.kind == .directory;
    }

    fn walkBundledDep(
        self: *Packer,
        start: DirInfo,
        queue: *Queue,
        pending: *std.ArrayListUnmanaged(DirInfo),
        seen: *std.StringHashMapUnmanaged(void),
    ) Error!void {
        self.bundled_count += 1;
        const arena = self.arena;
        var dirs: std.ArrayListUnmanaged(DirInfo) = .empty;
        try dirs.append(arena, start);
        while (dirs.pop()) |info| {
            var dir = try self.openDir(info.subpath);
            defer dir.close(self.io);
            var iterator = dir.iterate();
            while (try self.nextEntry(&iterator, info.subpath)) |entry| {
                const is_dir = entry.kind == .directory;
                const subpath = try joinSubpath(arena, info.subpath, entry.name);
                if (info.depth == start.depth) {
                    if (!is_dir and std.mem.eql(u8, entry.name, "package.json")) {
                        try self.queueTransitiveDeps(start.subpath, subpath, pending, seen);
                    }
                    if (std.mem.eql(u8, entry.name, "node_modules")) continue;
                }
                const name = subpath[subpath.len - entry.name.len ..];
                if (isExcluded(name, is_dir, subpath, info.depth, &.{})) |exclusion| {
                    try self.printIgnored(exclusion, subpath, is_dir);
                } else if (is_dir) {
                    try dirs.append(arena, .{ .subpath = subpath, .depth = info.depth + 1 });
                } else {
                    try queue.append(arena, .{ .path = subpath });
                }
            }
        }
    }

    /// Finds each dependency of a bundled package in the closest node_modules.
    fn queueTransitiveDeps(
        self: *Packer,
        dep_dir: []const u8,
        package_json_path: []const u8,
        pending: *std.ArrayListUnmanaged(DirInfo),
        seen: *std.StringHashMapUnmanaged(void),
    ) Error!void {
        const arena = self.arena;
        const source = self.root.readFileAlloc(self.io, package_json_path, arena, .limited(max_file_size)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("failed to read package.json: \"{s}\": {s}", .{ package_json_path, @errorName(e) }),
        };
        var parser = package_json.Parser.init(arena, source);
        const document = parser.parseDocument() catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // A dependency with a broken manifest is packed without its own dependencies.
            error.InvalidJson => return,
        };
        for ([_][]const u8{ "dependencies", "optionalDependencies" }) |group| {
            const dependencies = (document.root.get(group) orelse continue).asObject() orelse continue;
            for (dependencies.properties.items) |dependency| {
                if (!isSafePackageName(dependency.key)) {
                    return self.fail("unsafe transitive bundled dependency name: \"{s}\"", .{dependency.key});
                }
                var parent: []const u8 = try std.mem.concat(arena, u8, &.{ dep_dir, "/" });
                while (true) {
                    const candidate = try std.mem.concat(arena, u8, &.{ parent, "node_modules/", dependency.key });
                    if (self.isRealDir(candidate)) {
                        if (!(try seen.getOrPut(arena, candidate)).found_existing) {
                            try pending.append(arena, .{ .subpath = candidate, .depth = 2 });
                        }
                        break;
                    }
                    parent = parent[0 .. std.mem.lastIndexOf(u8, parent, "node_modules/") orelse break];
                }
            }
        }
    }

    fn readIgnoreFile(self: *Packer, dir: Io.Dir, info: DirInfo) Error!?IgnoreFile {
        for ([_][]const u8{ ".npmignore", ".gitignore" }) |kind| {
            const contents = dir.readFileAlloc(self.io, kind, self.arena, .limited(max_file_size)) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound => continue,
                // Anything else could pack files the author wanted ignored.
                else => return self.fail("failed to read {s} at: \"{s}\": {s}", .{ kind, info.subpath, @errorName(e) }),
            };
            var patterns: std.ArrayListUnmanaged(Pattern) = .empty;
            var has_rel_path = false;
            var lines = std.mem.tokenizeScalar(u8, contents, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.cutSuffix(u8, raw, "\r") orelse raw;
                if (line.len == 0 or line[0] == '#') continue;
                const pattern = try Pattern.parse(self.arena, line) orelse continue;
                has_rel_path = has_rel_path or pattern.rel_path;
                try patterns.append(self.arena, pattern);
            }
            if (patterns.items.len == 0) return null;
            return .{ .patterns = patterns.items, .kind = kind, .depth = info.depth, .has_rel_path = has_rel_path };
        }
        return null;
    }

    const Digests = struct {
        sha1: [20]u8,
        sha512: [64]u8,
        packed_size: usize,
    };

    fn writeTarball(
        self: *Packer,
        path: []const u8,
        level: u4,
        manifest: []const u8,
        queue: []const QueueItem,
        bundled: []const QueueItem,
        bins: []const Bin,
    ) Error!Digests {
        if (self.options.filename.len == 0) {
            Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(path) orelse ".") catch {};
        }
        // Collect the tarball before opening the destination: an older tarball
        // at the same path may itself be one of the packed files.
        var compressed = Io.Writer.Allocating.init(self.arena);
        try compressed.ensureUnusedCapacity(64 * 1024);
        const window = try self.arena.alloc(u8, std.compress.flate.max_window_len);
        if (level == 0) {
            var gzip = try std.compress.flate.Compress.Raw.init(&compressed.writer, window, .gzip);
            try self.writeEntries(&gzip.writer, manifest, queue, bundled, bins);
            try gzip.finish();
        } else {
            const F = std.compress.flate.Compress.Options;
            const levels = [_]F{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
            var gzip = try std.compress.flate.Compress.init(&compressed.writer, window, .gzip, levels[level - 1]);
            try self.writeEntries(&gzip.writer, manifest, queue, bundled, bins);
            try gzip.finish();
        }

        const bytes = compressed.written();
        Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = bytes }) catch |e|
            return self.fail("failed to write tarball \"{s}\": {s}", .{ path, @errorName(e) });

        var digests: Digests = .{ .sha1 = undefined, .sha512 = undefined, .packed_size = bytes.len };
        std.crypto.hash.Sha1.hash(bytes, &digests.sha1, .{});
        std.crypto.hash.sha2.Sha512.hash(bytes, &digests.sha512, .{});
        return digests;
    }

    fn assertContainedRegularFile(self: *Packer, rel_path: []const u8) Error!Io.File.Stat {
        const lstat = self.root.statFile(self.io, rel_path, .{ .follow_symlinks = false }) catch |e|
            return self.fail("failed to stat file: \"{s}\": {s}", .{ rel_path, @errorName(e) });
        if (lstat.kind != .file) {
            return self.fail("refusing to pack non-regular file or symlink: \"{s}\"", .{rel_path});
        }
        const resolved = self.root.realPathFileAlloc(self.io, rel_path, self.arena) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.fail("failed to resolve path: \"{s}\": {s}", .{ rel_path, @errorName(e) }),
        };
        if (!isStrictlyInsideDir(resolved, self.package_dir)) {
            return self.fail("refusing to pack file outside package root: \"{s}\"", .{rel_path});
        }
        return lstat;
    }

    fn writeEntries(
        self: *Packer,
        writer: *Io.Writer,
        manifest: []const u8,
        queue: []const QueueItem,
        bundled: []const QueueItem,
        bins: []const Bin,
    ) Error!void {
        var tar: std.tar.Writer = .{ .underlying_writer = writer };
        const manifest_stat = try self.assertContainedRegularFile("package.json");
        tar.writeFileBytes(package_prefix ++ "package.json", manifest, .{ .mode = fileMode(manifest_stat), .mtime = entry_mtime }) catch |e|
            return self.archiveError("package.json", e);
        self.unpacked_size = std.math.add(u64, self.unpacked_size, @as(u64, manifest.len)) catch
            return self.fail("package unpacked size overflow", .{});
        if (self.prints()) {
            try self.out.writeByte('\n');
            try self.printPacked(@as(u64, manifest.len), "package.json");
        }

        for ([_][]const QueueItem{ queue, bundled }, 0..) |items, group| {
            for (items) |item| {
                const lstat = self.root.statFile(self.io, item.path, .{ .follow_symlinks = false }) catch |e| {
                    if (item.optional) {
                        self.total_files -= 1;
                        continue;
                    }
                    return self.fail("failed to stat file: \"{s}\": {s}", .{ item.path, @errorName(e) });
                };
                if (lstat.kind != .file) {
                    if (item.optional) {
                        self.total_files -= 1;
                        continue;
                    }
                    return self.fail("refusing to pack non-regular file or symlink: \"{s}\"", .{item.path});
                }
                const resolved = self.root.realPathFileAlloc(self.io, item.path, self.arena) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        if (item.optional) {
                            self.total_files -= 1;
                            continue;
                        }
                        return self.fail("failed to resolve path: \"{s}\": {s}", .{ item.path, @errorName(e) });
                    },
                };
                if (!isStrictlyInsideDir(resolved, self.package_dir)) {
                    return self.fail("refusing to pack file outside package root: \"{s}\"", .{item.path});
                }

                const file = self.root.openFile(self.io, item.path, .{}) catch |e| {
                    if (item.optional) {
                        self.total_files -= 1;
                        continue;
                    }
                    return self.fail("failed to open file: \"{s}\": {s}", .{ item.path, @errorName(e) });
                };
                defer file.close(self.io);
                const stat = file.stat(self.io) catch |e| return self.fail("failed to stat file: \"{s}\": {s}", .{ item.path, @errorName(e) });
                if (stat.kind != .file) {
                    return self.fail("refusing to pack non-regular file: \"{s}\"", .{item.path});
                }

                var mode = fileMode(stat);
                if (isPackageBin(bins, item.path)) mode |= 0o111;
                var buffer: [64 * 1024]u8 = undefined;
                var reader = file.reader(self.io, &buffer);
                const entry_path = try std.mem.concat(self.arena, u8, &.{ package_prefix, item.path });
                tar.writeFileStream(entry_path, stat.size, &reader.interface, .{ .mode = mode, .mtime = entry_mtime }) catch |e|
                    return self.archiveError(item.path, e);
                self.unpacked_size = std.math.add(u64, self.unpacked_size, stat.size) catch
                    return self.fail("package unpacked size overflow", .{});
                if (group == 0) try self.printPacked(stat.size, item.path);
            }
        }
        // End of archive: two zero blocks.
        try writer.splatByteAll(0, 1024);
        try self.printBundled();
    }

    fn archiveError(self: *Packer, path: []const u8, e: anyerror) Error {
        return switch (e) {
            error.WriteFailed => error.WriteFailed,
            error.EndOfStream => self.fail("file changed while packing: \"{s}\"", .{path}),
            else => self.fail("failed to archive file: \"{s}\": {s}", .{ path, @errorName(e) }),
        };
    }

    fn printDryRun(self: *Packer, queue: []const QueueItem) Error!void {
        const manifest_stat = try self.assertContainedRegularFile("package.json");
        self.unpacked_size = std.math.add(u64, self.unpacked_size, manifest_stat.size) catch
            return self.fail("package unpacked size overflow", .{});
        if (self.prints()) {
            try self.out.writeByte('\n');
            try self.printPacked(manifest_stat.size, "package.json");
        }
        for (queue) |item| {
            const stat = self.root.statFile(self.io, item.path, .{ .follow_symlinks = false }) catch |e| {
                if (item.optional) {
                    self.total_files -= 1;
                    continue;
                }
                return self.fail("failed to stat file: \"{s}\": {s}", .{ item.path, @errorName(e) });
            };
            if (stat.kind != .file) {
                if (item.optional) {
                    self.total_files -= 1;
                    continue;
                }
                return self.fail("refusing to pack non-regular file or symlink: \"{s}\"", .{item.path});
            }
            const resolved = self.root.realPathFileAlloc(self.io, item.path, self.arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.fail("failed to resolve path: \"{s}\": {s}", .{ item.path, @errorName(e) }),
            };
            if (!isStrictlyInsideDir(resolved, self.package_dir)) {
                return self.fail("refusing to pack file outside package root: \"{s}\"", .{item.path});
            }
            self.unpacked_size = std.math.add(u64, self.unpacked_size, stat.size) catch
                return self.fail("package unpacked size overflow", .{});
            try self.printPacked(stat.size, item.path);
        }
        try self.printBundled();
    }

    fn printPacked(self: *Packer, size: u64, path: []const u8) Error!void {
        if (!self.prints()) return;
        try self.out.print("{s} {f} {s}\n", .{ self.paint("\x1b[1m\x1b[36m", "packed"), Size{ .bytes = size }, path });
    }

    fn printBundled(self: *Packer) Error!void {
        if (!self.prints()) return;
        for (self.bundled_deps.items) |dep| {
            if (dep.was_packed) try self.out.print("{s} {s}\n", .{ self.paint("\x1b[1m\x1b[32m", "bundled"), dep.name });
        }
    }

    fn printIgnored(self: *Packer, exclusion: Exclusion, subpath: []const u8, is_dir: bool) Error!void {
        if (!self.options.verbose) return;
        try self.out.print("{s} [{s}:{s}] {s}{s}\n", .{
            self.paint("\x1b[34m", "ignore"), exclusion.kind, exclusion.pattern, subpath, if (is_dir) "/" else "",
        });
    }

    fn printTarballName(self: *Packer, name: []const u8) Error!void {
        if (self.options.silent) return;
        if (self.prints()) try self.out.writeByte('\n');
        try self.out.print("{s}\n", .{name});
    }

    fn printSummary(self: *Packer, maybe_digests: ?Digests) Error!void {
        if (!self.prints()) return;
        const code = "\x1b[1m\x1b[34m";
        try self.out.print("\n{s}: {d}\n", .{ self.paint(code, "Total files"), self.total_files });
        if (maybe_digests) |digests| {
            var encoded: [88]u8 = undefined;
            _ = std.base64.standard.Encoder.encode(&encoded, &digests.sha512);
            try self.out.print("{s}: {x}\n", .{ self.paint(code, "Shasum"), &digests.sha1 });
            try self.out.print("{s}: sha512-{s}[...]{s}\n", .{ self.paint(code, "Integrity"), encoded[0..13], encoded[encoded.len - 15 ..] });
        }
        try self.out.print("{s}: {f}\n", .{ self.paint(code, "Unpacked size"), Size{ .bytes = self.unpacked_size } });
        if (maybe_digests) |digests| {
            try self.out.print("{s}: {f}\n", .{ self.paint(code, "Packed size"), Size{ .bytes = digests.packed_size } });
        }
        if (self.bundled_count > 0) try self.out.print("{s}: {d}\n", .{ self.paint(code, "Bundled deps"), self.bundled_count });
    }
};

const Size = struct {
    bytes: u64,

    pub fn format(self: Size, writer: *Io.Writer) Io.Writer.Error!void {
        if (self.bytes == 0) return writer.writeAll("0KB");
        if (self.bytes < 512) return writer.print("{d}B", .{self.bytes});
        const suffixes = " KMGTPEZY";
        const magnitude: usize = @intCast(@min(std.math.log2(self.bytes) / comptime std.math.log2(@as(u64, 1000)), suffixes.len - 1));
        const value = @as(f64, @floatFromInt(self.bytes)) / std.math.pow(f64, 1000, @floatFromInt(magnitude));
        const precision: usize = if (std.math.approxEqAbs(f64, value, @trunc(value), 0.100)) 1 else 2;
        try writer.print("{d:.[1]}{[2]c}B", .{ value, precision, suffixes[magnitude] });
    }
};

fn fileMode(stat: Io.File.Stat) u32 {
    if (builtin.os.tag == .windows) return 0o644;
    return @as(u32, stat.permissions.toMode()) & 0o7777;
}

fn joinSubpath(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0) return arena.dupe(u8, name);
    return std.mem.concat(arena, u8, &.{ dir, "/", name });
}

/// Resolves `.` and `..`, keeping a leading and a trailing slash.
fn normalizePath(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    var components = std.mem.tokenizeScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;
        if (std.mem.eql(u8, component, "..") and parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
            parts.items.len -= 1;
            continue;
        }
        try parts.append(arena, component);
    }
    if (parts.items.len == 0) return ".";
    return std.mem.concat(arena, u8, &.{
        if (path[0] == '/') "/" else "",
        try std.mem.join(arena, "/", parts.items),
        if (path[path.len - 1] == '/') "/" else "",
    });
}

/// Ensures a normalized path stays strictly inside the package root.
fn isSafeRelativePackagePath(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return false;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

/// Validates a package/bundled dependency name (`pkg` or `@scope/pkg`) with no traversal.
fn isSafePackageName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/' or name[0] == '\\') return false;
    if (std.mem.indexOfAny(u8, name, "\\:\x00") != null) return false;
    var slash_count: usize = 0;
    var components = std.mem.splitScalar(u8, name, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) {
            return false;
        }
        slash_count += 1;
    }
    if (name[0] == '@') return slash_count == 2;
    return slash_count == 1;
}

/// Validates that a canonicalized file path stays strictly inside `root_dir`.
fn isStrictlyInsideDir(resolved: []const u8, root_dir: []const u8) bool {
    const trimmed_root = std.mem.trimEnd(u8, root_dir, "/\\");
    if (trimmed_root.len == 0) return false;
    if (resolved.len <= trimmed_root.len) return false;
    if (!std.mem.startsWith(u8, resolved, trimmed_root)) return false;
    const sep = resolved[trimmed_root.len];
    return sep == '/' or sep == '\\';
}

/// Validates a package `version` component: forbids ALL path separators, colons, NULs, and `.`/`..`.
fn isSafeVersionPart(value: []const u8) bool {
    if (value.len == 0) return false;
    if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) return false;
    if (std.mem.indexOfAny(u8, value, "/\\:\x00") != null) return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    return true;
}

fn tarballFilename(arena: Allocator, name: []const u8, version: []const u8) Allocator.Error![]const u8 {
    if (name[0] != '@') return std.fmt.allocPrint(arena, "{s}-{s}.tgz", .{ name, version });
    if (std.mem.cutScalar(u8, name[1..], '/')) |parts| {
        return std.fmt.allocPrint(arena, "{s}-{s}-{s}.tgz", .{ parts[0], parts[1], version });
    }
    return std.fmt.allocPrint(arena, "{s}-{s}.tgz", .{ name[1..], version });
}

fn workspaceVersion(lockfile: Value, name: []const u8) ?[]const u8 {
    const workspaces = (lockfile.get("workspaces") orelse return null).asObject() orelse return null;
    for (workspaces.properties.items) |workspace| {
        const workspace_name = workspace.value.getString("name") orelse continue;
        if (std.mem.eql(u8, workspace_name, name)) return workspace.value.getString("version");
    }
    return null;
}

/// `bin` entries are queued up front, so walks skip them.
fn isBinEntry(bins: []const Bin, subpath: []const u8, is_dir: bool) bool {
    for (bins) |bin| {
        if ((bin.type == .dir) == is_dir and std.mem.eql(u8, bin.path, subpath)) return true;
    }
    return false;
}

fn isPackageBin(bins: []const Bin, path: []const u8) bool {
    for (bins) |bin| switch (bin.type) {
        .file => if (std.mem.eql(u8, bin.path, path)) return true,
        .dir => if (std.mem.eql(u8, std.fs.path.dirnamePosix(path) orelse "", bin.path)) return true,
    };
    return false;
}

fn isExcluded(name: []const u8, is_dir: bool, subpath: []const u8, depth: usize, ignores: []const IgnoreFile) ?Exclusion {
    if (depth == 1) {
        // Files that can never be ignored, in the project root only.
        if (isUnconditionallyIncluded(name) or isSpecialFileOrVariant(name, "CHANGELOG")) return null;
        for (root_default_ignore_patterns) |pattern| {
            if (std.mem.eql(u8, pattern, name)) return .{ .pattern = pattern, .kind = "default" };
        }
    }

    var exclusion: ?Exclusion = null;
    // None of the defaults contain slashes, so match against the entry name.
    for (default_ignore_patterns) |default| {
        const pattern, const can_override = default;
        if (glob.match(pattern, name) != .match) continue;
        exclusion = .{ .pattern = pattern, .kind = "default" };
        if (!can_override) return exclusion;
        break;
    }

    // Every ignore file from the package root down to this directory.
    for (ignores) |ignore| {
        var rel = subpath;
        if (ignore.has_rel_path) {
            // Trim the parents of the directory that holds the ignore file.
            for (1..ignore.depth) |_| {
                rel = rel[(std.mem.indexOfScalar(u8, rel, '/') orelse break) + 1 ..];
            }
        }
        for (ignore.patterns) |pattern| {
            if (pattern.dirs_only and !is_dir) continue;
            switch (glob.match(pattern.text, if (pattern.rel_path) rel else name)) {
                .match => exclusion = .{ .pattern = pattern.text, .kind = ignore.kind },
                .negate_no_match => exclusion = null,
                else => {},
            }
        }
    }
    return exclusion;
}

/// Always packed, even when ignored or missing from `files`.
fn isUnconditionallyIncluded(name: []const u8) bool {
    return filenameEql(name, "package.json") or
        isSpecialFileOrVariant(name, "LICENSE") or
        isSpecialFileOrVariant(name, "LICENCE") or
        isSpecialFileOrVariant(name, "README");
}

fn filenameEql(a: []const u8, b: []const u8) bool {
    return if (builtin.os.tag == .linux) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

/// `README` itself or `README.<ext>`.
fn isSpecialFileOrVariant(filename: []const u8, name: []const u8) bool {
    if (filename.len < name.len or !filenameEql(filename[0..name.len], name)) return false;
    return filename.len == name.len or (filename.len > name.len + 1 and filename[name.len] == '.');
}

fn testPack(arena: Allocator, dir: Io.Dir, options: Options, out: *Io.Writer.Allocating, err: *Io.Writer.Allocating) Error!void {
    var environ = std.process.Environ.Map.init(arena);
    var packer: Packer = .{
        .arena = arena,
        .io = std.testing.io,
        .environ = &environ,
        .options = options,
        .out = &out.writer,
        .err = &err.writer,
    };
    packer.options.cwd = dir.realPathFileAlloc(std.testing.io, ".", arena) catch unreachable;
    return packer.run();
}

test "pack writes ignore-filtered files, bins and resolved workspace versions" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    for ([_][]const u8{ "bin", "src/deep" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][2][]const u8{
        .{ "package.json", "{\n  \"name\": \"@acme/tool\",\n  \"version\": \"1.2.3\",\n  \"bin\": \"./bin/cli.js\",\n  \"dependencies\": { \"a\": \"workspace:^\", \"r\": \"catalog:\" },\n}\n" },
        .{ "bun.lock", "{ \"workspaces\": { \"packages/a\": { \"name\": \"a\", \"version\": \"4.5.6\", }, }, \"catalog\": { \"r\": \"^3.0.0\", }, }" },
        .{ ".npmignore", "*.log\n!keep.log\n/src/deep/\n" },
        .{ "bin/cli.js", "cli" },
        .{ "a.log", "ignored" },
        .{ "keep.log", "kept" },
        .{ "src/index.js", "index" },
        .{ "src/deep/x.js", "ignored" },
        .{ ".npmrc", "secret" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    var out = Io.Writer.Allocating.init(arena);
    var err = Io.Writer.Allocating.init(arena);
    try testPack(arena, tmp.dir, .{ .cwd = "", .dry_run = true }, &out, &err);
    try std.testing.expectEqualStrings(
        \\home pack
        \\
        \\packed 134B package.json
        \\packed 3B bin/cli.js
        \\packed 4B keep.log
        \\packed 5B src/index.js
        \\
        \\acme-tool-1.2.3.tgz
        \\
        \\Total files: 4
        \\Unpacked size: 146B
        \\
    , out.written());
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "acme-tool-1.2.3.tgz", .{}));

    try testPack(arena, tmp.dir, .{ .cwd = "" }, &out, &err);
    try std.testing.expectEqualStrings("", err.written());

    const tarball = try tmp.dir.openFile(io, "acme-tool-1.2.3.tgz", .{});
    defer tarball.close(io);
    var file_buffer: [1024]u8 = undefined;
    var file_reader = tarball.reader(io, &file_buffer);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var gzip: std.compress.flate.Decompress = .init(&file_reader.interface, .gzip, window);
    const name_buffers = try arena.create([2][std.fs.max_path_bytes]u8);
    var entries: std.tar.Iterator = .init(&gzip.reader, .{ .file_name_buffer = &name_buffers[0], .link_name_buffer = &name_buffers[1] });
    var names: std.ArrayListUnmanaged(u8) = .empty;
    while (try entries.next()) |entry| {
        try names.print(arena, "{s} {d} {}\n", .{ entry.name, entry.size, entry.mode & 0o111 != 0 });
        if (std.mem.eql(u8, entry.name, "package/package.json")) {
            var contents = Io.Writer.Allocating.init(arena);
            try entries.streamRemaining(entry, &contents.writer);
            try std.testing.expect(std.mem.indexOf(u8, contents.written(), "\"a\": \"^4.5.6\",\n    \"r\": \"^3.0.0\"") != null);
        }
    }
    try std.testing.expectEqualStrings(
        \\package/package.json 136 false
        \\package/bin/cli.js 3 true
        \\package/keep.log 4 false
        \\package/src/index.js 5 false
        \\
    , names.items);
}

test "pack honours files, runs scripts and reports failures" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dist/node_modules/x");
    for ([_][2][]const u8{
        .{ "package.json", "{\"name\":\"x\",\"version\":\"1.0.0\",\"files\":[\"./dist/\",\"!dist/*.map\"],\"scripts\":{\"prepack\":\"echo $npm_lifecycle_event > dist/made\"}}" },
        .{ "dist/a.js", "" },
        .{ "dist/a.map", "" },
        .{ "dist/node_modules/x/i.js", "" },
        .{ "other.js", "" },
        .{ "README.md", "" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

    var out = Io.Writer.Allocating.init(arena);
    var err = Io.Writer.Allocating.init(arena);
    try testPack(arena, tmp.dir, .{ .cwd = "", .dry_run = true }, &out, &err);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "package.json\npacked 0KB README.md\npacked 0KB dist/a.js\npacked 8B dist/made\n\nx-1.0.0.tgz\n\nTotal files: 4\n") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "package.json", .data = "{\"name\":\"../x\",\"version\":\"1.0.0\"}" });
    err.clearRetainingCapacity();
    try std.testing.expectError(error.Reported, testPack(arena, tmp.dir, .{ .cwd = "" }, &out, &err));
    try std.testing.expectEqualStrings("error: package.json `name` and `version` fields must be non-empty strings\n", err.written());
}
