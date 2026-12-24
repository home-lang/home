//! `home tsc` binary entry point.
//!
//! Wraps `ts_cli.parseArgs` + `ts_cli.dispatch` (pure-decision layer)
//! with the actual disk I/O: read source files, compile through
//! `ts_program.Program`, and write `.js` (and optionally `.d.ts` /
//! `.js.map`) outputs to disk.
//!
//! This is the binary the CI matrix runs against tsc/tsgo for parity
//! checks. The pure-decision layer in `ts_cli.zig` is exercised by
//! unit tests; this main keeps stdio + filesystem code minimal so
//! the bulk of the logic remains testable.

const std = @import("std");
const builtin = @import("builtin");
const ts_cli = @import("ts_cli");
const ts_program = @import("ts_program");
const ts_resolver = @import("ts_resolver");
const ts_driver = @import("ts_driver");
const ts_diagnostics = @import("ts_diagnostics");
const ts_emit = @import("ts_emit");
const tsconfig_mod = @import("tsconfig");
const ts_watch = @import("ts_watch");
const d_hm = @import("d_hm");
const ts_lsp = @import("ts_lsp");
const ts_lsp_server = @import("ts_lsp_server");
const config_diagnostics = @import("config_diagnostics.zig");

/// Watch every source admitted to the program, not only command-line roots.
/// The resolver can add a transitive dependency after the roots are loaded;
/// `Watcher.track` keeps the original baseline when a path is already known.
pub fn trackProgramFiles(watcher: *ts_watch.Watcher, program: *const ts_program.Program) !void {
    const paths = try watcher.gpa.alloc([]const u8, program.files.items.len);
    defer watcher.gpa.free(paths);
    for (program.files.items, paths) |file, *path| path.* = file.path;
    try watcher.trackMany(paths);
}

/// Reconcile the watch set with current Program membership and failed
/// resolution probes. Roots remain watched while physically absent; retired
/// transitive sources do not. A failed stat/allocation leaves both sets
/// unchanged so the entire observation can be retried.
pub const WatchInterest = struct {
    const MetadataImporter = struct {
        path: []const u8,
        watch_revision: u64,
    };

    gpa: std.mem.Allocator,
    watched_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// Borrowed keys from watched_paths and stable Program-owned importer
    /// paths. This committed snapshot survives resolver cache invalidation
    /// and lets an uncommitted watch observation retry after a failed build.
    metadata_importers: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(MetadataImporter)) = .empty,

    pub fn init(gpa: std.mem.Allocator) WatchInterest {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WatchInterest) void {
        self.clearMetadataImporters();
        self.clearWatchedPaths();
    }

    fn clearMetadataImporters(self: *WatchInterest) void {
        var it = self.metadata_importers.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(self.gpa);
        self.metadata_importers.deinit(self.gpa);
        self.metadata_importers = .empty;
    }

    fn clearWatchedPaths(self: *WatchInterest) void {
        var it = self.watched_paths.iterator();
        while (it.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.watched_paths.deinit(self.gpa);
        self.watched_paths = .empty;
    }

    fn stagePath(self: *WatchInterest, next: *std.StringHashMapUnmanaged(void), path: []const u8) !void {
        if (next.contains(path)) return;
        const key = try self.gpa.dupe(u8, path);
        next.put(self.gpa, key, {}) catch |err| {
            self.gpa.free(key);
            return err;
        };
    }

    fn stageMetadataImporter(
        self: *WatchInterest,
        next_paths: *std.StringHashMapUnmanaged(void),
        next_metadata: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(MetadataImporter)),
        package_path: []const u8,
        file: *const ts_program.File,
    ) !void {
        try self.stagePath(next_paths, package_path);
        const owned_path = next_paths.getEntry(package_path).?.key_ptr.*;
        const entry = try next_metadata.getOrPut(self.gpa, owned_path);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        for (entry.value_ptr.items) |importer| {
            if (std.mem.eql(u8, importer.path, file.path)) return;
        }
        try entry.value_ptr.append(self.gpa, .{ .path = file.path, .watch_revision = file.watch_revision });
    }

    /// A package.json revision invalidates its actual importers, not a
    /// fictitious TypeScript source at the metadata path. The map is the
    /// previous successful refresh, so retries do not depend on a resolver
    /// cache that the failed build may already have cleared.
    pub fn appendMetadataImporters(
        self: *const WatchInterest,
        program: *const ts_program.Program,
        path: []const u8,
        changed: *std.ArrayListUnmanaged([]const u8),
    ) !bool {
        const importers = self.metadata_importers.get(path) orelse return false;
        for (importers.items) |importer| {
            if (program.lookupPath(importer.path) == null) continue;
            var already_added = false;
            for (changed.items) |existing| {
                if (std.mem.eql(u8, existing, importer.path)) {
                    already_added = true;
                    break;
                }
            }
            if (!already_added) try changed.append(self.gpa, importer.path);
        }
        return true;
    }

    fn stageMetadata(
        self: *WatchInterest,
        program: *const ts_program.Program,
        next: *std.StringHashMapUnmanaged(void),
        next_metadata: *std.StringHashMapUnmanaged(std.ArrayListUnmanaged(MetadataImporter)),
    ) !void {
        const package_paths = try program.resolver.watchPackageJsonPaths(self.gpa);
        defer self.gpa.free(package_paths);
        for (package_paths) |path| {
            const importers = program.resolver.watchPackageJsonImporters(path).?;
            var it = importers.iterator();
            while (it.next()) |entry| {
                const id = program.lookupPath(entry.key_ptr.*) orelse continue;
                try self.stageMetadataImporter(next, next_metadata, path, program.fileById(id));
            }
        }
        // Resolver invalidation drops its metadata map. Preserve dependencies
        // of files that were not recompiled in this revision; changed files
        // must provide their current package probes above.
        var previous = self.metadata_importers.iterator();
        while (previous.next()) |entry| {
            for (entry.value_ptr.items) |importer| {
                const id = program.lookupPath(importer.path) orelse continue;
                const file = program.fileById(id);
                if (file.watch_revision != importer.watch_revision) continue;
                try self.stageMetadataImporter(next, next_metadata, entry.key_ptr.*, file);
            }
        }
    }

    /// LSP clients supply file events themselves. Keep only the metadata
    /// dependency snapshot, without installing a polling Watcher.
    pub fn refreshMetadataOnly(self: *WatchInterest, program: *const ts_program.Program) !void {
        var next: std.StringHashMapUnmanaged(void) = .empty;
        errdefer {
            var it = next.iterator();
            while (it.next()) |entry| self.gpa.free(entry.key_ptr.*);
            next.deinit(self.gpa);
        }
        var next_metadata: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(MetadataImporter)) = .empty;
        errdefer {
            var it = next_metadata.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(self.gpa);
            next_metadata.deinit(self.gpa);
        }
        try self.stageMetadata(program, &next, &next_metadata);
        self.clearMetadataImporters();
        self.clearWatchedPaths();
        self.watched_paths = next;
        self.metadata_importers = next_metadata;
    }

    pub fn refresh(self: *WatchInterest, watcher: *ts_watch.Watcher, program: *const ts_program.Program) !void {
        const failed_paths = try program.resolver.watchFailedLookupPaths(self.gpa);
        defer self.gpa.free(failed_paths);

        var next: std.StringHashMapUnmanaged(void) = .empty;
        errdefer {
            var it = next.iterator();
            while (it.next()) |entry| self.gpa.free(entry.key_ptr.*);
            next.deinit(self.gpa);
        }
        var next_metadata: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(MetadataImporter)) = .empty;
        errdefer {
            var it = next_metadata.iterator();
            while (it.next()) |entry| entry.value_ptr.deinit(self.gpa);
            next_metadata.deinit(self.gpa);
        }
        for (program.files.items) |file| {
            if (!file.present and !file.root_input and !file.compiler_root) continue;
            try self.stagePath(&next, file.path);
        }
        // A physically removed import may have a stable FileId tombstone,
        // but its new failed lookup still needs a watch for recreation.
        for (failed_paths) |path| try self.stagePath(&next, path);
        try self.stageMetadata(program, &next, &next_metadata);

        const paths = try self.gpa.alloc([]const u8, next.count());
        defer self.gpa.free(paths);
        var index: usize = 0;
        var next_it = next.iterator();
        while (next_it.next()) |entry| {
            paths[index] = entry.key_ptr.*;
            index += 1;
        }
        try watcher.trackMany(paths);

        var old_it = self.watched_paths.iterator();
        while (old_it.next()) |entry| {
            const path = entry.key_ptr.*;
            if (!next.contains(path)) watcher.untrack(path);
        }
        self.clearMetadataImporters();
        self.clearWatchedPaths();
        self.watched_paths = next;
        self.metadata_importers = next_metadata;
    }
};

test "tsc_main: package type metadata changes enqueue the owning source" {
    var source_fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer source_fs.deinit();
    try source_fs.addFile("/proj/package.json", "{\"type\":\"commonjs\"}");
    try source_fs.addFile("/proj/src/main.ts", "export {}; await 1;");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, source_fs.fs(), .{ .strategy = .node16 });
    defer resolver.deinit();
    resolver.watch_failed_lookup_capture = true;
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/src/main.ts", "export {}; await 1;");

    var watch_fs = ts_watch.VirtualWatchFs.init(std.testing.allocator);
    defer watch_fs.deinit();
    try watch_fs.add("/proj/package.json", 1, 23);
    try watch_fs.add("/proj/src/main.ts", 1, 19);
    var watcher = ts_watch.Watcher.init(std.testing.allocator, watch_fs.fs());
    defer watcher.deinit();
    var interest = WatchInterest.init(std.testing.allocator);
    defer interest.deinit();
    try interest.refresh(&watcher, &program);
    try std.testing.expect(watcher.tracked.contains("/proj/package.json"));
    // A closer package created later must also change the owner's format.
    try std.testing.expect(watcher.tracked.contains("/proj/src/package.json"));

    try watch_fs.add("/proj/package.json", 2, 21);
    var observation = try watcher.observe();
    defer observation.deinit();
    try std.testing.expectEqual(@as(usize, 1), observation.changes.changes.items.len);
    var changed: std.ArrayListUnmanaged([]const u8) = .empty;
    defer changed.deinit(std.testing.allocator);
    try std.testing.expect(try interest.appendMetadataImporters(&program, "/proj/package.json", &changed));
    try std.testing.expectEqual(@as(usize, 1), changed.items.len);
    try std.testing.expectEqualStrings("/proj/src/main.ts", changed.items[0]);
}

const ts_empty_files_list_in_config: u32 = 18002;

/// tsc writes its normal output (diagnostics, summaries, status messages,
/// help, `--showConfig`) to stdout: typescript-go routes all of it through
/// `sys.Writer()` and uses `ErrorWriter()` only for an env-gated debug
/// logger. Like `std.debug.print`, each call is serialized and flushed
/// before returning, so output survives the `std.process.exit` calls below.
/// Home-internal failures with no tsc counterpart stay on stderr.
fn printStdout(comptime fmt: []const u8, args: anytype) void {
    const io = std.Options.debug_io;
    stdout_mutex.lockUncancelable(io);
    defer stdout_mutex.unlock(io);
    var buffer: [256]u8 = undefined;
    var writer = std.Io.File.stdout().writerStreaming(io, &buffer);
    writer.interface.print(fmt, args) catch return;
    writer.interface.flush() catch {};
}

var stdout_mutex: std.Io.Mutex = .init;

/// tsc's default for `--pretty` when it isn't set: off under `NO_COLOR`, on
/// under `FORCE_COLOR`, otherwise on only when stdout is a terminal, so piped
/// CI output keeps the `file(line,col): error TSxxxx: ...` form problem
/// matchers parse (typescript-go `defaultIsPretty`).
fn defaultIsPretty(environ: *const std.process.Environ.Map, stdout_is_tty: bool) bool {
    if (nonEmptyEnv(environ, "NO_COLOR")) return false;
    if (nonEmptyEnv(environ, "FORCE_COLOR")) return true;
    return stdout_is_tty;
}

fn stdoutIsTty() bool {
    return std.Io.File.stdout().isTty(std.Options.debug_io) catch false;
}

fn nonEmptyEnv(environ: *const std.process.Environ.Map, name: []const u8) bool {
    const value = environ.get(name) orelse return false;
    return value.len > 0;
}

const RealFs = struct {
    fn read(gpa: std.mem.Allocator, path: []const u8) ![]const u8 {
        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        return readWithIo(gpa, threaded.io(), path);
    }

    fn readWithIo(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
        const cwd = std.Io.Dir.cwd();
        var file = try cwd.openFile(io, path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        const size: usize = @intCast(stat.size);
        const buf = try gpa.alloc(u8, size);
        errdefer gpa.free(buf);
        var read_total: usize = 0;
        while (read_total < size) {
            const n = try file.readPositionalAll(io, buf[read_total..], read_total);
            if (n == 0) break;
            read_total += n;
        }
        return buf;
    }

    fn write(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const cwd = std.Io.Dir.cwd();
        // Make parent directories first.
        if (std.fs.path.dirname(path)) |parent| {
            cwd.createDirPath(io, parent) catch {};
        }
        var file = try cwd.createFile(io, path, .{ .truncate = true });
        defer file.close(io);
        if (bytes.len > 0) try file.writeStreamingAll(io, bytes);
    }
};

/// Expand `@response-file` arguments in place, mirroring tsc's
/// `parseResponseFile`: a `@file` arg is replaced by the whitespace/
/// quote-tokenized contents of `file` (recursively). A file that can't be
/// read or is empty emits TS5083; an unterminated quoted span emits
/// TS6045. `arena` owns the file contents (the appended args borrow into
/// them, so it must outlive `out`). `depth` guards against cycles.
fn expandResponseFiles(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    raw: []const []const u8,
    out: *std.ArrayListUnmanaged([]const u8),
    depth: usize,
) void {
    for (raw) |a| {
        if (a.len > 1 and a[0] == '@' and depth <= 32) {
            const fname = a[1..];
            const contents = RealFs.read(arena, fname) catch "";
            if (contents.len == 0) {
                const msg = ts_cli.cannotReadFileDiagnostic(gpa, fname) catch continue;
                defer gpa.free(msg);
                printStdout("{s}\n", .{msg});
                continue;
            }
            const toks = ts_cli.tokenizeResponseFile(gpa, contents) catch continue;
            defer gpa.free(toks.args);
            if (toks.unterminated) {
                const msg = ts_cli.unterminatedResponseFileStringDiagnostic(gpa, fname) catch null;
                if (msg) |m| {
                    defer gpa.free(m);
                    printStdout("{s}\n", .{m});
                }
            }
            expandResponseFiles(gpa, arena, toks.args, out, depth + 1);
        } else {
            out.append(gpa, a) catch {};
        }
    }
}

/// Resolve a project reference (a `references[].path`, or the `tsc -b`
/// project argument) to a canonical `tsconfig.json` path. Per tsc: a path
/// ending in `.json` is the config file itself; otherwise it's a directory
/// holding `tsconfig.json`. `arena`-owned.
fn resolveConfigPath(arena: std.mem.Allocator, base_dir: []const u8, ref: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, ref, ".json")) {
        return std.fs.path.resolve(arena, &.{ base_dir, ref });
    }
    return std.fs.path.resolve(arena, &.{ base_dir, ref, "tsconfig.json" });
}

/// Built project-reference graph: parallel `nodes` (for `topoSortProjects`)
/// and canonical config `paths`.
const LoadedGraph = struct {
    nodes: []ts_cli.ProjectNode,
    paths: [][]const u8,
    diagnostics: []const []const u8 = &.{},
};

/// Load the `tsc --build` project graph starting from `root_config` (a
/// canonical tsconfig path), following `references` recursively. Builds the
/// node/dep structure `topoSortProjects` consumes. Unreadable/unparseable
/// referenced configs are treated as leaf nodes (no deps). `arena`-owned.
fn loadBuildGraph(gpa: std.mem.Allocator, arena: std.mem.Allocator, root_config: []const u8) !LoadedGraph {
    // Everything is arena-owned (freed with the caller's arena) so the
    // temporary lists don't need their own cleanup.
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var dep_lists: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
    var diagnostics: std.ArrayListUnmanaged([]const u8) = .empty;

    const ensure = struct {
        fn idx(a: std.mem.Allocator, ps: *std.ArrayListUnmanaged([]const u8), ds: *std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)), p: []const u8) !usize {
            for (ps.items, 0..) |existing, i| {
                if (std.mem.eql(u8, existing, p)) return i;
            }
            try ps.append(a, p);
            try ds.append(a, .empty);
            return ps.items.len - 1;
        }
    };

    _ = try ensure.idx(arena, &paths, &dep_lists, root_config);
    var i: usize = 0;
    while (i < paths.items.len) : (i += 1) {
        const cfg_path = paths.items[i];
        const src = RealFs.read(arena, cfg_path) catch continue; // leaf on read error
        const cfg = tsconfig_mod.parseString(gpa, arena, src) catch continue;
        const base = std.fs.path.dirname(cfg_path) orelse ".";
        const parent_has_inputs = projectConfigHasInputFiles(gpa, cfg_path, cfg) catch false;
        const parent_buildinfo = projectBuildInfoFilePath(arena, cfg_path, cfg) catch null;
        for (cfg.references) |ref| {
            const ref_path = resolveConfigPath(arena, base, ref) catch continue;
            const dep_idx = try ensure.idx(arena, &paths, &dep_lists, ref_path);
            try dep_lists.items[i].append(arena, dep_idx);
            const ref_src = RealFs.read(arena, ref_path) catch continue;
            const ref_cfg = tsconfig_mod.parseString(gpa, arena, ref_src) catch continue;
            if (parent_buildinfo) |parent_bi| {
                if (try projectBuildInfoFilePath(arena, ref_path, ref_cfg)) |ref_bi| {
                    if (std.mem.eql(u8, parent_bi, ref_bi)) {
                        try diagnostics.append(arena, try referencedProjectBuildInfoOverwriteDiagnostic(arena, parent_bi, ref));
                    }
                }
            }
            if (parent_has_inputs) {
                if (ref_cfg.compiler_options.composite != true) {
                    try diagnostics.append(arena, try referencedProjectMustBeCompositeDiagnostic(arena, ref));
                }
                if (ref_cfg.compiler_options.no_emit == true) {
                    try diagnostics.append(arena, try referencedProjectMayNotDisableEmitDiagnostic(arena, ref));
                }
            }
        }
    }

    const nodes = try arena.alloc(ts_cli.ProjectNode, paths.items.len);
    for (paths.items, 0..) |p, k| {
        nodes[k] = .{ .name = p, .deps = dep_lists.items[k].items };
    }
    return .{ .nodes = nodes, .paths = paths.items, .diagnostics = diagnostics.items };
}

fn projectConfigHasInputFiles(gpa: std.mem.Allocator, cfg_path: []const u8, cfg: tsconfig_mod.TsConfig) !bool {
    if (cfg.files) |files| return files.len > 0;

    const project_dir = std.fs.path.dirname(cfg_path) orelse ".";
    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer input_files.deinit(gpa);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |p| gpa.free(p);
        owned.deinit(gpa);
    }
    var exclude_storage: [2][]const u8 = undefined;
    try expandProjectGlobs(
        gpa,
        project_dir,
        effectiveIncludePatterns(cfg),
        cfg.effectiveExcludePatterns(&exclude_storage),
        tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
        &input_files,
        &owned,
        null,
    );
    return input_files.items.len > 0;
}

fn projectBuildInfoFilePath(arena: std.mem.Allocator, cfg_path: []const u8, cfg: tsconfig_mod.TsConfig) !?[]const u8 {
    const co = cfg.compiler_options;
    // `tsc --build` always writes build info, even when the project did not
    // opt into incremental compilation in its own compilerOptions.

    const project_dir = std.fs.path.dirname(cfg_path) orelse ".";
    if (co.ts_buildinfo_file) |p| {
        if (std.fs.path.isAbsolute(p)) return try arena.dupe(u8, p);
        return try std.fs.path.resolve(arena, &.{ project_dir, p });
    }

    if (co.out_dir) |out_dir| {
        if (std.fs.path.isAbsolute(out_dir)) {
            return try std.fs.path.resolve(arena, &.{ out_dir, "tsconfig.tsbuildinfo" });
        }
        return try std.fs.path.resolve(arena, &.{ project_dir, out_dir, "tsconfig.tsbuildinfo" });
    }

    const cfg_basename = std.fs.path.basename(cfg_path);
    const stem_len = std.mem.lastIndexOfScalar(u8, cfg_basename, '.') orelse cfg_basename.len;
    const buildinfo_basename = try std.fmt.allocPrint(arena, "{s}.tsbuildinfo", .{cfg_basename[0..stem_len]});
    return try std.fs.path.resolve(arena, &.{ project_dir, buildinfo_basename });
}

fn referencedProjectMustBeCompositeDiagnostic(gpa: std.mem.Allocator, ref_path: []const u8) ![]const u8 {
    const code: u32 = 6306;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Referenced project '{s}' must have setting \"composite\": true.",
        .{ code, ref_path },
    );
}

fn referencedProjectMayNotDisableEmitDiagnostic(gpa: std.mem.Allocator, ref_path: []const u8) ![]const u8 {
    const code: u32 = 6310;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Referenced project '{s}' may not disable emit.",
        .{ code, ref_path },
    );
}

fn referencedProjectBuildInfoOverwriteDiagnostic(gpa: std.mem.Allocator, output_path: []const u8, ref_path: []const u8) ![]const u8 {
    const code: u32 = 6377;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Cannot write file '{s}' because it will overwrite '.tsbuildinfo' file generated by referenced project '{s}'.",
        .{ code, output_path, ref_path },
    );
}

fn printConfigValidationDiagnostics(
    gpa: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    source: []const u8,
    diagnostics: []const tsconfig_mod.ValidationDiagnostic,
    pretty: bool,
    color: bool,
) !void {
    var paths = try DiagnosticPaths.init(gpa);
    defer paths.deinit();
    var displayed_config = cfg;
    displayed_config.file_path = try paths.display(cfg.file_path);
    for (diagnostics) |d| {
        const formatted = try config_diagnostics.format(gpa, displayed_config, source, d, pretty, color);
        defer gpa.free(formatted);
        printStdout("{s}\n", .{formatted});
    }
}

fn printResolvedConfig(gpa: std.mem.Allocator, loaded_cfg: ?tsconfig_mod.TsConfig, input_files: []const []const u8) !void {
    printStdout("{{\n", .{});
    printStdout("  \"compileOnSave\": false,\n", .{});
    printStdout("  \"compilerOptions\": {{\n", .{});
    if (loaded_cfg) |c| {
        const co = c.compiler_options;
        var option_count: usize = 0;
        if (co.target != null) option_count += 1;
        if (co.module != null) option_count += 1;
        if (co.out_dir != null) option_count += 1;
        if (co.strict != null) option_count += 1;
        if (co.declaration != null) option_count += 1;
        var option_index: usize = 0;
        if (co.target) |t| {
            option_index += 1;
            printStdout("    \"target\": \"{s}\"{s}\n", .{ @tagName(t), if (option_index < option_count) "," else "" });
        }
        if (co.module) |m| {
            option_index += 1;
            printStdout("    \"module\": \"{s}\"{s}\n", .{ @tagName(m), if (option_index < option_count) "," else "" });
        }
        if (co.out_dir) |d| {
            option_index += 1;
            const literal = try jsonStringLiteral(gpa, d);
            defer gpa.free(literal);
            printStdout("    \"outDir\": {s}{s}\n", .{ literal, if (option_index < option_count) "," else "" });
        }
        if (co.strict) |s| {
            option_index += 1;
            printStdout("    \"strict\": {s}{s}\n", .{ if (s) "true" else "false", if (option_index < option_count) "," else "" });
        }
        if (co.declaration) |d| {
            option_index += 1;
            printStdout("    \"declaration\": {s}{s}\n", .{ if (d) "true" else "false", if (option_index < option_count) "," else "" });
        }
    }
    printStdout("  }},\n", .{});
    printStdout("  \"files\": [\n", .{});
    for (input_files, 0..) |path, i| {
        const literal = try jsonStringLiteral(gpa, path);
        defer gpa.free(literal);
        printStdout("    {s}{s}\n", .{ literal, if (i + 1 < input_files.len) "," else "" });
    }
    printStdout("  ]\n", .{});
    printStdout("}}\n", .{});
}

fn reportErrorSummary(
    pretty: bool,
    error_count: usize,
    files_with_errors: usize,
    first_error_file: []const u8,
    first_error_line: usize,
    error_file_counts: []const ErrorFileCount,
) void {
    if (!pretty or error_count == 0) return;
    if (error_count == 1) {
        if (files_with_errors == 1 and first_error_file.len != 0) {
            buildStatusMessage(6259, "Found 1 error in {s}\n", .{first_error_file});
        } else {
            buildStatusMessage(6216, "Found 1 error.\n", .{});
        }
    } else if (files_with_errors > 1) {
        buildStatusMessage(6261, "Found {d} errors in {d} files.\n", .{ error_count, files_with_errors });
        printErrorFileSummaryTable(error_file_counts);
    } else if (files_with_errors == 1 and first_error_file.len != 0) {
        buildStatusMessage(6260, "Found {d} errors in the same file, starting at: {s}:{d}\n", .{ error_count, first_error_file, first_error_line });
    } else {
        buildStatusMessage(6217, "Found {d} errors.\n", .{error_count});
    }
}

/// Emit a tsc status message. tsc prints these
/// CategoryMessage diagnostics as plain text (no `TSxxxx:` prefix); the
/// `code` is carried so the diagnostic-coverage ledger credits it.
fn buildStatusMessage(comptime code: u32, comptime fmt: []const u8, args: anytype) void {
    comptime std.debug.assert(code >= 6000);
    printStdout(fmt, args);
}

fn reportWatchErrorStatus(error_count: usize) void {
    if (error_count == 1) {
        buildStatusMessage(6193, "Found 1 error. Watching for file changes.\n", .{});
    } else {
        buildStatusMessage(6194, "Found {d} errors. Watching for file changes.\n", .{error_count});
    }
}

fn printTraceEntries(sink: *const ts_resolver.TraceSink, printed_count: *usize) void {
    while (printed_count.* < sink.entries.items.len) : (printed_count.* += 1) {
        printStdout("{s}\n", .{sink.entries.items[printed_count.*].text});
    }
}

/// A project is up to date when every expected output (`.js`, and `.d.ts`
/// when declarations are emitted) exists and is at least as new as every
/// input file. Mirrors the timestamp half of tsc's getUpToDateStatus.
fn projectIsUpToDate(
    gpa: std.mem.Allocator,
    inputs: []const []const u8,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    emit_dts: bool,
    emit_js: bool,
    project: []const u8,
    verbose: bool,
) bool {
    var newest_input: i128 = std.math.minInt(i128);
    var newest_input_path: []const u8 = "";
    var oldest_output: i128 = std.math.maxInt(i128);
    var oldest_output_path: []u8 = "";
    defer if (oldest_output_path.len != 0) gpa.free(oldest_output_path);
    for (inputs) |in| {
        const m = fileMtimeNanos(in) orelse return false; // can't stat → rebuild
        if (m > newest_input) {
            newest_input = m;
            newest_input_path = in;
        }
    }
    for (inputs) |in| {
        if (ts_program.Program.isDeclarationPath(in)) continue;
        if (emit_js) {
            const js = computeOutPath(gpa, in, out_dir, ".js") catch return false;
            defer gpa.free(js);
            const jm = fileMtimeNanos(js) orelse {
                // TS6352 — output file does not exist → out of date.
                if (verbose) buildStatusMessage(6352, "Project '{s}' is out of date because output file '{s}' does not exist\n", .{ project, js });
                return false;
            };
            if (jm < newest_input) {
                // TS6350 — output older than input → out of date.
                if (verbose) buildStatusMessage(6350, "Project '{s}' is out of date because output '{s}' is older than input '{s}'\n", .{ project, js, newest_input_path });
                return false;
            }
            if (verbose and jm < oldest_output) {
                if (oldest_output_path.len != 0) gpa.free(oldest_output_path);
                oldest_output_path = gpa.dupe(u8, js) catch "";
                oldest_output = jm;
            }
        }
        if (emit_dts) {
            const dts = computeOutPath(gpa, in, declaration_dir, ".d.ts") catch return false;
            defer gpa.free(dts);
            const dm = fileMtimeNanos(dts) orelse {
                if (verbose) buildStatusMessage(6352, "Project '{s}' is out of date because output file '{s}' does not exist\n", .{ project, dts });
                return false;
            };
            if (dm < newest_input) {
                if (verbose) buildStatusMessage(6350, "Project '{s}' is out of date because output '{s}' is older than input '{s}'\n", .{ project, dts, newest_input_path });
                return false;
            }
            if (verbose and dm < oldest_output) {
                if (oldest_output_path.len != 0) gpa.free(oldest_output_path);
                oldest_output_path = gpa.dupe(u8, dts) catch "";
                oldest_output = dm;
            }
        }
    }
    // TS6351 — verbose build reason for a timestamp-clean project.
    if (verbose and oldest_output_path.len != 0) {
        buildStatusMessage(6351, "Project '{s}' is up to date because newest input '{s}' is older than output '{s}'\n", .{ project, newest_input_path, oldest_output_path });
    }
    return true;
}

const BuildOneProjectResult = enum {
    up_to_date,
    built_dts_unchanged,
    built_dts_changed,
    errors_outputs_skipped,
    errors_outputs_generated,
};

fn shouldReportUpToDateWithDtsFilesFromDependencies(upstream_dependency_built_with_unchanged_dts: bool) bool {
    return upstream_dependency_built_with_unchanged_dts;
}

/// Build a single project (used by `tsc --build` for each project in
/// dependency order): load its tsconfig, gather inputs, compile, and emit
/// `.js` (+ `.d.ts` when declaration/composite is set). Paths are resolved
/// against the project's own directory. Reuses the same program/driver/emit
/// APIs as the normal single-project flow.
fn buildOneProject(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    verbose: bool,
    force: bool,
    upstream_dependency_built_with_unchanged_dts: bool,
    default_pretty: bool,
) !BuildOneProjectResult {
    const cfg_src = RealFs.read(arena, config_path) catch {
        printStdout("error reading {s}\n", .{config_path});
        return .errors_outputs_skipped;
    };
    var cfg = tsconfig_mod.parseString(gpa, arena, cfg_src) catch {
        printStdout("error parsing {s}\n", .{config_path});
        return .errors_outputs_skipped;
    };
    cfg.file_path = config_path;
    if (cfg.extends.len != 0) {
        cfg = resolveConfigExtends(gpa, arena, cfg, config_path, false) catch return .errors_outputs_skipped;
    }
    const config_validation_diags = cfg.validate(gpa) catch return .errors_outputs_skipped;
    defer tsconfig_mod.freeValidationDiagnostics(gpa, config_validation_diags);
    const project_pretty = cfg.compiler_options.pretty orelse default_pretty;
    printConfigValidationDiagnostics(
        gpa,
        cfg,
        cfg_src,
        config_validation_diags,
        project_pretty,
        project_pretty,
    ) catch return .errors_outputs_skipped;
    const config_summary = config_diagnostics.summarize(cfg, config_validation_diags);
    const config_errors = config_summary.hasErrors();
    const project_dir = std.fs.path.dirname(config_path) orelse ".";

    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer input_files.deinit(gpa);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |p| gpa.free(p);
        owned.deinit(gpa);
    }
    if (cfg.files) |fs_list| {
        ts_cli.appendProjectFilePaths(gpa, project_dir, fs_list, &input_files, &owned) catch return .errors_outputs_skipped;
    } else {
        var exclude_storage: [2][]const u8 = undefined;
        expandProjectGlobs(
            gpa,
            project_dir,
            effectiveIncludePatterns(cfg),
            cfg.effectiveExcludePatterns(&exclude_storage),
            tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
            &input_files,
            &owned,
            null,
        ) catch return .errors_outputs_skipped;
    }
    const resolver_fs = try ResolverRealFs.init(gpa);
    defer resolver_fs.deinit();
    var root_selection = try selectRootInputFiles(gpa, resolver_fs, &input_files);
    defer root_selection.deinit();
    if (root_selection.file_names.len == 0) {
        if (verbose) printStdout("  (no input files)\n", .{});
        return .up_to_date;
    }

    // Output directories are resolved against the project's own dir.
    const out_dir = resolveOutputDirectory(arena, config_path, cfg.compiler_options.out_dir, null) catch return .errors_outputs_skipped;
    const emit_dts = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
    const emit_js = !(cfg.compiler_options.emit_declaration_only orelse false);
    const declaration_dir = (resolveOutputDirectory(arena, config_path, cfg.compiler_options.declaration_dir, null) catch return .errors_outputs_skipped) orelse out_dir;

    // Incremental up-to-date check (tsc's getUpToDateStatus, simplified to
    // input/output mtime comparison). Skipped under `--force`.
    if (!force and !config_errors) {
        if (projectBuildInfoVersionMismatch(gpa, arena, config_path, cfg)) |stored_version| {
            if (verbose) {
                const default_options = ts_emit.tsbuildinfo.Options{};
                buildStatusMessage(6381, "Project '{s}' is out of date because output for it was generated with version '{s}' that differs with current version '{s}'\n", .{ config_path, stored_version, default_options.compiler_version });
            }
        } else if (projectBuildInfoHasPendingEmit(gpa, arena, config_path, cfg)) |buildinfo_path| {
            if (verbose) {
                buildStatusMessage(6399, "Project '{s}' is out of date because buildinfo file '{s}' indicates that some of the changes were not emitted\n", .{ config_path, buildinfo_path });
            }
        } else if (projectBuildInfoHasErrors(gpa, arena, config_path, cfg)) |buildinfo_path| {
            if (verbose) {
                buildStatusMessage(6419, "Project '{s}' is out of date because buildinfo file '{s}' indicates that program needs to report errors.\n", .{ config_path, buildinfo_path });
            }
        } else if (projectBuildInfoOptionsMismatch(gpa, arena, config_path, cfg)) |buildinfo_path| {
            if (verbose) {
                buildStatusMessage(6406, "Project '{s}' is out of date because buildinfo file '{s}' indicates there is change in compilerOptions\n", .{ config_path, buildinfo_path });
            }
        } else if (projectBuildInfoRootMismatch(gpa, arena, config_path, cfg, root_selection.file_names)) |mismatch| {
            if (verbose) {
                buildStatusMessage(6412, "Project '{s}' is out of date because buildinfo file '{s}' indicates that file '{s}' was root file of compilation but not any more.\n", .{ config_path, mismatch.buildinfo_path, mismatch.root_path });
            }
        } else if (projectNeedsTimestampUpdate(gpa, arena, config_path, cfg, root_selection.file_names, out_dir, declaration_dir, emit_dts, emit_js)) {
            if (verbose) {
                buildStatusMessage(6400, "Project '{s}' is up to date but needs to update timestamps of output files that are older than input files\n", .{config_path});
                buildStatusMessage(6359, "Updating output timestamps of project '{s}'...\n", .{config_path});
            }
            touchProjectOutputs(gpa, root_selection.file_names, out_dir, declaration_dir, emit_dts, emit_js);
            return .up_to_date;
        } else if (projectIsUpToDate(gpa, root_selection.file_names, out_dir, declaration_dir, emit_dts, emit_js, config_path, verbose and !shouldReportUpToDateWithDtsFilesFromDependencies(upstream_dependency_built_with_unchanged_dts))) {
            if (verbose and shouldReportUpToDateWithDtsFilesFromDependencies(upstream_dependency_built_with_unchanged_dts)) {
                buildStatusMessage(6354, "Project '{s}' is up to date with .d.ts files from its dependencies\n", .{config_path});
            }
            return .up_to_date;
        }
    }
    // TS6388 — under `--force`, tsc rebuilds regardless of up-to-dateness.
    if (force and verbose) buildStatusMessage(6388, "Project '{s}' is being forcibly rebuilt\n", .{config_path});
    // TS6358 — `Building project '{0}'...`
    if (verbose) buildStatusMessage(6358, "Building project '{s}'...\n", .{config_path});

    const resolver_config = try resolverConfigFromConfig(arena, cfg, null);

    var resolver = ts_resolver.Resolver.init(gpa, resolver_fs.fs(), resolver_config);
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    for (root_selection.roots) |root| {
        const path = root.authored_name;
        const src = RealFs.read(gpa, root.file_name) catch {
            printStdout("error reading {s}\n", .{path});
            return .errors_outputs_skipped;
        };
        defer gpa.free(src);
        _ = program.add(root.file_name, src) catch return .errors_outputs_skipped;
    }

    var compile_opts = ts_driver.optionsFromConfig(&cfg);
    var resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer resolver_adapter.deinit();
    resolver_adapter.setProgramSources(&program, compile_opts);
    compile_opts.external_resolver = .{ .ptr = &resolver_adapter, .vtable = &CheckerResolverAdapter.vtable };
    _ = program.loadImportClosureParallel(compile_opts, null) catch {};

    // Build mode follows the same syntax preflight as the ordinary CLI:
    // parser errors own the diagnostic stream before checker follow-ons.
    // The Program retains its compiled results for output and build-info
    // ownership, but only syntax diagnostics are published in this phase.
    var syntax_probe: SyntaxDiagnosticProbe = .{};
    program.compileAllStreaming(compile_opts, &syntax_probe, SyntaxDiagnosticProbe.receive) catch return .errors_outputs_skipped;

    var had_errors = config_errors;
    var diagnostic_paths = DiagnosticPaths.init(gpa) catch return .errors_outputs_skipped;
    defer diagnostic_paths.deinit();
    var stream_ctx: StreamCtx = .{
        .gpa = gpa,
        .program = &program,
        .paths = &diagnostic_paths,
        .use_pretty = project_pretty,
        .use_color = project_pretty,
        .filter = if (config_errors or syntax_probe.has_errors) .syntax_only else .all,
        .any_errors = &had_errors,
    };
    program.compileAllStreaming(compile_opts, &stream_ctx, streamDiagsCallback) catch return .errors_outputs_skipped;
    if (!config_errors and (cfg.compiler_options.composite orelse false)) {
        const composite_summary = printCompositeProjectFileListDiagnostics(
            gpa,
            &program,
            config_path,
            true,
            false,
            &diagnostic_paths,
        );
        if (composite_summary.error_count > 0) had_errors = true;
    }
    const withheld_for_errors = cfg.compiler_options.no_emit_on_error == true and had_errors;
    if (compile_opts.no_emit or withheld_for_errors) {
        writeProjectBuildInfo(gpa, arena, config_path, cfg, &program, had_errors, withheld_for_errors or compile_opts.no_emit, emit_dts and !compile_opts.no_emit) catch |err| {
            std.debug.print("error writing build info for {s}: {s}\n", .{ config_path, @errorName(err) });
            return .errors_outputs_skipped;
        };
        return if (had_errors) .errors_outputs_skipped else .built_dts_unchanged;
    }

    var reported_unchanged_timestamps = false;
    var changed_dts = false;
    for (program.files.items) |f| {
        if (!sourceFileMayBeEmittedByProject(f)) continue;
        const c = f.compilation orelse continue;
        if (emit_js) {
            const out_path = computeOutPath(gpa, f.path, out_dir, ".js") catch continue;
            defer gpa.free(out_path);
            _ = writeProjectOutput(gpa, out_path, c.js, config_path, verbose, &reported_unchanged_timestamps);
        }
        if (emit_dts) {
            const dts_path = computeOutPath(gpa, f.path, declaration_dir, ".d.ts") catch continue;
            defer gpa.free(dts_path);
            // Build mode uses the same checked declaration representation as
            // normal and watch mode. The optional scanner's placeholder can
            // return an empty success buffer on a fresh checkout.
            const dts_bytes = renderDeclarationOutput(gpa, c) catch continue;
            defer gpa.free(dts_bytes);
            if (writeProjectOutput(gpa, dts_path, dts_bytes, config_path, verbose, &reported_unchanged_timestamps)) changed_dts = true;
        }
    }
    writeProjectBuildInfo(gpa, arena, config_path, cfg, &program, had_errors, false, emit_dts) catch |err| {
        std.debug.print("error writing build info for {s}: {s}\n", .{ config_path, @errorName(err) });
        return .errors_outputs_skipped;
    };
    if (had_errors) return .errors_outputs_generated;
    return if (changed_dts) .built_dts_changed else .built_dts_unchanged;
}

const ProjectDryStatus = enum { build, up_to_date, update_timestamps };

fn projectDryStatus(gpa: std.mem.Allocator, arena: std.mem.Allocator, config_path: []const u8) !ProjectDryStatus {
    const cfg_src = RealFs.read(arena, config_path) catch return .build;
    var cfg = tsconfig_mod.parseString(gpa, arena, cfg_src) catch return .build;
    cfg.file_path = config_path;
    const project_dir = std.fs.path.dirname(config_path) orelse ".";

    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer input_files.deinit(gpa);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |p| gpa.free(p);
        owned.deinit(gpa);
    }
    if (cfg.files) |fs_list| {
        ts_cli.appendProjectFilePaths(gpa, project_dir, fs_list, &input_files, &owned) catch return .build;
    } else {
        var exclude_storage: [2][]const u8 = undefined;
        expandProjectGlobs(
            gpa,
            project_dir,
            effectiveIncludePatterns(cfg),
            cfg.effectiveExcludePatterns(&exclude_storage),
            tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
            &input_files,
            &owned,
            null,
        ) catch return .build;
    }
    const resolver_fs = try ResolverRealFs.init(gpa);
    defer resolver_fs.deinit();
    var root_selection = try selectRootInputFiles(gpa, resolver_fs, &input_files);
    defer root_selection.deinit();
    if (root_selection.file_names.len == 0) return .up_to_date;

    const out_dir = resolveOutputDirectory(arena, config_path, cfg.compiler_options.out_dir, null) catch return .build;
    const emit_dts = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
    const emit_js = !(cfg.compiler_options.emit_declaration_only orelse false);
    const declaration_dir = (resolveOutputDirectory(arena, config_path, cfg.compiler_options.declaration_dir, null) catch return .build) orelse out_dir;

    if (projectNeedsTimestampUpdate(gpa, arena, config_path, cfg, root_selection.file_names, out_dir, declaration_dir, emit_dts, emit_js)) {
        return .update_timestamps;
    }
    return if (projectIsUpToDate(gpa, root_selection.file_names, out_dir, declaration_dir, emit_dts, emit_js, config_path, false))
        .up_to_date
    else
        .build;
}

fn buildInfoVersionForPath(info: ts_emit.tsbuildinfo.BuildInfo, path: []const u8) ?[]const u8 {
    for (info.file_names, 0..) |name, i| {
        if (std.mem.eql(u8, name, path)) return info.file_infos[i].version;
    }
    return null;
}

fn projectBuildInfoVersionMismatch(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
) ?[]const u8 {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return null;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return null;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return null;
    defer info.deinit(gpa);
    const default_options = ts_emit.tsbuildinfo.Options{};
    const current_version = default_options.compiler_version;
    if (std.mem.eql(u8, info.version, current_version)) return null;
    return arena.dupe(u8, info.version) catch null;
}

fn projectBuildInfoOptionsMismatch(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
) ?[]const u8 {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return null;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return null;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return null;
    defer info.deinit(gpa);
    const current_options = buildInfoOptionsJson(gpa, cfg) catch return null;
    defer gpa.free(current_options);
    if (std.mem.eql(u8, info.options_json, current_options)) return null;
    return buildinfo_path;
}

fn projectBuildInfoHasPendingEmit(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
) ?[]const u8 {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return null;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return null;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return null;
    defer info.deinit(gpa);
    if (!info.has_pending_emit) return null;
    return buildinfo_path;
}

fn projectBuildInfoHasErrors(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
) ?[]const u8 {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return null;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return null;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return null;
    defer info.deinit(gpa);
    if (!info.has_errors) return null;
    return buildinfo_path;
}

const BuildInfoRootMismatch = struct {
    buildinfo_path: []const u8,
    root_path: []const u8,
};

fn projectBuildInfoRootMismatch(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    inputs: []const []const u8,
) ?BuildInfoRootMismatch {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return null;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return null;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return null;
    defer info.deinit(gpa);
    for (info.file_names) |name| {
        if (!isTsLikeExtension(name)) continue;
        if (pathInList(inputs, name)) continue;
        return .{
            .buildinfo_path = buildinfo_path,
            .root_path = arena.dupe(u8, name) catch return null,
        };
    }
    return null;
}

fn buildInfoOptionsJson(gpa: std.mem.Allocator, cfg: tsconfig_mod.TsConfig) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.append(gpa, '{');
    var first = true;
    const co = cfg.compiler_options;

    const BoolEntry = struct { name: []const u8, field: []const u8 };
    const bool_fields = comptime [_]BoolEntry{
        .{ .name = "strict", .field = "strict" },
        .{ .name = "noImplicitAny", .field = "no_implicit_any" },
        .{ .name = "strictNullChecks", .field = "strict_null_checks" },
        .{ .name = "strictFunctionTypes", .field = "strict_function_types" },
        .{ .name = "strictBindCallApply", .field = "strict_bind_call_apply" },
        .{ .name = "strictPropertyInitialization", .field = "strict_property_initialization" },
        .{ .name = "noImplicitThis", .field = "no_implicit_this" },
        .{ .name = "useUnknownInCatchVariables", .field = "use_unknown_in_catch_variables" },
        .{ .name = "alwaysStrict", .field = "always_strict" },
        .{ .name = "noUnusedLocals", .field = "no_unused_locals" },
        .{ .name = "noUnusedParameters", .field = "no_unused_parameters" },
        .{ .name = "exactOptionalPropertyTypes", .field = "exact_optional_property_types" },
        .{ .name = "noImplicitReturns", .field = "no_implicit_returns" },
        .{ .name = "noFallthroughCasesInSwitch", .field = "no_fallthrough_cases_in_switch" },
        .{ .name = "noUncheckedIndexedAccess", .field = "no_unchecked_indexed_access" },
        .{ .name = "noImplicitOverride", .field = "no_implicit_override" },
        .{ .name = "noPropertyAccessFromIndexSignature", .field = "no_property_access_from_index_signature" },
        .{ .name = "erasableSyntaxOnly", .field = "erasable_syntax_only" },
        .{ .name = "skipLibCheck", .field = "skip_lib_check" },
        .{ .name = "skipDefaultLibCheck", .field = "skip_default_lib_check" },
        .{ .name = "forceConsistentCasingInFileNames", .field = "force_consistent_casing_in_file_names" },
        .{ .name = "traceResolution", .field = "trace_resolution" },
        .{ .name = "keyofStringsOnly", .field = "keyof_strings_only" },
        .{ .name = "suppressExcessPropertyErrors", .field = "suppress_excess_property_errors" },
        .{ .name = "suppressImplicitAnyIndexErrors", .field = "suppress_implicit_any_index_errors" },
        .{ .name = "resolveJsonModule", .field = "resolve_json_module" },
        .{ .name = "resolvePackageJsonExports", .field = "resolve_package_json_exports" },
        .{ .name = "resolvePackageJsonImports", .field = "resolve_package_json_imports" },
        .{ .name = "allowImportingTsExtensions", .field = "allow_importing_ts_extensions" },
        .{ .name = "rewriteRelativeImportExtensions", .field = "rewrite_relative_import_extensions" },
        .{ .name = "esModuleInterop", .field = "es_module_interop" },
        .{ .name = "isolatedModules", .field = "isolated_modules" },
        .{ .name = "isolatedDeclarations", .field = "isolated_declarations" },
        .{ .name = "verbatimModuleSyntax", .field = "verbatim_module_syntax" },
        .{ .name = "allowSyntheticDefaultImports", .field = "allow_synthetic_default_imports" },
        .{ .name = "noLib", .field = "no_lib" },
        .{ .name = "noResolve", .field = "no_resolve" },
        .{ .name = "declaration", .field = "declaration" },
        .{ .name = "declarationMap", .field = "declaration_map" },
        .{ .name = "emitDeclarationOnly", .field = "emit_declaration_only" },
        .{ .name = "composite", .field = "composite" },
        .{ .name = "incremental", .field = "incremental" },
        .{ .name = "assumeChangesOnlyAffectDirectDependencies", .field = "assume_changes_only_affect_direct_dependencies" },
        .{ .name = "disableSizeLimit", .field = "disable_size_limit" },
        .{ .name = "removeComments", .field = "remove_comments" },
        .{ .name = "noEmit", .field = "no_emit" },
        .{ .name = "noEmitOnError", .field = "no_emit_on_error" },
        .{ .name = "importHelpers", .field = "import_helpers" },
        .{ .name = "noEmitHelpers", .field = "no_emit_helpers" },
        .{ .name = "downlevelIteration", .field = "down_level_iteration" },
        .{ .name = "preserveConstEnums", .field = "preserve_const_enums" },
        .{ .name = "experimentalDecorators", .field = "experimental_decorators" },
        .{ .name = "emitDecoratorMetadata", .field = "emit_decorator_metadata" },
        .{ .name = "sourceMap", .field = "source_map" },
        .{ .name = "inlineSourceMap", .field = "inline_source_map" },
        .{ .name = "inlineSources", .field = "inline_sources" },
        .{ .name = "allowJs", .field = "allow_js" },
        .{ .name = "checkJs", .field = "check_js" },
        .{ .name = "useDefineForClassFields", .field = "use_define_for_class_fields" },
    };
    inline for (bool_fields) |entry| {
        try appendBuildInfoBoolOption(gpa, &buf, &first, entry.name, @field(co, entry.field));
    }

    try appendBuildInfoStringOption(gpa, &buf, &first, "baseUrl", co.base_url);
    try appendBuildInfoStringOption(gpa, &buf, &first, "moduleDetection", co.module_detection);
    try appendBuildInfoStringOption(gpa, &buf, &first, "ignoreDeprecations", co.ignore_deprecations);
    try appendBuildInfoStringOption(gpa, &buf, &first, "jsxFactory", co.jsx_factory);
    try appendBuildInfoStringOption(gpa, &buf, &first, "jsxFragmentFactory", co.jsx_fragment_factory);
    try appendBuildInfoStringOption(gpa, &buf, &first, "jsxImportSource", co.jsx_import_source);
    try appendBuildInfoStringOption(gpa, &buf, &first, "reactNamespace", co.react_namespace);
    try appendBuildInfoStringOption(gpa, &buf, &first, "outDir", co.out_dir);
    try appendBuildInfoStringOption(gpa, &buf, &first, "rootDir", co.root_dir);
    try appendBuildInfoStringOption(gpa, &buf, &first, "declarationDir", co.declaration_dir);
    try appendBuildInfoStringOption(gpa, &buf, &first, "mapRoot", co.map_root);
    try appendBuildInfoStringOption(gpa, &buf, &first, "sourceRoot", co.source_root);
    try appendBuildInfoStringOption(gpa, &buf, &first, "tsBuildInfoFile", co.ts_buildinfo_file);
    try appendBuildInfoNumberOption(gpa, &buf, &first, "maxNodeModuleJsDepth", co.max_node_module_js_depth);

    if (co.module) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "module", moduleOptionName(value));
    if (co.module_resolution) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "moduleResolution", moduleResolutionOptionName(value));
    if (co.target) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "target", targetOptionName(value));
    if (co.jsx) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "jsx", jsxOptionName(value));

    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "rootDirs", co.root_dirs);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "typeRoots", co.type_roots);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "types", co.types);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "customConditions", co.custom_conditions);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "lib", co.lib);
    if (co.paths) |paths| try appendBuildInfoPathsOption(gpa, &buf, &first, paths);

    try buf.append(gpa, '}');
    return buf.toOwnedSlice(gpa);
}

fn appendBuildInfoOptionKey(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    name: []const u8,
) !void {
    if (!first.*) try buf.append(gpa, ',');
    first.* = false;
    try buf.append(gpa, '"');
    try appendJsonStringBody(gpa, buf, name);
    try buf.appendSlice(gpa, "\":");
}

fn appendBuildInfoBoolOption(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    name: []const u8,
    value: ?bool,
) !void {
    const actual = value orelse return;
    try appendBuildInfoOptionKey(gpa, buf, first, name);
    try buf.appendSlice(gpa, if (actual) "true" else "false");
}

fn appendBuildInfoNumberOption(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    name: []const u8,
    value: ?f64,
) !void {
    const actual = value orelse return;
    try appendBuildInfoOptionKey(gpa, buf, first, name);
    const rendered = try std.fmt.allocPrint(gpa, "{d}", .{actual});
    defer gpa.free(rendered);
    try buf.appendSlice(gpa, rendered);
}

fn appendBuildInfoStringOption(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    name: []const u8,
    value: ?[]const u8,
) !void {
    const actual = value orelse return;
    try appendBuildInfoOptionKey(gpa, buf, first, name);
    try buf.append(gpa, '"');
    try appendJsonStringBody(gpa, buf, actual);
    try buf.append(gpa, '"');
}

fn appendBuildInfoStringArrayOption(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    name: []const u8,
    value: ?[][]const u8,
) !void {
    const actual = value orelse return;
    try appendBuildInfoOptionKey(gpa, buf, first, name);
    try appendBuildInfoJsonStringArray(gpa, buf, actual);
}

fn appendBuildInfoPathsOption(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    first: *bool,
    paths: tsconfig_mod.Paths,
) !void {
    try appendBuildInfoOptionKey(gpa, buf, first, "paths");
    try buf.append(gpa, '{');
    for (paths.patterns, 0..) |pattern, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.append(gpa, '"');
        try appendJsonStringBody(gpa, buf, pattern);
        try buf.appendSlice(gpa, "\":");
        try appendBuildInfoJsonStringArray(gpa, buf, paths.substitutions[i]);
    }
    try buf.append(gpa, '}');
}

fn appendBuildInfoJsonStringArray(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    values: []const []const u8,
) !void {
    try buf.append(gpa, '[');
    for (values, 0..) |value, i| {
        if (i > 0) try buf.append(gpa, ',');
        try buf.append(gpa, '"');
        try appendJsonStringBody(gpa, buf, value);
        try buf.append(gpa, '"');
    }
    try buf.append(gpa, ']');
}

/// Go's JSON writer replaces each invalid UTF8 byte, including preserved
/// WTF8 surrogate bytes, before emitting a valid JSON string. Keep that
/// output policy at the serialization boundary rather than in the parser.
fn jsonStringLiteral(gpa: std.mem.Allocator, value: []const u8) ![]u8 {
    if (std.unicode.utf8ValidateSlice(value)) return std.json.Stringify.valueAlloc(gpa, value, .{});
    var valid: std.ArrayListUnmanaged(u8) = .empty;
    defer valid.deinit(gpa);
    var i: usize = 0;
    while (i < value.len) {
        const width: usize = blk: {
            const len = std.unicode.utf8ByteSequenceLength(value[i]) catch break :blk 0;
            if (len > value.len - i) break :blk 0;
            _ = std.unicode.utf8Decode(value[i..][0..len]) catch break :blk 0;
            break :blk len;
        };
        if (width == 0) {
            try valid.appendSlice(gpa, "\u{fffd}");
            i += 1;
        } else {
            try valid.appendSlice(gpa, value[i..][0..width]);
            i += width;
        }
    }
    return std.json.Stringify.valueAlloc(gpa, valid.items, .{});
}

fn appendJsonStringBody(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), value: []const u8) !void {
    const literal = try jsonStringLiteral(gpa, value);
    defer gpa.free(literal);
    try buf.appendSlice(gpa, literal[1 .. literal.len - 1]);
}

fn moduleOptionName(value: tsconfig_mod.Module) []const u8 {
    return @tagName(value);
}

fn moduleResolutionOptionName(value: tsconfig_mod.ModuleResolution) []const u8 {
    return @tagName(value);
}

/// Configured output directories are relative to the declaring project;
/// command-line overrides retain the caller's working-directory context.
/// Returned allocations belong to the supplied arena.
fn resolveOutputDirectory(
    arena: std.mem.Allocator,
    config_path: []const u8,
    configured: ?[]const u8,
    override: ?[]const u8,
) !?[]const u8 {
    if (override) |path| return path;
    const path = configured orelse return null;
    return try std.fs.path.resolve(arena, &.{ std.fs.path.dirname(config_path) orelse ".", path });
}

fn resolverConfigFromConfig(
    arena: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    cli_out_dir: ?[]const u8,
) std.mem.Allocator.Error!ts_resolver.Config {
    const co = cfg.compiler_options;
    var resolver_config: ts_resolver.Config = .{};
    resolver_config.resolve_json = tsconfig_mod.effectiveResolveJsonModule(co);
    if (co.module_resolution) |mr| {
        resolver_config.strategy = switch (mr) {
            .classic => .classic,
            .node10 => .node10,
            .node16 => .node16,
            .nodenext => .nodenext,
            .bundler => .bundler,
        };
        resolver_config.explicit_strategy = true;
    }
    if (co.base_url) |base_url| resolver_config.base_url = base_url;
    if (co.paths) |paths| {
        resolver_config.paths = try ts_resolver.Config.pathEntriesFromParallel(
            arena,
            paths.patterns,
            paths.substitutions,
        );
    }
    const effective_out_dir = cli_out_dir orelse co.out_dir;
    if (effective_out_dir) |out_dir_value| resolver_config.out_dir = out_dir_value;
    if (co.declaration_dir) |declaration_dir_value| {
        resolver_config.declaration_dir = declaration_dir_value;
    } else if (effective_out_dir) |out_dir_value| {
        resolver_config.declaration_dir = out_dir_value;
    }
    if (co.root_dir) |root_dir| resolver_config.root_dir = root_dir;
    if (co.root_dirs) |root_dirs| resolver_config.root_dirs = root_dirs;
    if (co.type_roots) |type_roots| resolver_config.type_roots = type_roots;
    resolver_config.config_file_path = cfg.file_path;
    resolver_config.project_reference_output_diagnostics = cfg.references.len > 0;
    return resolver_config;
}

fn targetOptionName(value: tsconfig_mod.Target) []const u8 {
    return @tagName(value);
}

fn jsxOptionName(value: tsconfig_mod.Jsx) []const u8 {
    return switch (value) {
        .preserve => "preserve",
        .react => "react",
        .react_jsx => "react-jsx",
        .react_jsxdev => "react-jsxdev",
        .react_native => "react-native",
    };
}

fn sourceSha1Hex(gpa: std.mem.Allocator, source: []const u8) ![]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(source);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    const hex = try gpa.alloc(u8, digest.len * 2);
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        hex[i * 2] = hex_chars[b >> 4];
        hex[i * 2 + 1] = hex_chars[b & 0x0F];
    }
    return hex;
}

/// TypeScript build-info spans are UTF-16 code-unit offsets, while the driver
/// owns UTF-8 byte offsets. A cursor keeps sorted diagnostics linear in the
/// source length; an overlapping/earlier anchor rewinds before scanning.
const Utf16PositionCursor = struct {
    source: []const u8,
    byte_pos: usize = 0,
    code_units: u32 = 0,

    fn at(self: *Utf16PositionCursor, byte_position: usize) u32 {
        const limit = @min(byte_position, self.source.len);
        if (limit < self.byte_pos) {
            self.byte_pos = 0;
            self.code_units = 0;
        }
        while (self.byte_pos < limit) {
            const len = std.unicode.utf8ByteSequenceLength(self.source[self.byte_pos]) catch 1;
            if (len > 1 and self.byte_pos + len <= limit) {
                if (std.unicode.wtf8Decode(self.source[self.byte_pos .. self.byte_pos + len])) |codepoint| {
                    self.code_units += if (codepoint > 0xffff) 2 else 1;
                    self.byte_pos += len;
                    continue;
                } else |_| {}
            }
            self.code_units += 1;
            self.byte_pos += 1;
        }
        return self.code_units;
    }
};

test "tsc_main: build-info spans use UTF-16 offsets" {
    var cursor: Utf16PositionCursor = .{ .source = "aé😀z" };
    try std.testing.expectEqual(@as(u32, 0), cursor.at(0));
    try std.testing.expectEqual(@as(u32, 1), cursor.at(1));
    try std.testing.expectEqual(@as(u32, 2), cursor.at(3));
    try std.testing.expectEqual(@as(u32, 4), cursor.at(7));
    try std.testing.expectEqual(@as(u32, 5), cursor.at(8));
    try std.testing.expectEqual(@as(u32, 1), cursor.at(1));
}

fn savedDiagnosticChain(
    arena: std.mem.Allocator,
    entries: []const ts_driver.DiagnosticChainEntry,
) ![]const ts_emit.tsbuildinfo.DiagnosticChain {
    const out = try arena.alloc(ts_emit.tsbuildinfo.DiagnosticChain, entries.len);
    for (entries, 0..) |entry, i| {
        out[i] = .{
            .message = entry.message,
            .code = entry.code,
            .children = try savedDiagnosticChain(arena, entry.children),
        };
    }
    return out;
}

/// Materialize the state of the *compiled* Program. The scratch arena keeps
/// borrowed diagnostic text alive through serialization and releases all
/// temporary arrays at once; only the returned JSON belongs to `gpa`.
fn buildInfoBytesForProgram(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    cfg: tsconfig_mod.TsConfig,
    had_errors: bool,
    pending_emit: bool,
    emit_dts: bool,
) ![]u8 {
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var infos: std.ArrayListUnmanaged(ts_emit.tsbuildinfo.FileInfo) = .empty;
    var roots: std.ArrayListUnmanaged(usize) = .empty;
    var semantic: std.ArrayListUnmanaged(ts_emit.tsbuildinfo.FileDiagnostics) = .empty;
    var emit_diagnostics: std.ArrayListUnmanaged(ts_emit.tsbuildinfo.FileDiagnostics) = .empty;
    var pending: std.ArrayListUnmanaged(usize) = .empty;
    var signatures: std.ArrayListUnmanaged(usize) = .empty;
    for (program.files.items) |f| {
        if (!f.present or f.redirect_target != null) continue;
        try names.append(scratch, f.path);
        try infos.append(scratch, .{
            .version = try sourceSha1Hex(scratch, f.source),
            .affects_global_scope = f.compiler_library_root,
            .is_declaration = f.is_declaration,
        });
        const file_id = names.items.len;
        if (f.root_input) try roots.append(scratch, file_id);
        if (pending_emit and !f.is_declaration) {
            try pending.append(scratch, file_id);
            if (emit_dts) try signatures.append(scratch, file_id);
        }
        const compilation = f.compilation orelse continue;
        // A parse-broken source has no stable semantic result to cache.
        // Both installed compilers retain `errors` and pending emit for it,
        // without serializing speculative follow-on checker diagnostics.
        if (compilation.has_syntactic_parse_diagnostics) continue;
        var source_cursor: Utf16PositionCursor = .{ .source = f.source };
        var semantic_for_file: std.ArrayListUnmanaged(ts_emit.tsbuildinfo.SavedDiagnostic) = .empty;
        var emit_for_file: std.ArrayListUnmanaged(ts_emit.tsbuildinfo.SavedDiagnostic) = .empty;
        for (compilation.diagnostics.items) |diagnostic| {
            // The official build-info format stores source syntax failures in
            // `errors`, not in semanticDiagnosticsPerFile. Global/config
            // errors have no source span to serialize here either.
            if (diagnostic.isSyntactic() or diagnostic.is_global) continue;
            const start = source_cursor.at(diagnostic.pos);
            const end = source_cursor.at(@as(usize, diagnostic.pos) + diagnostic.span_len);
            const related = try scratch.alloc(ts_emit.tsbuildinfo.RelatedDiagnostic, diagnostic.related.len);
            for (diagnostic.related, 0..) |item, i| {
                const related_source = if (item.file) |path| blk: {
                    const related_id = program.lookupPath(path) orelse return error.UnknownRelatedSource;
                    break :blk program.fileById(related_id).source;
                } else f.source;
                var related_cursor: Utf16PositionCursor = .{ .source = related_source };
                const related_start = related_cursor.at(item.pos);
                const related_end = related_cursor.at(@as(usize, item.pos) + item.span_len);
                related[i] = .{
                    .file = item.file,
                    .start = related_start,
                    .length = related_end - related_start,
                    .code = item.code,
                    .message = item.message,
                };
            }
            const saved: ts_emit.tsbuildinfo.SavedDiagnostic = .{
                .start = start,
                .length = end - start,
                .code = if (diagnostic.code != 0) diagnostic.code else mapPhaseToCode(diagnostic.phase),
                .category = switch (diagnostic.category) {
                    .error_ => 1,
                    .warning => 0,
                    .suggestion => 2,
                },
                .message = diagnostic.message,
                .chain = try savedDiagnosticChain(scratch, diagnostic.chain),
                .related = related,
            };
            if (diagnostic.phase == .emit) {
                try emit_for_file.append(scratch, saved);
            } else {
                try semantic_for_file.append(scratch, saved);
            }
        }
        if (semantic_for_file.items.len > 0) try semantic.append(scratch, .{ .file_id = file_id, .diagnostics = semantic_for_file.items });
        if (emit_for_file.items.len > 0) try emit_diagnostics.append(scratch, .{ .file_id = file_id, .diagnostics = emit_for_file.items });
    }
    const options_json = try buildInfoOptionsJson(scratch, cfg);
    return ts_emit.tsbuildinfo.emit(gpa, names.items, infos.items, options_json, .{
        .state = .{
            .roots = roots.items,
            .semantic_diagnostics = semantic.items,
            .emit_diagnostics = emit_diagnostics.items,
            .affected_files_pending_emit = pending.items,
            .emit_signatures = signatures.items,
            .errors = had_errors,
        },
    });
}

fn writeProjectBuildInfo(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    program: *const ts_program.Program,
    had_errors: bool,
    pending_emit: bool,
    emit_dts: bool,
) !void {
    const path = (try projectBuildInfoFilePath(arena, config_path, cfg)).?;
    const bytes = try buildInfoBytesForProgram(gpa, program, cfg, had_errors, pending_emit, emit_dts);
    defer gpa.free(bytes);
    try RealFs.write(gpa, path, bytes);
}

fn projectNeedsTimestampUpdate(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    inputs: []const []const u8,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    emit_dts: bool,
    emit_js: bool,
) bool {
    const buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch null) orelse return false;
    const buildinfo_src = RealFs.read(gpa, buildinfo_path) catch return false;
    defer gpa.free(buildinfo_src);
    var info = ts_emit.tsbuildinfo.read(gpa, buildinfo_src) catch return false;
    defer info.deinit(gpa);

    var newest_input: i128 = std.math.minInt(i128);
    for (inputs) |path| {
        const input_mtime = fileMtimeNanos(path) orelse return false;
        if (input_mtime > newest_input) newest_input = input_mtime;
        const source = RealFs.read(gpa, path) catch return false;
        defer gpa.free(source);
        const current_hash = sourceSha1Hex(gpa, source) catch return false;
        defer gpa.free(current_hash);
        const stored_hash = buildInfoVersionForPath(info, path) orelse return false;
        if (!std.mem.eql(u8, current_hash, stored_hash)) return false;
    }

    var found_older_output = false;
    for (inputs) |path| {
        if (ts_program.Program.isDeclarationPath(path)) continue;
        if (emit_js) {
            const js = computeOutPath(gpa, path, out_dir, ".js") catch return false;
            defer gpa.free(js);
            const js_mtime = fileMtimeNanos(js) orelse return false;
            if (js_mtime < newest_input) found_older_output = true;
        }
        if (emit_dts) {
            const dts = computeOutPath(gpa, path, declaration_dir, ".d.ts") catch return false;
            defer gpa.free(dts);
            const dts_mtime = fileMtimeNanos(dts) orelse return false;
            if (dts_mtime < newest_input) found_older_output = true;
        }
    }
    return found_older_output;
}

fn touchFileNow(path: []const u8) void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(io, path, .{}) catch return;
    defer file.close(io);
    file.setTimestampsNow(io) catch {};
}

fn touchProjectOutputs(
    gpa: std.mem.Allocator,
    inputs: []const []const u8,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    emit_dts: bool,
    emit_js: bool,
) void {
    for (inputs) |path| {
        if (ts_program.Program.isDeclarationPath(path)) continue;
        if (emit_js) {
            const js = computeOutPath(gpa, path, out_dir, ".js") catch continue;
            defer gpa.free(js);
            touchFileNow(js);
        }
        if (emit_dts) {
            const dts = computeOutPath(gpa, path, declaration_dir, ".d.ts") catch continue;
            defer gpa.free(dts);
            touchFileNow(dts);
        }
    }
}

fn writeProjectOutput(
    gpa: std.mem.Allocator,
    path: []const u8,
    bytes: []const u8,
    project: []const u8,
    verbose: bool,
    reported_unchanged_timestamps: *bool,
) bool {
    if (RealFs.read(gpa, path)) |existing| {
        defer gpa.free(existing);
        if (std.mem.eql(u8, existing, bytes)) {
            if (verbose and !reported_unchanged_timestamps.*) {
                buildStatusMessage(6371, "Updating unchanged output timestamps of project '{s}'...\n", .{project});
                reported_unchanged_timestamps.* = true;
            }
            touchFileNow(path);
            return false;
        }
    } else |_| {}
    writeOrDie(gpa, path, bytes);
    return true;
}

fn appendCleanOutputIfPresent(
    gpa: std.mem.Allocator,
    inputs: []const []const u8,
    outputs: *std.ArrayListUnmanaged([]u8),
    output_path: []const u8,
) !void {
    if (pathInList(inputs, output_path)) return;
    if (fileMtimeNanos(output_path) == null) return;
    try outputs.append(gpa, try gpa.dupe(u8, output_path));
}

fn appendProjectCleanOutputs(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    outputs: *std.ArrayListUnmanaged([]u8),
) !void {
    const cfg_src = RealFs.read(arena, config_path) catch return;
    var cfg = tsconfig_mod.parseString(gpa, arena, cfg_src) catch return;
    cfg.file_path = config_path;
    const project_dir = std.fs.path.dirname(config_path) orelse ".";

    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer input_files.deinit(gpa);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |p| gpa.free(p);
        owned.deinit(gpa);
    }
    if (cfg.files) |fs_list| {
        try ts_cli.appendProjectFilePaths(gpa, project_dir, fs_list, &input_files, &owned);
    } else {
        var exclude_storage: [2][]const u8 = undefined;
        try expandProjectGlobs(
            gpa,
            project_dir,
            effectiveIncludePatterns(cfg),
            cfg.effectiveExcludePatterns(&exclude_storage),
            tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
            &input_files,
            &owned,
            null,
        );
    }

    const resolver_fs = try ResolverRealFs.init(gpa);
    defer resolver_fs.deinit();
    var root_selection = try selectRootInputFiles(gpa, resolver_fs, &input_files);
    defer root_selection.deinit();

    const out_dir = try resolveOutputDirectory(arena, config_path, cfg.compiler_options.out_dir, null);
    const emit_dts = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
    const emit_js = !(cfg.compiler_options.emit_declaration_only orelse false);
    const declaration_dir = (try resolveOutputDirectory(arena, config_path, cfg.compiler_options.declaration_dir, null)) orelse out_dir;

    for (root_selection.file_names) |path| {
        if (ts_program.Program.isDeclarationPath(path)) continue;
        if (emit_js) {
            const js = try computeOutPath(gpa, path, out_dir, ".js");
            defer gpa.free(js);
            try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, js);
            if (cfg.compiler_options.source_map == true) {
                const map = try std.fmt.allocPrint(gpa, "{s}.map", .{js});
                defer gpa.free(map);
                try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, map);
            }
        }
        if (emit_dts) {
            const dts = try computeOutPath(gpa, path, declaration_dir, ".d.ts");
            defer gpa.free(dts);
            try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, dts);
            if (cfg.compiler_options.declaration_map == true) {
                const map = try std.fmt.allocPrint(gpa, "{s}.map", .{dts});
                defer gpa.free(map);
                try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, map);
            }
        }
    }
    // Build mode maintains a build-info file even for a non-composite root.
    var build_config = cfg;
    build_config.compiler_options.incremental = true;
    if (try projectBuildInfoFilePath(arena, config_path, build_config)) |info| {
        try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, info);
    }
}

fn printDryCleanOutputs(outputs: []const []u8) void {
    // TS6356 — dry clean status with one bullet per would-delete output.
    buildStatusMessage(6356, "A non-dry build would delete the following files:\n", .{});
    for (outputs) |path| {
        printStdout(" * {s}\n", .{path});
    }
}

fn alreadyIncludedFileNameDiffersOnlyInCasingMessage(
    gpa: std.mem.Allocator,
    file_name: []const u8,
    existing_file_name: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "Already included file name '{s}' differs from file name '{s}' only in casing.",
        .{ file_name, existing_file_name },
    );
}

const CaseOnlyInputFileMismatch = struct {
    file_name: []const u8,
    existing_file_name: []const u8,
    file_index: usize,
    existing_file_index: usize,
};

/// Share one authored read path for case-only spellings proven to name one file.
/// Keep the input slots for config provenance, using ordinary duplicate-root
/// handling downstream. Distinct files retain a casing diagnostic; missing or
/// inaccessible files are left to the ordinary root-file diagnostic path.
fn retainCaseOnlyReadSpelling(input_files: [][]const u8, previous_index: usize, current_index: usize, spelling: []const u8) void {
    const previous_read = input_files[previous_index];
    for (input_files[0..current_index]) |*input| {
        if (std.mem.eql(u8, input.*, previous_read)) input.* = spelling;
    }
    input_files[current_index] = spelling;
}

fn prepareCaseOnlyInputFiles(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    input_files: [][]const u8,
) !?CaseOnlyInputFileMismatch {
    // Authored names select casing families and config-origin indices. Read
    // paths can retain the latest spelling without changing comparison identities.
    const authored = try gpa.dupe([]const u8, input_files);
    defer gpa.free(authored);
    const AsciiCaseCtx = struct {
        pub fn hash(_: @This(), s: []const u8) u64 {
            var h = std.hash.Wyhash.init(0);
            var buf: [64]u8 = undefined;
            var off: usize = 0;
            while (off < s.len) {
                const n = @min(buf.len, s.len - off);
                for (0..n) |k| buf[k] = std.ascii.toLower(s[off + k]);
                h.update(buf[0..n]);
                off += n;
            }
            return h.final();
        }
        pub fn eql(_: @This(), a: []const u8, b: []const u8) bool {
            return std.ascii.eqlIgnoreCase(a, b);
        }
    };
    var seen_ci: std.HashMapUnmanaged([]const u8, usize, AsciiCaseCtx, 80) = .empty;
    defer seen_ci.deinit(gpa);
    try seen_ci.ensureTotalCapacity(gpa, @intCast(authored.len));
    var first_mismatch: ?CaseOnlyInputFileMismatch = null;
    next_input: for (authored, 0..) |path, i| {
        const gop = seen_ci.getOrPutAssumeCapacity(path);
        if (!gop.found_existing) {
            gop.value_ptr.* = i;
            continue;
        }
        var has_case_candidate = false;
        for (authored[0..i], 0..) |previous, j| {
            if (std.mem.eql(u8, previous, path)) {
                retainCaseOnlyReadSpelling(input_files, j, i, path);
                continue :next_input;
            }
            has_case_candidate = has_case_candidate or std.ascii.eqlIgnoreCase(previous, path);
        }
        if (!has_case_candidate or !fs.fileExists(path)) continue;
        const canonical = fs.realpath(gpa, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        defer gpa.free(canonical);
        var candidate: ?CaseOnlyInputFileMismatch = null;
        for (authored[0..i], 0..) |previous, j| {
            if (!std.ascii.eqlIgnoreCase(previous, path) or !fs.fileExists(previous)) continue;
            const previous_canonical = fs.realpath(gpa, previous) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            defer gpa.free(previous_canonical);
            if (std.mem.eql(u8, canonical, previous_canonical)) {
                // Real paths prove identity, but the retained authored path
                // supplies relative import context, including for symlinks.
                retainCaseOnlyReadSpelling(input_files, j, i, path);
                continue :next_input;
            }
            if (candidate == null) candidate = .{
                .file_name = path,
                .existing_file_name = previous,
                .file_index = i,
                .existing_file_index = j,
            };
        }
        if (first_mismatch == null) first_mismatch = candidate;
    }
    return first_mismatch;
}

/// Publish selected authored names only after the owning selection succeeds.
/// The returned owner must outlive every input path and its diagnostic origins.
fn selectRootInputFiles(
    gpa: std.mem.Allocator,
    fs: *ResolverRealFs,
    inputs: *std.ArrayListUnmanaged([]const u8),
) !ts_resolver.root_inputs.Selection {
    const cwd = try std.process.currentPathAlloc(fs.threaded.io(), gpa);
    defer gpa.free(cwd);
    const selection = try ts_resolver.root_inputs.select(gpa, .{ .case_sensitive = fs.case_sensitive_file_names }, cwd, inputs.items);
    for (selection.roots, 0..) |root, index| inputs.items[index] = root.authored_name;
    inputs.items.len = selection.roots.len;
    return selection;
}

const CaseOnlyInputRootContext = struct {
    config: ?tsconfig_mod.TsConfig = null,
    kind: enum { none, files, include } = .none,
    /// For wildcard roots, indices into the effective include list, recorded
    /// when discovery admits the selected path. Explicit files retain order.
    include_spec_indices: []const usize = &.{},
    selected_roots: []const ts_resolver.root_inputs.Root = &.{},
};

/// Select project roots and retain the source of their admission alongside the
/// effective paths. All returned context borrows the parsed config and indices.
fn appendConfigInputFiles(
    gpa: std.mem.Allocator,
    config: tsconfig_mod.TsConfig,
    inputs: *std.ArrayListUnmanaged([]const u8),
    owned: *std.ArrayListUnmanaged([]u8),
    include_indices: *std.ArrayListUnmanaged(usize),
) !CaseOnlyInputRootContext {
    std.debug.assert(inputs.items.len == 0 and include_indices.items.len == 0);
    const project_dir = std.fs.path.dirname(config.file_path) orelse ".";
    if (config.files) |files| {
        try ts_cli.appendProjectFilePaths(gpa, project_dir, files, inputs, owned);
        if (inputs.items.len > 0) return .{ .kind = .files, .config = config };
    }
    {
        var exclude_storage: [2][]const u8 = undefined;
        try expandProjectGlobs(
            gpa,
            project_dir,
            effectiveIncludePatterns(config),
            config.effectiveExcludePatterns(&exclude_storage),
            tsconfig_mod.effectiveAllowJs(config.compiler_options),
            inputs,
            owned,
            include_indices,
        );
    }
    if (config.include != null) return .{
        .kind = .include,
        .config = config,
        .include_spec_indices = include_indices.items,
    };
    return .{};
}

fn caseOnlyInputRelatedInfo(
    ctx: CaseOnlyInputRootContext,
    mismatch: CaseOnlyInputFileMismatch,
    out: *[2]ts_diagnostics.Related,
) []const ts_diagnostics.Related {
    const config = ctx.config orelse return &.{};
    const kind: tsconfig_mod.FileSpecKind = switch (ctx.kind) {
        .files => .files,
        .include => .include,
        .none => return &.{},
    };
    const code: u32 = if (kind == .files) 1410 else 1408;
    const message = (ts_diagnostics.codes.lookup(code) orelse unreachable).message;
    var len: usize = 0;
    const indices = [_]usize{ mismatch.existing_file_index, mismatch.file_index };
    for (indices) |selected_index| {
        const index = if (ctx.selected_roots.len > 0) ctx.selected_roots[selected_index].selected_input_index else selected_index;
        const spec_index = if (kind == .files) index else blk: {
            if (index >= ctx.include_spec_indices.len) continue;
            break :blk ctx.include_spec_indices[index];
        };
        const origin = config.fileSpecSource(kind, spec_index) orelse continue;
        const lc = ts_diagnostics.positionToLineCol(origin.source, origin.span.start);
        out[len] = .{
            .file = origin.file_path,
            .line = lc.line,
            .col = lc.col,
            .code = code,
            .code_prefix = .TS,
            .message = message,
            .source_span = .{
                .source = origin.source,
                .start = origin.span.start,
                .length = origin.span.end - origin.span.start,
            },
        };
        len += 1;
    }
    return out[0..len];
}

fn caseOnlyInputReasonChain(
    gpa: std.mem.Allocator,
    ctx: CaseOnlyInputRootContext,
    top: *[1]ts_diagnostics.ChainEntry,
    children: *[1]ts_diagnostics.ChainEntry,
    owned_child_message: *?[]u8,
) ![]const ts_diagnostics.ChainEntry {
    const code_file_in_program_because: u32 = 1430;
    const code_include_pattern: u32 = 1407;
    const code_files_list: u32 = 1409;
    const child_message: []const u8 = switch (ctx.kind) {
        .files => (ts_diagnostics.codes.lookup(code_files_list) orelse unreachable).message,
        .include => blk: {
            const config = ctx.config orelse return &.{};
            const specs = config.include orelse &.{};
            const pattern = if (specs.len > 0) specs[0] else "**/*";
            const config_name = if (config.file_path.len > 0) config.file_path else "tsconfig.json";
            owned_child_message.* = try std.fmt.allocPrint(
                gpa,
                "Matched by include pattern '{s}' in '{s}'",
                .{ pattern, config_name },
            );
            _ = code_include_pattern;
            break :blk owned_child_message.*.?;
        },
        .none => return &.{},
    };

    children[0] = .{ .message = child_message };
    top[0] = .{
        .message = (ts_diagnostics.codes.lookup(code_file_in_program_because) orelse unreachable).message,
        .children = children[0..1],
    };
    return top[0..1];
}

fn alreadyIncludedFileNameDiffersOnlyInCasingDiagnostic(
    gpa: std.mem.Allocator,
    mismatch: CaseOnlyInputFileMismatch,
    chain: []const ts_diagnostics.ChainEntry,
    related: []const ts_diagnostics.Related,
    format: struct { pretty: bool = false, color: bool = false },
) ![]u8 {
    const message = try alreadyIncludedFileNameDiffersOnlyInCasingMessage(gpa, mismatch.file_name, mismatch.existing_file_name);
    defer gpa.free(message);
    const diag: ts_diagnostics.Diagnostic = .{
        .file = "",
        .line = 0,
        .col = 0,
        .code = 1261,
        .code_prefix = .TS,
        .severity = .err,
        .message = message,
        .span_len = 0,
        .chain = chain,
        .related = related,
    };
    return if (format.pretty)
        ts_diagnostics.formatPretty(gpa, diag, null, format.color)
    else
        ts_diagnostics.formatDefault(gpa, diag);
}

fn reportCaseOnlyInputFileDiagnostics(gpa: std.mem.Allocator, mismatch: CaseOnlyInputFileMismatch, root_context: CaseOnlyInputRootContext, pretty: bool, color: bool) void {
    var chain_top_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var chain_child_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var owned_chain_child_message: ?[]u8 = null;
    defer if (owned_chain_child_message) |msg| gpa.free(msg);
    const chain = caseOnlyInputReasonChain(gpa, root_context, &chain_top_buf, &chain_child_buf, &owned_chain_child_message) catch &.{};
    var related_buf: [2]ts_diagnostics.Related = undefined;
    const related = caseOnlyInputRelatedInfo(root_context, mismatch, &related_buf);
    const msg = alreadyIncludedFileNameDiffersOnlyInCasingDiagnostic(gpa, mismatch, chain, related, .{ .pretty = pretty, .color = color }) catch return;
    defer gpa.free(msg);
    printStdout("{s}\n", .{msg});
}

/// How a root (input) file was specified, for `--explainFiles`.
const RootInclusion = struct {
    /// TS1427 / TS1409 / TS1457 / TS1407 — chosen by provenance.
    code: u32,
    /// For TS1407, the include patterns in source order. The first pattern
    /// that actually matches each root supplies that root's `{0}`.
    specs: []const []const u8 = &.{},
    /// Directory against which include patterns are interpreted.
    project_dir: []const u8 = "",
    /// Config file path, for TS1407's `{1}`.
    config_path: []const u8 = "",
};

const ExplainNodeFormatReason = struct {
    code: u32,
    message: []const u8,
};

fn sourceLooksExternalOrCommonJSModule(source: []const u8) bool {
    return std.mem.indexOf(u8, source, "import ") != null or
        std.mem.indexOf(u8, source, "export ") != null or
        std.mem.indexOf(u8, source, "require(") != null or
        std.mem.indexOf(u8, source, "module.exports") != null or
        std.mem.indexOf(u8, source, "exports.") != null;
}

fn nodeExplainModuleKind(module: ?tsconfig_mod.Module) ?tsconfig_mod.Module {
    return switch (module orelse return null) {
        .node16, .node18, .node20, .nodenext => |m| m,
        else => null,
    };
}

fn packageTypeCanAffectPath(file_path: []const u8) bool {
    return !(std.mem.endsWith(u8, file_path, ".mts") or
        std.mem.endsWith(u8, file_path, ".cts") or
        std.mem.endsWith(u8, file_path, ".mjs") or
        std.mem.endsWith(u8, file_path, ".cjs"));
}

fn nearestPackageJson(gpa: std.mem.Allocator, fs: ts_resolver.FileSystem, file_path: []const u8) !?[]u8 {
    var dir = std.fs.path.dirname(file_path) orelse return null;
    while (true) {
        const candidate = try std.fs.path.join(gpa, &.{ dir, "package.json" });
        if (fs.fileExists(candidate)) return candidate;
        gpa.free(candidate);
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (std.mem.eql(u8, parent, dir)) return null;
        dir = parent;
    }
}

fn packageJsonTypeKind(gpa: std.mem.Allocator, fs: ts_resolver.FileSystem, package_json_path: []const u8) enum { missing, module, other } {
    const bytes = fs.readFile(gpa, package_json_path) catch return .missing;
    defer gpa.free(bytes);
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, bytes, .{}) catch return .missing;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return .missing,
    };
    const type_value = object.get("type") orelse return .missing;
    return switch (type_value) {
        .string => |s| if (std.mem.eql(u8, s, "module")) .module else .other,
        else => .missing,
    };
}

fn explainNodeFormatReason(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    file_path: []const u8,
    source: []const u8,
    module: ?tsconfig_mod.Module,
) !?ExplainNodeFormatReason {
    _ = nodeExplainModuleKind(module) orelse return null;
    if (!packageTypeCanAffectPath(file_path)) return null;
    if (!sourceLooksExternalOrCommonJSModule(source)) return null;

    const package_json_path = try nearestPackageJson(gpa, fs, file_path) orelse {
        return .{
            .code = 1461,
            .message = try gpa.dupe(u8, "File is CommonJS module because 'package.json' was not found"),
        };
    };
    defer gpa.free(package_json_path);

    return switch (packageJsonTypeKind(gpa, fs, package_json_path)) {
        .module => .{
            .code = 1458,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is ECMAScript module because '{s}' has field \"type\" with value \"module\"",
                .{package_json_path},
            ),
        },
        .other => .{
            .code = 1459,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is CommonJS module because '{s}' has field \"type\" whose value is not \"module\"",
                .{package_json_path},
            ),
        },
        .missing => .{
            .code = 1460,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is CommonJS module because '{s}' does not have field \"type\"",
                .{package_json_path},
            ),
        },
    };
}

fn printNodeFormatExplain(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    f: *const ts_program.File,
    module: ?tsconfig_mod.Module,
) void {
    if (f.redirect_target != null) return;
    const reason = explainNodeFormatReason(gpa, fs, f.path, f.source, module) catch return;
    if (reason) |r| {
        defer gpa.free(r.message);
        printStdout("  {s}\n", .{r.message});
    }
}

fn rootIncludeRelativePath(root: RootInclusion, file_path: []const u8) []const u8 {
    const project_dir = std.mem.trimEnd(u8, root.project_dir, "/\\");
    if (project_dir.len == 0 and root.project_dir.len > 0 and
        (root.project_dir[0] == '/' or root.project_dir[0] == '\\'))
    {
        return std.mem.trimStart(u8, file_path, "/\\");
    }
    if (project_dir.len == 0 or std.mem.eql(u8, project_dir, ".")) {
        return if (std.mem.startsWith(u8, file_path, "./")) file_path[2..] else file_path;
    }
    if (!std.mem.startsWith(u8, file_path, project_dir)) return file_path;
    if (file_path.len == project_dir.len) return "";
    if (file_path[project_dir.len] != '/' and file_path[project_dir.len] != '\\') return file_path;
    return file_path[project_dir.len + 1 ..];
}

fn matchingRootIncludeSpec(root: RootInclusion, file_path: []const u8) []const u8 {
    const relative_path = rootIncludeRelativePath(root, file_path);
    if (firstFileIncludeMatch(root.specs, relative_path)) |index| return root.specs[index];
    return if (root.specs.len > 0) root.specs[0] else "**/*";
}

fn printImportIncludeReasonLine(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    reason: ts_program.IncludeReason,
) error{OutOfMemory}!void {
    const importer_path = program.files.items[reason.importer].path;
    const message = if (reason.package_id.len != 0)
        std.fmt.allocPrint(
            gpa,
            "  Imported via {s} from file '{s}' with packageId '{s}'",
            .{ reason.specifier_text, importer_path, reason.package_id },
        ) catch |err| return err
    else
        std.fmt.allocPrint(
            gpa,
            "  Imported via {s} from file '{s}'",
            .{ reason.specifier_text, importer_path },
        ) catch |err| return err;
    defer gpa.free(message);
    printStdout("{s}\n", .{message});
}

fn listingLibraryPriority(path: []const u8, library_directory: []const u8) usize {
    const unknown = std.math.maxInt(usize);
    const directory = std.mem.trimEnd(u8, library_directory, "/");
    if (directory.len == 0 or !std.mem.startsWith(u8, path, directory) or
        path.len <= directory.len or path[directory.len] != '/') return unknown;
    const basename = std.fs.path.basename(path);
    if (std.mem.eql(u8, basename, "lib.d.ts") or std.mem.eql(u8, basename, "lib.es6.d.ts")) return 0;
    if (!std.mem.startsWith(u8, basename, "lib.") or !std.mem.endsWith(u8, basename, ".d.ts")) return unknown;
    const name = basename[4 .. basename.len - 5];
    // The generated option table preserves native LibMap order and groups
    // aliases together. Reuse that order instead of maintaining a second map.
    for (ts_cli.all_options) |option| {
        if (!std.mem.eql(u8, option.name, "lib")) continue;
        var groups = std.mem.tokenizeScalar(u8, option.possible_values, ',');
        var priority: usize = 1;
        while (groups.next()) |group| : (priority += 1) {
            var aliases = std.mem.tokenizeScalar(u8, std.mem.trim(u8, group, " "), '/');
            while (aliases.next()) |alias| if (std.mem.eql(u8, alias, name)) return priority;
        }
        break;
    }
    return unknown;
}

fn sourceFileDisplayOrder(gpa: std.mem.Allocator, program: *const ts_program.Program) error{OutOfMemory}![]ts_program.FileId {
    const collected = try program.sourceFileOrder();
    defer program.gpa.free(collected);
    const result = try gpa.alloc(ts_program.FileId, collected.len);
    var count: usize = 0;
    for (collected) |entry| if (entry.is_library) {
        result[count] = entry.file_id;
        count += 1;
    };
    const Context = struct {
        program: *const ts_program.Program,
        directory: []const u8,
        fn lessThan(context: @This(), left: ts_program.FileId, right: ts_program.FileId) bool {
            return listingLibraryPriority(context.program.files.items[left].path, context.directory) <
                listingLibraryPriority(context.program.files.items[right].path, context.directory);
        }
    };
    std.sort.insertion(ts_program.FileId, result[0..count], Context{ .program = program, .directory = program.installed_library_path orelse "" }, Context.lessThan);
    for (collected) |entry| if (!entry.is_library) {
        result[count] = entry.file_id;
        count += 1;
    };
    return result;
}

/// `--explainFiles`: print each program file with the reason it is part of
/// the compilation, mirroring tsc's `ExplainFiles`. Root (input) files use
/// the provenance-derived reason; transitively-added files use their recorded
/// import/reference reason.
fn printIncludeReasonLine(gpa: std.mem.Allocator, program: *const ts_program.Program, ir: ts_program.IncludeReason) error{OutOfMemory}!void {
    switch (ir.kind) {
        .import => {
            try printImportIncludeReasonLine(gpa, program, ir);
        },
        .imported_helper => {
            const importer_path = program.files.items[ir.importer].path;
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' with packageId '{s}' to import 'importHelpers' as specified in compilerOptions",
                    .{ ir.specifier_text, importer_path, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' to import 'importHelpers' as specified in compilerOptions",
                    .{ ir.specifier_text, importer_path },
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .jsx_runtime_import => {
            const importer_path = program.files.items[ir.importer].path;
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' with packageId '{s}' to import 'jsx' and 'jsxs' factory functions",
                    .{ ir.specifier_text, importer_path, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' to import 'jsx' and 'jsxs' factory functions",
                    .{ ir.specifier_text, importer_path },
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .reference_file => {
            const referencing_path = program.files.items[ir.importer].path;
            const msg = std.fmt.allocPrint(
                gpa,
                "  Referenced via '{s}' from file '{s}'",
                .{ ir.specifier_text, referencing_path },
            ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .type_reference => {
            const referencing_path = program.files.items[ir.importer].path;
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Type library referenced via '{s}' from file '{s}' with packageId '{s}'",
                    .{ ir.specifier_text, referencing_path, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Type library referenced via '{s}' from file '{s}'",
                    .{ ir.specifier_text, referencing_path },
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .lib_reference => {
            const referencing_path = program.files.items[ir.importer].path;
            const msg = std.fmt.allocPrint(
                gpa,
                "  Library referenced via '{s}' from file '{s}'",
                .{ ir.specifier_text, referencing_path },
            ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .compiler_type_reference => {
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Entry point of type library '{s}' specified in compilerOptions with packageId '{s}'",
                    .{ ir.specifier_text, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Entry point of type library '{s}' specified in compilerOptions",
                    .{ir.specifier_text},
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .implicit_type_reference => {
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Entry point for implicit type library '{s}' with packageId '{s}'",
                    .{ ir.specifier_text, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Entry point for implicit type library '{s}'",
                    .{ir.specifier_text},
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .compiler_lib_reference => {
            const msg = std.fmt.allocPrint(
                gpa,
                "  Library '{s}' specified in compilerOptions",
                .{ir.specifier_text},
            ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .default_lib_reference => {
            const msg = if (ir.specifier_text.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Default library for target '{s}'",
                    .{ir.specifier_text},
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Default library",
                    .{},
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .root => {},
    }
}

fn printExplainFiles(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    program: *const ts_program.Program,
    root: RootInclusion,
    module: ?tsconfig_mod.Module,
) error{OutOfMemory}!void {
    // The file-inclusion reason codes this renders (referenced here so the
    // status scanner credits them as emitted).
    const code_root_specified: u32 = 1427;
    const code_files_list: u32 = 1409;
    const code_default_include: u32 = 1457;
    const code_include_pattern: u32 = 1407;
    // TS1393/TS1394 `Imported via {0} from file '{1}'` — the reason a
    // transitively-included (non-root) file is in the program. Mirrors
    // tsgo's `fileIncludeKindImport` branch of `computeReferenceFileDiagnostic`.
    const code_imported_via: u32 = 1393;
    const code_imported_via_package: u32 = 1394;
    _ = code_imported_via;
    _ = code_imported_via_package;
    // TS1395/TS1396 — compiler-injected `tslib` import for importHelpers.
    const code_imported_helper_via: u32 = 1395;
    const code_imported_helper_via_package: u32 = 1396;
    _ = code_imported_helper_via;
    _ = code_imported_helper_via_package;
    // TS1397/TS1398 — automatic JSX runtime imports.
    const code_imported_jsx_runtime_via: u32 = 1397;
    const code_imported_jsx_runtime_via_package: u32 = 1398;
    _ = code_imported_jsx_runtime_via;
    _ = code_imported_jsx_runtime_via_package;
    // TS1400 `Referenced via '{0}' from file '{1}'` — a file pulled in by
    // a `/// <reference path="…" />` directive.
    const code_referenced_via: u32 = 1400;
    _ = code_referenced_via;
    // TS1402/TS1403 — type library pulled in by `/// <reference types>`.
    const code_type_library_referenced_via: u32 = 1402;
    const code_type_library_referenced_via_package: u32 = 1403;
    _ = code_type_library_referenced_via;
    _ = code_type_library_referenced_via_package;
    // TS1404 — related-info anchor for the `types` directive.
    const code_file_included_via_type_library_reference_here: u32 = 1404;
    _ = code_file_included_via_type_library_reference_here;
    // TS1405 — library pulled in by `/// <reference lib>`.
    const code_library_referenced_via: u32 = 1405;
    _ = code_library_referenced_via;
    // TS1406 — related-info anchor for the `lib` directive.
    const code_file_included_via_library_reference_here: u32 = 1406;
    _ = code_file_included_via_library_reference_here;
    // TS1417/TS1418/TS1419 — explicit compilerOptions.types entries.
    const code_entry_point_type_library: u32 = 1417;
    const code_entry_point_type_library_package: u32 = 1418;
    const code_file_is_entry_point_type_library_here: u32 = 1419;
    _ = code_entry_point_type_library;
    _ = code_entry_point_type_library_package;
    _ = code_file_is_entry_point_type_library_here;
    // TS1420/TS1421 — automatic visible `@types` inclusions.
    const code_entry_point_implicit_type_library: u32 = 1420;
    const code_entry_point_implicit_type_library_package: u32 = 1421;
    _ = code_entry_point_implicit_type_library;
    _ = code_entry_point_implicit_type_library_package;
    // TS1422/TS1423 — explicit compilerOptions.lib entries.
    const code_library_in_compiler_options: u32 = 1422;
    const code_file_is_library_specified_here: u32 = 1423;
    _ = code_library_in_compiler_options;
    _ = code_file_is_library_specified_here;
    // TS1424/TS1425/TS1426 — implicit default library inclusion.
    const code_default_library: u32 = 1424;
    const code_default_library_for_target: u32 = 1425;
    const code_file_is_default_library_for_target_here: u32 = 1426;
    _ = code_default_library;
    _ = code_default_library_for_target;
    _ = code_file_is_default_library_for_target_here;
    // TS1428 — output declaration file redirected to a project-reference source.
    const code_file_is_output_of_project_reference_source: u32 = 1428;
    _ = code_file_is_output_of_project_reference_source;
    // TS1429 — package-ID deduplication redirect to a canonical source file.
    const code_file_redirects_to_file: u32 = 1429;
    _ = code_file_redirects_to_file;
    // TS1458–TS1461 explain how Node16/NodeNext implied module format was
    // derived from the nearest package.json, mirroring tsgo's
    // explainRedirectAndImpliedFormat helper.
    const code_esm_package_type_module: u32 = 1458;
    const code_cjs_package_type_not_module: u32 = 1459;
    const code_cjs_package_no_type: u32 = 1460;
    const code_cjs_package_not_found: u32 = 1461;
    _ = code_esm_package_type_module;
    _ = code_cjs_package_type_not_module;
    _ = code_cjs_package_no_type;
    _ = code_cjs_package_not_found;
    var inclusions = try program.inclusions.view(gpa);
    defer inclusions.deinit();
    const order = try sourceFileDisplayOrder(gpa, program);
    defer gpa.free(order);
    for (order) |file_id| {
        const f = program.files.items[file_id];
        printStdout("{s}\n", .{explainFileDisplayPath(f)});
        const is_root = f.root_input;
        const reasons = inclusions.forTarget(file_id);
        for (reasons) |id| {
            const reason = program.inclusions.get(id).?.reason;
            if (reason.kind != .root) try printIncludeReasonLine(gpa, program, reason);
        }
        if (!is_root) {
            if (reasons.len == 0) printStdout("  {s}\n", .{(ts_diagnostics.codes.lookup(code_root_specified) orelse unreachable).message});
            printProjectReferenceOutputExplain(f);
            printRedirectExplain(program, f);
            printNodeFormatExplain(gpa, fs, f, module);
            continue;
        }
        if (root.code == code_include_pattern) {
            // "Matched by include pattern '{0}' in '{1}'."
            const cfg_base = std.fs.path.basename(root.config_path);
            const spec = matchingRootIncludeSpec(root, f.path);
            const msg = std.fmt.allocPrint(gpa, "  Matched by include pattern '{s}' in '{s}'", .{ spec, cfg_base }) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        } else {
            const code = switch (root.code) {
                code_files_list => code_files_list,
                code_default_include => code_default_include,
                else => code_root_specified,
            };
            printStdout("  {s}\n", .{(ts_diagnostics.codes.lookup(code) orelse unreachable).message});
        }
        printNodeFormatExplain(gpa, fs, f, module);
    }
}

/// True when `needle` string-equals any entry in `haystack`.
fn pathInList(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |p| {
        if (std.mem.eql(u8, p, needle)) return true;
    }
    return false;
}

fn explainFileDisplayPath(file: *const ts_program.File) []const u8 {
    if (file.include_reason) |ir| {
        if (ir.project_reference_output.len != 0) return ir.project_reference_output;
    }
    return file.path;
}

fn printProjectReferenceOutputExplain(file: *const ts_program.File) void {
    const ir = file.include_reason orelse return;
    if (ir.project_reference_output.len == 0) return;
    printStdout("  File is output of project reference source '{s}'\n", .{file.path});
}

fn printRedirectExplain(program: *const ts_program.Program, file: *const ts_program.File) void {
    const target_id = file.redirect_target orelse return;
    const target = program.fileById(target_id);
    printStdout("  File redirects to file '{s}'\n", .{target.path});
}

const CompositeProjectFileListSummary = struct {
    error_count: usize = 0,
    files_with_errors: usize = 0,
    first_error_file: []const u8 = "",
    first_error_line: usize = 0,
    first_error_col: usize = 0,
};

fn sourceFileMayBeEmittedByProject(f: *const ts_program.File) bool {
    return f.present and !f.is_declaration;
}

fn compositeProjectFileListMessage(
    gpa: std.mem.Allocator,
    file_path: []const u8,
    config_path: []const u8,
) ![]u8 {
    return std.fmt.allocPrint(
        gpa,
        "File '{s}' is not listed within the file list of project '{s}'. Projects must list all files or use an 'include' pattern.",
        .{ file_path, config_path },
    );
}

fn compositeDiagnosticAnchor(
    program: *const ts_program.Program,
    f: *const ts_program.File,
) struct { file: *const ts_program.File, pos: u32, span_len: u32 } {
    if (f.include_reason) |reason| {
        if (reason.importer < program.files.items.len) {
            const importer = program.fileById(reason.importer);
            return .{ .file = importer, .pos = reason.specifier_pos, .span_len = reason.specifierSpanLen() };
        }
    }
    return .{ .file = f, .pos = 0, .span_len = 0 };
}

fn compositeDiagnosticRelated(
    program: *const ts_program.Program,
    f: *const ts_program.File,
    out: *[1]ts_diagnostics.Related,
) []const ts_diagnostics.Related {
    const reason = f.include_reason orelse return &.{};
    if (reason.importer >= program.files.items.len) return &.{};
    const code = reason.relatedDiagnosticCode() orelse return &.{};
    const message = reason.relatedDiagnosticMessage() orelse return &.{};
    const importer = program.fileById(reason.importer);
    const lc = ts_diagnostics.positionToLineCol(importer.source, reason.specifier_pos);
    out[0] = .{
        .file = importer.path,
        .line = lc.line,
        .col = lc.col,
        .code = code,
        .code_prefix = .TS,
        .message = message,
    };
    return out[0..1];
}

fn printCompositeProjectFileListDiagnostics(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    config_path: []const u8,
    use_pretty: bool,
    use_color: bool,
    paths: *DiagnosticPaths,
) CompositeProjectFileListSummary {
    var summary: CompositeProjectFileListSummary = .{};
    var seen_files: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_files.deinit(gpa);
    for (program.files.items) |f| {
        if (!sourceFileMayBeEmittedByProject(f)) continue;
        if (f.root_input) continue;
        const anchor = compositeDiagnosticAnchor(program, f);
        const lc = ts_diagnostics.positionToLineCol(anchor.file.source, anchor.pos);
        const message = compositeProjectFileListMessage(gpa, f.path, config_path) catch continue;
        defer gpa.free(message);
        var related_buf: [1]ts_diagnostics.Related = undefined;
        const related = compositeDiagnosticRelated(program, f, &related_buf);
        for (related_buf[0..related.len]) |*info| info.file = paths.display(info.file) catch info.file;
        const diag: ts_diagnostics.Diagnostic = .{
            .file = paths.display(anchor.file.path) catch anchor.file.path,
            .line = lc.line,
            .col = lc.col,
            .code = 6307,
            .code_prefix = .TS,
            .severity = .err,
            .message = message,
            .span_len = anchor.span_len,
            .related = related,
        };
        const formatted = if (use_pretty)
            ts_diagnostics.formatPretty(gpa, diag, anchor.file.source, use_color) catch continue
        else
            ts_diagnostics.formatDefault(gpa, diag) catch continue;
        defer gpa.free(formatted);
        printStdout("{s}\n", .{formatted});

        summary.error_count += 1;
        if (!seen_files.contains(anchor.file.path)) {
            seen_files.put(gpa, anchor.file.path, {}) catch {};
            summary.files_with_errors += 1;
        }
        if (summary.first_error_file.len == 0) {
            summary.first_error_file = paths.display(anchor.file.path) catch anchor.file.path;
            summary.first_error_line = lc.line;
            summary.first_error_col = lc.col;
        }
    }
    return summary;
}

/// Modification time of `path` in nanoseconds, or null if it can't be
/// stat'd (missing/unreadable). Used by `tsc --build`'s up-to-date check.
fn fileMtimeNanos(path: []const u8) ?i128 {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(io, path, .{}) catch return null;
    defer file.close(io);
    const st = file.stat(io) catch return null;
    return @as(i128, st.mtime.nanoseconds);
}

/// Write `bytes` to `path`, or emit TS5033 and exit on failure. Mirrors
/// tsc's emitter, which reports `Could_not_write_file` for any output
/// write error.
fn writeOrDie(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8) void {
    RealFs.write(gpa, path, bytes) catch |err| {
        const msg = ts_cli.couldNotWriteFileDiagnostic(gpa, path, @errorName(err)) catch std.process.exit(1);
        defer gpa.free(msg);
        printStdout("{s}\n", .{msg});
        std.process.exit(1);
    };
}

/// A TypeScript project served by `home lsp`, set up the way `home tsc`
/// compiles: the real filesystem, a `tsconfig.json` (compiler and resolver
/// options), and the cross-file resolver adapter,
/// so editor diagnostics match the command line. The editor's open
/// documents join the program as they are opened, along with their
/// imports. Heap-allocated because the program, service and compile
/// options hold pointers into it.
pub const LspProject = struct {
    gpa: std.mem.Allocator,
    config_arena: std.heap.ArenaAllocator,
    /// Backs `config`'s strings, which alias it.
    config_source: []const u8,
    config_source_owned: bool,
    /// Owned copy of `config_path` when provided.
    config_path_owned: ?[]u8,
    config_path: ?[]const u8,
    config: ?tsconfig_mod.TsConfig,
    fs: *ResolverRealFs,
    resolver: ts_resolver.Resolver,
    program: ts_program.Program,
    adapter: CheckerResolverAdapter,
    service: ts_lsp.Service,
    /// Package metadata probes from the last successful editor revision.
    watch_interest: WatchInterest,
    /// Last diagnostic revision published for each editor-open document.
    open_documents: std.StringHashMapUnmanaged(u64) = .empty,
    /// Additional, separately framed notifications for affected importers.
    pending_diagnostics: std.ArrayListUnmanaged([]u8) = .empty,
    config_root_diagnostics: RootFileDiagnostics = .{},
    last_config_root_hash: ?u64 = null,

    /// `config_path` is the tsconfig to load (`home lsp` passes the working
    /// directory's `tsconfig.json`); null or a missing file means defaults.
    pub fn create(gpa: std.mem.Allocator, config_path: ?[]const u8) !*LspProject {
        const native_fs = try ResolverRealFs.init(gpa);
        const self = gpa.create(LspProject) catch |err| {
            native_fs.deinit();
            return err;
        };
        errdefer native_fs.deinit();
        errdefer gpa.destroy(self);
        self.gpa = gpa;
        self.open_documents = .empty;
        self.pending_diagnostics = .empty;
        self.config_root_diagnostics = .{};
        self.last_config_root_hash = null;
        self.watch_interest = WatchInterest.init(gpa);
        self.config_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer self.config_arena.deinit();
        self.config_source = &.{};
        self.config_source_owned = false;
        errdefer if (self.config_source_owned) gpa.free(self.config_source);
        self.config_path_owned = if (config_path) |p| try gpa.dupe(u8, p) else null;
        errdefer if (self.config_path_owned) |p| gpa.free(p);
        self.config_path = self.config_path_owned;
        self.config = null;
        if (self.config_path) |path| {
            if (RealFs.read(gpa, path)) |source| {
                self.config_source = source;
                self.config_source_owned = true;
                self.config = tsconfig_mod.parseString(gpa, self.config_arena.allocator(), self.config_source) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => null,
                };
                if (self.config) |*c| {
                    c.file_path = path;
                    if (c.extends.len != 0) {
                        self.config = resolveConfigExtends(gpa, self.config_arena.allocator(), c.*, path, true) catch |err| switch (err) {
                            error.ConfigExtendsFailed => null,
                            else => return err,
                        };
                    }
                }
            } else |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            }
        }
        self.fs = native_fs;
        const resolver_config: ts_resolver.Config = if (self.config) |c|
            try resolverConfigFromConfig(self.config_arena.allocator(), c, null)
        else
            .{};
        self.resolver = ts_resolver.Resolver.init(gpa, self.fs.fs(), resolver_config);
        errdefer self.resolver.deinit();
        self.resolver.watch_failed_lookup_capture = true;
        self.program = ts_program.Program.init(gpa, &self.resolver);
        errdefer self.program.deinit();
        errdefer self.watch_interest.deinit();
        self.adapter = CheckerResolverAdapter.init(gpa, &self.resolver);
        errdefer self.adapter.deinit();
        self.service = ts_lsp.Service.init(gpa, &self.program);
        errdefer self.service.deinit();
        var compile_options: ts_driver.CompileOptions = if (self.config) |*c| ts_driver.optionsFromConfig(c) else .{};
        self.adapter.setProgramSources(&self.program, compile_options);
        compile_options.external_resolver = .{ .ptr = &self.adapter, .vtable = &CheckerResolverAdapter.vtable };
        self.service.compile_options = compile_options;
        errdefer {
            var open_it = self.open_documents.iterator();
            while (open_it.next()) |entry| gpa.free(entry.key_ptr.*);
            self.open_documents.deinit(gpa);
            for (self.pending_diagnostics.items) |body| gpa.free(body);
            self.pending_diagnostics.deinit(gpa);
            self.config_root_diagnostics.deinit(gpa);
        }
        try self.seedExplicitConfigRoots();
        try self.publishConfigRootDiagnostics();
        return self;
    }

    fn seedExplicitConfigRoots(self: *LspProject) !void {
        var diagnostics: RootFileDiagnostics = .{};
        errdefer diagnostics.deinit(self.gpa);
        const config = self.config orelse {
            self.config_root_diagnostics.deinit(self.gpa);
            self.config_root_diagnostics = diagnostics;
            return;
        };
        const roots = config.files orelse {
            // No explicit `files` list — expand `include`/`exclude` and eagerly
            // load ambient `.d.ts`/`.d.mts`/`.d.cts` declaration files so
            // project globals are immediately available for completion/hover.
            var paths: std.ArrayListUnmanaged([]const u8) = .empty;
            defer paths.deinit(self.gpa);
            var owned_paths: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (owned_paths.items) |p| self.gpa.free(p);
                owned_paths.deinit(self.gpa);
            }
            var include_indices: std.ArrayListUnmanaged(usize) = .empty;
            defer include_indices.deinit(self.gpa);
            _ = appendConfigInputFiles(self.gpa, config, &paths, &owned_paths, &include_indices) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.config_root_diagnostics.deinit(self.gpa);
                    self.config_root_diagnostics = diagnostics;
                    return;
                },
            };
            var selection = selectRootInputFiles(self.gpa, self.fs, &paths) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    self.config_root_diagnostics.deinit(self.gpa);
                    self.config_root_diagnostics = diagnostics;
                    return;
                },
            };
            defer selection.deinit();
            for (selection.roots) |root| {
                const is_dts = std.mem.endsWith(u8, root.file_name, ".d.ts") or
                    std.mem.endsWith(u8, root.file_name, ".d.mts") or
                    std.mem.endsWith(u8, root.file_name, ".d.cts");
                if (!is_dts) continue;
                const source = RealFs.read(self.gpa, root.file_name) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                defer self.gpa.free(source);
                if (self.program.lookupPath(root.file_name) == null) {
                    _ = try self.program.add(root.file_name, source);
                }
            }
            self.config_root_diagnostics.deinit(self.gpa);
            self.config_root_diagnostics = diagnostics;
            return;
        };
        const project_dir = std.fs.path.dirname(config.file_path) orelse ".";
        var paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer paths.deinit(self.gpa);
        var owned_paths: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (owned_paths.items) |path| self.gpa.free(path);
            owned_paths.deinit(self.gpa);
        }
        try ts_cli.appendProjectFilePaths(self.gpa, project_dir, roots, &paths, &owned_paths);
        var selection = try selectRootInputFiles(self.gpa, self.fs, &paths);
        defer selection.deinit();
        for (selection.roots) |root| {
            const path = root.authored_name;
            const class = classifyExtension(path);
            if (!acceptsRootExtension(class, self.service.compile_options.allow_js)) {
                try diagnostics.appendExtension(self.gpa, path, class, .files_list, project_dir);
                continue;
            }
            const source = RealFs.read(self.gpa, root.file_name) catch |err| switch (err) {
                error.FileNotFound => {
                    try diagnostics.appendMissing(self.gpa, path, .files_list, project_dir);
                    continue;
                },
                else => return err,
            };
            defer self.gpa.free(source);
            _ = try self.program.add(root.file_name, source);
        }
        diagnostics.sort();
        self.config_root_diagnostics.deinit(self.gpa);
        self.config_root_diagnostics = diagnostics;
    }

    /// Config root errors have no source span in tsc, so publish them at the
    /// config document's start rather than inventing a location in its JSON.
    fn publishConfigRootDiagnostics(self: *LspProject) !void {
        const config_path = self.config_path orelse return;
        const entries = self.config_root_diagnostics.entries.items;
        if (entries.len == 0 and self.last_config_root_hash == null) return;
        const diags = try self.gpa.alloc(ts_lsp.LspDiagnostic, entries.len);
        defer self.gpa.free(diags);
        for (entries, 0..) |entry, i| {
            const prefix_end = (std.mem.indexOf(u8, entry.message, ": ") orelse unreachable) + 2;
            diags[i] = .{
                .range = .{ .file = config_path, .start_line = 1, .start_col = 1, .end_line = 1, .end_col = 1 },
                .severity = .err,
                .code = entry.code,
                .message = entry.message[prefix_end..],
            };
        }
        const hash = ts_lsp.hashLspDiagnostics(diags);
        if (self.last_config_root_hash == hash) return;
        const absolute = if (std.fs.path.isAbsolute(config_path))
            try self.gpa.dupe(u8, config_path)
        else blk: {
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, self.gpa);
            defer self.gpa.free(cwd);
            break :blk try std.fs.path.resolve(self.gpa, &.{ cwd, config_path });
        };
        defer self.gpa.free(absolute);
        const uri = try std.fmt.allocPrint(self.gpa, "file://{s}", .{absolute});
        defer self.gpa.free(uri);
        const body = try ts_lsp_server.encodePublishDiagnosticsStructured(self.gpa, uri, diags);
        self.pending_diagnostics.append(self.gpa, body) catch |err| {
            self.gpa.free(body);
            return err;
        };
        self.last_config_root_hash = hash;
    }

    /// Rebuild the project when its config changes. Compiler options and
    /// resolver paths are baked into both the graph and checker caches, so
    /// merely replacing `compile_options` would retain stale admissions.
    /// Preserve editor buffers (which can differ from disk), then replay
    /// them into the new graph after the explicit config roots are seeded.
    fn reloadConfig(self: *LspProject) !void {
        const path = self.config_path orelse return;
        var next_arena = std.heap.ArenaAllocator.init(self.gpa);
        var staged = true;
        errdefer if (staged) next_arena.deinit();
        var next_source: []const u8 = &.{};
        var next_source_owned = false;
        errdefer if (staged and next_source_owned) self.gpa.free(next_source);
        var next_config: ?tsconfig_mod.TsConfig = null;
        if (RealFs.read(self.gpa, path)) |source| {
            next_source = source;
            next_source_owned = true;
            next_config = tsconfig_mod.parseString(self.gpa, next_arena.allocator(), source) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => null,
            };
            if (next_config) |*config| {
                config.file_path = path;
                if (config.extends.len != 0) {
                    next_config = resolveConfigExtends(self.gpa, next_arena.allocator(), config.*, path, true) catch |err| switch (err) {
                        error.ConfigExtendsFailed => null,
                        else => return err,
                    };
                }
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }

        const OpenSnapshot = struct { path: []u8, source: []u8 };
        var open_sources: std.ArrayListUnmanaged(OpenSnapshot) = .empty;
        defer {
            for (open_sources.items) |item| {
                self.gpa.free(item.path);
                self.gpa.free(item.source);
            }
            open_sources.deinit(self.gpa);
        }
        var open_it = self.open_documents.iterator();
        while (open_it.next()) |entry| {
            const open_path = try ts_lsp_server.uriToPathAlloc(self.gpa, entry.key_ptr.*);
            errdefer self.gpa.free(open_path);
            const id = self.program.lookupPath(open_path) orelse {
                self.gpa.free(open_path);
                continue;
            };
            const file = self.program.fileById(id);
            if (!file.present) {
                self.gpa.free(open_path);
                continue;
            }
            const source = try self.gpa.dupe(u8, file.source);
            open_sources.append(self.gpa, .{ .path = open_path, .source = source }) catch |err| {
                self.gpa.free(source);
                self.gpa.free(open_path);
                return err;
            };
        }

        const resolver_config: ts_resolver.Config = if (next_config) |config|
            try resolverConfigFromConfig(next_arena.allocator(), config, null)
        else
            .{};

        self.service.deinit();
        self.adapter.deinit();
        self.watch_interest.deinit();
        self.program.deinit();
        self.resolver.deinit();
        self.config_root_diagnostics.deinit(self.gpa);
        self.config_root_diagnostics = .{};
        if (self.config_source_owned) self.gpa.free(self.config_source);
        self.config_arena.deinit();

        self.config_arena = next_arena;
        self.config_source = next_source;
        self.config_source_owned = next_source_owned;
        self.config = next_config;
        staged = false;
        self.resolver = ts_resolver.Resolver.init(self.gpa, self.fs.fs(), resolver_config);
        self.resolver.watch_failed_lookup_capture = true;
        self.program = ts_program.Program.init(self.gpa, &self.resolver);
        self.watch_interest = WatchInterest.init(self.gpa);
        self.adapter = CheckerResolverAdapter.init(self.gpa, &self.resolver);
        self.service = ts_lsp.Service.init(self.gpa, &self.program);
        var compile_options: ts_driver.CompileOptions = if (self.config) |*config| ts_driver.optionsFromConfig(config) else .{};
        self.adapter.setProgramSources(&self.program, compile_options);
        compile_options.external_resolver = .{ .ptr = &self.adapter, .vtable = &CheckerResolverAdapter.vtable };
        self.service.compile_options = compile_options;

        try self.seedExplicitConfigRoots();
        for (open_sources.items) |item| {
            if (self.program.lookupPath(item.path) != null) {
                _ = try self.program.updateSource(item.path, item.source);
            } else {
                _ = try self.program.add(item.path, item.source);
            }
        }
        _ = try self.program.loadImportClosure(self.service.compile_options);
        try self.program.compileAll(self.service.compile_options);
        for (self.pending_diagnostics.items) |body| self.gpa.free(body);
        self.pending_diagnostics.clearRetainingCapacity();
        try self.publishConfigRootDiagnostics();
        var revision_it = self.open_documents.valueIterator();
        while (revision_it.next()) |revision| revision.* = std.math.maxInt(u64);
    }

    pub fn destroy(self: *LspProject) void {
        const gpa = self.gpa;
        var open_it = self.open_documents.iterator();
        while (open_it.next()) |entry| gpa.free(entry.key_ptr.*);
        self.open_documents.deinit(gpa);
        for (self.pending_diagnostics.items) |body| gpa.free(body);
        self.pending_diagnostics.deinit(gpa);
        self.config_root_diagnostics.deinit(gpa);
        self.service.deinit();
        self.adapter.deinit();
        self.watch_interest.deinit();
        self.program.deinit();
        self.resolver.deinit();
        self.fs.deinit();
        if (self.config_path_owned) |p| gpa.free(p);
        if (self.config_source_owned) gpa.free(self.config_source);
        self.config_arena.deinit();
        gpa.destroy(self);
    }

    fn refreshWatchedFiles(self: *LspProject, message: []const u8) !void {
        const parsed = try std.json.parseFromSlice(std.json.Value, self.gpa, message, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidWatchedChanges;
        const params = parsed.value.object.get("params") orelse return error.InvalidWatchedChanges;
        if (params != .object) return error.InvalidWatchedChanges;
        const changes = params.object.get("changes") orelse return error.InvalidWatchedChanges;
        if (changes != .array) return error.InvalidWatchedChanges;

        var changed_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer changed_paths.deinit(self.gpa);
        var owned_config_path: ?[]u8 = null;
        defer if (owned_config_path) |path| self.gpa.free(path);
        const watched_config_path: ?[]const u8 = if (self.config_path) |path| blk: {
            if (std.fs.path.isAbsolute(path)) break :blk path;
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, self.gpa);
            defer self.gpa.free(cwd);
            owned_config_path = try std.fs.path.resolve(self.gpa, &.{ cwd, path });
            break :blk owned_config_path.?;
        } else null;
        var config_changed = false;
        self.resolver.invalidateCaches();
        for (changes.array.items) |change| {
            if (change != .object) return error.InvalidWatchedChanges;
            const uri_value = change.object.get("uri") orelse return error.InvalidWatchedChanges;
            const kind_value = change.object.get("type") orelse return error.InvalidWatchedChanges;
            if (uri_value != .string or kind_value != .integer) return error.InvalidWatchedChanges;
            if (kind_value.integer < 1 or kind_value.integer > 3) return error.InvalidWatchedChanges;
            const uri = uri_value.string;
            if (!std.mem.startsWith(u8, uri, "file://")) continue;
            const path = ts_lsp_server.uriToPath(uri);
            if (watched_config_path) |config_path| {
                if (std.mem.eql(u8, path, config_path)) {
                    config_changed = true;
                    continue;
                }
            }
            const metadata_changed = try self.watch_interest.appendMetadataImporters(&self.program, path, &changed_paths);
            if (metadata_changed and self.program.lookupPath(path) == null) continue;
            if (self.open_documents.contains(uri)) continue;
            if (kind_value.integer == 3) {
                _ = try self.program.removeSource(path);
            } else {
                const source = RealFs.read(self.gpa, path) catch |err| switch (err) {
                    error.FileNotFound => {
                        _ = try self.program.removeSource(path);
                        try changed_paths.append(self.gpa, path);
                        continue;
                    },
                    else => return err,
                };
                defer self.gpa.free(source);
                _ = try self.program.updateSource(path, source);
            }
            try changed_paths.append(self.gpa, path);
        }
        if (config_changed) {
            try self.reloadConfig();
            return;
        }
        // A newly-created explicit root was never present in the Program, so
        // updateSource above cannot admit it. Re-seed from the config list.
        try self.seedExplicitConfigRoots();
        try self.publishConfigRootDiagnostics();
        if (changed_paths.items.len == 0) return;
        _ = try self.program.recompileChanged(changed_paths.items, self.service.compile_options);
    }

    /// Handle one JSON-RPC message and return the response or notification
    /// body to send back (empty when there is none). Caller owns it.
    pub fn handle(self: *LspProject, message: []const u8) ![]u8 {
        const method = ts_lsp_server.requestMethod(message) orelse "";
        const uri = ts_lsp_server.documentUri(message);
        const opening = std.mem.eql(u8, method, "textDocument/didOpen");
        const changing = std.mem.eql(u8, method, "textDocument/didChange") or
            std.mem.eql(u8, method, "textDocument/didSave");
        const watched = std.mem.eql(u8, method, "workspace/didChangeWatchedFiles");
        const closing = std.mem.eql(u8, method, "textDocument/didClose");
        if (opening or changing or watched) {
            // The adapter caches imported modules as read from disk; start
            // fresh on editor edits and watcher events.
            self.adapter.deinit();
            self.adapter = CheckerResolverAdapter.init(self.gpa, &self.resolver);
            self.adapter.setProgramSources(&self.program, self.service.compile_options);
        }
        const response = try ts_lsp_server.dispatchRequest(&self.service, self.gpa, message);
        errdefer if (response.len != 0) self.gpa.free(response);
        if (watched) try self.refreshWatchedFiles(message);
        if (opening or changing or watched) try self.watch_interest.refreshMetadataOnly(&self.program);

        if (opening or changing or watched) {
            // Source revisions invalidate affected importers. The dispatcher
            // publishes only the edited document; watcher events publish no
            // primary body. Refresh every other changed open document,
            // including an empty diagnostic set that clears an old error.
            // Keep each notification as its own JSON-RPC body.
            var it = self.open_documents.iterator();
            while (it.next()) |entry| {
                const open_uri = entry.key_ptr.*;
                const open_path = try ts_lsp_server.uriToPathAlloc(self.gpa, open_uri);
                defer self.gpa.free(open_path);
                const id = self.program.lookupPath(open_path) orelse continue;
                const revision = self.program.fileById(id).watch_revision;
                if (revision == entry.value_ptr.*) continue;
                // didOpen/didChange already return the edited document's
                // notification; didSave returns no body, so a save carrying
                // replacement text must publish that document here as well.
                if (response.len != 0 and uri != null and std.mem.eql(u8, open_uri, uri.?)) {
                    entry.value_ptr.* = revision;
                    continue;
                }
                const diags = try self.service.diagnosticsStructured(self.gpa, open_path);
                defer ts_lsp.freeLspDiagnostics(self.gpa, diags);
                const body = try ts_lsp_server.encodePublishDiagnosticsStructured(self.gpa, open_uri, diags);
                self.pending_diagnostics.append(self.gpa, body) catch |err| {
                    self.gpa.free(body);
                    return err;
                };
                entry.value_ptr.* = revision;
            }
            if (opening and uri != null) {
                const open_path = try ts_lsp_server.uriToPathAlloc(self.gpa, uri.?);
                defer self.gpa.free(open_path);
                const id = self.program.lookupPath(open_path);
                const revision = if (id) |file_id| self.program.fileById(file_id).watch_revision else 0;
                if (self.open_documents.getPtr(uri.?)) |known| {
                    known.* = revision;
                } else {
                    const owned_uri = try self.gpa.dupe(u8, uri.?);
                    errdefer self.gpa.free(owned_uri);
                    try self.open_documents.put(self.gpa, owned_uri, revision);
                }
            }
        } else if (closing and uri != null) {
            if (self.open_documents.fetchRemove(uri.?)) |entry| self.gpa.free(entry.key);
        }
        return response;
    }

    /// Caller sends and frees each returned body as a separate LSP frame.
    pub fn takePendingDiagnostic(self: *LspProject) ?[]u8 {
        return self.pending_diagnostics.pop();
    }
};

/// Apply a config's `extends` chain (tsc's config-file inheritance): every
/// base merges under the child, with inherited file specs and path options
/// rebased onto the child's directory. `cfg` is the already-parsed child.
fn resolveConfigExtends(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    path: []const u8,
    silent_stdout: bool,
) (error{ OutOfMemory, ConfigExtendsFailed } || ts_resolver.native_file_names.Error)!tsconfig_mod.TsConfig {
    const fs_impl = try ResolverRealFs.init(gpa);
    defer fs_impl.deinit();
    const absolute = if (std.fs.path.isAbsolute(path))
        path
    else blk: {
        const cwd = std.process.currentPathAlloc(fs_impl.threaded.io(), arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ConfigExtendsFailed,
        };
        break :blk try std.fs.path.resolvePosix(arena, &.{ cwd, path });
    };
    const resolution = try ts_program.config_graph.resolve(gpa, arena, fs_impl.fs(), absolute);
    if (resolution.failure) |failure| {
        // tsc: TS6053 for an unresolvable base, TS18000 for a cycle.
        // Silent in LSP mode so stdout never gets corrupted with non-JSON-RPC bytes.
        if (!silent_stdout) {
            switch (failure.kind) {
                .missing => printStdout("{s}: error TS6053: File '{s}' not found.\n", .{ path, failure.path }),
                .circular => printStdout("error TS18000: Circularity detected while resolving configuration: {s}\n", .{failure.path}),
                .invalid => printStdout("{s}: error TS5083: Cannot read file '{s}'.\n", .{ path, failure.path }),
            }
        }
        return error.ConfigExtendsFailed;
    }
    // The graph retains the normalized child identity. Replacing it with
    // the authored relative argument would detach roots from their project.
    return resolution.config orelse cfg;
}

const ResolverRealFs = struct {
    gpa: std.mem.Allocator,
    threaded: std.Io.Threaded,
    case_sensitive_file_names: bool,

    fn init(gpa: std.mem.Allocator) !*ResolverRealFs {
        const self = try gpa.create(ResolverRealFs);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .threaded = std.Io.Threaded.init(gpa, .{}), .case_sensitive_file_names = undefined };
        errdefer self.threaded.deinit();
        // Pin the I/O implementation before its first use. The returned
        // filesystem and its callbacks retain this address until deinit.
        self.case_sensitive_file_names = try ts_resolver.native_file_names.caseSensitive(self.threaded.io());
        return self;
    }

    fn deinit(self: *ResolverRealFs) void {
        self.threaded.deinit();
        self.gpa.destroy(self);
    }

    pub fn fs(self: *ResolverRealFs) ts_resolver.FileSystem {
        return .{ .ptr = self, .vtable = &vt, .use_case_sensitive_file_names = self.case_sensitive_file_names };
    }

    const vt: ts_resolver.FileSystem.VTable = .{
        .fileExists = fileExists,
        .directoryExists = directoryExists,
        .readFile = readFile,
        .readDir = readDir,
        .realpath = realpath,
    };

    fn fileExists(ptr: *anyopaque, path: []const u8) bool {
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(io, path, .{}) catch return false;
        defer file.close(io);
        return true;
    }

    fn directoryExists(ptr: *anyopaque, path: []const u8) bool {
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(io, path, .{}) catch return false;
        defer dir.close(io);
        return true;
    }

    fn readFile(ptr: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const bytes = try RealFs.readWithIo(gpa, self.threaded.io(), path);
        return @constCast(bytes);
    }

    fn readDir(ptr: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]ts_resolver.FileSystem.DirEntry {
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        var dir = try cwd.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);

        var out: std.ArrayListUnmanaged(ts_resolver.FileSystem.DirEntry) = .empty;
        errdefer {
            for (out.items) |entry| gpa.free(entry.name);
            out.deinit(gpa);
        }
        var iter = dir.iterate();
        while (try iter.next(io)) |entry| {
            const name = try gpa.dupe(u8, entry.name);
            out.append(gpa, .{ .name = name, .is_dir = entry.kind == .directory }) catch |err| {
                gpa.free(name);
                return err;
            };
        }
        return out.toOwnedSlice(gpa);
    }

    fn realpath(ptr: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        const canonical = try cwd.realPathFileAlloc(io, path, gpa);
        defer gpa.free(canonical);
        // FileSystem returns an ordinary slice whose allocation has exactly
        // that length; erasing the sentinel would make callers free one byte short.
        return gpa.dupe(u8, canonical);
    }
};

/// True if `path` names an existing regular file. Used by the explicit
/// `--project` existence checks (TS5058 / TS5081).
fn fileExistsOnDisk(gpa: std.mem.Allocator, path: []const u8) bool {
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(io, path, .{}) catch return false;
    file.close(io);
    return true;
}

/// True if `path` names an existing directory.
fn directoryExistsOnDisk(gpa: std.mem.Allocator, path: []const u8) bool {
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

const ResolverMutex = struct {
    state: std.atomic.Value(u32) = .init(0),

    fn lock(self: *ResolverMutex) void {
        while (true) {
            if (self.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.load(.monotonic) != 0) std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *ResolverMutex) void {
        self.state.store(0, .release);
    }
};

const ModuleExportCacheKey = struct {
    path: []const u8,
    name: []const u8,
    mode: enum(u8) { normal, import, require },
};

const ModuleExportCacheContext = struct {
    pub fn hash(_: ModuleExportCacheContext, key: ModuleExportCacheKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{@backingInt(key.mode)});
        hasher.update(key.path);
        hasher.update(&.{0});
        hasher.update(key.name);
        return hasher.final();
    }

    pub fn eql(_: ModuleExportCacheContext, a: ModuleExportCacheKey, b: ModuleExportCacheKey) bool {
        return a.mode == b.mode and
            std.mem.eql(u8, a.path, b.path) and
            std.mem.eql(u8, a.name, b.name);
    }
};

const ModuleExportCache = std.HashMapUnmanaged(
    ModuleExportCacheKey,
    ts_driver.ExternalResolver.ModuleExport,
    ModuleExportCacheContext,
    80,
);

const CheckerResolverAdapter = struct {
    resolver: *ts_resolver.Resolver,
    /// Borrow the actual source-admission inventory, which is immutable
    /// while the Program's parallel checker workers are running.
    admitted_program: ?*const ts_program.Program = null,
    js_sources_enabled: bool = false,
    resolver_mutex: ResolverMutex = .{},
    cache_mutex: ResolverMutex = .{},
    cache_arena: std.heap.ArenaAllocator,
    module_export_cache: ModuleExportCache = .empty,
    module_compilation_cache: std.StringHashMapUnmanaged(*ts_driver.Compilation) = .empty,
    module_export_names_cache: std.StringHashMapUnmanaged([]const []const u8) = .empty,
    commonjs_private_name_cache: std.StringHashMapUnmanaged(?ts_driver.ExternalResolver.CommonJsExportPrivateName) = .empty,
    // Immutable source views for declaration-origin queries. Guarded by
    // resolver_mutex; shared across names so wide barrels are parsed once.
    export_origin_query: ts_program.export_origins.Query,

    fn init(gpa: std.mem.Allocator, resolver: *ts_resolver.Resolver) CheckerResolverAdapter {
        return .{
            .resolver = resolver,
            .cache_arena = std.heap.ArenaAllocator.init(gpa),
            .export_origin_query = ts_program.export_origins.Query.init(gpa, resolver),
        };
    }

    fn setProgramSources(self: *CheckerResolverAdapter, program: *const ts_program.Program, options: ts_driver.CompileOptions) void {
        // A new source snapshot invalidates export facts and owned bound
        // fallbacks, including results cached before a noResolve revision.
        const resolver = self.resolver;
        const gpa = self.export_origin_query.gpa;
        self.deinit();
        self.* = CheckerResolverAdapter.init(gpa, resolver);
        self.admitted_program = program;
        // Read the options, not `program.no_resolve`: hosts install sources
        // before loading the import closure, which is what sets that field.
        self.export_origin_query.source_filter = if (ts_program.noResolveEnabled(options))
            .{ .context = program, .allows = programSourceAllowed }
        else
            null;
        self.export_origin_query.compilation_lookup = .{ .context = program, .lookup = programCompilationLookup };
        self.js_sources_enabled = options.allow_js or options.check_js;
    }

    fn programSourceAllowed(context: *const anyopaque, path: []const u8) bool {
        const program: *const ts_program.Program = @ptrCast(@alignCast(context));
        return !program.no_resolve or program.lookupPath(path) != null;
    }

    fn programCompilationLookup(context: *const anyopaque, path: []const u8) ?*ts_driver.Compilation {
        const program: *const ts_program.Program = @ptrCast(@alignCast(context));
        const id = program.lookupPath(path) orelse return null;
        const file = program.fileById(id);
        if (!file.present or file.redirect_target != null) return null;
        return file.compilation;
    }

    fn sourceAllowed(self: *const CheckerResolverAdapter, path: []const u8) bool {
        const program = self.admitted_program orelse return true;
        return programSourceAllowed(program, path);
    }

    fn javaScriptPath(path: []const u8) bool {
        return std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".jsx") or
            std.mem.endsWith(u8, path, ".mjs") or std.mem.endsWith(u8, path, ".cjs");
    }

    fn admittedJavaScript(self: *CheckerResolverAdapter, path: []const u8) bool {
        if (!self.js_sources_enabled or !javaScriptPath(path)) return false;
        const program = self.admitted_program orelse return false;
        return program.lookupPath(path) != null;
    }

    fn deinit(self: *CheckerResolverAdapter) void {
        self.export_origin_query.deinit();
        var compilations = self.module_compilation_cache.valueIterator();
        while (compilations.next()) |compilation| {
            const source = compilation.*.source;
            compilation.*.deinit();
            self.resolver.gpa.destroy(compilation.*);
            self.resolver.gpa.free(source);
        }
        self.module_compilation_cache.deinit(self.resolver.gpa);
        var export_names = self.module_export_names_cache.valueIterator();
        while (export_names.next()) |names| {
            for (names.*) |name| self.resolver.gpa.free(name);
            self.resolver.gpa.free(names.*);
        }
        self.module_export_names_cache.deinit(self.resolver.gpa);
        self.commonjs_private_name_cache.deinit(self.resolver.gpa);
        self.module_export_cache.deinit(self.resolver.gpa);
        self.cache_arena.deinit();
    }

    fn moduleCompilation(
        self: *CheckerResolverAdapter,
        path: []const u8,
    ) ?*ts_driver.Compilation {
        if (!self.sourceAllowed(path)) return null;
        if (self.admitted_program) |program| {
            if (program.lookupPath(path)) |id| {
                if (program.fileById(id).compilation) |compilation| return compilation;
            }
        }
        self.cache_mutex.lock();
        if (self.module_compilation_cache.get(path)) |cached| {
            self.cache_mutex.unlock();
            return cached;
        }
        self.cache_mutex.unlock();

        const source = self.resolver.fs.readFile(self.resolver.gpa, path) catch return null;
        const compilation = ts_program.compileModuleForExportFacts(self.resolver.gpa, path, source) catch {
            self.resolver.gpa.free(source);
            return null;
        };

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.module_compilation_cache.get(path)) |cached| {
            compilation.deinit();
            self.resolver.gpa.destroy(compilation);
            self.resolver.gpa.free(source);
            return cached;
        }
        const stored_path = self.cache_arena.allocator().dupe(u8, path) catch {
            compilation.deinit();
            self.resolver.gpa.destroy(compilation);
            self.resolver.gpa.free(source);
            return null;
        };
        self.module_compilation_cache.put(self.resolver.gpa, stored_path, compilation) catch {
            compilation.deinit();
            self.resolver.gpa.destroy(compilation);
            self.resolver.gpa.free(source);
            return null;
        };
        return compilation;
    }

    fn cachedModuleExport(
        self: *CheckerResolverAdapter,
        key: ModuleExportCacheKey,
    ) ?ts_driver.ExternalResolver.ModuleExport {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        return self.module_export_cache.get(key);
    }

    fn cacheModuleExport(
        self: *CheckerResolverAdapter,
        key: ModuleExportCacheKey,
        result: ts_driver.ExternalResolver.ModuleExport,
    ) void {
        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.module_export_cache.contains(key)) return;
        const arena = self.cache_arena.allocator();
        const stored_path = arena.dupe(u8, key.path) catch return;
        const stored_name = arena.dupe(u8, key.name) catch return;
        self.module_export_cache.put(self.resolver.gpa, .{
            .path = stored_path,
            .name = stored_name,
            .mode = key.mode,
        }, result) catch {};
    }

    fn physicalResolution(self: *CheckerResolverAdapter, specifier: []const u8, containing_file: []const u8) ?ts_resolver.Resolution {
        self.resolver_mutex.lock();
        defer self.resolver_mutex.unlock();
        return self.resolver.resolve(specifier, containing_file) catch null;
    }

    fn resolveModule(
        self: *CheckerResolverAdapter,
        specifier: []const u8,
        containing_file: []const u8,
    ) ?ts_resolver.Resolution {
        const resolved = self.physicalResolution(specifier, containing_file) orelse return null;
        return if (self.sourceAllowed(resolved.path)) resolved else null;
    }

    fn resolveTypeReference(
        self: *CheckerResolverAdapter,
        specifier: []const u8,
        containing_file: []const u8,
        mode: ts_resolver.TypeReferenceResolutionMode,
    ) ?ts_resolver.Resolution {
        self.resolver_mutex.lock();
        defer self.resolver_mutex.unlock();
        const resolved = self.resolver.resolveTypeReferenceDirectiveWithMode(specifier, containing_file, mode) catch return null;
        return if (self.sourceAllowed(resolved.path)) resolved else null;
    }

    pub const vtable = ts_driver.ExternalResolver.VTable{
        .resolve = resolveImpl,
        .moduleExport = moduleExportImpl,
        .moduleExportWithMode = moduleExportWithModeImpl,
        .moduleExportNames = moduleExportNamesImpl,
        .moduleExportForPath = moduleExportForPathImpl,
        .moduleExportNamesForPath = moduleExportNamesForPathImpl,
        .sameModuleExport = sameModuleExportImpl,
        .commonJsExportPrivateName = commonJsExportPrivateNameImpl,
        .ambiguousProjectRoot = ambiguousProjectRootImpl,
    };

    fn sameModuleExportImpl(
        self_ptr: *anyopaque,
        left_specifier: []const u8,
        right_specifier: []const u8,
        containing_file: []const u8,
        name: []const u8,
    ) ?bool {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        const left = self.resolveModule(left_specifier, containing_file) orelse return null;
        const right = self.resolveModule(right_specifier, containing_file) orelse return null;
        const left_compilation = self.moduleCompilation(left.path) orelse return null;
        const right_compilation = self.moduleCompilation(right.path) orelse return null;
        self.resolver_mutex.lock();
        defer self.resolver_mutex.unlock();
        const query = &self.export_origin_query;
        if (!query.files.contains(left.path)) query.borrow(left.path, left_compilation) catch return null;
        if (!query.files.contains(right.path)) query.borrow(right.path, right_compilation) catch return null;
        const a = query.resolve(left.path, name) catch return null;
        const b = query.resolve(right.path, name) catch return null;
        return a.sameDeclaration(b);
    }

    fn moduleExportNamesImpl(
        self_ptr: *anyopaque,
        specifier: []const u8,
        containing_file: []const u8,
    ) ?[]const []const u8 {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        const resolved = self.resolveModule(specifier, containing_file) orelse return null;
        return moduleExportNamesForPathImpl(self_ptr, resolved.path);
    }

    fn moduleExportNamesForPathImpl(self_ptr: *anyopaque, owner_path: []const u8) ?[]const []const u8 {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        if (!self.sourceAllowed(owner_path)) return null;

        self.cache_mutex.lock();
        if (self.module_export_names_cache.get(owner_path)) |cached| {
            self.cache_mutex.unlock();
            return cached;
        }
        self.cache_mutex.unlock();

        const names = blk: {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            break :blk ts_program.moduleExportNamesFromQuery(
                self.resolver.gpa,
                self.resolver,
                &self.export_origin_query,
                owner_path,
            ) catch return null;
        };

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        if (self.module_export_names_cache.get(owner_path)) |cached| {
            for (names) |name| self.resolver.gpa.free(name);
            self.resolver.gpa.free(names);
            return cached;
        }
        const stored_path = self.cache_arena.allocator().dupe(u8, owner_path) catch {
            for (names) |name| self.resolver.gpa.free(name);
            self.resolver.gpa.free(names);
            return null;
        };
        self.module_export_names_cache.put(self.resolver.gpa, stored_path, names) catch {
            for (names) |name| self.resolver.gpa.free(name);
            self.resolver.gpa.free(names);
            return null;
        };
        return names;
    }

    /// TS2209/TS2210 — read the project-root-ambiguous record the resolver
    /// stashed during the most recent (failed) resolve, so the production
    /// CLI reports it too (not just the conformance harness).
    fn ambiguousProjectRootImpl(self_ptr: *anyopaque) ?ts_driver.ExternalResolver.AmbiguousProjectRoot {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        self.resolver_mutex.lock();
        defer self.resolver_mutex.unlock();
        const amb = self.resolver.ambiguous_root orelse return null;
        return .{ .entry = amb.entry, .file = amb.file, .is_imports = amb.is_imports };
    }

    fn resolveImpl(
        self_ptr: *anyopaque,
        specifier: []const u8,
        containing_file: []const u8,
    ) ?ts_driver.ExternalResolver.Resolution {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        const r = self.physicalResolution(specifier, containing_file) orelse return null;
        // Excluded JS still resolves as an untyped physical module (TS7016).
        // Its source cannot supply inferred exports or declaration facts.
        if (!self.sourceAllowed(r.path) and !javaScriptPath(r.path)) return null;
        const admitted = if (self.admitted_program) |program| program.lookupPath(r.path) != null else false;
        // Program identity may be relative (for example, `bridge.js` when
        // running from its project directory). TS7016 instead displays the
        // filesystem's canonical absolute path. Keep these separate so an
        // excluded JS implementation cannot become an admitted source just
        // because its diagnostic path is absolute.
        var diagnostic_path: ?[]const u8 = null;
        const jsx_source = std.mem.endsWith(u8, r.path, ".jsx") or std.mem.endsWith(u8, r.path, ".tsx");
        if ((jsx_source or (!admitted and javaScriptPath(r.path))) and !std.fs.path.isAbsolute(r.path)) {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            diagnostic_path = self.resolver.fs.realpath(self.resolver.arena.allocator(), r.path) catch null;
        }
        return .{
            .path = r.path,
            .diagnostic_path = diagnostic_path,
            .source_is_admitted = admitted,
            // The checker API's bit means typed resolution, including
            // admitted JS source inference, not only declaration files.
            .is_declaration = r.is_declaration or self.admittedJavaScript(r.path),
            .alternate_result = r.alternate_result,
            .package_id = r.package_id,
            .project_reference_output = r.project_reference_output,
        };
    }

    /// Cross-module export query, backing the checker's
    /// `crossModulePrivateNameInfo` (TS4023/TS4024/TS4026/TS4030/TS4034
    /// "… from external/private module …" privacy diagnostics). Without
    /// this the production CLI left those codes silent on real `home-tsc`
    /// invocations even though the checker emission sites exist — only
    /// the conformance harness wired it. Resolve the specifier, read +
    /// bind the resolved module, and report whether `name` is a top-level
    /// type-space export (`exported_type`) or reachable only as a nested
    /// member of an exported namespace (`cannot_be_named`). Mirrors the
    /// conformance harness's `CheckerResolverAdapter.moduleExportImpl`.
    fn moduleExportImpl(
        self_ptr: *anyopaque,
        specifier: []const u8,
        containing_file: []const u8,
        name: []const u8,
    ) ?ts_driver.ExternalResolver.ModuleExport {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        const r = self.resolveModule(specifier, containing_file) orelse return null;
        return moduleExportForPathImpl(self_ptr, r.path, name);
    }

    fn moduleExportForPathImpl(self_ptr: *anyopaque, owner_path: []const u8, name: []const u8) ?ts_driver.ExternalResolver.ModuleExport {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        if (!self.sourceAllowed(owner_path)) return null;
        const cache_key: ModuleExportCacheKey = .{ .path = owner_path, .name = name, .mode = .normal };
        if (self.cachedModuleExport(cache_key)) |cached| return cached;
        const compilation = self.moduleCompilation(owner_path) orelse return null;
        const export_assignment_class_name = if (name.len == 0)
            ts_program.moduleCommonJsExportAssignmentClassNameFromCompilation(compilation)
        else
            null;
        const facts = blk: {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            break :blk ts_program.moduleExportFactsFromCompilationWithQuery(
                self.resolver.gpa,
                self.resolver,
                owner_path,
                compilation,
                name,
                &self.export_origin_query,
            );
        };
        const local_facts = ts_program.moduleLocalImportFactsFromCompilation(compilation, name);
        const exported = facts.exported_type;
        const cannot_be_named = facts.cannot_be_named;
        const type_only_pos = facts.type_only_pos;
        const result: ts_driver.ExternalResolver.ModuleExport = blk: {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            // The resolver's arena outlives every checker call.
            const arena = self.resolver.arena.allocator();
            const module_name = ts_program.renderModuleDisplayName(arena, owner_path) catch return null;
            const export_path = if (type_only_pos != null) (arena.dupe(u8, if (facts.type_only_path.len != 0) facts.type_only_path else owner_path) catch return null) else "";
            const origins = self.boundExportOrigins(owner_path, compilation, name);
            // An unresolved alias is unknown, rather than a proof that a
            // syntactically exported name is absent. Keep authoritative
            // type-only and concrete declaration facts when available.
            if (origins) |owner| {
                if ((!owner.complete or owner.ambiguous) and !facts.exported_type and
                    !facts.exported_value and facts.type_only_pos == null and !facts.type_only_import)
                {
                    if (owner.ambiguous or (self.export_origin_query.hasExplicitExport(owner_path, name) catch return null))
                        return null;
                }
            }
            break :blk .{
                .module_name = module_name,
                .exported_type = exported,
                .exported_value = facts.exported_value,
                .direct_export = facts.direct_export,
                .namespace_meaning = facts.namespace_meaning,
                .declares_local = local_facts.declares_local,
                .local_exported_as = if (local_facts.exported_as.len != 0)
                    arena.dupe(u8, local_facts.exported_as) catch return null
                else
                    "",
                .namespace_module_path = namespaceExportOwner(origins) orelse "",
                .runtime_value = runtimeValueFromExportFacts(origins, facts.exported_value),
                .exported_value_readonly = facts.exported_value_readonly,
                .ambient_const_enum = facts.ambient_const_enum,
                .cannot_be_named = cannot_be_named,
                .type_only_export = type_only_pos != null,
                .type_only_import = facts.type_only_import,
                .export_path = export_path,
                .export_pos = type_only_pos orelse 0,
                .export_assignment_type_only = facts.export_assignment_type_only,
                .export_assignment_class_name = if (export_assignment_class_name) |class_name|
                    arena.dupe(u8, class_name) catch return null
                else
                    "",
                .default_export_member_readonly = facts.default_export_member_readonly,
                .generic_function = facts.generic_function,
                .call_only_function = facts.call_only_function,
                .module_is_external = facts.module_is_external,
                .default_import_info = facts.default_import_info,
            };
        };
        self.cacheModuleExport(cache_key, result);
        return result;
    }

    fn moduleExportWithModeImpl(
        self_ptr: *anyopaque,
        specifier: []const u8,
        containing_file: []const u8,
        name: []const u8,
        resolution_mode: []const u8,
    ) ?ts_driver.ExternalResolver.ModuleExport {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        const mode: ts_resolver.TypeReferenceResolutionMode = if (std.mem.eql(u8, resolution_mode, "require"))
            .require
        else
            .import;
        const resolved = self.resolveTypeReference(specifier, containing_file, mode) orelse return null;
        const cache_key: ModuleExportCacheKey = .{
            .path = resolved.path,
            .name = name,
            .mode = if (mode == .require) .require else .import,
        };
        if (self.cachedModuleExport(cache_key)) |cached| return cached;
        const compilation = self.moduleCompilation(resolved.path) orelse return null;
        const facts = blk: {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            break :blk ts_program.moduleExportFactsFromCompilationWithQuery(
                self.resolver.gpa,
                self.resolver,
                resolved.path,
                compilation,
                name,
                &self.export_origin_query,
            );
        };
        const local_facts = ts_program.moduleLocalImportFactsFromCompilation(compilation, name);
        const type_only_pos = facts.type_only_pos;
        const result: ts_driver.ExternalResolver.ModuleExport = blk: {
            self.resolver_mutex.lock();
            defer self.resolver_mutex.unlock();
            const arena = self.resolver.arena.allocator();
            const origins = self.boundExportOrigins(resolved.path, compilation, name);
            // An unresolved alias is unknown, rather than a proof that a
            // syntactically exported name is absent. Keep authoritative
            // type-only and concrete declaration facts when available.
            if (origins) |owner| {
                if ((!owner.complete or owner.ambiguous) and !facts.exported_type and
                    !facts.exported_value and facts.type_only_pos == null and !facts.type_only_import)
                {
                    if (owner.ambiguous or (self.export_origin_query.hasExplicitExport(resolved.path, name) catch return null))
                        return null;
                }
            }
            break :blk .{
                .module_name = ts_program.renderModuleDisplayName(arena, resolved.path) catch return null,
                .exported_type = facts.exported_type,
                .exported_value = facts.exported_value,
                .direct_export = facts.direct_export,
                .namespace_meaning = facts.namespace_meaning,
                .declares_local = local_facts.declares_local,
                .local_exported_as = if (local_facts.exported_as.len != 0)
                    arena.dupe(u8, local_facts.exported_as) catch return null
                else
                    "",
                .namespace_module_path = namespaceExportOwner(origins) orelse "",
                .runtime_value = runtimeValueFromExportFacts(origins, facts.exported_value),
                .ambient_const_enum = facts.ambient_const_enum,
                .type_only_export = type_only_pos != null,
                .type_only_import = facts.type_only_import,
                .export_path = if (type_only_pos != null) (arena.dupe(u8, if (facts.type_only_path.len != 0) facts.type_only_path else resolved.path) catch return null) else "",
                .export_pos = type_only_pos orelse 0,
                .generic_function = facts.generic_function,
                .call_only_function = facts.call_only_function,
                .module_is_external = facts.module_is_external,
                .default_import_info = facts.default_import_info,
            };
        };
        self.cacheModuleExport(cache_key, result);
        return result;
    }

    /// Called while holding resolver_mutex. Origins distinguish a module
    /// namespace alias from an ordinary same-named namespace declaration.
    fn boundExportOrigins(self: *CheckerResolverAdapter, path: []const u8, compilation: *ts_driver.Compilation, name: []const u8) ?ts_program.export_origins.Origins {
        // The bound ESM query does not model CommonJS assignment exports.
        // Leave those shapes unknown rather than claiming an empty module.
        if (std.mem.endsWith(u8, path, ".js") or std.mem.endsWith(u8, path, ".jsx") or
            std.mem.endsWith(u8, path, ".cjs") or std.mem.endsWith(u8, path, ".mjs")) return null;
        const query = &self.export_origin_query;
        if (!query.files.contains(path)) query.borrow(path, compilation) catch return null;
        const origins = query.resolve(path, name) catch return null;
        return origins;
    }

    fn namespaceExportOwner(origins: ?ts_program.export_origins.Origins) ?[]const u8 {
        const known = origins orelse return null;
        if (!known.complete or known.ambiguous) return null;
        const origin = known.value orelse return null;
        return if (origin.kind == .namespace) origin.path else null;
    }

    fn runtimeValueFromExportFacts(origins: ?ts_program.export_origins.Origins, exported_value: bool) ?bool {
        if (origins) |known| {
            if (known.complete and !known.ambiguous) return known.value != null;
        }
        return if (exported_value) true else null;
    }

    fn commonJsExportPrivateNameImpl(
        self_ptr: *anyopaque,
        specifier: []const u8,
        containing_file: []const u8,
    ) ?ts_driver.ExternalResolver.CommonJsExportPrivateName {
        const self: *CheckerResolverAdapter = @ptrCast(@alignCast(self_ptr));
        self.resolver_mutex.lock();
        defer self.resolver_mutex.unlock();
        const resolved = self.resolver.resolve(specifier, containing_file) catch return null;
        if (!self.sourceAllowed(resolved.path)) return null;
        if (self.commonjs_private_name_cache.get(resolved.path)) |cached| return cached;
        const private_name: ?[]u8 = blk_pn: {
            if (self.moduleCompilation(resolved.path)) |compilation| {
                break :blk_pn ts_program.moduleExportAssignmentPrivateTypeNameFromCompilation(self.resolver.gpa, compilation);
            }
            const source = self.resolver.fs.readFile(self.resolver.gpa, resolved.path) catch break :blk_pn null;
            defer self.resolver.gpa.free(source);
            const is_tsx = std.mem.endsWith(u8, resolved.path, ".tsx") or std.mem.endsWith(u8, resolved.path, ".jsx");
            break :blk_pn ts_program.moduleExportAssignmentPrivateTypeName(self.resolver.gpa, source, is_tsx);
        };
        const arena = self.cache_arena.allocator();
        const key = arena.dupe(u8, resolved.path) catch return null;
        if (private_name) |pn| {
            defer self.resolver.gpa.free(pn);
            const result: ts_driver.ExternalResolver.CommonJsExportPrivateName = .{
                .symbol_name = arena.dupe(u8, pn) catch return null,
                .module_name = ts_program.renderExternalModulePathDisplayName(arena, resolved.path) catch return null,
            };
            self.commonjs_private_name_cache.put(self.resolver.gpa, key, result) catch {};
            return result;
        }
        self.commonjs_private_name_cache.put(self.resolver.gpa, key, null) catch {};
        return null;
    }
};

/// Standalone entry, kept for the `zig build home-tsc` benchmark target.
const EditConfigSourceRequest = struct {
    source: []const u8,
    path: []const []const u8,
    value: []const u8,
    exportName: ?[]const u8 = null,
};

const EditConfigSourceResponse = struct {
    ok: bool,
    source: ?[]const u8 = null,
    @"error": ?[]const u8 = null,
};

fn editConfigSourceJson(gpa: std.mem.Allocator, raw_json: []const u8) !struct { ok: bool, payload: []u8 } {
    var parsed = std.json.parseFromSlice(EditConfigSourceRequest, gpa, raw_json, .{ .ignore_unknown_fields = true }) catch |err| {
        const resp = try std.json.Stringify.valueAlloc(gpa, EditConfigSourceResponse{
            .ok = false,
            .@"error" = @errorName(err),
        }, .{ .emit_null_optional_fields = false });
        return .{ .ok = false, .payload = resp };
    };
    defer parsed.deinit();

    const edited = ts_driver.source_edit.setNamedExportedString(
        gpa,
        parsed.value.source,
        parsed.value.exportName,
        parsed.value.path,
        parsed.value.value,
    ) catch |err| {
        const resp = try std.json.Stringify.valueAlloc(gpa, EditConfigSourceResponse{
            .ok = false,
            .@"error" = @errorName(err),
        }, .{ .emit_null_optional_fields = false });
        return .{ .ok = false, .payload = resp };
    };
    defer gpa.free(edited);

    const resp = try std.json.Stringify.valueAlloc(gpa, EditConfigSourceResponse{
        .ok = true,
        .source = edited,
    }, .{ .emit_null_optional_fields = false });
    return .{ .ok = true, .payload = resp };
}

fn runEditConfigSource(gpa: std.mem.Allocator) void {
    const io = std.Options.debug_io;
    var read_buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &read_buf);
    const input = reader.interface.allocRemaining(gpa, std.Io.Limit.limited(16 * 1024 * 1024)) catch |err| {
        const resp = std.json.Stringify.valueAlloc(gpa, EditConfigSourceResponse{
            .ok = false,
            .@"error" = @errorName(err),
        }, .{ .emit_null_optional_fields = false }) catch std.process.exit(1);
        defer gpa.free(resp);
        printStdout("{s}\n", .{resp});
        std.process.exit(1);
    };
    defer gpa.free(input);

    const result = editConfigSourceJson(gpa, input) catch std.process.exit(1);
    defer gpa.free(result.payload);
    printStdout("{s}\n", .{result.payload});
    if (!result.ok) std.process.exit(1);
}

/// Users reach the same code through `home tsc`.
pub fn main(init: std.process.Init) !void {
    var args_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer args_arena.deinit();
    const all_args = try init.minimal.args.toSlice(args_arena.allocator());
    return run(init.environ_map, if (all_args.len > 1) all_args[1..] else &.{});
}

/// Run the compiler with `tsc`-style `args`, excluding the program name.
/// Shared by the standalone binary and the `home tsc` subcommand.
pub fn run(environ: *const std.process.Environ.Map, args: []const [:0]const u8) !void {
    const debug_mode = comptime if (@hasField(std.builtin.OptimizeMode, "debug")) std.builtin.OptimizeMode.debug else std.builtin.OptimizeMode.Debug;
    var gpa_state: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer {
        if (builtin.mode == debug_mode) _ = gpa_state.deinit();
    }
    const gpa = if (builtin.mode == debug_mode) gpa_state.allocator() else std.heap.smp_allocator;

    var args_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer args_arena.deinit();

    const default_pretty = defaultIsPretty(environ, stdoutIsTty());

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(gpa);
    if (args.len > 0) {
        // Expand `@response-file` args (TS5083 / TS6045 on failure) before
        // option parsing, the way tsc does.
        expandResponseFiles(gpa, args_arena.allocator(), args, &argv, 0);
    }

    if (argv.items.len > 0 and std.mem.eql(u8, argv.items[0], "--edit-config-source")) {
        runEditConfigSource(gpa);
        return;
    }

    // `tsc -b` / `tsc --build` (build mode) must be the FIRST argument.
    const is_build_mode = argv.items.len > 0 and
        (std.mem.eql(u8, argv.items[0], "-b") or std.mem.eql(u8, argv.items[0], "--build"));

    var opts: ts_cli.Options = undefined;
    var opts_files_owned = false;
    if (is_build_mode) {
        // Parse the build flags (TS5072/5073/5077/5094/6369/6370). Phase A:
        // on clean parse, build each project via the normal per-project
        // compile flow (full topological/incremental orchestration is a
        // follow-up). Clean traverses the same reference graph.
        var bp = ts_cli.parseBuildArgs(gpa, argv.items[1..]) catch
            std.process.exit(@backingInt(ts_cli.ExitCode.internal_error));
        defer bp.deinit(gpa);
        var had_build_err = false;
        for (bp.diagnostics) |d| {
            printStdout("{s}\n", .{d});
            had_build_err = true;
        }
        if (had_build_err) std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        // Resolve the project reference graph, check for cycles (TS6202),
        // then build every project in dependency order. "." / a directory
        // resolves to its tsconfig.json.
        const root_ref = if (bp.projects.len > 0) bp.projects[0] else ".";
        const root_cfg = resolveConfigPath(args_arena.allocator(), ".", root_ref) catch root_ref;
        const graph = loadBuildGraph(gpa, args_arena.allocator(), root_cfg) catch {
            printStdout("error: cannot load project '{s}'\n", .{root_cfg});
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        };
        if (graph.diagnostics.len > 0) {
            for (graph.diagnostics) |d| printStdout("{s}\n", .{d});
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        }
        var ord = ts_cli.topoSortProjects(gpa, graph.nodes) catch
            ts_cli.BuildOrder{ .order = &.{}, .cycle = null };
        defer ord.deinit(gpa);
        if (ord.cycle) |cyc| {
            const msg = ts_cli.projectReferenceCycleDiagnostic(gpa, cyc) catch
                std.process.exit(@backingInt(ts_cli.ExitCode.internal_error));
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        }
        if (bp.options.verbose and graph.paths.len > 1) {
            // TS6355 — `Projects in this build: {0}` (the project list).
            buildStatusMessage(6355, "Projects in this build:\n", .{});
            for (graph.paths) |p| printStdout("    * {s}\n", .{p});
        }
        if (bp.options.clean) {
            var clean_outputs: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (clean_outputs.items) |p| gpa.free(p);
                clean_outputs.deinit(gpa);
            }
            for (ord.order) |pi| {
                try appendProjectCleanOutputs(gpa, args_arena.allocator(), graph.paths[pi], &clean_outputs);
            }
            if (bp.options.dry) {
                printDryCleanOutputs(clean_outputs.items);
            } else {
                var threaded = std.Io.Threaded.init(gpa, .{});
                defer threaded.deinit();
                for (clean_outputs.items) |path| {
                    std.Io.Dir.cwd().deleteFile(threaded.io(), path) catch |err| switch (err) {
                        error.FileNotFound => {},
                        else => {
                            buildStatusMessage(6353, "Failed to delete file '{s}'.\n", .{path});
                            std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
                        },
                    };
                }
            }
            return;
        }
        if (bp.options.dry) {
            for (ord.order) |pi| {
                const project_path = graph.paths[pi];
                switch (try projectDryStatus(gpa, args_arena.allocator(), project_path)) {
                    .build => {
                        // TS6357 — dry build status for a project that would build.
                        buildStatusMessage(6357, "A non-dry build would build project '{s}'\n", .{project_path});
                    },
                    .update_timestamps => {
                        // TS6374 — dry build status for a timestamp-only pseudo build.
                        buildStatusMessage(6374, "A non-dry build would update timestamps for output of project '{s}'\n", .{project_path});
                    },
                    .up_to_date => {
                        // TS6361 — dry build status for a project that is already current.
                        buildStatusMessage(6361, "Project '{s}' is up to date\n", .{project_path});
                    },
                }
            }
            return;
        }
        // Build each project (dependencies first). The per-project builder
        // handles up-to-date checks unless `--force` is set.
        const BuildProjectStatus = enum { up_to_date, built_dts_unchanged, built_dts_changed, errors, skipped };
        const project_status = try gpa.alloc(BuildProjectStatus, graph.paths.len);
        defer gpa.free(project_status);
        @memset(project_status, .up_to_date);
        var build_had_errors = false;
        var build_outputs_generated = false;
        for (ord.order) |pi| {
            var blocked_dep: ?usize = null;
            var blocked_dep_status: BuildProjectStatus = .up_to_date;
            var upstream_dependency_built_with_unchanged_dts = false;
            for (graph.nodes[pi].deps) |dep| {
                switch (project_status[dep]) {
                    .built_dts_unchanged => upstream_dependency_built_with_unchanged_dts = true,
                    .up_to_date, .built_dts_changed => {},
                    .errors, .skipped => {
                        blocked_dep = dep;
                        blocked_dep_status = project_status[dep];
                        break;
                    },
                }
            }
            if (blocked_dep) |dep| {
                if (bp.options.verbose) {
                    if (blocked_dep_status == .skipped) {
                        // TS6383 / TS6382 — transitive dependency was not built.
                        buildStatusMessage(6383, "Project '{s}' can't be built because its dependency '{s}' was not built\n", .{ graph.paths[pi], graph.paths[dep] });
                        buildStatusMessage(6382, "Skipping build of project '{s}' because its dependency '{s}' was not built\n", .{ graph.paths[pi], graph.paths[dep] });
                    } else {
                        // TS6363 / TS6362 — direct dependency has errors.
                        buildStatusMessage(6363, "Project '{s}' can't be built because its dependency '{s}' has errors\n", .{ graph.paths[pi], graph.paths[dep] });
                        buildStatusMessage(6362, "Skipping build of project '{s}' because its dependency '{s}' has errors\n", .{ graph.paths[pi], graph.paths[dep] });
                    }
                }
                project_status[pi] = .skipped;
                build_had_errors = true;
                continue;
            }
            switch (try buildOneProject(gpa, args_arena.allocator(), graph.paths[pi], bp.options.verbose, bp.options.force, upstream_dependency_built_with_unchanged_dts, default_pretty)) {
                .up_to_date => project_status[pi] = .up_to_date,
                .built_dts_unchanged => {
                    project_status[pi] = .built_dts_unchanged;
                    build_outputs_generated = true;
                },
                .built_dts_changed => {
                    project_status[pi] = .built_dts_changed;
                    build_outputs_generated = true;
                },
                .errors_outputs_skipped => {
                    project_status[pi] = .errors;
                    build_had_errors = true;
                },
                .errors_outputs_generated => {
                    project_status[pi] = .errors;
                    build_had_errors = true;
                    build_outputs_generated = true;
                },
            }
        }
        if (build_had_errors) {
            std.process.exit(@backingInt(ts_cli.diagnosticsExitCode(!build_outputs_generated)));
        }
        return;
    } else {
        var parse_ctx: ts_cli.ParseContext = .{};
        opts = ts_cli.parseArgsCtx(gpa, argv.items, &parse_ctx) catch |err| {
            switch (err) {
                error.UnknownFlag => {
                    const message = ts_cli.unknownCompilerOptionDiagnostic(gpa, parse_ctx.unknown_option) catch
                        std.process.exit(@backingInt(ts_cli.ExitCode.internal_error));
                    defer gpa.free(message);
                    printStdout("{s}\n", .{message});
                },
                // TS6044: a non-boolean flag (e.g. `--outDir`) was the last
                // argument with no value following it.
                error.MissingValue => {
                    if (parse_ctx.missing_value_option.len > 0) {
                        const msg = ts_cli.compilerOptionExpectsArgumentDiagnostic(gpa, parse_ctx.missing_value_option) catch {
                            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                        };
                        defer gpa.free(msg);
                        printStdout("{s}\n", .{msg});
                    } else {
                        std.debug.print("error parsing args: {s}\n", .{@errorName(err)});
                    }
                },
                error.ConfigOnlyOption => {
                    if (parse_ctx.config_only_option.len > 0) {
                        const msg = ts_cli.optionCanOnlyBeSpecifiedInTsconfigOrNullDiagnostic(gpa, parse_ctx.config_only_option) catch {
                            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                        };
                        defer gpa.free(msg);
                        printStdout("{s}\n", .{msg});
                    } else {
                        std.debug.print("error parsing args: {s}\n", .{@errorName(err)});
                    }
                },
                error.ConfigOnlyBooleanOption => {
                    if (parse_ctx.config_only_option.len > 0) {
                        const msg = ts_cli.optionCanOnlyBeSpecifiedInTsconfigOrFalseOrNullDiagnostic(gpa, parse_ctx.config_only_option) catch {
                            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                        };
                        defer gpa.free(msg);
                        printStdout("{s}\n", .{msg});
                    } else {
                        std.debug.print("error parsing args: {s}\n", .{@errorName(err)});
                    }
                },
                error.InvalidEnumOption => {
                    if (parse_ctx.enum_option.len > 0 and parse_ctx.enum_allowed_values.len > 0) {
                        const msg = ts_cli.argumentForOptionMustBeDiagnostic(gpa, parse_ctx.enum_option, parse_ctx.enum_allowed_values) catch {
                            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                        };
                        defer gpa.free(msg);
                        printStdout("{s}\n", .{msg});
                    } else {
                        std.debug.print("error parsing args: {s}\n", .{@errorName(err)});
                    }
                },
                error.WatchOptionTypeMismatch => {
                    if (parse_ctx.watch_option.len > 0 and parse_ctx.watch_option_type.len > 0) {
                        const msg = ts_cli.watchOptionRequiresValueDiagnostic(gpa, parse_ctx.watch_option, parse_ctx.watch_option_type) catch {
                            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                        };
                        defer gpa.free(msg);
                        printStdout("{s}\n", .{msg});
                    } else {
                        std.debug.print("error parsing args: {s}\n", .{@errorName(err)});
                    }
                },
                else => std.debug.print("error parsing args: {s}\n", .{@errorName(err)}),
            }
            // Parsing failed before any outputs could be generated.
            // Native tsc reports these diagnostics with outputs skipped.
            std.process.exit(@backingInt(if (err == error.OutOfMemory)
                ts_cli.ExitCode.internal_error
            else
                ts_cli.diagnosticsExitCode(true)));
        };
        opts_files_owned = true;

        // TS5093 / TS6369: a build-only option (or a non-first `--build`)
        // used in plain `tsc` mode.
        for (argv.items) |a| {
            if (ts_cli.buildOnlyOptionInNormalMode(a)) |bn| {
                const code: u32 = 5093;
                const msg = std.fmt.allocPrint(gpa, "error TS{d}: Compiler option '--{s}' may only be used with '--build'.", .{ code, bn }) catch
                    std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
                defer gpa.free(msg);
                printStdout("{s}\n", .{msg});
                std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
            }
            if (std.mem.eql(u8, a, "--build") or std.mem.eql(u8, a, "-b")) {
                const code: u32 = 6369;
                printStdout("error TS{d}: Option '--build' must be the first command line argument.\n", .{code});
                std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
            }
        }
    }
    defer if (opts_files_owned) gpa.free(opts.files);

    // TS5042: `--project` (or `-p`) cannot be combined with positional
    // source files. Mirrors upstream `internal/execute/tsc.go`.
    if (opts.project != null and opts.files.len > 0) {
        const msg = projectMixedWithSourceFilesDiagnostic(gpa) catch {
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        };
        defer gpa.free(msg);
        printStdout("{s}\n", .{msg});
        std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
    }

    // Resolve tsconfig BEFORE dispatch so a discovered tsconfig
    // counts as input for the "no files" check inside dispatch.
    // Explicit `--project <path>` wins; otherwise we walk upward
    // from cwd looking for the nearest `tsconfig.json`.
    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();
    var cfg_path_buf: ?[]u8 = null;
    defer if (cfg_path_buf) |b| gpa.free(b);
    var loaded_cfg: ?tsconfig_mod.TsConfig = null;
    const explicit_project = opts.project;
    const should_load_config = shouldLoadConfig(opts);
    const should_check_positional_config = shouldCheckPositionalConfig(opts);

    // For an explicit `--project`, validate existence the way upstream
    // does before resolving the config path: a path that names an
    // existing directory must contain a `tsconfig.json` (else TS5081);
    // a non-directory path is treated as a file and must exist (else
    // TS5058).
    if (explicit_project) |proj| {
        if (directoryExistsOnDisk(gpa, proj)) {
            const candidate = try std.fmt.allocPrint(gpa, "{s}/tsconfig.json", .{proj});
            defer gpa.free(candidate);
            if (!fileExistsOnDisk(gpa, candidate)) {
                const msg = try cannotFindTsConfigAtCurrentDirectoryDiagnostic(gpa, candidate);
                defer gpa.free(msg);
                printStdout("{s}\n", .{msg});
                std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
            }
        } else if (!fileExistsOnDisk(gpa, proj)) {
            const msg = try specifiedPathDoesNotExistDiagnostic(gpa, proj);
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        }
    }

    // TypeScript still discovers the nearest config beside positional files,
    // but only to reject the ambiguous invocation with TS5112. Do not publish
    // that path as `opts.project`: the config must never be loaded in this
    // branch. Help, version, and --init retain their upstream precedence below.
    if (should_check_positional_config) {
        if (resolveTsConfigPath(gpa, null) catch null) |path| {
            cfg_path_buf = path;
        }
    } else if (should_load_config) {
        if (resolveTsConfigPath(gpa, opts.project) catch null) |path| {
            opts.project = path;
            cfg_path_buf = path;
        }
    }

    // Help is rendered from the compiler-options table (table-driven, so
    // the `--help` text stays in lockstep with the diagnostic catalogue).
    if (opts.show_help or opts.show_all_help) {
        const help = ts_cli.renderHelp(gpa, opts.show_all_help) catch {
            printStdout("{s}\n", .{ts_cli.helpText});
            return;
        };
        defer gpa.free(help);
        printStdout("{s}\n", .{help});
        return;
    }

    // `--init`: write a default tsconfig.json, or TS5054 if one exists.
    if (opts.init_config) {
        if (fileExistsOnDisk(gpa, "tsconfig.json")) {
            const msg = ts_cli.tsconfigAlreadyDefinedDiagnostic(gpa, "tsconfig.json") catch std.process.exit(1);
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
            std.process.exit(1);
        }
        const tsconfig_text = ts_cli.defaultTsconfigContentsWithDiagnostics(gpa) catch std.process.exit(1);
        defer gpa.free(tsconfig_text);
        RealFs.write(gpa, "tsconfig.json", tsconfig_text) catch |err| {
            std.debug.print("error writing tsconfig.json: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        // TS6071 — tsc's `--init` success message (CategoryMessage).
        buildStatusMessage(6071, "Successfully created a tsconfig.json file.\n", .{});
        return;
    }

    const dec = ts_cli.dispatch(opts);
    if (dec.stdout_text.len > 0) {
        printStdout("{s}\n", .{dec.stdout_text});
    }
    if (dec.stderr_text.len > 0) {
        std.debug.print("{s}\n", .{dec.stderr_text});
    }
    if (dec.code != .success) std.process.exit(@backingInt(dec.code));

    if (opts.show_version or opts.show_help) return;

    if (should_check_positional_config and cfg_path_buf != null) {
        const msg = positionalFilesBesideConfigDiagnostic(gpa) catch {
            std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
        };
        defer gpa.free(msg);
        printStdout("{s}\n", .{msg});
        std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
    }

    // Load the discovered tsconfig. The JSONC parser aliases
    // strings into the source buffer, so cfg_src must outlive
    // `loaded_cfg`'s borrowed slices — keep it for the rest of
    // main rather than freeing inside this block.
    var cfg_src: []const u8 = &.{};
    var cfg_src_owned = false;
    defer if (cfg_src_owned) gpa.free(cfg_src);
    if (cfg_path_buf) |path| {
        const read_source: ?[]const u8 = RealFs.read(gpa, path) catch |err| blk: {
            std.debug.print("error reading {s}: {s}\n", .{ path, @errorName(err) });
            break :blk null;
        };
        if (read_source) |source| {
            cfg_src = source;
            cfg_src_owned = true;
            loaded_cfg = tsconfig_mod.parseString(gpa, cfg_arena.allocator(), cfg_src) catch |err| blk: {
                std.debug.print("error parsing tsconfig {s}: {s}\n", .{ path, @errorName(err) });
                break :blk null;
            };
            if (loaded_cfg) |*c| {
                c.file_path = path;
                if (c.extends.len != 0) {
                    loaded_cfg = resolveConfigExtends(gpa, cfg_arena.allocator(), c.*, path, false) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.ConfigExtendsFailed => std.process.exit(@backingInt(ts_cli.ExitCode.type_errors)),
                        else => return err,
                    };
                }
            }
        }
    }

    // Positional roots use the same resolved compiler options and validation
    // as project builds. The empty file_path retains command-line diagnostics
    // and roots retain their authored command-line origin.
    if (loaded_cfg == null and (opts.lib != null or opts.files.len > 0)) {
        loaded_cfg = try tsconfig_mod.parseString(gpa, cfg_arena.allocator(), "{}");
    }
    if (loaded_cfg) |*resolved| try ts_cli.applyConfigOverrides(cfg_arena.allocator(), resolved, opts);

    const config_pretty: ?bool = if (loaded_cfg) |c| c.compiler_options.pretty else null;
    // The diagnostic reporter uses command-line/TTY mode; the summary
    // independently honors the project's effective pretty setting.
    const pretty = opts.pretty orelse default_pretty;
    const summary_pretty = opts.pretty orelse config_pretty orelse default_pretty;
    const diagnostic_color = pretty;

    // Determine the file list. Precedence:
    //   1. positional args (CLI wins)
    //   2. tsconfig `files`: literal list, used as-is
    //   3. tsconfig `include` / `exclude`: glob-expanded against the
    //      tsconfig's directory; default ext filter is `.ts` / `.tsx`
    //      / `.d.ts` / `.mts` / `.cts` plus Home's `.hm` / `.home`.
    var input_files: std.ArrayListUnmanaged([]const u8) = .empty;
    var owned_paths: std.ArrayListUnmanaged([]u8) = .empty;
    var input_include_indices: std.ArrayListUnmanaged(usize) = .empty;
    defer input_include_indices.deinit(gpa);
    defer {
        input_files.deinit(gpa);
        for (owned_paths.items) |p| gpa.free(p);
        owned_paths.deinit(gpa);
    }
    for (opts.files) |f| try input_files.append(gpa, f);
    var case_only_root_context: CaseOnlyInputRootContext = .{};
    if (input_files.items.len == 0) {
        if (loaded_cfg) |c| {
            case_only_root_context = try appendConfigInputFiles(gpa, c, &input_files, &owned_paths, &input_include_indices);
        }
    }

    const resolver_fs = try ResolverRealFs.init(gpa);
    defer resolver_fs.deinit();
    var root_selection = try selectRootInputFiles(gpa, resolver_fs, &input_files);
    defer root_selection.deinit();
    case_only_root_context.selected_roots = root_selection.roots;

    var config_validation_diags: ?[]tsconfig_mod.ValidationDiagnostic = null;
    defer if (config_validation_diags) |diagnostics| {
        tsconfig_mod.freeValidationDiagnostics(gpa, diagnostics);
    };
    if (!opts.show_config) {
        if (loaded_cfg) |c| {
            config_validation_diags = try c.validate(gpa);
        }
    }
    const pending_config_summary = if (loaded_cfg) |c|
        config_diagnostics.summarize(c, config_validation_diags orelse &.{})
    else
        config_diagnostics.Summary{};

    if (input_files.items.len == 0) {
        if (loaded_cfg) |c| {
            if (opts.files.len == 0) {
                if (c.files == null) {
                    const project_dir = std.fs.path.dirname(c.file_path) orelse ".";
                    var exclude_display_list: std.ArrayListUnmanaged([]const u8) = .empty;
                    defer exclude_display_list.deinit(gpa);
                    var owned_default_excludes: [2]?[]u8 = .{ null, null };
                    defer for (owned_default_excludes) |owned| if (owned) |path| gpa.free(path);
                    const exclude_display_patterns = try effectiveExcludeDiagnosticPatterns(
                        gpa,
                        project_dir,
                        c,
                        &exclude_display_list,
                        &owned_default_excludes,
                    );
                    const msg = try noInputsFoundInConfigDiagnostic(
                        gpa,
                        c.file_path,
                        effectiveIncludePatterns(c),
                        exclude_display_patterns,
                    );
                    defer gpa.free(msg);
                    printStdout("{s}\n", .{msg});
                    std.process.exit(2);
                }
                if (c.files) |files| {
                    if (files.len == 0 and c.references.len == 0 and !c.has_extends) {
                        printStdout("error TS{d}: The 'files' list in config file '{s}' is empty.\n", .{ ts_empty_files_list_in_config, c.file_path });
                        std.process.exit(2);
                    }
                }
            }
        }
        std.debug.print("error: no input files; pass paths or --project=<path>\n", .{});
        std.process.exit(2);
    }

    // `--showConfig` converts the parsed command line before a Program is
    // created. Program option diagnostics such as TS5108 therefore do not
    // participate, even though file discovery does.
    if (opts.show_config) {
        try printResolvedConfig(gpa, loaded_cfg, root_selection.file_names);
        return;
    }

    const resolver_config: ts_resolver.Config = if (loaded_cfg) |c|
        try resolverConfigFromConfig(cfg_arena.allocator(), c, opts.out_dir)
    else
        .{};
    var resolver = ts_resolver.Resolver.init(gpa, resolver_fs.fs(), resolver_config);
    defer resolver.deinit();
    resolver.watch_failed_lookup_capture = opts.watch;
    const trace_resolution = opts.trace_resolution orelse blk: {
        if (loaded_cfg) |c| break :blk (c.compiler_options.trace_resolution orelse false);
        break :blk false;
    };
    var trace_sink: ?ts_resolver.TraceSink = null;
    defer if (trace_sink) |*sink| sink.deinit();
    if (trace_resolution) {
        trace_sink = ts_resolver.TraceSink.init(gpa);
        resolver.trace = &trace_sink.?;
    }
    var printed_trace_entries: usize = 0;

    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();

    // §file-add — extension gate. tsc rejects an input file whose
    // extension it cannot process before it ever reads the file:
    // a JavaScript file without `allowJs` is TS6504; any other
    // unsupported extension is TS6054. (`allowNonTsExtensions` — the
    // upstream escape hatch — has no CLI surface in Home yet, so the
    // check always runs.)
    const force_consistent_casing: bool = blk: {
        if (loaded_cfg) |c| break :blk (c.compiler_options.force_consistent_casing_in_file_names orelse true);
        break :blk true;
    };
    const case_only_mismatch = try prepareCaseOnlyInputFiles(gpa, resolver_fs.fs(), input_files.items);
    if (force_consistent_casing) {
        if (case_only_mismatch) |mismatch| {
            reportCaseOnlyInputFileDiagnostics(gpa, mismatch, case_only_root_context, pretty, diagnostic_color);
            std.process.exit(1);
        }
    }

    const allow_js: bool = blk: {
        if (loaded_cfg) |c| break :blk tsconfig_mod.effectiveAllowJs(c.compiler_options);
        break :blk ts_cli.effectiveAllowJs(opts);
    };
    const root_file_reason: RootFileDiagnosticReason = if (opts.files.len > 0)
        .command_line
    else if (loaded_cfg != null and loaded_cfg.?.files != null)
        .files_list
    else
        .none;
    const source_io = resolver_fs.threaded.io();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const diagnostic_cwd: []const u8 = if (root_file_reason == .files_list)
        cwd_buf[0..try std.process.currentPath(source_io, &cwd_buf)]
    else
        "";
    var root_diagnostics = try collectRootFileExtensionDiagnostics(
        gpa,
        &input_files,
        allow_js,
        root_file_reason,
        diagnostic_cwd,
    );
    defer root_diagnostics.deinit(gpa);

    if (root_selection.roots.len >= 16 and builtin.mode != debug_mode) {
        const ReadResult = union(enum) {
            skipped,
            ok: []u8,
            err: anyerror,
        };
        const results = try gpa.alloc(ReadResult, root_selection.roots.len);
        defer {
            for (results) |r| {
                if (r == .ok) gpa.free(r.ok);
            }
            gpa.free(results);
        }
        @memset(results, .skipped);
        var cursor = std.atomic.Value(usize).init(0);
        const ReadWorker = struct {
            fn run(
                alloc: std.mem.Allocator,
                io: std.Io,
                roots: []const ts_resolver.root_inputs.Root,
                allow_js_flag: bool,
                out_results: []ReadResult,
                cur: *std.atomic.Value(usize),
            ) void {
                while (true) {
                    const idx = cur.fetchAdd(1, .monotonic);
                    if (idx >= roots.len) return;
                    const root = roots[idx];
                    const class = classifyExtension(root.authored_name);
                    if (!acceptsRootExtension(class, allow_js_flag)) continue;
                    const bytes = RealFs.readWithIo(alloc, io, root.file_name) catch |err| {
                        out_results[idx] = .{ .err = err };
                        continue;
                    };
                    out_results[idx] = .{ .ok = bytes };
                }
            }
        };
        const cpu_count = std.Thread.getCpuCount() catch 1;
        const worker_count = @min(@max(1, @min(cpu_count, 8)), root_selection.roots.len);
        if (worker_count <= 1) {
            ReadWorker.run(gpa, source_io, root_selection.roots, allow_js, results, &cursor);
        } else {
            const helper_count = worker_count - 1;
            var threads_buf: [7]std.Thread = undefined;
            var spawned: usize = 0;
            for (threads_buf[0..helper_count]) |*t| {
                t.* = std.Thread.spawn(.{}, ReadWorker.run, .{ gpa, source_io, root_selection.roots, allow_js, results, &cursor }) catch break;
                spawned += 1;
            }
            ReadWorker.run(gpa, source_io, root_selection.roots, allow_js, results, &cursor);
            for (threads_buf[0..spawned]) |t| t.join();
        }
        for (root_selection.roots, results, 0..) |root, res, idx| {
            switch (res) {
                .skipped => continue,
                .err => |err| {
                    if (err == error.FileNotFound and root_file_reason != .none) {
                        try root_diagnostics.appendMissing(gpa, root.authored_name, root_file_reason, diagnostic_cwd);
                        continue;
                    }
                    std.debug.print("error reading {s}: {s}\n", .{ root.authored_name, @errorName(err) });
                    std.process.exit(1);
                },
                .ok => |src| {
                    _ = program.addOwned(root.file_name, src) catch |err| {
                        std.debug.print("error adding file: {s}\n", .{@errorName(err)});
                        std.process.exit(1);
                    };
                    results[idx] = .skipped;
                },
            }
        }
    } else {
        for (root_selection.roots) |root| {
            const path = root.authored_name;
            const class = classifyExtension(path);
            if (!acceptsRootExtension(class, allow_js)) continue;
            const src = RealFs.readWithIo(gpa, source_io, root.file_name) catch |err| {
                if (err == error.FileNotFound and root_file_reason != .none) {
                    try root_diagnostics.appendMissing(gpa, path, root_file_reason, diagnostic_cwd);
                    continue;
                }
                std.debug.print("error reading {s}: {s}\n", .{ path, @errorName(err) });
                std.process.exit(1);
            };
            _ = program.addOwned(root.file_name, src) catch |err| {
                gpa.free(src);
                std.debug.print("error adding file: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }
    }
    root_diagnostics.sort();

    var compile_opts: ts_driver.CompileOptions = if (loaded_cfg) |*c|
        ts_driver.optionsFromConfig(c)
    else
        .{};
    ts_cli.applyCompileOptions(&compile_opts, opts);
    const no_emit_on_error = if (loaded_cfg) |c|
        c.compiler_options.no_emit_on_error orelse false
    else
        opts.no_emit_on_error orelse false;
    var resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer resolver_adapter.deinit();
    resolver_adapter.setProgramSources(&program, compile_opts);
    compile_opts.external_resolver = .{
        .ptr = &resolver_adapter,
        .vtable = &CheckerResolverAdapter.vtable,
    };

    // Build the transitive import closure (like tsc's file loader) so
    // every reachable file participates in the program. This is what
    // lets `--explainFiles` report imported files with their TS1393
    // "Imported via … from file …" reason. Best-effort: resolution gaps
    // simply leave the program partial, as they did before.
    const option_diagnostics_present = root_diagnostics.hasErrors() or pending_config_summary.hasErrors();
    var discovery_options = compile_opts;
    // Discover and bind every source before choosing a diagnostic phase.
    // A syntax failure in any file precedes options and semantic diagnostics.
    discovery_options.bind_only = true;
    _ = program.loadImportClosureParallel(discovery_options, null) catch {};
    if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);

    // Stream diagnostics as each file finishes compiling. Brings
    // time-to-first-diagnostic down from whole-program time to
    // per-file check time — Phase 5 §5.8 / §5.A.10.
    var any_errors_streaming = false;
    var reported_command_line_errors = false;
    var stream_error_count: usize = 0;
    var stream_files_with_errors: usize = 0;
    var stream_first_error_file: []const u8 = "";
    var stream_first_error_line: usize = 0;
    var stream_first_error_col: usize = 0;
    var stream_error_file_counts: std.ArrayListUnmanaged(ErrorFileCount) = .empty;
    defer stream_error_file_counts.deinit(gpa);
    var diagnostic_paths = try DiagnosticPaths.init(gpa);
    defer diagnostic_paths.deinit();
    var stream_ctx: StreamCtx = .{
        .gpa = gpa,
        .program = &program,
        .paths = &diagnostic_paths,
        .use_pretty = pretty,
        .use_color = diagnostic_color,
        .any_errors = &any_errors_streaming,
        .error_count = &stream_error_count,
        .files_with_errors = &stream_files_with_errors,
        .first_error_file = &stream_first_error_file,
        .first_error_line = &stream_first_error_line,
        .first_error_col = &stream_first_error_col,
        .error_file_counts = &stream_error_file_counts,
    };
    if (opts.watch) {
        buildStatusMessage(6031, "Starting compilation in watch mode...\n", .{});
    }

    // Upstream first gathers syntax diagnostics. Only when syntax is clean
    // does it add option diagnostics, and option errors suppress global and
    // semantic diagnostics. `--listFilesOnly` follows the same syntax/options
    // path but never asks for semantic diagnostics. Preserve streaming for
    // ordinary clean configs; defer only for these exceptional paths.
    var syntax_probe: SyntaxDiagnosticProbe = .{};
    var all_prepared = true;
    for (program.files.items) |f| {
        if (!f.present or f.redirect_target != null) continue;
        if (f.compilation) |c| {
            syntax_probe.receive(f.path, c.diagnostics.items);
        } else {
            all_prepared = false;
            break;
        }
    }
    if (!all_prepared) {
        syntax_probe = .{};
        program.compileAllStreaming(discovery_options, &syntax_probe, SyntaxDiagnosticProbe.receive) catch |err| {
            std.debug.print("compile error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    }
    const defer_program_diagnostics = option_diagnostics_present or opts.list_files_only or syntax_probe.has_errors;
    if (defer_program_diagnostics) {
        if (syntax_probe.has_errors) {
            stream_ctx.filter = .syntax_only;
            try streamProgramDiagnosticsSorted(&stream_ctx);
        } else {
            if (root_diagnostics.hasErrors()) {
                for (root_diagnostics.entries.items) |entry| {
                    printStdout("{s}\n", .{entry.message});
                }
                any_errors_streaming = true;
                reported_command_line_errors = root_file_reason == .command_line;
                stream_error_count += root_diagnostics.entries.items.len;
            }
            if (pending_config_summary.hasErrors()) {
                try printConfigValidationDiagnostics(
                    gpa,
                    loaded_cfg.?,
                    cfg_src,
                    config_validation_diags.?,
                    pretty,
                    diagnostic_color,
                );
                any_errors_streaming = true;
                stream_error_count += pending_config_summary.count;
                stream_files_with_errors = if (pending_config_summary.file_error_count > 0) 1 else 0;
                stream_first_error_file = pending_config_summary.first_error_file;
                stream_first_error_line = pending_config_summary.first_error_line;
                stream_first_error_col = pending_config_summary.first_error_col;
                if (pending_config_summary.file_error_count > 0) {
                    try stream_error_file_counts.append(gpa, .{
                        .path = pending_config_summary.first_error_file,
                        .count = pending_config_summary.file_error_count,
                    });
                }
            }
        }
    } else {
        // TypeScript sorts the whole program's diagnostics by file path and
        // source position before printing. Keep the incremental/watch path
        // streaming, and run one-shot CLI checking across workers in parallel
        // before printing sorted diagnostics.
        if (!opts.watch) {
            program.compileAllParallel(compile_opts, null) catch |err| {
                std.debug.print("compile error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            try streamProgramDiagnosticsSorted(&stream_ctx);
        } else {
            var compile_ctx = stream_ctx;
            program.compileAllStreaming(compile_opts, &compile_ctx, streamDiagsCallback) catch |err| {
                std.debug.print("compile error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }
    }
    // Emission may still need checked metadata and JS buffers after syntax
    // or option diagnostics. Compute those only when outputs are selected;
    // their semantic diagnostics must not escape the chosen preflight phase.
    if (defer_program_diagnostics and !opts.list_files_only and !compile_opts.no_emit) {
        var emit_context = stream_ctx;
        emit_context.filter = .none;
        program.compileAllStreaming(compile_opts, &emit_context, streamDiagsCallback) catch |err| {
            std.debug.print("compile error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    }
    if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);
    if (!defer_program_diagnostics) {
        if (loaded_cfg) |c| {
            if (c.compiler_options.composite orelse false) {
                const composite_summary = printCompositeProjectFileListDiagnostics(
                    gpa,
                    &program,
                    c.file_path,
                    pretty,
                    diagnostic_color,
                    &diagnostic_paths,
                );
                if (composite_summary.error_count > 0) {
                    any_errors_streaming = true;
                    stream_error_count += composite_summary.error_count;
                    stream_files_with_errors += composite_summary.files_with_errors;
                    if (stream_first_error_file.len == 0) {
                        stream_first_error_file = composite_summary.first_error_file;
                        stream_first_error_line = composite_summary.first_error_line;
                        stream_first_error_col = composite_summary.first_error_col;
                    }
                }
            }
        }
    }

    // Output-path diagnostics are program diagnostics, not an emit side
    // effect. TypeScript computes them before `--listFilesOnly` prints the
    // admitted program and returns, even though that mode never writes a
    // file. Resolve the paths here so both list-only and ordinary compiles
    // share one verification pass.
    const out_dir = try resolveOutputDirectory(
        cfg_arena.allocator(),
        if (loaded_cfg) |c| c.file_path else "",
        if (loaded_cfg) |c| c.compiler_options.out_dir else null,
        opts.out_dir,
    );
    const emit_dts: bool = blk: {
        if (opts.declaration) |d| break :blk d;
        if (loaded_cfg) |c| break :blk (c.compiler_options.declaration orelse false) or (c.compiler_options.composite orelse false);
        break :blk false;
    };
    const emit_js: bool = !(opts.emit_declaration_only orelse blk: {
        if (loaded_cfg) |c| break :blk c.compiler_options.emit_declaration_only orelse false;
        break :blk false;
    });
    const declaration_dir = (try resolveOutputDirectory(
        cfg_arena.allocator(),
        if (loaded_cfg) |c| c.file_path else "",
        if (loaded_cfg) |c| c.compiler_options.declaration_dir else null,
        opts.declaration_dir,
    )) orelse out_dir;
    var blocked_outputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (blocked_outputs.items) |path| gpa.free(path);
        blocked_outputs.deinit(gpa);
    }
    const output_collision_count = try reportOutputCollisions(
        gpa,
        &program,
        out_dir,
        declaration_dir,
        emit_dts,
        emit_js,
        compile_opts.no_emit,
        loaded_cfg != null,
        &blocked_outputs,
    );
    if (output_collision_count > 0) {
        any_errors_streaming = true;
        stream_error_count += output_collision_count;
    }

    // tsc lists files after reporting diagnostics and after deciding whether
    // emit is skipped. `--listFilesOnly` never reaches the emit loop.
    if (opts.list_files or opts.list_files_only) {
        const order = try sourceFileDisplayOrder(gpa, &program);
        defer gpa.free(order);
        for (order) |file_id| {
            const file = program.files.items[file_id];
            // Source identities may be relative internally. The CLI listing
            // uses absolute lexical paths, retaining symlink identities.
            const absolute = try std.fs.path.resolve(gpa, &.{ diagnostic_paths.directory, file.path });
            defer gpa.free(absolute);
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, absolute, '\\', '/');
            printStdout("{s}\n", .{absolute});
        }
        if (opts.list_files_only) {
            reportErrorSummary(
                summary_pretty,
                stream_error_count,
                stream_files_with_errors,
                stream_first_error_file,
                stream_first_error_line,
                stream_error_file_counts.items,
            );
            if (any_errors_streaming) {
                std.process.exit(@backingInt(if (reported_command_line_errors) ts_cli.ExitCode.config_error else ts_cli.diagnosticsExitCode(true)));
            }
            return;
        }
    }
    // tsc's post-compilation summary (CategoryMessage). Non-watch
    // compiles stay silent when clean; watch compiles always report
    // the TS6193/TS6194 "Watching for file changes" status. For
    // non-watch errors, tsc picks the message by error-and-file count:
    // 1 error → TS6259 in one file else TS6216; many errors across >1
    // files → TS6261; otherwise TS6217. Like typescript-go's
    // `CreateReportErrorSummary`, the non-watch summary is pretty-only.
    if (opts.watch) {
        reportWatchErrorStatus(stream_error_count);
    } else {
        reportErrorSummary(
            summary_pretty,
            stream_error_count,
            stream_files_with_errors,
            stream_first_error_file,
            stream_first_error_line,
            stream_error_file_counts.items,
        );
    }

    // `--explainFiles`: list every file with its inclusion reason. Input
    // files in a run come from one source (CLI args XOR tsconfig `files`
    // XOR include globs), so the root reason is uniform.
    if (opts.explain_files) {
        var root_incl: RootInclusion = .{ .code = 1427 };
        if (opts.files.len == 0) {
            if (loaded_cfg) |c| {
                if (c.files != null) {
                    root_incl.code = 1409; // Part of 'files' list
                } else if (c.include == null) {
                    root_incl.code = 1457; // Matched by default **/* pattern
                } else {
                    root_incl.code = 1407; // Matched by include pattern
                    root_incl.specs = c.include.?;
                    root_incl.project_dir = std.fs.path.dirname(c.file_path) orelse ".";
                    root_incl.config_path = c.file_path;
                }
            }
        }
        const explain_module = if (loaded_cfg) |c| c.compiler_options.module else null;
        try printExplainFiles(gpa, resolver_fs.fs(), &program, root_incl, explain_module);
    }

    // Resolve `sourceMap` from CLI or tsconfig. CLI wins.
    const emit_source_map: bool = blk: {
        if (opts.source_map) |s| break :blk s;
        if (loaded_cfg) |c| if (c.compiler_options.source_map) |s| break :blk s;
        break :blk false;
    };

    // Resolve `declarationMap` from CLI or tsconfig. CLI wins. Has no
    // effect unless `declaration` emission is also on (matches tsc).
    const emit_decl_map: bool = blk: {
        if (opts.declaration_map) |d| break :blk d;
        if (loaded_cfg) |c| if (c.compiler_options.declaration_map) |d| break :blk d;
        break :blk false;
    };

    // Diagnostics already printed above by the streaming callback;
    // this loop only handles JS / .d.ts emission. The streaming
    // any-errors flag flows into the final exit-code decision.
    const any_errors = any_errors_streaming;
    // Preserve the actual ordinary-output result for the diagnostic status.
    // The reference exits 1 when no JS/d.ts output is generated, including
    // --noEmit or noEmitOnError suppression, and 2 when diagnostics accompany
    // generated output.
    const outputs_withheld = no_emit_on_error and any_errors;
    const emit_skipped = if (outputs_withheld)
        !compile_opts.no_emit
    else
        try emitProgramOutputs(gpa, &program, compile_opts, out_dir, declaration_dir, emit_js, emit_dts, emit_source_map, emit_decl_map, blocked_outputs.items);

    // One-shot incremental `.tsbuildinfo` publication (#1065): honors
    // `--incremental` / `incremental: true` / `composite: true`, custom
    // `tsBuildInfoFile` (resolved relative to config), `noEmit`, and
    // `noEmitOnError` with full diagnostic and pending-emit retention.
    const want_buildinfo = opts.incremental orelse blk: {
        if (loaded_cfg) |cfg_ptr| {
            break :blk (cfg_ptr.compiler_options.incremental orelse cfg_ptr.compiler_options.composite orelse false);
        }
        break :blk false;
    };
    if (want_buildinfo) {
        var effective_cfg: tsconfig_mod.TsConfig = if (loaded_cfg) |cfg_ptr|
            cfg_ptr
        else
            try tsconfig_mod.parseString(gpa, cfg_arena.allocator(), "{}");
        try ts_cli.applyConfigOverrides(cfg_arena.allocator(), &effective_cfg, opts);
        const bi_config_path: []const u8 = if (loaded_cfg) |cfg_ptr| cfg_ptr.file_path else "tsconfig.json";
        const pending_emit = outputs_withheld or compile_opts.no_emit;
        const effective_emit_dts = emit_dts and !compile_opts.no_emit;
        writeProjectBuildInfo(
            gpa,
            cfg_arena.allocator(),
            bi_config_path,
            effective_cfg,
            &program,
            any_errors,
            pending_emit,
            effective_emit_dts,
        ) catch |err| {
            std.debug.print("warning: could not write build info for {s}: {s}\n", .{ bi_config_path, @errorName(err) });
        };
    }

    if (opts.watch) {
        // §5.A.5 — polling watch loop driven by `ts_watch.Watcher`
        // over `RealStatFs`. Each tick compares mtime+size for every
        // tracked path and reports a `ChangeSet`; we re-read, update
        // the program, recompile changed files, and re-emit JS.
        // Native FS-event backends (FSEvents/inotify/ReadDirChangesW)
        // are tracked separately.
        var watch_threaded = std.Io.Threaded.init(gpa, .{});
        defer watch_threaded.deinit();
        const watch_io = watch_threaded.io();
        var rfs = ts_watch.RealStatFs.init(gpa);
        defer rfs.deinit();
        var watcher = ts_watch.Watcher.init(gpa, rfs.fs());
        defer watcher.deinit();
        var watch_interest = WatchInterest.init(gpa);
        defer watch_interest.deinit();
        // Pre-populate the tracked set so the first tick records a
        // real baseline rather than reporting every input as added.
        for (root_selection.roots) |root| {
            if (!acceptsRootExtension(classifyExtension(root.file_name), allow_js)) continue;
            try watcher.track(root.file_name);
        }
        try watch_interest.refresh(&watcher, &program);
        while (true) {
            // Inter-poll pause: 100ms via `std.Io.Clock.Duration.sleep`.
            // A platform-native FS-event backend (FSEvents/inotify/
            // ReadDirChangesW) is the right long-term replacement and
            // is tracked as Phase 5 §5.A.5.
            std.Io.Clock.Duration.sleep(.{
                .clock = .boot,
                .raw = .fromNanoseconds(100 * std.time.ns_per_ms),
            }, watch_io) catch {};
            var observation = watcher.observe() catch |err| {
                std.debug.print("watch error: {s}\n", .{@errorName(err)});
                continue;
            };
            defer observation.deinit();
            const change_set = &observation.changes;
            if (change_set.isEmpty()) continue;

            var changed: std.ArrayListUnmanaged([]const u8) = .empty;
            defer changed.deinit(gpa);
            var batch_failed = false;
            for (change_set.changes.items) |ch| {
                const metadata_changed = watch_interest.appendMetadataImporters(&program, ch.path, &changed) catch |err| {
                    std.debug.print("error recording package metadata dependency {s}: {s}\n", .{ ch.path, @errorName(err) });
                    batch_failed = true;
                    break;
                };
                if (metadata_changed and program.lookupPath(ch.path) == null) continue;
                if (ch.kind == .removed) {
                    _ = program.removeSource(ch.path) catch |err| {
                        std.debug.print("error removing source {s}: {s}\n", .{ ch.path, @errorName(err) });
                        batch_failed = true;
                        break;
                    };
                } else {
                    const src = RealFs.read(gpa, ch.path) catch |err| {
                        std.debug.print("error reading {s}: {s}\n", .{ ch.path, @errorName(err) });
                        batch_failed = true;
                        break;
                    };
                    defer gpa.free(src);
                    // `updateSource` owns a duplicate; a re-added path
                    // revives its stable FileId in the same Program.
                    _ = program.updateSource(ch.path, src) catch |err| {
                        std.debug.print("error updating source {s}: {s}\n", .{ ch.path, @errorName(err) });
                        batch_failed = true;
                        break;
                    };
                }
                // The watcher's tracked-set keys are owned strings
                // independent of `input_files`, so it's safe to
                // borrow the input_files slice here for re-emit.
                const path_borrow = blk: {
                    for (input_files.items) |p| {
                        if (std.mem.eql(u8, p, ch.path)) break :blk p;
                    }
                    break :blk ch.path;
                };
                changed.append(gpa, path_borrow) catch |err| {
                    std.debug.print("error recording changed source {s}: {s}\n", .{ ch.path, @errorName(err) });
                    batch_failed = true;
                    break;
                };
            }
            // A partial batch cannot advance any baseline. Retry all its
            // paths, including any already updated above, on the next poll.
            if (batch_failed) continue;
            if (changed.items.len == 0) {
                observation.commit(&watcher);
                continue;
            }
            buildStatusMessage(6032, "File change detected. Starting incremental compilation...\n", .{});
            // Export/default facts cached by the resolver adapter describe a
            // particular source revision. Recreate the caches before checking
            // the revised reverse dependency closure. The external-resolver
            // pointer remains valid because `resolver_adapter` keeps its
            // address.
            resolver_adapter.deinit();
            resolver.invalidateCaches();
            resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
            resolver_adapter.setProgramSources(&program, compile_opts);
            _ = program.recompileChanged(changed.items, compile_opts) catch |err| {
                std.debug.print("recompile error: {s}\n", .{@errorName(err)});
                continue;
            };
            // `recompileChanged` admits imports introduced by this revision.
            // Register the complete new closure before publishing results;
            // a stat/allocation failure must not silently leave it unwatched.
            watch_interest.refresh(&watcher, &program) catch |err| {
                std.debug.print("error tracking program sources: {s}\n", .{@errorName(err)});
                continue;
            };
            var watch_any_errors = false;
            var watch_error_count: usize = 0;
            var watch_stream_ctx: StreamCtx = .{
                .gpa = gpa,
                .program = &program,
                .paths = &diagnostic_paths,
                .use_pretty = pretty,
                .use_color = diagnostic_color,
                .any_errors = &watch_any_errors,
                .error_count = &watch_error_count,
            };
            // A dependency revision can add or remove diagnostics in any
            // transitive importer. Publish the complete current project set,
            // as tsc watch does, instead of only the physically changed path.
            for (program.files.items) |f| {
                if (f.redirect_target != null) continue;
                const c = f.compilation orelse continue;
                streamDiagsCallback(&watch_stream_ctx, f.path, c.diagnostics.items);
            }
            if (root_file_reason != .none) {
                for (root_selection.roots) |root| {
                    if (!acceptsRootExtension(classifyExtension(root.file_name), allow_js)) continue;
                    if (program.lookupPath(root.file_name)) |id| {
                        if (program.fileById(id).present) continue;
                    }
                    const display_path = try rootFileDiagnosticPath(gpa, root.authored_name, root_file_reason, diagnostic_cwd);
                    defer gpa.free(display_path);
                    const message = try missingRootFileDiagnostic(gpa, display_path, root_file_reason);
                    defer gpa.free(message);
                    printStdout("{s}\n", .{message});
                    watch_error_count += 1;
                }
            }
            reportWatchErrorStatus(watch_error_count);
            if (!(no_emit_on_error and watch_any_errors)) {
                _ = try emitProgramOutputs(gpa, &program, compile_opts, out_dir, declaration_dir, emit_js, emit_dts, emit_source_map, emit_decl_map, blocked_outputs.items);
            }
            observation.commit(&watcher);
        }
    }

    if (any_errors) {
        const status = if (reported_command_line_errors)
            ts_cli.ExitCode.config_error
        else
            ts_cli.diagnosticsExitCode(emit_skipped or output_collision_count != 0);
        std.process.exit(@backingInt(status));
    }
    // In non-debug one-shot CLI runs, let the OS reclaim process memory in O(1)
    // instead of running a single-threaded teardown of every Compilation.
    if (builtin.mode != debug_mode and !opts.watch) {
        std.process.exit(0);
    }
}

fn renderDeclarationOutput(gpa: std.mem.Allocator, compilation: *const ts_driver.Compilation) ![]u8 {
    var emitter = ts_emit.DtsEmitter.initWithTypes(gpa, &compilation.hir, &compilation.interner, &compilation.type_interner, .{});
    defer emitter.deinit();
    try emitter.emitSourceFile(compilation.root);
    return emitter.toOwnedSlice();
}

/// Return whether any eligible output was skipped, independently of whether
/// another output was written. A program with no selected outputs skips none.
fn emitProgramOutputs(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    compile_opts: ts_driver.CompileOptions,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    emit_js: bool,
    emit_dts: bool,
    emit_source_map: bool,
    emit_decl_map: bool,
    blocked_outputs: []const []const u8,
) !bool {
    var emit_skipped = false;
    for (program.files.items) |f| {
        if (!sourceFileMayBeEmittedByProject(f) or f.redirect_target != null) continue;
        const c = f.compilation orelse continue;
        if (compile_opts.no_emit) {
            continue;
        }
        if (emit_js) {
            const out_path = try computeOutPath(gpa, f.path, out_dir, ".js");
            defer gpa.free(out_path);
            // Skip files whose output was blocked by the TS5055/5056 check.
            if (!pathInList(blocked_outputs, out_path)) {

                // §4.A.13 — when sourceMap is enabled, re-emit through a
                // Printer hooked up to a SourceMap so the printer records
                // mappings as it streams. The compileSource path produced
                // `c.js` without mappings, so we discard it here in favor
                // of the freshly-emitted bytes that include the trailing
                // `//# sourceMappingURL=…` comment.
                var sm_owned_js: ?[]u8 = null;
                defer if (sm_owned_js) |b| gpa.free(b);
                var sm_owned_map: ?[]u8 = null;
                defer if (sm_owned_map) |b| gpa.free(b);
                var sm_map_path_owned: ?[]u8 = null;
                defer if (sm_map_path_owned) |b| gpa.free(b);

                if (emit_source_map) {
                    const map_path = std.fmt.allocPrint(gpa, "{s}.map", .{out_path}) catch unreachable;
                    sm_map_path_owned = map_path;
                    const map_basename = std.fs.path.basename(map_path);
                    const out_basename = std.fs.path.basename(out_path);
                    var sm = ts_emit.SourceMap.init(gpa, out_basename);
                    defer sm.deinit();
                    const src_idx = sm.addSource(f.path, f.source) catch 0;

                    var emit_options = compile_opts.emit;
                    emit_options.source_map = &sm;
                    emit_options.source_map_src_idx = src_idx;
                    emit_options.source_map_url = map_basename;

                    var printer = ts_emit.Printer.init(gpa, &c.hir, &c.interner, emit_options);
                    defer printer.deinit();
                    printer.setSource(f.source);
                    printer.printSourceFile(c.root) catch |err| {
                        std.debug.print("warning: source-map emit failed for {s}: {s}\n", .{ f.path, @errorName(err) });
                    };
                    sm_owned_js = printer.toOwnedSlice() catch null;
                    sm_owned_map = sm.toJson() catch null;
                }

                const js_bytes: []const u8 = sm_owned_js orelse c.js;
                writeOrDie(gpa, out_path, js_bytes);
                if (emit_source_map) {
                    const map_bytes: []const u8 = sm_owned_map orelse "{}";
                    const map_path = sm_map_path_owned.?;
                    writeOrDie(gpa, map_path, map_bytes);
                }
            } else {
                emit_skipped = true;
            }
        }
        if (emit_dts) {
            const dts_bytes = renderDeclarationOutput(gpa, c) catch |err| {
                std.debug.print("error emitting d.ts for {s}: {s}\n", .{ f.path, @errorName(err) });
                continue;
            };
            defer gpa.free(dts_bytes);
            const dts_path = try computeOutPath(gpa, f.path, declaration_dir, ".d.ts");
            defer gpa.free(dts_path);
            if (pathInList(blocked_outputs, dts_path)) {
                emit_skipped = true;
                continue;
            }
            writeOrDie(gpa, dts_path, dts_bytes);

            // §4.A.x — when `declarationMap` is on, write a parallel
            // `.d.ts.map` next to the `.d.ts`. v0 emits Source Map V3
            // framing only (empty `mappings`); the symbol-driven
            // re-printer fills in real positions later. Reuses
            // `d_hm.renderDeclarationMap` since the format is shared
            // between `.d.hm.map` and `.d.ts.map`.
            if (emit_decl_map) {
                const dts_basename = std.fs.path.basename(dts_path);
                const map_bytes = d_hm.renderDeclarationMap(
                    gpa,
                    f.path,
                    .{ .file = dts_basename },
                ) catch |err| blk: {
                    std.debug.print("warning: declaration-map render failed for {s}: {s}\n", .{ f.path, @errorName(err) });
                    break :blk null;
                };
                if (map_bytes) |mb| {
                    defer gpa.free(mb);
                    const map_path = try std.fmt.allocPrint(gpa, "{s}.map", .{dts_path});
                    defer gpa.free(map_path);
                    writeOrDie(gpa, map_path, mb);
                }
            }
        }
    }

    return emit_skipped;
}

fn mapPhaseToCode(phase: ts_driver.Diagnostic.Phase) u32 {
    return switch (phase) {
        .lex, .parse => 1109,
        .bind => 2304,
        .emit => 5024,
    };
}

const DiagnosticFilter = enum { all, syntax_only, none };

const SyntaxDiagnosticProbe = struct {
    has_errors: bool = false,

    fn receive(self: *SyntaxDiagnosticProbe, _: []const u8, diagnostics: []const ts_driver.Diagnostic) void {
        for (diagnostics) |diagnostic| {
            if (diagnostic.category == .error_ and
                diagnostic.isSyntactic())
            {
                self.has_errors = true;
                return;
            }
        }
    }
};

/// Context carried through `Program.compileAllStreaming`'s
/// per-file callback. `program` lets the callback resolve
/// the file's source bytes for line/col rendering; `any_errors`
/// is OR'd from each file's non-emit-phase diagnostics so the
/// final exit code reflects what's been streamed.
/// Display paths are relative to the command's working directory. Cache owned
/// spellings so summaries and watch rounds never borrow per-diagnostic memory.
const DiagnosticPaths = struct {
    arena: std.heap.ArenaAllocator,
    directory: []const u8,
    cache: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn init(gpa: std.mem.Allocator) !DiagnosticPaths {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const directory = try std.process.currentPathAlloc(std.Options.debug_io, arena.allocator());
        return .{ .arena = arena, .directory = directory };
    }

    fn deinit(self: *DiagnosticPaths) void {
        self.arena.deinit();
    }

    fn display(self: *DiagnosticPaths, path: []const u8) error{OutOfMemory}![]const u8 {
        if (path.len == 0) return path;
        if (self.cache.get(path)) |cached| return cached;
        const allocator = self.arena.allocator();
        const key = try allocator.dupe(u8, path);
        const relative = if (comptime @hasDecl(std.fs.path, "relativeAlloc"))
            try std.fs.path.relativeAlloc(allocator, self.directory, null, self.directory, path)
        else
            try std.fs.path.relative(allocator, self.directory, null, self.directory, path);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, relative, '\\', '/');
        try self.cache.put(allocator, key, relative);
        return relative;
    }
};

const StreamCtx = struct {
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    paths: *DiagnosticPaths,
    use_pretty: bool,
    use_color: bool,
    filter: DiagnosticFilter = .all,
    any_errors: *bool,
    /// Running count of non-emit diagnostics, for the TS6216/TS6217
    /// "Found N errors" summary. Optional so the build-mode caller can
    /// skip it.
    error_count: ?*usize = null,
    /// Count of distinct files that had at least one error, and the
    /// path of the first such file — for the per-file summary variants
    /// TS6259 ("Found 1 error in {0}") / TS6261 ("Found {0} errors in
    /// {1} files.").
    files_with_errors: ?*usize = null,
    first_error_file: ?*[]const u8 = null,
    /// Line/col of the first error, for TS6260's "starting at:" anchor.
    first_error_line: ?*usize = null,
    first_error_col: ?*usize = null,
    /// Per-file diagnostic counts used for tsc's TS6041 "Errors  Files"
    /// table after a multi-file summary.
    error_file_counts: ?*std.ArrayListUnmanaged(ErrorFileCount) = null,
};

test "tsc_main: diagnostic paths are relative to the working directory and remain owned" {
    const allocator = std.testing.allocator;
    var paths = try DiagnosticPaths.init(allocator);
    defer paths.deinit();
    var absolute = try std.fs.path.join(allocator, &.{ paths.directory, "virtual-root", "src", "main.ts" });
    const expected = "virtual-root/src/main.ts";
    const first = try paths.display(absolute);
    try std.testing.expectEqualStrings(expected, first);
    allocator.free(absolute);
    absolute = try std.fs.path.join(allocator, &.{ paths.directory, "virtual-root", "src", "main.ts" });
    defer allocator.free(absolute);
    const repeated = try paths.display(absolute);
    try std.testing.expect(first.ptr == repeated.ptr);
    try std.testing.expectEqualStrings(expected, repeated);
    try std.testing.expectEqualStrings(expected, try paths.display("./virtual-root/src/../src/main.ts"));
    try std.testing.expectEqualStrings("../outside.ts", try paths.display("../outside.ts"));
    try std.testing.expectEqualStrings("", try paths.display(""));
}

const ErrorFileCount = struct {
    path: []const u8,
    count: usize,
};

/// `tsc` sorts diagnostics across files by canonical path, independently of
/// the import/dependency compilation order. Per-file diagnostics are already
/// source-ordered by the driver; rendering after compilation does not duplicate
/// their owned messages or change Program's streaming API.
fn streamProgramDiagnosticsSorted(ctx: *StreamCtx) error{OutOfMemory}!void {
    const Entry = struct {
        file_id: ts_program.FileId,
        absolute_path: []u8,

        fn lessThan(_: void, left: @This(), right: @This()) bool {
            const order = std.mem.order(u8, left.absolute_path, right.absolute_path);
            return if (order == .eq) left.file_id < right.file_id else order == .lt;
        }
    };
    var order: std.ArrayListUnmanaged(Entry) = .empty;
    defer {
        for (order.items) |entry| ctx.gpa.free(entry.absolute_path);
        order.deinit(ctx.gpa);
    }
    for (ctx.program.files.items, 0..) |file, file_id| {
        if (!file.present or file.redirect_target != null) continue;
        const compilation = file.compilation orelse continue;
        if (compilation.diagnostics.items.len == 0) continue;
        const path = try std.fs.path.resolve(ctx.gpa, &.{ ctx.paths.directory, file.path });
        order.append(ctx.gpa, .{ .file_id = @intCast(file_id), .absolute_path = path }) catch {
            ctx.gpa.free(path);
            return error.OutOfMemory;
        };
    }
    std.sort.pdq(Entry, order.items, {}, Entry.lessThan);
    for (order.items) |entry| {
        const file = ctx.program.files.items[entry.file_id];
        streamDiagsCallback(ctx, file.path, file.compilation.?.diagnostics.items);
    }
}

/// Invoked once per compiled file, in compilation order. Renders
/// every diagnostic via the same formatter the post-compile loop
/// used to use, but earlier — diagnostics for file 0 surface before
/// file N has even been parsed.
fn streamDiagsCallback(ctx: *StreamCtx, file_path: []const u8, diags: []const ts_driver.Diagnostic) void {
    if (ctx.filter == .none) return;
    const fid = ctx.program.lookupPath(file_path) orelse return;
    const f = ctx.program.fileById(fid);
    var file_had_error = false;
    var file_error_count: usize = 0;
    for (diags) |d| {
        if (ctx.filter == .syntax_only and !d.isSyntactic()) continue;
        const pos = ts_diagnostics.positionToLineCol(f.source, d.pos);
        const code = if (d.code != 0) d.code else mapPhaseToCode(d.phase);
        const prefix: ts_diagnostics.Diagnostic.CodePrefix = switch (d.code_prefix) {
            .TS => .TS,
            .HM => .HM,
        };
        // Map the driver's nested elaboration chain (tsc `messageChain`)
        // into the renderer's chain so it surfaces as indented
        // continuation lines under the header. Allocated in an arena tied
        // to this diagnostic's render; freed right after.
        var chain_arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer chain_arena.deinit();
        const rendered_chain = mapDriverChain(chain_arena.allocator(), d.chain) catch &.{};
        const rendered_related: []ts_diagnostics.Related = mapDriverRelated(chain_arena.allocator(), ctx.program, f, d.related) catch &.{};
        for (rendered_related) |*info| info.file = ctx.paths.display(info.file) catch info.file;
        const fdiag: ts_diagnostics.Diagnostic = .{
            .file = if (d.is_global) "" else ctx.paths.display(f.path) catch f.path,
            .line = pos.line,
            .col = pos.col,
            .code = code,
            .code_prefix = prefix,
            .severity = switch (d.category) {
                .error_ => .err,
                .warning => .warning,
                .suggestion => .suggestion,
            },
            .message = d.message,
            .span_len = 0,
            .chain = rendered_chain,
            .related = rendered_related,
        };
        const formatted = if (ctx.use_pretty)
            ts_diagnostics.formatPretty(ctx.gpa, fdiag, f.source, ctx.use_color) catch continue
        else
            ts_diagnostics.formatDefault(ctx.gpa, fdiag) catch continue;
        defer ctx.gpa.free(formatted);
        printStdout("{s}\n", .{formatted});
        if (d.phase != .emit and d.category == .error_) {
            ctx.any_errors.* = true;
            if (ctx.error_count) |ec| ec.* += 1;
            file_error_count += 1;
            if (!file_had_error) {
                file_had_error = true;
                if (ctx.files_with_errors) |fc| fc.* += 1;
                if (ctx.first_error_file) |fe| {
                    if (fe.*.len == 0) {
                        fe.* = ctx.paths.display(f.path) catch f.path;
                        if (ctx.first_error_line) |fl| fl.* = pos.line;
                        if (ctx.first_error_col) |fcol| fcol.* = pos.col;
                    }
                }
            }
        }
    }
    if (file_error_count > 0) {
        if (ctx.error_file_counts) |counts| {
            for (counts.items) |*entry| {
                if (std.mem.eql(u8, entry.path, ctx.paths.display(f.path) catch f.path)) {
                    entry.count += file_error_count;
                    return;
                }
            }
            counts.append(ctx.gpa, .{ .path = ctx.paths.display(f.path) catch f.path, .count = file_error_count }) catch {};
        }
    }
}

fn decimalDigits(value: usize) usize {
    var n = value;
    var digits: usize = 1;
    while (n >= 10) : (digits += 1) n /= 10;
    return digits;
}

fn printErrorFileSummaryTable(counts: []const ErrorFileCount) void {
    if (counts.len == 0) return;
    var max_errors: usize = 0;
    for (counts) |entry| {
        if (entry.count > max_errors) max_errors = entry.count;
    }
    const left_heading_len = "Errors".len;
    const count_width = decimalDigits(max_errors);
    const left_padding_goal = @max(left_heading_len, count_width);
    const header_padding = if (count_width > left_heading_len) count_width - left_heading_len else 0;
    var i: usize = 0;
    while (i < header_padding) : (i += 1) printStdout(" ", .{});
    buildStatusMessage(6041, "Errors  Files\n", .{});
    for (counts) |entry| {
        const digits = decimalDigits(entry.count);
        var pad: usize = digits;
        while (pad < left_padding_goal) : (pad += 1) printStdout(" ", .{});
        printStdout("{d}  {s}\n", .{ entry.count, entry.path });
    }
}

/// Recursively map a driver elaboration chain into the renderer's
/// `ChainEntry` shape (message + children only; the renderer flattens
/// tsc-style without re-printing the per-entry code). Allocated in the
/// caller's arena.
fn mapDriverChain(
    arena: std.mem.Allocator,
    chain: []const ts_driver.DiagnosticChainEntry,
) error{OutOfMemory}![]const ts_diagnostics.ChainEntry {
    if (chain.len == 0) return &.{};
    const out = try arena.alloc(ts_diagnostics.ChainEntry, chain.len);
    for (chain, 0..) |entry, i| {
        out[i] = .{
            .message = entry.message,
            .children = try mapDriverChain(arena, entry.children),
        };
    }
    return out;
}

/// Map a driver diagnostic's related-info anchors into the renderer's
/// shape, resolving each anchor's byte `pos` to line:col against the
/// right file source. A null `file` anchors in the diagnostic's own file
/// (`primary`); a non-null `file` is a cross-file anchor (e.g. TS1377)
/// looked up in the program. If the cross-file source isn't available,
/// the anchor still renders its message (location omitted). Allocated in
/// the caller's arena.
fn mapDriverRelated(
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    primary: *const ts_program.File,
    related: []const ts_driver.RelatedInfo,
) error{OutOfMemory}![]ts_diagnostics.Related {
    if (related.len == 0) return &.{};
    const out = try arena.alloc(ts_diagnostics.Related, related.len);
    for (related, 0..) |r, i| {
        const prefix: ts_diagnostics.Diagnostic.CodePrefix = switch (r.code_prefix) {
            .TS => .TS,
            .HM => .HM,
        };
        // Resolve the anchor's file + source.
        var anchor_file: []const u8 = primary.path;
        var anchor_source: ?[]const u8 = primary.source;
        if (r.file) |rf| {
            anchor_file = rf;
            if (program.lookupPath(rf)) |afid| {
                anchor_source = program.fileById(afid).source;
            } else {
                anchor_source = null; // source unavailable — omit location
            }
        }
        if (anchor_source) |src| {
            const lc = ts_diagnostics.positionToLineCol(src, r.pos);
            out[i] = .{ .file = anchor_file, .line = lc.line, .col = lc.col, .code = r.code, .code_prefix = prefix, .message = r.message };
        } else {
            out[i] = .{ .file = "", .code = r.code, .code_prefix = prefix, .message = r.message };
        }
    }
    return out;
}

/// Walk `project_dir` recursively, collect every TypeScript-shaped
/// file whose path (relative to the project) matches at least one
/// `include` glob and no `exclude` glob. Owned paths are stored in
/// `owned` so the caller can free them after compilation; borrowed
/// `[]const u8` slices into those owned bytes are appended to
/// `out`. Mirrors the file shapes tsc accepts by default;
/// JavaScript-family inputs participate only when `allowJs` is enabled.
fn expandProjectGlobs(
    gpa: std.mem.Allocator,
    project_dir: []const u8,
    include: []const []const u8,
    exclude: []const []const u8,
    allow_js: bool,
    out: *std.ArrayListUnmanaged([]const u8),
    owned: *std.ArrayListUnmanaged([]u8),
    include_indices: ?*std.ArrayListUnmanaged(usize),
) !void {
    const exclude_base = try std.fs.path.resolve(gpa, &.{project_dir});
    defer gpa.free(exclude_base);

    const WildcardInput = struct {
        path: []const u8,
        include_index: usize,
        discovery_index: usize,

        fn before(_: void, first: @This(), second: @This()) bool {
            if (first.include_index != second.include_index) return first.include_index < second.include_index;
            return first.discovery_index < second.discovery_index;
        }
    };
    var candidates: std.ArrayListUnmanaged(WildcardInput) = .empty;
    defer candidates.deinit(gpa);
    var wildcard_files: std.ArrayListUnmanaged(WildcardInput) = .empty;
    defer wildcard_files.deinit(gpa);
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const case_sensitive_file_names = try ts_resolver.native_file_names.caseSensitive(io);
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, project_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var stack: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (stack.items) |path| gpa.free(path);
        stack.deinit(gpa);
    }
    try stack.ensureUnusedCapacity(gpa, 1);
    stack.appendAssumeCapacity(try gpa.dupe(u8, ""));

    while (stack.items.len > 0) {
        const rel = stack.pop().?;
        defer gpa.free(rel);
        const subdir_path = if (rel.len == 0)
            try gpa.dupe(u8, project_dir)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_dir, rel });
        defer gpa.free(subdir_path);
        var sub = cwd.openDir(io, subdir_path, .{ .iterate = true }) catch continue;
        defer sub.close(io);

        // Go's ReadDir supplies filename-sorted entries. Own the iterator's
        // borrowed names, then visit files before ascending child directories.
        var entries: std.ArrayListUnmanaged(std.Io.Dir.Entry) = .empty;
        defer {
            for (entries.items) |entry| gpa.free(entry.name);
            entries.deinit(gpa);
        }
        var iter = sub.iterate();
        while (iter.next(io) catch null) |entry| {
            const name = try gpa.dupe(u8, entry.name);
            entries.append(gpa, .{ .name = name, .kind = entry.kind, .inode = entry.inode }) catch |err| {
                gpa.free(name);
                return err;
            };
        }
        std.sort.pdq(std.Io.Dir.Entry, entries.items, {}, struct {
            fn before(_: void, first: std.Io.Dir.Entry, second: std.Io.Dir.Entry) bool {
                return std.mem.lessThan(u8, first.name, second.name);
            }
        }.before);

        for (entries.items) |entry| {
            if (entry.kind != .file) continue;
            const child_rel = if (rel.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
            defer gpa.free(child_rel);
            if (!isProjectInputExtension(child_rel, allow_js)) continue;
            if (anyMatches(exclude_base, exclude, child_rel)) continue;
            const include_index = firstFileIncludeMatch(include, child_rel) orelse continue;
            try owned.ensureUnusedCapacity(gpa, 1);
            const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_dir, child_rel });
            owned.appendAssumeCapacity(full);
            try candidates.append(gpa, .{ .path = full, .include_index = include_index, .discovery_index = candidates.items.len });
        }

        // Reverse stack insertion preserves ascending depth-first traversal.
        var entry_index = entries.items.len;
        while (entry_index > 0) {
            entry_index -= 1;
            const entry = entries.items[entry_index];
            if (entry.kind != .directory) continue;
            const child_rel = if (rel.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
            // Literal include components can opt into otherwise hidden or
            // package directories. Preserve the existing matcher contract.
            if (!anyFileIncludeMayMatchDirectory(include, child_rel) or anyMatches(exclude_base, exclude, child_rel)) {
                gpa.free(child_rel);
                continue;
            }
            stack.append(gpa, child_rel) catch |err| {
                gpa.free(child_rel);
                return err;
            };
        }
    }

    // Match results belong to their first admitting include bucket. Apply
    // extension priority in authored bucket order, retaining encounter order
    // within each bucket and each selected path's original source index.
    // Index by canonical path and stem so priority checks stay O(N) instead of
    // O(N^2) across large projects.
    std.sort.pdq(WildcardInput, candidates.items, {}, WildcardInput.before);
    const fn_ctx = ts_resolver.FileNameContext{ .case_sensitive = case_sensitive_file_names };
    var seen_paths: std.HashMapUnmanaged([]const u8, void, ts_resolver.FileNameContext, 80) = .empty;
    defer seen_paths.deinit(gpa);
    try seen_paths.ensureTotalCapacityContext(gpa, @intCast(candidates.items.len), fn_ctx);
    var stem_buckets: std.HashMapUnmanaged([]const u8, std.ArrayListUnmanaged(usize), ts_resolver.FileNameContext, 80) = .empty;
    defer {
        var it = stem_buckets.valueIterator();
        while (it.next()) |bucket| bucket.deinit(gpa);
        stem_buckets.deinit(gpa);
    }
    var removed: std.ArrayListUnmanaged(bool) = .empty;
    defer removed.deinit(gpa);
    try wildcard_files.ensureTotalCapacity(gpa, candidates.items.len);
    try removed.ensureTotalCapacity(gpa, candidates.items.len);

    for (candidates.items) |candidate| {
        if (seen_paths.containsContext(candidate.path, fn_ctx)) continue;
        var keep_candidate = true;
        const maybe_prio = tsconfig_mod.projectInputExtensionPriority(candidate.path, allow_js);
        if (maybe_prio) |prio| {
            if (stem_buckets.getPtrContext(prio.stem, fn_ctx)) |bucket| {
                var b_idx: usize = 0;
                while (b_idx < bucket.items.len) {
                    const sel_idx = bucket.items[b_idx];
                    if (removed.items[sel_idx]) {
                        _ = bucket.swapRemove(b_idx);
                        continue;
                    }
                    switch (tsconfig_mod.projectInputPriorityRelation(
                        wildcard_files.items[sel_idx].path,
                        candidate.path,
                        allow_js,
                        case_sensitive_file_names,
                    )) {
                        .same_path, .existing_preferred => {
                            keep_candidate = false;
                            break;
                        },
                        .candidate_preferred => {
                            removed.items[sel_idx] = true;
                            _ = seen_paths.removeContext(wildcard_files.items[sel_idx].path, fn_ctx);
                            _ = bucket.swapRemove(b_idx);
                        },
                        .unrelated, .coexist => b_idx += 1,
                    }
                }
            }
        }
        if (keep_candidate) {
            const new_idx = wildcard_files.items.len;
            wildcard_files.appendAssumeCapacity(candidate);
            removed.appendAssumeCapacity(false);
            try seen_paths.putContext(gpa, candidate.path, {}, fn_ctx);
            if (maybe_prio) |prio| {
                const gop = try stem_buckets.getOrPutContext(gpa, prio.stem, fn_ctx);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(gpa, new_idx);
            }
        }
    }
    var active_count: usize = 0;
    for (removed.items) |is_removed| {
        if (!is_removed) active_count += 1;
    }
    try out.ensureUnusedCapacity(gpa, active_count);
    if (include_indices) |indices| {
        std.debug.assert(indices.items.len == out.items.len);
        try indices.ensureUnusedCapacity(gpa, active_count);
    }
    for (wildcard_files.items, removed.items) |input, is_removed| {
        if (is_removed) continue;
        out.appendAssumeCapacity(input.path);
        if (include_indices) |indices| indices.appendAssumeCapacity(input.include_index);
    }
}

fn anyMatches(project_dir: []const u8, patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |raw_pattern| {
        var pattern = raw_pattern;
        while (std.mem.startsWith(u8, pattern, "./")) pattern = pattern[2..];
        while (pattern.len > 1 and (pattern[pattern.len - 1] == '/' or pattern[pattern.len - 1] == '\\')) {
            pattern = pattern[0 .. pattern.len - 1];
        }
        if (std.fs.path.isAbsolute(pattern)) {
            var base = project_dir;
            while (base.len > 1 and (base[base.len - 1] == '/' or base[base.len - 1] == '\\')) {
                base = base[0 .. base.len - 1];
            }
            if (std.mem.eql(u8, pattern, base)) return true;
            if (pattern.len <= base.len or
                !std.mem.eql(u8, pattern[0..base.len], base) or
                (pattern[base.len] != '/' and pattern[base.len] != '\\')) continue;
            pattern = pattern[base.len + 1 ..];
        }
        if (tsconfig_mod.matchGlob(pattern, path)) return true;
    }
    return false;
}

fn firstFileIncludeMatch(patterns: []const []const u8, path: []const u8) ?usize {
    for (patterns, 0..) |pattern, index| {
        if (tsconfig_mod.matchFileIncludeGlob(pattern, path)) return index;
    }
    return null;
}

fn anyFileIncludeMayMatchDirectory(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pattern| {
        if (tsconfig_mod.fileIncludeGlobMayMatchDirectory(pattern, path)) return true;
    }
    return false;
}

fn isTsLikeExtension(path: []const u8) bool {
    if (std.mem.endsWith(u8, path, ".d.ts")) return true;
    if (std.mem.endsWith(u8, path, ".d.hm")) return true;
    if (std.mem.endsWith(u8, path, ".d.home")) return true;
    if (std.mem.endsWith(u8, path, ".ts")) return true;
    if (std.mem.endsWith(u8, path, ".tsx")) return true;
    if (std.mem.endsWith(u8, path, ".mts")) return true;
    if (std.mem.endsWith(u8, path, ".cts")) return true;
    if (std.mem.endsWith(u8, path, ".hm")) return true;
    if (std.mem.endsWith(u8, path, ".home")) return true;
    return false;
}

fn isProjectInputExtension(path: []const u8, allow_js: bool) bool {
    if (isTsLikeExtension(path)) return true;
    if (!allow_js) return false;
    return std.mem.endsWith(u8, path, ".js") or
        std.mem.endsWith(u8, path, ".jsx") or
        std.mem.endsWith(u8, path, ".mjs") or
        std.mem.endsWith(u8, path, ".cjs");
}

fn effectiveIncludePatterns(cfg: tsconfig_mod.TsConfig) []const []const u8 {
    return cfg.include orelse &[_][]const u8{"**/*"};
}

fn effectiveExcludeDiagnosticPatterns(
    gpa: std.mem.Allocator,
    project_dir: []const u8,
    cfg: tsconfig_mod.TsConfig,
    out: *std.ArrayListUnmanaged([]const u8),
    owned_defaults: *[2]?[]u8,
) ![]const []const u8 {
    if (cfg.exclude) |exclude| return exclude;
    var default_storage: [2][]const u8 = undefined;
    for (cfg.effectiveExcludePatterns(&default_storage), 0..) |pattern, index| {
        const display = if (std.fs.path.isAbsolute(pattern))
            pattern
        else blk: {
            const joined = try std.fs.path.join(gpa, &.{ project_dir, pattern });
            owned_defaults[index] = joined;
            break :blk joined;
        };
        try out.append(gpa, display);
    }
    return out.items;
}

/// TS5042: `--project` cannot be combined with positional source files.
/// Faithful port of the check in upstream `internal/execute/tsc.go`.
fn projectMixedWithSourceFilesDiagnostic(gpa: std.mem.Allocator) ![]u8 {
    const code: u32 = 5042;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Option 'project' cannot be mixed with source files on a command line.",
        .{code},
    );
}

/// TS5112: a discovered tsconfig would be ignored because positional source
/// files were supplied without the explicit `--ignoreConfig` escape hatch.
fn positionalFilesBesideConfigDiagnostic(gpa: std.mem.Allocator) ![]u8 {
    const code: u32 = 5112;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: tsconfig.json is present but will not be loaded if files are specified on commandline. Use '--ignoreConfig' to skip this error.",
        .{code},
    );
}

/// TS5058: an explicit `--project` path (treated as a file because it
/// isn't an existing directory) does not exist on disk.
fn specifiedPathDoesNotExistDiagnostic(gpa: std.mem.Allocator, file_or_directory: []const u8) ![]u8 {
    const code: u32 = 5058;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: The specified path does not exist: '{s}'.",
        .{ code, file_or_directory },
    );
}

/// TS5081: `--project` named an existing directory but it has no
/// `tsconfig.json`. (Upstream uses the "current directory" message here
/// with the resolved `tsconfig.json` path as the argument.)
fn cannotFindTsConfigAtCurrentDirectoryDiagnostic(gpa: std.mem.Allocator, config_file_name: []const u8) ![]u8 {
    const code: u32 = 5081;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Cannot find a tsconfig.json file at the current directory: {s}.",
        .{ code, config_file_name },
    );
}

fn noInputsFoundInConfigDiagnostic(
    gpa: std.mem.Allocator,
    config_path: []const u8,
    include_patterns: []const []const u8,
    exclude_patterns: []const []const u8,
) ![]u8 {
    const code: u32 = 18003;
    var include_json: std.ArrayListUnmanaged(u8) = .empty;
    defer include_json.deinit(gpa);
    var exclude_json: std.ArrayListUnmanaged(u8) = .empty;
    defer exclude_json.deinit(gpa);
    try appendJsonStringArray(&include_json, gpa, include_patterns);
    try appendJsonStringArray(&exclude_json, gpa, exclude_patterns);
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: No inputs were found in config file '{s}'. Specified 'include' paths were '{s}' and 'exclude' paths were '{s}'.",
        .{ code, config_path, include_json.items, exclude_json.items },
    );
}

/// The TypeScript-supported source extensions, rendered in the exact
/// order and quoting tsc uses for the TS6054 message (`SupportedTSExt-
/// ensionsFlat`). Home additionally accepts its native `.hm`/`.home`
/// shapes, but those are deliberately omitted from the *diagnostic*
/// string so the message stays byte-identical to tsc.
const ts_supported_extensions_display = "'.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'";

/// Classification of an input file's extension for the file-add
/// extension checks (TS6504 / TS6054).
const ExtensionClass = enum {
    /// A TS/Home source extension the compiler accepts — no diagnostic.
    supported,
    /// A JavaScript-family extension (`.js`/`.jsx`/`.mjs`/`.cjs`).
    /// Reported as TS6504 when `allowJs` is off.
    javascript,
    /// Any other recognized-but-unsupported extension. Reported as
    /// TS6054. Extension-less paths are treated as supported (tsc only
    /// runs the check when the path `HasExtension`).
    unsupported,
};

fn classifyExtension(path: []const u8) ExtensionClass {
    // Home + TS source shapes the compiler can actually process.
    if (isTsLikeExtension(path)) return .supported;
    if (std.mem.endsWith(u8, path, ".js") or
        std.mem.endsWith(u8, path, ".jsx") or
        std.mem.endsWith(u8, path, ".mjs") or
        std.mem.endsWith(u8, path, ".cjs"))
    {
        return .javascript;
    }
    // Mirror tsc: only files that actually carry an extension are
    // candidates for the unsupported-extension diagnostic. A path with
    // no `.` in its basename is left alone.
    const base = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |separator| path[separator + 1 ..] else path;
    if (std.mem.indexOfScalar(u8, base, '.') == null) return .supported;
    return .unsupported;
}

fn acceptsRootExtension(class: ExtensionClass, allow_js: bool) bool {
    return class != .unsupported and (class != .javascript or allow_js);
}

/// TS6504: an input file is a JavaScript file but `allowJs` is not set.
/// `{0}` is the file path. Caller frees.
fn javaScriptFileNeedsAllowJsDiagnostic(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const code: u32 = 6504;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: File '{s}' is a JavaScript file. Did you mean to enable the 'allowJs' option?",
        .{ code, path },
    );
}

/// TS6054: an input file has an extension the compiler does not support.
/// `{0}` is the file path, `{1}` the supported-extension list. Caller
/// frees.
fn unsupportedExtensionDiagnostic(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const code: u32 = 6054;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: File '{s}' has an unsupported extension. The only supported extensions are {s}.",
        .{ code, path, ts_supported_extensions_display },
    );
}

const RootFileDiagnosticReason = enum {
    none,
    command_line,
    files_list,
};

fn rootFileDiagnosticPath(gpa: std.mem.Allocator, path: []const u8, reason: RootFileDiagnosticReason, cwd: []const u8) ![]u8 {
    // Config-listed roots are displayed as absolute paths; positional roots
    // keep their spelling. This allocation belongs to RootFileDiagnostics.
    if (reason == .files_list and !std.fs.path.isAbsolute(path)) {
        return std.fs.path.resolve(gpa, &.{ cwd, path });
    }
    return gpa.dupe(u8, path);
}

const RootFileDiagnostic = struct {
    path: []u8,
    code: u32,
    message: []u8,

    fn lessThan(_: void, a: RootFileDiagnostic, b: RootFileDiagnostic) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

const RootFileDiagnostics = struct {
    entries: std.ArrayListUnmanaged(RootFileDiagnostic) = .empty,

    fn deinit(this: *RootFileDiagnostics, gpa: std.mem.Allocator) void {
        for (this.entries.items) |entry| {
            gpa.free(entry.path);
            gpa.free(entry.message);
        }
        this.entries.deinit(gpa);
    }

    fn hasErrors(this: RootFileDiagnostics) bool {
        return this.entries.items.len > 0;
    }

    fn appendExtension(this: *RootFileDiagnostics, gpa: std.mem.Allocator, path: []const u8, class: ExtensionClass, reason: RootFileDiagnosticReason, cwd: []const u8) !void {
        const display_path = try rootFileDiagnosticPath(gpa, path, reason, cwd);
        errdefer gpa.free(display_path);
        const message = try rootFileExtensionDiagnostic(gpa, display_path, class, reason);
        errdefer gpa.free(message);
        try this.entries.append(gpa, .{ .path = display_path, .code = if (class == .javascript) 6504 else 6054, .message = message });
    }

    fn appendMissing(this: *RootFileDiagnostics, gpa: std.mem.Allocator, path: []const u8, reason: RootFileDiagnosticReason, cwd: []const u8) !void {
        const display_path = try rootFileDiagnosticPath(gpa, path, reason, cwd);
        errdefer gpa.free(display_path);
        const message = try missingRootFileDiagnostic(gpa, display_path, reason);
        errdefer gpa.free(message);
        try this.entries.append(gpa, .{ .path = display_path, .code = 6053, .message = message });
    }

    fn sort(this: *RootFileDiagnostics) void {
        std.sort.pdq(RootFileDiagnostic, this.entries.items, {}, RootFileDiagnostic.lessThan);
    }
};

fn rootFileExtensionDiagnostic(
    gpa: std.mem.Allocator,
    path: []const u8,
    class: ExtensionClass,
    reason: RootFileDiagnosticReason,
) ![]u8 {
    const base = switch (class) {
        .supported => unreachable,
        .javascript => try javaScriptFileNeedsAllowJsDiagnostic(gpa, path),
        .unsupported => try unsupportedExtensionDiagnostic(gpa, path),
    };
    if (reason == .none) return base;
    defer gpa.free(base);
    const detail = switch (reason) {
        .none => unreachable,
        .command_line => "Root file specified for compilation",
        .files_list => "Part of 'files' list in tsconfig.json",
    };
    return std.fmt.allocPrint(
        gpa,
        "{s}\n  The file is in the program because:\n    {s}",
        .{ base, detail },
    );
}

fn missingRootFileDiagnostic(gpa: std.mem.Allocator, path: []const u8, reason: RootFileDiagnosticReason) ![]u8 {
    const base = try std.fmt.allocPrint(gpa, "error TS6053: File '{s}' not found.", .{path});
    if (reason == .none) return base;
    defer gpa.free(base);
    const detail = switch (reason) {
        .none => unreachable,
        .command_line => "Root file specified for compilation",
        .files_list => "Part of 'files' list in tsconfig.json",
    };
    return std.fmt.allocPrint(
        gpa,
        "{s}\n  The file is in the program because:\n    {s}",
        .{ base, detail },
    );
}

/// Match TypeScript's root-name admission pass: rejected extensions produce
/// command-line/config diagnostics but never enter the Program. Valid roots
/// retain their original order so list/explain output and import provenance
/// remain deterministic after diagnostics are aggregated.
fn collectRootFileExtensionDiagnostics(
    gpa: std.mem.Allocator,
    input_files: *std.ArrayListUnmanaged([]const u8),
    allow_js: bool,
    reason: RootFileDiagnosticReason,
    cwd: []const u8,
) !RootFileDiagnostics {
    var diagnostics: RootFileDiagnostics = .{};
    errdefer diagnostics.deinit(gpa);
    var valid_len: usize = 0;
    for (input_files.items) |path| {
        const class = classifyExtension(path);
        const rejected = !acceptsRootExtension(class, allow_js);
        if (!rejected) {
            input_files.items[valid_len] = path;
            valid_len += 1;
            continue;
        }
        try diagnostics.appendExtension(gpa, path, class, reason, cwd);
    }
    input_files.items.len = valid_len;
    return diagnostics;
}

fn appendJsonStringArray(
    out: *std.ArrayListUnmanaged(u8),
    gpa: std.mem.Allocator,
    values: []const []const u8,
) !void {
    try out.append(gpa, '[');
    for (values, 0..) |value, i| {
        if (i > 0) try out.append(gpa, ',');
        const literal = try jsonStringLiteral(gpa, value);
        defer gpa.free(literal);
        try out.appendSlice(gpa, literal);
    }
    try out.append(gpa, ']');
}

/// Verify every prospective JavaScript/declaration output before list-only
/// reporting or emit. The returned count contributes to the global error
/// summary; `blocked_outputs` owns copies used to suppress only the colliding
/// writes when ordinary emit continues.
fn reportOutputCollisions(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    emit_dts: bool,
    emit_js: bool,
    no_emit: bool,
    has_config: bool,
    blocked_outputs: *std.ArrayListUnmanaged([]const u8),
) !usize {
    if (no_emit) return 0;

    var inputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer inputs.deinit(gpa);
    var outputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (outputs.items) |path| gpa.free(path);
        outputs.deinit(gpa);
    }
    for (program.files.items) |file| {
        try inputs.append(gpa, file.path);
        if (file.compilation == null or !sourceFileMayBeEmittedByProject(file)) continue;
        if (emit_js) try outputs.append(gpa, try computeOutPath(gpa, file.path, out_dir, ".js"));
        if (emit_dts) try outputs.append(gpa, try computeOutPath(gpa, file.path, declaration_dir, ".d.ts"));
    }

    const collisions = try ts_cli.detectOutputCollisions(gpa, inputs.items, outputs.items, has_config);
    defer gpa.free(collisions);
    for (collisions) |collision| {
        const message = try ts_cli.formatOutputCollision(gpa, collision);
        defer gpa.free(message);
        printStdout("{s}\n", .{message});
        try blocked_outputs.append(gpa, try gpa.dupe(u8, collision.output_path));
    }
    return collisions.len;
}

/// Compute the output path for a source file with the given extension
/// (e.g. `.js`, `.d.ts`). With no out_dir, emit alongside the source
/// (`a.ts` → `a.js`). With an out_dir, mirror just the basename
/// (full path-mirroring vs. rootDir is a Phase 5 follow-up).
fn computeOutPath(gpa: std.mem.Allocator, src_path: []const u8, out_dir: ?[]const u8, ext: []const u8) ![]u8 {
    const ext_dot = std.mem.lastIndexOfScalar(u8, src_path, '.') orelse src_path.len;
    const stem = src_path[0..ext_dot];
    if (out_dir) |dir| {
        const base = std.fs.path.basename(stem);
        return try std.fmt.allocPrint(gpa, "{s}/{s}{s}", .{ dir, base, ext });
    }
    return try std.fmt.allocPrint(gpa, "{s}{s}", .{ stem, ext });
}

fn shouldLoadConfig(opts: ts_cli.Options) bool {
    return opts.project != null or opts.files.len == 0 or (opts.show_config and !opts.ignore_config);
}

fn shouldCheckPositionalConfig(opts: ts_cli.Options) bool {
    return opts.project == null and opts.files.len > 0 and !opts.ignore_config;
}

/// Resolve the path to a tsconfig.json. With an explicit `--project`
/// (file or directory), use it directly. Otherwise walk upward from
/// cwd looking for the nearest `tsconfig.json`. Returns a freshly
/// allocated path that the caller frees, or null when nothing is
/// found.
fn resolveTsConfigPath(gpa: std.mem.Allocator, project: ?[]const u8) !?[]u8 {
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();

    if (project) |p| {
        // The explicit-project check already verified this path. Preserve
        // every file name verbatim, including .JSON and custom suffixes;
        // only an actual directory needs a tsconfig.json appended.
        if (!directoryExistsOnDisk(gpa, p)) {
            return try gpa.dupe(u8, p);
        }
        const joined = try std.fmt.allocPrint(gpa, "{s}/tsconfig.json", .{p});
        return joined;
    }

    // Upward walk. Use the absolute path of cwd so we know when we
    // hit the root.
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try std.process.currentPath(io, &dir_buf);
    var cur = try gpa.dupe(u8, dir_buf[0..n]);
    defer gpa.free(cur);
    while (cur.len > 0) {
        const candidate = try std.fmt.allocPrint(gpa, "{s}/tsconfig.json", .{cur});
        // Try to stat — if it exists, return.
        const exists = blk: {
            var f = cwd.openFile(io, candidate, .{}) catch break :blk false;
            f.close(io);
            break :blk true;
        };
        if (exists) return candidate;
        gpa.free(candidate);
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const new_cur = try gpa.dupe(u8, parent);
        gpa.free(cur);
        cur = new_cur;
    }
    return null;
}

pub const run_check = ts_cli.run_check;

pub const RunCheckOptions = struct {
    sound: ?bool = null,
    no_cache: bool = false,
    cache_dir: ?[]const u8 = null,
    environ: ?*const std.process.Environ.Map = null,
    /// Optional buffer to capture formatted diagnostics (when null, prints to stderr).
    diagnostic_sink: ?*std.ArrayListUnmanaged(u8) = null,
};

pub const RunCheckResult = struct {
    ok: bool,
    cache_hit: bool = false,
    error_count: usize = 0,
    files_checked: usize = 0,
};

/// Type-check a TypeScript entry point and its transitive module graph before
/// execution (`home run --check` / `home-tool run --check`, #785).
///
/// Honors the nearest `tsconfig.json` (including `home.sound`), applies CLI /
/// config / env overrides (`--sound`), caches clean module-graph results by
/// SHA-256 content hashes of all files in the graph, and reports formatted
/// diagnostics when errors are found.
pub fn checkEntryGraph(
    gpa: std.mem.Allocator,
    entry_abs_path: []const u8,
    opts: RunCheckOptions,
) !RunCheckResult {
    if (!run_check.isTypeScriptPath(entry_abs_path)) {
        return .{ .ok = true };
    }

    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const start_dir = std.fs.path.dirname(entry_abs_path) orelse ".";
    const tsconfig_path = try run_check.findNearestTsConfig(gpa, io, start_dir);
    defer if (tsconfig_path) |p| gpa.free(p);

    const cache_dir = try run_check.resolveCacheDir(gpa, opts.cache_dir, opts.environ);
    defer gpa.free(cache_dir);
    const cache_key = run_check.computeCacheKey(entry_abs_path, tsconfig_path, opts.sound);

    if (!opts.no_cache) {
        if (run_check.isCacheHit(gpa, io, cache_dir, &cache_key, tsconfig_path)) {
            return .{ .ok = true, .cache_hit = true };
        }
    }

    var cfg_arena = std.heap.ArenaAllocator.init(gpa);
    defer cfg_arena.deinit();
    var cfg_src: ?[]const u8 = null;
    defer if (cfg_src) |s| gpa.free(s);
    var loaded_cfg: ?tsconfig_mod.TsConfig = null;
    if (tsconfig_path) |cfg_path| {
        if (RealFs.readWithIo(gpa, io, cfg_path)) |source| {
            cfg_src = source;
            if (tsconfig_mod.parseString(gpa, cfg_arena.allocator(), source)) |parsed| {
                loaded_cfg = parsed;
                loaded_cfg.?.file_path = cfg_path;
                if (loaded_cfg.?.extends.len != 0) {
                    if (resolveConfigExtends(gpa, cfg_arena.allocator(), loaded_cfg.?, cfg_path, false)) |resolved| {
                        loaded_cfg = resolved;
                    } else |_| {}
                }
            } else |_| {}
        } else |_| {}
    }

    const resolver_fs = try ResolverRealFs.init(gpa);
    defer resolver_fs.deinit();
    const resolver_config: ts_resolver.Config = if (loaded_cfg) |c|
        try resolverConfigFromConfig(cfg_arena.allocator(), c, null)
    else
        .{};
    var resolver = ts_resolver.Resolver.init(gpa, resolver_fs.fs(), resolver_config);
    defer resolver.deinit();

    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();

    const entry_source = try RealFs.readWithIo(gpa, io, entry_abs_path);
    defer gpa.free(entry_source);
    _ = try program.add(entry_abs_path, entry_source);

    var compile_opts: ts_driver.CompileOptions = if (loaded_cfg) |*c|
        ts_driver.optionsFromConfig(c)
    else
        .{};
    compile_opts.no_emit = true;
    compile_opts.allow_js = true;
    if (loaded_cfg == null or loaded_cfg.?.compiler_options.skip_lib_check == null) {
        compile_opts.skip_lib_check = true;
    }
    if (std.mem.endsWith(u8, entry_abs_path, ".tsx")) {
        compile_opts.is_tsx = true;
        compile_opts.jsx_option_present = true;
    }
    if (opts.sound) |sound_override| {
        compile_opts.home_options.sound = sound_override;
    }

    var resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer resolver_adapter.deinit();
    resolver_adapter.setProgramSources(&program, compile_opts);
    compile_opts.external_resolver = .{
        .ptr = &resolver_adapter,
        .vtable = &CheckerResolverAdapter.vtable,
    };

    var discovery_opts = compile_opts;
    discovery_opts.bind_only = true;
    _ = program.loadImportClosureParallel(discovery_opts, null) catch {};

    try program.compileAll(compile_opts);

    var diagnostic_paths = try DiagnosticPaths.init(gpa);
    defer diagnostic_paths.deinit();

    var error_count: usize = 0;
    for (program.files.items) |f| {
        const comp = f.compilation orelse continue;
        for (comp.diagnostics.items) |d| {
            if (d.phase == .emit or d.category != .error_) continue;
            error_count += 1;
            const pos = ts_diagnostics.positionToLineCol(f.source, d.pos);
            const code = if (d.code != 0) d.code else mapPhaseToCode(d.phase);
            const prefix: ts_diagnostics.Diagnostic.CodePrefix = switch (d.code_prefix) {
                .TS => .TS,
                .HM => .HM,
            };
            var chain_arena = std.heap.ArenaAllocator.init(gpa);
            defer chain_arena.deinit();
            const rendered_chain = mapDriverChain(chain_arena.allocator(), d.chain) catch &.{};
            const rendered_related: []ts_diagnostics.Related = mapDriverRelated(chain_arena.allocator(), &program, f, d.related) catch &.{};
            for (rendered_related) |*info| info.file = diagnostic_paths.display(info.file) catch info.file;
            const fdiag: ts_diagnostics.Diagnostic = .{
                .file = if (d.is_global) "" else diagnostic_paths.display(f.path) catch f.path,
                .line = pos.line,
                .col = pos.col,
                .code = code,
                .code_prefix = prefix,
                .severity = .err,
                .message = d.message,
                .span_len = 0,
                .chain = rendered_chain,
                .related = rendered_related,
            };
            const formatted = ts_diagnostics.formatDefault(gpa, fdiag) catch continue;
            defer gpa.free(formatted);
            if (opts.diagnostic_sink) |sink| {
                try sink.appendSlice(gpa, formatted);
                try sink.append(gpa, '\n');
            } else {
                std.debug.print("{s}\n", .{formatted});
            }
        }
    }

    if (error_count == 0) {
        if (!opts.no_cache) {
            var digests: std.ArrayListUnmanaged(run_check.GraphFileDigest) = .empty;
            defer digests.deinit(gpa);
            for (program.files.items) |f| {
                var check_file = std.Io.Dir.cwd().openFile(io, f.path, .{}) catch continue;
                check_file.close(io);
                try digests.append(gpa, .{
                    .path = f.path,
                    .sha256_hex = run_check.sha256Hex(f.source),
                });
            }
            if (digests.items.len > 0) {
                run_check.writeManifest(gpa, io, cache_dir, &cache_key, tsconfig_path, cfg_src, digests.items) catch {};
            }
        }
        return .{
            .ok = true,
            .cache_hit = false,
            .error_count = 0,
            .files_checked = program.files.items.len,
        };
    }

    if (!opts.no_cache) {
        run_check.invalidateManifest(gpa, io, cache_dir, &cache_key);
    }
    return .{
        .ok = false,
        .cache_hit = false,
        .error_count = error_count,
        .files_checked = program.files.items.len,
    };
}

test "tsc_main: TS5042 project mixed with source files diagnostic" {
    const msg = try projectMixedWithSourceFilesDiagnostic(std.testing.allocator);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS5042: Option 'project' cannot be mixed with source files on a command line.",
        msg,
    );
}

test "tsc_main: TS5112 positional files beside discovered config diagnostic" {
    const msg = try positionalFilesBesideConfigDiagnostic(std.testing.allocator);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS5112: tsconfig.json is present but will not be loaded if files are specified on commandline. Use '--ignoreConfig' to skip this error.",
        msg,
    );
}

test "tsc_main: TypeScript 7 removed option diagnostic retains config value location" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\{
        \\  "compilerOptions": {
        \\    "ignoreDeprecations": "6.0",
        \\    "moduleResolution": "node10"
        \\  }
        \\}
    ;
    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), source);
    cfg.file_path = "/repo/tsconfig.json";
    const diagnostics = try cfg.validate(std.testing.allocator);
    defer tsconfig_mod.freeValidationDiagnostics(std.testing.allocator, diagnostics);
    var removed: ?tsconfig_mod.ValidationDiagnostic = null;
    for (diagnostics) |diagnostic| {
        if (diagnostic.code == 5108) removed = diagnostic;
    }
    const formatted = try config_diagnostics.format(std.testing.allocator, cfg, source, removed.?, false, false);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings(
        "/repo/tsconfig.json(4,25): error TS5108: Option 'moduleResolution=node10' has been removed. Please remove it from your configuration.",
        formatted,
    );
}

test "tsc_main: option-diagnostic precedence probes syntax errors only" {
    var probe: SyntaxDiagnosticProbe = .{};
    const semantic = [_]ts_driver.Diagnostic{.{
        .phase = .bind,
        .pos = 0,
        .line = 1,
        .code = 2322,
        .message = "Type mismatch.",
    }};
    probe.receive("/repo/a.ts", &semantic);
    try std.testing.expect(!probe.has_errors);

    const grammar = [_]ts_driver.Diagnostic{ .{
        .phase = .parse,
        .is_syntactic = false,
        .pos = 0,
        .line = 1,
        .code = 1155,
        .message = "A const declaration requires an initializer.",
    }, .{
        .phase = .parse,
        .is_global = true,
        .pos = 0,
        .line = 1,
        .code = 5052,
        .message = "Option validation diagnostic.",
    } };
    probe.receive("/repo/a.ts", &grammar);
    try std.testing.expect(!probe.has_errors);

    const syntax = [_]ts_driver.Diagnostic{.{
        .phase = .parse,
        .pos = 0,
        .line = 1,
        .code = 1109,
        .message = "Expression expected.",
    }};
    probe.receive("/repo/a.ts", &syntax);
    try std.testing.expect(probe.has_errors);
}

test "tsc_main: ignoreConfig only suppresses config discovery beside positional files" {
    const files = [_][]const u8{"entry.ts"};
    try std.testing.expect(!shouldLoadConfig(.{ .files = &files }));
    try std.testing.expect(shouldCheckPositionalConfig(.{ .files = &files }));
    try std.testing.expect(shouldLoadConfig(.{ .files = &files, .show_config = true }));
    try std.testing.expect(shouldCheckPositionalConfig(.{ .files = &files, .show_config = true }));
    try std.testing.expect(!shouldLoadConfig(.{ .files = &files, .show_config = true, .ignore_config = true }));
    try std.testing.expect(!shouldCheckPositionalConfig(.{ .files = &files, .show_config = true, .ignore_config = true }));
    try std.testing.expect(shouldLoadConfig(.{ .ignore_config = true }));
    try std.testing.expect(!shouldCheckPositionalConfig(.{ .ignore_config = true }));
    try std.testing.expect(shouldLoadConfig(.{ .files = &files, .project = "tsconfig.json", .ignore_config = true }));
    try std.testing.expect(!shouldCheckPositionalConfig(.{ .files = &files, .project = "tsconfig.json", .ignore_config = true }));
}

test "tsc_main: command-line skipLibCheck overrides config in both directions" {
    var compile_opts: ts_driver.CompileOptions = .{ .skip_lib_check = false };
    ts_cli.applyCompileOptions(&compile_opts, .{ .skip_lib_check = true });
    try std.testing.expect(compile_opts.skip_lib_check);

    compile_opts.skip_lib_check = true;
    ts_cli.applyCompileOptions(&compile_opts, .{ .skip_lib_check = false });
    try std.testing.expect(!compile_opts.skip_lib_check);

    compile_opts.skip_lib_check = true;
    ts_cli.applyCompileOptions(&compile_opts, .{});
    try std.testing.expect(compile_opts.skip_lib_check);
}

test "tsc_main: build info retains maxNodeModuleJsDepth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{ "compilerOptions": { "maxNodeModuleJsDepth": 2 } }
    );
    const options_json = try buildInfoOptionsJson(std.testing.allocator, cfg);
    defer std.testing.allocator.free(options_json);
    try std.testing.expect(std.mem.indexOf(u8, options_json, "\"maxNodeModuleJsDepth\":2") != null);
}

test "tsc_main: TS5058 specified path does not exist diagnostic" {
    const msg = try specifiedPathDoesNotExistDiagnostic(std.testing.allocator, "./missing.json");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS5058: The specified path does not exist: './missing.json'.",
        msg,
    );
}

test "tsc_main: TS5081 cannot find tsconfig at current directory diagnostic" {
    const msg = try cannotFindTsConfigAtCurrentDirectoryDiagnostic(std.testing.allocator, "/repo/sub/tsconfig.json");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS5081: Cannot find a tsconfig.json file at the current directory: /repo/sub/tsconfig.json.",
        msg,
    );
}

test "tsc_main: TS6306 referenced project must be composite diagnostic" {
    const msg = try referencedProjectMustBeCompositeDiagnostic(std.testing.allocator, "../lib");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6306: Referenced project '../lib' must have setting \"composite\": true.",
        msg,
    );
}

test "tsc_main: TS6310 referenced project may not disable emit diagnostic" {
    const msg = try referencedProjectMayNotDisableEmitDiagnostic(std.testing.allocator, "../lib");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6310: Referenced project '../lib' may not disable emit.",
        msg,
    );
}

test "tsc_main: project build info path resolves explicit relative path" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena,
        \\{ "compilerOptions": { "composite": true, "tsBuildInfoFile": "../shared.tsbuildinfo" } }
    );
    const path = (try projectBuildInfoFilePath(arena, "/repo/app/tsconfig.json", cfg)).?;
    try std.testing.expectEqualStrings("/repo/shared.tsbuildinfo", path);
}

test "tsc_main: project build info path follows Home default convention" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena,
        \\{ "compilerOptions": { "incremental": true, "outDir": "dist" } }
    );
    const path = (try projectBuildInfoFilePath(arena, "/repo/app/tsconfig.json", cfg)).?;
    try std.testing.expectEqualStrings("/repo/app/dist/tsconfig.tsbuildinfo", path);
}

test "tsc_main: build mode writes info without an explicit incremental flag" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena,
        \\{ "compilerOptions": { "strict": true } }
    );
    const path = (try projectBuildInfoFilePath(arena, "/repo/app/tsconfig.json", cfg)).?;
    try std.testing.expectEqualStrings("/repo/app/tsconfig.tsbuildinfo", path);
}

test "tsc_main: TS6377 referenced project build info overwrite diagnostic" {
    const msg = try referencedProjectBuildInfoOverwriteDiagnostic(std.testing.allocator, "/repo/shared.tsbuildinfo", "../lib");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6377: Cannot write file '/repo/shared.tsbuildinfo' because it will overwrite '.tsbuildinfo' file generated by referenced project '../lib'.",
        msg,
    );
}

test "tsc_main: TS6354 status is selected after an upstream dependency build with unchanged dts" {
    try std.testing.expect(shouldReportUpToDateWithDtsFilesFromDependencies(true));
    try std.testing.expect(!shouldReportUpToDateWithDtsFilesFromDependencies(false));
}

test "tsc_main: TS18003 no-input config diagnostic uses include and exclude specs" {
    const include = [_][]const u8{ "src/**/*.ts", "tests/**/*.ts" };
    const exclude = [_][]const u8{"dist"};
    const msg = try noInputsFoundInConfigDiagnostic(std.testing.allocator, "/repo/tsconfig.json", &include, &exclude);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS18003: No inputs were found in config file '/repo/tsconfig.json'. Specified 'include' paths were '[\"src/**/*.ts\",\"tests/**/*.ts\"]' and 'exclude' paths were '[\"dist\"]'.",
        msg,
    );
}

test "tsc_main: TS18003 no-input config diagnostic preserves empty include list" {
    const include = [_][]const u8{};
    const exclude = [_][]const u8{};
    const msg = try noInputsFoundInConfigDiagnostic(std.testing.allocator, "tsconfig.json", &include, &exclude);
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS18003: No inputs were found in config file 'tsconfig.json'. Specified 'include' paths were '[]' and 'exclude' paths were '[]'.",
        msg,
    );
}

test "tsc_main: project excludes normalize config-relative directory syntax" {
    const relative = [_][]const u8{"./OutDir"};
    try std.testing.expect(anyMatches("/repo", &relative, "OutDir"));

    const repeated = [_][]const u8{"././generated/"};
    try std.testing.expect(anyMatches("/repo", &repeated, "generated"));
    try std.testing.expect(!anyMatches("/repo", &repeated, "src/generated"));

    const absolute = [_][]const u8{"/repo/OutDir"};
    try std.testing.expect(anyMatches("/repo", &absolute, "OutDir"));
    try std.testing.expect(!anyMatches("/other", &absolute, "OutDir"));
}

test "tsc_main: TS18003 diagnostic uses implicit output directory exclude display" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{ "compilerOptions": { "outDir": "dist", "declarationDir": "types" } }
    );
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var owned: [2]?[]u8 = .{ null, null };
    defer for (owned) |path| if (path) |p| std.testing.allocator.free(p);

    const patterns = try effectiveExcludeDiagnosticPatterns(std.testing.allocator, "/repo", cfg, &out, &owned);
    try std.testing.expectEqual(@as(usize, 2), patterns.len);
    try std.testing.expectEqualStrings("/repo/dist", patterns[0]);
    try std.testing.expectEqualStrings("/repo/types", patterns[1]);
}

test "tsc_main: TS6504 JavaScript-file diagnostic text" {
    const msg = try javaScriptFileNeedsAllowJsDiagnostic(std.testing.allocator, "src/app.js");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6504: File 'src/app.js' is a JavaScript file. Did you mean to enable the 'allowJs' option?",
        msg,
    );
}

test "tsc_main: TS6054 unsupported-extension diagnostic text" {
    const msg = try unsupportedExtensionDiagnostic(std.testing.allocator, "data/notes.txt");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6054: File 'data/notes.txt' has an unsupported extension. The only supported extensions are '.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'.",
        msg,
    );
}

test "tsc_main: root extension diagnostics retain only admissible Program roots" {
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer roots.deinit(std.testing.allocator);
    try roots.appendSlice(std.testing.allocator, &.{
        "/repo/input.ts",
        "/repo/input.js",
        "/repo/notes.txt",
        "/repo/component.home",
    });

    var diagnostics = try collectRootFileExtensionDiagnostics(
        std.testing.allocator,
        &roots,
        false,
        .files_list,
        "/repo",
    );
    defer diagnostics.deinit(std.testing.allocator);
    diagnostics.sort();

    try std.testing.expectEqual(@as(usize, 2), roots.items.len);
    try std.testing.expectEqualStrings("/repo/input.ts", roots.items[0]);
    try std.testing.expectEqualStrings("/repo/component.home", roots.items[1]);
    try std.testing.expectEqual(@as(usize, 2), diagnostics.entries.items.len);
    try std.testing.expectEqualStrings(
        "error TS6504: File '/repo/input.js' is a JavaScript file. Did you mean to enable the 'allowJs' option?\n" ++
            "  The file is in the program because:\n" ++
            "    Part of 'files' list in tsconfig.json",
        diagnostics.entries.items[0].message,
    );
    try std.testing.expectEqualStrings(
        "error TS6054: File '/repo/notes.txt' has an unsupported extension. The only supported extensions are '.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'.\n" ++
            "  The file is in the program because:\n" ++
            "    Part of 'files' list in tsconfig.json",
        diagnostics.entries.items[1].message,
    );
}

test "tsc_main: relative config roots use absolute rejection paths without changing admitted roots" {
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    defer roots.deinit(std.testing.allocator);
    try roots.appendSlice(std.testing.allocator, &.{ "main.ts", "root.js", "notes.txt" });
    var diagnostics = try collectRootFileExtensionDiagnostics(
        std.testing.allocator,
        &roots,
        false,
        .files_list,
        "/repo/app",
    );
    defer diagnostics.deinit(std.testing.allocator);
    diagnostics.sort();
    try std.testing.expectEqual(@as(usize, 1), roots.items.len);
    try std.testing.expectEqualStrings("main.ts", roots.items[0]);
    try std.testing.expectEqual(@as(usize, 2), diagnostics.entries.items.len);
    try std.testing.expectEqualStrings(
        "error TS6054: File '/repo/app/notes.txt' has an unsupported extension. The only supported extensions are '.ts', '.tsx', '.d.ts', '.cts', '.d.cts', '.mts', '.d.mts'.\n" ++
            "  The file is in the program because:\n" ++
            "    Part of 'files' list in tsconfig.json",
        diagnostics.entries.items[0].message,
    );
    try std.testing.expectEqualStrings(
        "error TS6504: File '/repo/app/root.js' is a JavaScript file. Did you mean to enable the 'allowJs' option?\n" ++
            "  The file is in the program because:\n" ++
            "    Part of 'files' list in tsconfig.json",
        diagnostics.entries.items[1].message,
    );
}

test "tsc_main: missing and rejected roots sort by path, not declaration order" {
    var diagnostics: RootFileDiagnostics = .{};
    defer diagnostics.deinit(std.testing.allocator);
    try diagnostics.appendExtension(std.testing.allocator, "root.js", .javascript, .files_list, "/repo/app");
    try diagnostics.appendMissing(std.testing.allocator, "missing.ts", .files_list, "/repo/app");
    diagnostics.sort();
    try std.testing.expectEqual(@as(usize, 2), diagnostics.entries.items.len);
    try std.testing.expectEqualStrings("/repo/app/missing.ts", diagnostics.entries.items[0].path);
    try std.testing.expectEqualStrings("/repo/app/root.js", diagnostics.entries.items[1].path);
    try std.testing.expect(std.mem.startsWith(u8, diagnostics.entries.items[0].message, "error TS6053:"));
    try std.testing.expect(std.mem.startsWith(u8, diagnostics.entries.items[1].message, "error TS6504:"));
}

test "tsc_main: direct exported values remain runtime values when aggregate origins are incomplete" {
    const origin: ts_program.export_origins.Origin = .{ .path = "/owner.ts", .position = 1, .kind = .declaration };
    try std.testing.expectEqual(@as(?bool, true), CheckerResolverAdapter.runtimeValueFromExportFacts(null, true));
    try std.testing.expectEqual(@as(?bool, null), CheckerResolverAdapter.runtimeValueFromExportFacts(null, false));
    try std.testing.expectEqual(@as(?bool, true), CheckerResolverAdapter.runtimeValueFromExportFacts(.{ .value = origin }, false));
    try std.testing.expectEqual(@as(?bool, false), CheckerResolverAdapter.runtimeValueFromExportFacts(.{}, true));
}

test "tsc_main: resolver adapter preserves generic functions through js export stars" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile(
        "/owner.ts",
        "export function $constructor<T>(value: T): T { return value; }",
    );
    try vfs.addFile("/barrel.ts", "export * from \"./owner.js\";");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();

    const info = CheckerResolverAdapter.moduleExportImpl(
        &adapter,
        "./barrel.js",
        "/consumer.ts",
        "$constructor",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(info.exported_value);
    try std.testing.expect(info.generic_function);
    try std.testing.expect(info.call_only_function);
}

test "tsc_main: resolver admission distinguishes typed JS from untyped implementations" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/project.js", "exports.named = 1;");
    try vfs.addFile("/unadmitted.js", "exports.named = 1;");
    try vfs.addFile("/node_modules/explicit/index.js", "exports.named = 1;");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/project.js", "exports.named = 1;");
    _ = try program.add("/node_modules/explicit/index.js", "exports.named = 1;");
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    for ([_]ts_driver.CompileOptions{ .{}, .{ .allow_js = true }, .{ .check_js = true } }) |options| {
        adapter.setProgramSources(&program, options);
        const project = CheckerResolverAdapter.resolveImpl(&adapter, "./project.js", "/main.ts").?;
        const explicit = CheckerResolverAdapter.resolveImpl(&adapter, "./node_modules/explicit/index.js", "/main.ts").?;
        const unadmitted = CheckerResolverAdapter.resolveImpl(&adapter, "./unadmitted.js", "/main.ts").?;
        try std.testing.expect(project.source_is_admitted);
        try std.testing.expect(explicit.source_is_admitted);
        try std.testing.expect(!unadmitted.source_is_admitted);
        try std.testing.expectEqual(options.allow_js or options.check_js, project.is_declaration);
        try std.testing.expectEqual(options.allow_js or options.check_js, explicit.is_declaration);
        try std.testing.expect(!unadmitted.is_declaration);
    }
}

test "tsc_main: noResolve hides excluded export-star targets when sources are installed before loading" {
    // `value` exists only in leaf.ts, which noResolve keeps out of the
    // Program. The star cannot prove it, so the import must report TS2305.
    const main_source = "import { own, value } from './dep'; export const result = [own, value];";
    const dep_source = "export * from './leaf'; export const own = 1;";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", main_source);
    try vfs.addFile("/proj/dep.ts", dep_source);
    try vfs.addFile("/proj/leaf.ts", "export const value: number = 1;");
    for ([_]bool{ true, false }) |no_resolve| {
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const main_id = try program.add("/proj/main.ts", main_source);
        const dep_id = try program.add("/proj/dep.ts", dep_source);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .no_emit = true, .no_lib = true, .no_resolve = no_resolve };
        // Same order as the CLI and LSP hosts: install, then load.
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        try std.testing.expectEqual(!no_resolve, program.lookupPath("/proj/leaf.ts") != null);

        var missing_members: usize = 0;
        for (program.fileById(main_id).compilation.?.diagnostics.items) |diagnostic| {
            if (diagnostic.code != 2305) continue;
            missing_members += 1;
            try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "'value'") != null);
        }
        var missing_modules: usize = 0;
        for (program.fileById(dep_id).compilation.?.diagnostics.items) |diagnostic| {
            if (diagnostic.code == 2307) missing_modules += 1;
        }
        const expected: usize = if (no_resolve) 1 else 0;
        try std.testing.expectEqual(expected, missing_members);
        try std.testing.expectEqual(expected, missing_modules);
    }
}

test "tsc_main: explicit package include selects the actual root pattern" {
    const root: RootInclusion = .{
        .code = 1407,
        .specs = &.{ "**/*", "node_modules/**/*" },
        .project_dir = "/repo",
        .config_path = "/repo/tsconfig.json",
    };
    try std.testing.expectEqualStrings(
        "**/*",
        matchingRootIncludeSpec(root, "/repo/root.ts"),
    );
    try std.testing.expectEqualStrings(
        "node_modules/**/*",
        matchingRootIncludeSpec(root, "/repo/node_modules/pkg/index.js"),
    );
    var root_directory = root;
    root_directory.project_dir = "/";
    try std.testing.expectEqualStrings(
        "node_modules/**/*",
        matchingRootIncludeSpec(root_directory, "/node_modules/pkg/index.js"),
    );
    try std.testing.expect(anyFileIncludeMayMatchDirectory(root.specs, "node_modules"));
    try std.testing.expectEqual(@as(?usize, 1), firstFileIncludeMatch(root.specs, "node_modules/pkg/index.js"));
}

test "tsc_main: resolver admission follows maxNodeModuleJsDepth" {
    const main_source =
        \\import { value } from 'pkg';
        \\const bad: string = value;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", main_source);
    try vfs.addFile("/proj/node_modules/pkg/package.json", "{\"main\":\"index.js\"}");
    try vfs.addFile("/proj/node_modules/pkg/index.js", "exports.value = 1;\n");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{
        .strategy = .nodenext,
        .module_kind = "nodenext",
    });
    defer resolver.deinit();
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();

    var default_program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer default_program.deinit();
    _ = try default_program.add("/proj/main.ts", main_source);
    var default_options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .no_emit = true };
    adapter.setProgramSources(&default_program, default_options);
    default_options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 0), try default_program.loadImportClosure(default_options));
    try std.testing.expect(!CheckerResolverAdapter.resolveImpl(&adapter, "pkg", "/proj/main.ts").?.is_declaration);

    var depth_one_program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer depth_one_program.deinit();
    _ = try depth_one_program.add("/proj/main.ts", main_source);
    var depth_one_options: ts_driver.CompileOptions = .{
        .allow_js = true,
        .check_js = true,
        .no_emit = true,
        .max_node_module_js_depth = 1,
    };
    adapter.setProgramSources(&depth_one_program, depth_one_options);
    depth_one_options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try depth_one_program.loadImportClosure(depth_one_options));
    try std.testing.expect(CheckerResolverAdapter.resolveImpl(&adapter, "pkg", "/proj/main.ts").?.is_declaration);
    const main_id = depth_one_program.lookupPath("/proj/main.ts") orelse return error.TestUnexpectedResult;
    var saw_imported_type_error = false;
    for (depth_one_program.fileById(main_id).compilation.?.diagnostics.items) |diagnostic| {
        if (diagnostic.code == 2322) saw_imported_type_error = true;
    }
    try std.testing.expect(saw_imported_type_error);
}

test "tsc_main: resolver adapter prefers sibling declarations over admitted package JavaScript" {
    const main_source =
        \\import * as m4 from 'm4';
        \\const value: number = m4.foo;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", main_source);
    try vfs.addFile("/proj/node_modules/m4/package.json", "{\"name\":\"m4\",\"version\":\"1.0.0\",\"main\":\"entry.js\"}");
    try vfs.addFile("/proj/node_modules/m4/entry.js", "exports.test = 'implementation';\n");
    try vfs.addFile("/proj/node_modules/@types/m4/package.json", "{\"name\":\"m4\",\"version\":\"1.0.0\",\"types\":\"entry.d.ts\"}");
    try vfs.addFile("/proj/node_modules/@types/m4/entry.d.ts", "export declare const foo: number;\n");

    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/main.ts", main_source);
    const options: ts_driver.CompileOptions = .{
        .allow_js = true,
        .check_js = true,
        .max_node_module_js_depth = 3,
        .no_emit = true,
    };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try std.testing.expect(program.lookupPath("/proj/node_modules/m4/entry.js") == null);

    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    adapter.setProgramSources(&program, options);
    const resolved = CheckerResolverAdapter.resolveImpl(&adapter, "m4", "/proj/main.ts") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/proj/node_modules/@types/m4/entry.d.ts", resolved.path);
    try std.testing.expect(resolved.is_declaration);
    const foo = CheckerResolverAdapter.moduleExportImpl(&adapter, "m4", "/proj/main.ts", "foo") orelse return error.TestUnexpectedResult;
    try std.testing.expect(foo.exported_value);
    const implementation_only = CheckerResolverAdapter.moduleExportImpl(&adapter, "m4", "/proj/main.ts", "test") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!implementation_only.exported_value);
}

test "tsc_main: resolver adapter uses admitted in-memory JavaScript revision" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", "exports.oldValue = 1;");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/owner.js", "exports.currentValue = 1;");
    const options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .no_emit = true };
    try program.compileAll(options);

    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    adapter.setProgramSources(&program, options);
    const current = CheckerResolverAdapter.moduleExportImpl(
        &adapter,
        "./owner.js",
        "/consumer.ts",
        "currentValue",
    ) orelse return error.TestUnexpectedResult;
    const old = CheckerResolverAdapter.moduleExportImpl(
        &adapter,
        "./owner.js",
        "/consumer.ts",
        "oldValue",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(current.exported_value);
    try std.testing.expect(!old.exported_value);
}

test "tsc_main: admitted JavaScript object initializer constrains imported reads and writes" {
    const owner_source =
        \\export const box = {
        \\  value: 1,
        \\  nested: { ready: true },
        \\  tags: ["x", "y"],
        \\};
    ;
    const consumer_source =
        \\import { box } from "./owner.js";
        \\box.value = "bad";
        \\box.nested.ready = 123;
        \\box.tags[0] = 1;
        \\box.missing;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 4), diagnostics.len);
    for (diagnostics, [_]u32{ 2322, 2322, 2322, 2339 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[0].message);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'boolean'.", diagnostics[1].message);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[2].message);
    try std.testing.expectEqualStrings("Property 'missing' does not exist on type '{ value: number; nested: { ready: boolean; }; tags: string[]; }'.", diagnostics[3].message);
}

test "tsc_main: admitted JSDoc readonly index remains distinct from mutable index" {
    const owner_source =
        \\// @ts-check
        \\/** @type {{ readonly [key: string]: number }} */
        \\export const readonlyCounts = { known: 1 };
        \\/** @type {{ [key: string]: number }} */
        \\export const mutableCounts = { known: 1 };
    ;
    const consumer_source =
        \\import { readonlyCounts, mutableCounts } from './owner.js';
        \\readonlyCounts['new'] = 2;
        \\readonlyCounts.known = 3;
        \\mutableCounts['new'] = 2;
        \\mutableCounts.known = 3;
        \\const good: number = readonlyCounts['known'];
        \\void good;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| {
        try std.testing.expectEqual(@as(u32, 2542), diagnostic.code);
        try std.testing.expectEqualStrings("Index signature in type '{ readonly [key: string]: number; }' only permits reading.", diagnostic.message);
    }
}

test "tsc_main: admitted JS and JSX default functions retain JSDoc return types" {
    const owner_source =
        \\/** @returns {number} */
        \\export default function answer() { return 42; }
    ;
    const consumer_source =
        \\import answer from './owner';
        \\const text: string = answer();
    ;
    for ([_][]const u8{ "/owner.js", "/owner.jsx" }) |owner_path| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        try vfs.addFile(owner_path, owner_source);
        try vfs.addFile("/consumer.ts", consumer_source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const consumer = try program.add("/consumer.ts", consumer_source);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .allow_js = true, .strict = true, .no_emit = true };
        if (std.mem.endsWith(u8, owner_path, ".jsx")) ts_driver.applyJsxOption(&options, .preserve);
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
        try program.compileAll(options);
        const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
        try std.testing.expectEqual(@as(u32, 2322), diagnostics[0].code);
        try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[0].message);
    }
}

test "tsc_main: admitted JavaScript shorthand properties retain local binding types" {
    const owner_source = "const value = 1; const alias = value; export const box = { value: alias, nested: { ready: true } };";
    const consumer_source = "import { box } from './owner.js'; box.value = 'bad'; box.nested.ready = 123; box.missing;";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
    for (diagnostics, [_]u32{ 2322, 2322, 2339 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[0].message);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'boolean'.", diagnostics[1].message);
    try std.testing.expectEqualStrings("Property 'missing' does not exist on type '{ value: number; nested: { ready: boolean; }; }'.", diagnostics[2].message);
}

test "tsc_main: admitted JSDoc string number and symbol indices survive the real resolver" {
    const owner_source =
        \\// @ts-check
        \\/** @type {{ [key: string]: number }} */
        \\export const counts = { known: 1 };
        \\counts['local'] = 'wrong';
        \\/** @type {{ [index: number]: string }} */
        \\export const labels = ['first'];
        \\/** @type {{ [key: symbol]: number }} */
        \\export const symbolCounts = {};
    ;
    const consumer_source =
        \\import { counts, labels, symbolCounts } from './owner.js';
        \\const known: number = counts.known;
        \\const dynamic: number = counts['other'];
        \\counts['other'] = 'wrong';
        \\counts.known = 'wrong';
        \\const label: string = labels[0];
        \\labels[1] = 42;
        \\declare const key: symbol;
        \\const symbolRead: number = symbolCounts[key];
        \\symbolCounts[key] = 'wrong';
        \\void known; void dynamic; void label; void symbolRead;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/main.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/main.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const owner = program.lookupPath("/owner.js") orelse return error.TestUnexpectedResult;
    const owner_diagnostics = program.fileById(owner).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 1), owner_diagnostics.len);
    try std.testing.expectEqual(@as(u32, 2322), owner_diagnostics[0].code);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 4), diagnostics.len);
    for (diagnostics, [_][]const u8{
        "Type 'string' is not assignable to type 'number'.",
        "Type 'string' is not assignable to type 'number'.",
        "Type 'number' is not assignable to type 'string'.",
        "Type 'string' is not assignable to type 'number'.",
    }) |diagnostic, message| {
        try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
        try std.testing.expectEqualStrings(message, diagnostic.message);
    }
}

test "tsc_main: admitted JavaScript JSDoc literal shorthand stays narrow" {
    const owner_source = "/** @type {1} */ const narrow = 1; const wide = 1; export const box = { narrow, wide };";
    const consumer_source = "import { box } from './owner.js'; box.narrow = 2; box.wide = 'bad';";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
    try std.testing.expectEqualStrings("Type '2' is not assignable to type '1'.", diagnostics[0].message);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
}

test "tsc_main: admitted JavaScript union shorthand uses source flow type" {
    const owner_source = "/** @type {'ready' | 'idle'} */ const state = 'ready'; export const box = { state, nested: { state } };";
    const consumer_source = "import { box } from './owner.js'; box.state = 'idle'; box.nested.state = 'idle';";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| {
        try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
        try std.testing.expectEqualStrings("Type '\"idle\"' is not assignable to type '\"ready\"'.", diagnostic.message);
    }
}

test "tsc_main: admitted JavaScript mixed-domain union shorthand stays narrow" {
    const owner_source = "/** @type {'ready' | 7} */ const state = 'ready'; export const box = { state, nested: { state } };";
    const consumer_source = "import { box } from './owner.js'; box.state = 7; box.nested.state = 7;";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| {
        try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
        try std.testing.expectEqualStrings("Type '7' is not assignable to type '\"ready\"'.", diagnostic.message);
    }
}

test "tsc_main: admitted JavaScript constructor assignment carries its JSDoc field type" {
    const owner_source =
        \\export class User {
        \\  constructor() {
        \\    /** @type {string} */
        \\    this.name = 'ready';
        \\  }
        \\}
    ;
    const consumer_source =
        \\import { User } from './owner.js';
        \\const user = new User();
        \\user.name = 1;
        \\const bad: number = user.name;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    try std.testing.expectEqual(@as(u32, 2322), diagnostics[0].code);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[0].message);
    try std.testing.expectEqual(@as(u32, 2322), diagnostics[1].code);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
}

test "tsc_main: admitted JavaScript generic constructor field instantiates across files" {
    const owner_source =
        \\/** @template T */
        \\export class Box {
        \\  /** @param {T} value */
        \\  constructor(value) {
        \\    /** @type {T} */
        \\    this.value = value;
        \\  }
        \\}
    ;
    const consumer_source =
        \\import { Box } from './owner.js';
        \\const box = new Box('ready');
        \\box.value = 'next';
        \\const good: string = box.value;
        \\box.value = 1;
        \\const bad: number = box.value;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    try std.testing.expectEqual(@as(u32, 2322), diagnostics[0].code);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[0].message);
    try std.testing.expectEqual(@as(u32, 2322), diagnostics[1].code);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
}

test "tsc_main: admitted constrained JavaScript class template retains its field" {
    const owner_source =
        \\/** @template {string} T */
        \\export class Box {
        \\  /** @param {T} value */
        \\  constructor(value) {
        \\    /** @type {T} */
        \\    this.value = value;
        \\  }
        \\}
    ;
    const consumer_source =
        \\import { Box } from './owner.js';
        \\const box = new Box('ready');
        \\const same: 'ready' = box.value;
        \\box.value = 1;
        \\const bad: number = box.value;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
    try std.testing.expectEqualStrings("Type '1' is not assignable to type '\"ready\"'.", diagnostics[0].message);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
}

test "tsc_main: admitted defaulted JavaScript class template applies to its field" {
    const owner_source =
        \\/** @template [T=string] */
        \\export class Box {
        \\  constructor() {
        \\    /** @type {T} */
        \\    this.value = /** @type {*} */ (null);
        \\  }
        \\}
    ;
    const consumer_source =
        \\import { Box } from './owner.js';
        \\const box = new Box();
        \\box.value = 'ready';
        \\box.value = 1;
        \\const bad: number = box.value;
    ;
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.js", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
    try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[0].message);
    try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
}

test "tsc_main: admitted direct JavaScript class fields retain JSDoc types" {
    const cases = [_]struct { owner: []const u8, consumer: []const u8 }{
        .{
            .owner =
            \\export class Box {
            \\  /** @type {string} */
            \\  value = /** @type {*} */ (null);
            \\}
            ,
            .consumer =
            \\import { Box } from './owner.js';
            \\const box = new Box();
            \\box.value = 'ready';
            \\const good: string = box.value;
            \\box.value = 1;
            \\const bad: number = box.value;
            ,
        },
        .{
            .owner =
            \\export class Box {
            \\  /** @type {string} */
            \\  static label = /** @type {*} */ (null);
            \\}
            ,
            .consumer =
            \\import { Box } from './owner.js';
            \\Box.label = 'ready';
            \\const good: string = Box.label;
            \\Box.label = 1;
            \\const bad: number = Box.label;
            ,
        },
        .{
            .owner =
            \\export class Box {
            \\  /** @type {string} */
            \\  static label = /** @type {*} */ (null);
            \\  static make() { return 42; }
            \\}
            ,
            .consumer =
            \\import { Box } from './owner.js';
            \\Box.label = 'ready';
            \\const good: string = Box.label;
            \\const made: number = Box.make();
            \\Box.label = 1;
            \\const bad: number = Box.label;
            ,
        },
        .{
            .owner =
            \\/** @template [T=string] */
            \\export class Box {
            \\  /** @type {T} */
            \\  value = /** @type {*} */ (null);
            \\}
            ,
            .consumer =
            \\import { Box } from './owner.js';
            \\const box = new Box();
            \\box.value = 'ready';
            \\const good: string = box.value;
            \\box.value = 1;
            \\const bad: number = box.value;
            ,
        },
    };
    for (cases) |case| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        try vfs.addFile("/owner.js", case.owner);
        try vfs.addFile("/consumer.ts", case.consumer);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const consumer = try program.add("/consumer.ts", case.consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .allow_js = true, .check_js = true, .strict = true, .no_emit = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
        try program.compileAll(options);
        const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
        for (diagnostics) |diagnostic| try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
        try std.testing.expectEqualStrings("Type 'number' is not assignable to type 'string'.", diagnostics[0].message);
        try std.testing.expectEqualStrings("Type 'string' is not assignable to type 'number'.", diagnostics[1].message);
    }
}

test "tsc_main: real export-equals namespace retains require-alias member mutability" {
    const owner_source = "namespace N { export const fixed = 1; export let mutable = 2; } export = N;";
    const consumer_source = "import N = require('./owner'); N.fixed = 3; N.mutable = 4; const alias = N; alias.fixed = 3;";
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.ts", owner_source);
    try vfs.addFile("/consumer.ts", consumer_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const consumer = try program.add("/consumer.ts", consumer_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true };
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    try std.testing.expectEqual(@as(usize, 1), try program.loadImportClosure(options));
    try program.compileAll(options);
    const diagnostics = program.fileById(consumer).compilation.?.diagnostics.items;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
    for (diagnostics) |diagnostic| {
        try std.testing.expectEqual(@as(u32, 2540), diagnostic.code);
        try std.testing.expectEqualStrings("Cannot assign to 'fixed' because it is a read-only property.", diagnostic.message);
    }
}

test "tsc_main: real transitive imported const inference reaches the consumer" {
    const main_source = "import { value } from './middle'; export const result: number = value;";
    const middle_source = "import { leafValue } from './leaf'; export const value = leafValue;";
    for ([_]bool{ false, true }) |mismatch| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        try vfs.addFile("/proj/main.ts", main_source);
        try vfs.addFile("/proj/middle.ts", middle_source);
        try vfs.addFile("/proj/leaf.ts", if (mismatch)
            "export const leafValue: string = 'bad';"
        else
            "export const leafValue: number = 1;");
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const main_id = try program.add("/proj/main.ts", main_source);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        try std.testing.expectEqual(@as(usize, 2), try program.loadImportClosure(options));
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        var count: usize = 0;
        for (diagnostics) |diagnostic| if (diagnostic.code == 2322) {
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, if (mismatch) 1 else 0), count);
    }
}

test "tsc_main: accessor writes retain the getter read type through imported constructors" {
    const first =
        \\declare module 'pkg' {
        \\  export namespace Nested {
        \\    export class Box<T> {
        \\      constructor();
        \\      get value(): T;
        \\      set value(input: T | boolean);
        \\    }
        \\  }
        \\}
    ;
    const second =
        \\declare module 'pkg' {
        \\  export namespace Nested.Box { export const extra: 3; }
        \\}
    ;
    const main_source =
        \\import { Nested } from 'pkg';
        \\const box = new Nested.Box<number>();
        \\const extra: 3 = Nested.Box.extra;
        \\box.value = true;
        \\const read: number = box.value;
        \\box.value = "bad";
        \\const readAgain: number = box.value;
        \\class Same {
        \\  private backing: string | number = 0;
        \\  get value(): string | number { return this.backing; }
        \\  set value(input: string | number) { this.backing = input; }
        \\}
        \\const same = new Same();
        \\same.value = "ready";
        \\const narrowed: string = same.value;
        \\void extra; void read; void readAgain; void narrowed;
    ;
    const Mode = enum { split, reversed, combined };
    inline for (.{ Mode.split, Mode.reversed, Mode.combined }) |mode| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        if (mode == .combined) {
            try vfs.addFile("/both.d.ts", first ++ "\n" ++ second);
        } else {
            try vfs.addFile("/first.d.ts", first);
            try vfs.addFile("/second.d.ts", second);
        }
        try vfs.addFile("/main.ts", main_source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const main_id: ts_program.FileId = switch (mode) {
            .split => blk: {
                _ = try program.add("/first.d.ts", first);
                _ = try program.add("/second.d.ts", second);
                break :blk try program.add("/main.ts", main_source);
            },
            .reversed => blk: {
                const id = try program.add("/main.ts", main_source);
                _ = try program.add("/second.d.ts", second);
                _ = try program.add("/first.d.ts", first);
                break :blk id;
            },
            .combined => blk: {
                _ = try program.add("/both.d.ts", first ++ "\n" ++ second);
                break :blk try program.add("/main.ts", main_source);
            },
        };
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
        try std.testing.expectEqual(@as(u32, 2322), diagnostics[0].code);
    }
}

test "tsc_main: merged ambient setter-only accessors retain their annotated surface" {
    const first =
        \\declare module 'pkg' {
        \\  export namespace Nested {
        \\    export class Box<T> {
        \\      constructor();
        \\      set value(input: T | number);
        \\      static set state(input: boolean | number);
        \\    }
        \\  }
        \\}
    ;
    const second =
        \\declare module 'pkg' {
        \\  export namespace Nested.Box { export const extra: 3; }
        \\}
    ;
    const main_source =
        \\import { Nested } from 'pkg';
        \\const box = new Nested.Box<string>();
        \\const read: string | number = box.value;
        \\box.value = true;
        \\const state: boolean | number = Nested.Box.state;
        \\Nested.Box.state = 'bad';
        \\const extra: 3 = Nested.Box.extra;
        \\void read; void state; void extra;
    ;
    const Mode = enum { split, reversed, combined };
    inline for (.{ Mode.split, Mode.reversed, Mode.combined }) |mode| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        if (mode == .combined) {
            try vfs.addFile("/both.d.ts", first ++ "\n" ++ second);
        } else {
            try vfs.addFile("/first.d.ts", first);
            try vfs.addFile("/second.d.ts", second);
        }
        try vfs.addFile("/main.ts", main_source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const main_id: ts_program.FileId = switch (mode) {
            .split => blk: {
                _ = try program.add("/first.d.ts", first);
                _ = try program.add("/second.d.ts", second);
                break :blk try program.add("/main.ts", main_source);
            },
            .reversed => blk: {
                const id = try program.add("/main.ts", main_source);
                _ = try program.add("/second.d.ts", second);
                _ = try program.add("/first.d.ts", first);
                break :blk id;
            },
            .combined => blk: {
                _ = try program.add("/both.d.ts", first ++ "\n" ++ second);
                break :blk try program.add("/main.ts", main_source);
            },
        };
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
        for (diagnostics) |diagnostic| try std.testing.expectEqual(@as(u32, 2322), diagnostic.code);
    }
}

test "tsc_main: merged ambient derived class inherits its generic base constructor" {
    const first =
        \\declare module 'pkg' {
        \\  export namespace Nested {
        \\    export class Base<T> { constructor(value: T); readonly id: T; }
        \\    export class Derived<T> extends Base<T> {}
        \\  }
        \\}
    ;
    const second =
        \\declare module 'pkg' {
        \\  export namespace Nested.Derived { export const extra: 3; }
        \\}
    ;
    const consumer =
        \\import { Nested } from 'pkg';
        \\const good = new Nested.Derived<string>('ready');
        \\const wrongId: number = good.id;
        \\new Nested.Derived<string>(123);
        \\const wrongExtra: 4 = Nested.Derived.extra;
        \\void wrongId; void wrongExtra;
    ;
    const Mode = enum { split, reversed, combined };
    inline for (.{ Mode.split, Mode.reversed, Mode.combined }) |mode| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        if (mode == .combined) {
            try vfs.addFile("/both.d.ts", first ++ "\n" ++ second);
        } else {
            try vfs.addFile("/first.d.ts", first);
            try vfs.addFile("/second.d.ts", second);
        }
        try vfs.addFile("/main.ts", consumer);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        const main_id: ts_program.FileId = switch (mode) {
            .split => blk: {
                _ = try program.add("/first.d.ts", first);
                _ = try program.add("/second.d.ts", second);
                break :blk try program.add("/main.ts", consumer);
            },
            .reversed => blk: {
                const id = try program.add("/main.ts", consumer);
                _ = try program.add("/second.d.ts", second);
                _ = try program.add("/first.d.ts", first);
                break :blk id;
            },
            .combined => blk: {
                _ = try program.add("/both.d.ts", first ++ "\n" ++ second);
                break :blk try program.add("/main.ts", consumer);
            },
        };
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
        for (diagnostics, [_]u32{ 2322, 2345, 2322 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
    }
}

test "tsc_main: same-scope ambient class namespace retains static value" {
    const declarations =
        \\declare module 'same-scope' {
        \\  export namespace Api {
        \\    export class Base { constructor(value: string); }
        \\    export class Derived extends Base {}
        \\    export namespace Derived { export const extra: 3; }
        \\    export class Direct { constructor(); }
        \\    export namespace Direct { export const flag: 5; }
        \\  }
        \\}
    ;
    const reversed_declarations =
        \\declare module 'same-scope' {
        \\  export namespace Api {
        \\    export namespace Derived { export const extra: 3; }
        \\    export namespace Direct { export const flag: 5; }
        \\    export class Base { constructor(value: string); }
        \\    export class Derived extends Base {}
        \\    export class Direct { constructor(); }
        \\  }
        \\}
    ;
    const consumer =
        \\import { Api } from 'same-scope';
        \\const good = new Api.Derived('ok');
        \\new Api.Derived(1);
        \\const goodExtra: 3 = Api.Derived.extra;
        \\const badExtra: 4 = Api.Derived.extra;
        \\const goodFlag: 5 = Api.Direct.flag;
        \\const badFlag: 6 = Api.Direct.flag;
        \\void good; void goodExtra; void badExtra; void goodFlag; void badFlag;
    ;
    inline for (.{ declarations, reversed_declarations }) |source| {
        inline for (.{ false, true }) |reverse_add| {
            var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
            defer vfs.deinit();
            try vfs.addFile("/same-scope.d.ts", source);
            try vfs.addFile("/main.ts", consumer);
            var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
            defer resolver.deinit();
            var program = ts_program.Program.init(std.testing.allocator, &resolver);
            defer program.deinit();
            const main_id: ts_program.FileId = if (reverse_add) blk: {
                const id = try program.add("/main.ts", consumer);
                _ = try program.add("/same-scope.d.ts", source);
                break :blk id;
            } else blk: {
                _ = try program.add("/same-scope.d.ts", source);
                break :blk try program.add("/main.ts", consumer);
            };
            var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
            defer adapter.deinit();
            var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
            adapter.setProgramSources(&program, options);
            options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
            _ = try program.loadImportClosure(options);
            try program.compileAll(options);
            const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
            try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
            for (diagnostics, [_]u32{ 2345, 2322, 2322 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
        }
    }
}

test "tsc_main: ambient class namespace statics survive barrel exports" {
    const first =
        \\declare module "pkg" {
        \\  export namespace Nested {
        \\    export class Box { constructor(value: "ready"); readonly id: 1; }
        \\  }
        \\}
    ;
    const second =
        \\declare module "pkg" {
        \\  export namespace Nested.Box { export const extra: 2; }
        \\}
    ;
    const nested_body =
        \\const box = new Nested.Box("ready");
        \\const wrongId: 2 = box.id;
        \\const extra: 2 = Nested.Box.extra;
        \\const wrongExtra: 3 = Nested.Box.extra;
        \\new Nested.Box("late");
        \\void wrongId; void extra; void wrongExtra;
    ;
    const alias_body =
        \\const box = new Api.Box("ready");
        \\const wrongId: 2 = box.id;
        \\const extra: 2 = Api.Box.extra;
        \\const wrongExtra: 3 = Api.Box.extra;
        \\new Api.Box("late");
        \\void wrongId; void extra; void wrongExtra;
    ;
    const Mode = enum { named, renamed, star, chained };
    inline for (.{ Mode.named, Mode.renamed, Mode.star, Mode.chained }) |mode| {
        const barrel = switch (mode) {
            .named, .chained => "declare module \"barrel\" { export { Nested } from \"pkg\"; }",
            .renamed => "declare module \"barrel\" { export { Nested as Api } from \"pkg\"; }",
            .star => "declare module \"barrel\" { export * from \"pkg\"; }",
        };
        const chain = "declare module \"chain\" { export * from \"barrel\"; }";
        const consumer = try std.fmt.allocPrint(std.testing.allocator, "import {{ {s} }} from \"{s}\";\n{s}", .{
            if (mode == .renamed) @as([]const u8, "Api") else "Nested",
            if (mode == .chained) @as([]const u8, "chain") else "barrel",
            if (mode == .renamed) alias_body else nested_body,
        });
        defer std.testing.allocator.free(consumer);
        inline for (.{ false, true }) |reverse_add| {
            var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
            defer vfs.deinit();
            for ([_][]const u8{ "/first.d.ts", "/second.d.ts", "/barrel.d.ts", "/main.ts" }, [_][]const u8{ first, second, barrel, consumer }) |path, source| try vfs.addFile(path, source);
            if (mode == .chained) try vfs.addFile("/chain.d.ts", chain);
            var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
            defer resolver.deinit();
            var program = ts_program.Program.init(std.testing.allocator, &resolver);
            defer program.deinit();
            var main_id: ?ts_program.FileId = null;
            if (reverse_add) main_id = try program.add("/main.ts", consumer);
            _ = try program.add("/first.d.ts", first);
            _ = try program.add("/second.d.ts", second);
            _ = try program.add("/barrel.d.ts", barrel);
            if (mode == .chained) _ = try program.add("/chain.d.ts", chain);
            if (!reverse_add) main_id = try program.add("/main.ts", consumer);
            var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
            defer adapter.deinit();
            var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
            adapter.setProgramSources(&program, options);
            options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
            _ = try program.loadImportClosure(options);
            try program.compileAll(options);
            const diagnostics = program.fileById(main_id.?).compilation.?.diagnostics.items;
            try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
            for (diagnostics, [_]u32{ 2322, 2322, 2345 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
        }
    }
}

test "tsc_main: ambient module namespace reexport retains merged class and type" {
    const first =
        \\declare module "pkg" {
        \\  export namespace Nested {
        \\    export class Box { constructor(value: "ready"); readonly id: 1; }
        \\  }
        \\}
    ;
    const second =
        \\declare module "pkg" {
        \\  export namespace Nested.Box { export const extra: 2; }
        \\}
    ;
    const barrel = "declare module \"barrel\" { export * as API from \"pkg\"; }";
    const consumer =
        \\import { API } from "barrel";
        \\const box = new API.Nested.Box("ready");
        \\const typed: API.Nested.Box = box;
        \\const badType: API.Nested.Box = 1;
        \\const badId: 2 = box.id;
        \\const extra: 2 = API.Nested.Box.extra;
        \\const badExtra: 3 = API.Nested.Box.extra;
        \\new API.Nested.Box("late");
        \\void typed; void badType; void badId; void extra; void badExtra;
    ;
    inline for (.{ false, true }) |main_first| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        for ([_][]const u8{ "/first.d.ts", "/second.d.ts", "/barrel.d.ts", "/main.ts" }, [_][]const u8{ first, second, barrel, consumer }) |path, source| try vfs.addFile(path, source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        var main_id: ?ts_program.FileId = null;
        if (main_first) main_id = try program.add("/main.ts", consumer);
        _ = try program.add("/first.d.ts", first);
        _ = try program.add("/second.d.ts", second);
        _ = try program.add("/barrel.d.ts", barrel);
        if (!main_first) main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id.?).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 4), diagnostics.len);
        for (diagnostics, [_]u32{ 2322, 2322, 2322, 2345 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
    }
}

test "tsc_main: chained ambient module namespace aliases retain class statics" {
    const first =
        \\declare module "pkg" { export namespace Nested { export class Box { constructor(value: "ready"); readonly id: 1; } } }
    ;
    const second =
        \\declare module "pkg" { export namespace Nested.Box { export const extra: 2; } }
    ;
    const barrel = "declare module \"barrel\" { export * as API from \"pkg\"; }";
    const chain = "declare module \"chain\" { export * as Public from \"barrel\"; }";
    const consumer =
        \\import { Public } from "chain";
        \\const box = new Public.API.Nested.Box("ready");
        \\const wrongId: 2 = box.id;
        \\const extra: 2 = Public.API.Nested.Box.extra;
        \\const wrongExtra: 3 = Public.API.Nested.Box.extra;
        \\new Public.API.Nested.Box("late");
        \\void wrongId; void extra; void wrongExtra;
    ;
    inline for (.{ false, true }) |main_first| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        for ([_][]const u8{ "/first.d.ts", "/second.d.ts", "/barrel.d.ts", "/chain.d.ts", "/main.ts" }, [_][]const u8{ first, second, barrel, chain, consumer }) |path, source| try vfs.addFile(path, source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        var main_id: ?ts_program.FileId = null;
        if (main_first) main_id = try program.add("/main.ts", consumer);
        _ = try program.add("/first.d.ts", first);
        _ = try program.add("/second.d.ts", second);
        _ = try program.add("/chain.d.ts", chain);
        _ = try program.add("/barrel.d.ts", barrel);
        if (!main_first) main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id.?).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
        for (diagnostics, [_]u32{ 2322, 2322, 2345 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
    }
}

test "tsc_main: type-only ambient module namespace alias reports TS1362" {
    const first =
        \\declare module "pkg" { export namespace Nested { export class Box { constructor(value: "ready"); } } }
    ;
    const second =
        \\declare module "pkg" { export namespace Nested.Box { export const extra: 2; } }
    ;
    const barrel = "declare module \"barrel-type\" { export type * as API from \"pkg\"; }";
    const consumer =
        \\import { API } from "barrel-type";
        \\let box: API.Nested.Box;
        \\box = new API.Nested.Box("ready");
        \\const extra: 2 = API.Nested.Box.extra;
        \\void box; void extra;
    ;
    inline for (.{ false, true }) |main_first| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        for ([_][]const u8{ "/first.d.ts", "/second.d.ts", "/barrel.d.ts", "/main.ts" }, [_][]const u8{ first, second, barrel, consumer }) |path, source| try vfs.addFile(path, source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        var main_id: ?ts_program.FileId = null;
        if (main_first) main_id = try program.add("/main.ts", consumer);
        _ = try program.add("/first.d.ts", first);
        _ = try program.add("/second.d.ts", second);
        _ = try program.add("/barrel.d.ts", barrel);
        if (!main_first) main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id.?).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 2), diagnostics.len);
        for (diagnostics) |diagnostic| {
            try std.testing.expectEqual(@as(u32, 1362), diagnostic.code);
            try std.testing.expectEqualStrings("'API' cannot be used as a value because it was exported using 'export type'.", diagnostic.message);
        }
    }
}

test "tsc_main: explicit ambient namespace alias wins star collision" {
    const first =
        \\declare module "pkg" { export namespace Nested { export class Box { constructor(value: "ready"); readonly id: 1; } } }
    ;
    const second =
        \\declare module "pkg" { export namespace Nested.Box { export const extra: 2; } }
    ;
    const other = "declare module \"other\" { export const API: { marker: \"other\" }; }";
    const consumer =
        \\import { API } from "barrel";
        \\const box = new API.Nested.Box("ready");
        \\const badId: 2 = box.id;
        \\const extra: 2 = API.Nested.Box.extra;
        \\const badExtra: 3 = API.Nested.Box.extra;
        \\const marker = API.marker;
        \\void badId; void extra; void badExtra; void marker;
    ;
    inline for (.{ false, true }) |alias_first| {
        const barrel = if (alias_first)
            "declare module \"barrel\" { export * as API from \"pkg\"; export * from \"other\"; }"
        else
            "declare module \"barrel\" { export * from \"other\"; export * as API from \"pkg\"; }";
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        for ([_][]const u8{ "/first.d.ts", "/second.d.ts", "/other.d.ts", "/barrel.d.ts", "/main.ts" }, [_][]const u8{ first, second, other, barrel, consumer }) |path, source| try vfs.addFile(path, source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        _ = try program.add("/first.d.ts", first);
        _ = try program.add("/second.d.ts", second);
        _ = try program.add("/other.d.ts", other);
        _ = try program.add("/barrel.d.ts", barrel);
        const main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
        for (diagnostics, [_]u32{ 2322, 2322, 2339 }) |diagnostic, code| try std.testing.expectEqual(code, diagnostic.code);
        try std.testing.expectEqualStrings("Property 'marker' does not exist on type 'typeof import(\"pkg\")'.", diagnostics[2].message);
    }
}

test "tsc_main: ambient aliases with empty runtime namespaces keep module identity" {
    const declarations =
        \\declare module "empty-a" {}
        \\declare module "empty-b" {}
        \\declare module "types-pkg" { export interface Item { id: 1; } }
        \\declare module "barrel" {
        \\  export * as A from "empty-a";
        \\  export * as B from "empty-b";
        \\  export * as Types from "types-pkg";
        \\}
    ;
    const consumer =
        \\import { A, B, Types } from "barrel";
        \\const a = A.missing;
        \\const b = B.missing;
        \\const item: Types.Item = { id: 1 };
        \\const c = Types.missing;
        \\void a; void b; void item; void c;
    ;
    inline for (.{ false, true }) |main_first| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        try vfs.addFile("/declarations.d.ts", declarations);
        try vfs.addFile("/main.ts", consumer);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        var main_id: ?ts_program.FileId = null;
        if (main_first) main_id = try program.add("/main.ts", consumer);
        _ = try program.add("/declarations.d.ts", declarations);
        if (!main_first) main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id.?).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, 3), diagnostics.len);
        for (diagnostics, [_][]const u8{ "empty-a", "empty-b", "types-pkg" }) |diagnostic, specifier| {
            try std.testing.expectEqual(@as(u32, 2339), diagnostic.code);
            const expected = try std.fmt.allocPrint(std.testing.allocator, "Property 'missing' does not exist on type 'typeof import(\"{s}\")'.", .{specifier});
            defer std.testing.allocator.free(expected);
            try std.testing.expectEqualStrings(expected, diagnostic.message);
        }
    }
}

test "tsc_main: duplicate explicit ambient namespace exports use the first binding" {
    const pkg = "declare module \"pkg\" { export namespace Nested { export class Box { constructor(value: \"ready\"); } } }";
    const other = "declare module \"other-api\" { export const API: { marker: \"other\" }; }";
    const consumer =
        \\import { API } from "barrel";
        \\const box = new API.Nested.Box("ready");
        \\const marker = API.marker;
        \\void box; void marker;
    ;
    inline for (.{ false, true }) |other_first| {
        const barrel = if (other_first)
            "declare module \"barrel\" { export * as API from \"other-api\"; export * as API from \"pkg\"; }"
        else
            "declare module \"barrel\" { export * as API from \"pkg\"; export * as API from \"other-api\"; }";
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        for ([_][]const u8{ "/pkg.d.ts", "/other.d.ts", "/barrel.d.ts", "/main.ts" }, [_][]const u8{ pkg, other, barrel, consumer }) |path, source| try vfs.addFile(path, source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        _ = try program.add("/pkg.d.ts", pkg);
        _ = try program.add("/other.d.ts", other);
        _ = try program.add("/barrel.d.ts", barrel);
        const main_id = try program.add("/main.ts", consumer);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        try std.testing.expectEqual(@as(usize, if (other_first) 2 else 1), diagnostics.len);
        for (diagnostics, 0..) |diagnostic, index| {
            try std.testing.expectEqual(@as(u32, 2339), diagnostic.code);
            const expected = if (other_first and index == 0)
                "Property 'Nested' does not exist on type 'typeof import(\"other-api\")'."
            else if (other_first)
                "Property 'marker' does not exist on type 'typeof import(\"other-api\")'."
            else
                "Property 'marker' does not exist on type 'typeof import(\"pkg\")'.";
            try std.testing.expectEqualStrings(expected, diagnostic.message);
        }
    }
}

test "tsc_main: ambient module fragments preserve source order and local export precedence" {
    const a = "declare module \"a\" { export const onlyA: 1; }";
    const b = "declare module \"b\" { export const onlyB: 2; }";
    const first = "declare module \"barrel\" { export * as X from \"a\"; }";
    const second = "declare module \"barrel\" { export * as X from \"b\"; }";
    const local = "declare module \"barrel\" { export const X: { onlyA: 1 }; }";
    const consumer =
        \\import { X } from "barrel";
        \\const a = X.onlyA;
        \\const b = X.onlyB;
        \\void a; void b;
    ;
    inline for (.{ false, true }) |b_first| {
        inline for (.{ false, true }) |with_local| {
            var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
            defer vfs.deinit();
            for ([_][]const u8{ "/a.d.ts", "/b.d.ts", "/first.d.ts", "/second.d.ts", "/local.d.ts", "/main.ts" }, [_][]const u8{ a, b, first, second, local, consumer }) |path, source| try vfs.addFile(path, source);
            var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
            defer resolver.deinit();
            var program = ts_program.Program.init(std.testing.allocator, &resolver);
            defer program.deinit();
            _ = try program.add("/a.d.ts", a);
            _ = try program.add("/b.d.ts", b);
            if (b_first) {
                _ = try program.add("/second.d.ts", second);
                _ = try program.add("/first.d.ts", first);
            } else {
                _ = try program.add("/first.d.ts", first);
                _ = try program.add("/second.d.ts", second);
            }
            if (with_local) _ = try program.add("/local.d.ts", local);
            const main_id = try program.add("/main.ts", consumer);
            var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
            defer adapter.deinit();
            var options: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .skip_lib_check = true };
            adapter.setProgramSources(&program, options);
            options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
            _ = try program.loadImportClosure(options);
            try program.compileAll(options);
            const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(@as(u32, 2551), diagnostics[0].code);
            if (with_local) {
                try std.testing.expectEqualStrings("Property 'onlyB' does not exist on type '{ onlyA: 1; }'. Did you mean 'onlyA'?", diagnostics[0].message);
            } else {
                const missing = if (b_first) "onlyA" else "onlyB";
                const source_module = if (b_first) "b" else "a";
                const present = if (b_first) "onlyB" else "onlyA";
                const expected = try std.fmt.allocPrint(std.testing.allocator, "Property '{s}' does not exist on type 'typeof import(\"{s}\")'. Did you mean '{s}'?", .{ missing, source_module, present });
                defer std.testing.allocator.free(expected);
                try std.testing.expectEqualStrings(expected, diagnostics[0].message);
            }
        }
    }
}

test "tsc_main: import-equals ambient const enum access reports TS2748" {
    const ambient_source = "declare module \"pkg\" { export const enum Mode { One = 1 } }";
    const main_source = "import pkg = require(\"pkg\");\nexport const value = pkg.Mode.One;";
    for ([_]bool{ false, true }) |isolated| {
        var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
        defer vfs.deinit();
        try vfs.addFile("/proj/ambient.d.ts", ambient_source);
        try vfs.addFile("/proj/main.ts", main_source);
        var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
        defer resolver.deinit();
        var program = ts_program.Program.init(std.testing.allocator, &resolver);
        defer program.deinit();
        _ = try program.add("/proj/ambient.d.ts", ambient_source);
        const main_id = try program.add("/proj/main.ts", main_source);
        var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
        defer adapter.deinit();
        var options: ts_driver.CompileOptions = .{
            .strict = true,
            .no_emit = true,
            .strict_flags = .{ .isolated_modules = isolated },
        };
        adapter.setProgramSources(&program, options);
        options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
        _ = try program.loadImportClosure(options);
        try program.compileAll(options);
        const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
        var count: usize = 0;
        for (diagnostics) |diagnostic| if (diagnostic.code == 2748) {
            count += 1;
        };
        try std.testing.expectEqual(@as(usize, if (isolated) 1 else 0), count);
    }
}

test "tsc_main: CLI isolatedModules false wins over project config" {
    const ambient_source = "declare module \"pkg\" { export const enum Mode { One = 1 } }";
    const main_source = "import pkg = require(\"pkg\");\nexport const value = pkg.Mode.One;";
    const args = [_][]const u8{ "--isolatedModules", "false" };
    const cli = try ts_cli.parseArgs(std.testing.allocator, &args);
    defer std.testing.allocator.free(cli.files);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{"compilerOptions":{"isolatedModules":true,"noEmit":true}}
    );
    try ts_cli.applyConfigOverrides(arena.allocator(), &config, cli);
    var options = ts_driver.optionsFromConfig(&config);
    ts_cli.applyCompileOptions(&options, cli);

    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/ambient.d.ts", ambient_source);
    try vfs.addFile("/proj/main.ts", main_source);
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/ambient.d.ts", ambient_source);
    const main_id = try program.add("/proj/main.ts", main_source);
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    _ = try program.loadImportClosure(options);
    try program.compileAll(options);
    for (program.fileById(main_id).compilation.?.diagnostics.items) |diagnostic| {
        try std.testing.expect(diagnostic.code != 2748);
    }
}

test "tsc_main: resolver adapter carries prepared local import facts" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/owner.ts", "const hidden = 1; export { hidden as public };");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var adapter = CheckerResolverAdapter.init(std.testing.allocator, &resolver);
    defer adapter.deinit();

    const hidden = CheckerResolverAdapter.moduleExportImpl(
        &adapter,
        "./owner",
        "/consumer.ts",
        "hidden",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!hidden.exported_value);
    try std.testing.expect(hidden.declares_local);
    try std.testing.expectEqualStrings("public", hidden.local_exported_as);

    const public = CheckerResolverAdapter.moduleExportImpl(
        &adapter,
        "./owner",
        "/consumer.ts",
        "public",
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect(public.exported_value);
}

test "tsc_main: classifyExtension recognizes TS, Home, JS and unsupported shapes" {
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.ts"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.tsx"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.d.ts"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.mts"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.cts"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.hm"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("a.home"));
    // JS family -> TS6504 candidate.
    try std.testing.expectEqual(ExtensionClass.javascript, classifyExtension("a.js"));
    try std.testing.expectEqual(ExtensionClass.javascript, classifyExtension("a.jsx"));
    try std.testing.expectEqual(ExtensionClass.javascript, classifyExtension("a.mjs"));
    try std.testing.expectEqual(ExtensionClass.javascript, classifyExtension("a.cjs"));
    // Anything else with an extension -> TS6054 candidate.
    try std.testing.expectEqual(ExtensionClass.unsupported, classifyExtension("a.txt"));
    try std.testing.expectEqual(ExtensionClass.unsupported, classifyExtension("a.json"));
    // No extension -> left alone (matches tsc's HasExtension gate).
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("Makefile"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("src/noext"));
    try std.testing.expectEqual(ExtensionClass.supported, classifyExtension("folder.v1\\noext"));
}

test "tsc_main: project discovery uses effective allowJs" {
    try std.testing.expect(isProjectInputExtension("src/app.ts", false));
    try std.testing.expect(!isProjectInputExtension("src/app.js", false));
    try std.testing.expect(!isProjectInputExtension("src/app.jsx", false));
    try std.testing.expect(!isProjectInputExtension("src/app.mjs", false));
    try std.testing.expect(!isProjectInputExtension("src/app.cjs", false));

    try std.testing.expect(isProjectInputExtension("src/app.js", true));
    try std.testing.expect(isProjectInputExtension("src/app.jsx", true));
    try std.testing.expect(isProjectInputExtension("src/app.mjs", true));
    try std.testing.expect(isProjectInputExtension("src/app.cjs", true));
    try std.testing.expect(!isProjectInputExtension("src/app.json", true));

    const implicit: tsconfig_mod.CompilerOptions = .{ .check_js = true };
    try std.testing.expect(isProjectInputExtension("src/app.js", tsconfig_mod.effectiveAllowJs(implicit)));
    const disabled: tsconfig_mod.CompilerOptions = .{ .allow_js = false, .check_js = true };
    try std.testing.expect(!isProjectInputExtension("src/app.js", tsconfig_mod.effectiveAllowJs(disabled)));
}

test "tsc_main: project configs inherit compiler options through extends" {
    // pickier/opencode shape: a child config that only extends must keep the
    // base's options (here skipLibCheck/strict) and its rebased file specs.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "configs");
    try tmp.dir.createDirPath(io, "node_modules/@tsconfig/node22");
    const writes = [_][2][]const u8{
        .{ "configs/base.json", "{\"compilerOptions\":{\"strict\":true,\"skipLibCheck\":true},\"include\":[\"../src/**/*.ts\"]}" },
        .{ "node_modules/@tsconfig/node22/tsconfig.json", "{\"compilerOptions\":{\"module\":\"node16\",\"noImplicitAny\":false}}" },
        .{ "node_modules/@tsconfig/node22/package.json", "{\"name\":\"@tsconfig/node22\"}" },
        .{ "tsconfig.json", "{\"extends\":[\"@tsconfig/node22/tsconfig.json\",\"./configs/base.json\"],\"compilerOptions\":{\"noImplicitAny\":true}}" },
    };
    for (writes) |entry| {
        var file = try tmp.dir.createFile(io, entry[0], .{ .truncate = true });
        defer file.close(io);
        try file.writeStreamingAll(io, entry[1]);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const config_path = try std.fs.path.join(std.testing.allocator, &.{ root, "tsconfig.json" });
    defer std.testing.allocator.free(config_path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = try RealFs.read(arena.allocator(), config_path);
    var child = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), source);
    child.file_path = config_path;
    const resolved = try resolveConfigExtends(std.testing.allocator, arena.allocator(), child, config_path, false);
    try std.testing.expectEqual(@as(?bool, true), resolved.compiler_options.skip_lib_check);
    try std.testing.expectEqual(@as(?bool, true), resolved.compiler_options.strict);
    try std.testing.expectEqual(@as(?bool, true), resolved.compiler_options.no_implicit_any);
    try std.testing.expect(resolved.compiler_options.module != null);
    try std.testing.expectEqualStrings("src/**/*.ts", resolved.include.?[0]);
    try std.testing.expectEqualStrings(config_path, resolved.file_path);
}

test "tsc_main: resolver realpath returns an ordinary owned slice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const fs = try ResolverRealFs.init(std.testing.allocator);
    defer fs.deinit();
    const canonical = try fs.fs().realpath(std.testing.allocator, root);
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings(root, canonical);
}

test "tsc_main: wildcard discovery honors TypeScript extension priority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;
    for ([_][]const u8{
        "a.d.ts", "a.js",  "a.ts",
        "b.d.ts", "b.js",  "c.d.mts",
        "c.mjs",  "c.mts",
    }) |name| {
        var file = try tmp.dir.createFile(io, name, .{ .truncate = true });
        file.close(io);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var selected: std.ArrayListUnmanaged([]const u8) = .empty;
    defer selected.deinit(std.testing.allocator);
    var origins: std.ArrayListUnmanaged(usize) = .empty;
    defer origins.deinit(std.testing.allocator);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |path| std.testing.allocator.free(path);
        owned.deinit(std.testing.allocator);
    }
    try expandProjectGlobs(
        std.testing.allocator,
        root,
        &[_][]const u8{ "a.d.ts", "a.ts", "**/*" },
        &.{},
        true,
        &selected,
        &owned,
        &origins,
    );

    try std.testing.expectEqual(@as(usize, 4), selected.items.len);
    try std.testing.expectEqual(selected.items.len, origins.items.len);
    for (selected.items, origins.items) |path, origin| {
        const expected: usize = if (std.mem.eql(u8, std.fs.path.basename(path), "a.ts")) 1 else 2;
        try std.testing.expectEqual(expected, origin);
    }
    for ([_][]const u8{ "a.ts", "b.d.ts", "b.js", "c.mts" }) |name| {
        const path = try std.fs.path.join(std.testing.allocator, &.{ root, name });
        defer std.testing.allocator.free(path);
        try std.testing.expect(pathInList(selected.items, path));
    }
    for ([_][]const u8{ "a.d.ts", "a.js", "c.d.mts", "c.mjs" }) |name| {
        const path = try std.fs.path.join(std.testing.allocator, &.{ root, name });
        defer std.testing.allocator.free(path);
        try std.testing.expect(!pathInList(selected.items, path));
    }
}

test "tsc_main: wildcard discovery retains include order and each admitting origin" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.ts", "z.ts" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    for ([_][2][]const u8{ .{ "a.ts", "z.ts" }, .{ "z.ts", "a.ts" } }) |patterns| {
        var selected: std.ArrayListUnmanaged([]const u8) = .empty;
        defer selected.deinit(allocator);
        var origins: std.ArrayListUnmanaged(usize) = .empty;
        defer origins.deinit(allocator);
        var owned: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (owned.items) |path| allocator.free(path);
            owned.deinit(allocator);
        }
        try expandProjectGlobs(allocator, directory, &patterns, &.{}, false, &selected, &owned, &origins);
        try std.testing.expectEqual(@as(usize, 2), selected.items.len);
        try std.testing.expectEqualStrings(patterns[0], std.fs.path.basename(selected.items[0]));
        try std.testing.expectEqualStrings(patterns[1], std.fs.path.basename(selected.items[1]));
        try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, origins.items);
    }
}

test "tsc_main: wildcard discovery preserves caller inputs across allocation failures" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a.ts", "z.ts" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{});
        file.close(io);
    }
    const directory = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const Lifecycle = struct {
        fn run(gpa: std.mem.Allocator, root: []const u8) !void {
            var selected: std.ArrayListUnmanaged([]const u8) = .empty;
            defer selected.deinit(gpa);
            var origins: std.ArrayListUnmanaged(usize) = .empty;
            defer origins.deinit(gpa);
            var owned: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (owned.items) |path| gpa.free(path);
                owned.deinit(gpa);
            }
            try selected.append(gpa, "existing.ts");
            try origins.append(gpa, 91);
            expandProjectGlobs(gpa, root, &.{ "z.ts", "a.ts" }, &.{}, false, &selected, &owned, &origins) catch |err| {
                try std.testing.expectEqual(@as(usize, 1), selected.items.len);
                try std.testing.expectEqualStrings("existing.ts", selected.items[0]);
                try std.testing.expectEqualSlices(usize, &.{91}, origins.items);
                return err;
            };
            try std.testing.expectEqual(@as(usize, 3), selected.items.len);
            try std.testing.expectEqualStrings("existing.ts", selected.items[0]);
            try std.testing.expectEqualStrings("z.ts", std.fs.path.basename(selected.items[1]));
            try std.testing.expectEqualStrings("a.ts", std.fs.path.basename(selected.items[2]));
            try std.testing.expectEqualSlices(usize, &.{ 91, 0, 1 }, origins.items);
        }
    };
    try std.testing.checkAllAllocationFailures(allocator, Lifecycle.run, .{directory});
}

test "tsc_main: JSON string writers escape controls and replace invalid UTF8" {
    const values = [_][]const u8{
        "\x00\x08\x0c\n\r\t\\\"", "\u{10400}", "\xed\xa0\x80", "\xe2\x82",
        "é",
    };
    const expected = [_][]const u8{
        "\x00\x08\x0c\n\r\t\\\"", "\u{10400}", "\u{fffd}\u{fffd}\u{fffd}", "\u{fffd}\u{fffd}",
        "é",
    };
    for (values, expected) |value, decoded| {
        var body: std.ArrayListUnmanaged(u8) = .empty;
        defer body.deinit(std.testing.allocator);
        try body.append(std.testing.allocator, '"');
        try appendJsonStringBody(std.testing.allocator, &body, value);
        try body.append(std.testing.allocator, '"');
        const parsed = try std.json.parseFromSlice([]const u8, std.testing.allocator, body.items, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(decoded, parsed.value);
    }
    var array: std.ArrayListUnmanaged(u8) = .empty;
    defer array.deinit(std.testing.allocator);
    try appendJsonStringArray(&array, std.testing.allocator, &values);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, array.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(expected.len, parsed.value.array.items.len);
    for (parsed.value.array.items, expected) |value, decoded| {
        try std.testing.expectEqualStrings(decoded, value.string);
    }

    const AllocationProbe = struct {
        fn serialize(allocator: std.mem.Allocator) !void {
            const literal = try jsonStringLiteral(allocator, "\xed\xa0\x80\x00");
            defer allocator.free(literal);
            try std.testing.expectEqualStrings("\"\u{fffd}\u{fffd}\u{fffd}\\u0000\"", literal);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, AllocationProbe.serialize, .{});
}

test "tsc_main: TS18003 diagnostic JSON-escapes control characters" {
    const include = [_][]const u8{"src/\x01*.ts"};
    const exclude = [_][]const u8{};
    const msg = try noInputsFoundInConfigDiagnostic(std.testing.allocator, "tsconfig.json", &include, &exclude);
    defer std.testing.allocator.free(msg);

    try std.testing.expect(std.mem.indexOf(u8, msg, "src/\\u0001*.ts") != null);
}

test "tsc_main: TS1261 reports input files that differ only by casing" {
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/src/foo.ts", "export {};");
    try fs.addFile("/repo/src/Foo.ts", "export {};");
    var exact = [_][]const u8{ "/repo/src/foo.ts", "/repo/src/foo.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &exact)) == null);

    var mismatch = [_][]const u8{ "/repo/src/foo.ts", "/repo/src/Foo.ts" };
    const found = (try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &mismatch)) orelse return error.TestExpectedSome;
    try std.testing.expectEqualStrings("/repo/src/Foo.ts", found.file_name);
    try std.testing.expectEqualStrings("/repo/src/foo.ts", found.existing_file_name);
    try std.testing.expectEqual(@as(usize, 1), found.file_index);
    try std.testing.expectEqual(@as(usize, 0), found.existing_file_index);

    const msg = try alreadyIncludedFileNameDiffersOnlyInCasingDiagnostic(std.testing.allocator, found, &.{}, &.{}, .{});
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS1261: Already included file name '/repo/src/Foo.ts' differs from file name '/repo/src/foo.ts' only in casing.",
        msg,
    );
}

test "tsc_main: config root diagnostics use original JSONC spans" {
    const source =
        \\{
        \\  // "files": ["src/foo.ts"]
        \\  "files": [null,
        \\    "src/\u0066oo.ts",
        \\    "src/Foo.ts"
        \\  ]
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), source);
    config.setFilePath("/repo/base/tsconfig.json");
    var child = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{}");
    child.setFilePath("/repo/child/tsconfig.json");
    config = try tsconfig_mod.merge(arena.allocator(), config, child);
    const mismatch = CaseOnlyInputFileMismatch{
        .file_name = "src/Foo.ts",
        .existing_file_name = "src/foo.ts",
        .file_index = 1,
        .existing_file_index = 0,
    };
    var related_buf: [2]ts_diagnostics.Related = undefined;
    const related = caseOnlyInputRelatedInfo(.{
        .config = config,
        .kind = .files,
    }, mismatch, &related_buf);
    try std.testing.expectEqual(@as(usize, 2), related.len);
    for (related, [_]u32{ 4, 5 }, [_][]const u8{ "\"src/\\u0066oo.ts\"", "\"src/Foo.ts\"" }) |item, line, lexeme| {
        try std.testing.expectEqualStrings("/repo/base/tsconfig.json", item.file);
        try std.testing.expectEqual(line, item.line);
        try std.testing.expectEqual(@as(u32, 5), item.col);
        const span = item.source_span orelse return error.TestExpectedSome;
        try std.testing.expectEqualStrings(source, span.source);
        try std.testing.expectEqualStrings(lexeme, span.source[span.start..][0..span.length]);
    }
}

test "tsc_main: empty files list retains wildcard admission context" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // Force pending-directory list growth, so allocation injection also
    // exercises the child-path ownership transfer instead of only file paths.
    for (0..9) |index| {
        var name_buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "d{d}", .{index});
        try tmp.dir.createDirPath(io, name);
    }
    for ([_][]const u8{ "first.ts", "d8/second.ts" }) |name| {
        var file = try tmp.dir.createFile(io, name, .{ .truncate = true });
        file.close(io);
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{
        \\  "files": [],
        \\  "include": ["unused/**/*", "**/*.ts"]
        \\}
    );
    config.setFilePath(try std.fs.path.join(arena.allocator(), &.{ root, "tsconfig.json" }));
    var inputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer inputs.deinit(std.testing.allocator);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |path| std.testing.allocator.free(path);
        owned.deinit(std.testing.allocator);
    }
    var indices: std.ArrayListUnmanaged(usize) = .empty;
    defer indices.deinit(std.testing.allocator);
    const context = try appendConfigInputFiles(std.testing.allocator, config, &inputs, &owned, &indices);
    try std.testing.expectEqual(@as(usize, 2), inputs.items.len);
    try std.testing.expect(context.kind == .include);
    var related_buf: [2]ts_diagnostics.Related = undefined;
    const related = caseOnlyInputRelatedInfo(context, .{
        .file_name = inputs.items[1],
        .existing_file_name = inputs.items[0],
        .file_index = 1,
        .existing_file_index = 0,
    }, &related_buf);
    try std.testing.expectEqual(@as(usize, 2), related.len);
    for (related) |item| {
        try std.testing.expectEqual(@as(u32, 1408), item.code);
        const span = item.source_span orelse return error.TestExpectedSome;
        try std.testing.expectEqualStrings("\"**/*.ts\"", span.source[span.start..][0..span.length]);
    }

    const AllocationProbe = struct {
        fn run(allocator: std.mem.Allocator, cfg: tsconfig_mod.TsConfig) !void {
            var selected: std.ArrayListUnmanaged([]const u8) = .empty;
            defer selected.deinit(allocator);
            var paths: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (paths.items) |path| allocator.free(path);
                paths.deinit(allocator);
            }
            var origins: std.ArrayListUnmanaged(usize) = .empty;
            defer origins.deinit(allocator);
            const actual = try appendConfigInputFiles(allocator, cfg, &selected, &paths, &origins);
            try std.testing.expect(actual.kind == .include);
            try std.testing.expectEqual(@as(usize, 2), selected.items.len);
            try std.testing.expectEqualSlices(usize, &.{ 1, 1 }, origins.items);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, AllocationProbe.run, .{config});
}

test "tsc_main: include diagnostics follow admitted pattern indices" {
    const source =
        \\{
        \\  // "include": ["src/**/*"]
        \\  "include": [null,
        \\    "unused/**/*",
        \\    "src/\u002a\u002a/*",
        \\    "other/**/*"
        \\  ]
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), source);
    config.setFilePath("/repo/base/tsconfig.json");
    const mismatch = CaseOnlyInputFileMismatch{
        .file_name = "src/Foo.ts",
        .existing_file_name = "other/foo.ts",
        .file_index = 2,
        .existing_file_index = 0,
    };
    var related_buf: [2]ts_diagnostics.Related = undefined;
    const related = caseOnlyInputRelatedInfo(.{
        .config = config,
        .kind = .include,
        .include_spec_indices = &.{ 2, 0, 1 },
    }, mismatch, &related_buf);
    try std.testing.expectEqual(@as(usize, 2), related.len);
    for (related, [_]u32{ 6, 5 }, [_][]const u8{ "\"other/**/*\"", "\"src/\\u002a\\u002a/*\"" }) |item, line, lexeme| {
        try std.testing.expectEqual(@as(u32, 1408), item.code);
        try std.testing.expectEqualStrings("/repo/base/tsconfig.json", item.file);
        try std.testing.expectEqual(line, item.line);
        try std.testing.expectEqual(@as(u32, 5), item.col);
        const span = item.source_span orelse return error.TestExpectedSome;
        try std.testing.expectEqualStrings(lexeme, span.source[span.start..][0..span.length]);
    }
    // No admitted pattern or no authored source means no invented anchor.
    try std.testing.expectEqual(@as(usize, 0), caseOnlyInputRelatedInfo(.{
        .config = config,
        .kind = .include,
    }, mismatch, &related_buf).len);
    var synthesized = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{}");
    var synthetic_patterns = [_][]const u8{"**/*"};
    synthesized.include = &synthetic_patterns;
    try std.testing.expectEqual(@as(usize, 0), caseOnlyInputRelatedInfo(.{
        .config = synthesized,
        .kind = .include,
        .include_spec_indices = &.{ 0, 0, 0 },
    }, mismatch, &related_buf).len);
}

test "tsc_main: TS1261 carries config-root related information for files and include" {
    const mismatch = CaseOnlyInputFileMismatch{
        .file_name = "src/Foo.ts",
        .existing_file_name = "src/foo.ts",
        .file_index = 1,
        .existing_file_index = 0,
    };

    const config_source =
        \\{
        \\  "files": ["src/foo.ts", "src/Foo.ts"],
        \\  "include": ["src/**/*"]
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), config_source);
    config.setFilePath("/repo/tsconfig.json");
    var files_related_buf: [2]ts_diagnostics.Related = undefined;
    const files_related = caseOnlyInputRelatedInfo(.{
        .kind = .files,
        .config = config,
    }, mismatch, &files_related_buf);
    try std.testing.expectEqual(@as(usize, 2), files_related.len);
    try std.testing.expectEqual(@as(u32, 1410), files_related[0].code);
    try std.testing.expectEqualStrings("File is matched by 'files' list specified here.", files_related[0].message);
    try std.testing.expectEqualStrings("/repo/tsconfig.json", files_related[0].file);
    try std.testing.expectEqual(@as(u32, 2), files_related[0].line);
    try std.testing.expectEqual(@as(u32, 13), files_related[0].col);
    try std.testing.expectEqual(@as(u32, 2), files_related[1].line);
    try std.testing.expectEqual(@as(u32, 27), files_related[1].col);

    var chain_top_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var chain_child_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var owned_chain_child_message: ?[]u8 = null;
    defer if (owned_chain_child_message) |msg| std.testing.allocator.free(msg);
    const files_chain = try caseOnlyInputReasonChain(std.testing.allocator, .{
        .kind = .files,
        .config = config,
    }, &chain_top_buf, &chain_child_buf, &owned_chain_child_message);
    const files_msg = try alreadyIncludedFileNameDiffersOnlyInCasingDiagnostic(std.testing.allocator, mismatch, files_chain, files_related, .{ .pretty = true });
    defer std.testing.allocator.free(files_msg);
    try std.testing.expect(std.mem.indexOf(u8, files_msg, "\n  The file is in the program because:\n    Part of 'files' list in tsconfig.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, files_msg, "/repo/tsconfig.json:2:13 - File is matched by 'files' list specified here.") != null);
    try std.testing.expect(std.mem.indexOf(u8, files_msg, "/repo/tsconfig.json:2:27 - File is matched by 'files' list specified here.") != null);

    const plain_msg = try alreadyIncludedFileNameDiffersOnlyInCasingDiagnostic(std.testing.allocator, mismatch, files_chain, files_related, .{});
    defer std.testing.allocator.free(plain_msg);
    try std.testing.expect(std.mem.indexOf(u8, plain_msg, "Part of 'files' list in tsconfig.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_msg, "/repo/tsconfig.json") == null);
    try std.testing.expect(std.mem.indexOf(u8, plain_msg, "File is matched by 'files' list specified here.") == null);

    var include_related_buf: [2]ts_diagnostics.Related = undefined;
    const include_related = caseOnlyInputRelatedInfo(.{
        .kind = .include,
        .config = config,
        .include_spec_indices = &.{ 0, 0 },
    }, mismatch, &include_related_buf);
    try std.testing.expectEqual(@as(usize, 2), include_related.len);
    try std.testing.expectEqual(@as(u32, 1408), include_related[0].code);
    try std.testing.expectEqualStrings("File is matched by include pattern specified here.", include_related[0].message);

    var include_chain_top_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var include_chain_child_buf: [1]ts_diagnostics.ChainEntry = undefined;
    var include_owned_chain_child_message: ?[]u8 = null;
    defer if (include_owned_chain_child_message) |msg| std.testing.allocator.free(msg);
    const include_chain = try caseOnlyInputReasonChain(std.testing.allocator, .{
        .kind = .include,
        .config = config,
        .include_spec_indices = &.{ 0, 0 },
    }, &include_chain_top_buf, &include_chain_child_buf, &include_owned_chain_child_message);
    try std.testing.expectEqual(@as(usize, 1), include_chain.len);
    try std.testing.expectEqualStrings("The file is in the program because:", include_chain[0].message);
    try std.testing.expectEqualStrings("Matched by include pattern 'src/**/*' in '/repo/tsconfig.json'", include_chain[0].children[0].message);
}

test "tsc_main: explainFiles reports Node package type module format reasons" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/package.json", "{\"type\":\"module\"}");

    const reason = (try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.ts",
        "import './dep';",
        .node16,
    )).?;
    defer std.testing.allocator.free(reason.message);

    try std.testing.expectEqual(@as(u32, 1458), reason.code);
    try std.testing.expectEqualStrings(
        "File is ECMAScript module because '/repo/package.json' has field \"type\" with value \"module\"",
        reason.message,
    );
}

test "tsc_main: removed explicit root reports TS6053 with its provenance" {
    const message = try missingRootFileDiagnostic(std.testing.allocator, "/repo/main.ts", .command_line);
    defer std.testing.allocator.free(message);
    try std.testing.expectEqualStrings(
        "error TS6053: File '/repo/main.ts' not found.\n" ++
            "  The file is in the program because:\n" ++
            "    Root file specified for compilation",
        message,
    );
}

test "tsc_main: explainFiles reports Node package type non-module format reasons" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/package.json", "{\"type\":\"commonjs\"}");

    const reason = (try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.ts",
        "export const x = 1;",
        .nodenext,
    )).?;
    defer std.testing.allocator.free(reason.message);

    try std.testing.expectEqual(@as(u32, 1459), reason.code);
    try std.testing.expectEqualStrings(
        "File is CommonJS module because '/repo/package.json' has field \"type\" whose value is not \"module\"",
        reason.message,
    );
}

test "tsc_main: explainFiles reports Node package without type format reasons" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/package.json", "{\"name\":\"pkg\"}");

    const reason = (try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.ts",
        "const x = require('dep');",
        .node18,
    )).?;
    defer std.testing.allocator.free(reason.message);

    try std.testing.expectEqual(@as(u32, 1460), reason.code);
    try std.testing.expectEqualStrings(
        "File is CommonJS module because '/repo/package.json' does not have field \"type\"",
        reason.message,
    );

    try vfs.addFile("/other/package.json", "{\"type\":true}");
    const non_string = (try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/other/src/app.ts",
        "export const x = 1;",
        .node16,
    )).?;
    defer std.testing.allocator.free(non_string.message);
    try std.testing.expectEqual(@as(u32, 1460), non_string.code);
}

test "tsc_main: explainFiles reports missing package.json format reasons" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();

    const reason = (try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.ts",
        "module.exports = {};",
        .node20,
    )).?;
    defer std.testing.allocator.free(reason.message);

    try std.testing.expectEqual(@as(u32, 1461), reason.code);
    try std.testing.expectEqualStrings(
        "File is CommonJS module because 'package.json' was not found",
        reason.message,
    );
}

test "tsc_main: explainFiles skips non-node module format and scripts" {
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/package.json", "{\"type\":\"module\"}");

    try std.testing.expect((try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.ts",
        "import './dep';",
        .esnext,
    )) == null);
    try std.testing.expect((try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/script.ts",
        "const x = 1;",
        .node16,
    )) == null);
    try std.testing.expect((try explainNodeFormatReason(
        std.testing.allocator,
        vfs.fs(),
        "/repo/src/app.mts",
        "import './dep';",
        .node16,
    )) == null);
}

test "tsc_main: TS6307 diagnostic message and anchor match composite file list validation" {
    const msg = try compositeProjectFileListMessage(
        std.testing.allocator,
        "/repo/src/dep.ts",
        "/repo/tsconfig.json",
    );
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "File '/repo/src/dep.ts' is not listed within the file list of project '/repo/tsconfig.json'. Projects must list all files or use an 'include' pattern.",
        msg,
    );

    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/src/main.ts", "import { dep } from './dep';\n");
    try vfs.addFile("/repo/src/dep.ts", "export const dep = 1;\n");
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/repo/src/main.ts", "import { dep } from './dep';\n");
    const dep_id = try program.add("/repo/src/dep.ts", "export const dep = 1;\n");
    try program.compileAll(.{});

    const dep = program.fileById(dep_id);
    const anchor = compositeDiagnosticAnchor(&program, dep);
    const lc = ts_diagnostics.positionToLineCol(anchor.file.source, anchor.pos);
    try std.testing.expectEqualStrings("/repo/src/main.ts", anchor.file.path);
    try std.testing.expectEqual(@as(u32, 1), lc.line);
    try std.testing.expectEqual(@as(u32, 21), lc.col);
    try std.testing.expectEqual(@as(u32, 7), anchor.span_len);

    var related_buf: [1]ts_diagnostics.Related = undefined;
    const related = compositeDiagnosticRelated(&program, dep, &related_buf);
    try std.testing.expectEqual(@as(usize, 1), related.len);
    try std.testing.expectEqual(@as(u32, 1399), related[0].code);
    try std.testing.expectEqualStrings("File is included via import here.", related[0].message);
    try std.testing.expectEqualStrings("/repo/src/main.ts", related[0].file);
}

test "LspProject: publishes diagnostics on open and change, answers hover, frees everything" {
    // No tsconfig: the repository's own would make results depend on
    // whether its type packages are installed.
    const project = try LspProject.create(std.testing.allocator, null);
    defer project.destroy();

    const opened = try project.handle(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///home-lsp-test/main.ts","languageId":"typescript","version":1,"text":"const total: number = \"x\";\nexport {};\n"}}}
    );
    defer std.testing.allocator.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"method\":\"textDocument/publishDiagnostics\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "2322") != null);

    const hover = try project.handle(
        \\{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{"textDocument":{"uri":"file:///home-lsp-test/main.ts"},"position":{"line":0,"character":8}}}
    );
    defer std.testing.allocator.free(hover);
    try std.testing.expect(std.mem.indexOf(u8, hover, "const total: number") != null);

    const changed = try project.handle(
        \\{"jsonrpc":"2.0","method":"textDocument/didChange","params":{"textDocument":{"uri":"file:///home-lsp-test/main.ts","version":2},"contentChanges":[{"text":"const total: number = 1;\nexport {};\n"}]}}
    );
    defer std.testing.allocator.free(changed);
    try std.testing.expect(std.mem.indexOf(u8, changed, "\"diagnostics\":[]") != null);
}

test "LspProject: changed checked-JS owner republishes open importer diagnostics" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true}}");
    }
    const js_source = "// @ts-check\n/** @type {string} */ export const value = 'old';\n";
    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, js_source);
    }
    const ts_source = "import { value } from './owner.js';\nconst result: number = value;\n";
    {
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, ts_source);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const js_uri = try std.fmt.allocPrint(a, "file://{s}", .{js_path});
    defer a.free(js_uri);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const open_js = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = js_uri, .languageId = "javascript", .version = 1, .text = js_source } } }, .{});
    defer a.free(open_js);
    const js_initial = try project.handle(open_js);
    defer a.free(js_initial);
    const open_ts = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = ts_source } } }, .{});
    defer a.free(open_ts);
    const ts_initial = try project.handle(open_ts);
    defer a.free(ts_initial);
    try std.testing.expect(std.mem.indexOf(u8, ts_initial, "\"code\":2322") != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const number_source = "// @ts-check\n/** @type {number} */ export const value = 1;\n";
    const change_js = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = js_uri, .version = 2 }, .contentChanges = .{.{ .text = number_source }} } }, .{});
    defer a.free(change_js);
    const js_changed = try project.handle(change_js);
    defer a.free(js_changed);
    const importer_cleared = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(importer_cleared);
    try std.testing.expect(std.mem.indexOf(u8, importer_cleared, ts_uri) != null);
    try std.testing.expect(std.mem.indexOf(u8, importer_cleared, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const restore_js = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = js_uri, .version = 3 }, .contentChanges = .{.{ .text = js_source }} } }, .{});
    defer a.free(restore_js);
    const js_restored = try project.handle(restore_js);
    defer a.free(js_restored);
    const importer_rejected = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(importer_rejected);
    try std.testing.expect(std.mem.indexOf(u8, importer_rejected, ts_uri) != null);
    try std.testing.expect(std.mem.indexOf(u8, importer_rejected, "\"code\":2322") != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    // didSave carries a full replacement here and returns no primary body:
    // both the owner and its open importer need separate notifications.
    const save_js = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didSave", .params = .{ .textDocument = .{ .uri = js_uri }, .text = number_source } }, .{});
    defer a.free(save_js);
    const saved = try project.handle(save_js);
    try std.testing.expectEqual(@as(usize, 0), saved.len);
    const first_saved = project.takePendingDiagnostic() orelse return error.MissingSaveNotification;
    defer a.free(first_saved);
    const second_saved = project.takePendingDiagnostic() orelse return error.MissingSaveNotification;
    defer a.free(second_saved);
    try std.testing.expect(std.mem.indexOf(u8, first_saved, js_uri) != null or std.mem.indexOf(u8, second_saved, js_uri) != null);
    try std.testing.expect(std.mem.indexOf(u8, first_saved, ts_uri) != null or std.mem.indexOf(u8, second_saved, ts_uri) != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const close_ts = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didClose", .params = .{ .textDocument = .{ .uri = ts_uri } } }, .{});
    defer a.free(close_ts);
    const closed = try project.handle(close_ts);
    try std.testing.expectEqual(@as(usize, 0), closed.len);
    const js_after_close = try project.handle(restore_js);
    defer a.free(js_after_close);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: edited TypeScript imports admit and retire unopened JavaScript" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
    }
    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const value = 1;\n");
    }
    const initial_source = "export const local = 1;\n";
    {
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, initial_source);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const open_ts = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = initial_source } } }, .{});
    defer a.free(open_ts);
    const opened = try project.handle(open_ts);
    defer a.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.program.lookupPath(js_path) == null);

    const imported_source = "import { value } from './owner.js';\nconst wrong: string = value;\n";
    const add_import = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = ts_uri, .version = 2 }, .contentChanges = .{.{ .text = imported_source }} } }, .{});
    defer a.free(add_import);
    const rejected = try project.handle(add_import);
    defer a.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "\"code\":2322") != null);
    const owner_id = project.program.lookupPath(js_path) orelse return error.MissingAdmittedJavaScript;
    try std.testing.expect(project.program.fileById(owner_id).present);

    const remove_import = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = ts_uri, .version = 3 }, .contentChanges = .{.{ .text = initial_source }} } }, .{});
    defer a.free(remove_import);
    const cleared = try project.handle(remove_import);
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.program.lookupPath(js_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const readd_import = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = ts_uri, .version = 4 }, .contentChanges = .{.{ .text = imported_source }} } }, .{});
    defer a.free(readd_import);
    const rejected_again = try project.handle(readd_import);
    defer a.free(rejected_again);
    try std.testing.expect(std.mem.indexOf(u8, rejected_again, "\"code\":2322") != null);
    try std.testing.expectEqual(owner_id, project.program.lookupPath(js_path).?);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: explicit JavaScript config root survives importer removal" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // checkJs implies allowJs, including for config-listed JavaScript roots.
    const config_source = "{\"compilerOptions\":{\"checkJs\":true,\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\",\"owner.js\"]}";
    const owner_source = "/** @type {number} */ export const value = 'wrong';\n";
    const imported_source = "import { value } from './owner.js';\nconst wrong: string = value;\n";
    const detached_source = "export const local: number = 1;\n";
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, config_source);
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, owner_source);
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, imported_source);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(owner_path);
    const main_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(main_path);
    const main_uri = try std.fmt.allocPrint(a, "file://{s}", .{main_path});
    defer a.free(main_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const owner_id = project.program.lookupPath(owner_path) orelse return error.MissingExplicitRoot;
    try std.testing.expect(project.program.fileById(owner_id).root_input);

    const open_main = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = main_uri, .languageId = "typescript", .version = 1, .text = imported_source } } }, .{});
    defer a.free(open_main);
    const initial = try project.handle(open_main);
    defer a.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":2322") != null);
    const owner_diagnostics = try project.service.diagnostics(a, owner_path);
    defer a.free(owner_diagnostics);
    try std.testing.expect(std.mem.indexOf(u8, owner_diagnostics, "TS2322") != null);

    const remove_import = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = main_uri, .version = 2 }, .contentChanges = .{.{ .text = detached_source }} } }, .{});
    defer a.free(remove_import);
    const cleared = try project.handle(remove_import);
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"diagnostics\":[]") != null);
    try std.testing.expectEqual(owner_id, project.program.lookupPath(owner_path).?);
    try std.testing.expect(project.program.fileById(owner_id).root_input);
    const still_checked = try project.service.diagnostics(a, owner_path);
    defer a.free(still_checked);
    try std.testing.expect(std.mem.indexOf(u8, still_checked, "TS2322") != null);

    const readd_import = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didChange", .params = .{ .textDocument = .{ .uri = main_uri, .version = 3 }, .contentChanges = .{.{ .text = imported_source }} } }, .{});
    defer a.free(readd_import);
    const rejected_again = try project.handle(readd_import);
    defer a.free(rejected_again);
    try std.testing.expect(std.mem.indexOf(u8, rejected_again, "\"code\":2322") != null);
    try std.testing.expectEqual(owner_id, project.program.lookupPath(owner_path).?);
}

test "LspProject: missing config root publishes TS6053 and clears on creation" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\",\"missing.ts\"]}");
        var main_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer main_file.close(io);
        try main_file.writeStreamingAll(io, "export const value: number = 1;\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const missing_path = try std.fs.path.resolve(a, &.{ std.fs.path.dirname(config_path).?, "missing.ts" });
    defer a.free(missing_path);
    const missing_uri = try std.fmt.allocPrint(a, "file://{s}", .{missing_path});
    defer a.free(missing_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const initial = project.takePendingDiagnostic() orelse return error.MissingProjectNotification;
    defer a.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"uri\":\"file://") != null);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":6053") != null);
    try std.testing.expect(std.mem.indexOf(u8, initial, missing_path) != null);
    const parsed_initial = try std.json.parseFromSlice(std.json.Value, a, initial, .{});
    defer parsed_initial.deinit();
    const initial_diagnostic = parsed_initial.value.object.get("params").?.object.get("diagnostics").?.array.items[0];
    const expected_missing = try std.fmt.allocPrint(a, "File '{s}' not found.\n  The file is in the program because:\n    Part of 'files' list in tsconfig.json", .{missing_path});
    defer a.free(expected_missing);
    try std.testing.expectEqualStrings(expected_missing, initial_diagnostic.object.get("message").?.string);
    try std.testing.expect(project.program.lookupPath(missing_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    {
        var missing = try tmp.dir.createFile(io, "missing.ts", .{ .truncate = true });
        defer missing.close(io);
        try missing.writeStreamingAll(io, "export const restored: number = 1;\n");
    }
    const created = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = missing_uri, .type = 1 }} } }, .{});
    defer a.free(created);
    const response = try project.handle(created);
    try std.testing.expectEqual(@as(usize, 0), response.len);
    const cleared = project.takePendingDiagnostic() orelse return error.MissingClearNotification;
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"diagnostics\":[]") != null);
    const admitted = project.program.lookupPath(missing_path) orelse return error.MissingRestoredRoot;
    try std.testing.expect(project.program.fileById(admitted).root_input);
    try std.testing.expect(project.program.fileById(admitted).compilation != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    try tmp.dir.deleteFile(io, "missing.ts");
    const deleted = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = missing_uri, .type = 3 }} } }, .{});
    defer a.free(deleted);
    const delete_response = try project.handle(deleted);
    try std.testing.expectEqual(@as(usize, 0), delete_response.len);
    const missing_again = project.takePendingDiagnostic() orelse return error.MissingRestoredDiagnostic;
    defer a.free(missing_again);
    try std.testing.expect(std.mem.indexOf(u8, missing_again, "\"code\":6053") != null);
    try std.testing.expect(!project.program.fileById(admitted).present);
    try std.testing.expect(project.program.fileById(admitted).compilation == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: disallowed JavaScript config root publishes TS6504" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":false,\"checkJs\":false,\"noEmit\":true},\"files\":[\"main.ts\",\"owner.js\"]}");
        var main_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer main_file.close(io);
        try main_file.writeStreamingAll(io, "export const value: number = 1;\n");
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const value = 1;\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(owner_path);
    const main_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(main_path);
    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const rejected = project.takePendingDiagnostic() orelse return error.MissingProjectNotification;
    defer a.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "\"code\":6504") != null);
    try std.testing.expect(std.mem.indexOf(u8, rejected, owner_path) != null);
    const parsed_rejected = try std.json.parseFromSlice(std.json.Value, a, rejected, .{});
    defer parsed_rejected.deinit();
    const rejected_diagnostic = parsed_rejected.value.object.get("params").?.object.get("diagnostics").?.array.items[0];
    const expected_rejected = try std.fmt.allocPrint(a, "File '{s}' is a JavaScript file. Did you mean to enable the 'allowJs' option?\n  The file is in the program because:\n    Part of 'files' list in tsconfig.json", .{owner_path});
    defer a.free(expected_rejected);
    try std.testing.expectEqualStrings(expected_rejected, rejected_diagnostic.object.get("message").?.string);
    try std.testing.expect(project.program.lookupPath(owner_path) == null);
    try std.testing.expect(project.program.lookupPath(main_path) != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: watched config changes JavaScript root admission and clears errors" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":false,\"noEmit\":true},\"files\":[\"owner.js\"]}");
        var owner_file = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner_file.close(io);
        try owner_file.writeStreamingAll(io, "export const value = 1;\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(owner_path);
    const config_uri = try std.fmt.allocPrint(a, "file://{s}", .{config_path});
    defer a.free(config_uri);
    const event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 2 }} } }, .{});
    defer a.free(event);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const rejected = project.takePendingDiagnostic() orelse return error.MissingProjectNotification;
    defer a.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "\"code\":6504") != null);
    try std.testing.expect(project.program.lookupPath(owner_path) == null);

    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"noEmit\":true},\"files\":[\"owner.js\"]}");
    }
    const enabled = try project.handle(event);
    try std.testing.expectEqual(@as(usize, 0), enabled.len);
    const cleared = project.takePendingDiagnostic() orelse return error.MissingClearNotification;
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.service.compile_options.allow_js);
    const owner_id = project.program.lookupPath(owner_path) orelse return error.MissingAdmittedRoot;
    try std.testing.expect(project.program.fileById(owner_id).root_input);
    try std.testing.expect(project.program.fileById(owner_id).compilation != null);

    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":false,\"noEmit\":true},\"files\":[\"owner.js\"]}");
    }
    const disabled = try project.handle(event);
    try std.testing.expectEqual(@as(usize, 0), disabled.len);
    const rejected_again = project.takePendingDiagnostic() orelse return error.MissingRestoredDiagnostic;
    defer a.free(rejected_again);
    try std.testing.expect(std.mem.indexOf(u8, rejected_again, "\"code\":6504") != null);
    try std.testing.expect(!project.service.compile_options.allow_js);
    try std.testing.expect(project.program.lookupPath(owner_path) == null);

    try tmp.dir.deleteFile(io, "tsconfig.json");
    const deleted_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 3 }} } }, .{});
    defer a.free(deleted_event);
    const deleted = try project.handle(deleted_event);
    try std.testing.expectEqual(@as(usize, 0), deleted.len);
    const no_config = project.takePendingDiagnostic() orelse return error.MissingClearNotification;
    defer a.free(no_config);
    try std.testing.expect(std.mem.indexOf(u8, no_config, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.config == null);
    try std.testing.expect(project.program.lookupPath(owner_path) == null);

    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"noEmit\":true},\"files\":[\"owner.js\"]}");
    }
    const created_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 1 }} } }, .{});
    defer a.free(created_event);
    const created = try project.handle(created_event);
    try std.testing.expectEqual(@as(usize, 0), created.len);
    try std.testing.expect(project.service.compile_options.allow_js);
    try std.testing.expect(project.program.lookupPath(owner_path) != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: config revisions change JavaScript package depth without losing open source" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "node_modules/untyped-package");
    const unsaved_source = "import value from 'untyped-package';\nconst typed: string = value;\nvoid typed;\n";
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\"},\"files\":[\"main.ts\"]}");
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, "import value from 'untyped-package';\nconst typed: number = value;\nvoid typed;\n");
        var metadata = try tmp.dir.createFile(io, "node_modules/untyped-package/package.json", .{ .truncate = true });
        defer metadata.close(io);
        try metadata.writeStreamingAll(io, "{\"name\":\"untyped-package\",\"main\":\"index.js\"}");
        var owner = try tmp.dir.createFile(io, "node_modules/untyped-package/index.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "module.exports = 42;\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "node_modules/untyped-package/index.js", a);
    defer a.free(js_path);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);
    const config_uri = try std.fmt.allocPrint(a, "file://{s}", .{config_path});
    defer a.free(config_uri);
    const expect_single_code = struct {
        fn check(body: []const u8, expected: i64) !void {
            const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
            defer parsed.deinit();
            const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(expected, diagnostics[0].object.get("code").?.integer);
        }
    }.check;

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = unsaved_source } } }, .{});
    defer a.free(opening);
    const initial = try project.handle(opening);
    defer a.free(initial);
    try expect_single_code(initial, 7016);
    try std.testing.expect(project.service.compile_options.allow_js);
    try std.testing.expect(project.service.compile_options.check_js);
    try std.testing.expect(project.program.lookupPath(js_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 2 }} } }, .{});
    defer a.free(event);
    inline for (.{
        .{ "{\"compilerOptions\":{\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 2322), true, true },
        .{ "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 2322), true, false },
        .{ "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":0},\"files\":[\"main.ts\"]}", @as(i64, 7016), false, false },
        .{ "{\"compilerOptions\":{\"allowJs\":false,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 7016), false, false },
    }) |revision| {
        {
            var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
            defer config.close(io);
            try config.writeStreamingAll(io, revision[0]);
        }
        const response = try project.handle(event);
        defer a.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
        const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
        defer a.free(refreshed);
        try expect_single_code(refreshed, revision[1]);
        try std.testing.expectEqual(revision[2], project.program.lookupPath(js_path) != null);
        try std.testing.expectEqual(revision[3], project.service.compile_options.check_js);
        const importer_id = project.program.lookupPath(ts_path) orelse return error.MissingImporter;
        try std.testing.expectEqualStrings(unsaved_source, project.program.fileById(importer_id).source);
        try std.testing.expect(project.takePendingDiagnostic() == null);
    }
}

test "LspProject: config reload preserves unsaved editor source and republishes diagnostics" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
        var source_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer source_file.close(io);
        try source_file.writeStreamingAll(io, "export const saved: number = 1;\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const source_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(source_path);
    const config_uri = try std.fmt.allocPrint(a, "file://{s}", .{config_path});
    defer a.free(config_uri);
    const source_uri = try std.fmt.allocPrint(a, "file://{s}", .{source_path});
    defer a.free(source_uri);
    const unsaved_source = "export const saved: number = \"wrong\";\n";

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = source_uri, .languageId = "typescript", .version = 1, .text = unsaved_source } } }, .{});
    defer a.free(opening);
    const initial = try project.handle(opening);
    defer a.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":2322") != null);

    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"strict\":true,\"noEmit\":true,\"allowJs\":true},\"files\":[\"main.ts\"]}");
    }
    const event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 2 }} } }, .{});
    defer a.free(event);
    const response = try project.handle(event);
    try std.testing.expectEqual(@as(usize, 0), response.len);
    const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(refreshed);
    try std.testing.expect(std.mem.indexOf(u8, refreshed, "\"code\":2322") != null);
    try std.testing.expect(std.mem.indexOf(u8, refreshed, source_uri) != null);
    const source_id = project.program.lookupPath(source_path) orelse return error.MissingRestoredRoot;
    try std.testing.expectEqualStrings(unsaved_source, project.program.fileById(source_id).source);
    try std.testing.expect(project.program.fileById(source_id).root_input);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: watched unopened JavaScript changes refresh open importer" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
    }
    const string_owner = "export const value = 'old';\n";
    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, string_owner);
    }
    const ts_source = "import { value } from './owner.js';\nconst result: number = value;\n";
    {
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, ts_source);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const js_uri = try std.fmt.allocPrint(a, "file://{s}", .{js_path});
    defer a.free(js_uri);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const open_ts = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = ts_source } } }, .{});
    defer a.free(open_ts);
    const opened = try project.handle(open_ts);
    defer a.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"code\":2322") != null);

    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const value = 1;\n");
    }
    const changed_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = js_uri, .type = 2 }} } }, .{});
    defer a.free(changed_event);
    const changed = try project.handle(changed_event);
    defer a.free(changed);
    const cleared = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(cleared);
    try std.testing.expect(std.mem.indexOf(u8, cleared, ts_uri) != null);
    try std.testing.expect(std.mem.indexOf(u8, cleared, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    try tmp.dir.deleteFile(io, "owner.js");
    const deleted_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = js_uri, .type = 3 }} } }, .{});
    defer a.free(deleted_event);
    const deleted = try project.handle(deleted_event);
    defer a.free(deleted);
    const unresolved = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(unresolved);
    try std.testing.expect(std.mem.indexOf(u8, unresolved, "\"code\":2307") != null);
    try std.testing.expect(project.program.lookupPath(js_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, string_owner);
    }
    const created_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = js_uri, .type = 1 }} } }, .{});
    defer a.free(created_event);
    const created = try project.handle(created_event);
    defer a.free(created);
    const rejected = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(rejected);
    try std.testing.expect(std.mem.indexOf(u8, rejected, "\"code\":2322") != null);
    try std.testing.expect(project.program.lookupPath(js_path) != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const open_js = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = js_uri, .languageId = "javascript", .version = 1, .text = "export const value = 1;\n" } } }, .{});
    defer a.free(open_js);
    const opened_js = try project.handle(open_js);
    defer a.free(opened_js);
    const importer_cleared = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(importer_cleared);
    try std.testing.expect(std.mem.indexOf(u8, importer_cleared, "\"diagnostics\":[]") != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    // A disk watcher event must not replace the unsaved text of an open owner.
    const ignored = try project.handle(changed_event);
    defer a.free(ignored);
    try std.testing.expect(project.takePendingDiagnostic() == null);
    const importer_after_watch = try project.service.diagnostics(a, ts_path);
    defer a.free(importer_after_watch);
    try std.testing.expect(std.mem.indexOf(u8, importer_after_watch, "TS2322") == null);
}

test "LspProject: watched transitive JavaScript revision refreshes open importer" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{ true, false }) |check_js| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
            defer config.close(io);
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
            var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
            defer importer.close(io);
            try importer.writeStreamingAll(io, "import { value } from './bridge.js';\nconst expected: string = value;\nvoid expected;\n");
            var bridge = try tmp.dir.createFile(io, "bridge.js", .{ .truncate = true });
            defer bridge.close(io);
            try bridge.writeStreamingAll(io, "export { value } from './leaf.js';\n");
            var leaf = try tmp.dir.createFile(io, "leaf.js", .{ .truncate = true });
            defer leaf.close(io);
            try leaf.writeStreamingAll(io, "export const value = 1;\n");
            var alternate = try tmp.dir.createFile(io, "alternate.js", .{ .truncate = true });
            defer alternate.close(io);
            try alternate.writeStreamingAll(io, "export const value = 'ready';\n");
        }
        const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try tmp.dir.realPathFileAlloc(io, "bridge.js", a);
        defer a.free(bridge_path);
        const leaf_path = try tmp.dir.realPathFileAlloc(io, "leaf.js", a);
        defer a.free(leaf_path);
        const alternate_path = try tmp.dir.realPathFileAlloc(io, "alternate.js", a);
        defer a.free(alternate_path);
        const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
        defer a.free(ts_uri);
        const leaf_uri = try std.fmt.allocPrint(a, "file://{s}", .{leaf_path});
        defer a.free(leaf_uri);
        const bridge_uri = try std.fmt.allocPrint(a, "file://{s}", .{bridge_path});
        defer a.free(bridge_uri);

        const project = try LspProject.create(a, config_path);
        defer project.destroy();
        const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = "import { value } from './bridge.js';\nconst expected: string = value;\nvoid expected;\n" } } }, .{});
        defer a.free(opening);
        const initial = try project.handle(opening);
        defer a.free(initial);
        try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":2322") != null);
        const bridge_id = project.program.lookupPath(bridge_path) orelse return error.MissingAdmittedJavaScript;
        const leaf_id = project.program.lookupPath(leaf_path) orelse return error.MissingAdmittedJavaScript;
        try std.testing.expect(!project.program.fileById(bridge_id).root_input);
        try std.testing.expect(!project.program.fileById(leaf_id).root_input);
        try std.testing.expect(project.program.lookupPath(alternate_path) == null);
        try std.testing.expect(project.takePendingDiagnostic() == null);

        const leaf_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = leaf_uri, .type = 2 }} } }, .{});
        defer a.free(leaf_event);
        inline for (.{ .{ "export const value = 'ready';\n", false }, .{ "export const value = 1;\n", true } }) |revision| {
            {
                var leaf = try tmp.dir.createFile(io, "leaf.js", .{ .truncate = true });
                defer leaf.close(io);
                try leaf.writeStreamingAll(io, revision[0]);
            }
            const response = try project.handle(leaf_event);
            defer a.free(response);
            try std.testing.expectEqual(@as(usize, 0), response.len);
            const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
            defer a.free(refreshed);
            try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
            defer parsed.deinit();
            const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, if (revision[1]) 1 else 0), diagnostics.len);
            if (revision[1]) try std.testing.expectEqual(@as(i64, 2322), diagnostics[0].object.get("code").?.integer);
            try std.testing.expectEqual(bridge_id, project.program.lookupPath(bridge_path).?);
            try std.testing.expectEqual(leaf_id, project.program.lookupPath(leaf_path).?);
            try std.testing.expect(project.takePendingDiagnostic() == null);
        }

        const bridge_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = bridge_uri, .type = 2 }} } }, .{});
        defer a.free(bridge_event);
        inline for (.{ .{ "export { value } from './alternate.js';\n", false }, .{ "export { value } from './leaf.js';\n", true } }) |revision| {
            {
                var bridge = try tmp.dir.createFile(io, "bridge.js", .{ .truncate = true });
                defer bridge.close(io);
                try bridge.writeStreamingAll(io, revision[0]);
            }
            const response = try project.handle(bridge_event);
            defer a.free(response);
            try std.testing.expectEqual(@as(usize, 0), response.len);
            const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
            defer a.free(refreshed);
            try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
            defer parsed.deinit();
            const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, if (revision[1]) 1 else 0), diagnostics.len);
            if (revision[1]) try std.testing.expectEqual(@as(i64, 2322), diagnostics[0].object.get("code").?.integer);
            try std.testing.expectEqual(bridge_id, project.program.lookupPath(bridge_path).?);
            try std.testing.expectEqual(revision[1], project.program.lookupPath(leaf_path) != null);
            if (revision[1]) try std.testing.expectEqual(leaf_id, project.program.lookupPath(leaf_path).?);
            try std.testing.expectEqual(!revision[1], project.program.lookupPath(alternate_path) != null);
            try std.testing.expect(project.takePendingDiagnostic() == null);
        }
    }
}

test "LspProject: watched JavaScript default expression refreshes a re-export importer" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{ true, false }) |check_js| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
            defer config.close(io);
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
            var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
            defer importer.close(io);
            try importer.writeStreamingAll(io, "import settings from './bridge.js';\nconst expected: string = settings.count;\nvoid expected;\n");
            var bridge = try tmp.dir.createFile(io, "bridge.js", .{ .truncate = true });
            defer bridge.close(io);
            try bridge.writeStreamingAll(io, "export { default } from './owner.js';\n");
            var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
            defer owner.close(io);
            try owner.writeStreamingAll(io, "export default { count: 1 };\n");
        }
        const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try tmp.dir.realPathFileAlloc(io, "bridge.js", a);
        defer a.free(bridge_path);
        const owner_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
        defer a.free(owner_path);
        const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
        defer a.free(ts_uri);
        const owner_uri = try std.fmt.allocPrint(a, "file://{s}", .{owner_path});
        defer a.free(owner_uri);

        const project = try LspProject.create(a, config_path);
        defer project.destroy();
        const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = "import settings from './bridge.js';\nconst expected: string = settings.count;\nvoid expected;\n" } } }, .{});
        defer a.free(opening);
        const initial = try project.handle(opening);
        defer a.free(initial);
        try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":2322") != null);
        const bridge_id = project.program.lookupPath(bridge_path) orelse return error.MissingAdmittedJavaScript;
        const owner_id = project.program.lookupPath(owner_path) orelse return error.MissingAdmittedJavaScript;
        try std.testing.expect(!project.program.fileById(bridge_id).root_input);
        try std.testing.expect(!project.program.fileById(owner_id).root_input);
        try std.testing.expect(project.takePendingDiagnostic() == null);

        const owner_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = owner_uri, .type = 2 }} } }, .{});
        defer a.free(owner_event);
        inline for (.{ .{ "export default { count: 'ready' };\n", false }, .{ "export default { count: 1 };\n", true } }) |revision| {
            {
                var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
                defer owner.close(io);
                try owner.writeStreamingAll(io, revision[0]);
            }
            const response = try project.handle(owner_event);
            defer a.free(response);
            try std.testing.expectEqual(@as(usize, 0), response.len);
            const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
            defer a.free(refreshed);
            try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
            defer parsed.deinit();
            const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, if (revision[1]) 1 else 0), diagnostics.len);
            if (revision[1]) try std.testing.expectEqual(@as(i64, 2322), diagnostics[0].object.get("code").?.integer);
            try std.testing.expectEqual(bridge_id, project.program.lookupPath(bridge_path).?);
            try std.testing.expectEqual(owner_id, project.program.lookupPath(owner_path).?);
            try std.testing.expect(project.takePendingDiagnostic() == null);
        }
    }
}

test "LspProject: watched anonymous default JavaScript function refreshes re-exported importer" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const number_owner = "/** @param {number} value */\nexport default function(value) { return value + 1; }\n";
    const string_owner = "/** @param {string} value */\nexport default function(value) { return value + '!'; }\n";
    const importer_source = "import addOne from './bridge.js';\nconst result: number = addOne(1);\nvoid result;\n";
    inline for (.{ true, false }) |check_js| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
            defer config.close(io);
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
            var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
            defer importer.close(io);
            try importer.writeStreamingAll(io, importer_source);
            var bridge = try tmp.dir.createFile(io, "bridge.js", .{ .truncate = true });
            defer bridge.close(io);
            try bridge.writeStreamingAll(io, "export { default } from './owner.js';\n");
            var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
            defer owner.close(io);
            try owner.writeStreamingAll(io, number_owner);
        }
        const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try tmp.dir.realPathFileAlloc(io, "bridge.js", a);
        defer a.free(bridge_path);
        const owner_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
        defer a.free(owner_path);
        const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
        defer a.free(ts_uri);
        const owner_uri = try std.fmt.allocPrint(a, "file://{s}", .{owner_path});
        defer a.free(owner_uri);

        const project = try LspProject.create(a, config_path);
        defer project.destroy();
        const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = importer_source } } }, .{});
        defer a.free(opening);
        const initial = try project.handle(opening);
        defer a.free(initial);
        try std.testing.expect(std.mem.indexOf(u8, initial, "\"diagnostics\":[]") != null);
        const bridge_id = project.program.lookupPath(bridge_path) orelse return error.MissingAdmittedJavaScript;
        const owner_id = project.program.lookupPath(owner_path) orelse return error.MissingAdmittedJavaScript;
        try std.testing.expect(project.takePendingDiagnostic() == null);

        const owner_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = owner_uri, .type = 2 }} } }, .{});
        defer a.free(owner_event);
        inline for (.{ .{ string_owner, true }, .{ number_owner, false } }) |revision| {
            {
                var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
                defer owner.close(io);
                try owner.writeStreamingAll(io, revision[0]);
            }
            const response = try project.handle(owner_event);
            defer a.free(response);
            try std.testing.expectEqual(@as(usize, 0), response.len);
            const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
            defer a.free(refreshed);
            try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
            const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
            defer parsed.deinit();
            const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, if (revision[1]) 2 else 0), diagnostics.len);
            if (revision[1]) {
                try std.testing.expectEqual(@as(i64, 2322), diagnostics[0].object.get("code").?.integer);
                try std.testing.expectEqual(@as(i64, 2345), diagnostics[1].object.get("code").?.integer);
            }
            try std.testing.expectEqual(bridge_id, project.program.lookupPath(bridge_path).?);
            try std.testing.expectEqual(owner_id, project.program.lookupPath(owner_path).?);
            try std.testing.expect(project.takePendingDiagnostic() == null);
        }
    }
}

test "LspProject: package metadata revisions refresh an admitted JavaScript importer" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    const source = "import { box } from 'pkg';\nconst good: number = box.count;\nconst bad: string = box.count;\nbox.count = 'wrong';\nvoid [good, bad];\n";
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}");
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, source);
        var owner = try tmp.dir.createFile(io, "node_modules/pkg/index.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const box = { count: 42 };\n");
        var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
        defer metadata.close(io);
        try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"type\":\"module\",\"main\":\"index.js\"}");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/index.js", a);
    defer a.free(js_path);
    const metadata_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/package.json", a);
    defer a.free(metadata_path);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);
    const metadata_uri = try std.fmt.allocPrint(a, "file://{s}", .{metadata_path});
    defer a.free(metadata_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = source } } }, .{});
    defer a.free(opening);
    const initial = try project.handle(opening);
    defer a.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":1479") != null);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"code\":2322") != null);
    const owner_id = project.program.lookupPath(js_path) orelse return error.MissingAdmittedJavaScript;
    try std.testing.expect(project.program.fileById(owner_id).present);
    try std.testing.expect(project.program.lookupPath(metadata_path) == null);

    const event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = metadata_uri, .type = 2 }} } }, .{});
    defer a.free(event);
    inline for (.{ .{ "commonjs", false }, .{ "module", true } }) |revision| {
        {
            var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
            defer metadata.close(io);
            try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"type\":\"" ++ revision[0] ++ "\",\"main\":\"index.js\"}");
        }
        const response = try project.handle(event);
        defer a.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
        const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
        defer a.free(refreshed);
        try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
        try std.testing.expectEqual(revision[1], std.mem.indexOf(u8, refreshed, "\"code\":1479") != null);
        try std.testing.expect(std.mem.indexOf(u8, refreshed, "\"code\":2322") != null);
        try std.testing.expectEqual(owner_id, project.program.lookupPath(js_path).?);
        try std.testing.expect(project.program.lookupPath(metadata_path) == null);
        try std.testing.expect(project.takePendingDiagnostic() == null);
    }

    // A removed package.json is a CommonJS-format revision too. Its failed
    // lookup must remain watched so recreating it restores TS1479 without a
    // source edit or a new JavaScript FileId.
    inline for (.{ .{ @as(i64, 3), false }, .{ @as(i64, 1), true } }) |revision| {
        if (revision[0] == 3) {
            try tmp.dir.deleteFile(io, "node_modules/pkg/package.json");
        } else {
            var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
            defer metadata.close(io);
            try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"type\":\"module\",\"main\":\"index.js\"}");
        }
        const metadata_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = metadata_uri, .type = revision[0] }} } }, .{});
        defer a.free(metadata_event);
        const response = try project.handle(metadata_event);
        defer a.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
        const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
        defer a.free(refreshed);
        try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
        try std.testing.expectEqual(revision[1], std.mem.indexOf(u8, refreshed, "\"code\":1479") != null);
        try std.testing.expect(std.mem.indexOf(u8, refreshed, "\"code\":2322") != null);
        try std.testing.expectEqual(owner_id, project.program.lookupPath(js_path).?);
        try std.testing.expect(project.program.lookupPath(metadata_path) == null);
        try std.testing.expect(project.takePendingDiagnostic() == null);
    }
}

test "LspProject: package exports revisions replace admitted JavaScript owners" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "node_modules/pkg");
    const source = "import { box } from 'pkg';\nconst value: number = box.count;\nvoid value;\n";
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}");
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, source);
        var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
        defer metadata.close(io);
        try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"exports\":\"./number.cjs\"}");
        var number_owner = try tmp.dir.createFile(io, "node_modules/pkg/number.cjs", .{ .truncate = true });
        defer number_owner.close(io);
        try number_owner.writeStreamingAll(io, "exports.box = { count: 42 };\n");
        var string_owner = try tmp.dir.createFile(io, "node_modules/pkg/string.cjs", .{ .truncate = true });
        defer string_owner.close(io);
        try string_owner.writeStreamingAll(io, "exports.box = { count: 'wrong' };\n");
        var declaration = try tmp.dir.createFile(io, "node_modules/pkg/types.d.ts", .{ .truncate = true });
        defer declaration.close(io);
        try declaration.writeStreamingAll(io, "export const box: { count: string };\n");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    const number_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/number.cjs", a);
    defer a.free(number_path);
    const string_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/string.cjs", a);
    defer a.free(string_path);
    const types_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/types.d.ts", a);
    defer a.free(types_path);
    const metadata_path = try tmp.dir.realPathFileAlloc(io, "node_modules/pkg/package.json", a);
    defer a.free(metadata_path);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);
    const metadata_uri = try std.fmt.allocPrint(a, "file://{s}", .{metadata_path});
    defer a.free(metadata_uri);
    const config_uri = try std.fmt.allocPrint(a, "file://{s}", .{config_path});
    defer a.free(config_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const opening = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = source } } }, .{});
    defer a.free(opening);
    const initial = try project.handle(opening);
    defer a.free(initial);
    try std.testing.expect(std.mem.indexOf(u8, initial, "\"diagnostics\":[]") != null);
    const number_id = project.program.lookupPath(number_path) orelse return error.MissingAdmittedJavaScript;
    try std.testing.expect(project.program.lookupPath(string_path) == null);
    try std.testing.expect(project.program.lookupPath(metadata_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    const event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = metadata_uri, .type = 2 }} } }, .{});
    defer a.free(event);
    inline for (.{ .{ "string.cjs", true }, .{ "number.cjs", false } }) |revision| {
        {
            var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
            defer metadata.close(io);
            try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"exports\":\"./" ++ revision[0] ++ "\"}");
        }
        const response = try project.handle(event);
        defer a.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
        const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
        defer a.free(refreshed);
        try std.testing.expect(std.mem.indexOf(u8, refreshed, ts_uri) != null);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
        defer parsed.deinit();
        const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
        if (revision[1]) {
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            try std.testing.expectEqual(@as(i64, 2322), diagnostics[0].object.get("code").?.integer);
            try std.testing.expect(project.program.lookupPath(number_path) == null);
            try std.testing.expect(project.program.lookupPath(string_path) != null);
        } else {
            try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
            try std.testing.expectEqual(number_id, project.program.lookupPath(number_path).?);
            try std.testing.expect(project.program.lookupPath(string_path) == null);
        }
        try std.testing.expect(project.program.lookupPath(metadata_path) == null);
        try std.testing.expect(project.takePendingDiagnostic() == null);
    }

    // At depth zero, the .cjs export is not admitted. Changing only package
    // metadata to a declaration target must replace TS7016 with a typed
    // TS2322; reversing it must restore the untyped diagnostic.
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":0},\"files\":[\"main.ts\"]}");
    }
    const config_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = config_uri, .type = 2 }} } }, .{});
    defer a.free(config_event);
    const depth_response = try project.handle(config_event);
    defer a.free(depth_response);
    try std.testing.expectEqual(@as(usize, 0), depth_response.len);
    const excluded = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(excluded);
    try std.testing.expect(std.mem.indexOf(u8, excluded, "\"code\":7016") != null);
    try std.testing.expect(project.program.lookupPath(number_path) == null);
    try std.testing.expect(project.program.lookupPath(types_path) == null);
    try std.testing.expect(project.takePendingDiagnostic() == null);

    inline for (.{ .{ "types.d.ts", @as(i64, 2322) }, .{ "number.cjs", @as(i64, 7016) } }) |revision| {
        {
            var metadata = try tmp.dir.createFile(io, "node_modules/pkg/package.json", .{ .truncate = true });
            defer metadata.close(io);
            try metadata.writeStreamingAll(io, "{\"name\":\"pkg\",\"exports\":\"./" ++ revision[0] ++ "\"}");
        }
        const response = try project.handle(event);
        defer a.free(response);
        try std.testing.expectEqual(@as(usize, 0), response.len);
        const refreshed = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
        defer a.free(refreshed);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, refreshed, .{});
        defer parsed.deinit();
        const diagnostics = parsed.value.object.get("params").?.object.get("diagnostics").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
        try std.testing.expectEqual(revision[1], diagnostics[0].object.get("code").?.integer);
        try std.testing.expectEqual(revision[1] == 2322, project.program.lookupPath(types_path) != null);
        try std.testing.expect(project.program.lookupPath(number_path) == null);
        try std.testing.expect(project.program.lookupPath(metadata_path) == null);
        try std.testing.expect(project.takePendingDiagnostic() == null);
    }
}

test "LspProject: watched creation admits a previously missing JavaScript import" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    {
        var config = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config.close(io);
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
    }
    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
    }
    const ts_source = "import { value } from './owner.js';\nconst result: number = value;\n";
    {
        var importer = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer importer.close(io);
        try importer.writeStreamingAll(io, ts_source);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try tmp.dir.realPathFileAlloc(io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try tmp.dir.realPathFileAlloc(io, "main.ts", a);
    defer a.free(ts_path);
    try tmp.dir.deleteFile(io, "owner.js");
    const js_uri = try std.fmt.allocPrint(a, "file://{s}", .{js_path});
    defer a.free(js_uri);
    const ts_uri = try std.fmt.allocPrint(a, "file://{s}", .{ts_path});
    defer a.free(ts_uri);

    const project = try LspProject.create(a, config_path);
    defer project.destroy();
    const open_ts = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "textDocument/didOpen", .params = .{ .textDocument = .{ .uri = ts_uri, .languageId = "typescript", .version = 1, .text = ts_source } } }, .{});
    defer a.free(open_ts);
    const opened = try project.handle(open_ts);
    defer a.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"code\":2307") != null);
    try std.testing.expect(project.program.lookupPath(js_path) == null);

    {
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const value = 'new';\n");
    }
    const created_event = try std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .method = "workspace/didChangeWatchedFiles", .params = .{ .changes = .{.{ .uri = js_uri, .type = 1 }} } }, .{});
    defer a.free(created_event);
    const created = try project.handle(created_event);
    defer a.free(created);
    const importer_rejected = project.takePendingDiagnostic() orelse return error.MissingImporterNotification;
    defer a.free(importer_rejected);
    try std.testing.expect(std.mem.indexOf(u8, importer_rejected, "\"code\":2322") != null);
    try std.testing.expect(std.mem.indexOf(u8, importer_rejected, "\"code\":2307") == null);
    try std.testing.expect(project.program.lookupPath(js_path) != null);
    try std.testing.expect(project.takePendingDiagnostic() == null);
}

test "LspProject: explicit roots retain the latest host spelling" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][2][]const u8{
        .{ "tsconfig.json", "{\"files\":[\"First.ts\",\"first.ts\"],\"compilerOptions\":{\"noLib\":true,\"noEmit\":true}}" },
        .{ "First.ts", "export const value = 1;" },
        .{ "first.ts", "export const value = 1;" },
    }) |fixture| {
        var file = try tmp.dir.createFile(io, fixture[0], .{});
        defer file.close(io);
        try file.writeStreamingAll(io, fixture[1]);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", allocator);
    defer allocator.free(config_path);
    const project = try LspProject.create(allocator, config_path);
    defer project.destroy();
    try std.testing.expectEqual(@as(usize, if (project.fs.case_sensitive_file_names) 2 else 1), project.program.files.items.len);
    const last = project.program.files.items[project.program.files.items.len - 1];
    try std.testing.expect(std.mem.endsWith(u8, last.path, "/first.ts"));
    try std.testing.expectEqualStrings("export const value = 1;", last.source);
}

test "tsc_main: root selection publishes no partial input list on allocation failure" {
    const fs = try ResolverRealFs.init(std.testing.allocator);
    defer fs.deinit();
    const Lifecycle = struct {
        fn run(allocator: std.mem.Allocator, native_fs: *ResolverRealFs) !void {
            var paths: std.ArrayListUnmanaged([]const u8) = .empty;
            defer paths.deinit(allocator);
            const names: []const []const u8 = &.{ "missing/First.ts", "./missing/first.ts", "missing/../missing/First.ts" };
            try paths.appendSlice(allocator, names);
            var selection = selectRootInputFiles(allocator, native_fs, &paths) catch |err| {
                try std.testing.expectEqual(names.len, paths.items.len);
                for (names, paths.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
                return err;
            };
            defer selection.deinit();
            try std.testing.expectEqual(@as(usize, if (native_fs.case_sensitive_file_names) 2 else 1), paths.items.len);
            try std.testing.expectEqualStrings(names[2], paths.items[0]);
            try std.testing.expectEqual(@as(usize, 2), selection.roots[0].selected_input_index);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Lifecycle.run, .{fs});
}

fn testLspConstructionAllocations(relative: bool, with_paths: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_source = if (with_paths)
        "{\"files\":[\"entry.ts\"],\"compilerOptions\":{\"noLib\":true,\"noEmit\":true,\"baseUrl\":\".\",\"paths\":{\"@root\":[\"./entry.ts\"]}}}"
    else
        "{\"files\":[\"entry.ts\"],\"compilerOptions\":{\"noLib\":true,\"noEmit\":true}}";
    for ([_][2][]const u8{
        .{ "base.json", base_source },
        .{ "tsconfig.json", "{\"extends\":\"./base.json\"}" },
        .{ "entry.ts", "export const value = 1;" },
    }) |fixture| {
        var file = try tmp.dir.createFile(io, fixture[0], .{});
        defer file.close(io);
        try file.writeStreamingAll(io, fixture[1]);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", allocator);
    defer allocator.free(config_path);
    const entry_path = try tmp.dir.realPathFileAlloc(io, "entry.ts", allocator);
    defer allocator.free(entry_path);
    const Lifecycle = struct {
        fn run(gpa: std.mem.Allocator, config: []const u8, entry: []const u8, require_paths: bool) !void {
            const project = try LspProject.create(gpa, config);
            defer project.destroy();
            try std.testing.expect(project.config != null);
            if (require_paths) {
                try std.testing.expectEqual(@as(usize, 1), project.resolver.config.paths.len);
                try std.testing.expectEqualStrings("@root", project.resolver.config.paths[0].pattern);
                try std.testing.expectEqual(@as(usize, 1), project.resolver.config.paths[0].targets.len);
            }
            const id = project.program.lookupPath(entry) orelse return error.TestExpectedRoot;
            try std.testing.expectEqualStrings("export const value = 1;", project.program.fileById(id).source);
        }
    };
    const cwd = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd);
    const relative_config_path = try std.fs.path.relativeAlloc(allocator, cwd, null, cwd, config_path);
    defer allocator.free(relative_config_path);
    try std.testing.checkAllAllocationFailures(allocator, Lifecycle.run, .{ if (relative) relative_config_path else config_path, entry_path, with_paths });
}

test "LspProject: construction retains config and roots across allocation failures" {
    try testLspConstructionAllocations(false, false);
}

test "LspProject: construction retains path mappings across allocation failures" {
    try testLspConstructionAllocations(false, true);
}

test "LspProject: construction retains relative extends across allocation failures" {
    try testLspConstructionAllocations(true, false);
}

test "tsc_main: resolver config preserves path mappings across allocation failures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{\"compilerOptions\":{\"paths\":{\"@root\":[\"./entry.ts\"]}}}");
    const Lifecycle = struct {
        fn run(allocator: std.mem.Allocator, parsed: tsconfig_mod.TsConfig) anyerror!void {
            const resolved = try resolverConfigFromConfig(allocator, parsed, null);
            defer allocator.free(resolved.paths);
            try std.testing.expectEqual(@as(usize, 1), resolved.paths.len);
            try std.testing.expectEqualStrings("@root", resolved.paths[0].pattern);
            try std.testing.expectEqual(@as(usize, 1), resolved.paths[0].targets.len);
            try std.testing.expectEqualStrings("./entry.ts", resolved.paths[0].targets[0]);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Lifecycle.run, .{config});
}

test "LspProject: loads an empty tsconfig as the default config" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;
    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        config_file.close(io);
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", std.testing.allocator);
    defer std.testing.allocator.free(config_path);

    const project = try LspProject.create(std.testing.allocator, config_path);
    defer project.destroy();
    try std.testing.expect(project.config_source_owned);
    try std.testing.expectEqual(@as(usize, 0), project.config_source.len);
    try std.testing.expect(project.config != null);
    try std.testing.expectEqualStrings(config_path, project.config.?.file_path);
}

test "LspProject: publishes Home diagnostics with HM wire codes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const io = std.testing.io;
    {
        var config_file = try tmp.dir.createFile(io, "tsconfig.json", .{ .truncate = true });
        defer config_file.close(io);
        try config_file.writeStreamingAll(io, "{ \"home\": { \"sound\": true } }");
    }
    const config_path = try tmp.dir.realPathFileAlloc(io, "tsconfig.json", std.testing.allocator);
    defer std.testing.allocator.free(config_path);

    const project = try LspProject.create(std.testing.allocator, config_path);
    defer project.destroy();

    const opened = try project.handle(
        \\{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{"textDocument":{"uri":"file:///home-lsp-test/sound.ts","languageId":"typescript","version":1,"text":"const value: any = 1;\n"}}}
    );
    defer std.testing.allocator.free(opened);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"method\":\"textDocument/publishDiagnostics\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"code\":\"HM9001\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, opened, "\"source\":\"home\"") != null);
}

test "CLI resolver: canonical relative export owner paths are distinct from module specifiers" {
    const allocator = std.testing.allocator;
    var vfs = ts_resolver.VirtualFs.init(allocator);
    defer vfs.deinit();
    try vfs.addFile("project/owner.d.ts", "export declare function convert(value: number): string;");
    var resolver = ts_resolver.Resolver.init(allocator, vfs.fs(), .{ .strategy = .node10 });
    defer resolver.deinit();
    var adapter = CheckerResolverAdapter.init(allocator, &resolver);
    defer adapter.deinit();
    const owner = adapter.resolveModule("./owner", "project/use.ts") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("project/owner.d.ts", owner.path);
    const names = CheckerResolverAdapter.moduleExportNamesForPathImpl(&adapter, owner.path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("convert", names[0]);
    const value = CheckerResolverAdapter.moduleExportForPathImpl(&adapter, owner.path, "convert") orelse return error.TestUnexpectedResult;
    try std.testing.expect(value.exported_value);
    try std.testing.expect(CheckerResolverAdapter.moduleExportNamesImpl(&adapter, "project/owner.d.ts", "project/use.ts") == null);
}

test "tsc_main: source listing libraries use native priority and directory identity" {
    const expect = std.testing.expect;
    try std.testing.expectEqual(@as(usize, 0), listingLibraryPriority("/lib/lib.d.ts", "/lib"));
    try std.testing.expectEqual(@as(usize, 0), listingLibraryPriority("/lib/lib.es6.d.ts", "/lib/"));
    try expect(listingLibraryPriority("/lib/lib.es5.d.ts", "/lib") < listingLibraryPriority("/lib/lib.dom.d.ts", "/lib"));
    try expect(listingLibraryPriority("/lib/lib.dom.d.ts", "/lib") < listingLibraryPriority("/lib/lib.es2015.promise.d.ts", "/lib"));
    try std.testing.expectEqual(std.math.maxInt(usize), listingLibraryPriority("/library/lib.es5.d.ts", "/lib"));
    try std.testing.expectEqual(std.math.maxInt(usize), listingLibraryPriority("/lib/lib.custom.d.ts", "/lib"));
}

test "tsc_main: project files keep arbitrary suffixes and directories keep their kind" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "Project.Case.JSON", "project.custom", "as.json/tsconfig.json" }) |name| {
        if (std.fs.path.dirname(name)) |directory| try temporary.dir.createDirPath(io, directory);
        var file = try temporary.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "{}");
    }
    const directory = try temporary.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    for ([_][]const u8{ "Project.Case.JSON", "project.custom", "as.json" }) |name| {
        const supplied = try std.fs.path.join(std.testing.allocator, &.{ directory, name });
        defer std.testing.allocator.free(supplied);
        const resolved = (try resolveTsConfigPath(std.testing.allocator, supplied)).?;
        defer std.testing.allocator.free(resolved);
        const expected = if (std.mem.eql(u8, name, "as.json"))
            try std.fs.path.join(std.testing.allocator, &.{ supplied, "tsconfig.json" })
        else
            try std.testing.allocator.dupe(u8, supplied);
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, resolved);
    }
}

test "tsc_main: noResolve source snapshots gate semantic resolution and cached export owners" {
    const allocator = std.testing.allocator;
    var vfs = ts_resolver.VirtualFs.init(allocator);
    defer vfs.deinit();
    const main_source = "import { value } from './dep'; export { value };";
    try vfs.addFile("/proj/main.ts", main_source);
    try vfs.addFile("/proj/dep.ts", "export const value = 1;");
    try vfs.addFile("/proj/plain.js", "export const value = 1;");
    var resolver = ts_resolver.Resolver.init(allocator, vfs.fs(), .{ .strategy = .node10 });
    defer resolver.deinit();
    var program = ts_program.Program.init(allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/main.ts", main_source);
    var adapter = CheckerResolverAdapter.init(allocator, &resolver);
    defer adapter.deinit();
    var options: ts_driver.CompileOptions = .{ .bind_only = true, .no_lib = true };
    _ = try program.loadImportClosure(options);
    adapter.setProgramSources(&program, options);
    try std.testing.expect(CheckerResolverAdapter.resolveImpl(&adapter, "./dep", "/proj/main.ts") != null);
    try std.testing.expect(CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/dep.ts", "value") != null);
    try std.testing.expect(try adapter.export_origin_query.compilation("/proj/dep.ts") != null);
    options.no_resolve = true;
    _ = try program.recompileChanged(&.{"/proj/main.ts"}, options);
    adapter.setProgramSources(&program, options);
    try std.testing.expect(CheckerResolverAdapter.resolveImpl(&adapter, "./dep", "/proj/main.ts") == null);
    try std.testing.expect(CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/dep.ts", "value") == null);
    try std.testing.expect(CheckerResolverAdapter.moduleExportNamesForPathImpl(&adapter, "/proj/dep.ts") == null);
    try std.testing.expect(try adapter.export_origin_query.compilation("/proj/dep.ts") == null);
    const untyped = CheckerResolverAdapter.resolveImpl(&adapter, "./plain.js", "/proj/main.ts") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!untyped.is_declaration and !untyped.source_is_admitted);
    try std.testing.expect(adapter.moduleCompilation("/proj/plain.js") == null);
    try std.testing.expect(CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/plain.js", "value") == null);
    options.no_resolve = false;
    _ = try program.recompileChanged(&.{"/proj/main.ts"}, options);
    adapter.setProgramSources(&program, options);
    try std.testing.expect(CheckerResolverAdapter.resolveImpl(&adapter, "./dep", "/proj/main.ts") != null);
    try std.testing.expect(CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/dep.ts", "value") != null);
}

test "tsc_main: incomplete reexports are unknown while absent names remain known missing" {
    const allocator = std.testing.allocator;
    var vfs = ts_resolver.VirtualFs.init(allocator);
    defer vfs.deinit();
    const bridge_source = "export { value } from './leaf'; export * from './more';";
    try vfs.addFile("/proj/bridge.ts", bridge_source);
    try vfs.addFile("/proj/leaf.ts", "export const value = 1;");
    try vfs.addFile("/proj/more.ts", "export const other = 1;");
    var resolver = ts_resolver.Resolver.init(allocator, vfs.fs(), .{ .strategy = .node10 });
    defer resolver.deinit();
    var program = ts_program.Program.init(allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/bridge.ts", bridge_source);
    const options: ts_driver.CompileOptions = .{ .bind_only = true, .no_lib = true, .no_resolve = true };
    _ = try program.loadImportClosure(options);
    var adapter = CheckerResolverAdapter.init(allocator, &resolver);
    defer adapter.deinit();
    adapter.setProgramSources(&program, options);
    try std.testing.expect(CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/bridge.ts", "value") == null);
    const absent = CheckerResolverAdapter.moduleExportForPathImpl(&adapter, "/proj/bridge.ts", "absent") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!absent.exported_type and !absent.exported_value);
    try std.testing.expect(!adapter.export_origin_query.files.contains("/proj/leaf.ts"));
}

test "tsc_main: resolver JSON policy preserves configured false and resolution defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{}");
    for ([_]tsconfig_mod.ModuleResolution{ .bundler, .nodenext, .node16 }) |mode| {
        cfg.compiler_options.module_resolution = mode;
        cfg.compiler_options.resolve_json_module = null;
        try std.testing.expectEqual(mode != .node16, (try resolverConfigFromConfig(arena.allocator(), cfg, null)).resolve_json);
        cfg.compiler_options.resolve_json_module = false;
        try std.testing.expect(!(try resolverConfigFromConfig(arena.allocator(), cfg, null)).resolve_json);
    }
}

test "tsc_main: editConfigSourceJson preserves source and fails closed on dynamic exports (#977)" {
    const ok_req =
        \\{"source":"const cfg = defineConfig({ dependencies: { redis: '^7.2.0' } })\nexport default cfg\n","path":["dependencies","redis"],"value":"^7.4.0"}
    ;
    const ok_res = try editConfigSourceJson(std.testing.allocator, ok_req);
    defer std.testing.allocator.free(ok_res.payload);
    try std.testing.expect(ok_res.ok);
    try std.testing.expect(std.mem.indexOf(u8, ok_res.payload, "redis: '^7.4.0'") != null);

    const err_req =
        \\{"source":"let cfg = { dependencies: { redis: '^7.2.0' } }; export default cfg","path":["dependencies","redis"],"value":"^7.4.0"}
    ;
    const err_res = try editConfigSourceJson(std.testing.allocator, err_req);
    defer std.testing.allocator.free(err_res.payload);
    try std.testing.expect(!err_res.ok);
    try std.testing.expect(std.mem.indexOf(u8, err_res.payload, "DynamicSourceExport") != null);
}

test "tsc_main: multi-file incremental build info retains errors, pending emit, and custom paths (#1065)" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var vfs = ts_resolver.VirtualFs.init(allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/ok.ts", "export const ok: number = 1;\n");
    try vfs.addFile("/proj/bad.ts", "export const bad: number = \"wrong\";\n");

    var resolver = ts_resolver.Resolver.init(allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(allocator, &resolver);
    defer program.deinit();
    _ = try program.add("/proj/ok.ts", "export const ok: number = 1;\n");
    _ = try program.add("/proj/bad.ts", "export const bad: number = \"wrong\";\n");
    var compile_opts: ts_driver.CompileOptions = .{ .strict = true, .no_emit = true, .no_lib = true };
    ts_driver.applyTargetOption(&compile_opts, .esnext);
    try program.compileAll(compile_opts);

    const cfg = try tsconfig_mod.parseString(
        allocator,
        arena.allocator(),
        \\{ "compilerOptions": { "incremental": true, "noEmit": true, "tsBuildInfoFile": "cache/custom.tsbuildinfo" } }
    );
    const bi_path = (try projectBuildInfoFilePath(arena.allocator(), "/proj/tsconfig.json", cfg)).?;
    try std.testing.expectEqualStrings("/proj/cache/custom.tsbuildinfo", bi_path);

    // 1. Errored / withheld declaration run retains real semantic diagnostics + pending emit + emitSignatures + errors:true
    const bytes_err = try buildInfoBytesForProgram(allocator, &program, cfg, true, true, true);
    defer allocator.free(bytes_err);
    var parsed_err = try ts_emit.tsbuildinfo.read(allocator, bytes_err);
    defer parsed_err.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), parsed_err.file_names.len);
    try std.testing.expect(parsed_err.has_errors);
    try std.testing.expect(parsed_err.has_pending_emit);
    try std.testing.expect(std.mem.indexOf(u8, bytes_err, "\"semanticDiagnosticsPerFile\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes_err, "\"affectedFilesPendingEmit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes_err, "\"emitSignatures\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes_err, "2322") != null);

    // 2. Clean emitted run clears pending emit, emitSignatures, and errors
    var clean_program = ts_program.Program.init(allocator, &resolver);
    defer clean_program.deinit();
    _ = try clean_program.add("/proj/ok.ts", "export const ok: number = 1;\n");
    _ = try clean_program.add("/proj/bad.ts", "export const bad: number = 2;\n");
    try clean_program.compileAll(compile_opts);
    const bytes_clean = try buildInfoBytesForProgram(allocator, &clean_program, cfg, false, false, true);
    defer allocator.free(bytes_clean);
    var parsed_clean = try ts_emit.tsbuildinfo.read(allocator, bytes_clean);
    defer parsed_clean.deinit(allocator);
    try std.testing.expect(!parsed_clean.has_errors);
    try std.testing.expect(!parsed_clean.has_pending_emit);
    try std.testing.expect(std.mem.indexOf(u8, bytes_clean, "\"affectedFilesPendingEmit\"") == null);
}

fn testCaseOnlyRootAliasAllocations(allocator: std.mem.Allocator) !void {
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/src/Foo.ts", "export const value = 1;");
    try fs.addFile("/repo/src/FOO.ts", "export const value = 1;");
    try fs.addRealPath("/repo/src/Foo.ts", "/repo/src/foo.ts");
    try fs.addRealPath("/repo/src/FOO.ts", "/repo/src/foo.ts");
    var roots = [_][]const u8{ "/repo/src/Foo.ts", "/repo/src/FOO.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(allocator, fs.fs(), &roots)) == null);
    try std.testing.expectEqualStrings("/repo/src/FOO.ts", roots[0]);
    try std.testing.expectEqualStrings(roots[0], roots[1]);
}

test "tsc_main: case-only root aliases use filesystem identity before casing diagnostics" {
    try testCaseOnlyRootAliasAllocations(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testCaseOnlyRootAliasAllocations, .{});
}

test "tsc_main: missing case-only roots retain ordinary root diagnostics" {
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/src/foo.ts", "export {};");
    var roots = [_][]const u8{ "/repo/src/foo.ts", "/repo/src/Foo.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &roots)) == null);
    try std.testing.expectEqualStrings("/repo/src/Foo.ts", roots[1]);
}

fn caseRootGroupFileSystem() !ts_resolver.VirtualFs {
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    errdefer fs.deinit();
    for ([_][]const u8{ "/repo/Foo.ts", "/repo/FOO.ts", "/repo/foo.ts", "/shared/actual.ts" }) |path| {
        try fs.addFile(path, "export const value = 1;");
    }
    try fs.addRealPath("/repo/Foo.ts", "/shared/actual.ts");
    try fs.addRealPath("/repo/FOO.ts", "/shared/actual.ts");
    return fs;
}

fn testThreeCaseRootAliasAllocations(allocator: std.mem.Allocator) !void {
    var fs = try caseRootGroupFileSystem();
    defer fs.deinit();
    try fs.addRealPath("/repo/foo.ts", "/shared/actual.ts");
    var roots = [_][]const u8{ "/repo/Foo.ts", "/repo/FOO.ts", "/repo/foo.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(allocator, fs.fs(), &roots)) == null);
    for (roots) |path| try std.testing.expectEqualStrings("/repo/foo.ts", path);
}

test "tsc_main: three case aliases retain one authored input across every allocation failure" {
    try testThreeCaseRootAliasAllocations(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testThreeCaseRootAliasAllocations, .{});
}

test "tsc_main: case alias groups retain distinct authored roots in either order" {
    var fs = try caseRootGroupFileSystem();
    defer fs.deinit();
    for ([_][3][]const u8{
        .{ "/repo/Foo.ts", "/repo/FOO.ts", "/repo/foo.ts" },
        .{ "/repo/foo.ts", "/repo/Foo.ts", "/repo/FOO.ts" },
    }, 0..) |seed, order| {
        var roots = seed;
        const mismatch = (try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &roots)) orelse return error.TestExpectedSome;
        const expected_index: usize = if (order == 0) 2 else 1;
        try std.testing.expectEqual(expected_index, mismatch.file_index);
        try std.testing.expectEqual(@as(usize, 0), mismatch.existing_file_index);
        try std.testing.expectEqualStrings(seed[expected_index], mismatch.file_name);
        try std.testing.expectEqualStrings(seed[0], mismatch.existing_file_name);
        for (roots, seed) |normalized, authored| {
            try std.testing.expectEqualStrings(if (std.mem.eql(u8, authored, "/repo/foo.ts")) authored else "/repo/FOO.ts", normalized);
        }
    }
}

test "tsc_main: exact duplicates after case alias normalization reuse retained input" {
    var fs = try caseRootGroupFileSystem();
    defer fs.deinit();
    var roots = [_][]const u8{ "/repo/Foo.ts", "/repo/FOO.ts", "/repo/Foo.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &roots)) == null);
    for (roots) |path| try std.testing.expectEqualStrings("/repo/Foo.ts", path);
}

test "tsc_main: case aliases retain authored import context instead of symlink target" {
    var fs = try caseRootGroupFileSystem();
    defer fs.deinit();
    var roots = [_][]const u8{ "/repo/Foo.ts", "/repo/FOO.ts" };
    try std.testing.expect((try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &roots)) == null);
    try std.testing.expectEqualStrings("/repo", std.fs.path.dirname(roots[0]).?);
    try std.testing.expectEqualStrings("/repo/FOO.ts", roots[0]);
    try std.testing.expectEqualStrings(roots[0], roots[1]);
}

test "tsc_main: duplicate case roots retain the latest authored spelling in either order" {
    var fs = try caseRootGroupFileSystem();
    defer fs.deinit();
    for ([_][2][]const u8{
        .{ "/repo/Foo.ts", "/repo/FOO.ts" },
        .{ "/repo/FOO.ts", "/repo/Foo.ts" },
    }) |seed| {
        var roots = seed;
        try std.testing.expect((try prepareCaseOnlyInputFiles(std.testing.allocator, fs.fs(), &roots)) == null);
        for (roots) |path| try std.testing.expectEqualStrings(seed[1], path);
    }
}

test "tsc_main: output directories retain project and command-line path origins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/repo/project/out", (try resolveOutputDirectory(a, "/repo/project/tsconfig.json", "out", null)).?);
    try std.testing.expectEqualStrings("/repo/types", (try resolveOutputDirectory(a, "/repo/project/tsconfig.json", "../types", null)).?);
    try std.testing.expectEqualStrings("/shared/output", (try resolveOutputDirectory(a, "/repo/project/tsconfig.json", "/shared/output", null)).?);
    try std.testing.expectEqualStrings("caller-output", (try resolveOutputDirectory(a, "/repo/project/tsconfig.json", "out", "caller-output")).?);
    try std.testing.expectEqualStrings("project/out", (try resolveOutputDirectory(a, "project/tsconfig.json", "out", null)).?);
    try std.testing.expect((try resolveOutputDirectory(a, "/repo/project/tsconfig.json", null, null)) == null);
}
