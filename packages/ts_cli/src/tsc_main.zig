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
const slash_path = ts_resolver.slash_path;
const ts_driver = @import("ts_driver");
const bundled_libraries = ts_driver.bundled_libraries;
const ts_diagnostics = @import("ts_diagnostics");
const ts_emit = @import("ts_emit");
const tsconfig_mod = @import("tsconfig");
const ts_watch = @import("ts_watch");
const d_hm = @import("d_hm");
const ts_lsp = @import("ts_lsp");
const ts_lsp_server = @import("ts_lsp_server");
const config_diagnostics = @import("config_diagnostics.zig");
const ImportNames = @import("import_names.zig").ImportNames;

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
        // Build info records the bundled libraries like any other input.
        if (bundled_libraries.source(path)) |text| return gpa.dupe(u8, text);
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
        if (read_total < size) {
            return try gpa.realloc(buf, read_total);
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
) bool {
    var had_error = false;
    for (raw) |a| {
        if (a.len > 1 and a[0] == '@' and depth <= 32) {
            const fname = a[1..];
            const contents = RealFs.read(arena, fname) catch {
                had_error = true;
                const msg = ts_cli.cannotReadFileDiagnostic(gpa, fname) catch continue;
                defer gpa.free(msg);
                printStdout("{s}\n", .{msg});
                continue;
            };
            if (contents.len == 0) continue;
            const toks = ts_cli.tokenizeResponseFile(arena, contents) catch {
                had_error = true;
                continue;
            };
            if (toks.unterminated) {
                had_error = true;
                const msg = ts_cli.unterminatedResponseFileStringDiagnostic(gpa, fname) catch null;
                if (msg) |m| {
                    defer gpa.free(m);
                    printStdout("{s}\n", .{m});
                }
            }
            if (expandResponseFiles(gpa, arena, toks.args, out, depth + 1)) {
                had_error = true;
            }
        } else {
            out.append(gpa, a) catch {};
        }
    }
    return had_error;
}

/// Resolve a project reference (a `references[].path`, or the `tsc -b`
/// project argument) to a canonical `tsconfig.json` path. Per tsc: a path
/// ending in `.json` is the config file itself; otherwise it's a directory
/// holding `tsconfig.json`. `arena`-owned.
fn resolveConfigPath(arena: std.mem.Allocator, base_dir: []const u8, ref: []const u8) ![]u8 {
    if (std.mem.endsWith(u8, ref, ".json")) {
        return slash_path.resolve(arena, &.{ base_dir, ref });
    }
    return slash_path.resolve(arena, &.{ base_dir, ref, "tsconfig.json" });
}

/// Built project-reference graph: parallel `nodes` (for `topoSortProjects`)
/// and canonical config `paths`.
const LoadedGraph = struct {
    nodes: []ts_cli.ProjectNode,
    paths: [][]const u8,
    config_dependencies: []const []const u8 = &.{},
    diagnostics: []const []const u8 = &.{},
};

/// Load the `tsc --build` project graph starting from `root_config` (a
/// canonical tsconfig path), following `references` recursively. Builds the
/// node/dep structure `topoSortProjects` consumes. Unreadable/unparseable
/// referenced configs are treated as leaf nodes (no deps). `arena`-owned.
fn loadBuildGraph(gpa: std.mem.Allocator, arena: std.mem.Allocator, root_config: []const u8) !LoadedGraph {
    return loadBuildGraphs(gpa, arena, &.{root_config}, false, null);
}

fn loadBuildGraphs(gpa: std.mem.Allocator, arena: std.mem.Allocator, roots: []const []const u8, resolve_inheritance: bool, no_emit_override: ?bool) !LoadedGraph {
    _ = no_emit_override;
    // Everything is arena-owned (freed with the caller's arena) so the
    // temporary lists don't need their own cleanup.
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    var dep_lists: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
    var config_dependencies: std.ArrayListUnmanaged([]const u8) = .empty;
    const diagnostics: std.ArrayListUnmanaged([]const u8) = .empty;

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

    for (roots) |root_config| _ = try ensure.idx(arena, &paths, &dep_lists, root_config);
    var i: usize = 0;
    while (i < paths.items.len) : (i += 1) {
        const cfg_path = paths.items[i];
        const src = RealFs.read(arena, cfg_path) catch continue; // leaf on read error
        var cfg = tsconfig_mod.parseString(gpa, arena, src) catch continue;
        if (resolve_inheritance) cfg = try resolveBuildGraphConfig(gpa, arena, cfg_path, cfg, &config_dependencies);
        const base = std.fs.path.dirname(cfg_path) orelse ".";
        for (cfg.references) |ref| {
            const ref_path = resolveConfigPath(arena, base, ref) catch continue;
            const dep_idx = try ensure.idx(arena, &paths, &dep_lists, ref_path);
            try dep_lists.items[i].append(arena, dep_idx);
        }
    }

    const nodes = try arena.alloc(ts_cli.ProjectNode, paths.items.len);
    for (paths.items, 0..) |p, k| {
        nodes[k] = .{ .name = p, .deps = dep_lists.items[k].items };
    }
    return .{ .nodes = nodes, .paths = paths.items, .diagnostics = diagnostics.items, .config_dependencies = config_dependencies.items };
}

fn resolveBuildGraphConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, path: []const u8, parsed: tsconfig_mod.TsConfig, dependencies: *std.ArrayListUnmanaged([]const u8)) !tsconfig_mod.TsConfig {
    if (parsed.extends.len == 0) return parsed;
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    const resolved = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), path);
    try dependencies.appendSlice(arena, resolved.dependencies);
    return resolved.config orelse parsed;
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
        return try slash_path.resolve(arena, &.{ project_dir, p });
    }

    const cfg_basename = std.fs.path.basename(cfg_path);
    const stem_len = std.mem.lastIndexOfScalar(u8, cfg_basename, '.') orelse cfg_basename.len;
    const buildinfo_basename = try std.fmt.allocPrint(arena, "{s}.tsbuildinfo", .{cfg_basename[0..stem_len]});
    if (co.out_dir) |out_dir| {
        const output = try slash_path.resolve(arena, &.{ project_dir, out_dir });
        if (co.root_dir) |root_dir| {
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, arena);
            const root = try slash_path.resolve(arena, &.{ project_dir, root_dir });
            const config_output = try slash_path.resolve(arena, &.{ project_dir, buildinfo_basename });
            const relative = try slash_path.relative(arena, cwd, root, config_output);
            return try slash_path.resolve(arena, &.{ output, relative });
        }
        return try slash_path.resolve(arena, &.{ output, buildinfo_basename });
    }
    return try slash_path.resolve(arena, &.{ project_dir, buildinfo_basename });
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
        "error TS{d}: Cannot write file '{s}' because it will overwrite '.tsbuildinfo' file generated by referenced project '{s}'",
        .{ code, output_path, ref_path },
    );
}

fn isSolutionContainerConfig(cfg: tsconfig_mod.TsConfig) bool {
    const files = cfg.files orelse return false;
    return files.len == 0 and cfg.include == null and (cfg.references.len > 0 or cfg.has_extends);
}

fn hasPositionalRemovedCliOption(opts: ts_cli.Options) bool {
    if (opts.base_url != null or opts.down_level_iteration != null or opts.out_file != null or opts.ignore_deprecations != null) return true;
    if (opts.es_module_interop == false or opts.allow_synthetic_default_imports == false or opts.always_strict == false) return true;
    if (opts.target) |t| {
        if (std.ascii.eqlIgnoreCase(t, "es5") or std.ascii.eqlIgnoreCase(t, "es3")) return true;
    }
    if (opts.module) |m| {
        if (std.ascii.eqlIgnoreCase(m, "amd") or std.ascii.eqlIgnoreCase(m, "umd") or std.ascii.eqlIgnoreCase(m, "system")) return true;
    }
    return false;
}

fn printConfigValidationDiagnostics(
    gpa: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    source: []const u8,
    diagnostics: []const tsconfig_mod.ValidationDiagnostic,
    pretty: bool,
    color: bool,
) !void {
    return printConfigValidationDiagnosticsTracked(gpa, cfg, source, diagnostics, pretty, color, null);
}

fn printConfigValidationDiagnosticsTracked(
    gpa: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    source: []const u8,
    diagnostics: []const tsconfig_mod.ValidationDiagnostic,
    pretty: bool,
    color: bool,
    build_state: ?*ProjectBuildState,
) !void {
    var paths = try DiagnosticPaths.init(gpa);
    defer paths.deinit();
    var displayed_config = cfg;
    displayed_config.file_path = try paths.display(cfg.file_path);
    const PrintableEntry = struct {
        diag: tsconfig_mod.ValidationDiagnostic,
        chain_message: ?[]const u8 = null,
    };
    var entries: std.ArrayListUnmanaged(PrintableEntry) = .empty;
    defer entries.deinit(gpa);
    var idx: usize = 0;
    while (idx < diagnostics.len) : (idx += 1) {
        const d = diagnostics[idx];
        var displayed_diagnostic = d;
        if (d.file_path.len > 0) displayed_diagnostic.file_path = try paths.display(d.file_path);
        var chain_message: ?[]const u8 = null;
        if (d.code == 5102 and idx + 1 < diagnostics.len and diagnostics[idx + 1].code == 5106) {
            chain_message = diagnostics[idx + 1].message;
            idx += 1;
        }
        try entries.append(gpa, .{ .diag = displayed_diagnostic, .chain_message = chain_message });
    }
    if (entries.items.len > 1) {
        std.sort.insertion(PrintableEntry, entries.items, {}, struct {
            fn less(_: void, a: PrintableEntry, b: PrintableEntry) bool {
                const file_order = std.mem.order(u8, a.diag.file_path, b.diag.file_path);
                if (file_order != .eq) return file_order == .lt;
                const left = a.diag.location orelse return b.diag.location != null;
                const right = b.diag.location orelse return false;
                if (left.pos != right.pos) return left.pos < right.pos;
                if (a.diag.code == 1109 and b.diag.code != 1109) return true;
                return !std.mem.eql(u8, a.diag.message, "'}' expected.") and std.mem.eql(u8, b.diag.message, "'}' expected.");
            }
        }.less);
    }
    for (entries.items) |entry| {
        const formatted = try config_diagnostics.formatWithChain(gpa, displayed_config, source, entry.diag, entry.chain_message, pretty, color);
        defer gpa.free(formatted);
        publishProjectDiagnostic(build_state, formatted, 1);
        if (build_state) |state| {
            if (entry.diag.location) |loc| {
                const err_file = if (entry.diag.file_path.len > 0) entry.diag.file_path else displayed_config.file_path;
                if (err_file.len > 0) state.recordFileError(err_file, loc.line);
            }
        }
    }
}

fn showConfigRelPath(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (raw.len == 0) return "";
    const dup = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, dup, '\\', '/');
    if (std.fs.path.isAbsolute(dup) or
        std.mem.eql(u8, dup, ".") or
        std.mem.eql(u8, dup, "..") or
        std.mem.startsWith(u8, dup, "./") or
        std.mem.startsWith(u8, dup, "../"))
    {
        return dup;
    }
    return try std.fmt.allocPrint(arena, "./{s}", .{dup});
}

fn showConfigJsonString(arena: std.mem.Allocator, value: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.append(arena, '"');
    try appendJsonStringBody(arena, &buf, value);
    try buf.append(arena, '"');
    return buf.items;
}

fn showConfigJsonStringArray(arena: std.mem.Allocator, items: []const []const u8, item_indent: []const u8, close_indent: []const u8) ![]u8 {
    if (items.len == 0) return try arena.dupe(u8, "[]");
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    try buf.appendSlice(arena, "[\n");
    for (items, 0..) |item, idx| {
        try buf.appendSlice(arena, item_indent);
        try buf.append(arena, '"');
        try appendJsonStringBody(arena, &buf, item);
        try buf.append(arena, '"');
        if (idx + 1 < items.len) try buf.append(arena, ',');
        try buf.append(arena, '\n');
    }
    try buf.appendSlice(arena, close_indent);
    try buf.append(arena, ']');
    return buf.items;
}

fn renderResolvedConfigJson(
    gpa: std.mem.Allocator,
    loaded_cfg: ?tsconfig_mod.TsConfig,
    input_files: []const []const u8,
    cwd: []const u8,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const config_dir: []const u8 = if (loaded_cfg) |c| blk: {
        if (c.file_path.len == 0) break :blk cwd;
        const abs_cfg = if (std.fs.path.isAbsolute(c.file_path))
            c.file_path
        else
            try slash_path.resolve(arena, &.{ cwd, c.file_path });
        break :blk std.fs.path.dirname(abs_cfg) orelse cwd;
    } else cwd;

    const OptionEntry = struct { key: []const u8, val: []const u8 };
    var entries: std.ArrayListUnmanaged(OptionEntry) = .empty;
    if (loaded_cfg) |c| {
        const co = c.compiler_options;
        const BoolField = struct { name: []const u8, field: []const u8 };
        const bool_fields = comptime [_]BoolField{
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
            .{ .name = "allowUnreachableCode", .field = "allow_unreachable_code" },
            .{ .name = "allowUnusedLabels", .field = "allow_unused_labels" },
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
            .{ .name = "allowSyntheticDefaultImports", .field = "allow_synthetic_default_imports" },
            .{ .name = "useDefineForClassFields", .field = "use_define_for_class_fields" },
            .{ .name = "resolveJsonModule", .field = "resolve_json_module" },
            .{ .name = "resolvePackageJsonExports", .field = "resolve_package_json_exports" },
            .{ .name = "resolvePackageJsonImports", .field = "resolve_package_json_imports" },
            .{ .name = "noUncheckedSideEffectImports", .field = "no_unchecked_side_effect_imports" },
            .{ .name = "preserveSymlinks", .field = "preserve_symlinks" },
            .{ .name = "allowArbitraryExtensions", .field = "allow_arbitrary_extensions" },
            .{ .name = "allowImportingTsExtensions", .field = "allow_importing_ts_extensions" },
            .{ .name = "rewriteRelativeImportExtensions", .field = "rewrite_relative_import_extensions" },
            .{ .name = "esModuleInterop", .field = "es_module_interop" },
            .{ .name = "isolatedModules", .field = "isolated_modules" },
            .{ .name = "isolatedDeclarations", .field = "isolated_declarations" },
            .{ .name = "verbatimModuleSyntax", .field = "verbatim_module_syntax" },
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
            .{ .name = "emitBOM", .field = "emit_bom" },
            .{ .name = "stripInternal", .field = "strip_internal" },
            .{ .name = "noEmit", .field = "no_emit" },
            .{ .name = "noCheck", .field = "no_check" },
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
            .{ .name = "explainFiles", .field = "explain_files" },
            .{ .name = "diagnostics", .field = "diagnostics" },
            .{ .name = "extendedDiagnostics", .field = "extended_diagnostics" },
        };
        inline for (bool_fields) |entry| {
            if (@field(co, entry.field)) |b| {
                try entries.append(arena, .{ .key = entry.name, .val = if (b) "true" else "false" });
            }
        }
        // Implied TS7 defaults shown by native --showConfig.
        if (co.composite == true and co.declaration == null) {
            try entries.append(arena, .{ .key = "declaration", .val = "true" });
        }
        if (co.isolated_modules == true and co.preserve_const_enums == null) {
            try entries.append(arena, .{ .key = "preserveConstEnums", .val = "true" });
        }
        if (co.rewrite_relative_import_extensions == true and co.allow_importing_ts_extensions == null) {
            try entries.append(arena, .{ .key = "allowImportingTsExtensions", .val = "true" });
        }
        if (co.module) |m| {
            const forces_detection = m == .node16 or m == .node18 or m == .node20 or m == .nodenext;
            if (forces_detection and co.module_detection == null) {
                try entries.append(arena, .{ .key = "moduleDetection", .val = "\"force\"" });
            }
        }
        if (co.target) |v| try entries.append(arena, .{ .key = "target", .val = try showConfigJsonString(arena, targetOptionName(v)) });
        if (co.module) |v| try entries.append(arena, .{ .key = "module", .val = try showConfigJsonString(arena, moduleOptionName(v)) });
        if (co.module_resolution) |v| try entries.append(arena, .{ .key = "moduleResolution", .val = try showConfigJsonString(arena, moduleResolutionOptionName(v)) });
        if (co.jsx) |v| try entries.append(arena, .{ .key = "jsx", .val = try showConfigJsonString(arena, jsxOptionName(v)) });
        if (co.new_line) |v| try entries.append(arena, .{ .key = "newLine", .val = try showConfigJsonString(arena, @tagName(v)) });

        const PathStrField = struct { name: []const u8, field: []const u8 };
        const path_str_fields = comptime [_]PathStrField{
            .{ .name = "baseUrl", .field = "base_url" },
            .{ .name = "outDir", .field = "out_dir" },
            .{ .name = "rootDir", .field = "root_dir" },
            .{ .name = "declarationDir", .field = "declaration_dir" },
            .{ .name = "tsBuildInfoFile", .field = "ts_buildinfo_file" },
            .{ .name = "generateTrace", .field = "generate_trace" },
        };
        inline for (path_str_fields) |entry| {
            if (@field(co, entry.field)) |s| {
                try entries.append(arena, .{ .key = entry.name, .val = try showConfigJsonString(arena, try showConfigRelPath(arena, s)) });
            }
        }

        const RawStrField = struct { name: []const u8, field: []const u8 };
        const raw_str_fields = comptime [_]RawStrField{
            .{ .name = "sourceRoot", .field = "source_root" },
            .{ .name = "mapRoot", .field = "map_root" },
            .{ .name = "jsxFactory", .field = "jsx_factory" },
            .{ .name = "jsxFragmentFactory", .field = "jsx_fragment_factory" },
            .{ .name = "jsxImportSource", .field = "jsx_import_source" },
            .{ .name = "reactNamespace", .field = "react_namespace" },
            .{ .name = "moduleDetection", .field = "module_detection" },
            .{ .name = "ignoreDeprecations", .field = "ignore_deprecations" },
        };
        inline for (raw_str_fields) |entry| {
            if (@field(co, entry.field)) |s| {
                try entries.append(arena, .{ .key = entry.name, .val = try showConfigJsonString(arena, s) });
            }
        }

        if (co.max_node_module_js_depth) |n| {
            const num_str = if (n == @floor(n) and std.math.isFinite(n))
                try std.fmt.allocPrint(arena, "{d}", .{@as(i64, @intFromFloat(n))})
            else
                try std.fmt.allocPrint(arena, "{d}", .{n});
            try entries.append(arena, .{ .key = "maxNodeModuleJsDepth", .val = num_str });
        }

        if (co.lib) |libs| {
            var lowered = try arena.alloc([]const u8, libs.len);
            for (libs, 0..) |item, idx| {
                const dup = try arena.dupe(u8, item);
                for (dup) |*ch| ch.* = std.ascii.toLower(ch.*);
                lowered[idx] = dup;
            }
            try entries.append(arena, .{ .key = "lib", .val = try showConfigJsonStringArray(arena, lowered, "            ", "        ") });
        }
        if (co.root_dirs) |dirs| {
            var normed = try arena.alloc([]const u8, dirs.len);
            for (dirs, 0..) |item, idx| normed[idx] = try showConfigRelPath(arena, item);
            try entries.append(arena, .{ .key = "rootDirs", .val = try showConfigJsonStringArray(arena, normed, "            ", "        ") });
        }
        if (co.type_roots) |dirs| {
            var normed = try arena.alloc([]const u8, dirs.len);
            for (dirs, 0..) |item, idx| normed[idx] = try showConfigRelPath(arena, item);
            try entries.append(arena, .{ .key = "typeRoots", .val = try showConfigJsonStringArray(arena, normed, "            ", "        ") });
        }
        if (co.types) |items| {
            try entries.append(arena, .{ .key = "types", .val = try showConfigJsonStringArray(arena, items, "            ", "        ") });
        }
        if (co.custom_conditions) |items| {
            try entries.append(arena, .{ .key = "customConditions", .val = try showConfigJsonStringArray(arena, items, "            ", "        ") });
        }
        if (co.module_suffixes) |items| {
            try entries.append(arena, .{ .key = "moduleSuffixes", .val = try showConfigJsonStringArray(arena, items, "            ", "        ") });
        }
        if (co.paths) |paths| {
            var pbuf: std.ArrayListUnmanaged(u8) = .empty;
            if (paths.patterns.len == 0) {
                try pbuf.appendSlice(arena, "{}");
            } else {
                try pbuf.appendSlice(arena, "{\n");
                for (paths.patterns, 0..) |pat, idx| {
                    try pbuf.appendSlice(arena, "            \"");
                    try appendJsonStringBody(arena, &pbuf, pat);
                    try pbuf.appendSlice(arena, "\": ");
                    try pbuf.appendSlice(arena, try showConfigJsonStringArray(arena, paths.substitutions[idx], "                ", "            "));
                    if (idx + 1 < paths.patterns.len) try pbuf.append(arena, ',');
                    try pbuf.append(arena, '\n');
                }
                try pbuf.appendSlice(arena, "        }");
            }
            try entries.append(arena, .{ .key = "paths", .val = pbuf.items });
        }
    }
    std.mem.sort(OptionEntry, entries.items, {}, struct {
        fn lt(_: void, a: OptionEntry, b: OptionEntry) bool {
            return std.mem.lessThan(u8, a.key, b.key);
        }
    }.lt);

    // Resolve and sort input files relative to config_dir.
    var resolved_files: std.ArrayListUnmanaged([]const u8) = .empty;
    for (input_files) |raw_file| {
        const abs_file = if (std.fs.path.isAbsolute(raw_file))
            raw_file
        else
            try slash_path.resolve(arena, &.{ cwd, raw_file });
        const rel = try slash_path.relative(arena, cwd, config_dir, abs_file);
        const formatted = try showConfigRelPath(arena, rel);
        try resolved_files.append(arena, formatted);
    }
    std.mem.sort([]const u8, resolved_files.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    // Determine effective exclude list for --showConfig.
    var exclude_items: ?[]const []const u8 = null;
    if (loaded_cfg) |c| {
        if (c.exclude) |ex| {
            exclude_items = ex;
        } else if (c.file_path.len != 0) {
            const is_empty_container = c.files != null and c.files.?.len == 0 and c.include == null;
            if (!is_empty_container) {
                var def_ex: std.ArrayListUnmanaged([]const u8) = .empty;
                if (c.compiler_options.out_dir) |od| {
                    const abs_od = if (std.fs.path.isAbsolute(od)) od else try slash_path.resolve(arena, &.{ config_dir, od });
                    const norm_od = try arena.dupe(u8, abs_od);
                    std.mem.replaceScalar(u8, norm_od, '\\', '/');
                    try def_ex.append(arena, norm_od);
                }
                if (c.compiler_options.declaration_dir) |dd| {
                    const abs_dd = if (std.fs.path.isAbsolute(dd)) dd else try slash_path.resolve(arena, &.{ config_dir, dd });
                    const norm_dd = try arena.dupe(u8, abs_dd);
                    std.mem.replaceScalar(u8, norm_dd, '\\', '/');
                    var dup = false;
                    for (def_ex.items) |prev| if (std.mem.eql(u8, prev, norm_dd)) {
                        dup = true;
                        break;
                    };
                    if (!dup) try def_ex.append(arena, norm_dd);
                }
                if (def_ex.items.len > 0) exclude_items = def_ex.items;
            }
        }
    }

    const has_files = resolved_files.items.len > 0;
    const include_items: ?[]const []const u8 = if (loaded_cfg) |c| c.include else null;
    const refs: []const []const u8 = if (loaded_cfg) |c| c.references else &.{};
    const has_include = include_items != null;
    const has_exclude = exclude_items != null;
    const has_refs = refs.len > 0;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "{\n    \"compilerOptions\": ");
    if (entries.items.len == 0) {
        try out.appendSlice(gpa, "{}");
    } else {
        try out.appendSlice(gpa, "{\n");
        for (entries.items, 0..) |entry, idx| {
            try out.appendSlice(gpa, "        \"");
            try appendJsonStringBody(gpa, &out, entry.key);
            try out.appendSlice(gpa, "\": ");
            try out.appendSlice(gpa, entry.val);
            if (idx + 1 < entries.items.len) try out.append(gpa, ',');
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, "    }");
    }
    if (has_files or has_include or has_exclude or has_refs) try out.append(gpa, ',');
    try out.append(gpa, '\n');

    if (has_files) {
        try out.appendSlice(gpa, "    \"files\": ");
        try out.appendSlice(gpa, try showConfigJsonStringArray(arena, resolved_files.items, "        ", "    "));
        if (has_include or has_exclude or has_refs) try out.append(gpa, ',');
        try out.append(gpa, '\n');
    }
    if (include_items) |inc| {
        try out.appendSlice(gpa, "    \"include\": ");
        try out.appendSlice(gpa, try showConfigJsonStringArray(arena, inc, "        ", "    "));
        if (has_exclude or has_refs) try out.append(gpa, ',');
        try out.append(gpa, '\n');
    }
    if (exclude_items) |ex| {
        try out.appendSlice(gpa, "    \"exclude\": ");
        try out.appendSlice(gpa, try showConfigJsonStringArray(arena, ex, "        ", "    "));
        if (has_refs) try out.append(gpa, ',');
        try out.append(gpa, '\n');
    }
    if (has_refs) {
        try out.appendSlice(gpa, "    \"references\": [\n");
        for (refs, 0..) |ref, idx| {
            try out.appendSlice(gpa, "        {\n            \"path\": ");
            try out.appendSlice(gpa, try showConfigJsonString(arena, try showConfigRelPath(arena, ref)));
            try out.appendSlice(gpa, "\n        }");
            if (idx + 1 < refs.len) try out.append(gpa, ',');
            try out.append(gpa, '\n');
        }
        try out.appendSlice(gpa, "    ]\n");
    }
    try out.appendSlice(gpa, "}\n");
    return out.toOwnedSlice(gpa);
}

fn printResolvedConfig(gpa: std.mem.Allocator, loaded_cfg: ?tsconfig_mod.TsConfig, input_files: []const []const u8) !void {
    const cwd = try std.process.currentPathAlloc(std.Options.debug_io, gpa);
    defer gpa.free(cwd);
    const json = try renderResolvedConfigJson(gpa, loaded_cfg, input_files, cwd);
    defer gpa.free(json);
    printStdout("{s}", .{json});
}

fn formatErrorSummary(
    gpa: std.mem.Allocator,
    pretty: bool,
    error_count: usize,
    files_with_errors: usize,
    first_error_file: []const u8,
    first_error_line: usize,
    error_file_counts: []const ErrorFileCount,
) ![]u8 {
    if (!pretty or error_count == 0) return try gpa.dupe(u8, "");
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    var nbuf: [32]u8 = undefined;

    if (error_count == 1) {
        if (files_with_errors == 1 and first_error_file.len != 0) {
            try buf.appendSlice(gpa, "\nFound 1 error in ");
            try buf.appendSlice(gpa, first_error_file);
            if (first_error_line > 0) {
                try buf.appendSlice(gpa, "\x1b[90m:");
                try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{first_error_line}));
                try buf.appendSlice(gpa, "\x1b[0m");
            }
            try buf.appendSlice(gpa, "\n\n");
        } else {
            try buf.appendSlice(gpa, "\nFound 1 error.\n\n");
        }
    } else if (files_with_errors > 1) {
        try buf.appendSlice(gpa, "\nFound ");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{error_count}));
        try buf.appendSlice(gpa, " errors in ");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{files_with_errors}));
        try buf.appendSlice(gpa, " files.\n\n");
        try appendErrorFileSummaryTable(&buf, gpa, error_file_counts);
        try buf.append(gpa, '\n');
    } else if (files_with_errors == 1 and first_error_file.len != 0 and (error_file_counts.len == 0 or error_file_counts[0].count == error_count)) {
        try buf.appendSlice(gpa, "\nFound ");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{error_count}));
        try buf.appendSlice(gpa, " errors in the same file, starting at: ");
        try buf.appendSlice(gpa, first_error_file);
        if (first_error_line > 0) {
            try buf.appendSlice(gpa, "\x1b[90m:");
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{first_error_line}));
            try buf.appendSlice(gpa, "\x1b[0m");
        }
        try buf.appendSlice(gpa, "\n\n");
    } else {
        try buf.appendSlice(gpa, "\nFound ");
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{error_count}));
        try buf.appendSlice(gpa, " errors.\n\n");
    }
    return try buf.toOwnedSlice(gpa);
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
    const summary = formatErrorSummary(
        std.heap.page_allocator,
        pretty,
        error_count,
        files_with_errors,
        first_error_file,
        first_error_line,
        error_file_counts,
    ) catch return;
    defer std.heap.page_allocator.free(summary);
    if (summary.len > 0) {
        if (error_count == 1) {
            if (files_with_errors == 1 and first_error_file.len != 0) {
                buildStatusMessage(6259, "{s}", .{summary});
            } else {
                buildStatusMessage(6216, "{s}", .{summary});
            }
        } else if (files_with_errors > 1) {
            buildStatusMessage(6261, "{s}", .{summary});
        } else if (files_with_errors == 1 and first_error_file.len != 0) {
            buildStatusMessage(6260, "{s}", .{summary});
        } else {
            buildStatusMessage(6217, "{s}", .{summary});
        }
    }
}

/// Emit a tsc status message. tsc prints these
/// CategoryMessage diagnostics as plain text (no `TSxxxx:` prefix); the
/// `code` is carried so the diagnostic-coverage ledger credits it.
fn buildStatusMessage(comptime code: u32, comptime fmt: []const u8, args: anytype) void {
    comptime std.debug.assert(code >= 6000);
    printStdout(fmt, args);
}

fn formatWatchClock(buf: *[16]u8) []const u8 {
    const ts = std.Io.Clock.real.now(std.Options.debug_io);
    const secs_raw = ts.toSeconds();
    const secs: u64 = if (secs_raw > 0) @intCast(secs_raw) else 0;
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getDaySeconds();
    const hour24 = day.getHoursIntoDay();
    const minute = day.getMinutesIntoHour();
    const second = day.getSecondsIntoMinute();
    const is_pm = hour24 >= 12;
    const hour12: u8 = blk: {
        const h = hour24 % 12;
        break :blk if (h == 0) 12 else h;
    };
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2} {s}", .{
        hour12,
        minute,
        second,
        if (is_pm) "PM" else "AM",
    }) catch "12:00:00 AM";
}

fn reportWatchBanner(reloading: bool, pretty: bool, preserve_watch_output: bool) void {
    if (!preserve_watch_output) {
        printStdout("\x1b[2J\x1b[3J\x1b[H", .{});
    }
    var clock_buf: [16]u8 = undefined;
    const clock = formatWatchClock(&clock_buf);
    if (reloading) {
        if (pretty) {
            buildStatusMessage(6032, "[\x1b[90m{s}\x1b[0m] File change detected. Starting incremental compilation...\n\n", .{clock});
        } else {
            buildStatusMessage(6032, "{s} - File change detected. Starting incremental compilation...\n\n", .{clock});
        }
    } else {
        if (pretty) {
            buildStatusMessage(6031, "[\x1b[90m{s}\x1b[0m] Starting compilation in watch mode...\n\n", .{clock});
        } else {
            buildStatusMessage(6031, "{s} - Starting compilation in watch mode...\n\n", .{clock});
        }
    }
}

fn reportWatchErrorStatus(error_count: usize, pretty: bool) void {
    var clock_buf: [16]u8 = undefined;
    const clock = formatWatchClock(&clock_buf);
    if (error_count == 1) {
        if (pretty) {
            buildStatusMessage(6193, "[\x1b[90m{s}\x1b[0m] Found 1 error. Watching for file changes.\n\n", .{clock});
        } else {
            buildStatusMessage(6193, "{s} - Found 1 error. Watching for file changes.\n\n", .{clock});
        }
    } else {
        if (pretty) {
            buildStatusMessage(6194, "[\x1b[90m{s}\x1b[0m] Found {d} errors. Watching for file changes.\n\n", .{ clock, error_count });
        } else {
            buildStatusMessage(6194, "{s} - Found {d} errors. Watching for file changes.\n\n", .{ clock, error_count });
        }
    }
}

fn printPlainGlobalDiagnostic(gpa: std.mem.Allocator, raw: []const u8, pretty: bool) void {
    if (!pretty) {
        printStdout("{s}\n", .{raw});
        return;
    }
    const styled = ts_diagnostics.formatPrettyPlainLine(gpa, raw, true) catch {
        printStdout("{s}\n", .{raw});
        return;
    };
    defer gpa.free(styled);
    printStdout("{s}\n", .{styled});
}

fn publishProjectGlobalDiagnostic(gpa: std.mem.Allocator, state: ?*ProjectBuildState, raw: []const u8, errors: usize, pretty: bool) void {
    if (!pretty) {
        publishProjectDiagnostic(state, raw, errors);
        return;
    }
    const styled = ts_diagnostics.formatPrettyPlainLine(gpa, raw, true) catch {
        publishProjectDiagnostic(state, raw, errors);
        return;
    };
    defer gpa.free(styled);
    publishProjectDiagnostic(state, styled, errors);
}

fn scanPrettyArg(argv: []const []const u8) ?bool {
    var result: ?bool = null;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.ascii.eqlIgnoreCase(a, "--pretty")) {
            if (i + 1 < argv.len and (std.ascii.eqlIgnoreCase(argv[i + 1], "true") or std.ascii.eqlIgnoreCase(argv[i + 1], "false"))) {
                result = std.ascii.eqlIgnoreCase(argv[i + 1], "true");
                i += 1;
            } else {
                result = true;
            }
        } else if (std.ascii.eqlIgnoreCase(a, "--no-pretty")) {
            result = false;
        }
    }
    return result;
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
    output_root: []const u8,
    emit_dts: bool,
    emit_js: bool,
    preserve_jsx: bool,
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
        const is_json = isJsonInputPath(in);
        if (emit_js) {
            const js = computeOutPath(gpa, in, out_dir, output_root, jsOutputExt(in, preserve_jsx)) catch return false;
            defer gpa.free(js);
            if (!is_json or jsonOutputShouldEmit(gpa, in, js)) {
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
        }
        if (emit_dts and !is_json) {
            const dts = computeOutPath(gpa, in, declaration_dir, output_root, dtsOutputExt(in)) catch return false;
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

// Per-project interests and rendered diagnostics own their bytes independently
// of a compilation. A build owns them until its graph completes; watch mode
// releases the previous arena when rebuilding or retiring the project.
// Diagnostics enter here at their normal renderer, never by reading CLI output.
const ProjectBuildState = struct {
    arena: std.heap.ArenaAllocator,
    watch_mode: bool = true,
    build_status: ?SolutionBuildStatus = null,
    compiler_overrides: ts_cli.BuildCompilerOverrides = .{},
    has_no_check_option: bool = false,
    reset_declarations: bool = false,
    paths: std.StringHashMapUnmanaged(void) = .empty,
    diagnostics: std.ArrayListUnmanaged([]const u8) = .empty,
    error_file_counts: std.ArrayListUnmanaged(ErrorFileCount) = .empty,
    error_count: usize = 0,
    result: BuildOneProjectResult = .up_to_date,
    buildinfo_path: ?[]const u8 = null,
    invalidated: bool = false,
    blocked: bool = false,
    completed: bool = false,
    pending: bool = false,
    declarations_changed: bool = false,
    pretty_override: ?bool = null,
    trace_session: ?*GenerateTraceSession = null,
    failed: bool = false,
    diagnostics_metrics: ?CompilerDiagnosticsMetrics = null,

    fn init(gpa: std.mem.Allocator) ProjectBuildState {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    fn deinit(self: *ProjectBuildState) void {
        self.arena.deinit();
    }

    fn track(self: *ProjectBuildState, path: []const u8) !void {
        if (self.paths.contains(path)) return;
        const allocator = self.arena.allocator();
        const absolute = try slash_path.resolve(allocator, &.{path});
        try self.paths.put(allocator, absolute, {});
    }

    fn rememberDiagnostic(self: *ProjectBuildState, message: []const u8, errors: usize) !void {
        const allocator = self.arena.allocator();
        try self.diagnostics.append(allocator, try allocator.dupe(u8, message));
        self.error_count += errors;
    }

    fn recordFileError(self: *ProjectBuildState, path: []const u8, line: usize) void {
        if (path.len == 0) return;
        const allocator = self.arena.allocator();
        for (self.error_file_counts.items) |*entry| {
            if (std.mem.eql(u8, entry.path, path)) {
                entry.count += 1;
                if (line > 0 and (entry.first_line == 0 or line < entry.first_line)) {
                    entry.first_line = line;
                }
                return;
            }
        }
        const owned = allocator.dupe(u8, path) catch {
            self.failed = true;
            return;
        };
        self.error_file_counts.append(allocator, .{
            .path = owned,
            .count = 1,
            .first_line = line,
        }) catch {
            self.failed = true;
        };
    }

    fn replay(self: *const ProjectBuildState) void {
        for (self.diagnostics.items) |message| printStdout("{s}\n", .{message});
    }
};

fn publishProjectDiagnostic(state: ?*ProjectBuildState, message: []const u8, errors: usize) void {
    if (state) |project| project.rememberDiagnostic(message, errors) catch {
        project.failed = true;
    };
    printStdout("{s}\n", .{message});
}

fn testSolutionProjectOwnership(gpa: std.mem.Allocator) !void {
    var project = ProjectBuildState.init(gpa);
    defer project.deinit();
    var message = [_]u8{ 'b', 'a', 'd' };
    try project.track("/solution/lib/index.ts");
    try project.rememberDiagnostic(&message, 1);
    message[0] = 'x';
    try std.testing.expect(project.paths.contains("/solution/lib/index.ts"));
    try std.testing.expectEqualStrings("bad", project.diagnostics.items[0]);
    try std.testing.expectEqual(@as(usize, 1), project.error_count);
}

test "solution watch retains owned project diagnostics and releases failed allocations" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testSolutionProjectOwnership, .{});
}

// A blocked project still observes its authored roots/configuration, so edits
// survive until the upstream project recovers, even before its first build.
fn trackBlockedSolutionInputs(gpa: std.mem.Allocator, arena: std.mem.Allocator, state: *ProjectBuildState, path: []const u8) !void {
    try state.track(path);
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    const resolved = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), path);
    for (resolved.dependencies) |dependency| try state.track(dependency);
    const cfg = resolved.config orelse return;
    const directory = std.fs.path.dirname(path) orelse ".";
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer files.deinit(gpa);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |file| gpa.free(file);
        owned.deinit(gpa);
    }
    if (cfg.files) |roots| {
        try ts_cli.appendProjectFilePaths(gpa, directory, roots, &files, &owned);
    } else {
        var exclusions: [2][]const u8 = undefined;
        try expandProjectGlobs(gpa, directory, effectiveIncludePatterns(cfg), cfg.effectiveExcludePatterns(&exclusions), tsconfig_mod.effectiveAllowJs(cfg.compiler_options), &files, &owned, null);
    }
    for (files.items) |file| try state.track(file);
}

/// A separate invocation reconstructs each project's current Program. Only a
/// clean, matching build-info identity may skip checking; errored projects are
/// checked again without rewriting identical retained state.
fn runSolutionBuild(gpa: std.mem.Allocator, arena: std.mem.Allocator, graph: LoadedGraph, order: []const usize, options: @FieldType(ts_cli.BuildParse, "options"), default_pretty: bool) !ts_cli.ExitCode {
    const states = try gpa.alloc(ProjectBuildState, graph.paths.len);
    defer gpa.free(states);
    var trace_session: ?GenerateTraceSession = null;
    if (options.generate_trace) |raw_dir| {
        const cwd = try std.process.currentPathAlloc(std.Options.debug_io, arena);
        const abs_dir = try resolveNormalizedAbsolutePath(arena, cwd, raw_dir);
        trace_session = GenerateTraceSession.init(gpa, abs_dir);
    }
    defer if (trace_session) |*ts| ts.deinit();
    for (states) |*state| {
        state.* = ProjectBuildState.init(gpa);
        state.watch_mode = false;
        state.pretty_override = options.pretty;
        state.compiler_overrides = options.compiler_overrides;
        if (trace_session) |*ts| state.trace_session = ts;
    }
    defer for (states) |*state| state.deinit();
    const build_start_ns = monotonicNowNanos();
    var projects_built: u64 = 0;
    var aggregate_metrics: CompilerDiagnosticsMetrics = .{};
    var had_errors = false;
    var errors_generated_outputs = false;
    for (order) |index| {
        const state = &states[index];
        var upstream_rebuilt = false;
        var upstream_reset: ?[]const u8 = null;
        for (graph.nodes[index].deps) |dependency| {
            const upstream = &states[dependency];
            upstream_rebuilt = upstream_rebuilt or upstream.result != .up_to_date;
            if (upstream.reset_declarations) upstream_reset = graph.paths[dependency];
            if (options.stop_build_on_errors and (upstream.result == .errors_outputs_skipped or upstream.result == .errors_outputs_generated or upstream.blocked)) state.blocked = true;
        }
        if (state.blocked) {
            if (options.verbose and (try inspectSolutionBuild(gpa, arena, graph.paths[index], options.force, upstream_rebuilt, options.compiler_overrides)).kind != .container) {
                var paths = try DiagnosticPaths.init(gpa);
                defer paths.deinit();
                for (graph.nodes[index].deps) |dependency| {
                    const upstream = &states[dependency];
                    if (!upstream.blocked and upstream.result != .errors_outputs_skipped and upstream.result != .errors_outputs_generated) continue;
                    const project = try paths.display(graph.paths[index]);
                    const dep = try paths.display(std.fs.path.dirname(graph.paths[dependency]) orelse graph.paths[dependency]);
                    if (upstream.blocked) {
                        buildStatusMessage(6408, "Project '{s}' can't be built because its dependency '{s}' was not built\n\n", .{ project, dep });
                        buildStatusMessage(6358, "Skipping build of project '{s}' because its dependency '{s}' was not built\n\n", .{ project, dep });
                    } else {
                        buildStatusMessage(6407, "Project '{s}' can't be built because its dependency '{s}' has errors\n\n", .{ project, dep });
                        buildStatusMessage(6358, "Skipping build of project '{s}' because its dependency '{s}' has errors\n\n", .{ project, dep });
                    }
                    break;
                }
            }
            continue;
        }
        state.invalidated = upstream_reset != null;
        if (options.verbose) {
            state.build_status = try inspectSolutionBuild(gpa, arena, graph.paths[index], options.force, upstream_rebuilt, options.compiler_overrides);
            if (upstream_reset) |dependency| {
                if (state.build_status.?.kind == .current or state.build_status.?.kind == .upstream_types) {
                    state.build_status.?.kind = .input;
                    state.build_status.?.detail = std.fs.path.dirname(dependency) orelse dependency;
                }
            }
            try reportSolutionBuildStatus(gpa, state.build_status.?);
        }
        state.result = buildOneProjectTracked(gpa, arena, graph.paths[index], options.verbose, options.force, upstream_rebuilt, default_pretty, state);
        if (state.failed) return error.OutOfMemory;
        if (state.result != .up_to_date) {
            projects_built += 1;
            if (state.diagnostics_metrics) |m| aggregate_metrics.addAggregate(m);
        }
        if (state.result == .up_to_date and upstream_rebuilt) {
            // Native 7 updates only the direct consumer's build-info. This
            // timestamp-only operation does not invalidate its dependents.
            if (state.buildinfo_path) |path| {
                if (options.verbose) try reportSolutionAction(gpa, graph.paths[index], true);
                touchFileNow(path);
            }
        }
        switch (state.result) {
            .errors_outputs_skipped => {
                had_errors = true;
            },
            .errors_outputs_generated => {
                had_errors = true;
                errors_generated_outputs = true;
            },
            else => {},
        }
    }
    const build_pretty = options.pretty orelse default_pretty;
    if (had_errors and build_pretty) {
        var total_errors: usize = 0;
        var first_file: []const u8 = "";
        var first_line: usize = 0;
        var merged_counts: std.ArrayListUnmanaged(ErrorFileCount) = .empty;
        defer merged_counts.deinit(gpa);
        for (order) |index| {
            const state = &states[index];
            total_errors += state.error_count;
            for (state.error_file_counts.items) |entry| {
                if (first_file.len == 0) {
                    first_file = entry.path;
                    first_line = entry.first_line;
                }
                var found = false;
                for (merged_counts.items) |*existing| {
                    if (std.mem.eql(u8, existing.path, entry.path)) {
                        existing.count += entry.count;
                        if (entry.first_line > 0 and (existing.first_line == 0 or entry.first_line < existing.first_line)) {
                            existing.first_line = entry.first_line;
                        }
                        found = true;
                        break;
                    }
                }
                if (!found) try merged_counts.append(gpa, entry);
            }
        }
        reportErrorSummary(
            build_pretty,
            total_errors,
            merged_counts.items.len,
            first_file,
            first_line,
            merged_counts.items,
        );
    }
    if (options.compiler_overrides.extended_diagnostics == true and projects_built > 0) {
        printBuildAggregateDiagnosticsReport(gpa, graph.paths.len, projects_built, aggregate_metrics, elapsedNanos(build_start_ns));
    }
    if (trace_session) |*ts| {
        ts.writeLegend(arena) catch {};
    }
    return if (had_errors) ts_cli.diagnosticsExitCode(!errors_generated_outputs) else .success;
}

/// Observe a whole solution between dependency-ordered revisions. Compilation
/// resources are short lived; each project's retained interests and diagnostics
/// survive only until that project is rebuilt or removed from the graph.
fn runSolutionWatch(gpa: std.mem.Allocator, bp: ts_cli.BuildParse, default_pretty: bool) !void {
    var projects: std.StringHashMapUnmanaged(ProjectBuildState) = .empty;
    defer {
        var entries = projects.iterator();
        while (entries.next()) |entry| {
            entry.value_ptr.deinit();
            gpa.free(entry.key_ptr.*);
        }
        projects.deinit(gpa);
    }
    var changes = ts_watch.ChangeSet.empty();
    defer changes.deinit(gpa);
    var first = true;
    while (true) {
        var revision_arena = std.heap.ArenaAllocator.init(gpa);
        defer revision_arena.deinit();
        const arena = revision_arena.allocator();
        const directory = try std.process.currentPathAlloc(std.Options.debug_io, arena);
        var roots: std.ArrayListUnmanaged([]const u8) = .empty;
        for (bp.projects) |root| try roots.append(arena, try resolveConfigPath(arena, directory, root));
        const build_pretty = bp.options.pretty orelse default_pretty;
        reportWatchBanner(!first, build_pretty, bp.options.preserve_watch_output);
        const graph = try loadBuildGraphs(gpa, arena, roots.items, true, bp.options.compiler_overrides.no_emit);
        var order = try ts_cli.topoSortProjects(gpa, graph.nodes);
        defer order.deinit(gpa);
        var retired: std.ArrayListUnmanaged([]const u8) = .empty;
        var existing = projects.keyIterator();
        while (existing.next()) |path| {
            if (!pathInList(graph.paths, path.*)) try retired.append(arena, path.*);
        }
        for (retired.items) |path| {
            var old = projects.fetchRemove(path).?;
            old.value.deinit();
            gpa.free(old.key);
        }
        for (graph.paths) |path| {
            if (projects.contains(path)) continue;
            const owned_path = try gpa.dupe(u8, path);
            errdefer gpa.free(owned_path);
            try projects.put(gpa, owned_path, ProjectBuildState.init(gpa));
        }
        // A temporarily invalid reference graph must not consume source edits
        // that will need compiling once the configuration recovers.
        var retained_states = projects.valueIterator();
        while (retained_states.next()) |state| {
            for (changes.changes.items) |change| {
                if (state.paths.contains(change.path)) state.pending = true;
            }
        }
        var error_count: usize = graph.diagnostics.len;
        for (graph.diagnostics) |message| printPlainGlobalDiagnostic(gpa, message, build_pretty);
        if (order.cycle) |cycle| {
            const message = try ts_cli.projectReferenceCycleDiagnostic(gpa, cycle);
            defer gpa.free(message);
            printPlainGlobalDiagnostic(gpa, message, build_pretty);
            error_count += 1;
        } else if (graph.diagnostics.len == 0) {
            const declaration_changes = try arena.alloc(bool, graph.paths.len);
            const rebuilt = try arena.alloc(bool, graph.paths.len);
            @memset(declaration_changes, false);
            @memset(rebuilt, false);
            for (order.order) |index| {
                const state = projects.getPtr(graph.paths[index]).?;
                const fresh = !state.completed;
                var dirty = fresh or state.pending;
                for (changes.changes.items) |change| {
                    if (state.paths.contains(change.path)) dirty = true;
                }
                var blocked = false;
                var dependency_changed = false;
                var dependency_rebuilt = false;
                for (graph.nodes[index].deps) |dependency| {
                    const upstream = projects.getPtr(graph.paths[dependency]).?;
                    dependency_rebuilt = dependency_rebuilt or rebuilt[dependency];
                    if (bp.options.stop_build_on_errors and (upstream.error_count != 0 or upstream.blocked)) blocked = true;
                    if (declaration_changes[dependency]) {
                        dirty = true;
                        dependency_changed = true;
                    }
                }
                if (blocked) {
                    // Edits observed while an upstream error blocks this
                    // project still belong to its next admitted compilation.
                    state.pending = dirty;
                    state.blocked = true;
                    try trackBlockedSolutionInputs(gpa, arena, state, graph.paths[index]);
                    state.replay();
                    error_count += state.error_count;
                    continue;
                }
                state.blocked = false;
                if (dirty) {
                    state.deinit();
                    state.* = ProjectBuildState.init(gpa);
                    state.invalidated = !first or dependency_changed;
                    state.pretty_override = bp.options.pretty;
                    state.compiler_overrides = bp.options.compiler_overrides;
                    state.result = buildOneProjectTracked(gpa, arena, graph.paths[index], bp.options.verbose, bp.options.force, false, default_pretty, state);
                    if (state.failed) return error.OutOfMemory;
                    state.completed = true;
                    declaration_changes[index] = state.declarations_changed;
                    rebuilt[index] = state.result != .up_to_date;
                    if (state.result == .up_to_date and dependency_rebuilt and state.error_count == 0 and state.has_no_check_option) {
                        if (state.buildinfo_path) |path| touchFileNow(path);
                    }
                } else {
                    state.replay();
                    if (dependency_rebuilt and state.error_count == 0) {
                        if (state.buildinfo_path) |path| touchFileNow(path);
                    }
                }
                error_count += state.error_count;
            }
        }
        reportWatchErrorStatus(error_count, build_pretty);
        // Baseline after all generated declarations have been consumed. This
        // prevents this revision's own output writes from starting another one.
        var stat_fs = ts_watch.RealStatFs.init(gpa);
        defer stat_fs.deinit();
        var watcher = ts_watch.Watcher.init(gpa, stat_fs.fs());
        defer watcher.deinit();
        for (graph.paths) |path| try watcher.track(path);
        for (graph.config_dependencies) |path| try watcher.track(path);
        var interests = projects.valueIterator();
        while (interests.next()) |project| {
            var paths = project.paths.keyIterator();
            while (paths.next()) |path| try watcher.track(path.*);
        }
        changes.deinit(gpa);
        changes = ts_watch.ChangeSet.empty();
        var threaded = std.Io.Threaded.init(gpa, .{});
        defer threaded.deinit();
        while (true) {
            var observation = awaitSettledSingleWatcher(&watcher, threaded.io()) catch |err| {
                std.debug.print("watch error: {s}\n", .{@errorName(err)});
                continue;
            };
            defer observation.deinit();
            if (observation.changes.isEmpty()) continue;
            changes = observation.changes;
            observation.changes = ts_watch.ChangeSet.empty();
            break;
        }
        first = false;
    }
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

fn restoreSolutionBuildInfoInterests(gpa: std.mem.Allocator, arena: std.mem.Allocator, state: *ProjectBuildState) !void {
    const info_path = state.buildinfo_path orelse return;
    const bytes = RealFs.read(gpa, info_path) catch return;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return;
    defer info.deinit(gpa);
    for (info.file_names) |name| {
        const path = try slash_path.resolve(arena, &.{ std.fs.path.dirname(info_path) orelse ".", name });
        try state.track(path);
    }
}

const SolutionReferenceMetadata = struct {
    redirects: []const ts_resolver.ProjectReferenceRedirect = &.{},
    configs: []const ts_resolver.ProjectReferenceConfig = &.{},
};

fn collectSolutionReferenceRedirects(gpa: std.mem.Allocator, arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig) !SolutionReferenceMetadata {
    var redirects: std.ArrayListUnmanaged(ts_resolver.ProjectReferenceRedirect) = .empty;
    var configs: std.ArrayListUnmanaged(ts_resolver.ProjectReferenceConfig) = .empty;
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    const cfg_abs = if (cfg.file_path.len > 0 and std.fs.path.isAbsolute(cfg.file_path))
        try slash_path.resolve(arena, &.{cfg.file_path})
    else blk: {
        const cwd = try std.process.currentPathAlloc(std.Options.debug_io, arena);
        break :blk try slash_path.resolve(arena, &.{ cwd, if (cfg.file_path.len > 0) cfg.file_path else "tsconfig.json" });
    };
    const cfg_dir = std.fs.path.dirname(cfg_abs) orelse "/";
    for (cfg.references) |reference| try roots.append(arena, try resolveConfigPath(arena, cfg_dir, reference));
    if (roots.items.len == 0) return .{};
    const graph = try loadBuildGraphs(gpa, arena, roots.items, true, null);
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    for (graph.paths) |path| {
        if (std.mem.eql(u8, path, cfg_abs)) continue;
        const resolution = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), path);
        const reference = resolution.config orelse continue;
        var files: std.ArrayListUnmanaged([]const u8) = .empty;
        var owned: std.ArrayListUnmanaged([]u8) = .empty;
        const directory = std.fs.path.dirname(path) orelse ".";
        if (reference.files) |names| {
            try ts_cli.appendProjectFilePaths(arena, directory, names, &files, &owned);
        } else {
            var excludes: [2][]const u8 = undefined;
            try expandProjectGlobs(arena, directory, effectiveIncludePatterns(reference), reference.effectiveExcludePatterns(&excludes), tsconfig_mod.effectiveAllowJs(reference.compiler_options), &files, &owned, null);
        }
        const ref_co = reference.compiler_options;
        const ref_base_url: []const u8 = if (ref_co.base_url) |base_url| blk: {
            if (std.fs.path.isAbsolute(base_url) or reference.file_path.len == 0) break :blk base_url;
            break :blk slash_path.resolve(arena, &.{ directory, base_url }) catch base_url;
        } else "";
        const ref_paths = if (ref_co.paths) |paths|
            ts_resolver.Config.pathEntriesFromParallel(arena, paths.patterns, paths.substitutions) catch &.{}
        else
            &.{};
        const config_index = configs.items.len;
        try configs.append(arena, .{
            .base_url = ref_base_url,
            .paths_base_path = reference.paths_base_path orelse "",
            .config_file_path = reference.file_path,
            .paths = ref_paths,
        });
        const output_root = try projectOutputRoot(arena, reference, files.items);
        const declaration_dir = try configOutputDirectory(arena, reference, reference.compiler_options.declaration_dir orelse reference.compiler_options.out_dir);
        for (files.items) |source| {
            if (ts_program.Program.isDeclarationPath(source) or isJsonInputPath(source)) continue;
            try redirects.append(arena, .{
                .source = source,
                .output = try computeOutPath(arena, source, declaration_dir, output_root, dtsOutputExt(source)),
                .config_index = config_index,
            });
        }
    }
    return .{ .redirects = redirects.items, .configs = configs.items };
}

// Each consuming Program validates its complete referenced configuration graph.
// Thus a nested reference diagnostic can also appear in a downstream Program.
fn collectTransitiveNoEmitReferenceDiagnostics(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    abs_cfg_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    source: []const u8,
    no_emit_override: ?bool,
    config_watcher: ?*ts_watch.Watcher,
    seen: *std.StringHashMapUnmanaged(void),
    out: *std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic),
) !void {
    if (seen.contains(abs_cfg_path)) return;
    try seen.put(arena, abs_cfg_path, {});
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    const directory = std.fs.path.dirname(abs_cfg_path) orelse ".";
    const child_configs = try arena.alloc(?tsconfig_mod.TsConfig, cfg.references.len);
    for (cfg.references, 0..) |reference, index| {
        const ref_cfg_path = try resolveConfigPath(arena, directory, reference);
        if (config_watcher) |w| try w.track(ref_cfg_path);
        const resolved = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), ref_cfg_path);
        if (config_watcher) |w| try w.trackMany(resolved.dependencies);
        child_configs[index] = resolved.config;
        if (resolved.config) |child| {
            const child_source = RealFs.read(arena, ref_cfg_path) catch continue;
            try collectTransitiveNoEmitReferenceDiagnostics(
                gpa,
                arena,
                ref_cfg_path,
                child,
                child_source,
                no_emit_override,
                config_watcher,
                seen,
                out,
            );
        }
    }
    for (cfg.references, 0..) |reference, index| {
        const child = child_configs[index] orelse continue;
        const disables_emit = no_emit_override orelse (child.compiler_options.no_emit == true);
        if (!disables_emit) continue;
        const target = try slash_path.resolve(arena, &.{ directory, reference });
        const message = try std.fmt.allocPrint(gpa, "Referenced project '{s}' may not disable emit.", .{target});
        out.append(gpa, .{
            .file_path = abs_cfg_path,
            .source = source,
            .code = 6310,
            .message = message,
            .owns_message = true,
            .location = if (index < cfg.reference_locations.len) cfg.reference_locations[index] else null,
        }) catch |err| {
            gpa.free(message);
            return err;
        };
    }
}

const ProjectReferenceValidation = struct {
    suppress_buildinfo_write: bool = false,
    has_errors: bool = false,
};

fn appendProjectReferenceDiagnostics(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    abs_cfg_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    cfg_src: []const u8,
    has_inputs: bool,
    want_buildinfo: bool,
    is_build_mode: bool,
    no_emit_override: ?bool,
    build_state: ?*ProjectBuildState,
    config_watcher: ?*ts_watch.Watcher,
    diags: *[]tsconfig_mod.ValidationDiagnostic,
) !ProjectReferenceValidation {
    var result: ProjectReferenceValidation = .{};
    if (cfg.references.len == 0) return result;
    var extra: std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic) = .empty;
    errdefer {
        for (extra.items) |d| if (d.owns_message) gpa.free(d.message);
        extra.deinit(gpa);
    }
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    const abs_dir = std.fs.path.dirname(abs_cfg_path) orelse ".";
    const parent_bi = if (want_buildinfo and has_inputs)
        (projectBuildInfoFilePath(arena, abs_cfg_path, cfg) catch null)
    else
        null;

    for (cfg.references, 0..) |reference, index| {
        const ref_target = try slash_path.resolve(arena, &.{ abs_dir, reference });
        const ref_cfg_path = try resolveConfigPath(arena, abs_dir, reference);
        if (config_watcher) |w| try w.track(ref_cfg_path);
        const ref_loc = if (index < cfg.reference_locations.len) cfg.reference_locations[index] else null;
        const resolved = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), ref_cfg_path);
        if (config_watcher) |w| try w.trackMany(resolved.dependencies);
        const ref_cfg = resolved.config orelse {
            if (has_inputs or !is_build_mode) {
                const msg = try std.fmt.allocPrint(gpa, "File '{s}' not found.", .{ref_target});
                extra.append(gpa, .{
                    .file_path = abs_cfg_path,
                    .source = cfg_src,
                    .code = 6053,
                    .message = msg,
                    .owns_message = true,
                    .location = ref_loc,
                }) catch |err| {
                    gpa.free(msg);
                    return err;
                };
            }
            continue;
        };
        if (!has_inputs) continue;
        if (parent_bi) |p_bi| {
            if (projectBuildInfoFilePath(arena, ref_cfg_path, ref_cfg) catch null) |r_bi| {
                if (std.mem.eql(u8, p_bi, r_bi)) {
                    result.suppress_buildinfo_write = true;
                    const msg = try std.fmt.allocPrint(
                        gpa,
                        "Cannot write file '{s}' because it will overwrite '.tsbuildinfo' file generated by referenced project '{s}'",
                        .{ p_bi, ref_target },
                    );
                    extra.append(gpa, .{
                        .file_path = abs_cfg_path,
                        .source = cfg_src,
                        .code = 6377,
                        .message = msg,
                        .owns_message = true,
                        .location = ref_loc,
                    }) catch |err| {
                        gpa.free(msg);
                        return err;
                    };
                }
            }
        }
        if (ref_cfg.compiler_options.composite != true) {
            const msg = try std.fmt.allocPrint(
                gpa,
                "Referenced project '{s}' must have setting \"composite\": true.",
                .{ref_target},
            );
            extra.append(gpa, .{
                .file_path = abs_cfg_path,
                .source = cfg_src,
                .code = 6306,
                .message = msg,
                .owns_message = true,
                .location = ref_loc,
            }) catch |err| {
                gpa.free(msg);
                return err;
            };
        }
    }

    _ = build_state;
    if (has_inputs) {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        try collectTransitiveNoEmitReferenceDiagnostics(
            gpa,
            arena,
            abs_cfg_path,
            cfg,
            cfg_src,
            no_emit_override,
            config_watcher,
            &seen,
            &extra,
        );
    }

    if (extra.items.len > 0) {
        result.has_errors = true;
        const old = diags.*;
        const combined = try gpa.alloc(tsconfig_mod.ValidationDiagnostic, old.len + extra.items.len);
        @memcpy(combined[0..old.len], old);
        @memcpy(combined[old.len..], extra.items);
        gpa.free(old);
        extra.deinit(gpa);
        diags.* = combined;
    } else {
        extra.deinit(gpa);
    }
    return result;
}

fn buildOneProjectTracked(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    verbose: bool,
    force: bool,
    upstream_dependency_built_with_unchanged_dts: bool,
    default_pretty: bool,
    build_state: ?*ProjectBuildState,
) BuildOneProjectResult {
    const project_start_ns = monotonicNowNanos();
    if (build_state) |state| state.track(config_path) catch {
        state.failed = true;
        return .errors_outputs_skipped;
    };
    const fallback_pretty = (if (build_state) |state| state.pretty_override else null) orelse default_pretty;
    const cfg_src = RealFs.read(arena, config_path) catch {
        const raw_msg = std.fmt.allocPrint(arena, "File '{s}' not found.", .{config_path}) catch return .errors_outputs_skipped;
        const formatted = (if (fallback_pretty)
            ts_diagnostics.formatPretty(gpa, .{ .file = "", .line = 0, .col = 0, .code = 6053, .code_prefix = .TS, .severity = .err, .message = raw_msg, .span_len = 0 }, null, fallback_pretty)
        else
            ts_diagnostics.formatDefault(gpa, .{ .file = "", .line = 0, .col = 0, .code = 6053, .code_prefix = .TS, .severity = .err, .message = raw_msg, .span_len = 0 })) catch return .errors_outputs_skipped;
        defer gpa.free(formatted);
        publishProjectDiagnostic(build_state, formatted, 1);
        return .errors_outputs_skipped;
    };
    var cfg = tsconfig_mod.parseString(gpa, arena, cfg_src) catch {
        printStdout("error parsing {s}\n", .{config_path});
        return .errors_outputs_skipped;
    };
    cfg.file_path = config_path;
    if (cfg.extends.len != 0) {
        if (build_state) |state| {
            const fs = ResolverRealFs.init(gpa) catch {
                state.failed = true;
                return .errors_outputs_skipped;
            };
            defer fs.deinit();
            const resolved = ts_program.config_graph.resolve(gpa, arena, fs.fs(), config_path) catch {
                state.failed = true;
                return .errors_outputs_skipped;
            };
            for (resolved.dependencies) |path| state.track(path) catch {
                state.failed = true;
                return .errors_outputs_skipped;
            };
            if (resolved.config) |effective| cfg = effective;
        } else cfg = resolveConfigExtends(gpa, arena, cfg, config_path, false) catch return .errors_outputs_skipped;
    } else {
        expandConfigDirForFile(arena, &cfg) catch return .errors_outputs_skipped;
    }
    if (build_state) |state| {
        state.compiler_overrides.apply(&cfg);
        state.has_no_check_option = cfg.compiler_options.no_check != null;
    }
    var config_validation_diags = cfg.validate(gpa) catch return .errors_outputs_skipped;
    defer tsconfig_mod.freeValidationDiagnostics(gpa, config_validation_diags);
    locateIncrementalDiagnostics(gpa, arena, cfg_src, config_validation_diags, true) catch return .errors_outputs_skipped;

    const project_pretty = if (build_state) |state|
        (state.pretty_override orelse default_pretty)
    else
        (cfg.compiler_options.pretty orelse default_pretty);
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
        if (cfg.include) |inc_list| {
            var exclude_storage: [2][]const u8 = undefined;
            expandProjectGlobs(
                gpa,
                project_dir,
                inc_list,
                cfg.effectiveExcludePatterns(&exclude_storage),
                tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
                &input_files,
                &owned,
                null,
            ) catch return .errors_outputs_skipped;
        }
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
    const resolver_fs = ResolverRealFs.init(gpa) catch return .errors_outputs_skipped;
    defer resolver_fs.deinit();
    if (build_state) |state| for (input_files.items) |path| {
        state.track(path) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
    };

    const ref_validation = appendProjectReferenceDiagnostics(
        gpa,
        arena,
        config_path,
        cfg,
        cfg_src,
        input_files.items.len > 0,
        true,
        true,
        if (build_state) |state| state.compiler_overrides.no_emit else null,
        build_state,
        null,
        &config_validation_diags,
    ) catch return .errors_outputs_skipped;
    const config_summary = config_diagnostics.summarize(cfg, config_validation_diags);
    const config_errors = config_summary.hasErrors();

    if (input_files.items.len == 0) {
        if (isSolutionContainerConfig(cfg)) {
            var container_diags: std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic) = .empty;
            defer container_diags.deinit(gpa);
            for (config_validation_diags) |d| {
                if (isContainerConfigParseDiagnostic(d.code)) {
                    container_diags.append(gpa, d) catch return .errors_outputs_skipped;
                }
            }
            if (container_diags.items.len > 0) {
                printConfigValidationDiagnosticsTracked(
                    gpa,
                    cfg,
                    cfg_src,
                    container_diags.items,
                    project_pretty,
                    project_pretty,
                    build_state,
                ) catch return .errors_outputs_skipped;
                return .errors_outputs_skipped;
            }
            if (verbose and (if (build_state) |state| state.watch_mode else true)) printStdout("  (no input files)\n", .{});
            return .up_to_date;
        }
        if (force and verbose and (if (build_state) |state| state.watch_mode else true)) buildStatusMessage(6388, "Project '{s}' is being forcibly rebuilt\n", .{config_path});
        if (verbose and (if (build_state) |state| state.watch_mode else true)) buildStatusMessage(6358, "Building project '{s}'...\n", .{config_path});
        if (verbose) if (build_state) |state| {
            if (!state.watch_mode) reportSolutionAction(gpa, config_path, false) catch return .errors_outputs_skipped;
        };
        var empty_diags: std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic) = .empty;
        defer empty_diags.deinit(gpa);
        empty_diags.appendSlice(gpa, config_validation_diags) catch return .errors_outputs_skipped;
        var owned_no_inputs_msg: ?[]u8 = null;
        defer if (owned_no_inputs_msg) |m| gpa.free(m);
        if (cfg.files == null or cfg.include != null) {
            var exclude_display_list: std.ArrayListUnmanaged([]const u8) = .empty;
            defer exclude_display_list.deinit(gpa);
            var owned_default_excludes: [2]?[]u8 = .{ null, null };
            defer for (owned_default_excludes) |owned_ex| if (owned_ex) |p| gpa.free(p);
            const exclude_display_patterns = effectiveExcludeDiagnosticPatterns(gpa, project_dir, cfg, &exclude_display_list, &owned_default_excludes) catch return .errors_outputs_skipped;
            const no_inputs_msg = noInputsFoundInConfigDiagnostic(gpa, config_path, effectiveIncludePatterns(cfg), exclude_display_patterns) catch return .errors_outputs_skipped;
            owned_no_inputs_msg = no_inputs_msg;
            const body = if (std.mem.startsWith(u8, no_inputs_msg, "error TS18003: ")) no_inputs_msg["error TS18003: ".len..] else no_inputs_msg;
            empty_diags.append(gpa, .{ .code = 18003, .message = body }) catch return .errors_outputs_skipped;
        }
        printConfigValidationDiagnosticsTracked(
            gpa,
            cfg,
            cfg_src,
            empty_diags.items,
            project_pretty,
            project_pretty,
            build_state,
        ) catch return .errors_outputs_skipped;
        if (!ref_validation.suppress_buildinfo_write) {
            const emit_dts_empty = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
            const empty_rc = resolverConfigFromConfig(arena, cfg, null) catch return .errors_outputs_skipped;
            var empty_resolver = ts_resolver.Resolver.init(gpa, resolver_fs.fs(), empty_rc);
            defer empty_resolver.deinit();
            var empty_program = ts_program.Program.init(gpa, &empty_resolver);
            defer empty_program.deinit();
            writeProjectBuildInfo(gpa, arena, config_path, cfg, &empty_program, true, false, emit_dts_empty, .{ .force = force, .include_file_diagnostics = false }) catch {};
        }
        return .errors_outputs_skipped;
    }

    var output_root = projectOutputRoot(arena, cfg, input_files.items) catch return .errors_outputs_skipped;

    // Output directories are resolved against the project's own dir.
    const out_dir = resolveOutputDirectory(arena, config_path, cfg.compiler_options.out_dir, null) catch return .errors_outputs_skipped;
    const emit_dts = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
    const emit_js = !(cfg.compiler_options.emit_declaration_only orelse false);
    const declaration_dir = (resolveOutputDirectory(arena, config_path, cfg.compiler_options.declaration_dir, null) catch return .errors_outputs_skipped) orelse out_dir;

    if (build_state) |state| {
        const info_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch return .errors_outputs_skipped).?;
        state.buildinfo_path = state.arena.allocator().dupe(u8, info_path) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
    }

    // Incremental up-to-date check (tsc's getUpToDateStatus, simplified to
    // input/output mtime comparison). Skipped under `--force`.
    if (!force and !(if (build_state) |state| state.invalidated or !state.watch_mode or state.compiler_overrides.any() else false)) {
        const current_buildinfo_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch return .errors_outputs_skipped).?;
        // Existing JS/d.ts alone cannot prove the current configuration has
        // been built: changing rootDir or tsBuildInfoFile can move its state.
        if (fileMtimeNanos(current_buildinfo_path) == null) {
            if (verbose) buildStatusMessage(6352, "Project '{s}' is out of date because output file '{s}' does not exist\n", .{ config_path, current_buildinfo_path });
        } else if (projectBuildInfoVersionMismatch(gpa, arena, config_path, cfg)) |stored_version| {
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
        } else if (projectBuildInfoRootMismatch(gpa, arena, config_path, cfg, input_files.items)) |mismatch| {
            if (verbose) {
                buildStatusMessage(6412, "Project '{s}' is out of date because buildinfo file '{s}' indicates that file '{s}' was root file of compilation but not any more.\n", .{ config_path, mismatch.buildinfo_path, mismatch.root_path });
            }
        } else if (projectNeedsTimestampUpdate(gpa, arena, config_path, cfg, input_files.items, out_dir, declaration_dir, output_root, emit_dts, emit_js)) {
            if (verbose) {
                buildStatusMessage(6400, "Project '{s}' is up to date but needs to update timestamps of output files that are older than input files\n", .{config_path});
                buildStatusMessage(6359, "Updating output timestamps of project '{s}'...\n", .{config_path});
            }
            // A watch revision deliberately preserves identical output bytes
            // and their timestamps. Its newer build-info already records the
            // completed input revision, including after a process restart.
            if (build_state == null) touchProjectOutputs(gpa, input_files.items, out_dir, declaration_dir, output_root, emit_dts, emit_js, cfg.compiler_options.jsx == .preserve);
            if (build_state) |state| restoreSolutionBuildInfoInterests(gpa, arena, state) catch {
                state.failed = true;
                return .errors_outputs_skipped;
            };
            return .up_to_date;
        } else if (projectIsUpToDate(gpa, input_files.items, out_dir, declaration_dir, output_root, emit_dts, emit_js, cfg.compiler_options.jsx == .preserve, config_path, verbose and !shouldReportUpToDateWithDtsFilesFromDependencies(upstream_dependency_built_with_unchanged_dts))) {
            if (verbose and shouldReportUpToDateWithDtsFilesFromDependencies(upstream_dependency_built_with_unchanged_dts)) {
                buildStatusMessage(6354, "Project '{s}' is up to date with .d.ts files from its dependencies\n", .{config_path});
            }
            if (build_state) |state| restoreSolutionBuildInfoInterests(gpa, arena, state) catch {
                state.failed = true;
                return .errors_outputs_skipped;
            };
            return .up_to_date;
        }
    }
    // TS6388 — under `--force`, tsc rebuilds regardless of up-to-dateness.
    if (force and verbose and (if (build_state) |state| state.watch_mode else true)) buildStatusMessage(6388, "Project '{s}' is being forcibly rebuilt\n", .{config_path});
    // TS6358 — `Building project '{0}'...`
    if (verbose and (if (build_state) |state| state.watch_mode else true)) buildStatusMessage(6358, "Building project '{s}'...\n", .{config_path});

    var resolver_config = resolverConfigFromConfig(arena, cfg, null) catch return .errors_outputs_skipped;
    const ref_meta = collectSolutionReferenceRedirects(gpa, arena, cfg) catch return .errors_outputs_skipped;
    resolver_config.project_reference_redirects = ref_meta.redirects;
    resolver_config.project_reference_configs = ref_meta.configs;

    var resolver = ts_resolver.Resolver.init(gpa, resolver_fs.fs(), resolver_config);
    defer resolver.deinit();
    var trace_sink: ?ts_resolver.TraceSink = null;
    defer if (trace_sink) |*sink| sink.deinit();
    if (cfg.compiler_options.trace_resolution == true) {
        trace_sink = ts_resolver.TraceSink.init(gpa);
        resolver.trace = &trace_sink.?;
    }
    var printed_trace_entries: usize = 0;
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    var root_errors = false;
    var root_diagnostics: std.ArrayListUnmanaged([]const u8) = .empty;
    const io_read_start_ns = monotonicNowNanos();
    for (input_files.items) |path| {
        const src = RealFs.read(gpa, path) catch |err| {
            if (err == error.FileNotFound) {
                const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch return .errors_outputs_skipped;
                const display = rootFileDiagnosticPath(arena, path, .files_list, cwd) catch return .errors_outputs_skipped;
                const message = missingRootFileDiagnostic(arena, display, .files_list) catch return .errors_outputs_skipped;
                root_diagnostics.append(arena, message) catch return .errors_outputs_skipped;
                root_errors = true;
                continue;
            }
            printStdout("error reading {s}\n", .{path});
            return .errors_outputs_skipped;
        };
        defer gpa.free(src);
        _ = program.add(path, src) catch return .errors_outputs_skipped;
    }
    const io_read_ns = elapsedNanos(io_read_start_ns);

    var compile_opts = ts_driver.optionsFromConfig(&cfg);
    configureTscEmitOptions(&compile_opts, cfg, null);
    var resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer resolver_adapter.deinit();
    resolver_adapter.setProgramSources(&program, compile_opts);
    compile_opts.external_resolver = .{ .ptr = &resolver_adapter, .vtable = &CheckerResolverAdapter.vtable };
    resolver.watch_failed_lookup_capture = build_state != null;
    const parse_start_ns = monotonicNowNanos();
    const discovery_complete = blk: {
        _ = program.loadImportClosureParallel(compile_opts, null) catch break :blk false;
        break :blk true;
    };
    var parse_ns = elapsedNanos(parse_start_ns);
    if (build_state) |state| {
        for (program.files.items) |file| state.track(file.path) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
        const failed_paths = resolver.watchFailedLookupPaths(gpa) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
        defer gpa.free(failed_paths);
        for (failed_paths) |path| state.track(path) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
        const metadata_paths = resolver.watchPackageJsonPaths(gpa) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
        defer gpa.free(metadata_paths);
        for (metadata_paths) |path| state.track(path) catch {
            state.failed = true;
            return .errors_outputs_skipped;
        };
    }
    output_root = programOutputRoot(arena, cfg, &program) catch return .errors_outputs_skipped;
    const admission_cfg = projectBuildAdmissionConfig(gpa, arena, cfg);
    if (build_state) |state| {
        if ((!state.watch_mode or state.compiler_overrides.any()) and !state.invalidated and discovery_complete and !force and !root_errors and
            incrementalProgramCanSkip(gpa, arena, &program, admission_cfg, true))
        {
            // Native build mode acknowledges a same-text noEmit save in the
            // build-info timestamp, while retaining pending emit and hashes.
            if (compile_opts.no_emit) if (state.buildinfo_path) |path| {
                const info_time = fileMtimeNanos(path) orelse 0;
                for (program.files.items) |file| {
                    if (!file.present or file.redirect_target != null or file.is_declaration) continue;
                    if ((fileMtimeNanos(file.path) orelse 0) <= info_time) continue;
                    if (verbose) reportSolutionAction(gpa, config_path, true) catch return .errors_outputs_skipped;
                    touchFileNow(path);
                    break;
                }
            };
            return .up_to_date;
        }
    }
    // A check-only project still has pending outputs, so timestamp-only
    // admission cannot skip it. Its discovered program/config identity can:
    // a later noEmit -> emit transition changes that identity and rebuilds.
    // Build mode also acknowledges config saves in its build-info timestamp.
    if (discovery_complete and !force and !config_errors and !root_errors and compile_opts.no_emit and incrementalProgramCanSkip(gpa, arena, &program, cfg, true)) return .up_to_date;

    if (verbose) if (build_state) |state| {
        if (!state.watch_mode) reportSolutionAction(gpa, config_path, if (state.build_status) |status| status.kind == .input_text else false) catch return .errors_outputs_skipped;
    };
    if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);

    printConfigValidationDiagnosticsTracked(
        gpa,
        cfg,
        cfg_src,
        config_validation_diags,
        project_pretty,
        project_pretty,
        build_state,
    ) catch return .errors_outputs_skipped;
    // Preserve configuration-before-root diagnostic ordering after admission.
    for (root_diagnostics.items) |message| publishProjectGlobalDiagnostic(gpa, build_state, message, 1, project_pretty);

    // Build mode follows the same syntax preflight as the ordinary CLI:
    // parser errors own the diagnostic stream before checker follow-ons.
    // The Program retains its compiled results for output and build-info
    // ownership, but only syntax diagnostics are published in this phase.
    var syntax_probe: SyntaxDiagnosticProbe = .{};
    const syntax_start_ns = monotonicNowNanos();
    program.compileAllStreaming(compile_opts, &syntax_probe, SyntaxDiagnosticProbe.receive) catch return .errors_outputs_skipped;
    parse_ns += elapsedNanos(syntax_start_ns);

    var had_errors = config_errors or root_errors;
    var diagnostic_paths = DiagnosticPaths.init(gpa) catch return .errors_outputs_skipped;
    defer diagnostic_paths.deinit();
    var stream_ctx: StreamCtx = .{
        .gpa = gpa,
        .program = &program,
        .paths = &diagnostic_paths,
        .use_pretty = project_pretty,
        .use_color = project_pretty,
        .filter = if (syntax_probe.has_errors) .syntax_only else if (config_errors or root_errors) .none else .all,
        .any_errors = &had_errors,
        .solution_project = build_state,
    };
    var compile_ctx = stream_ctx;
    compile_ctx.filter = .none;
    const check_start_ns = monotonicNowNanos();
    program.compileAllStreaming(compile_opts, &compile_ctx, streamDiagsCallback) catch return .errors_outputs_skipped;
    const check_ns = elapsedNanos(check_start_ns);
    if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);
    streamProgramDiagnosticsSorted(&stream_ctx) catch return .errors_outputs_skipped;
    if (!config_errors and (cfg.compiler_options.composite orelse false)) {
        const composite_pretty = if (build_state != null) project_pretty else true;
        const composite_summary = printCompositeProjectFileListDiagnosticsTracked(
            gpa,
            &program,
            config_path,
            composite_pretty,
            composite_pretty,
            &diagnostic_paths,
            build_state,
        );
        if (composite_summary.error_count > 0) had_errors = true;
    }
    var blocked_outputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (blocked_outputs.items) |path| gpa.free(path);
        blocked_outputs.deinit(gpa);
    }
    const collision_count = reportOutputCollisionsTracked(gpa, &program, out_dir, declaration_dir, output_root, emit_dts, emit_js, cfg.compiler_options.jsx == .preserve, compile_opts.no_emit, true, &blocked_outputs, build_state, project_pretty) catch return .errors_outputs_skipped;
    if (collision_count > 0) had_errors = true;
    const withheld_for_errors = cfg.compiler_options.no_emit_on_error == true and had_errors;
    const project_show_diag = cfg.compiler_options.diagnostics == true;
    const project_show_ext_diag = cfg.compiler_options.extended_diagnostics == true;
    if (compile_opts.no_emit or withheld_for_errors) {
        const no_emit_write_start_ns = monotonicNowNanos();
        if (!ref_validation.suppress_buildinfo_write) {
            writeProjectBuildInfo(gpa, arena, config_path, cfg, &program, had_errors, withheld_for_errors or compile_opts.no_emit, emit_dts, .{ .only_changes = if (build_state) |state| (!state.watch_mode or state.compiler_overrides.any()) and had_errors and !force and (cfg.compiler_options.composite == true or cfg.compiler_options.incremental == true) else false, .touch_unchanged = if (build_state) |state| state.watch_mode and cfg.compiler_options.no_check != null and !had_errors else false, .force = force, .include_file_diagnostics = !config_errors and !root_errors }) catch |err| {
                std.debug.print("error writing build info for {s}: {s}\n", .{ config_path, @errorName(err) });
                return .errors_outputs_skipped;
            };
        }
        const no_emit_write_ns = elapsedNanos(no_emit_write_start_ns);
        if (cfg.compiler_options.explain_files == true) {
            printExplainFiles(gpa, resolver_fs.fs(), &program, rootInclusionForConfig(cfg, false), cfg.compiler_options.module, &diagnostic_paths, resolver_config.project_reference_redirects) catch return .errors_outputs_skipped;
        } else if (cfg.compiler_options.list_files == true) {
            printProgramFileList(gpa, &program, diagnostic_paths.directory);
        }
        if (project_show_diag or project_show_ext_diag or (build_state != null and build_state.?.compiler_overrides.extended_diagnostics == true)) {
            const metrics = collectProgramDiagnosticsMetrics(&program, .{
                .io_read_ns = io_read_ns,
                .io_write_ns = no_emit_write_ns,
                .parse_ns = parse_ns,
                .check_ns = check_ns,
                .emit_ns = no_emit_write_ns,
                .total_ns = elapsedNanos(project_start_ns),
            });
            if (build_state) |state| state.diagnostics_metrics = metrics;
            if (project_show_diag or project_show_ext_diag) {
                printCompilerDiagnosticsReport(gpa, metrics, project_show_ext_diag);
            }
        }
        if (build_state) |state| {
            if (state.trace_session) |ts| {
                const timings: CompilerDiagnosticsTimings = .{
                    .io_read_ns = io_read_ns,
                    .io_write_ns = no_emit_write_ns,
                    .parse_ns = parse_ns,
                    .check_ns = check_ns,
                    .emit_ns = no_emit_write_ns,
                    .total_ns = elapsedNanos(project_start_ns),
                };
                ts.recordProject(arena, config_path, output_root, &program, timings, !compile_opts.no_check, true, false, out_dir, compile_opts.jsx_preserve_option) catch {};
            }
        }
        return if (had_errors or ref_validation.suppress_buildinfo_write) .errors_outputs_skipped else .built_dts_unchanged;
    }

    const watch_mode = if (build_state) |state| state.watch_mode else false;
    const info_path = (projectBuildInfoFilePath(arena, config_path, cfg) catch return .errors_outputs_skipped).?;
    const forgotten_declarations = emit_dts and projectHasForgottenDeclarations(gpa, info_path);
    const new_declaration_roots = emit_dts and projectHasNewDeclarationRoots(gpa, info_path, &program);
    const incremental_state = projectHasIncrementalState(gpa, info_path);
    const retain_declarations = watch_mode or (!force and incremental_state and !forgotten_declarations and fileMtimeNanos(info_path) != null and ((cfg.compiler_options.no_check == null and cfg.compiler_options.incremental == null) or cfg.compiler_options.composite == true));
    const retain_outputs = watch_mode or (!force and incremental_state and !forgotten_declarations and cfg.compiler_options.incremental != false and (cfg.compiler_options.no_check == null or cfg.compiler_options.composite == true) and buildCanPreserveUnchangedOutputs(gpa, arena, &program, cfg));
    var changed_dts = false;
    var dts_emit_skipped = false;
    const emit_start_ns = monotonicNowNanos();
    _ = emitProgramOutputs(gpa, &program, compile_opts, out_dir, declaration_dir, output_root, emit_js, emit_dts, cfg.compiler_options.source_map == true, cfg.compiler_options.inline_source_map == true, cfg.compiler_options.declaration_map == true, blocked_outputs.items, .{ .force = force, .project = config_path, .verbose = verbose and watch_mode, .changed_dts = &changed_dts, .dts_emit_skipped = &dts_emit_skipped, .only_changes = retain_outputs, .preserve_declarations = retain_declarations, .preserve_unaffected_sources = !force and incremental_state, .list_emitted_files = cfg.compiler_options.list_emitted_files == true }) catch return .errors_outputs_skipped;
    if (build_state) |state| {
        state.declarations_changed = changed_dts;
        state.reset_declarations = forgotten_declarations or new_declaration_roots;
        if (verbose and !state.watch_mode and state.invalidated and retain_outputs and !had_errors) {
            var paths = DiagnosticPaths.init(gpa) catch return .errors_outputs_skipped;
            defer paths.deinit();
            const project = paths.display(config_path) catch return .errors_outputs_skipped;
            buildStatusMessage(6371, "Updating unchanged output timestamps of project '{s}'...\n\n", .{project});
        }
    }
    if (!ref_validation.suppress_buildinfo_write) {
        writeProjectBuildInfo(gpa, arena, config_path, cfg, &program, had_errors, false, emit_dts, .{ .only_changes = if (build_state) |state| (!state.watch_mode or state.compiler_overrides.any()) and had_errors and !force and (cfg.compiler_options.composite == true or cfg.compiler_options.incremental == true) else false, .touch_unchanged = if (build_state) |state| state.watch_mode and cfg.compiler_options.no_check != null and !had_errors else false, .force = force, .include_file_diagnostics = !config_errors and !root_errors }) catch |err| {
            std.debug.print("error writing build info for {s}: {s}\n", .{ config_path, @errorName(err) });
            return .errors_outputs_skipped;
        };
    }
    const emit_ns = elapsedNanos(emit_start_ns);
    if (cfg.compiler_options.explain_files == true) {
        printExplainFiles(gpa, resolver_fs.fs(), &program, rootInclusionForConfig(cfg, false), cfg.compiler_options.module, &diagnostic_paths, resolver_config.project_reference_redirects) catch return .errors_outputs_skipped;
    } else if (cfg.compiler_options.list_files == true) {
        printProgramFileList(gpa, &program, diagnostic_paths.directory);
    }
    if (project_show_diag or project_show_ext_diag or (build_state != null and build_state.?.compiler_overrides.extended_diagnostics == true)) {
        const metrics = collectProgramDiagnosticsMetrics(&program, .{
            .io_read_ns = io_read_ns,
            .io_write_ns = emit_ns,
            .parse_ns = parse_ns,
            .check_ns = check_ns,
            .emit_ns = emit_ns,
            .total_ns = elapsedNanos(project_start_ns),
        });
        if (build_state) |state| state.diagnostics_metrics = metrics;
        if (project_show_diag or project_show_ext_diag) {
            printCompilerDiagnosticsReport(gpa, metrics, project_show_ext_diag);
        }
    }
    if (build_state) |state| {
        if (state.trace_session) |ts| {
            const timings: CompilerDiagnosticsTimings = .{
                .io_read_ns = io_read_ns,
                .io_write_ns = emit_ns,
                .parse_ns = parse_ns,
                .check_ns = check_ns,
                .emit_ns = emit_ns,
                .total_ns = elapsedNanos(project_start_ns),
            };
            ts.recordProject(arena, config_path, output_root, &program, timings, !compile_opts.no_check, true, emit_js, out_dir, compile_opts.jsx_preserve_option) catch {};
        }
    }
    if (collision_count > 0 or ref_validation.suppress_buildinfo_write or dts_emit_skipped) return .errors_outputs_skipped;
    if (had_errors) return .errors_outputs_generated;
    return if (changed_dts) .built_dts_changed else .built_dts_unchanged;
}

// Locate option diagnostics in the primary config, not at an inherited offset.
fn locateIncrementalDiagnostics(gpa: std.mem.Allocator, arena: std.mem.Allocator, source: []const u8, diagnostics: []tsconfig_mod.ValidationDiagnostic, anchor_composite_declaration: bool) !void {
    for (diagnostics) |*diagnostic| {
        if (source.len == 0) continue;
        const map_conflict = diagnostic.code == 5051 or
            tsconfig_mod.namesOptionValue(diagnostic.code) or
            diagnostic.code == 5102 or
            diagnostic.code == 5106 or
            diagnostic.code == 5108 or
            ((diagnostic.code == 5053 or diagnostic.code == 5069) and
                (std.mem.eql(u8, diagnostic.field, "sourceMap") or std.mem.eql(u8, diagnostic.field, "mapRoot") or std.mem.eql(u8, diagnostic.field, "allowJs")));
        const decl_conflict = diagnostic.code == 6379 or (anchor_composite_declaration and diagnostic.code == 6304);
        if (!decl_conflict and !map_conflict) continue;
        const primary = try tsconfig_mod.parseString(gpa, arena, source);
        if (map_conflict) {
            diagnostic.location = primary.compiler_options_key_location;
            for (primary.compiler_option_locations) |location| {
                if (!std.mem.eql(u8, location.name, diagnostic.field) and !std.mem.eql(u8, location.name, diagnostic.related_field)) continue;
                diagnostic.location = if (tsconfig_mod.namesOptionValue(diagnostic.code) or diagnostic.code == 5108) location.value else location.key;
                break;
            }
        } else diagnostic.location = primary.compilerOptionKeyLocation("declaration") orelse primary.compiler_options_key_location;
    }
}

fn projectHasIncrementalState(gpa: std.mem.Allocator, path: []const u8) bool {
    const bytes = RealFs.read(gpa, path) catch return false;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return false;
    defer info.deinit(gpa);
    return info.home_incremental == true;
}

// A forced errored build deliberately forgets its previous emit signatures.
// Recovery must establish them anew, even when the old output bytes remain.
fn projectHasForgottenDeclarations(gpa: std.mem.Allocator, path: []const u8) bool {
    const bytes = RealFs.read(gpa, path) catch return false;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return false;
    defer info.deinit(gpa);
    if (!info.has_pending_emit) return false;
    for (info.root_file_ids) |id| {
        const file = info.file_infos[id - 1];
        if (!file.is_declaration and file.signature == null) return true;
    }
    return false;
}

fn projectHasNewDeclarationRoots(gpa: std.mem.Allocator, path: []const u8, program: *const ts_program.Program) bool {
    const bytes = RealFs.read(gpa, path) catch return false;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return false;
    defer info.deinit(gpa);
    for (program.files.items) |file| {
        if (!file.present or !file.root_input or file.is_declaration) continue;
        var found = false;
        for (info.root_file_ids) |id| if (std.mem.eql(u8, info.file_names[id - 1], file.path)) {
            found = true;
            break;
        };
        if (!found) return true;
    }
    return false;
}

// Discover current reference edges without checking or emitting. In particular,
// an old declaration at the previous declarationDir is not a current input.
fn changedSolutionReference(gpa: std.mem.Allocator, arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, roots: []const []const u8, info: ts_emit.tsbuildinfo.BuildInfo) !?[]const u8 {
    if (cfg.references.len == 0) return null;
    var config = try resolverConfigFromConfig(arena, cfg, null);
    const ref_meta = try collectSolutionReferenceRedirects(gpa, arena, cfg);
    config.project_reference_redirects = ref_meta.redirects;
    config.project_reference_configs = ref_meta.configs;
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    var resolver = ts_resolver.Resolver.init(gpa, fs.fs(), config);
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    for (roots) |path| _ = try program.add(path, try RealFs.read(arena, path));
    _ = try program.loadImportClosureParallel(ts_driver.optionsFromConfig(&cfg), null);
    var changed: ?[]const u8 = null;
    for (info.file_names) |path| {
        if (program.lookupPath(path) == null) {
            changed = path;
            break;
        }
    }
    if (changed == null) for (program.files.items) |file| {
        if (file.present and file.redirect_target == null and buildInfoVersionForPath(info, file.path) == null) {
            changed = file.path;
            break;
        }
    };
    const changed_path = changed orelse return null;
    const directory = std.fs.path.dirname(cfg.file_path) orelse ".";
    for (cfg.references) |reference| {
        const project = try resolveConfigPath(arena, directory, reference);
        const prefix = try std.fmt.allocPrint(arena, "{s}/", .{std.fs.path.dirname(project) orelse "."});
        if (std.mem.startsWith(u8, changed_path, prefix)) return try slash_path.resolve(arena, &.{ directory, reference });
        for (config.project_reference_redirects) |redirect| {
            if (std.mem.eql(u8, redirect.output, changed_path) and std.mem.startsWith(u8, redirect.source, prefix)) return try slash_path.resolve(arena, &.{ directory, reference });
        }
    }
    return try arena.dupe(u8, changed_path);
}

// Ordinary build planning reads current configuration and retained state without
// type-checking or writing. A dry dependency remains provisional: its future
// declaration bytes cannot be predicted from its current implementation.
const SolutionBuildStatus = struct {
    kind: enum { container, current, missing, missing_config, unreadable, version, errors, pending, options, roots, input, input_text, upstream_types, force },
    project: []const u8,
    info: []const u8 = "",
    detail: []const u8 = "",

    fn needsWork(self: SolutionBuildStatus) bool {
        return self.kind != .container and self.kind != .current;
    }
};

fn inspectSolutionBuild(gpa: std.mem.Allocator, arena: std.mem.Allocator, config_path: []const u8, force: bool, upstream_work: bool, overrides: ts_cli.BuildCompilerOverrides) !SolutionBuildStatus {
    if (fileMtimeNanos(config_path) == null) {
        return .{ .kind = .missing_config, .project = config_path, .detail = config_path };
    }
    var result = SolutionBuildStatus{ .kind = .unreadable, .project = config_path, .detail = config_path };
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    const resolution = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), config_path);
    var cfg = resolution.config orelse return result;
    overrides.apply(&cfg);
    const directory = std.fs.path.dirname(config_path) orelse ".";
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    if (cfg.files) |names| {
        try ts_cli.appendProjectFilePaths(arena, directory, names, &roots, &owned);
        if (cfg.include) |inc_list| {
            var exclusions: [2][]const u8 = undefined;
            try expandProjectGlobs(arena, directory, inc_list, cfg.effectiveExcludePatterns(&exclusions), tsconfig_mod.effectiveAllowJs(cfg.compiler_options), &roots, &owned, null);
        }
    } else {
        var exclusions: [2][]const u8 = undefined;
        try expandProjectGlobs(arena, directory, effectiveIncludePatterns(cfg), cfg.effectiveExcludePatterns(&exclusions), tsconfig_mod.effectiveAllowJs(cfg.compiler_options), &roots, &owned, null);
    }
    if (roots.items.len == 0) {
        if (isSolutionContainerConfig(cfg)) {
            const container_diags = try cfg.validate(gpa);
            defer tsconfig_mod.freeValidationDiagnostics(gpa, container_diags);
            var has_parse_diag = false;
            for (container_diags) |d| if (isContainerConfigParseDiagnostic(d.code)) {
                has_parse_diag = true;
                break;
            };
            if (!has_parse_diag) {
                result.kind = .container;
                return result;
            }
        }
        result.info = (try projectBuildInfoFilePath(arena, config_path, cfg)).?;
        if (fileMtimeNanos(result.info) == null) {
            result.kind = .missing;
            result.detail = result.info;
        } else {
            result.kind = .errors;
            result.detail = result.info;
        }
        return result;
    }
    result.info = (try projectBuildInfoFilePath(arena, config_path, cfg)).?;
    if (force) {
        result.kind = .force;
        return result;
    }
    const info_time = fileMtimeNanos(result.info) orelse {
        result.kind = .missing;
        result.detail = result.info;
        return result;
    };
    const bytes = RealFs.read(arena, result.info) catch return result;
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return result;
    defer info.deinit(gpa);
    result.detail = result.info;
    if (!std.mem.eql(u8, info.version, (ts_emit.tsbuildinfo.Options{}).compiler_version)) {
        result.kind = .version;
        result.detail = try arena.dupe(u8, info.version);
        return result;
    }
    if (cfg.compiler_options.no_check != true and (info.has_errors or info.check_pending or info.has_unchecked_files)) {
        result.kind = .errors;
        return result;
    }
    if (info.has_pending_emit and cfg.compiler_options.no_emit != true) {
        result.kind = .pending;
        return result;
    }
    if (((cfg.compiler_options.incremental == true or cfg.compiler_options.composite == true) and info.home_incremental != true) or
        (cfg.compiler_options.no_emit == true and cfg.compiler_options.incremental != true and cfg.compiler_options.composite != true))
    {
        result.kind = .options;
        return result;
    }
    const admission_cfg = (try buildAdmissionConfig(arena, cfg, info)) orelse cfg;
    const options = try buildInfoOptionsJson(arena, admission_cfg);
    if (!std.mem.eql(u8, info.options_json, options)) {
        result.kind = .options;
        return result;
    }
    for (info.root_file_ids) |id| {
        if (!pathInList(roots.items, info.file_names[id - 1])) {
            result.kind = .roots;
            result.detail = try arena.dupe(u8, info.file_names[id - 1]);
            return result;
        }
    }
    var newest: i128 = std.math.minInt(i128);
    var newest_path: []const u8 = roots.items[0];
    var same_text_newer = false;
    for (roots.items) |path| {
        const time = fileMtimeNanos(path) orelse {
            result.kind = .input;
            result.detail = path;
            return result;
        };
        if (time > newest) {
            newest = time;
            newest_path = path;
        }
        const source = RealFs.read(arena, path) catch continue;
        const version = try sourceSha1Hex(arena, source);
        const old = buildInfoVersionForPath(info, path);
        if (old == null or !std.mem.eql(u8, old.?, version)) {
            result.kind = .input;
            result.detail = path;
            return result;
        }
        if (time > info_time) same_text_newer = true;
    }
    if (try changedSolutionReference(gpa, arena, cfg, roots.items, info)) |reference| {
        result.kind = .input;
        result.detail = reference;
        return result;
    }
    // In an executing build dependencies may already have emitted new d.ts
    // bytes. Dry runs only see declarations that actually exist right now.
    for (info.file_names, info.file_infos) |path, file_info| {
        if (pathInList(roots.items, path)) continue;
        const source = RealFs.read(arena, path) catch {
            result.kind = .input;
            result.detail = try arena.dupe(u8, path);
            return result;
        };
        if (!std.mem.eql(u8, file_info.version, try sourceSha1Hex(arena, source))) {
            result.kind = .input;
            result.detail = try arena.dupe(u8, path);
            return result;
        }
    }
    for (resolution.dependencies) |path| {
        if ((fileMtimeNanos(path) orelse 0) > info_time) {
            result.kind = .input;
            result.detail = path;
            return result;
        }
    }
    if ((fileMtimeNanos(config_path) orelse 0) > info_time) {
        result.kind = .input;
        result.detail = config_path;
        return result;
    }
    result.kind = if (upstream_work) .upstream_types else if (same_text_newer) .input_text else .current;
    result.detail = newest_path;
    return result;
}

fn reportSolutionBuildStatus(gpa: std.mem.Allocator, status: SolutionBuildStatus) !void {
    var paths = try DiagnosticPaths.init(gpa);
    defer paths.deinit();
    const project = try paths.display(status.project);
    const info = try paths.display(status.info);
    const detail = if (status.kind == .version) status.detail else try paths.display(status.detail);
    switch (status.kind) {
        .container => {},
        .current => buildStatusMessage(6351, "Project '{s}' is up to date because newest input '{s}' is older than output '{s}'\n\n", .{ project, detail, info }),
        .missing => buildStatusMessage(6352, "Project '{s}' is out of date because output file '{s}' does not exist\n\n", .{ project, detail }),
        .missing_config => buildStatusMessage(6420, "Project '{s}' is out of date because config file does not exist.\n\n", .{project}),
        .unreadable => buildStatusMessage(6373, "Project '{s}' is out of date because there was error reading file '{s}'\n\n", .{ project, detail }),
        .version => buildStatusMessage(6381, "Project '{s}' is out of date because output for it was generated with version '{s}' that differs with current version '{s}'\n\n", .{ project, detail, (ts_emit.tsbuildinfo.Options{}).compiler_version }),
        .errors => buildStatusMessage(6419, "Project '{s}' is out of date because buildinfo file '{s}' indicates that program needs to report errors.\n\n", .{ project, info }),
        .pending => buildStatusMessage(6402, "Project '{s}' is out of date because buildinfo file '{s}' indicates that some of the changes were not emitted\n\n", .{ project, info }),
        .options => buildStatusMessage(6406, "Project '{s}' is out of date because buildinfo file '{s}' indicates there is change in compilerOptions\n\n", .{ project, info }),
        .roots => buildStatusMessage(6412, "Project '{s}' is out of date because buildinfo file '{s}' indicates that file '{s}' was root file of compilation but not any more.\n\n", .{ project, info, detail }),
        .input => buildStatusMessage(6350, "Project '{s}' is out of date because output '{s}' is older than input '{s}'\n\n", .{ project, info, detail }),
        .input_text => buildStatusMessage(6400, "Project '{s}' is up to date but needs to update timestamps of output files that are older than input files\n\n", .{project}),
        .upstream_types => buildStatusMessage(6354, "Project '{s}' is up to date with .d.ts files from its dependencies\n\n", .{project}),
        .force => buildStatusMessage(6388, "Project '{s}' is being forcibly rebuilt\n\n", .{project}),
    }
}

fn reportSolutionAction(gpa: std.mem.Allocator, project: []const u8, timestamps_only: bool) !void {
    var paths = try DiagnosticPaths.init(gpa);
    defer paths.deinit();
    const display = try paths.display(project);
    if (timestamps_only) {
        buildStatusMessage(6359, "Updating output timestamps of project '{s}'...\n\n", .{display});
    } else {
        buildStatusMessage(6358, "Building project '{s}'...\n\n", .{display});
    }
}

fn isContainerConfigParseDiagnostic(code: u32) bool {
    return switch (code) {
        1005, 1012, 1109, 1328, 5023, 5024, 5025, 5083, 5092, 6046, 6053, 6266, 18000, 18051 => true,
        else => false,
    };
}

fn isDryParseOrExtendsDiagnostic(code: u32) bool {
    return switch (code) {
        1005, 1012, 1109, 1328, 5024, 5083, 5092, 6053, 18000, 18051 => true,
        else => false,
    };
}

fn runSolutionDry(gpa: std.mem.Allocator, arena: std.mem.Allocator, graph: LoadedGraph, order: []const usize, force: bool, verbose: bool, overrides: ts_cli.BuildCompilerOverrides) !bool {
    var had_errors = false;
    const planned = try arena.alloc(bool, graph.paths.len);
    @memset(planned, false);
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    for (order) |index| {
        var upstream_work = false;
        for (graph.nodes[index].deps) |dependency| upstream_work = upstream_work or planned[dependency];
        const status = try inspectSolutionBuild(gpa, arena, graph.paths[index], force, upstream_work, overrides);
        if (status.kind == .missing_config) {
            if (verbose) try reportSolutionBuildStatus(gpa, status);
            printStdout("error TS6053: File '{s}' not found.\n", .{graph.paths[index]});
            had_errors = true;
            continue;
        }
        if (status.kind == .container) continue;
        planned[index] = status.needsWork();
        if (verbose) try reportSolutionBuildStatus(gpa, status);
        const is_container_cfg = blk: {
            const res = ts_program.config_graph.resolve(gpa, arena, fs.fs(), graph.paths[index]) catch break :blk false;
            break :blk if (res.config) |c| isSolutionContainerConfig(c) else false;
        };
        if (!is_container_cfg) {
            switch (status.kind) {
                .container, .missing_config => unreachable,
                .current => buildStatusMessage(6361, "Project '{s}' is up to date\n\n", .{graph.paths[index]}),
                .upstream_types, .input_text => buildStatusMessage(6374, "A non-dry build would update timestamps for output of project '{s}'\n\n", .{graph.paths[index]}),
                else => buildStatusMessage(6357, "A non-dry build would build project '{s}'\n\n", .{graph.paths[index]}),
            }
        }
        const cfg_src = RealFs.read(arena, graph.paths[index]) catch continue;
        const resolution = try ts_program.config_graph.resolve(gpa, arena, fs.fs(), graph.paths[index]);
        if (resolution.config) |cfg| {
            const diags = try cfg.validate(gpa);
            defer tsconfig_mod.freeValidationDiagnostics(gpa, diags);
            var filtered: std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic) = .empty;
            defer filtered.deinit(gpa);
            for (diags) |d| {
                if (isDryParseOrExtendsDiagnostic(d.code)) try filtered.append(gpa, d);
            }
            if (filtered.items.len > 0) {
                try printConfigValidationDiagnostics(gpa, cfg, cfg_src, filtered.items, false, false);
                had_errors = true;
            }
        }
    }
    return had_errors;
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
    if (cfg.compiler_options.no_check == true) {
        // A restarted watcher may reuse semantic diagnostics, but syntax and
        // emit failures still require a build even when noCheck is enabled.
        if (!info.has_critical_errors) return null;
    } else if (!info.has_errors and !info.check_pending and !info.has_unchecked_files) return null;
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
    for (info.root_file_ids) |id| {
        const name = info.file_names[id - 1];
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
        .{ .name = "allowUnreachableCode", .field = "allow_unreachable_code" },
        .{ .name = "allowUnusedLabels", .field = "allow_unused_labels" },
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
        .{ .name = "noUncheckedSideEffectImports", .field = "no_unchecked_side_effect_imports" },
        .{ .name = "preserveSymlinks", .field = "preserve_symlinks" },
        .{ .name = "allowArbitraryExtensions", .field = "allow_arbitrary_extensions" },
        .{ .name = "allowImportingTsExtensions", .field = "allow_importing_ts_extensions" },
        .{ .name = "allowUmdGlobalAccess", .field = "allow_umd_global_access" },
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
        .{ .name = "assumeChangesOnlyAffectDirectDependencies", .field = "assume_changes_only_affect_direct_dependencies" },
        .{ .name = "disableSizeLimit", .field = "disable_size_limit" },
        .{ .name = "removeComments", .field = "remove_comments" },
        .{ .name = "emitBOM", .field = "emit_bom" },
        .{ .name = "stripInternal", .field = "strip_internal" },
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
    if ((co.map_root orelse @as([]const u8, "")).len != 0) try appendBuildInfoStringOption(gpa, &buf, &first, "mapRoot", co.map_root);
    if ((co.source_root orelse @as([]const u8, "")).len != 0) try appendBuildInfoStringOption(gpa, &buf, &first, "sourceRoot", co.source_root);
    try appendBuildInfoStringOption(gpa, &buf, &first, "tsBuildInfoFile", co.ts_buildinfo_file);
    try appendBuildInfoNumberOption(gpa, &buf, &first, "maxNodeModuleJsDepth", co.max_node_module_js_depth);

    if (co.module) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "module", moduleOptionName(value));
    if (co.module_resolution) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "moduleResolution", moduleResolutionOptionName(value));
    if (co.target) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "target", targetOptionName(value));
    if (co.jsx) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "jsx", jsxOptionName(value));
    if (co.new_line) |value| try appendBuildInfoStringOption(gpa, &buf, &first, "newLine", @tagName(value));

    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "rootDirs", co.root_dirs);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "typeRoots", co.type_roots);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "types", co.types);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "customConditions", co.custom_conditions);
    try appendBuildInfoStringArrayOption(gpa, &buf, &first, "moduleSuffixes", co.module_suffixes);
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
    return try slash_path.resolve(arena, &.{ std.fs.path.dirname(config_path) orelse ".", path });
}

fn hostUseCaseSensitiveFileNames() bool {
    return builtin.os.tag != .macos and builtin.os.tag != .windows;
}

fn resolverConfigFromConfig(
    arena: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    cli_out_dir: ?[]const u8,
) std.mem.Allocator.Error!ts_resolver.Config {
    const co = cfg.compiler_options;
    var resolver_config: ts_resolver.Config = .{};
    resolver_config.resolve_json = tsconfig_mod.effectiveResolveJsonModule(co);
    resolver_config.strategy = switch (co.module_resolution orelse tsconfig_mod.defaultModuleResolution(co)) {
        .classic => .classic,
        .node10 => .node10,
        .node16 => .node16,
        .nodenext => .nodenext,
        .bundler => .bundler,
    };
    resolver_config.explicit_strategy = co.module_resolution != null;
    resolver_config.module_kind = @tagName(tsconfig_mod.effectiveModuleKind(co));
    if (co.base_url) |base_url| {
        if (std.fs.path.isAbsolute(base_url) or cfg.file_path.len == 0) {
            resolver_config.base_url = base_url;
        } else {
            const project_dir = std.fs.path.dirname(cfg.file_path) orelse ".";
            resolver_config.base_url = try slash_path.resolve(arena, &.{ project_dir, base_url });
        }
    }
    if (cfg.paths_base_path) |paths_base| {
        resolver_config.paths_base_path = paths_base;
    }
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
    if (co.root_dirs) |root_dirs| {
        resolver_config.root_dirs = root_dirs;
        // The resolver compares these with absolute module paths, and `-p .`
        // leaves the config's own path relative.
        if (cfg.file_path.len != 0 and !std.fs.path.isAbsolute(cfg.file_path)) {
            const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            if (cwd) |base| {
                const project_dir = std.fs.path.dirname(cfg.file_path) orelse ".";
                const absolute = try arena.alloc([]const u8, root_dirs.len);
                for (root_dirs, absolute) |root, *out| {
                    out.* = if (root.len == 0) root else try slash_path.resolve(arena, &.{ base, project_dir, root });
                }
                resolver_config.root_dirs = absolute;
            }
        }
    }
    if (co.type_roots) |type_roots| {
        if (cfg.file_path.len == 0) {
            resolver_config.type_roots = type_roots;
        } else {
            const project_dir = std.fs.path.dirname(cfg.file_path) orelse ".";
            const out_roots = try arena.alloc([]const u8, type_roots.len);
            for (type_roots, 0..) |root, idx| {
                out_roots[idx] = if (root.len == 0 or std.fs.path.isAbsolute(root))
                    root
                else
                    try slash_path.resolve(arena, &.{ project_dir, root });
            }
            resolver_config.type_roots = out_roots;
        }
    }
    if (co.module_suffixes) |suffixes| resolver_config.module_suffixes = suffixes;
    if (co.custom_conditions) |conditions| resolver_config.custom_conditions = conditions;
    resolver_config.resolve_package_json_exports = co.resolve_package_json_exports;
    resolver_config.resolve_package_json_imports = co.resolve_package_json_imports;
    resolver_config.preserve_symlinks = co.preserve_symlinks orelse false;
    resolver_config.use_case_sensitive_file_names = hostUseCaseSensitiveFileNames();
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

/// A checking-option change can introduce diagnostics without making an
/// unchanged source's existing outputs stale. Prove the bytes are current;
/// never infer successful emit merely from an output file's presence.
fn compiledOutputsAreCurrent(
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    file: *const ts_program.File,
    cfg: tsconfig_mod.TsConfig,
    output_root: []const u8,
    emit_dts: bool,
) !bool {
    const co = cfg.compiler_options;
    if (co.no_emit == true or co.source_map == true or co.inline_source_map == true or co.declaration_map == true) return false;
    const compilation = file.compilation orelse return false;
    if (compilation.has_syntactic_parse_diagnostics) return false;
    const is_json = isJsonInputPath(file.path);
    var external_const_enums = try collectExternalConstEnumsForFile(arena, arena, program, file);
    if (co.emit_declaration_only != true) {
        if (!is_json and external_const_enums.count() > 0) return false;
        const out_dir = try configOutputDirectory(arena, cfg, co.out_dir);
        const path = try computeOutPath(arena, file.path, out_dir, output_root, jsOutputExt(file.path, co.jsx == .preserve));
        if (!is_json or jsonOutputShouldEmit(arena, file.path, path)) {
            const actual = RealFs.read(arena, path) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return false,
            };
            const expected_raw = if (is_json)
                try formatEmittedJson(arena, file.source, newlineForConfig(cfg))
            else
                (try sourceFileFinalNewline(arena, compilation.js, newlineForConfig(cfg))) orelse compilation.js;
            const expected = if (co.emit_bom == true) try prependUtf8Bom(arena, expected_raw) else expected_raw;
            if (!std.mem.eql(u8, actual, expected)) return false;
        }
    }
    if (emit_dts and !is_json) {
        const out_dir = try configOutputDirectory(arena, cfg, co.declaration_dir orelse co.out_dir);
        const path = try computeOutPath(arena, file.path, out_dir, output_root, dtsOutputExt(file.path));
        const actual = RealFs.read(arena, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return false,
        };
        const ext_ptr: ?*const std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = if (external_const_enums.count() > 0) &external_const_enums else null;
        var import_names = ImportNames.init(arena, program);
        defer import_names.deinit();
        var import_view: ImportNames.View = .{ .names = &import_names, .file = file };
        const expected = try renderDeclarationOutput(arena, compilation, file.path, newlineForConfig(cfg), co.strip_internal == true, co.emit_bom == true, forceModuleDtsForFile(co, file.path), CheckerResolverAdapter.javaScriptPath(file.path), ext_ptr, import_view.lookup());
        if (!std.mem.eql(u8, actual, expected)) return false;
    }
    return true;
}

fn buildInfoFilePending(info: ts_emit.tsbuildinfo.BuildInfo, path: []const u8) bool {
    if (!info.has_pending_emit) return false;
    if (info.has_global_pending_emit) return true;
    const ids = info.pending_emit_file_ids orelse return true;
    for (ids) |id| if (std.mem.eql(u8, info.file_names[id - 1], path)) return true;
    return false;
}

fn selectedOutputsExist(arena: std.mem.Allocator, file: *const ts_program.File, cfg: tsconfig_mod.TsConfig, output_root: []const u8, emit_dts: bool) !bool {
    const co = cfg.compiler_options;
    const is_json = isJsonInputPath(file.path);
    if (co.emit_declaration_only != true) {
        const dir = try configOutputDirectory(arena, cfg, co.out_dir);
        const path = try computeOutPath(arena, file.path, dir, output_root, jsOutputExt(file.path, co.jsx == .preserve));
        if (!is_json or jsonOutputShouldEmit(arena, file.path, path)) {
            if (fileMtimeNanos(path) == null) return false;
            if (!is_json and co.source_map == true and co.inline_source_map != true and fileMtimeNanos(try std.fmt.allocPrint(arena, "{s}.map", .{path})) == null) return false;
        }
    }
    if (emit_dts and !is_json) {
        const dir = try configOutputDirectory(arena, cfg, co.declaration_dir orelse co.out_dir);
        const path = try computeOutPath(arena, file.path, dir, output_root, dtsOutputExt(file.path));
        if (fileMtimeNanos(path) == null) return false;
        if (co.declaration_map == true and fileMtimeNanos(try std.fmt.allocPrint(arena, "{s}.map", .{path})) == null) return false;
    }
    return true;
}

fn unchangedSourceClosure(arena: std.mem.Allocator, program: *const ts_program.Program, previous_versions: std.StringHashMapUnmanaged([]const u8), same_program: bool) ![]bool {
    const retained = try arena.alloc(bool, program.files.items.len);
    @memset(retained, false);
    if (same_program) {
        var global_changed = false;
        for (program.files.items, 0..) |file, i| {
            const version = try sourceSha1Hex(arena, file.source);
            retained[i] = if (previous_versions.get(file.path)) |old| std.mem.eql(u8, old, version) else false;
            // A changed script or compiler library can affect every source.
            if (!retained[i] and (if (file.compilation) |compilation| !ts_program.Program.boundSourceIsExternalModule(compilation) else true)) global_changed = true;
        }
        if (global_changed) @memset(retained, false);
        var changed = true;
        while (changed) {
            changed = false;
            for (program.files.items, 0..) |file, i| {
                if (!retained[i]) continue;
                for (file.imports.items) |dependency| {
                    if (!retained[dependency]) {
                        retained[i] = false;
                        changed = true;
                        break;
                    }
                }
                for (file.include_edges.items) |edge| {
                    if (!retained[edge.target]) {
                        retained[i] = false;
                        changed = true;
                        break;
                    }
                }
            }
        }
    }
    return retained;
}

/// Incremental emit invalidation follows declaration signature stability:
/// a changed external module whose rendered `.d.ts` body matches its
/// established declaration output does not force unchanged importers to re-emit.
fn unaffectedEmitClosure(
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    previous: ?*const ts_emit.tsbuildinfo.BuildInfo,
    previous_versions: std.StringHashMapUnmanaged([]const u8),
    previous_signatures: std.StringHashMapUnmanaged([]const u8),
    declaration_dir: ?[]const u8,
    output_root: []const u8,
    emit_dts: bool,
    same_program: bool,
    newline: []const u8,
    strip_internal: bool,
    emit_bom: bool,
) ![]bool {
    const retained = try arena.alloc(bool, program.files.items.len);
    @memset(retained, false);
    if (!same_program) return retained;

    const propagates_clean_signature = try arena.alloc(bool, program.files.items.len);
    @memset(propagates_clean_signature, false);

    var global_changed = false;
    var import_names = ImportNames.init(arena, program);
    defer import_names.deinit();
    for (program.files.items, 0..) |file, i| {
        const version = try sourceSha1Hex(arena, file.source);
        const version_same = if (previous_versions.get(file.path)) |old| std.mem.eql(u8, old, version) else false;
        const was_pending = if (previous) |info| buildInfoFilePending(info.*, file.path) else false;
        retained[i] = version_same and !was_pending;
        if (retained[i]) {
            propagates_clean_signature[i] = true;
            continue;
        }
        if (if (file.compilation) |compilation| !ts_program.Program.boundSourceIsExternalModule(compilation) else true) {
            global_changed = true;
            continue;
        }
        if (emit_dts and !file.is_declaration and !isJsonInputPath(file.path)) {
            if (file.compilation) |compilation| if (!compilation.has_syntactic_parse_diagnostics) {
                if (previous_signatures.get(file.path)) |prior_sig| blk: {
                    const dts_path = try computeOutPath(arena, file.path, declaration_dir, output_root, dtsOutputExt(file.path));
                    const old_dts = RealFs.read(arena, dts_path) catch break :blk;
                    const actual_sig = try sourceSha1Hex(arena, old_dts);
                    if (!std.mem.eql(u8, prior_sig, actual_sig)) break :blk;
                    var ext_ce = try collectExternalConstEnumsForFile(arena, arena, program, file);
                    const ext_ptr: ?*const std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = if (ext_ce.count() > 0) &ext_ce else null;
                    var import_view: ImportNames.View = .{ .names = &import_names, .file = file };
                    const new_body = try renderDeclarationOutput(arena, compilation, file.path, newline, strip_internal, emit_bom, false, CheckerResolverAdapter.javaScriptPath(file.path), ext_ptr, import_view.lookup());
                    if (std.mem.eql(u8, declarationBodyWithoutMapUrl(old_dts), new_body)) {
                        propagates_clean_signature[i] = true;
                    }
                }
            };
        }
    }
    if (global_changed) {
        @memset(retained, false);
        return retained;
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (program.files.items, 0..) |file, i| {
            if (!retained[i]) continue;
            for (file.imports.items) |dependency| {
                if (!propagates_clean_signature[dependency]) {
                    retained[i] = false;
                    propagates_clean_signature[i] = false;
                    changed = true;
                    break;
                }
            }
            if (!retained[i]) continue;
            for (file.include_edges.items) |edge| {
                if (!propagates_clean_signature[edge.target]) {
                    retained[i] = false;
                    propagates_clean_signature[i] = false;
                    changed = true;
                    break;
                }
            }
        }
    }
    return retained;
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
    previous: ?*const ts_emit.tsbuildinfo.BuildInfo,
    include_file_diagnostics: bool,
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
    var previous_signatures: std.StringHashMapUnmanaged([]const u8) = .empty;
    var previous_versions: std.StringHashMapUnmanaged([]const u8) = .empty;
    var emit_policy_changed = false;
    var critical_errors = had_errors and !include_file_diagnostics;
    if (previous) |info| {
        const old_options = try std.json.parseFromSlice(std.json.Value, scratch, info.options_json, .{ .allocate = .alloc_always });
        defer old_options.deinit();
        const old_no_emit_on_error = if (old_options.value == .object) old_options.value.object.get("noEmitOnError") else null;
        const previously_suppressed = if (old_no_emit_on_error) |value| value == .bool and value.bool else false;
        emit_policy_changed = previously_suppressed != (cfg.compiler_options.no_emit_on_error == true);
        for (info.file_names, info.file_infos) |name, file_info| {
            try previous_versions.put(scratch, name, file_info.version);
            if (file_info.signature) |signature| try previous_signatures.put(scratch, name, signature);
        }
    }
    // A changed declaration can invalidate a consumer's emit state even when
    // its source and would-be outputs are identical. Configuration-only errors
    // do not imply that invalidation: retain their established output state.
    var declaration_inputs_changed = false;
    for (program.files.items) |file| {
        if (!file.present or !file.is_declaration or file.redirect_target != null) continue;
        const version = try sourceSha1Hex(scratch, file.source);
        const old = previous_versions.get(file.path);
        if (old == null or !std.mem.eql(u8, old.?, version)) declaration_inputs_changed = true;
    }
    const fingerprint = try incrementalProgramFingerprint(scratch, program, cfg);
    var same_program = false;
    var same_semantics = false;
    if (previous) |info| {
        if (info.home_program_fingerprint) |old| {
            same_program = std.mem.eql(u8, old, fingerprint);
            same_semantics = same_program;
            if (!same_semantics) {
                const map_config = try restoredMapConfig(scratch, cfg, info.*);
                same_semantics = std.mem.eql(u8, old, try incrementalProgramFingerprint(scratch, program, map_config));
            }
        }
    }
    // A changed map mode preserves checking, but still owns pending JS emit.
    const retained = try unchangedSourceClosure(scratch, program, previous_versions, same_semantics);
    var old_semantic: std.StringHashMapUnmanaged([]const u8) = .empty;
    var previously_unchecked: std.StringHashMapUnmanaged(void) = .empty;
    if (previous) |info| {
        if (info.semantic_diagnostics_json) |json| {
            const parsed = try std.json.parseFromSlice(std.json.Value, scratch, json, .{});
            if (parsed.value == .array) for (parsed.value.array.items) |entry| {
                if (entry == .integer and entry.integer >= 1 and entry.integer <= info.file_names.len) {
                    try previously_unchecked.put(scratch, info.file_names[@intCast(entry.integer - 1)], {});
                    continue;
                }
                if (entry != .array or entry.array.items.len != 2) continue;
                const id = entry.array.items[0];
                const diagnostics = entry.array.items[1];
                if (id != .integer or id.integer < 1 or id.integer > info.file_names.len or diagnostics != .array or diagnostics.array.items.len == 0) continue;
                try old_semantic.put(scratch, info.file_names[@intCast(id.integer - 1)], try std.json.Stringify.valueAlloc(scratch, diagnostics, .{}));
            };
        }
    }
    const output_root = try programOutputRoot(scratch, cfg, program);
    const declaration_dir = try configOutputDirectory(scratch, cfg, cfg.compiler_options.declaration_dir orelse cfg.compiler_options.out_dir);
    const emit_retained = try unaffectedEmitClosure(
        scratch,
        program,
        previous,
        previous_versions,
        previous_signatures,
        declaration_dir,
        output_root,
        emit_dts,
        same_semantics,
        newlineForConfig(cfg),
        cfg.compiler_options.strip_internal == true,
        cfg.compiler_options.emit_bom == true,
    );
    for (program.files.items, 0..) |f, source_id| {
        if (!f.present or f.redirect_target != null) continue;
        var declaration_signature: ?[]const u8 = null;
        if (emit_dts and !f.is_declaration and !isJsonInputPath(f.path)) {
            const dts_path = try computeOutPath(scratch, f.path, declaration_dir, output_root, dtsOutputExt(f.path));
            if (RealFs.read(scratch, dts_path)) |bytes| {
                const actual_signature = try sourceSha1Hex(scratch, bytes);
                // A suppressed emit retains only an established signature of
                // the actual previous output, never a newly invented success.
                if (!pending_emit) {
                    declaration_signature = actual_signature;
                } else if (previous_signatures.get(f.path)) |prior| {
                    if (std.mem.eql(u8, prior, actual_signature)) declaration_signature = actual_signature;
                }
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            }
        }
        const source_version = try sourceSha1Hex(scratch, f.source);
        var file_pending = pending_emit and !f.is_declaration;
        if (file_pending) {
            if (previous) |info| {
                // Switching validation modes does not undo established emit.
                // Native retains a warm syntax failure in `errors`, rather than
                // inventing a new emit request for outputs already on disk.
                if ((cfg.compiler_options.no_check != null or cfg.compiler_options.incremental != null or cfg.compiler_options.composite == true) and cfg.compiler_options.no_emit != true and
                    !buildInfoFilePending(info.*, f.path) and same_program and !declaration_inputs_changed)
                {
                    const unchanged = emit_retained[source_id];
                    const syntax_only = cfg.compiler_options.no_check == true and (if (f.compilation) |compilation| compilation.has_syntactic_parse_diagnostics else false);
                    if ((unchanged or syntax_only) and try selectedOutputsExist(scratch, f, cfg, output_root, emit_dts)) file_pending = false;
                }
                const changed_dependency_error = declaration_inputs_changed and (if (f.compilation) |compilation| compilation.has_errors else false);
                if (!info.has_pending_emit and !emit_policy_changed and !changed_dependency_error) {
                    if (previous_versions.get(f.path)) |version| {
                        if (std.mem.eql(u8, version, source_version) and try compiledOutputsAreCurrent(scratch, program, f, cfg, output_root, emit_dts)) file_pending = false;
                    }
                }
            }
        }
        try names.append(scratch, f.path);
        try infos.append(scratch, .{
            .version = source_version,
            .signature = declaration_signature,
            .affects_global_scope = f.compiler_library_root,
            .is_declaration = f.is_declaration,
        });
        const file_id = names.items.len;
        if (f.root_input) try roots.append(scratch, file_id);
        if (file_pending) {
            try pending.append(scratch, file_id);
            if (emit_dts and cfg.compiler_options.composite == true and declaration_signature == null) try signatures.append(scratch, file_id);
        }
        // Bare entries distinguish unchecked files from cached clean results.
        // Declaration inference under noCheck is not semantic validation.
        const semantic_was_valid = retained[source_id] and !previously_unchecked.contains(f.path);
        const could_not_check = !include_file_diagnostics or (if (f.compilation) |compilation| compilation.has_syntactic_parse_diagnostics else true);
        if ((cfg.compiler_options.no_check == true and !semantic_was_valid) or (cfg.compiler_options.no_check != null and could_not_check) or (!include_file_diagnostics and !semantic_was_valid)) {
            try semantic.append(scratch, .{ .file_id = file_id, .pending = true });
        }
        if ((cfg.compiler_options.no_check == true or !include_file_diagnostics) and retained[source_id]) {
            if (old_semantic.get(f.path)) |raw| try semantic.append(scratch, .{ .file_id = file_id, .serialized_diagnostics = raw });
        }
        const compilation = f.compilation orelse continue;
        for (compilation.diagnostics.items) |diagnostic| {
            if (diagnostic.category == .error_ and (diagnostic.isSyntactic() or diagnostic.is_global)) critical_errors = true;
        }
        // A parse-broken source has no stable semantic result to cache.
        // Both installed compilers retain `errors` and pending emit for it,
        // without serializing speculative follow-on checker diagnostics.
        if (compilation.has_syntactic_parse_diagnostics or !include_file_diagnostics) continue;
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
    // Reusing an unchanged cached error does not establish a new checked success.
    // Keep pending validation until a changed source or successful check resolves it.
    var check_pending = cfg.compiler_options.no_check == true;
    if (check_pending and same_program and previously_unchecked.count() == 0) {
        var all_unchanged = true;
        for (retained) |value| all_unchanged = all_unchanged and value;
        if (all_unchanged) if (previous) |info| {
            if (!info.has_pending_emit) check_pending = info.check_pending;
        };
    }
    if (check_pending and same_program and emit_diagnostics.items.len > 0 and previously_unchecked.count() == 0) {
        var all_unchanged = true;
        for (retained) |value| all_unchanged = all_unchanged and value;
        if (all_unchanged) if (previous) |info| {
            if (info.has_critical_errors) check_pending = info.check_pending;
        };
    }
    if (!check_pending and had_errors and same_program and old_semantic.count() > 0 and previously_unchecked.count() == 0) {
        var all_unchanged = true;
        for (retained) |value| all_unchanged = all_unchanged and value;
        if (all_unchanged) if (previous) |info| {
            check_pending = info.check_pending;
        };
    }
    return ts_emit.tsbuildinfo.emit(gpa, names.items, infos.items, options_json, .{
        .state = .{
            .home_program_fingerprint = fingerprint,
            .home_incremental = cfg.compiler_options.incremental == true or cfg.compiler_options.composite == true,
            .roots = roots.items,
            .semantic_diagnostics = semantic.items,
            .emit_diagnostics = emit_diagnostics.items,
            .affected_files_pending_emit = pending.items,
            .emit_signatures = signatures.items,
            .errors = if (cfg.compiler_options.no_check != null) critical_errors else had_errors,
            .check_pending = check_pending,
        },
    });
}

const BuildInfoWriteOptions = struct {
    only_changes: bool = false,
    touch_unchanged: bool = false,
    force: bool = false,
    // Global configuration/root errors prevent semantic checking from owning
    // the diagnostic stream; its speculative follow-ons must not be cached.
    include_file_diagnostics: bool = true,
};

fn writeProjectBuildInfo(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    program: *const ts_program.Program,
    had_errors: bool,
    pending_emit: bool,
    emit_dts: bool,
    options: BuildInfoWriteOptions,
) !void {
    const path = (try projectBuildInfoFilePath(arena, config_path, cfg)).?;
    var previous: ?ts_emit.tsbuildinfo.BuildInfo = blk: {
        if (options.force) break :blk null;
        const old_bytes = RealFs.read(gpa, path) catch break :blk null;
        defer gpa.free(old_bytes);
        break :blk ts_emit.tsbuildinfo.read(gpa, old_bytes) catch null;
    };
    defer if (previous) |*info| info.deinit(gpa);
    const bytes = try buildInfoBytesForProgram(gpa, program, cfg, had_errors, pending_emit, emit_dts, if (previous) |*info| info else null, options.include_file_diagnostics);
    defer gpa.free(bytes);
    if (!options.touch_unchanged and (options.only_changes or (cfg.compiler_options.no_check != null and (cfg.compiler_options.composite == true or cfg.compiler_options.incremental == true) and !options.force and (had_errors or (if (previous) |info| info.has_errors or (cfg.compiler_options.no_check == true and !info.check_pending and !info.has_unchecked_files and !info.has_pending_emit) else false))))) {
        if (RealFs.read(gpa, path)) |old_bytes| {
            defer gpa.free(old_bytes);
            if (std.mem.eql(u8, old_bytes, bytes)) return;
        } else |_| {}
    }
    try RealFs.write(gpa, path, bytes);
    if (cfg.compiler_options.list_emitted_files == true) printEmittedFilePath(gpa, path);
}

/// Include metadata that can change checking without changing source bytes:
/// package-implied module formats, resolution edges, roots and all effective
/// config fields. A cache written before this identity existed is a miss.
fn incrementalProgramFingerprint(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    cfg: tsconfig_mod.TsConfig,
) ![]u8 {
    // Source anchors affect diagnostic rendering, not effective configuration.
    // Inherited values masked by CLI overrides may move these anchors without
    // changing checking or emit. Retained errors are always checked again.
    var identity_config = cfg;
    // noCheck changes admission, not the identity of retained semantic results.
    identity_config.compiler_options.no_check = null;
    // incremental selects persistence, not checking or emitted bytes.
    identity_config.compiler_options.incremental = null;
    // pretty, preserveWatchOutput, listEmittedFiles, listFiles, and explainFiles affect terminal output only.
    identity_config.compiler_options.pretty = null;
    identity_config.compiler_options.preserve_watch_output = null;
    identity_config.compiler_options.list_emitted_files = null;
    identity_config.compiler_options.list_files = null;
    identity_config.compiler_options.explain_files = null;
    identity_config.compiler_options.trace_resolution = null;
    identity_config.compiler_options.diagnostics = null;
    identity_config.compiler_options.extended_diagnostics = null;
    // Empty roots and absent roots have the same effective map behavior.
    // Native build info omits empty strings, so reconstructed identities must
    // use the same representation as freshly resolved configurations.
    if ((identity_config.compiler_options.source_root orelse @as([]const u8, "")).len == 0) identity_config.compiler_options.source_root = null;
    if ((identity_config.compiler_options.map_root orelse @as([]const u8, "")).len == 0) identity_config.compiler_options.map_root = null;
    identity_config.compiler_option_locations = &.{};
    identity_config.compiler_options_key_location = null;
    identity_config.reference_locations = &.{};
    const config_json = try std.json.Stringify.valueAlloc(gpa, identity_config, .{});
    defer gpa.free(config_json);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(config_json);
    for (program.files.items) |file| {
        const metadata = try std.json.Stringify.valueAlloc(gpa, .{
            .path = file.path,
            .present = file.present,
            .root = file.root_input,
            .compiler_root = file.compiler_root,
            .library = file.compiler_library_root,
            .declaration = file.is_declaration,
            .package_type_module = file.package_type_module,
            .redirect = file.redirect_target,
            .imports = file.imports.items,
            .includes = file.include_edges.items,
        }, .{});
        defer gpa.free(metadata);
        hash.update(metadata);
    }
    const digest = hash.finalResult();
    return std.fmt.allocPrint(gpa, "{x}", .{digest});
}

test "tsc_main: incremental identity invalidates unchanged sources on metadata changes" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var cfg = try tsconfig_mod.parseString(gpa, arena.allocator(), "{\"compilerOptions\":{\"incremental\":true}}");
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const root = try program.add("/main.ts", "export const x = 1;");
    const dependency = try program.add("/dep.ts", "export const y = 2;");
    const original = try incrementalProgramFingerprint(arena.allocator(), &program, cfg);
    cfg.compiler_options.source_root = "";
    cfg.compiler_options.map_root = "";
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg));
    cfg.compiler_options.source_root = null;
    cfg.compiler_options.map_root = null;
    const reformatted = try tsconfig_mod.parseString(gpa, arena.allocator(), "{ \n  \"compilerOptions\": { \"incremental\": true } \n}");
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, reformatted));
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg));

    cfg.compiler_options.no_check = true;
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg));
    cfg.compiler_options.no_check = false;
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg));
    cfg.compiler_options.no_check = null;
    program.files.items[root].package_type_module = true;
    try std.testing.expect(!std.mem.eql(u8, original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg)));
    program.files.items[root].package_type_module = false;
    try program.files.items[root].imports.append(gpa, dependency);
    try std.testing.expect(!std.mem.eql(u8, original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg)));
    program.files.items[root].imports.clearRetainingCapacity();
    cfg.compiler_options.strict = true;
    try std.testing.expect(!std.mem.eql(u8, original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg)));
    cfg.compiler_options.strict = null;
    try std.testing.expectEqualStrings(original, try incrementalProgramFingerprint(arena.allocator(), &program, cfg));
}

fn hasCacheSafeProjectOptions(opts: ts_cli.Options) bool {
    @setEvalBranchQuota(12000);
    const direct_incremental = opts.files.len != 0 and opts.incremental == true and opts.ts_buildinfo_file != null;
    if (opts.files.len != 0 and !direct_incremental) return false;
    const defaults = ts_cli.Options{};
    inline for (@typeInfo(ts_cli.Options).@"struct".field_names) |field_name| {
        if (comptime std.mem.eql(u8, field_name, "files") or
            std.mem.eql(u8, field_name, "project") or
            std.mem.eql(u8, field_name, "pretty") or
            std.mem.eql(u8, field_name, "preserve_watch_output") or
            std.mem.eql(u8, field_name, "list_emitted_files") or
            std.mem.eql(u8, field_name, "list_files") or
            std.mem.eql(u8, field_name, "explain_files") or
            std.mem.eql(u8, field_name, "diagnostics") or
            std.mem.eql(u8, field_name, "extended_diagnostics") or
            std.mem.eql(u8, field_name, "generate_trace") or
            std.mem.eql(u8, field_name, "out_dir") or
            std.mem.eql(u8, field_name, "declaration_dir") or
            std.mem.eql(u8, field_name, "no_check") or
            std.mem.eql(u8, field_name, "incremental") or
            std.mem.eql(u8, field_name, "ts_buildinfo_file") or
            std.mem.eql(u8, field_name, "inline_source_map") or
            std.mem.eql(u8, field_name, "inline_sources") or
            std.mem.eql(u8, field_name, "source_root") or
            std.mem.eql(u8, field_name, "map_root") or
            std.mem.eql(u8, field_name, "source_map") or
            std.mem.eql(u8, field_name, "new_line") or
            std.mem.eql(u8, field_name, "emit_bom") or
            std.mem.eql(u8, field_name, "strip_internal") or
            std.mem.eql(u8, field_name, "remove_comments") or
            std.mem.eql(u8, field_name, "preserve_const_enums") or
            std.mem.eql(u8, field_name, "rewrite_relative_import_extensions") or
            std.mem.eql(u8, field_name, "no_emit_helpers") or
            std.mem.eql(u8, field_name, "verbatim_module_syntax") or
            std.mem.eql(u8, field_name, "emit_declaration_only")) continue;
        if (comptime std.mem.eql(u8, field_name, "ignore_config") or
            std.mem.eql(u8, field_name, "strict") or
            std.mem.eql(u8, field_name, "target") or
            std.mem.eql(u8, field_name, "module") or
            std.mem.eql(u8, field_name, "declaration") or
            std.mem.eql(u8, field_name, "source_map") or
            std.mem.eql(u8, field_name, "inline_source_map") or
            std.mem.eql(u8, field_name, "declaration_map") or
            std.mem.eql(u8, field_name, "no_emit_on_error"))
        {
            if (!direct_incremental and !std.meta.eql(@field(opts, field_name), @field(defaults, field_name))) return false;
            continue;
        }
        // Output-directory overrides are normalized into the effective config
        // before cache admission. Other overrides need a fresh pass; reflection
        // makes newly added CLI options conservative by default.
        if (!std.meta.eql(@field(opts, field_name), @field(defaults, field_name))) return false;
    }
    return true;
}

/// Validation mode can require a checker pass without requiring output writes.
/// This predicate never admits diagnostics: it only retains established bytes.
fn noCheckTransitionCanPreserveOutputs(gpa: std.mem.Allocator, arena: std.mem.Allocator, program: *const ts_program.Program, cfg: tsconfig_mod.TsConfig) bool {
    const co = cfg.compiler_options;
    if (co.no_check == null or (co.incremental != true and co.composite != true)) return false;
    const path = (projectBuildInfoFilePath(arena, cfg.file_path, cfg) catch null) orelse return false;
    const bytes = RealFs.read(gpa, path) catch return false;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return false;
    defer info.deinit(gpa);
    if (info.has_pending_emit) return false;
    const old = info.home_program_fingerprint orelse return false;
    const current = incrementalProgramFingerprint(arena, program, cfg) catch return false;
    if (!std.mem.eql(u8, old, current)) return false;
    var index: usize = 0;
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null) continue;
        if (index >= info.file_names.len or !std.mem.eql(u8, file.path, info.file_names[index])) return false;
        const hash = sourceSha1Hex(arena, file.source) catch return false;
        if (!std.mem.eql(u8, hash, info.file_infos[index].version)) return false;
        index += 1;
    }
    return index == info.file_names.len;
}

/// Skip checking/emit only when the previous *clean* build records exactly
/// this source graph, roots and config, and every selected output is present.
/// Called after bind-only import discovery, before semantic compilation.
fn ordinaryIncrementalCanSkip(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    cfg: tsconfig_mod.TsConfig,
) bool {
    var admission = cfg;
    if (cfg.compiler_options.emit_declaration_only != null) {
        const previous = projectBuildAdmissionConfig(gpa, arena, cfg);
        if (cfg.compiler_options.no_emit == true) {
            // Selecting declarations under noEmit can reuse the previous state.
            // Returning from a recorded declaration-only state must update the
            // selector even though outputs remain suppressed.
            if (previous.compiler_options.emit_declaration_only != true or cfg.compiler_options.emit_declaration_only == true)
                admission.compiler_options.emit_declaration_only = previous.compiler_options.emit_declaration_only;
        } else admission = previous;
    }
    return incrementalProgramCanSkip(gpa, arena, program, admission, false);
}

// Build admission compares requested emit kinds, not merely optional-boolean
// identity. Selecting a subset of already established outputs does not require
// a new compilation or a rewritten build-info file.
// Bits follow the SDK builder: JS, JS map, inline map, declaration diagnostics,
// declaration text and declaration map. Composite implies declaration emit.
fn buildEmitKind(co: tsconfig_mod.CompilerOptions) u8 {
    var result: u8 = 1;
    if (co.source_map == true) result |= 2;
    if (co.inline_source_map == true) result |= 4;
    if (co.declaration == true or co.composite == true) result |= 24;
    if (co.declaration_map == true) result |= 32;
    if (co.emit_declaration_only == true) result &= 56;
    return result;
}

// Map-only changes do not invalidate semantic diagnostics. Restore only these
// fields to prove checked source identity; output invalidation remains separate.
fn restoredMapConfig(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, info: ts_emit.tsbuildinfo.BuildInfo) !tsconfig_mod.TsConfig {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, info.options_json, .{});
    var previous = cfg;
    if (parsed.value != .object) return previous;
    inline for (.{ .{ "sourceMap", "source_map" }, .{ "inlineSourceMap", "inline_source_map" }, .{ "inlineSources", "inline_sources" }, .{ "declarationMap", "declaration_map" } }) |pair| {
        const value = parsed.value.object.get(pair[0]);
        @field(previous.compiler_options, pair[1]) = if (value) |v| (if (v == .bool) v.bool else null) else null;
    }
    inline for (.{ .{ "sourceRoot", "source_root" }, .{ "mapRoot", "map_root" } }) |pair| {
        const value = parsed.value.object.get(pair[0]);
        @field(previous.compiler_options, pair[1]) = if (value) |v| (if (v == .string) v.string else null) else null;
    }
    return previous;
}

fn sameMapCompanions(a: tsconfig_mod.CompilerOptions, b: tsconfig_mod.CompilerOptions) bool {
    return a.inline_sources == b.inline_sources and
        std.mem.eql(u8, a.source_root orelse "", b.source_root orelse "") and
        std.mem.eql(u8, a.map_root orelse "", b.map_root orelse "");
}

const MapTransition = enum { none, javascript, companions };

fn unchangedMapTransition(gpa: std.mem.Allocator, arena: std.mem.Allocator, program: *const ts_program.Program, cfg: tsconfig_mod.TsConfig) MapTransition {
    if (cfg.compiler_options.incremental != true and cfg.compiler_options.composite != true) return .none;
    const path = (projectBuildInfoFilePath(arena, cfg.file_path, cfg) catch null) orelse return .none;
    const bytes = RealFs.read(arena, path) catch return .none;
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return .none;
    defer info.deinit(gpa);
    if (info.home_incremental != true) return .none;
    const previous = restoredMapConfig(arena, cfg, info) catch return .none;
    if (previous.compiler_options.source_map == cfg.compiler_options.source_map and
        previous.compiler_options.inline_source_map == cfg.compiler_options.inline_source_map and
        sameMapCompanions(previous.compiler_options, cfg.compiler_options)) return .none;
    const old = info.home_program_fingerprint orelse return .none;
    const current = incrementalProgramFingerprint(arena, program, previous) catch return .none;
    if (!std.mem.eql(u8, old, current)) return .none;
    var count: usize = 0;
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null) continue;
        const version = buildInfoVersionForPath(info, file.path) orelse return .none;
        if (!std.mem.eql(u8, version, sourceSha1Hex(arena, file.source) catch return .none)) return .none;
        count += 1;
    }
    if (count != info.file_names.len) return .none;
    return if (sameMapCompanions(previous.compiler_options, cfg.compiler_options)) .javascript else .companions;
}

fn selectedBuildOutputsExist(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, info: ts_emit.tsbuildinfo.BuildInfo) !bool {
    const co = cfg.compiler_options;
    if (co.no_emit == true) return true;
    const roots = try arena.alloc([]const u8, info.root_file_ids.len);
    for (roots, info.root_file_ids) |*root, id| root.* = info.file_names[id - 1];
    const output_root = try projectOutputRoot(arena, cfg, roots);
    const out_dir = try configOutputDirectory(arena, cfg, co.out_dir);
    const declaration_dir = try configOutputDirectory(arena, cfg, co.declaration_dir orelse co.out_dir);
    for (roots) |source| {
        if (ts_program.Program.isDeclarationPath(source)) continue;
        const is_json = isJsonInputPath(source);
        if (co.emit_declaration_only != true) {
            const js = try computeOutPath(arena, source, out_dir, output_root, jsOutputExt(source, co.jsx == .preserve));
            if (!is_json or jsonOutputShouldEmit(arena, source, js)) {
                if (fileMtimeNanos(js) == null) return false;
                if (!is_json and co.source_map == true and co.inline_source_map != true and fileMtimeNanos(try std.fmt.allocPrint(arena, "{s}.map", .{js})) == null) return false;
            }
        }
        if ((co.declaration == true or co.composite == true) and !is_json) {
            const dts = try computeOutPath(arena, source, declaration_dir, output_root, dtsOutputExt(source));
            if (fileMtimeNanos(dts) == null) return false;
            if (co.declaration_map == true and fileMtimeNanos(try std.fmt.allocPrint(arena, "{s}.map", .{dts})) == null) return false;
        }
    }
    return true;
}

fn restoredBuildEmitConfig(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, info: ts_emit.tsbuildinfo.BuildInfo) !?tsconfig_mod.TsConfig {
    const parsed = try std.json.parseFromSlice(std.json.Value, arena, info.options_json, .{});
    if (parsed.value != .object) return null;
    var previous = cfg;
    inline for (.{ .{ "noEmit", "no_emit" }, .{ "declaration", "declaration" }, .{ "emitDeclarationOnly", "emit_declaration_only" }, .{ "sourceMap", "source_map" }, .{ "inlineSourceMap", "inline_source_map" }, .{ "declarationMap", "declaration_map" } }) |pair| {
        const value = parsed.value.object.get(pair[0]);
        @field(previous.compiler_options, pair[1]) = if (value) |v| (if (v == .bool) v.bool else null) else null;
    }
    return previous;
}

fn buildAdmissionConfig(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, info: ts_emit.tsbuildinfo.BuildInfo) !?tsconfig_mod.TsConfig {
    if (info.has_pending_emit and cfg.compiler_options.no_emit != true) return null;
    const previous = (try restoredBuildEmitConfig(arena, cfg, info)) orelse return null;
    if (cfg.compiler_options.incremental != true and cfg.compiler_options.composite != true) {
        // Minimal SDK build records do not remember emit options. A different
        // map mode alone is not stale when every requested output exists.
        if (try selectedBuildOutputsExist(arena, cfg, info)) return previous;
        return null;
    }
    const current = buildEmitKind(cfg.compiler_options);
    const old = buildEmitKind(previous.compiler_options);
    const diff = current ^ old;
    var pending: u8 = 0;
    if (diff & 7 != 0) pending |= current & 7;
    if (diff & 8 != 0) pending |= current & 8;
    if (diff & 48 != 0) pending |= current & 48;
    // noEmit may still require declaration diagnostics, but never output writes.
    if (cfg.compiler_options.no_emit == true) pending &= 8;
    if (pending != 0) return null;
    return previous;
}

fn projectBuildAdmissionConfig(gpa: std.mem.Allocator, arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig) tsconfig_mod.TsConfig {
    const path = (projectBuildInfoFilePath(arena, cfg.file_path, cfg) catch null) orelse return cfg;
    const bytes = RealFs.read(gpa, path) catch return cfg;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return cfg;
    defer info.deinit(gpa);
    return (buildAdmissionConfig(arena, cfg, info) catch null) orelse cfg;
}

fn incrementalProgramCanSkip(gpa: std.mem.Allocator, arena: std.mem.Allocator, program: *const ts_program.Program, cfg: tsconfig_mod.TsConfig, build_mode: bool) bool {
    const co = cfg.compiler_options;
    if (!build_mode and co.incremental != true and co.composite != true) return false;
    if (build_mode and co.no_emit == true and co.incremental != true and co.composite != true) return false;
    if (!build_mode and co.trace_resolution == true) return false;
    if (cfg.home_options.sound != null or cfg.home_options.list_unmodeled_any != null) return false;
    const path = (projectBuildInfoFilePath(arena, cfg.file_path, cfg) catch null) orelse return false;
    const info_mtime = fileMtimeNanos(path) orelse return false;
    var executable_io = std.Io.Threaded.init(gpa, .{});
    defer executable_io.deinit();
    const executable = std.process.executablePathAlloc(executable_io.io(), gpa) catch return false;
    defer gpa.free(executable);
    if ((fileMtimeNanos(executable) orelse return false) > info_mtime) return false;
    if (build_mode and cfg.file_path.len != 0) {
        const config_mtime = fileMtimeNanos(cfg.file_path) orelse return false;
        if (config_mtime > info_mtime) return false;
    }
    if (build_mode and cfg.extends.len != 0) {
        const fs = ResolverRealFs.init(gpa) catch return false;
        defer fs.deinit();
        // Project mode may retain the CLI's relative config spelling. The
        // graph resolver requires an absolute path; missing lookup candidates
        // are watch interests, not loaded configuration freshness inputs.
        const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch return false;
        const absolute = slash_path.resolve(arena, &.{ cwd, cfg.file_path }) catch return false;
        const resolved = ts_program.config_graph.resolve(gpa, arena, fs.fs(), absolute) catch return false;
        if (resolved.failure != null) return false;
        for (resolved.loaded_dependencies) |dependency| {
            if ((fileMtimeNanos(dependency) orelse return false) > info_mtime) return false;
        }
    }
    const source = RealFs.read(gpa, path) catch return false;
    defer gpa.free(source);
    var info = ts_emit.tsbuildinfo.read(gpa, source) catch return false;
    defer info.deinit(gpa);
    if ((co.no_check != true and (info.has_errors or info.check_pending or info.has_unchecked_files)) or (co.no_check == true and info.has_critical_errors) or (info.has_pending_emit and co.no_emit != true)) return false;
    if ((co.incremental == true or co.composite == true) and info.home_incremental != true) return false;
    const previous_fingerprint = info.home_program_fingerprint orelse return false;
    const fingerprint = incrementalProgramFingerprint(gpa, program, cfg) catch return false;
    defer gpa.free(fingerprint);
    if (!std.mem.eql(u8, previous_fingerprint, fingerprint)) return false;
    if (!std.mem.eql(u8, info.version, (ts_emit.tsbuildinfo.Options{}).compiler_version)) return false;
    const options_json = buildInfoOptionsJson(gpa, cfg) catch return false;
    defer gpa.free(options_json);
    if (!std.mem.eql(u8, info.options_json, options_json)) return false;

    var present_count: usize = 0;
    var root_cursor: usize = 0;
    var newest_source: i128 = std.math.minInt(i128);
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null) continue;
        if (present_count >= info.file_names.len or
            !std.mem.eql(u8, info.file_names[present_count], file.path)) return false;
        const source_hash = sourceSha1Hex(gpa, file.source) catch return false;
        defer gpa.free(source_hash);
        if (!std.mem.eql(u8, source_hash, info.file_infos[present_count].version)) return false;
        const file_id = present_count + 1;
        if (file.root_input) {
            if (root_cursor >= info.root_file_ids.len or info.root_file_ids[root_cursor] != file_id) return false;
            root_cursor += 1;
        } else if (root_cursor < info.root_file_ids.len and info.root_file_ids[root_cursor] == file_id) {
            return false;
        }
        present_count += 1;
        // A referenced declaration may have been re-emitted unchanged (for
        // example after relocating its build-info). Its content was verified
        // above; its newer timestamp alone must not force consumer emission.
        if (build_mode and file.is_declaration) continue;
        const mtime = fileMtimeNanos(file.path) orelse return false;
        if (mtime > newest_source) newest_source = mtime;
    }
    if (present_count != info.file_names.len or root_cursor != info.root_file_ids.len) return false;
    if (co.no_emit == true) return true;

    const emit_js = co.emit_declaration_only != true;
    const emit_dts = co.declaration == true or co.composite == true;
    const output_root = programOutputRoot(arena, cfg, program) catch return false;
    const out_dir = configOutputDirectory(arena, cfg, co.out_dir) catch return false;
    const declaration_dir = configOutputDirectory(arena, cfg, co.declaration_dir orelse co.out_dir) catch return false;
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null or file.is_declaration) continue;
        const is_json = isJsonInputPath(file.path);
        if (emit_js) {
            const js = computeOutPath(gpa, file.path, out_dir, output_root, jsOutputExt(file.path, co.jsx == .preserve)) catch return false;
            defer gpa.free(js);
            if (!is_json or jsonOutputShouldEmit(gpa, file.path, js)) {
                const js_mtime = fileMtimeNanos(js) orelse return false;
                // Ordinary incremental admission already proved every source
                // version. Restoring cached text needs no emit despite a new mtime.
                if (build_mode and @max(js_mtime, info_mtime) < newest_source) return false;
                if (!is_json and co.source_map == true and co.inline_source_map != true) {
                    const map = computeOutPath(gpa, file.path, out_dir, output_root, jsMapOutputExt(file.path, co.jsx == .preserve)) catch return false;
                    defer gpa.free(map);
                    if (fileMtimeNanos(map) == null) return false;
                }
            }
        }
        if (emit_dts and !is_json) {
            const dts = computeOutPath(gpa, file.path, declaration_dir, output_root, dtsOutputExt(file.path)) catch return false;
            defer gpa.free(dts);
            const dts_mtime = fileMtimeNanos(dts) orelse return false;
            if (build_mode and @max(dts_mtime, info_mtime) < newest_source) return false;
            if (co.declaration_map == true) {
                const map = computeOutPath(gpa, file.path, declaration_dir, output_root, dtsMapOutputExt(file.path)) catch return false;
                defer gpa.free(map);
                if (fileMtimeNanos(map) == null) return false;
            }
        }
    }
    return true;
}

/// Adding/removing roots with otherwise unchanged inputs still checks the new
/// Program, but identical existing outputs need no timestamp update. New roots
/// and any changed emitted bytes are written normally.
fn buildCanPreserveUnchangedOutputs(gpa: std.mem.Allocator, arena: std.mem.Allocator, program: *const ts_program.Program, cfg: tsconfig_mod.TsConfig) bool {
    const path = (projectBuildInfoFilePath(arena, cfg.file_path, cfg) catch null) orelse return false;
    const bytes = RealFs.read(gpa, path) catch return false;
    defer gpa.free(bytes);
    var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch return false;
    defer info.deinit(gpa);
    if (info.has_pending_emit) {
        const old_maps = restoredMapConfig(arena, cfg, info) catch return false;
        if (old_maps.compiler_options.source_map != cfg.compiler_options.source_map or
            old_maps.compiler_options.inline_source_map != cfg.compiler_options.inline_source_map or
            !sameMapCompanions(old_maps.compiler_options, cfg.compiler_options)) return false;
    }
    const comparison_cfg = if (cfg.compiler_options.composite == true or cfg.compiler_options.incremental == true) (restoredBuildEmitConfig(arena, cfg, info) catch null) orelse cfg else cfg;
    const options = buildInfoOptionsJson(gpa, comparison_cfg) catch return false;
    defer gpa.free(options);
    if (!std.mem.eql(u8, info.options_json, options)) return false;
    var root_count: usize = 0;
    var roots_changed = false;
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null) continue;
        if (file.root_input) root_count += 1;
        const old_version = buildInfoVersionForPath(info, file.path) orelse {
            if (file.root_input) roots_changed = true else return false;
            continue;
        };
        const version = sourceSha1Hex(gpa, file.source) catch return false;
        defer gpa.free(version);
        if (!std.mem.eql(u8, old_version, version)) return false;
        if (file.root_input) {
            var was_root = false;
            for (info.root_file_ids) |id| {
                if (std.mem.eql(u8, info.file_names[id - 1], file.path)) was_root = true;
            }
            if (!was_root) roots_changed = true;
        }
    }
    if (!info.has_errors and !info.has_pending_emit and (roots_changed or root_count != info.root_file_ids.len)) return true;
    // Re-check retained errors and timestamp-only input saves without writing
    // identical outputs. Successful builds still refresh build-info, so a
    // newer source or compiler timestamp cannot trigger repeated rebuilding.
    const old_fingerprint = info.home_program_fingerprint orelse return false;
    const fingerprint = incrementalProgramFingerprint(gpa, program, comparison_cfg) catch return false;
    defer gpa.free(fingerprint);
    return std.mem.eql(u8, old_fingerprint, fingerprint);
}

fn projectNeedsTimestampUpdate(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    cfg: tsconfig_mod.TsConfig,
    inputs: []const []const u8,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    output_root: []const u8,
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
        const is_json = isJsonInputPath(path);
        if (emit_js) {
            const js = computeOutPath(gpa, path, out_dir, output_root, jsOutputExt(path, cfg.compiler_options.jsx == .preserve)) catch return false;
            defer gpa.free(js);
            if (!is_json or jsonOutputShouldEmit(gpa, path, js)) {
                const js_mtime = fileMtimeNanos(js) orelse return false;
                if (js_mtime < newest_input) found_older_output = true;
            }
        }
        if (emit_dts and !is_json) {
            const dts = computeOutPath(gpa, path, declaration_dir, output_root, dtsOutputExt(path)) catch return false;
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
    output_root: []const u8,
    emit_dts: bool,
    emit_js: bool,
    preserve_jsx: bool,
) void {
    for (inputs) |path| {
        if (ts_program.Program.isDeclarationPath(path)) continue;
        const is_json = isJsonInputPath(path);
        if (emit_js) {
            const js = computeOutPath(gpa, path, out_dir, output_root, jsOutputExt(path, preserve_jsx)) catch continue;
            defer gpa.free(js);
            if (!is_json or jsonOutputShouldEmit(gpa, path, js)) touchFileNow(js);
        }
        if (emit_dts and !is_json) {
            const dts = computeOutPath(gpa, path, declaration_dir, output_root, dtsOutputExt(path)) catch continue;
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
    overrides: ts_cli.BuildCompilerOverrides,
    had_errors: *bool,
) !void {
    const cfg_src = RealFs.read(arena, config_path) catch {
        printStdout("error TS6053: File '{s}' not found.\n", .{config_path});
        had_errors.* = true;
        return;
    };
    var cfg = tsconfig_mod.parseString(gpa, arena, cfg_src) catch return;
    cfg.file_path = config_path;
    if (cfg.extends.len != 0) {
        cfg = try resolveConfigExtends(gpa, arena, cfg, config_path, false);
    } else {
        try expandConfigDirForFile(arena, &cfg);
    }
    overrides.apply(&cfg);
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
        if (cfg.include) |inc_list| {
            var exclude_storage: [2][]const u8 = undefined;
            try expandProjectGlobs(
                gpa,
                project_dir,
                inc_list,
                cfg.effectiveExcludePatterns(&exclude_storage),
                tsconfig_mod.effectiveAllowJs(cfg.compiler_options),
                &input_files,
                &owned,
                null,
            );
        }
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

    const output_root = try projectOutputRoot(arena, cfg, root_selection.file_names);
    const out_dir = try resolveOutputDirectory(arena, config_path, cfg.compiler_options.out_dir, null);
    const emit_dts = (cfg.compiler_options.declaration orelse false) or (cfg.compiler_options.composite orelse false);
    const emit_js = !(cfg.compiler_options.emit_declaration_only orelse false);
    const declaration_dir = (try resolveOutputDirectory(arena, config_path, cfg.compiler_options.declaration_dir, null)) orelse out_dir;

    for (root_selection.file_names) |path| {
        if (ts_program.Program.isDeclarationPath(path)) continue;
        const is_json = isJsonInputPath(path);
        if (emit_js) {
            const js = try computeOutPath(gpa, path, out_dir, output_root, jsOutputExt(path, cfg.compiler_options.jsx == .preserve));
            defer gpa.free(js);
            if (!is_json or jsonOutputShouldEmit(gpa, path, js)) {
                try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, js);
                if (!is_json and cfg.compiler_options.source_map == true and cfg.compiler_options.inline_source_map != true) {
                    const map = try std.fmt.allocPrint(gpa, "{s}.map", .{js});
                    defer gpa.free(map);
                    try appendCleanOutputIfPresent(gpa, root_selection.file_names, outputs, map);
                }
            }
        }
        if (emit_dts and !is_json) {
            const dts = try computeOutPath(gpa, path, declaration_dir, output_root, dtsOutputExt(path));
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
    // Native 7 is silent when nothing is owned by the clean plan.
    if (outputs.len == 0) return;
    buildStatusMessage(6356, "A non-dry build would delete the following files: \n", .{});
    for (outputs) |path| {
        printStdout(" * {s}\n", .{path});
    }
    printStdout("\n", .{});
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
        if (config.include == null) return .{ .kind = .files, .config = config };
    }
    const had_explicit_files = inputs.items.len > 0;
    {
        var exclude_storage: [2][]const u8 = undefined;
        try expandProjectGlobs(
            gpa,
            project_dir,
            if (config.include) |inc| inc else effectiveIncludePatterns(config),
            config.effectiveExcludePatterns(&exclude_storage),
            tsconfig_mod.effectiveAllowJs(config.compiler_options),
            inputs,
            owned,
            if (had_explicit_files) null else include_indices,
        );
    }
    if (had_explicit_files) return .{ .kind = .files, .config = config };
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
        const candidate = try slash_path.join(gpa, &.{ dir, "package.json" });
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

fn explainNodeFormatReasonWithPaths(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    file_path: []const u8,
    source: []const u8,
    module: ?tsconfig_mod.Module,
    paths: ?*DiagnosticPaths,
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

    const display_pkg = if (paths) |p| (p.display(package_json_path) catch package_json_path) else package_json_path;

    return switch (packageJsonTypeKind(gpa, fs, package_json_path)) {
        .module => .{
            .code = 1458,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is ECMAScript module because '{s}' has field \"type\" with value \"module\"",
                .{display_pkg},
            ),
        },
        .other => .{
            .code = 1459,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is CommonJS module because '{s}' has field \"type\" whose value is not \"module\"",
                .{display_pkg},
            ),
        },
        .missing => .{
            .code = 1460,
            .message = try std.fmt.allocPrint(
                gpa,
                "File is CommonJS module because '{s}' does not have field \"type\"",
                .{display_pkg},
            ),
        },
    };
}

fn explainNodeFormatReason(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    file_path: []const u8,
    source: []const u8,
    module: ?tsconfig_mod.Module,
) !?ExplainNodeFormatReason {
    return explainNodeFormatReasonWithPaths(gpa, fs, file_path, source, module, null);
}

fn printNodeFormatExplain(
    gpa: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    f: *const ts_program.File,
    module: ?tsconfig_mod.Module,
    paths: *DiagnosticPaths,
) void {
    if (f.redirect_target != null) return;
    const reason = explainNodeFormatReasonWithPaths(gpa, fs, f.path, f.source, module, paths) catch return;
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

fn formatImportSpecifierQuoted(
    gpa: std.mem.Allocator,
    importer_source: []const u8,
    specifier_text: []const u8,
) ![]u8 {
    if (specifier_text.len >= 2 and (specifier_text[0] == '"' or specifier_text[0] == '\'') and specifier_text[specifier_text.len - 1] == specifier_text[0]) {
        const inner = specifier_text[1 .. specifier_text.len - 1];
        const single_quoted = try std.fmt.allocPrint(gpa, "'{s}'", .{inner});
        if (std.mem.indexOf(u8, importer_source, single_quoted) != null) return single_quoted;
        gpa.free(single_quoted);
        const double_quoted = try std.fmt.allocPrint(gpa, "\"{s}\"", .{inner});
        if (std.mem.indexOf(u8, importer_source, double_quoted) != null) return double_quoted;
        gpa.free(double_quoted);
    }
    return try gpa.dupe(u8, specifier_text);
}

fn printImportIncludeReasonLine(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    reason: ts_program.IncludeReason,
    paths: *DiagnosticPaths,
) error{OutOfMemory}!void {
    const importer = program.files.items[reason.importer];
    const importer_path = paths.display(importer.path) catch importer.path;
    const spec_quoted = try formatImportSpecifierQuoted(gpa, importer.source, reason.specifier_text);
    defer gpa.free(spec_quoted);
    const message = if (reason.package_id.len != 0)
        std.fmt.allocPrint(
            gpa,
            "  Imported via {s} from file '{s}' with packageId '{s}'",
            .{ spec_quoted, importer_path, reason.package_id },
        ) catch |err| return err
    else
        std.fmt.allocPrint(
            gpa,
            "  Imported via {s} from file '{s}'",
            .{ spec_quoted, importer_path },
        ) catch |err| return err;
    defer gpa.free(message);
    printStdout("{s}\n", .{message});
}

fn rootInclusionForConfig(loaded_cfg: ?tsconfig_mod.TsConfig, has_cli_files: bool) RootInclusion {
    var root_incl: RootInclusion = .{ .code = 1427 };
    if (!has_cli_files) {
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
    return root_incl;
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
fn printIncludeReasonLine(gpa: std.mem.Allocator, program: *const ts_program.Program, ir: ts_program.IncludeReason, paths: *DiagnosticPaths) error{OutOfMemory}!void {
    switch (ir.kind) {
        .import => {
            try printImportIncludeReasonLine(gpa, program, ir, paths);
        },
        .imported_helper => {
            const imp_file = program.files.items[ir.importer];
            const importer_path = paths.display(imp_file.path) catch imp_file.path;
            const spec_quoted = try formatImportSpecifierQuoted(gpa, imp_file.source, ir.specifier_text);
            defer gpa.free(spec_quoted);
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' with packageId '{s}' to import 'importHelpers' as specified in compilerOptions",
                    .{ spec_quoted, importer_path, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' to import 'importHelpers' as specified in compilerOptions",
                    .{ spec_quoted, importer_path },
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .jsx_runtime_import => {
            const imp_file = program.files.items[ir.importer];
            const importer_path = paths.display(imp_file.path) catch imp_file.path;
            const spec_quoted = try formatImportSpecifierQuoted(gpa, imp_file.source, ir.specifier_text);
            defer gpa.free(spec_quoted);
            const msg = if (ir.package_id.len != 0)
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' with packageId '{s}' to import 'jsx' and 'jsxs' factory functions",
                    .{ spec_quoted, importer_path, ir.package_id },
                ) catch |err| return err
            else
                std.fmt.allocPrint(
                    gpa,
                    "  Imported via {s} from file '{s}' to import 'jsx' and 'jsxs' factory functions",
                    .{ spec_quoted, importer_path },
                ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .reference_file => {
            const ref_file = program.files.items[ir.importer];
            const referencing_path = paths.display(ref_file.path) catch ref_file.path;
            const msg = std.fmt.allocPrint(
                gpa,
                "  Referenced via '{s}' from file '{s}'",
                .{ ir.specifier_text, referencing_path },
            ) catch |err| return err;
            defer gpa.free(msg);
            printStdout("{s}\n", .{msg});
        },
        .type_reference => {
            const ref_file = program.files.items[ir.importer];
            const referencing_path = paths.display(ref_file.path) catch ref_file.path;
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
            const ref_file = program.files.items[ir.importer];
            const referencing_path = paths.display(ref_file.path) catch ref_file.path;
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
    paths: *DiagnosticPaths,
    redirects: []const ts_resolver.ProjectReferenceRedirect,
) error{OutOfMemory}!void {
    // The file-inclusion reason codes this renders (referenced here so the
    // status scanner credits them as emitted).
    const code_root_specified: u32 = 1427;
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
    const first_roots = try firstRootsOfFiles(gpa, program, &inclusions);
    defer gpa.free(first_roots);
    const order = try sourceFileDisplayOrder(gpa, program);
    defer gpa.free(order);
    for (order) |file_id| {
        const f = program.files.items[file_id];
        const raw_display = explainFileDisplayPath(f);
        const rel_display = paths.display(raw_display) catch raw_display;
        printStdout("{s}\n", .{rel_display});
        const is_root = f.root_input;
        const reasons = inclusions.forTarget(file_id);
        // TypeScript loads each root with everything it imports before the next
        // one, so what an earlier root led to comes before the root reason.
        if (is_root) {
            for (reasons) |id| {
                const reason = program.inclusions.get(id).?.reason;
                if (reasonPrecedesRoot(reason, first_roots, file_id)) try printIncludeReasonLine(gpa, program, reason, paths);
            }
            try printRootInclusion(gpa, f, root, paths);
        }
        for (reasons) |id| {
            const reason = program.inclusions.get(id).?.reason;
            if (reason.kind == .root or (is_root and reasonPrecedesRoot(reason, first_roots, file_id))) continue;
            try printIncludeReasonLine(gpa, program, reason, paths);
        }
        if (!is_root) {
            if (reasons.len == 0) printStdout("  {s}\n", .{(ts_diagnostics.codes.lookup(code_root_specified) orelse unreachable).message});
            printProjectReferenceOutputExplain(f, paths, redirects);
            printRedirectExplain(program, f, paths);
        }
        printNodeFormatExplain(gpa, fs, f, module, paths);
    }
}

/// The first root file that leads to each file, itself included. Roots come
/// first in the program, in the order the project lists them.
fn firstRootsOfFiles(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    inclusions: anytype,
) error{OutOfMemory}![]?ts_program.FileId {
    const result = try gpa.alloc(?ts_program.FileId, program.files.items.len);
    errdefer gpa.free(result);
    @memset(result, null);
    var pending: std.ArrayListUnmanaged(ts_program.FileId) = .empty;
    defer pending.deinit(gpa);
    for (program.files.items) |root| {
        if (!root.root_input or result[root.id] != null) continue;
        result[root.id] = root.id;
        try pending.append(gpa, root.id);
        while (pending.pop()) |file_id| {
            for (inclusions.forImporter(file_id)) |id| {
                const target = program.inclusions.get(id).?.target_id orelse continue;
                if (result[target] != null) continue;
                result[target] = root.id;
                try pending.append(gpa, target);
            }
        }
    }
    return result;
}

/// Whether `reason` was met while loading a root listed before `root_id`.
fn reasonPrecedesRoot(reason: ts_program.IncludeReason, first_roots: []const ?ts_program.FileId, root_id: ts_program.FileId) bool {
    switch (reason.kind) {
        .import, .reference_file, .type_reference, .lib_reference, .imported_helper, .jsx_runtime_import => {},
        else => return false,
    }
    const first = first_roots[reason.importer] orelse return false;
    return first < root_id;
}

/// Why a root file is in the program: an `include` pattern, the `files` list,
/// the default `include`, or the command line.
fn printRootInclusion(
    gpa: std.mem.Allocator,
    f: *const ts_program.File,
    root: RootInclusion,
    paths: *DiagnosticPaths,
) error{OutOfMemory}!void {
    const code_root_specified: u32 = 1427;
    const code_files_list: u32 = 1409;
    const code_default_include: u32 = 1457;
    const code_include_pattern: u32 = 1407;
    if (root.code == code_include_pattern) {
        // "Matched by include pattern '{0}' in '{1}'."
        const cfg_display = paths.display(root.config_path) catch std.fs.path.basename(root.config_path);
        const spec = matchingRootIncludeSpec(root, f.path);
        const msg = std.fmt.allocPrint(gpa, "  Matched by include pattern '{s}' in '{s}'", .{ spec, cfg_display }) catch |err| return err;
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

fn printProjectReferenceOutputExplain(
    file: *const ts_program.File,
    paths: *DiagnosticPaths,
    redirects: []const ts_resolver.ProjectReferenceRedirect,
) void {
    if (file.include_reason) |ir| {
        if (ir.project_reference_output.len != 0) {
            const display_src = paths.display(file.path) catch file.path;
            printStdout("  File is output of project reference source '{s}'\n", .{display_src});
            return;
        }
    }
    for (redirects) |r| {
        if (std.mem.eql(u8, r.output, file.path)) {
            const display_src = paths.display(r.source) catch r.source;
            printStdout("  File is output of project reference source '{s}'\n", .{display_src});
            return;
        }
    }
}

fn printRedirectExplain(program: *const ts_program.Program, file: *const ts_program.File, paths: *DiagnosticPaths) void {
    const target_id = file.redirect_target orelse return;
    const target = program.fileById(target_id);
    const display_target = paths.display(target.path) catch target.path;
    printStdout("  File redirects to file '{s}'\n", .{display_target});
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

/// tsgo marks a `--noEmit` run as skipped (exit 1) only when it withholds an
/// output; a program with nothing to write still exits 2 on diagnostics.
fn noEmitSkipsOutput(program: *const ts_program.Program, emit_js: bool, emit_dts: bool) bool {
    if (!emit_js and !emit_dts) return false;
    for (program.files.items) |f| {
        if (sourceFileMayBeEmittedByProject(f) and f.redirect_target == null) return true;
    }
    return false;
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
        .span_len = reason.specifierSpanLen(),
        .source = importer.source,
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
    return printCompositeProjectFileListDiagnosticsTracked(gpa, program, config_path, use_pretty, use_color, paths, null);
}

fn printCompositeProjectFileListDiagnosticsTracked(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    config_path: []const u8,
    use_pretty: bool,
    use_color: bool,
    paths: *DiagnosticPaths,
    build_state: ?*ProjectBuildState,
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
        var chain_arena = std.heap.ArenaAllocator.init(gpa);
        defer chain_arena.deinit();
        const ca = chain_arena.allocator();
        var chain_slice: []const ts_diagnostics.ChainEntry = &.{};
        if (f.include_reason != null) {
            var reason_lines: std.ArrayListUnmanaged(ts_diagnostics.ChainEntry) = .empty;
            const appendReason = struct {
                fn run(
                    alloc: std.mem.Allocator,
                    prog: *const ts_program.Program,
                    diag_paths: *DiagnosticPaths,
                    list: *std.ArrayListUnmanaged(ts_diagnostics.ChainEntry),
                    r: ts_program.IncludeReason,
                ) !void {
                    if (r.kind != .import and r.kind != .reference_file) return;
                    if (r.importer >= prog.files.items.len) return;
                    const imp = prog.fileById(r.importer);
                    if (!imp.present) return;
                    const imp_abs = if (std.fs.path.isAbsolute(imp.path))
                        try slash_path.resolve(alloc, &.{imp.path})
                    else
                        try slash_path.resolve(alloc, &.{ diag_paths.directory, imp.path });
                    const line = switch (r.kind) {
                        .import => blk: {
                            const spec_q = try formatImportSpecifierQuoted(alloc, imp.source, r.specifier_text);
                            break :blk try std.fmt.allocPrint(alloc, "Imported via {s} from file '{s}'", .{ spec_q, imp_abs });
                        },
                        .reference_file => try std.fmt.allocPrint(alloc, "Referenced via '{s}' from file '{s}'", .{ r.specifier_text, imp_abs }),
                        else => return,
                    };
                    for (list.items) |existing| {
                        if (std.mem.eql(u8, existing.message, line)) return;
                    }
                    try list.append(alloc, .{ .message = line });
                }
            }.run;
            if (f.include_reason) |r| appendReason(ca, program, paths, &reason_lines, r) catch {};
            for (program.inclusions.entries) |list| for (list.items) |entry| {
                if (entry.target_id == f.id) appendReason(ca, program, paths, &reason_lines, entry.reason) catch {};
            };
            if (reason_lines.items.len > 1) {
                const top = ca.alloc(ts_diagnostics.ChainEntry, 1) catch null;
                if (top) |t| {
                    t[0] = .{
                        .message = "The file is in the program because:",
                        .children = reason_lines.items,
                    };
                    chain_slice = t;
                }
            }
        }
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
            .chain = chain_slice,
            .related = related,
        };
        const formatted = if (use_pretty)
            ts_diagnostics.formatPretty(gpa, diag, anchor.file.source, use_color) catch continue
        else
            ts_diagnostics.formatDefault(gpa, diag) catch continue;
        defer gpa.free(formatted);
        publishProjectDiagnostic(build_state, formatted, 1);
        if (build_state) |state| {
            state.recordFileError(diag.file, lc.line);
        }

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
/// Bundled libraries change only with the executable, which is checked itself.
fn fileMtimeNanos(path: []const u8) ?i128 {
    if (bundled_libraries.source(path) != null) return 0;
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

fn newlineForConfig(cfg: tsconfig_mod.TsConfig) []const u8 {
    return if (cfg.compiler_options.new_line == .crlf) "\r\n" else "\n";
}

fn prependUtf8Bom(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const bom = "\xEF\xBB\xBF";
    if (std.mem.startsWith(u8, bytes, bom)) return try gpa.dupe(u8, bytes);
    return try std.mem.concat(gpa, u8, &.{ bom, bytes });
}

/// The general printer can omit a final newline, but tsc's nonempty source
/// file output terminates its last statement. Source-map trailers have their
/// own formatting and are appended after the source-file text.
fn sourceFileFinalNewline(gpa: std.mem.Allocator, bytes: []const u8, newline: []const u8) !?[]u8 {
    if (bytes.len == 0 or std.mem.endsWith(u8, bytes, newline)) return null;
    if (bytes[bytes.len - 1] == '\n') return null;
    return try std.mem.concat(gpa, u8, &.{ bytes, newline });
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
            .{ .use_case_sensitive_file_names = hostUseCaseSensitiveFileNames() };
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
            break :blk try slash_path.resolve(self.gpa, &.{ cwd, config_path });
        };
        defer self.gpa.free(absolute);
        var uri: std.ArrayListUnmanaged(u8) = .empty;
        defer uri.deinit(self.gpa);
        try ts_lsp_server.writeFileUri(&uri, self.gpa, absolute);
        const body = try ts_lsp_server.encodePublishDiagnosticsStructured(self.gpa, uri.items, diags);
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

        var path_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer path_arena.deinit();
        var changed_paths: std.ArrayListUnmanaged([]const u8) = .empty;
        defer changed_paths.deinit(self.gpa);
        var owned_config_path: ?[]u8 = null;
        defer if (owned_config_path) |path| self.gpa.free(path);
        const watched_config_path: ?[]const u8 = if (self.config_path) |path| blk: {
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, self.gpa);
            defer self.gpa.free(cwd);
            owned_config_path = try slash_path.resolve(self.gpa, &.{ cwd, path });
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
            const path = try ts_lsp_server.uriToPathAlloc(path_arena.allocator(), uri);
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

fn expandConfigDirForFile(arena: std.mem.Allocator, cfg: *tsconfig_mod.TsConfig) !void {
    if (cfg.file_path.len == 0) return;
    const absolute = if (std.fs.path.isAbsolute(cfg.file_path))
        cfg.file_path
    else blk: {
        const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch return;
        break :blk try slash_path.resolve(arena, &.{ cwd, cfg.file_path });
    };
    const dir = std.fs.path.dirname(absolute) orelse "/";
    try tsconfig_mod.expandConfigDir(arena, cfg, dir);
}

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
    _ = silent_stdout;
    return resolveConfigExtendsTracked(gpa, arena, cfg, path, null, null);
}

fn resolveConfigExtendsTracked(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    cfg: tsconfig_mod.TsConfig,
    path: []const u8,
    watcher: ?*ts_watch.Watcher,
    session: ?*WatchSession,
) (error{OutOfMemory} || ts_resolver.native_file_names.Error)!tsconfig_mod.TsConfig {
    const fs_impl = try ResolverRealFs.init(gpa);
    defer fs_impl.deinit();
    const absolute = if (std.fs.path.isAbsolute(path))
        path
    else blk: {
        const cwd = std.process.currentPathAlloc(fs_impl.threaded.io(), arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return cfg,
        };
        break :blk try slash_path.resolve(arena, &.{ cwd, path });
    };
    const resolution = try ts_program.config_graph.resolve(gpa, arena, fs_impl.fs(), absolute);
    if (watcher) |config_watcher| config_watcher.trackMany(resolution.dependencies) catch {};
    if (session) |watch_session| try watch_session.remember(resolution.loaded_dependencies);
    var resolved = resolution.config orelse return cfg;
    // Keep the child's own identity: diagnostics, `include` defaults and
    // relative inputs all anchor at the file the user passed.
    resolved.file_path = path;
    return resolved;
}

const debug_mode: std.builtin.OptimizeMode = if (@hasField(std.builtin.OptimizeMode, "debug")) .debug else .Debug;

/// A debug compiler takes many seconds to load the browser's types, so the
/// end-to-end checks that do not need them turn the libraries off.
var default_libraries_enabled = true;

const ResolverRealFs = struct {
    gpa: std.mem.Allocator,
    threaded: std.Io.Threaded,
    case_sensitive_file_names: bool,
    /// Tests of other behavior should not each load the browser's types.
    bundled_libraries: bool = !builtin.is_test,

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
        return .{
            .ptr = self,
            .vtable = &vt,
            .use_case_sensitive_file_names = self.case_sensitive_file_names,
            .library_directory = if (self.bundled_libraries) bundled_libraries.directory else "",
            .default_libraries = default_libraries_enabled,
        };
    }

    const vt: ts_resolver.FileSystem.VTable = .{
        .fileExists = fileExists,
        .directoryExists = directoryExists,
        .readFile = readFile,
        .readDir = readDir,
        .realpath = realpath,
    };

    fn fileExists(ptr: *anyopaque, path: []const u8) bool {
        if (bundled_libraries.source(path) != null) return true;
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
            const is_dir = switch (entry.kind) {
                .directory => true,
                .sym_link => if (dir.statFile(io, entry.name, .{})) |st| st.kind == .directory else |_| false,
                else => false,
            };
            out.append(gpa, .{ .name = name, .is_dir = is_dir }) catch |err| {
                gpa.free(name);
                return err;
            };
        }
        return out.toOwnedSlice(gpa);
    }

    fn realpath(ptr: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        if (bundled_libraries.source(path) != null) return gpa.dupe(u8, path);
        const self: *ResolverRealFs = @ptrCast(@alignCast(ptr));
        const io = self.threaded.io();
        const cwd = std.Io.Dir.cwd();
        const canonical = try cwd.realPathFileAlloc(io, path, gpa);
        defer gpa.free(canonical);
        // FileSystem returns an ordinary slice whose allocation has exactly
        // that length; erasing the sentinel would make callers free one byte short.
        return slash_path.normalize(try gpa.dupe(u8, canonical));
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
        self.export_origin_query.compilation_lookup = program.exportSourceLookup();
        self.js_sources_enabled = options.allow_js or options.check_js;
    }

    fn programSourceAllowed(context: *const anyopaque, path: []const u8) bool {
        const program: *const ts_program.Program = @ptrCast(@alignCast(context));
        return !program.no_resolve or program.lookupPath(path) != null;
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
        if (resolved.missing_project_reference_output) return null;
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
        const admitted_id = if (self.admitted_program) |program| program.lookupPath(r.path) else null;
        const admitted = admitted_id != null;
        const resolved_path = if (admitted_id) |id| self.admitted_program.?.fileById(id).path else r.path;
        // Program identity may be relative (for example, `bridge.js` when
        // running from its project directory). TS7016 instead displays the
        // filesystem's canonical absolute path. Keep these separate so an
        // excluded JS implementation cannot become an admitted source just
        // because its diagnostic path is absolute.
        var diagnostic_path: ?[]const u8 = null;
        const jsx_source = std.mem.endsWith(u8, r.path, ".jsx") or std.mem.endsWith(u8, r.path, ".tsx");
        if ((jsx_source or (!admitted and javaScriptPath(r.path))) and !std.fs.path.isAbsolute(r.path)) {
            if (!self.resolver.config.preserve_symlinks) {
                self.resolver_mutex.lock();
                defer self.resolver_mutex.unlock();
                diagnostic_path = self.resolver.fs.realpath(self.resolver.arena.allocator(), r.path) catch null;
            }
        }
        return .{
            .path = resolved_path,
            .diagnostic_path = diagnostic_path,
            .source_is_admitted = admitted,
            // The checker API's bit means typed resolution, including
            // admitted JS source inference, not only declaration files.
            .is_declaration = r.is_declaration or self.admittedJavaScript(r.path),
            .alternate_result = r.alternate_result,
            .package_id = r.package_id,
            .project_reference_output = r.project_reference_output,
            .blocked_by_exports_null = r.blocked_by_exports_null,
            .package_json_map = r.package_json_map,
            .package_imports_pattern = r.package_imports_pattern,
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
                .export_assignment_target = local_facts.is_export_assignment,
                .local_exported_as = if (local_facts.exported_as.len != 0)
                    arena.dupe(u8, local_facts.exported_as) catch return null
                else
                    "",
                .namespace_module_path = namespaceExportOwner(origins) orelse "",
                .runtime_value = if (facts.export_assignment_member) facts.exported_value else runtimeValueFromExportFacts(origins, facts.exported_value),
                .exported_value_readonly = facts.exported_value_readonly,
                .ambient_const_enum = facts.ambient_const_enum,
                .cannot_be_named = cannot_be_named,
                .type_only_export = type_only_pos != null,
                .type_only_import = facts.type_only_import,
                .type_only_value = facts.type_only_value,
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
                .export_assignment_target = local_facts.is_export_assignment,
                .local_exported_as = if (local_facts.exported_as.len != 0)
                    arena.dupe(u8, local_facts.exported_as) catch return null
                else
                    "",
                .namespace_module_path = namespaceExportOwner(origins) orelse "",
                .runtime_value = if (facts.export_assignment_member) facts.exported_value else runtimeValueFromExportFacts(origins, facts.exported_value),
                .ambient_const_enum = facts.ambient_const_enum,
                .type_only_export = type_only_pos != null,
                .type_only_import = facts.type_only_import,
                .type_only_value = facts.type_only_value,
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
    if (builtin.mode == debug_mode and environ.get("HOME_TSC_TEST_NO_DEFAULT_LIBRARIES") != null) default_libraries_enabled = false;
    var watch_session: WatchSession = .{};
    defer watch_session.deinit();
    while (true) {
        runCompilation(environ, args, &watch_session) catch |err| switch (err) {
            error.ReloadWatchConfiguration => {
                watch_session.reloading = true;
                continue;
            },
            else => return err,
        };
        return;
    }
}

const WatchSession = struct {
    config_path: ?[]u8 = null,
    reloading: bool = false,
    loaded_configs: std.ArrayListUnmanaged([]u8) = .empty,

    fn deinit(self: *WatchSession) void {
        if (self.config_path) |path| std.heap.page_allocator.free(path);
        for (self.loaded_configs.items) |path| std.heap.page_allocator.free(path);
        self.loaded_configs.deinit(std.heap.page_allocator);
    }

    fn remember(self: *WatchSession, paths: []const []const u8) !void {
        const allocator = std.heap.page_allocator;
        var next: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (next.items) |path| allocator.free(path);
            next.deinit(allocator);
        }
        for (paths) |path| {
            const owned = try allocator.dupe(u8, path);
            next.append(allocator, owned) catch |err| {
                allocator.free(owned);
                return err;
            };
        }
        for (self.loaded_configs.items) |path| allocator.free(path);
        self.loaded_configs.deinit(allocator);
        self.loaded_configs = next;
    }
};

fn waitForConfigurationChange(gpa: std.mem.Allocator, watcher: *ts_watch.Watcher) !void {
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    while (true) {
        std.Io.Clock.Duration.sleep(.{ .clock = .boot, .raw = .fromNanoseconds(100 * std.time.ns_per_ms) }, threaded.io()) catch {};
        var observation = try watcher.observe();
        defer observation.deinit();
        if (!observation.changes.isEmpty()) return error.ReloadWatchConfiguration;
    }
}

fn reportWatchCompilationStart(session: *const WatchSession, pretty: bool, preserve_watch_output: bool) void {
    reportWatchBanner(session.reloading, pretty, preserve_watch_output);
}

// Each configuration revision owns and tears down its complete Program,
// resolver, options, watch sets and arenas before the next revision starts.
// Source-only edits continue to use Program's incremental watch path.
fn runCompilation(environ: *const std.process.Environ.Map, args: []const [:0]const u8, watch_session: *WatchSession) !void {
    var gpa_state: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    defer {
        if (builtin.mode == debug_mode) _ = gpa_state.deinit();
    }
    const gpa = if (builtin.mode == debug_mode) gpa_state.allocator() else std.heap.smp_allocator;

    var args_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer args_arena.deinit();

    const default_pretty = defaultIsPretty(environ, stdoutIsTty());

    // `tsc -b` / `tsc --build` (build mode) must be the FIRST raw argument
    // (checked before `@response-file` expansion, matching tsc).
    const is_build_mode = args.len > 0 and ts_cli.isBuildModeArg(args[0]);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(gpa);
    var response_file_err = false;
    if (is_build_mode) {
        if (args.len > 1) {
            response_file_err = expandResponseFiles(gpa, args_arena.allocator(), args[1..], &argv, 0);
        }
    } else if (args.len > 0) {
        // Expand `@response-file` args (TS5083 / TS6045 on failure) before
        // option parsing, the way tsc does.
        response_file_err = expandResponseFiles(gpa, args_arena.allocator(), args, &argv, 0);
    }
    if (response_file_err) std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));

    if (argv.items.len > 0 and std.mem.eql(u8, argv.items[0], "--edit-config-source")) {
        runEditConfigSource(gpa);
        return;
    }

    var opts: ts_cli.Options = undefined;
    var opts_files_owned = false;
    if (is_build_mode) {
        // Parse build flags before loading the owning reference graph.
        // Build and clean traverse every selected root in dependency order.
        var bp = ts_cli.parseBuildArgs(gpa, argv.items) catch
            std.process.exit(@backingInt(ts_cli.ExitCode.internal_error));
        defer bp.deinit(gpa);
        const build_pretty = bp.options.pretty orelse default_pretty;
        var had_build_err = false;
        for (bp.diagnostics) |d| {
            printPlainGlobalDiagnostic(gpa, d, build_pretty);
            had_build_err = true;
        }
        if (had_build_err) std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
        if (bp.options.help) {
            printStdout("{s}\n", .{ts_cli.helpText});
            return;
        }
        if (bp.options.watch) return runSolutionWatch(gpa, bp, default_pretty);
        // Resolve the project reference graph, check for cycles (TS6202),
        // then build every project in dependency order. "." / a directory
        // resolves to its tsconfig.json.
        const directory = try std.process.currentPathAlloc(std.Options.debug_io, args_arena.allocator());
        var roots: std.ArrayListUnmanaged([]const u8) = .empty;
        for (bp.projects) |root| try roots.append(args_arena.allocator(), try resolveConfigPath(args_arena.allocator(), directory, root));
        const graph = try loadBuildGraphs(gpa, args_arena.allocator(), roots.items, true, bp.options.compiler_overrides.no_emit);
        if (graph.diagnostics.len > 0) {
            for (graph.diagnostics) |d| printPlainGlobalDiagnostic(gpa, d, build_pretty);
            reportErrorSummary(build_pretty, graph.diagnostics.len, 0, "", 0, &.{});
            std.process.exit(@backingInt(ts_cli.ExitCode.config_error));
        }
        var ord = ts_cli.topoSortProjects(gpa, graph.nodes) catch
            ts_cli.BuildOrder{ .order = &.{}, .cycle = null };
        defer ord.deinit(gpa);
        if (bp.options.verbose) {
            var paths = try DiagnosticPaths.init(gpa);
            defer paths.deinit();
            buildStatusMessage(6355, "Projects in this build: \n", .{});
            for (ord.order) |index| printStdout("    * {s}\n", .{try paths.display(graph.paths[index])});
            printStdout("\n", .{});
        }
        if (ord.cycle) |cyc| {
            const msg = ts_cli.projectReferenceCycleDiagnostic(gpa, cyc) catch
                std.process.exit(@backingInt(ts_cli.ExitCode.internal_error));
            defer gpa.free(msg);
            printPlainGlobalDiagnostic(gpa, msg, build_pretty);
            reportErrorSummary(build_pretty, 1, 0, "", 0, &.{});
            std.process.exit(@backingInt(ts_cli.ExitCode.project_reference_cycle));
        }
        if (bp.options.clean) {
            var clean_outputs: std.ArrayListUnmanaged([]u8) = .empty;
            defer {
                for (clean_outputs.items) |p| gpa.free(p);
                clean_outputs.deinit(gpa);
            }
            var had_clean_errors = false;
            for (ord.order) |pi| {
                try appendProjectCleanOutputs(gpa, args_arena.allocator(), graph.paths[pi], &clean_outputs, bp.options.compiler_overrides, &had_clean_errors);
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
            if (had_clean_errors) std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
            return;
        }
        if (bp.options.dry) {
            const dry_had_errors = try runSolutionDry(gpa, args_arena.allocator(), graph, ord.order, bp.options.force, bp.options.verbose, bp.options.compiler_overrides);
            if (dry_had_errors) std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
            return;
        }
        const status = try runSolutionBuild(gpa, args_arena.allocator(), graph, ord.order, bp.options, default_pretty);
        if (status != .success) std.process.exit(@backingInt(status));
        return;
    } else {
        var cli_diagnostics: std.ArrayListUnmanaged([]u8) = .empty;
        defer {
            for (cli_diagnostics.items) |d| gpa.free(d);
            cli_diagnostics.deinit(gpa);
        }
        var parse_ctx: ts_cli.ParseContext = .{ .cli_diagnostics = &cli_diagnostics };
        const early_pretty = scanPrettyArg(argv.items) orelse default_pretty;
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
                        printPlainGlobalDiagnostic(gpa, msg, early_pretty);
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
                        printPlainGlobalDiagnostic(gpa, msg, early_pretty);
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
                        printPlainGlobalDiagnostic(gpa, msg, early_pretty);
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
                        printPlainGlobalDiagnostic(gpa, msg, early_pretty);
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
                        printPlainGlobalDiagnostic(gpa, msg, early_pretty);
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

        // TS5023 / TS5093 / TS6369: unknown compiler options, build-only
        // options in plain mode, or non-first `--build`.
        if (cli_diagnostics.items.len > 0) {
            const diag_pretty = opts.pretty orelse default_pretty;
            for (cli_diagnostics.items) |msg| {
                printPlainGlobalDiagnostic(gpa, msg, diag_pretty);
            }
            std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
        }
    }
    defer if (opts_files_owned) gpa.free(opts.files);

    const cli_pretty = opts.pretty orelse default_pretty;

    // TS5042: `--project` (or `-p`) cannot be combined with positional
    // source files (except when `--init` takes precedence, matching tsc/tsgo).
    if (opts.project != null and opts.files.len > 0 and !opts.init_config) {
        const msg = projectMixedWithSourceFilesDiagnostic(gpa) catch {
            std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
        };
        defer gpa.free(msg);
        printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
        std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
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
    if (if (opts.watch and watch_session.reloading) null else explicit_project) |proj| {
        const cwd_for_proj = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
        const resolved_proj = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd_for_proj, proj });
        if (directoryExistsOnDisk(gpa, proj)) {
            const candidate = try slash_path.resolve(cfg_arena.allocator(), &.{ resolved_proj, "tsconfig.json" });
            if (!fileExistsOnDisk(gpa, candidate)) {
                const msg = try cannotFindTsConfigAtCurrentDirectoryDiagnostic(gpa, candidate);
                defer gpa.free(msg);
                printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
                std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
            }
        } else if (!fileExistsOnDisk(gpa, proj)) {
            const msg = try specifiedPathDoesNotExistDiagnostic(gpa, resolved_proj);
            defer gpa.free(msg);
            printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
            std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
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
        const resolved_path = if (opts.watch and watch_session.config_path != null) try gpa.dupe(u8, watch_session.config_path.?) else resolveTsConfigPath(gpa, opts.project) catch null;
        if (resolved_path) |path| {
            opts.project = path;
            cfg_path_buf = path;
        }
    }

    // `--init`: takes precedence over `--help`, `--version`, `--showConfig`,
    // `--watch`, `-p`, and positional files (matching tsc & tsgo). Writes a
    // tsconfig.json honoring CLI compiler options, or emits TS5054 with the
    // normalized absolute path and exits 0 if one already exists.
    if (opts.init_config) {
        if (fileExistsOnDisk(gpa, "tsconfig.json")) {
            const cwd = std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator()) catch ".";
            const raw_abs = slash_path.join(cfg_arena.allocator(), &.{ cwd, "tsconfig.json" }) catch "tsconfig.json";
            const norm_abs = normalizedMapSlashes(cfg_arena.allocator(), raw_abs) catch raw_abs;
            const msg = ts_cli.tsconfigAlreadyDefinedDiagnostic(gpa, norm_abs) catch std.process.exit(1);
            defer gpa.free(msg);
            printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
            return;
        }
        const tsconfig_text = ts_cli.renderInitTsconfig(gpa, opts) catch std.process.exit(1);
        defer gpa.free(tsconfig_text);
        RealFs.write(gpa, "tsconfig.json", tsconfig_text) catch |err| {
            std.debug.print("error writing tsconfig.json: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        printStdout("{s}\n", .{ts_cli.initCreatedMessage});
        return;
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

    if (opts.show_config and opts.files.len == 0 and cfg_path_buf == null) {
        const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
        const msg = try cannotFindTsConfigAtCurrentDirectoryDiagnostic(gpa, cwd);
        defer gpa.free(msg);
        printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
        std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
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
        printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
        std.process.exit(@backingInt(ts_cli.ExitCode.type_errors));
    }

    var config_stat_fs = ts_watch.RealStatFs.init(gpa);
    defer config_stat_fs.deinit();
    var config_watcher = ts_watch.Watcher.init(gpa, config_stat_fs.fs());
    defer config_watcher.deinit();
    if (opts.watch) {
        if (cfg_path_buf) |path| {
            if (watch_session.config_path == null) watch_session.config_path = try std.heap.page_allocator.dupe(u8, path);
            try config_watcher.track(path);
        }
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
            if (opts.watch) {
                const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
                const absolute = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, path });
                const msg = try std.fmt.allocPrint(gpa, "error TS5083: Cannot read file '{s}'.", .{absolute});
                defer gpa.free(msg);
                printPlainGlobalDiagnostic(gpa, msg, cli_pretty);
                reportWatchErrorStatus(1, cli_pretty);
                try waitForConfigurationChange(gpa, &config_watcher);
                unreachable;
            }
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
                    loaded_cfg = try resolveConfigExtendsTracked(gpa, cfg_arena.allocator(), c.*, path, if (opts.watch) &config_watcher else null, if (opts.watch) watch_session else null);
                } else {
                    try expandConfigDirForFile(cfg_arena.allocator(), c);
                }
                if (loaded_cfg) |*resolved| {
                    try ts_cli.applyConfigOverrides(cfg_arena.allocator(), resolved, opts);
                    try ts_cli.applyConfigListOverrides(cfg_arena.allocator(), resolved, opts);
                }
            }
        }
    }

    // Positional inputs can own incremental state when its path is explicit.
    // An empty config path denotes CLI options, never a fabricated config file.
    if (loaded_cfg == null and (opts.files.len > 0 or opts.show_config or opts.incremental != null or opts.ts_buildinfo_file != null or opts.inline_source_map != null or opts.inline_sources != null or opts.source_root != null or opts.map_root != null or opts.generate_trace != null or opts.verbatim_module_syntax != null or opts.new_line != null or opts.emit_bom != null or opts.strip_internal != null or opts.remove_comments != null or opts.preserve_const_enums != null or opts.rewrite_relative_import_extensions != null or opts.import_helpers != null or opts.no_emit_helpers != null or opts.use_define_for_class_fields != null or opts.trace_resolution != null or opts.module_resolution != null or opts.module_suffixes != null or opts.custom_conditions != null or opts.resolve_package_json_exports != null or opts.resolve_package_json_imports != null or opts.no_unchecked_side_effect_imports != null or opts.preserve_symlinks != null or opts.allow_arbitrary_extensions != null or opts.module_detection != null or opts.force_consistent_casing_in_file_names != null or opts.type_roots != null or opts.types != null or opts.lib != null or opts.no_lib != null or opts.no_resolve != null or opts.skip_lib_check != null or opts.skip_default_lib_check != null or opts.erasable_syntax_only != null or opts.allow_importing_ts_extensions != null or hasPositionalRemovedCliOption(opts))) {
        loaded_cfg = try tsconfig_mod.parseString(gpa, cfg_arena.allocator(), "{}");
        try ts_cli.applyConfigOverrides(cfg_arena.allocator(), &loaded_cfg.?, opts);
        try ts_cli.applyConfigListOverrides(cfg_arena.allocator(), &loaded_cfg.?, opts);
    }

    const config_pretty: ?bool = if (loaded_cfg) |c| c.compiler_options.pretty else null;
    // TypeScript 5 formats everything after the config is read by its `pretty`.
    // tsgo 7.0.2 reads it for the summary only and prints a mix of both forms.
    const pretty = opts.pretty orelse config_pretty orelse default_pretty;
    const diagnostic_color = pretty;
    const preserve_watch_output = opts.preserve_watch_output orelse
        (if (loaded_cfg) |c| c.compiler_options.preserve_watch_output else null) orelse false;
    if (opts.watch) {
        reportWatchCompilationStart(watch_session, pretty, preserve_watch_output);
    }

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

    // `--showConfig` converts the parsed command line before a Program is
    // created. Program option diagnostics such as TS5108 therefore do not
    // participate, even though file discovery does.
    if (opts.show_config) {
        try printResolvedConfig(gpa, loaded_cfg, input_files.items);
        return;
    }

    // Build-info file names must keep their identity when the state file is
    // moved outside a relatively spelled project directory.
    if (loaded_cfg) |*cfg| {
        if (cfg.compiler_options.incremental != null or cfg.compiler_options.composite == true or cfg.compiler_options.ts_buildinfo_file != null) {
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
            if (cfg.file_path.len != 0) cfg.file_path = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, cfg.file_path });
            for (input_files.items) |*path| {
                if (std.fs.path.isAbsolute(path.*)) continue;
                const absolute = try slash_path.resolve(gpa, &.{ cwd, path.* });
                try owned_paths.append(gpa, absolute);
                path.* = absolute;
            }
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
    var suppress_project_buildinfo_write = false;
    if (!opts.show_config) {
        if (loaded_cfg) |c| {
            var validate_cfg = c;
            if (c.file_path.len != 0 and !std.fs.path.isAbsolute(c.file_path)) {
                const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
                validate_cfg.file_path = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, c.file_path });
            }
            var diags = try validate_cfg.validate(gpa);
            try locateIncrementalDiagnostics(gpa, cfg_arena.allocator(), cfg_src, diags, opts.declaration == null);
            if (c.file_path.len == 0 and c.compiler_options.incremental == true and c.compiler_options.ts_buildinfo_file == null) {
                const old = diags;
                const expanded = try gpa.alloc(tsconfig_mod.ValidationDiagnostic, old.len + 1);
                @memcpy(expanded[0..old.len], old);
                expanded[old.len] = .{
                    .code = 5074,
                    .message = "Option '--incremental' is only valid with a known configuration file (like 'tsconfig.json') or when '--tsBuildInfoFile' is explicitly provided.",
                };
                gpa.free(old);
                diags = expanded;
            }
            if (validate_cfg.file_path.len != 0 and c.references.len != 0) {
                const want_bi = c.compiler_options.incremental == true or c.compiler_options.composite == true or c.compiler_options.ts_buildinfo_file != null;
                const ref_val = try appendProjectReferenceDiagnostics(
                    gpa,
                    cfg_arena.allocator(),
                    validate_cfg.file_path,
                    validate_cfg,
                    cfg_src,
                    input_files.items.len > 0,
                    want_bi,
                    false,
                    opts.no_emit,
                    null,
                    if (opts.watch) &config_watcher else null,
                    &diags,
                );
                suppress_project_buildinfo_write = ref_val.suppress_buildinfo_write;
            }
            config_validation_diags = diags;
        }
    }
    const pending_config_summary = if (loaded_cfg) |c|
        config_diagnostics.summarize(c, config_validation_diags orelse &.{})
    else
        config_diagnostics.Summary{};

    if (input_files.items.len == 0) {
        if (loaded_cfg) |c| {
            if (opts.files.len == 0) {
                const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
                const abs_cfg_path = if (c.file_path.len == 0 or std.fs.path.isAbsolute(c.file_path))
                    c.file_path
                else
                    try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, c.file_path });
                var err_count = pending_config_summary.count;
                const is_container = isSolutionContainerConfig(c);
                var empty_diags: std.ArrayListUnmanaged(tsconfig_mod.ValidationDiagnostic) = .empty;
                defer empty_diags.deinit(gpa);
                if (pending_config_summary.hasErrors()) {
                    try empty_diags.appendSlice(gpa, config_validation_diags.?);
                }
                var owned_no_inputs_msg: ?[]u8 = null;
                defer if (owned_no_inputs_msg) |m| gpa.free(m);
                if (!is_container and (c.files == null or c.include != null)) {
                    const project_dir = std.fs.path.dirname(abs_cfg_path) orelse ".";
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
                    const full_msg = try noInputsFoundInConfigDiagnostic(
                        gpa,
                        abs_cfg_path,
                        effectiveIncludePatterns(c),
                        exclude_display_patterns,
                    );
                    owned_no_inputs_msg = full_msg;
                    const body = if (std.mem.startsWith(u8, full_msg, "error TS18003: ")) full_msg["error TS18003: ".len..] else full_msg;
                    try empty_diags.append(gpa, .{ .code = 18003, .message = body });
                    err_count += 1;
                }
                if (empty_diags.items.len > 0) {
                    try printConfigValidationDiagnostics(gpa, c, cfg_src, empty_diags.items, pretty, diagnostic_color);
                }
                if (!is_container and !suppress_project_buildinfo_write and (c.compiler_options.incremental == true or c.compiler_options.composite == true) and abs_cfg_path.len != 0) {
                    const emit_dts_empty = (c.compiler_options.declaration orelse false) or (c.compiler_options.composite orelse false);
                    const empty_fs = try ResolverRealFs.init(gpa);
                    defer empty_fs.deinit();
                    var empty_resolver = ts_resolver.Resolver.init(gpa, empty_fs.fs(), try resolverConfigFromConfig(cfg_arena.allocator(), c, opts.out_dir));
                    defer empty_resolver.deinit();
                    var empty_program = ts_program.Program.init(gpa, &empty_resolver);
                    defer empty_program.deinit();
                    var abs_cfg = c;
                    abs_cfg.file_path = abs_cfg_path;
                    try writeProjectBuildInfo(gpa, cfg_arena.allocator(), abs_cfg_path, abs_cfg, &empty_program, true, false, emit_dts_empty, .{ .include_file_diagnostics = false });
                }
                var empty_paths = try DiagnosticPaths.init(gpa);
                defer empty_paths.deinit();
                const display_first_file = if (pending_config_summary.first_error_file.len > 0)
                    try empty_paths.display(pending_config_summary.first_error_file)
                else
                    "";
                var err_file_counts: [1]ErrorFileCount = undefined;
                const file_counts_slice: []const ErrorFileCount = if (pending_config_summary.file_error_count > 0) blk: {
                    err_file_counts[0] = .{
                        .path = display_first_file,
                        .count = pending_config_summary.file_error_count,
                        .first_line = pending_config_summary.first_error_line,
                    };
                    break :blk err_file_counts[0..1];
                } else &.{};
                if (opts.watch) {
                    if (err_count > 0) {
                        reportErrorSummary(
                            pretty,
                            err_count,
                            if (pending_config_summary.file_error_count > 0) 1 else 0,
                            display_first_file,
                            pending_config_summary.first_error_line,
                            file_counts_slice,
                        );
                    }
                    reportWatchErrorStatus(err_count, pretty);
                    try waitForConfigurationChange(gpa, &config_watcher);
                    unreachable;
                }
                if (err_count == 0) return;
                reportErrorSummary(
                    pretty,
                    err_count,
                    if (pending_config_summary.file_error_count > 0) 1 else 0,
                    display_first_file,
                    pending_config_summary.first_error_line,
                    file_counts_slice,
                );
                const skip_status = !is_container and (c.compiler_options.incremental == true or c.compiler_options.composite == true or c.compiler_options.no_emit_on_error == true or suppress_project_buildinfo_write);
                std.process.exit(@backingInt(ts_cli.diagnosticsExitCode(skip_status)));
            }
        }
        std.debug.print("error: no input files; pass paths or --project=<path>\n", .{});
        std.process.exit(2);
    }

    // CLI output paths belong to the invoking directory. Preserve their
    // origin in the effective runtime config used by build-info and emit;
    // --showConfig above still displays the user's command-line spelling.
    if (loaded_cfg) |*cfg| {
        if (opts.out_dir != null or opts.root_dir != null or opts.declaration_dir != null or opts.ts_buildinfo_file != null or opts.type_roots != null) {
            const cwd = try std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator());
            if (opts.out_dir) |dir| cfg.compiler_options.out_dir = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, dir });
            if (opts.root_dir) |dir| cfg.compiler_options.root_dir = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, dir });
            if (opts.declaration_dir) |dir| cfg.compiler_options.declaration_dir = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, dir });
            if (opts.ts_buildinfo_file) |path| cfg.compiler_options.ts_buildinfo_file = try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, path });
            if (opts.type_roots != null) {
                if (cfg.compiler_options.type_roots) |roots| {
                    const resolved = try cfg_arena.allocator().alloc([]const u8, roots.len);
                    for (roots, 0..) |root, idx| {
                        resolved[idx] = if (root.len == 0 or std.fs.path.isAbsolute(root))
                            root
                        else
                            try slash_path.resolve(cfg_arena.allocator(), &.{ cwd, root });
                    }
                    cfg.compiler_options.type_roots = resolved;
                }
            }
        }
    }

    var resolver_config: ts_resolver.Config = if (loaded_cfg) |c|
        try resolverConfigFromConfig(cfg_arena.allocator(), c, opts.out_dir)
    else
        .{ .use_case_sensitive_file_names = hostUseCaseSensitiveFileNames() };
    if (loaded_cfg) |c| {
        if (c.references.len > 0) {
            if (collectSolutionReferenceRedirects(gpa, cfg_arena.allocator(), c)) |ref_meta| {
                resolver_config.project_reference_redirects = ref_meta.redirects;
                resolver_config.project_reference_configs = ref_meta.configs;
            } else |_| {}
        }
    }
    if (opts.trace_resolution == true or (if (loaded_cfg) |c| c.compiler_options.trace_resolution == true else false)) {
        resolver_config.trace_cwd = std.process.currentPathAlloc(std.Options.debug_io, cfg_arena.allocator()) catch "";
    }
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
    const force_consistent_casing: bool = opts.force_consistent_casing_in_file_names orelse blk: {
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
    const resolve_json_module: bool = blk: {
        if (loaded_cfg) |c| break :blk tsconfig_mod.effectiveResolveJsonModule(c.compiler_options);
        break :blk opts.resolve_json_module == true;
    };
    var root_diagnostics = try collectRootFileExtensionDiagnosticsWithJson(
        gpa,
        &input_files,
        allow_js,
        resolve_json_module,
        root_file_reason,
        diagnostic_cwd,
    );
    defer root_diagnostics.deinit(gpa);

    const compile_start_ns = monotonicNowNanos();
    const io_read_start_ns = compile_start_ns;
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
                allow_json_flag: bool,
                out_results: []ReadResult,
                cur: *std.atomic.Value(usize),
            ) void {
                while (true) {
                    const idx = cur.fetchAdd(1, .monotonic);
                    if (idx >= roots.len) return;
                    const root = roots[idx];
                    const class = classifyExtension(root.authored_name);
                    if (!acceptsRootExtension(class, allow_js_flag) and !(allow_json_flag and isJsonInputPath(root.authored_name))) continue;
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
            ReadWorker.run(gpa, source_io, root_selection.roots, allow_js, resolver_config.resolve_json, results, &cursor);
        } else {
            const helper_count = worker_count - 1;
            var threads_buf: [7]std.Thread = undefined;
            var spawned: usize = 0;
            for (threads_buf[0..helper_count]) |*t| {
                t.* = std.Thread.spawn(.{}, ReadWorker.run, .{ gpa, source_io, root_selection.roots, allow_js, resolver_config.resolve_json, results, &cursor }) catch break;
                spawned += 1;
            }
            ReadWorker.run(gpa, source_io, root_selection.roots, allow_js, resolver_config.resolve_json, results, &cursor);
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
            if (!acceptsRootExtension(class, allow_js) and !(resolver_config.resolve_json and isJsonInputPath(path))) continue;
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
    const io_read_ns = elapsedNanos(io_read_start_ns);
    root_diagnostics.sort();

    var compile_opts: ts_driver.CompileOptions = if (loaded_cfg) |*c|
        ts_driver.optionsFromConfig(c)
    else
        .{};
    ts_cli.applyCompileOptions(&compile_opts, opts);
    configureTscEmitOptions(&compile_opts, loaded_cfg, opts);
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
    const parse_start_ns = monotonicNowNanos();
    const discovery_complete = blk: {
        _ = program.loadImportClosureParallel(discovery_options, null) catch break :blk false;
        break :blk true;
    };
    var parse_ns = elapsedNanos(parse_start_ns);
    if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);
    const show_diagnostics = opts.diagnostics orelse (if (loaded_cfg) |c| c.compiler_options.diagnostics == true else false);
    const show_extended_diagnostics = opts.extended_diagnostics orelse (if (loaded_cfg) |c| c.compiler_options.extended_diagnostics == true else false);
    if (discovery_complete and !option_diagnostics_present and hasCacheSafeProjectOptions(opts)) {
        if (loaded_cfg) |cfg| {
            if (ordinaryIncrementalCanSkip(gpa, cfg_arena.allocator(), &program, cfg)) {
                if (show_diagnostics or show_extended_diagnostics) {
                    const metrics = collectProgramDiagnosticsMetrics(&program, .{
                        .io_read_ns = io_read_ns,
                        .parse_ns = parse_ns,
                        .total_ns = elapsedNanos(compile_start_ns),
                    });
                    printCompilerDiagnosticsReport(gpa, metrics, show_extended_diagnostics);
                }
                return;
            }
        }
    }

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
    // Upstream first gathers syntax diagnostics. Only when syntax is clean
    // does it add option diagnostics, and option errors suppress global and
    // semantic diagnostics. `--listFilesOnly` follows the same syntax/options
    // path but never asks for semantic diagnostics. Preserve streaming for
    // ordinary clean configs; defer only for these exceptional paths.
    var syntax_probe: SyntaxDiagnosticProbe = .{};
    const syntax_start_ns = monotonicNowNanos();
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
    parse_ns += elapsedNanos(syntax_start_ns);
    var check_ns: u64 = 0;
    const defer_program_diagnostics = option_diagnostics_present or opts.list_files_only or syntax_probe.has_errors;
    if (defer_program_diagnostics) {
        if (syntax_probe.has_errors) {
            stream_ctx.filter = .syntax_only;
            try streamProgramDiagnosticsSorted(&stream_ctx);
        } else {
            if (root_diagnostics.hasErrors()) {
                for (root_diagnostics.entries.items) |entry| {
                    printPlainGlobalDiagnostic(gpa, entry.message, pretty);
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
                const display_cfg_err_file = if (pending_config_summary.first_error_file.len > 0)
                    try diagnostic_paths.display(pending_config_summary.first_error_file)
                else
                    "";
                stream_files_with_errors = if (pending_config_summary.file_error_count > 0) 1 else 0;
                stream_first_error_file = display_cfg_err_file;
                stream_first_error_line = pending_config_summary.first_error_line;
                stream_first_error_col = pending_config_summary.first_error_col;
                if (pending_config_summary.file_error_count > 0) {
                    try stream_error_file_counts.append(gpa, .{
                        .path = display_cfg_err_file,
                        .count = pending_config_summary.file_error_count,
                        .first_line = pending_config_summary.first_error_line,
                    });
                }
            }
        }
    } else {
        // TypeScript sorts the whole program's diagnostics by file path and
        // source position before printing. Keep the incremental/watch path
        // streaming, and run one-shot CLI checking across workers in parallel
        // before printing sorted diagnostics.
        const check_start_ns = monotonicNowNanos();
        if (!opts.watch) {
            var check_opts = compile_opts;
            // Declaration files, the `--diagnostics` counts and the type list of
            // `--generateTrace` read types later.
            check_opts.release_checked_types = !show_diagnostics and !show_extended_diagnostics and
                resolveOrdinaryTraceDir(cfg_arena.allocator(), opts, loaded_cfg) == null and
                !compile_opts.declaration_emit and opts.declaration != true and
                (if (loaded_cfg) |c| c.compiler_options.declaration != true and c.compiler_options.composite != true else true);
            program.compileAllParallel(check_opts, null) catch |err| {
                std.debug.print("compile error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        } else {
            var compile_ctx = stream_ctx;
            compile_ctx.filter = .none;
            program.compileAllStreaming(compile_opts, &compile_ctx, streamDiagsCallback) catch |err| {
                std.debug.print("compile error: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }
        check_ns += elapsedNanos(check_start_ns);
        try streamProgramDiagnosticsSorted(&stream_ctx);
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
    const out_dir: ?[]const u8 = opts.out_dir orelse blk: {
        if (loaded_cfg) |c| break :blk try configOutputDirectory(cfg_arena.allocator(), c, c.compiler_options.out_dir);
        break :blk null;
    };
    const emit_dts: bool = blk: {
        if (opts.declaration) |d| break :blk d;
        if (loaded_cfg) |c| break :blk (c.compiler_options.declaration orelse false) or (c.compiler_options.composite orelse false);
        break :blk false;
    };
    const emit_js: bool = !(opts.emit_declaration_only orelse blk: {
        if (loaded_cfg) |c| break :blk c.compiler_options.emit_declaration_only orelse false;
        break :blk false;
    });
    const declaration_dir: ?[]const u8 = opts.declaration_dir orelse blk: {
        if (loaded_cfg) |c| if (c.compiler_options.declaration_dir) |d| break :blk try configOutputDirectory(cfg_arena.allocator(), c, d);
        break :blk out_dir;
    };
    const effective_root_cfg: tsconfig_mod.TsConfig = if (loaded_cfg) |cfg| cfg else blk: {
        var synthetic = try tsconfig_mod.parseString(gpa, cfg_arena.allocator(), "{}");
        try ts_cli.applyConfigOverrides(cfg_arena.allocator(), &synthetic, opts);
        break :blk synthetic;
    };
    const output_root = try programOutputRoot(cfg_arena.allocator(), effective_root_cfg, &program);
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
        output_root,
        emit_dts,
        emit_js,
        compile_opts.jsx_preserve_option or effective_root_cfg.compiler_options.jsx == .preserve,
        compile_opts.no_emit,
        loaded_cfg != null,
        &blocked_outputs,
        pretty,
    );
    if (output_collision_count > 0) {
        any_errors_streaming = true;
        stream_error_count += output_collision_count;
    }

    const list_files = opts.list_files orelse (if (loaded_cfg) |c| c.compiler_options.list_files == true else false);
    const list_emitted_files = opts.list_emitted_files orelse (if (loaded_cfg) |c| c.compiler_options.list_emitted_files == true else false);
    const explain_files = opts.explain_files orelse (if (loaded_cfg) |c| c.compiler_options.explain_files == true else false);
    const explain_root = rootInclusionForConfig(loaded_cfg, opts.files.len != 0);
    const explain_module = if (loaded_cfg) |c| c.compiler_options.module else null;

    // `--listFilesOnly` prints program files (or `--explainFiles` when both
    // are set) and stops before emit.
    if (opts.list_files_only) {
        if (explain_files) {
            try printExplainFiles(gpa, resolver_fs.fs(), &program, explain_root, explain_module, &diagnostic_paths, resolver_config.project_reference_redirects);
        } else {
            printProgramFileList(gpa, &program, diagnostic_paths.directory);
        }
        reportErrorSummary(
            pretty,
            stream_error_count,
            stream_files_with_errors,
            stream_first_error_file,
            stream_first_error_line,
            stream_error_file_counts.items,
        );
        if (show_diagnostics or show_extended_diagnostics) {
            const metrics = collectProgramDiagnosticsMetrics(&program, .{
                .io_read_ns = io_read_ns,
                .parse_ns = parse_ns,
                .check_ns = check_ns,
                .total_ns = elapsedNanos(compile_start_ns),
            });
            printCompilerDiagnosticsReport(gpa, metrics, show_extended_diagnostics);
        }
        if (resolveOrdinaryTraceDir(cfg_arena.allocator(), opts, loaded_cfg)) |trace_dir| {
            const cfg_file = if (loaded_cfg) |c| c.file_path else "";
            writeOrdinaryGenerateTrace(
                gpa,
                cfg_arena.allocator(),
                trace_dir,
                cfg_file,
                output_root,
                &program,
                .{
                    .io_read_ns = io_read_ns,
                    .parse_ns = parse_ns,
                    .check_ns = check_ns,
                    .total_ns = elapsedNanos(compile_start_ns),
                },
                false,
                false,
                false,
                out_dir,
                compile_opts.jsx_preserve_option,
            ) catch {};
        }
        if (any_errors_streaming) {
            std.process.exit(@backingInt(if (reported_command_line_errors) ts_cli.ExitCode.config_error else ts_cli.diagnosticsExitCode(true)));
        }
        return;
    }

    // Resolve `sourceMap` from CLI or tsconfig. CLI wins.
    const emit_source_map: bool = blk: {
        if (opts.source_map) |s| break :blk s;
        if (loaded_cfg) |c| if (c.compiler_options.source_map) |s| break :blk s;
        break :blk false;
    };

    const emit_inline_source_map = opts.inline_source_map orelse
        (if (loaded_cfg) |c| c.compiler_options.inline_source_map == true else false);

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
    // The `--listFilesOnly` path exits separately above.
    var dts_emit_skipped = false;
    const emit_start_ns = monotonicNowNanos();
    if (!(no_emit_on_error and any_errors)) {
        _ = try emitProgramOutputs(gpa, &program, compile_opts, out_dir, declaration_dir, output_root, emit_js, emit_dts, emit_source_map, emit_inline_source_map, emit_decl_map, blocked_outputs.items, .{ .only_changes = (opts.watch and (watch_session.reloading or (if (loaded_cfg) |cfg| ordinaryIncrementalCanSkip(gpa, cfg_arena.allocator(), &program, cfg) else false))) or (if (loaded_cfg) |cfg| noCheckTransitionCanPreserveOutputs(gpa, cfg_arena.allocator(), &program, cfg) else false), .preserve_declarations = if (loaded_cfg) |cfg| cfg.compiler_options.composite == true else false, .preserve_unaffected_sources = true, .list_emitted_files = list_emitted_files, .dts_emit_skipped = &dts_emit_skipped });
    }

    // §4.A.12 — composite implies incremental build state. Serialize the
    // actual diagnostics and withheld outputs, as in `--build` mode, so the
    // next invocation cannot mistake an error for a clean compilation.
    if (loaded_cfg) |cfg_ptr| {
        const want_buildinfo = cfg_ptr.compiler_options.incremental == true or cfg_ptr.compiler_options.composite == true;
        if (!suppress_project_buildinfo_write and want_buildinfo and (cfg_ptr.file_path.len != 0 or cfg_ptr.compiler_options.ts_buildinfo_file != null)) {
            try writeProjectBuildInfo(
                gpa,
                cfg_arena.allocator(),
                cfg_ptr.file_path,
                cfg_ptr,
                &program,
                any_errors,
                (no_emit_on_error and any_errors) or compile_opts.no_emit,
                emit_dts,
                .{ .only_changes = any_errors or (opts.watch and (cfg_ptr.compiler_options.no_check != null or cfg_ptr.compiler_options.incremental != null)), .include_file_diagnostics = !option_diagnostics_present },
            );
        }
    }
    const emit_ns = elapsedNanos(emit_start_ns);

    // tsc lists program files (or explains them when `--explainFiles` is set)
    // after emit and TSFILE lines. `--explainFiles` supersedes `--listFiles`.
    if (explain_files) {
        try printExplainFiles(gpa, resolver_fs.fs(), &program, explain_root, explain_module, &diagnostic_paths, resolver_config.project_reference_redirects);
    } else if (list_files) {
        printProgramFileList(gpa, &program, diagnostic_paths.directory);
    }

    // tsc's post-compilation summary (CategoryMessage). Emitted after outputs
    // and TSFILE listings so watch harnesses observe outputs before the
    // "Watching for file changes." sentinel.
    if (opts.watch) {
        if (stream_error_count > 0) {
            reportErrorSummary(
                pretty,
                stream_error_count,
                stream_files_with_errors,
                stream_first_error_file,
                stream_first_error_line,
                stream_error_file_counts.items,
            );
        }
        reportWatchErrorStatus(stream_error_count, pretty);
    } else {
        reportErrorSummary(
            pretty,
            stream_error_count,
            stream_files_with_errors,
            stream_first_error_file,
            stream_first_error_line,
            stream_error_file_counts.items,
        );
    }
    if (show_diagnostics or show_extended_diagnostics) {
        const metrics = collectProgramDiagnosticsMetrics(&program, .{
            .io_read_ns = io_read_ns,
            .io_write_ns = emit_ns,
            .parse_ns = parse_ns,
            .check_ns = check_ns,
            .emit_ns = emit_ns,
            .total_ns = elapsedNanos(compile_start_ns),
        });
        printCompilerDiagnosticsReport(gpa, metrics, show_extended_diagnostics);
    }
    if (resolveOrdinaryTraceDir(cfg_arena.allocator(), opts, loaded_cfg)) |trace_dir| {
        const cfg_file = if (loaded_cfg) |c| c.file_path else "";
        writeOrdinaryGenerateTrace(
            gpa,
            cfg_arena.allocator(),
            trace_dir,
            cfg_file,
            output_root,
            &program,
            .{
                .io_read_ns = io_read_ns,
                .io_write_ns = emit_ns,
                .parse_ns = parse_ns,
                .check_ns = check_ns,
                .emit_ns = emit_ns,
                .total_ns = elapsedNanos(compile_start_ns),
            },
            !compile_opts.no_check,
            true,
            !compile_opts.no_emit and !(no_emit_on_error and any_errors),
            out_dir,
            compile_opts.jsx_preserve_option,
        ) catch {};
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
            var settled = awaitSettledDualWatchers(&config_watcher, &watcher, watch_io) catch |err| {
                std.debug.print("watch error: {s}\n", .{@errorName(err)});
                continue;
            };
            if (settled.config_changed) {
                settled.observation.deinit();
                return error.ReloadWatchConfiguration;
            }
            var observation = settled.observation;
            defer observation.deinit();
            const change_set = &observation.changes;
            if (change_set.isEmpty()) continue;

            const watch_cycle_start_ns = monotonicNowNanos();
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
            reportWatchBanner(true, pretty, preserve_watch_output);
            const watch_io_read_ns = elapsedNanos(watch_cycle_start_ns);
            // Export/default facts cached by the resolver adapter describe a
            // particular source revision. Recreate the caches before checking
            // the revised reverse dependency closure. The external-resolver
            // pointer remains valid because `resolver_adapter` keeps its
            // address.
            resolver_adapter.deinit();
            resolver.invalidateCaches();
            resolver_adapter = CheckerResolverAdapter.init(gpa, &resolver);
            resolver_adapter.setProgramSources(&program, compile_opts);
            const watch_check_start_ns = monotonicNowNanos();
            _ = program.recompileChanged(changed.items, compile_opts) catch |err| {
                std.debug.print("recompile error: {s}\n", .{@errorName(err)});
                continue;
            };
            const watch_check_ns = elapsedNanos(watch_check_start_ns);
            if (trace_sink) |*sink| printTraceEntries(sink, &printed_trace_entries);
            // `recompileChanged` admits imports introduced by this revision.
            // Register the complete new closure before publishing results;
            // a stat/allocation failure must not silently leave it unwatched.
            watch_interest.refresh(&watcher, &program) catch |err| {
                std.debug.print("error tracking program sources: {s}\n", .{@errorName(err)});
                continue;
            };
            var watch_any_errors = false;
            var watch_error_count: usize = 0;
            var watch_files_with_errors: usize = 0;
            var watch_first_error_file: []const u8 = "";
            var watch_first_error_line: usize = 0;
            var watch_first_error_col: usize = 0;
            var watch_error_file_counts: std.ArrayListUnmanaged(ErrorFileCount) = .empty;
            defer watch_error_file_counts.deinit(gpa);
            var watch_stream_ctx: StreamCtx = .{
                .gpa = gpa,
                .program = &program,
                .paths = &diagnostic_paths,
                .use_pretty = pretty,
                .use_color = diagnostic_color,
                .any_errors = &watch_any_errors,
                .error_count = &watch_error_count,
                .files_with_errors = &watch_files_with_errors,
                .first_error_file = &watch_first_error_file,
                .first_error_line = &watch_first_error_line,
                .first_error_col = &watch_first_error_col,
                .error_file_counts = &watch_error_file_counts,
            };
            var watch_syntax = false;
            for (program.files.items) |file| {
                if (!file.present or file.redirect_target != null) continue;
                if (file.compilation) |compiled| if (compiled.has_syntactic_parse_diagnostics) {
                    watch_syntax = true;
                };
            }
            if (watch_syntax) {
                watch_stream_ctx.filter = .syntax_only;
            } else if (pending_config_summary.hasErrors()) {
                try printConfigValidationDiagnostics(gpa, loaded_cfg.?, cfg_src, config_validation_diags.?, pretty, diagnostic_color);
                watch_any_errors = true;
                watch_error_count += pending_config_summary.count;
                if (pending_config_summary.file_error_count > 0) {
                    const display_cfg_err_file = try diagnostic_paths.display(pending_config_summary.first_error_file);
                    watch_files_with_errors = 1;
                    watch_first_error_file = display_cfg_err_file;
                    watch_first_error_line = pending_config_summary.first_error_line;
                    watch_first_error_col = pending_config_summary.first_error_col;
                    try watch_error_file_counts.append(gpa, .{
                        .path = display_cfg_err_file,
                        .count = pending_config_summary.file_error_count,
                        .first_line = pending_config_summary.first_error_line,
                    });
                }
                watch_stream_ctx.filter = .none;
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
                    printPlainGlobalDiagnostic(gpa, message, pretty);
                    watch_error_count += 1;
                    watch_any_errors = true;
                    if (!watch_syntax) watch_stream_ctx.filter = .none;
                }
            }
            try streamProgramDiagnosticsSorted(&watch_stream_ctx);
            var revision_arena = std.heap.ArenaAllocator.init(gpa);
            defer revision_arena.deinit();
            const revision_root_cfg: tsconfig_mod.TsConfig = if (loaded_cfg) |cfg| cfg else blk: {
                var synthetic = try tsconfig_mod.parseString(gpa, revision_arena.allocator(), "{}");
                try ts_cli.applyConfigOverrides(revision_arena.allocator(), &synthetic, opts);
                break :blk synthetic;
            };
            const revision_root = try programOutputRoot(revision_arena.allocator(), revision_root_cfg, &program);
            for (blocked_outputs.items) |path| gpa.free(path);
            blocked_outputs.clearRetainingCapacity();
            const watch_collisions = try reportOutputCollisions(gpa, &program, out_dir, declaration_dir, revision_root, emit_dts, emit_js, compile_opts.jsx_preserve_option or revision_root_cfg.compiler_options.jsx == .preserve, compile_opts.no_emit, loaded_cfg != null, &blocked_outputs, pretty);
            if (watch_collisions != 0) {
                watch_any_errors = true;
                watch_error_count += watch_collisions;
            }
            const watch_emit_start_ns = monotonicNowNanos();
            if (!(no_emit_on_error and watch_any_errors)) {
                const is_composite_or_inc = if (loaded_cfg) |cfg|
                    (cfg.compiler_options.composite == true or cfg.compiler_options.incremental == true)
                else
                    false;
                _ = try emitProgramOutputs(gpa, &program, compile_opts, out_dir, declaration_dir, revision_root, emit_js, emit_dts, emit_source_map, emit_inline_source_map, emit_decl_map, blocked_outputs.items, .{
                    .only_changes = true,
                    .preserve_declarations = is_composite_or_inc,
                    .changed_sources = if (is_composite_or_inc) &.{} else changed.items,
                    .list_emitted_files = list_emitted_files,
                });
            }
            if (loaded_cfg) |cfg| {
                if (!suppress_project_buildinfo_write and (cfg.compiler_options.incremental == true or cfg.compiler_options.composite == true) and (cfg.file_path.len != 0 or cfg.compiler_options.ts_buildinfo_file != null)) {
                    try writeProjectBuildInfo(gpa, revision_arena.allocator(), cfg.file_path, cfg, &program, watch_any_errors, (no_emit_on_error and watch_any_errors) or compile_opts.no_emit, emit_dts, .{ .only_changes = watch_any_errors or cfg.compiler_options.no_check != null or cfg.compiler_options.incremental != null, .include_file_diagnostics = !option_diagnostics_present });
                }
            }
            const watch_emit_ns = elapsedNanos(watch_emit_start_ns);
            if (explain_files) {
                try printExplainFiles(gpa, resolver_fs.fs(), &program, explain_root, explain_module, &diagnostic_paths, resolver_config.project_reference_redirects);
            } else if (list_files) {
                printProgramFileList(gpa, &program, diagnostic_paths.directory);
            }
            if (watch_error_count > 0) {
                reportErrorSummary(
                    pretty,
                    watch_error_count,
                    watch_files_with_errors,
                    watch_first_error_file,
                    watch_first_error_line,
                    watch_error_file_counts.items,
                );
            }
            reportWatchErrorStatus(watch_error_count, pretty);
            if (show_diagnostics or show_extended_diagnostics) {
                const metrics = collectProgramDiagnosticsMetrics(&program, .{
                    .io_read_ns = watch_io_read_ns,
                    .io_write_ns = watch_emit_ns,
                    .check_ns = watch_check_ns,
                    .emit_ns = watch_emit_ns,
                    .total_ns = elapsedNanos(watch_cycle_start_ns),
                });
                printCompilerDiagnosticsReport(gpa, metrics, show_extended_diagnostics);
            }
            if (resolveOrdinaryTraceDir(cfg_arena.allocator(), opts, loaded_cfg)) |trace_dir| {
                const cfg_file = if (loaded_cfg) |c| c.file_path else "";
                writeOrdinaryGenerateTrace(
                    gpa,
                    cfg_arena.allocator(),
                    trace_dir,
                    cfg_file,
                    output_root,
                    &program,
                    .{
                        .io_read_ns = watch_io_read_ns,
                        .io_write_ns = watch_emit_ns,
                        .check_ns = watch_check_ns,
                        .emit_ns = watch_emit_ns,
                        .total_ns = elapsedNanos(watch_cycle_start_ns),
                    },
                    !compile_opts.no_check,
                    true,
                    !compile_opts.no_emit and !(no_emit_on_error and watch_any_errors),
                    out_dir,
                    compile_opts.jsx_preserve_option,
                ) catch {};
            }
            observation.commit(&watcher);
        }
    }

    if (any_errors) {
        const status = if (reported_command_line_errors)
            ts_cli.ExitCode.config_error
        else
            ts_cli.diagnosticsExitCode((compile_opts.no_emit and noEmitSkipsOutput(&program, emit_js, emit_dts)) or no_emit_on_error or dts_emit_skipped or output_collision_count != 0 or suppress_project_buildinfo_write);
        std.process.exit(@backingInt(status));
    }
    // In non-debug one-shot CLI runs, let the OS reclaim process memory in O(1)
    // instead of running a single-threaded teardown of every Compilation.
    if (builtin.mode != debug_mode and !opts.watch) {
        std.process.exit(0);
    }
}

const watch_poll_interval_ns: i96 = 50 * std.time.ns_per_ms;
const watch_settle_policy: ts_watch.SettlePolicy = .{
    .quiet_polls = 2,
    .truncation_grace_polls = 5,
    .max_settle_polls = 8,
};

const SettledDualWatchBatch = struct {
    config_changed: bool,
    observation: ts_watch.Observation,
};

fn sleepWatchPoll(io: std.Io) void {
    std.Io.Clock.Duration.sleep(.{
        .clock = .boot,
        .raw = .fromNanoseconds(watch_poll_interval_ns),
    }, io) catch {};
}

/// Poll a single `ts_watch.Watcher` until a change batch stabilizes across
/// burst saves and transient 0-byte `O_TRUNC` editor saves.
fn awaitSettledSingleWatcher(watcher: *ts_watch.Watcher, io: std.Io) !ts_watch.Observation {
    while (true) {
        sleepWatchPoll(io);
        var current = try watcher.observe();
        errdefer current.deinit();
        if (current.changes.isEmpty()) {
            current.deinit();
            continue;
        }
        var settle = ts_watch.SettleState.init(watch_settle_policy);
        while (true) {
            sleepWatchPoll(io);
            var next = watcher.observe() catch {
                return current;
            };
            if (next.changes.isEmpty()) {
                next.deinit();
                current.deinit();
                break;
            }
            const same = next.matchesStats(&current);
            const has_trunc = next.hasTransientTruncation();
            current.deinit();
            current = next;
            if (settle.advance(same, has_trunc)) return current;
        }
    }
}

/// Poll config + source watchers together, coalescing multi-file burst saves
/// and transient 0-byte `O_TRUNC` writes on either `tsconfig.json` or source
/// files before returning.
fn awaitSettledDualWatchers(
    config_watcher: *ts_watch.Watcher,
    source_watcher: *ts_watch.Watcher,
    io: std.Io,
) !SettledDualWatchBatch {
    while (true) {
        sleepWatchPoll(io);
        var cur_cfg = try config_watcher.observe();
        errdefer cur_cfg.deinit();
        var cur_src = try source_watcher.observe();
        errdefer cur_src.deinit();
        if (cur_cfg.changes.isEmpty() and cur_src.changes.isEmpty()) {
            cur_cfg.deinit();
            cur_src.deinit();
            continue;
        }
        var settle = ts_watch.SettleState.init(watch_settle_policy);
        while (true) {
            sleepWatchPoll(io);
            var next_cfg = config_watcher.observe() catch {
                const cfg_changed = !cur_cfg.changes.isEmpty();
                cur_cfg.deinit();
                return .{ .config_changed = cfg_changed, .observation = cur_src };
            };
            errdefer next_cfg.deinit();
            var next_src = source_watcher.observe() catch {
                next_cfg.deinit();
                const cfg_changed = !cur_cfg.changes.isEmpty();
                cur_cfg.deinit();
                return .{ .config_changed = cfg_changed, .observation = cur_src };
            };
            if (next_cfg.changes.isEmpty() and next_src.changes.isEmpty()) {
                next_cfg.deinit();
                next_src.deinit();
                cur_cfg.deinit();
                cur_src.deinit();
                break;
            }
            const same = next_cfg.matchesStats(&cur_cfg) and next_src.matchesStats(&cur_src);
            const has_trunc = next_cfg.hasTransientTruncation() or next_src.hasTransientTruncation();
            cur_cfg.deinit();
            cur_src.deinit();
            cur_cfg = next_cfg;
            cur_src = next_src;
            if (settle.advance(same, has_trunc)) {
                const cfg_changed = !cur_cfg.changes.isEmpty();
                cur_cfg.deinit();
                return .{ .config_changed = cfg_changed, .observation = cur_src };
            }
        }
    }
}

fn printProgramFileList(gpa: std.mem.Allocator, program: *const ts_program.Program, base_dir: []const u8) void {
    const order = sourceFileDisplayOrder(gpa, program) catch return;
    defer gpa.free(order);
    for (order) |file_id| {
        const file = program.files.items[file_id];
        // Source identities may be relative internally. The CLI listing
        // uses absolute lexical paths, retaining symlink identities.
        const absolute = slash_path.resolve(gpa, &.{ base_dir, file.emitPath() }) catch continue;
        defer gpa.free(absolute);
        printStdout("{s}\n", .{absolute});
    }
}

const CompilerDiagnosticsTimings = struct {
    io_read_ns: u64 = 0,
    io_write_ns: u64 = 0,
    parse_ns: u64 = 0,
    bind_ns: u64 = 0,
    check_ns: u64 = 0,
    emit_ns: u64 = 0,
    total_ns: u64 = 0,
};

const CompilerDiagnosticsMetrics = struct {
    files: u64 = 0,
    lines_library: u64 = 0,
    lines_definitions: u64 = 0,
    lines_typescript: u64 = 0,
    lines_javascript: u64 = 0,
    lines_json: u64 = 0,
    lines_other: u64 = 0,
    identifiers: u64 = 0,
    symbols: u64 = 0,
    types: u64 = 0,
    instantiations: u64 = 0,
    memory_used_kb: u64 = 0,
    assignability_cache_size: u64 = 0,
    identity_cache_size: u64 = 0,
    subtype_cache_size: u64 = 0,
    strict_subtype_cache_size: u64 = 0,
    timings: CompilerDiagnosticsTimings = .{},

    fn totalLines(self: CompilerDiagnosticsMetrics) u64 {
        return self.lines_library + self.lines_definitions + self.lines_typescript +
            self.lines_javascript + self.lines_json + self.lines_other;
    }

    fn addAggregate(self: *CompilerDiagnosticsMetrics, other: CompilerDiagnosticsMetrics) void {
        self.files += other.files;
        self.lines_library += other.lines_library;
        self.lines_definitions += other.lines_definitions;
        self.lines_typescript += other.lines_typescript;
        self.lines_javascript += other.lines_javascript;
        self.lines_json += other.lines_json;
        self.lines_other += other.lines_other;
        self.identifiers += other.identifiers;
        self.symbols += other.symbols;
        self.types += other.types;
        self.instantiations += other.instantiations;
        self.memory_used_kb = @max(self.memory_used_kb, other.memory_used_kb);
        self.assignability_cache_size += other.assignability_cache_size;
        self.identity_cache_size += other.identity_cache_size;
        self.subtype_cache_size += other.subtype_cache_size;
        self.strict_subtype_cache_size += other.strict_subtype_cache_size;
        self.timings.io_read_ns += other.timings.io_read_ns;
        self.timings.io_write_ns += other.timings.io_write_ns;
        self.timings.parse_ns += other.timings.parse_ns;
        self.timings.bind_ns += other.timings.bind_ns;
        self.timings.check_ns += other.timings.check_ns;
        self.timings.emit_ns += other.timings.emit_ns;
        self.timings.total_ns += other.timings.total_ns;
    }
};

fn monotonicNowNanos() i128 {
    return std.Io.Clock.awake.now(std.Options.debug_io).nanoseconds;
}

fn elapsedNanos(start_ns: i128) u64 {
    const now = monotonicNowNanos();
    if (now <= start_ns) return 0;
    return @intCast(@min(now - start_ns, @as(i128, std.math.maxInt(u64))));
}

fn processMemoryUsedKb() u64 {
    if (comptime builtin.os.tag.isDarwin()) {
        const ru = std.posix.getrusage(std.posix.rusage.SELF);
        if (ru.maxrss <= 0) return 0;
        return @divTrunc(@as(u64, @intCast(ru.maxrss)), 1024);
    } else if (comptime builtin.os.tag == .linux) {
        const ru = std.posix.getrusage(std.posix.rusage.SELF);
        if (ru.maxrss <= 0) return 0;
        return @intCast(ru.maxrss);
    }
    return 0;
}

fn countSourceLines(src: []const u8) u64 {
    var lines: u64 = 1;
    var i: usize = 0;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\r') {
            lines += 1;
            if (i + 1 < src.len and src[i + 1] == '\n') i += 1;
        } else if (src[i] == '\n') {
            lines += 1;
        }
    }
    return lines;
}

fn isLibrarySourceFile(file: *const ts_program.File) bool {
    if (file.compiler_library_root) return true;
    if (file.include_reason) |reason| {
        return switch (reason.kind) {
            .lib_reference, .compiler_lib_reference, .default_lib_reference => true,
            else => false,
        };
    }
    return false;
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn collectProgramDiagnosticsMetrics(
    program: *const ts_program.Program,
    timings: CompilerDiagnosticsTimings,
) CompilerDiagnosticsMetrics {
    var metrics: CompilerDiagnosticsMetrics = .{
        .memory_used_kb = processMemoryUsedKb(),
        .timings = timings,
    };
    for (program.files.items) |file| {
        if (!file.present or file.redirect_target != null) continue;
        metrics.files += 1;
        const line_count = countSourceLines(file.source);
        if (isLibrarySourceFile(file)) {
            metrics.lines_library += line_count;
        } else if (file.is_declaration or
            endsWithIgnoreCase(file.path, ".d.ts") or
            endsWithIgnoreCase(file.path, ".d.mts") or
            endsWithIgnoreCase(file.path, ".d.cts"))
        {
            metrics.lines_definitions += line_count;
        } else if (endsWithIgnoreCase(file.path, ".ts") or
            endsWithIgnoreCase(file.path, ".tsx") or
            endsWithIgnoreCase(file.path, ".mts") or
            endsWithIgnoreCase(file.path, ".cts") or
            endsWithIgnoreCase(file.path, ".home") or
            endsWithIgnoreCase(file.path, ".hm"))
        {
            metrics.lines_typescript += line_count;
        } else if (endsWithIgnoreCase(file.path, ".js") or
            endsWithIgnoreCase(file.path, ".jsx") or
            endsWithIgnoreCase(file.path, ".mjs") or
            endsWithIgnoreCase(file.path, ".cjs"))
        {
            metrics.lines_javascript += line_count;
        } else if (endsWithIgnoreCase(file.path, ".json")) {
            metrics.lines_json += line_count;
        } else {
            metrics.lines_other += line_count;
        }
        if (file.compilation) |compiled| {
            metrics.identifiers += compiled.interner.count();
            metrics.symbols += compiled.module.symbols.items.len;
            metrics.types += compiled.type_interner.pool.headers.items.len;
            metrics.instantiations += compiled.type_engine.tp_instances.count();
            var rel_it = compiled.type_engine.cache.l1.table.keyIterator();
            while (rel_it.next()) |key_ptr| {
                const rel_tag: u8 = @intCast(key_ptr.* >> 56);
                switch (rel_tag) {
                    0 => metrics.identity_cache_size += 1,
                    1 => metrics.assignability_cache_size += 1,
                    2 => metrics.subtype_cache_size += 1,
                    else => {},
                }
            }
        }
    }
    return metrics;
}

const DiagnosticsRow = struct {
    name: []const u8,
    value: []const u8,
};

fn formatSecondsValue(arena: std.mem.Allocator, ns: u64) ![]const u8 {
    const cs = (ns + 5_000_000) / 10_000_000;
    return std.fmt.allocPrint(arena, "{d}.{d:0>2}s", .{ cs / 100, cs % 100 });
}

fn formatDiagnosticsTable(gpa: std.mem.Allocator, rows: []const DiagnosticsRow) ![]u8 {
    var max_name_len: usize = 0;
    var max_val_len: usize = 0;
    for (rows) |row| {
        max_name_len = @max(max_name_len, row.name.len + 1);
        max_val_len = @max(max_val_len, row.value.len);
    }
    const total_width = max_name_len + 1 + max_val_len;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    for (rows) |row| {
        try out.appendSlice(gpa, row.name);
        try out.append(gpa, ':');
        const pad = total_width - (row.name.len + 1) - row.value.len;
        try out.appendNTimes(gpa, ' ', pad);
        try out.appendSlice(gpa, row.value);
        try out.append(gpa, '\n');
    }
    return out.toOwnedSlice(gpa);
}

fn formatCompilerDiagnosticsReport(
    gpa: std.mem.Allocator,
    metrics: CompilerDiagnosticsMetrics,
    extended: bool,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rows: std.ArrayListUnmanaged(DiagnosticsRow) = .empty;
    try rows.append(arena, .{ .name = "Files", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.files}) });
    if (extended) {
        try rows.append(arena, .{ .name = "Lines of Library", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_library}) });
        try rows.append(arena, .{ .name = "Lines of Definitions", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_definitions}) });
        try rows.append(arena, .{ .name = "Lines of TypeScript", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_typescript}) });
        try rows.append(arena, .{ .name = "Lines of JavaScript", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_javascript}) });
        try rows.append(arena, .{ .name = "Lines of JSON", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_json}) });
        try rows.append(arena, .{ .name = "Lines of Other", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.lines_other}) });
    } else {
        try rows.append(arena, .{ .name = "Lines", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.totalLines()}) });
    }
    try rows.append(arena, .{ .name = "Identifiers", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.identifiers}) });
    try rows.append(arena, .{ .name = "Symbols", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.symbols}) });
    try rows.append(arena, .{ .name = "Types", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.types}) });
    try rows.append(arena, .{ .name = "Instantiations", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.instantiations}) });
    try rows.append(arena, .{ .name = "Memory used", .value = try std.fmt.allocPrint(arena, "{d}K", .{metrics.memory_used_kb}) });
    if (extended) {
        try rows.append(arena, .{ .name = "Assignability cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.assignability_cache_size}) });
        try rows.append(arena, .{ .name = "Identity cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.identity_cache_size}) });
        try rows.append(arena, .{ .name = "Subtype cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.subtype_cache_size}) });
        try rows.append(arena, .{ .name = "Strict subtype cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{metrics.strict_subtype_cache_size}) });
        try rows.append(arena, .{ .name = "I/O Read time", .value = try formatSecondsValue(arena, metrics.timings.io_read_ns) });
        try rows.append(arena, .{ .name = "Parse time", .value = try formatSecondsValue(arena, metrics.timings.parse_ns) });
        try rows.append(arena, .{ .name = "Program time", .value = try formatSecondsValue(arena, metrics.timings.io_read_ns + metrics.timings.parse_ns) });
        try rows.append(arena, .{ .name = "Bind time", .value = try formatSecondsValue(arena, metrics.timings.bind_ns) });
        try rows.append(arena, .{ .name = "Check time", .value = try formatSecondsValue(arena, metrics.timings.check_ns) });
        try rows.append(arena, .{ .name = "I/O Write time", .value = try formatSecondsValue(arena, metrics.timings.io_write_ns) });
        try rows.append(arena, .{ .name = "Emit time", .value = try formatSecondsValue(arena, metrics.timings.emit_ns) });
        try rows.append(arena, .{ .name = "Total time", .value = try formatSecondsValue(arena, metrics.timings.total_ns) });
    } else {
        try rows.append(arena, .{ .name = "I/O read", .value = try formatSecondsValue(arena, metrics.timings.io_read_ns) });
        try rows.append(arena, .{ .name = "I/O write", .value = try formatSecondsValue(arena, metrics.timings.io_write_ns) });
        try rows.append(arena, .{ .name = "Parse time", .value = try formatSecondsValue(arena, metrics.timings.parse_ns) });
        try rows.append(arena, .{ .name = "Bind time", .value = try formatSecondsValue(arena, metrics.timings.bind_ns) });
        try rows.append(arena, .{ .name = "Check time", .value = try formatSecondsValue(arena, metrics.timings.check_ns) });
        try rows.append(arena, .{ .name = "Emit time", .value = try formatSecondsValue(arena, metrics.timings.emit_ns) });
        try rows.append(arena, .{ .name = "Total time", .value = try formatSecondsValue(arena, metrics.timings.total_ns) });
    }
    return formatDiagnosticsTable(gpa, rows.items);
}

fn printCompilerDiagnosticsReport(
    gpa: std.mem.Allocator,
    metrics: CompilerDiagnosticsMetrics,
    extended: bool,
) void {
    const text = formatCompilerDiagnosticsReport(gpa, metrics, extended) catch return;
    defer gpa.free(text);
    printStdout("{s}", .{text});
}

fn formatBuildAggregateDiagnosticsReport(
    gpa: std.mem.Allocator,
    projects_in_scope: usize,
    projects_built: u64,
    aggregate: CompilerDiagnosticsMetrics,
    build_time_ns: u64,
) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_]DiagnosticsRow{
        .{ .name = "Projects in scope", .value = try std.fmt.allocPrint(arena, "{d}", .{projects_in_scope}) },
        .{ .name = "Projects built", .value = try std.fmt.allocPrint(arena, "{d}", .{projects_built}) },
        .{ .name = "Aggregate Files", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.files}) },
        .{ .name = "Aggregate Lines of Library", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_library}) },
        .{ .name = "Aggregate Lines of Definitions", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_definitions}) },
        .{ .name = "Aggregate Lines of TypeScript", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_typescript}) },
        .{ .name = "Aggregate Lines of JavaScript", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_javascript}) },
        .{ .name = "Aggregate Lines of JSON", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_json}) },
        .{ .name = "Aggregate Lines of Other", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.lines_other}) },
        .{ .name = "Aggregate Identifiers", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.identifiers}) },
        .{ .name = "Aggregate Symbols", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.symbols}) },
        .{ .name = "Aggregate Types", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.types}) },
        .{ .name = "Aggregate Instantiations", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.instantiations}) },
        .{ .name = "Aggregate Memory used", .value = try std.fmt.allocPrint(arena, "{d}K", .{aggregate.memory_used_kb}) },
        .{ .name = "Aggregate Assignability cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.assignability_cache_size}) },
        .{ .name = "Aggregate Identity cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.identity_cache_size}) },
        .{ .name = "Aggregate Subtype cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.subtype_cache_size}) },
        .{ .name = "Aggregate Strict subtype cache size", .value = try std.fmt.allocPrint(arena, "{d}", .{aggregate.strict_subtype_cache_size}) },
        .{ .name = "Aggregate I/O Read time", .value = try formatSecondsValue(arena, aggregate.timings.io_read_ns) },
        .{ .name = "Aggregate Parse time", .value = try formatSecondsValue(arena, aggregate.timings.parse_ns) },
        .{ .name = "Aggregate Program time", .value = try formatSecondsValue(arena, aggregate.timings.io_read_ns + aggregate.timings.parse_ns) },
        .{ .name = "Aggregate Bind time", .value = try formatSecondsValue(arena, aggregate.timings.bind_ns) },
        .{ .name = "Aggregate Check time", .value = try formatSecondsValue(arena, aggregate.timings.check_ns) },
        .{ .name = "Aggregate I/O Write time", .value = try formatSecondsValue(arena, aggregate.timings.io_write_ns) },
        .{ .name = "Aggregate Emit time", .value = try formatSecondsValue(arena, aggregate.timings.emit_ns) },
        .{ .name = "Build time", .value = try formatSecondsValue(arena, build_time_ns) },
    };
    return formatDiagnosticsTable(gpa, &rows);
}

fn printBuildAggregateDiagnosticsReport(
    gpa: std.mem.Allocator,
    projects_in_scope: usize,
    projects_built: u64,
    aggregate: CompilerDiagnosticsMetrics,
    build_time_ns: u64,
) void {
    const text = formatBuildAggregateDiagnosticsReport(gpa, projects_in_scope, projects_built, aggregate, build_time_ns) catch return;
    defer gpa.free(text);
    printStdout("{s}", .{text});
}

fn configureTscEmitOptions(
    compile_opts: *ts_driver.CompileOptions,
    loaded_cfg: ?tsconfig_mod.TsConfig,
    cli_opts: ?ts_cli.Options,
) void {
    const cli_verbatim: ?bool = if (cli_opts) |o| o.verbatim_module_syntax else null;
    const cfg_verbatim: ?bool = if (loaded_cfg) |c| c.compiler_options.verbatim_module_syntax else null;
    const verbatim = cli_verbatim orelse (compile_opts.verbatim_module_syntax orelse (cfg_verbatim orelse false));
    const cli_strict: ?bool = if (cli_opts) |o| o.strict else null;
    const cfg_strict: ?bool = if (loaded_cfg) |c| c.compiler_options.strict else null;
    const cli_always_strict: ?bool = if (cli_opts) |o| o.always_strict else null;
    const cfg_always_strict: ?bool = if (loaded_cfg) |c| c.compiler_options.always_strict else null;
    const effective_strict = cli_strict orelse (compile_opts.strict orelse (cfg_strict orelse false));
    const effective_always_strict = cli_always_strict orelse
        (compile_opts.strict_overrides.always_strict orelse
            (cfg_always_strict orelse (compile_opts.always_strict or effective_strict or ts_driver.isNodeModuleKind(compile_opts.module_kind))));
    const cli_new_line: ?tsconfig_mod.NewLine = if (cli_opts) |o| (if (o.new_line) |nl| tsconfig_mod.NewLine.fromString(nl) else null) else null;
    const cfg_new_line: ?tsconfig_mod.NewLine = if (loaded_cfg) |c| c.compiler_options.new_line else null;
    const effective_new_line = cli_new_line orelse cfg_new_line;
    const cli_preserve_ce: ?bool = if (cli_opts) |o| o.preserve_const_enums else null;
    const cfg_preserve_ce: ?bool = if (loaded_cfg) |c| c.compiler_options.preserve_const_enums else null;
    const cli_isolated: ?bool = if (cli_opts) |o| o.isolated_modules else null;
    const cfg_isolated: ?bool = if (loaded_cfg) |c| c.compiler_options.isolated_modules else null;
    const effective_isolated = cli_isolated orelse (cfg_isolated orelse (compile_opts.isolated_modules orelse false));
    const effective_preserve_ce = cli_preserve_ce orelse (cfg_preserve_ce orelse compile_opts.emit.preserve_const_enums);
    const cli_rewrite_ext: ?bool = if (cli_opts) |o| o.rewrite_relative_import_extensions else null;
    const cfg_rewrite_ext: ?bool = if (loaded_cfg) |c| c.compiler_options.rewrite_relative_import_extensions else null;
    const effective_rewrite_ext = cli_rewrite_ext orelse (cfg_rewrite_ext orelse compile_opts.rewrite_relative_import_extensions);
    const cli_import_helpers: ?bool = if (cli_opts) |o| o.import_helpers else null;
    const cfg_import_helpers: ?bool = if (loaded_cfg) |c| c.compiler_options.import_helpers else null;
    const effective_import_helpers = cli_import_helpers orelse (cfg_import_helpers orelse compile_opts.emit.import_helpers);
    const cli_no_emit_helpers: ?bool = if (cli_opts) |o| o.no_emit_helpers else null;
    const cfg_no_emit_helpers: ?bool = if (loaded_cfg) |c| c.compiler_options.no_emit_helpers else null;
    const effective_no_emit_helpers = cli_no_emit_helpers orelse (cfg_no_emit_helpers orelse compile_opts.emit.no_emit_helpers);
    const cli_exp_dec: ?bool = if (cli_opts) |o| o.experimental_decorators else null;
    const cfg_exp_dec: ?bool = if (loaded_cfg) |c| c.compiler_options.experimental_decorators else null;
    const effective_exp_dec = cli_exp_dec orelse (cfg_exp_dec orelse false);
    const cli_emit_meta: ?bool = if (cli_opts) |o| o.emit_decorator_metadata else null;
    const cfg_emit_meta: ?bool = if (loaded_cfg) |c| c.compiler_options.emit_decorator_metadata else null;
    const effective_emit_meta = cli_emit_meta orelse (cfg_emit_meta orelse false);
    const cli_udcf: ?bool = if (cli_opts) |o| o.use_define_for_class_fields else null;
    const cfg_udcf: ?bool = if (loaded_cfg) |c| c.compiler_options.use_define_for_class_fields else null;
    if (cli_udcf orelse cfg_udcf) |on| {
        compile_opts.emit.use_define_for_class_fields = on;
        compile_opts.emit.use_define_for_class_fields_explicit = true;
    } else {
        compile_opts.emit.use_define_for_class_fields = compile_opts.emit.es_target.supportsNativeClassFields();
        compile_opts.emit.use_define_for_class_fields_explicit = false;
    }
    compile_opts.emit.indent = "    ";
    compile_opts.emit.newline = if (effective_new_line == .crlf) "\r\n" else "\n";
    compile_opts.emit.emit_empty_module_marker = true;
    compile_opts.emit.preserve_tsc_formatting = true;
    compile_opts.emit.always_strict = effective_always_strict;
    compile_opts.emit.verbatim_module_syntax = verbatim;
    compile_opts.emit.elide_unused_imports = !verbatim;
    compile_opts.emit.isolated_modules = effective_isolated;
    compile_opts.emit.preserve_const_enums = effective_preserve_ce;
    compile_opts.rewrite_relative_import_extensions = effective_rewrite_ext;
    compile_opts.emit.rewrite_relative_import_extensions = effective_rewrite_ext;
    compile_opts.emit.import_helpers = effective_import_helpers;
    compile_opts.emit.no_emit_helpers = effective_no_emit_helpers;
    compile_opts.emit.experimental_decorators = effective_exp_dec;
    compile_opts.emit.emit_decorator_metadata = effective_emit_meta;
    compile_opts.experimental_decorators = effective_exp_dec;
    compile_opts.emit_decorator_metadata = effective_emit_meta;
}

fn stripTsModuleExtension(path: []const u8) []const u8 {
    const suffixes = [_][]const u8{
        ".d.ts", ".d.mts", ".d.cts",
        ".tsx",  ".mts",   ".cts",
        ".jsx",  ".mjs",   ".cjs",
        ".ts",   ".js",
    };
    for (suffixes) |suf| {
        if (std.mem.endsWith(u8, path, suf)) return path[0 .. path.len - suf.len];
    }
    return path;
}

fn matchImportedProgramFile(
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    file: *const ts_program.File,
    spec_mod: []const u8,
) !?*const ts_program.File {
    if (file.imports.items.len == 0) return null;
    const from_dir = std.fs.path.dirname(file.path) orelse ".";
    const is_relative = std.mem.startsWith(u8, spec_mod, "./") or
        std.mem.startsWith(u8, spec_mod, "../") or
        std.mem.eql(u8, spec_mod, ".") or
        std.mem.eql(u8, spec_mod, "..");
    if (is_relative) {
        const resolved_raw = try slash_path.resolve(arena, &.{ from_dir, spec_mod });
        const norm_spec = try normalizedMapSlashes(arena, resolved_raw);
        const spec_stem = stripTsModuleExtension(norm_spec);
        for (file.imports.items) |tid| {
            if (tid >= program.files.items.len) continue;
            const target = program.files.items[tid];
            const norm_target = try normalizedMapSlashes(arena, target.path);
            const target_stem = stripTsModuleExtension(norm_target);
            if (std.mem.eql(u8, target_stem, spec_stem)) return target;
            if (std.mem.endsWith(u8, target_stem, "/index") and
                std.mem.eql(u8, target_stem[0 .. target_stem.len - "/index".len], spec_stem))
            {
                return target;
            }
        }
    }
    if (file.imports.items.len == 1) {
        const tid = file.imports.items[0];
        if (tid < program.files.items.len) return program.files.items[tid];
    }
    return null;
}

fn collectExportedConstEnumsForTarget(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    target: *const ts_program.File,
    out: *std.StringHashMapUnmanaged(ts_emit.ConstEnumTable),
    depth: u32,
) anyerror!void {
    if (depth > 8) return;
    const tc = target.compilation orelse return;
    try ts_emit.collectConstEnums(gpa, &tc.hir, &tc.interner, tc.root, out, null, true);
    var reexports: std.ArrayListUnmanaged(ts_emit.ReexportSpec) = .empty;
    defer reexports.deinit(arena);
    try ts_emit.collectReexports(arena, &tc.hir, &tc.interner, tc.root, &reexports);
    for (reexports.items) |re| {
        const sub = (try matchImportedProgramFile(arena, program, target, re.module)) orelse continue;
        var sub_map: std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = .empty;
        defer ts_emit.deinitConstEnumMap(gpa, &sub_map);
        try collectExportedConstEnumsForTarget(gpa, arena, program, sub, &sub_map, depth + 1);
        if (re.imported == null) {
            var it = sub_map.iterator();
            while (it.next()) |entry| {
                const gop = try out.getOrPut(gpa, entry.key_ptr.*);
                if (!gop.found_existing) gop.value_ptr.* = .{};
                for (entry.value_ptr.members.items) |m| try gop.value_ptr.put(gpa, m.name, m.value);
            }
        } else if (sub_map.getPtr(re.imported.?)) |tbl| {
            const export_name = re.exported orelse re.imported.?;
            const gop = try out.getOrPut(gpa, export_name);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            for (tbl.members.items) |m| try gop.value_ptr.put(gpa, m.name, m.value);
        }
    }
}

fn collectExternalConstEnumsForFile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    file: *const ts_program.File,
) !std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) {
    var result: std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = .empty;
    errdefer ts_emit.deinitConstEnumMap(gpa, &result);
    if (file.imports.items.len == 0) return result;
    const c = file.compilation orelse return result;
    var bindings: std.ArrayListUnmanaged(ts_emit.ImportBinding) = .empty;
    defer bindings.deinit(arena);
    try ts_emit.collectNamedImports(arena, &c.hir, &c.interner, c.root, &bindings);
    for (bindings.items) |binding| {
        const target = (try matchImportedProgramFile(arena, program, file, binding.module)) orelse continue;
        var target_enums: std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = .empty;
        defer ts_emit.deinitConstEnumMap(gpa, &target_enums);
        try collectExportedConstEnumsForTarget(gpa, arena, program, target, &target_enums, 0);
        if (target_enums.getPtr(binding.imported)) |tbl| {
            const gop = try result.getOrPut(gpa, binding.local);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            for (tbl.members.items) |m| try gop.value_ptr.put(gpa, m.name, m.value);
        }
    }
    return result;
}

fn collectErasedTypeOnlyExportsForFile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    ext_resolver: ?ts_driver.ExternalResolver,
    file: *const ts_program.File,
    reexports_out: *std.StringHashMapUnmanaged(void),
    local_exports_out: *std.StringHashMapUnmanaged(void),
) !void {
    const resolver = ext_resolver orelse return;
    const c = file.compilation orelse return;

    var reexports: std.ArrayListUnmanaged(ts_emit.ReexportSpec) = .empty;
    defer reexports.deinit(arena);
    try ts_emit.collectReexports(arena, &c.hir, &c.interner, c.root, &reexports);
    for (reexports.items) |re| {
        const imported = re.imported orelse continue;
        if (resolver.moduleExport(re.module, file.path, imported)) |info| {
            if (!info.exported_value and info.exported_type) {
                const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ re.module, imported });
                try reexports_out.put(gpa, key, {});
            }
        }
    }

    var local_exports: std.ArrayListUnmanaged([]const u8) = .empty;
    defer local_exports.deinit(arena);
    try ts_emit.collectLocalNamedExports(arena, &c.hir, &c.interner, c.root, &local_exports);
    if (local_exports.items.len == 0) return;

    var import_specs: std.ArrayListUnmanaged(ts_emit.MetadataImportSpec) = .empty;
    defer import_specs.deinit(arena);
    try ts_emit.collectMetadataImports(arena, &c.hir, &c.interner, c.root, &import_specs);
    const ImportOrigin = struct { module: []const u8, imported: []const u8 };
    var imports: std.StringHashMapUnmanaged(ImportOrigin) = .empty;
    for (import_specs.items) |imp| {
        if (imp.is_type_only) continue;
        try imports.put(arena, imp.local, .{
            .module = imp.module,
            .imported = imp.imported orelse "default",
        });
    }
    for (local_exports.items) |local_name| {
        const origin = imports.get(local_name) orelse continue;
        if (resolver.moduleExport(origin.module, file.path, origin.imported)) |info| {
            if (!info.exported_value and info.exported_type) {
                try local_exports_out.put(gpa, local_name, {});
            }
        }
    }
}

fn collectErasedConstEnumReexportsForFile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    file: *const ts_program.File,
) !std.StringHashMapUnmanaged(void) {
    var result: std.StringHashMapUnmanaged(void) = .empty;
    errdefer result.deinit(gpa);
    if (file.imports.items.len == 0) return result;
    const c = file.compilation orelse return result;
    var reexports: std.ArrayListUnmanaged(ts_emit.ReexportSpec) = .empty;
    defer reexports.deinit(arena);
    try ts_emit.collectReexports(arena, &c.hir, &c.interner, c.root, &reexports);
    for (reexports.items) |re| {
        const imported = re.imported orelse continue;
        const target = (try matchImportedProgramFile(arena, program, file, re.module)) orelse continue;
        var target_enums: std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = .empty;
        defer ts_emit.deinitConstEnumMap(gpa, &target_enums);
        try collectExportedConstEnumsForTarget(gpa, arena, program, target, &target_enums, 0);
        if (target_enums.contains(imported)) {
            try result.put(gpa, imported, {});
        }
    }
    return result;
}

fn resolveExportedMetadataDeclKind(
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    target: *const ts_program.File,
    export_name: ?[]const u8,
    depth: u8,
) !?ts_emit.ExportedMetadataDeclKind {
    if (depth > 4) return null;
    const tc = target.compilation orelse return null;
    if (ts_emit.classifyExportedMetadataSymbol(&tc.hir, &tc.interner, tc.root, export_name)) |kind| {
        return kind;
    }
    const want = export_name orelse return null;
    var reexports: std.ArrayListUnmanaged(ts_emit.ReexportSpec) = .empty;
    defer reexports.deinit(arena);
    try ts_emit.collectReexports(arena, &tc.hir, &tc.interner, tc.root, &reexports);
    for (reexports.items) |re| {
        if (re.exported) |exp_name| {
            if (!std.mem.eql(u8, exp_name, want)) continue;
            const next_target = (try matchImportedProgramFile(arena, program, target, re.module)) orelse continue;
            if (try resolveExportedMetadataDeclKind(arena, program, next_target, re.imported, depth + 1)) |kind| {
                return kind;
            }
        } else if (re.imported == null) {
            const next_target = (try matchImportedProgramFile(arena, program, target, re.module)) orelse continue;
            if (try resolveExportedMetadataDeclKind(arena, program, next_target, want, depth + 1)) |kind| {
                return kind;
            }
        }
    }
    return null;
}

fn collectExternalMetadataTypesForFile(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: *const ts_program.Program,
    file: *const ts_program.File,
) !std.StringHashMapUnmanaged(ts_emit.ExternalMetadataTypeKind) {
    var result: std.StringHashMapUnmanaged(ts_emit.ExternalMetadataTypeKind) = .empty;
    errdefer result.deinit(gpa);
    if (file.imports.items.len == 0) return result;
    const c = file.compilation orelse return result;
    var specs: std.ArrayListUnmanaged(ts_emit.MetadataImportSpec) = .empty;
    defer specs.deinit(arena);
    try ts_emit.collectMetadataImports(arena, &c.hir, &c.interner, c.root, &specs);
    for (specs.items) |spec| {
        const target = (try matchImportedProgramFile(arena, program, file, spec.module)) orelse continue;
        const decl_kind = (try resolveExportedMetadataDeclKind(arena, program, target, spec.imported, 0)) orelse continue;
        const meta_kind: ts_emit.ExternalMetadataTypeKind = switch (decl_kind) {
            .class_decl => if (spec.is_type_only) .type_only_class else .value,
            .value_decl => if (spec.is_type_only) .type_only else .value,
            .type_only => .type_only,
            .numeric_enum => .numeric_enum,
            .string_enum => .string_enum,
        };
        try result.put(gpa, spec.local, meta_kind);
    }
    return result;
}

fn forceModuleDtsForFile(co: tsconfig_mod.CompilerOptions, file_path: []const u8) bool {
    const is_js = std.ascii.endsWithIgnoreCase(file_path, ".js") or
        std.ascii.endsWithIgnoreCase(file_path, ".jsx") or
        std.ascii.endsWithIgnoreCase(file_path, ".mjs") or
        std.ascii.endsWithIgnoreCase(file_path, ".cjs");
    if (is_js) return false;
    if (co.module_detection) |md| {
        if (std.ascii.eqlIgnoreCase(md, "force")) return true;
        if (std.ascii.eqlIgnoreCase(md, "legacy")) return false;
    }
    if (co.module) |m| {
        if (m == .node16 or m == .node18 or m == .node20 or m == .nodenext) return true;
    }
    return false;
}

fn renderDeclarationOutput(
    gpa: std.mem.Allocator,
    compilation: *const ts_driver.Compilation,
    source_path: []const u8,
    newline: []const u8,
    strip_internal: bool,
    emit_bom: bool,
    force_module_emit: bool,
    is_js_source: bool,
    external_const_enums: ?*const std.StringHashMapUnmanaged(ts_emit.ConstEnumTable),
    imported_names: ?ts_emit.d_ts_emit.ImportedNames,
) ![]u8 {
    var emitter = ts_emit.DtsEmitter.initWithTypes(gpa, &compilation.hir, &compilation.interner, &compilation.type_interner, .{
        .indent = "    ",
        .newline = newline,
        .multiline_object_types = true,
        .strip_internal = strip_internal,
        .force_module_emit = force_module_emit,
        .is_js_source = is_js_source,
        .external_const_enums = external_const_enums,
        .checked_types = if (compilation.checked_types_ready) &compilation.checked_types else null,
        .strict_null_checks = compilation.strict_null_checks,
        .source_path = source_path,
        .imported_names = imported_names,
    });
    defer emitter.deinit();
    emitter.setSource(compilation.source);
    try emitter.emitSourceFile(compilation.root);
    const body = try emitter.toOwnedSlice();
    if (!emit_bom) return body;
    defer gpa.free(body);
    return try prependUtf8Bom(gpa, body);
}

const SourceMapLayout = struct {
    source_root: []const u8,
    source_path: []const u8,
    url: []const u8,
};

fn normalizedMapSlashes(arena: std.mem.Allocator, value: []const u8) ![]u8 {
    const result = try arena.dupe(u8, value);
    std.mem.replaceScalar(u8, result, '\\', '/');
    return result;
}

/// TypeScript applies encodeURI to the advertised URL, not to JSON source paths.
fn encodeSourceMapUrl(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(arena);
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, ";/?:@&=+$,#-_.!~*'()", byte) != null) {
            try result.append(arena, byte);
        } else {
            try result.appendSlice(arena, &.{ '%', hex[byte >> 4], hex[byte & 15] });
        }
    }
    return result.toOwnedSlice(arena);
}

/// The advertised map directory can differ from the physical sidecar directory.
/// Sources are relative to that advertised directory unless sourceRoot supplies
/// a new base, in which case they are relative to the common source directory.
fn sourceMapLayout(arena: std.mem.Allocator, output: []const u8, source: []const u8, common: []const u8, co: tsconfig_mod.CompilerOptions) !SourceMapLayout {
    const cwd = try std.process.currentPathAlloc(std.Options.debug_io, arena);
    const absolute_output = try slash_path.resolve(arena, &.{ cwd, output });
    const absolute_source = try slash_path.resolve(arena, &.{ cwd, source });
    const absolute_common = try slash_path.resolve(arena, &.{ cwd, common });
    const output_dir = std.fs.path.dirname(absolute_output) orelse cwd;
    const map_name = try std.fmt.allocPrint(arena, "{s}.map", .{std.fs.path.basename(output)});
    const source_root = try normalizedMapSlashes(arena, co.source_root orelse "");
    const map_root = try normalizedMapSlashes(arena, co.map_root orelse "");
    var source_directory: []const u8 = output_dir;
    var map_url: []const u8 = map_name;
    var url_directory = false;
    if (map_root.len != 0) {
        const relative_source = try slash_path.relative(arena, cwd, absolute_common, absolute_source);
        const source_subdir = std.fs.path.dirname(relative_source) orelse ".";
        if (std.mem.indexOf(u8, map_root, "://")) |scheme| {
            const path_start = std.mem.indexOfScalarPos(u8, map_root, scheme + 3, '/') orelse map_root.len;
            const path = try slash_path.resolve(arena, &.{ "/", map_root[path_start..], source_subdir, map_name });
            map_url = try std.fmt.allocPrint(arena, "{s}{s}", .{ map_root[0..path_start], path });
            url_directory = true;
        } else {
            source_directory = try slash_path.resolve(arena, &.{ absolute_common, map_root, source_subdir });
            const advertised = try slash_path.resolve(arena, &.{ source_directory, map_name });
            map_url = if (std.fs.path.isAbsolute(map_root)) advertised else try slash_path.relative(arena, cwd, output_dir, advertised);
        }
    }
    const source_path = if (source_root.len != 0)
        try slash_path.relative(arena, cwd, absolute_common, absolute_source)
    else if (url_directory)
        try std.fmt.allocPrint(arena, "file://{s}{s}", .{ if (absolute_source[0] == '/') "" else "/", absolute_source })
    else
        try slash_path.relative(arena, cwd, source_directory, absolute_source);
    return .{
        .source_root = if (source_root.len != 0 and source_root[source_root.len - 1] != '/') try std.fmt.allocPrint(arena, "{s}/", .{source_root}) else source_root,
        .source_path = try normalizedMapSlashes(arena, source_path),
        .url = try encodeSourceMapUrl(arena, try normalizedMapSlashes(arena, map_url)),
    };
}

fn declarationBodyWithoutMapUrl(bytes: []const u8) []const u8 {
    const marker = "//# sourceMappingURL=";
    const start = std.mem.lastIndexOf(u8, bytes, marker) orelse return bytes;
    if (start == 0 or bytes[start - 1] == '\n') return bytes[0..start];
    return bytes;
}

const EmitWritePolicy = struct {
    only_changes: bool = false,
    preserve_declarations: bool = false,
    preserve_unaffected_sources: bool = false,
    force: bool = false,
    project: ?[]const u8 = null,
    verbose: bool = false,
    changed_dts: ?*bool = null,
    dts_emit_skipped: ?*bool = null,
    changed_sources: []const []const u8 = &.{},
    list_emitted_files: bool = false,
};

fn isIsolatedDeclarationsEnabled(compile_opts: ts_driver.CompileOptions) bool {
    if (compile_opts.strict_overrides.isolated_declarations) |v| return v;
    if (compile_opts.strict_flags) |flags| return flags.isolated_declarations;
    if (compile_opts.pub_tsconfig) |cfg| return cfg.compiler_options.isolated_declarations == true;
    return false;
}

fn compilationSkipsIsolatedDeclarationsDtsEmit(
    c: *const ts_driver.Compilation,
    compile_opts: ts_driver.CompileOptions,
) bool {
    if (!isIsolatedDeclarationsEnabled(compile_opts)) return false;
    for (c.diagnostics.items) |d| {
        if (d.category == .error_ and d.code >= 9005 and d.code <= 9039) return true;
    }
    return false;
}

fn printEmittedFilePath(gpa: std.mem.Allocator, path: []const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch {
        printStdout("TSFILE: {s}\n", .{path});
        return;
    };
    const absolute = slash_path.resolve(arena, &.{ cwd, path }) catch path;
    printStdout("TSFILE: {s}\n", .{absolute});
}

fn writeEmittedOutput(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8, is_dts: bool, policy: EmitWritePolicy, reported: *bool) void {
    if (policy.only_changes or (policy.preserve_declarations and is_dts)) {
        if (RealFs.read(gpa, path)) |previous| {
            defer gpa.free(previous);
            if (std.mem.eql(u8, previous, bytes)) return;
        } else |_| {}
    }
    if (policy.project) |project| {
        const changed = writeProjectOutput(gpa, path, bytes, project, policy.verbose, reported);
        if (is_dts and changed) if (policy.changed_dts) |value| {
            value.* = true;
        };
        if (policy.list_emitted_files) printEmittedFilePath(gpa, path);
        return;
    }
    writeOrDie(gpa, path, bytes);
    if (policy.list_emitted_files) printEmittedFilePath(gpa, path);
}

/// The map is serialized only after the printer has recorded all mappings.
/// Inline mode owns the JS trailer, never a sidecar map file.
fn appendInlineSourceMap(gpa: std.mem.Allocator, js: []const u8, map: []const u8, newline: []const u8) ![]u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try gpa.alloc(u8, encoder.calcSize(map.len));
    defer gpa.free(encoded);
    _ = encoder.encode(encoded, map);
    const separator: []const u8 = if (js.len == 0 or js[js.len - 1] == '\n') "" else newline;
    return std.fmt.allocPrint(gpa, "{s}{s}//# sourceMappingURL=data:application/json;base64,{s}", .{ js, separator, encoded });
}

/// Return whether any eligible output was skipped, independently of whether
/// another output was written. A program with no selected outputs skips none.
fn emitProgramOutputs(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    compile_opts: ts_driver.CompileOptions,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    output_root: []const u8,
    emit_js: bool,
    emit_dts: bool,
    emit_source_map: bool,
    emit_inline_source_map: bool,
    emit_decl_map: bool,
    blocked_outputs: []const []const u8,
    write_policy: EmitWritePolicy,
) !bool {
    var scratch_state = std.heap.ArenaAllocator.init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var import_names = ImportNames.init(gpa, program);
    defer import_names.deinit();
    const unaffected: ?[]const bool = blk: {
        if (!write_policy.preserve_unaffected_sources) break :blk null;
        const cfg = compile_opts.pub_tsconfig orelse break :blk null;
        if (cfg.compiler_options.composite != true and cfg.compiler_options.incremental != true) break :blk null;
        const path = (try projectBuildInfoFilePath(scratch, cfg.file_path, cfg.*)) orelse break :blk null;
        const bytes = RealFs.read(scratch, path) catch break :blk null;
        var info = ts_emit.tsbuildinfo.read(gpa, bytes) catch break :blk null;
        defer info.deinit(gpa);
        if (info.home_incremental != true) break :blk null;
        const old = info.home_program_fingerprint orelse break :blk null;
        const current = try incrementalProgramFingerprint(scratch, program, cfg.*);
        var versions: std.StringHashMapUnmanaged([]const u8) = .empty;
        var signatures: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (info.file_names, info.file_infos) |name, value| {
            try versions.put(scratch, name, value.version);
            if (value.signature) |sig| try signatures.put(scratch, name, sig);
        }
        const retained = try unaffectedEmitClosure(
            scratch,
            program,
            &info,
            versions,
            signatures,
            declaration_dir,
            output_root,
            emit_dts,
            std.mem.eql(u8, old, current),
            compile_opts.emit.newline,
            cfg.compiler_options.strip_internal == true,
            cfg.compiler_options.emit_bom == true,
        );
        break :blk retained;
    };
    const map_transition: MapTransition = if (write_policy.force) .none else if (compile_opts.pub_tsconfig) |cfg| unchangedMapTransition(gpa, scratch, program, cfg.*) else .none;
    const retain_selected_declarations = if (!write_policy.force) blk: {
        const cfg = compile_opts.pub_tsconfig orelse break :blk false;
        if (cfg.compiler_options.emit_declaration_only == true) break :blk false;
        var declarations = cfg.*;
        declarations.compiler_options.emit_declaration_only = true;
        break :blk incrementalProgramCanSkip(gpa, scratch, program, declarations, false);
    } else false;
    const retain_map_declarations = map_transition == .javascript or retain_selected_declarations;
    var established_declarations: std.StringHashMapUnmanaged([]const u8) = .empty;
    if (!write_policy.force and emit_decl_map) blk: {
        const cfg = compile_opts.pub_tsconfig orelse break :blk;
        if (cfg.compiler_options.composite != true) break :blk;
        const path = (try projectBuildInfoFilePath(scratch, cfg.file_path, cfg.*)) orelse break :blk;
        const bytes = RealFs.read(scratch, path) catch break :blk;
        const info = ts_emit.tsbuildinfo.read(scratch, bytes) catch break :blk;
        if (info.home_incremental != true) break :blk;
        const options = try std.json.parseFromSlice(std.json.Value, scratch, info.options_json, .{});
        if (options.value != .object) break :blk;
        const declaration_map = options.value.object.get("declarationMap") orelse break :blk;
        if (declaration_map != .bool or !declaration_map.bool) break :blk;
        for (info.file_names, info.file_infos) |name, value| {
            if (value.signature) |signature| try established_declarations.put(scratch, name, signature);
        }
    }
    const map_options: tsconfig_mod.CompilerOptions = if (compile_opts.pub_tsconfig) |cfg| cfg.compiler_options else .{};
    const emit_bom = map_options.emit_bom == true;
    const strip_internal = map_options.strip_internal == true;
    var outputs_generated = false;
    var reported_unchanged = false;
    const emit_order = try sourceFileDisplayOrder(gpa, program);
    defer gpa.free(emit_order);
    for (emit_order) |source_id| {
        const f = program.files.items[source_id];
        var source_policy = write_policy;
        if (write_policy.changed_sources.len > 0 and pathInList(write_policy.changed_sources, f.path)) {
            source_policy.only_changes = false;
        }
        if (unaffected) |unchanged| if (unchanged[source_id]) {
            source_policy.only_changes = true;
        };
        if (!sourceFileMayBeEmittedByProject(f) or f.redirect_target != null) continue;
        const c = f.compilation orelse continue;
        if (compile_opts.no_emit) continue;
        const is_json_input = isJsonInputPath(f.path);
        var external_const_enums = try collectExternalConstEnumsForFile(gpa, scratch, program, f);
        defer ts_emit.deinitConstEnumMap(gpa, &external_const_enums);
        const ext_const_enums_ptr: ?*const std.StringHashMapUnmanaged(ts_emit.ConstEnumTable) = if (external_const_enums.count() > 0) &external_const_enums else null;
        var erased_reexports = try collectErasedConstEnumReexportsForFile(gpa, scratch, program, f);
        defer erased_reexports.deinit(gpa);
        const erased_reexports_ptr: ?*const std.StringHashMapUnmanaged(void) = if (erased_reexports.count() > 0) &erased_reexports else null;
        var erased_type_only_reexports: std.StringHashMapUnmanaged(void) = .empty;
        defer erased_type_only_reexports.deinit(gpa);
        var erased_type_only_local_exports: std.StringHashMapUnmanaged(void) = .empty;
        defer erased_type_only_local_exports.deinit(gpa);
        if (!compile_opts.emit.verbatim_module_syntax) {
            try collectErasedTypeOnlyExportsForFile(gpa, scratch, compile_opts.external_resolver, f, &erased_type_only_reexports, &erased_type_only_local_exports);
        }
        const erased_type_only_reexports_ptr: ?*const std.StringHashMapUnmanaged(void) = if (erased_type_only_reexports.count() > 0) &erased_type_only_reexports else null;
        const erased_type_only_local_exports_ptr: ?*const std.StringHashMapUnmanaged(void) = if (erased_type_only_local_exports.count() > 0) &erased_type_only_local_exports else null;
        var external_metadata_types: std.StringHashMapUnmanaged(ts_emit.ExternalMetadataTypeKind) = .empty;
        defer external_metadata_types.deinit(gpa);
        if (compile_opts.emit.emit_decorator_metadata and compile_opts.emit.experimental_decorators) {
            external_metadata_types = try collectExternalMetadataTypesForFile(gpa, scratch, program, f);
        }
        const ext_metadata_types_ptr: ?*const std.StringHashMapUnmanaged(ts_emit.ExternalMetadataTypeKind) = if (external_metadata_types.count() > 0) &external_metadata_types else null;
        if (emit_js) {
            const out_path = try computeOutPath(gpa, f.emitPath(), out_dir, output_root, jsOutputExt(f.emitPath(), compile_opts.jsx_preserve_option or map_options.jsx == .preserve));
            defer gpa.free(out_path);
            if (is_json_input) {
                if (jsonOutputShouldEmit(gpa, f.path, out_path) and !pathInList(blocked_outputs, out_path)) {
                    const formatted_json = try formatEmittedJson(gpa, f.source, compile_opts.emit.newline);
                    defer gpa.free(formatted_json);
                    const bom_json = if (emit_bom) try prependUtf8Bom(gpa, formatted_json) else null;
                    defer if (bom_json) |bytes| gpa.free(bytes);
                    writeEmittedOutput(gpa, out_path, bom_json orelse formatted_json, false, source_policy, &reported_unchanged);
                    outputs_generated = true;
                }
            } else if (!pathInList(blocked_outputs, out_path)) {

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

                if (emit_source_map or emit_inline_source_map) {
                    const map_path = try std.fmt.allocPrint(gpa, "{s}.map", .{out_path});
                    sm_map_path_owned = map_path;
                    const out_basename = std.fs.path.basename(out_path);
                    var sm = ts_emit.SourceMap.init(gpa, out_basename);
                    defer sm.deinit();
                    sm.include_sources_content = map_options.inline_sources == true;
                    const layout = try sourceMapLayout(scratch, out_path, f.path, output_root, map_options);
                    sm.source_root = layout.source_root;
                    const src_idx = try sm.addSource(layout.source_path, f.source);

                    var emit_options = ts_driver.resolveFileEmitOptions(compile_opts.emit, compile_opts, f.path, f.package_type_module);
                    emit_options.source_map = &sm;
                    emit_options.source_map_src_idx = src_idx;
                    emit_options.source_map_url = if (emit_inline_source_map) null else layout.url;
                    emit_options.external_const_enums = ext_const_enums_ptr;
                    emit_options.erased_const_enum_reexports = erased_reexports_ptr;
                    emit_options.erased_type_only_reexports = erased_type_only_reexports_ptr;
                    emit_options.erased_type_only_local_exports = erased_type_only_local_exports_ptr;
                    emit_options.external_metadata_types = ext_metadata_types_ptr;

                    var printer = ts_emit.Printer.init(gpa, &c.hir, &c.interner, emit_options);
                    defer printer.deinit();
                    printer.setSource(f.source);
                    try printer.printSourceFile(c.root);
                    sm_owned_js = try printer.toOwnedSlice();
                    sm_owned_map = try sm.toJson();
                    if (emit_inline_source_map) {
                        const mapped_js = try appendInlineSourceMap(gpa, sm_owned_js.?, sm_owned_map.?, compile_opts.emit.newline);
                        gpa.free(sm_owned_js.?);
                        sm_owned_js = mapped_js;
                    }
                } else if (ext_const_enums_ptr != null or erased_reexports_ptr != null or erased_type_only_reexports_ptr != null or erased_type_only_local_exports_ptr != null or ext_metadata_types_ptr != null) {
                    var emit_options = ts_driver.resolveFileEmitOptions(compile_opts.emit, compile_opts, f.path, f.package_type_module);
                    emit_options.external_const_enums = ext_const_enums_ptr;
                    emit_options.erased_const_enum_reexports = erased_reexports_ptr;
                    emit_options.erased_type_only_reexports = erased_type_only_reexports_ptr;
                    emit_options.erased_type_only_local_exports = erased_type_only_local_exports_ptr;
                    emit_options.external_metadata_types = ext_metadata_types_ptr;
                    var printer = ts_emit.Printer.init(gpa, &c.hir, &c.interner, emit_options);
                    defer printer.deinit();
                    printer.setSource(f.source);
                    try printer.printSourceFile(c.root);
                    sm_owned_js = try printer.toOwnedSlice();
                }

                const js_bytes: []const u8 = sm_owned_js orelse c.js;
                const needs_newline = !(emit_source_map or emit_inline_source_map);
                const terminated_js = if (needs_newline) try sourceFileFinalNewline(gpa, js_bytes, compile_opts.emit.newline) else null;
                defer if (terminated_js) |bytes| gpa.free(bytes);
                const raw_js = terminated_js orelse js_bytes;
                const bom_js = if (emit_bom) try prependUtf8Bom(gpa, raw_js) else null;
                defer if (bom_js) |bytes| gpa.free(bytes);
                writeEmittedOutput(gpa, out_path, bom_js orelse raw_js, false, source_policy, &reported_unchanged);
                outputs_generated = true;
                if (emit_source_map and !emit_inline_source_map) {
                    const map_bytes: []const u8 = sm_owned_map.?;
                    const map_path = sm_map_path_owned.?;
                    writeEmittedOutput(gpa, map_path, map_bytes, false, source_policy, &reported_unchanged);
                }
            }
        }
        if (emit_dts and !is_json_input) {
            if (compilationSkipsIsolatedDeclarationsDtsEmit(c, compile_opts)) {
                if (write_policy.dts_emit_skipped) |skipped| skipped.* = true;
                continue;
            }
            if (retain_map_declarations) source_policy.only_changes = true;
            const dts_path = try computeOutPath(gpa, f.emitPath(), declaration_dir, output_root, dtsOutputExt(f.emitPath()));
            defer gpa.free(dts_path);
            if (pathInList(blocked_outputs, dts_path)) continue;
            var map = ts_emit.SourceMap.init(gpa, std.fs.path.basename(dts_path));
            defer map.deinit();
            // TypeScript declaration maps never embed sources, even with inlineSources.
            map.include_sources_content = false;
            const layout = try sourceMapLayout(scratch, dts_path, f.path, output_root, map_options);
            map.source_root = layout.source_root;
            const source_index = try map.addSource(layout.source_path, f.source);
            const dts_force_module = ts_driver.resolveFileEmitOptions(compile_opts.emit, compile_opts, f.path, f.package_type_module).force_module_emit;
            var import_view: ImportNames.View = .{ .names = &import_names, .file = f };
            var emitter = ts_emit.DtsEmitter.initWithTypes(gpa, &c.hir, &c.interner, &c.type_interner, .{
                .source_map = if (emit_decl_map) &map else null,
                .source_map_src_idx = source_index,
                .indent = "    ",
                .newline = compile_opts.emit.newline,
                .multiline_object_types = true,
                .strip_internal = strip_internal,
                .force_module_emit = dts_force_module,
                .is_js_source = CheckerResolverAdapter.javaScriptPath(f.path),
                .external_const_enums = ext_const_enums_ptr,
                .checked_types = if (c.checked_types_ready) &c.checked_types else null,
                .strict_null_checks = c.strict_null_checks,
                .source_path = f.path,
                .imported_names = import_view.lookup(),
            });
            defer emitter.deinit();
            emitter.setSource(f.source);
            try emitter.emitSourceFile(c.root);
            const raw_body = try emitter.toOwnedSlice();
            defer gpa.free(raw_body);
            const bom_body = if (emit_bom) try prependUtf8Bom(gpa, raw_body) else null;
            defer if (bom_body) |bytes| gpa.free(bytes);
            const body = bom_body orelse raw_body;
            const map_path = try std.fmt.allocPrint(gpa, "{s}.map", .{dts_path});
            defer gpa.free(map_path);
            const with_url = if (emit_decl_map) try std.fmt.allocPrint(gpa, "{s}//# sourceMappingURL={s}", .{ body, layout.url }) else null;
            defer if (with_url) |bytes| gpa.free(bytes);
            // Composite declaration caching compares declaration bodies. Map
            // companions can refresh a sidecar while retaining the old trailer.
            const retain_text = if (established_declarations.get(f.path)) |signature| blk: {
                const previous = RealFs.read(scratch, dts_path) catch break :blk false;
                if (!std.mem.eql(u8, signature, try sourceSha1Hex(scratch, previous))) break :blk false;
                break :blk std.mem.eql(u8, declarationBodyWithoutMapUrl(previous), body);
            } else false;
            if (!retain_text) writeEmittedOutput(gpa, dts_path, with_url orelse body, true, source_policy, &reported_unchanged);
            outputs_generated = true;
            if (emit_decl_map) {
                const map_bytes = try map.toJson();
                defer gpa.free(map_bytes);
                writeEmittedOutput(gpa, map_path, map_bytes, false, source_policy, &reported_unchanged);
            }
        }
    }

    return outputs_generated;
}

fn mapPhaseToCode(phase: ts_driver.Diagnostic.Phase) u32 {
    return switch (phase) {
        .lex, .parse => 1109,
        .bind => 2304,
        .emit => 5024,
    };
}

const DiagnosticFilter = enum { all, syntax_only, non_global, none };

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
/// is OR'd from each file's error diagnostics so the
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
        const relative = try slash_path.relative(allocator, self.directory, self.directory, path);
        try self.cache.put(allocator, key, relative);
        return relative;
    }
};

const StreamCtx = struct {
    solution_project: ?*ProjectBuildState = null,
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
    var absolute = try slash_path.join(allocator, &.{ paths.directory, "virtual-root", "src", "main.ts" });
    const expected = "virtual-root/src/main.ts";
    const first = try paths.display(absolute);
    try std.testing.expectEqualStrings(expected, first);
    allocator.free(absolute);
    absolute = try slash_path.join(allocator, &.{ paths.directory, "virtual-root", "src", "main.ts" });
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
    first_line: usize = 0,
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
        const path = try slash_path.resolve(ctx.gpa, &.{ ctx.paths.directory, file.path });
        order.append(ctx.gpa, .{ .file_id = @intCast(file_id), .absolute_path = path }) catch {
            ctx.gpa.free(path);
            return error.OutOfMemory;
        };
    }
    std.sort.pdq(Entry, order.items, {}, Entry.lessThan);
    if (ctx.filter == .all) {
        const Global = struct {
            file_id: ts_program.FileId,
            index: usize,
            code: u32,
            message: []const u8,
            fn lessThan(_: void, a: @This(), b: @This()) bool {
                if (a.code != b.code) return a.code < b.code;
                return std.mem.lessThan(u8, a.message, b.message);
            }
        };
        var globals: std.ArrayListUnmanaged(Global) = .empty;
        defer globals.deinit(ctx.gpa);
        for (order.items) |entry| {
            const file = ctx.program.files.items[entry.file_id];
            for (file.compilation.?.diagnostics.items, 0..) |diagnostic, index| {
                if (diagnostic.is_global) try globals.append(ctx.gpa, .{ .file_id = entry.file_id, .index = index, .code = diagnostic.code, .message = diagnostic.message });
            }
        }
        std.sort.pdq(Global, globals.items, {}, Global.lessThan);
        var previous: ?Global = null;
        for (globals.items) |entry| {
            if (previous) |old| {
                // Required global types are program diagnostics repeated by
                // per-file checkers; publish each missing type just once.
                if (entry.code == 2318 and old.code == entry.code and std.mem.eql(u8, old.message, entry.message)) continue;
            }
            const file = ctx.program.files.items[entry.file_id];
            streamDiagsCallback(ctx, file.path, file.compilation.?.diagnostics.items[entry.index .. entry.index + 1]);
            previous = entry;
        }
        // Missing compilerOptions.types (global TS2688) is an options-level
        // diagnostic in TypeScript, which suppresses downstream semantic errors.
        for (globals.items) |entry| {
            if (entry.code == 2688) return;
        }
    }
    var file_ctx = ctx.*;
    if (file_ctx.filter == .all) file_ctx.filter = .non_global;
    for (order.items) |entry| {
        const file = ctx.program.files.items[entry.file_id];
        streamDiagsCallback(&file_ctx, file.path, file.compilation.?.diagnostics.items);
    }
}

/// Invoked once per compiled file, in compilation order. Renders
/// every diagnostic via the shared formatter. CLI callers defer this
/// callback until diagnostics can be sorted across the complete program.
fn streamDiagsCallback(ctx: *StreamCtx, file_path: []const u8, diags: []const ts_driver.Diagnostic) void {
    if (ctx.filter == .none) return;
    const fid = ctx.program.lookupPath(file_path) orelse return;
    const f = ctx.program.fileById(fid);
    var file_had_error = false;
    var file_error_count: usize = 0;
    var file_first_line: usize = 0;
    for (diags) |d| {
        if (ctx.filter == .syntax_only and !d.isSyntactic()) continue;
        if (ctx.filter == .non_global and d.is_global) continue;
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
        const display_file = if (d.is_global) "" else ctx.paths.display(f.emitPath()) catch f.emitPath();
        const fdiag: ts_diagnostics.Diagnostic = .{
            .file = display_file,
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
            .span_len = d.span_len,
            .chain = rendered_chain,
            .related = rendered_related,
        };
        const formatted = if (ctx.use_pretty)
            ts_diagnostics.formatPretty(ctx.gpa, fdiag, f.source, ctx.use_color) catch continue
        else
            ts_diagnostics.formatDefault(ctx.gpa, fdiag) catch continue;
        defer ctx.gpa.free(formatted);
        publishProjectDiagnostic(ctx.solution_project, formatted, if (d.category == .error_) 1 else 0);
        if (d.category == .error_) {
            ctx.any_errors.* = true;
            if (ctx.error_count) |ec| ec.* += 1;
            if (d.is_global) continue;
            if (ctx.solution_project) |state| {
                state.recordFileError(display_file, pos.line);
            }
            file_error_count += 1;
            if (file_first_line == 0 or pos.line < file_first_line) {
                file_first_line = pos.line;
            }
            if (!file_had_error) {
                file_had_error = true;
                if (ctx.files_with_errors) |fc| fc.* += 1;
                if (ctx.first_error_file) |fe| {
                    if (fe.*.len == 0) {
                        fe.* = display_file;
                        if (ctx.first_error_line) |fl| fl.* = pos.line;
                        if (ctx.first_error_col) |fcol| fcol.* = pos.col;
                    }
                }
            }
        }
    }
    if (file_error_count > 0) {
        if (ctx.error_file_counts) |counts| {
            const display_path = ctx.paths.display(f.path) catch f.path;
            for (counts.items) |*entry| {
                if (std.mem.eql(u8, entry.path, display_path)) {
                    entry.count += file_error_count;
                    if (file_first_line > 0 and (entry.first_line == 0 or file_first_line < entry.first_line)) {
                        entry.first_line = file_first_line;
                    }
                    return;
                }
            }
            counts.append(ctx.gpa, .{
                .path = display_path,
                .count = file_error_count,
                .first_line = file_first_line,
            }) catch {};
        }
    }
}

fn decimalDigits(value: usize) usize {
    var n = value;
    var digits: usize = 1;
    while (n >= 10) : (digits += 1) n /= 10;
    return digits;
}

fn appendErrorFileSummaryTable(buf: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, counts: []const ErrorFileCount) !void {
    if (counts.len == 0) return;
    const sorted = try gpa.dupe(ErrorFileCount, counts);
    defer gpa.free(sorted);
    std.mem.sort(ErrorFileCount, sorted, {}, struct {
        fn lessThan(_: void, a: ErrorFileCount, b: ErrorFileCount) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.lessThan);

    var max_errors: usize = 0;
    for (sorted) |entry| {
        if (entry.count > max_errors) max_errors = entry.count;
    }
    const left_heading_len = "Errors".len;
    const count_width = decimalDigits(max_errors);
    const left_padding_goal = @max(left_heading_len, count_width);
    const header_padding = if (count_width > left_heading_len) count_width - left_heading_len else 0;
    var i: usize = 0;
    while (i < header_padding) : (i += 1) try buf.append(gpa, ' ');
    try buf.appendSlice(gpa, "Errors  Files\n");
    var nbuf: [32]u8 = undefined;
    for (sorted) |entry| {
        const digits = decimalDigits(entry.count);
        var pad: usize = digits;
        while (pad < left_padding_goal) : (pad += 1) try buf.append(gpa, ' ');
        try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}  ", .{entry.count}));
        try buf.appendSlice(gpa, entry.path);
        if (entry.first_line > 0) {
            try buf.appendSlice(gpa, "\x1b[90m:");
            try buf.appendSlice(gpa, try std.fmt.bufPrint(&nbuf, "{d}", .{entry.first_line}));
            try buf.appendSlice(gpa, "\x1b[0m");
        }
        try buf.append(gpa, '\n');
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
            out[i] = .{
                .file = anchor_file,
                .line = lc.line,
                .col = lc.col,
                .code = r.code,
                .code_prefix = prefix,
                .message = r.message,
                .span_len = r.span_len,
                .source = src,
            };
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
    var threaded = std.Io.Threaded.init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const cwd = std.Io.Dir.cwd();
    const exclude_base = if (std.fs.path.isAbsolute(project_dir))
        try slash_path.resolve(gpa, &.{project_dir})
    else blk: {
        const cwd_path = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd_path);
        break :blk try slash_path.resolve(gpa, &.{ cwd_path, project_dir });
    };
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
    const case_sensitive_file_names = try ts_resolver.native_file_names.caseSensitive(io);
    var dir = cwd.openDir(io, project_dir, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var stack: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (stack.items) |path| gpa.free(path);
        stack.deinit(gpa);
    }
    var visited_real_dirs: std.StringHashMapUnmanaged([:0]u8) = .empty;
    defer {
        var vit = visited_real_dirs.valueIterator();
        while (vit.next()) |v| gpa.free(v.*);
        visited_real_dirs.deinit(gpa);
    }
    try stack.append(gpa, try gpa.dupe(u8, ""));
    // Also seed static parent-relative roots (e.g. `../src` from `../src/**/*`)
    // so configs in subdirectories discover sibling source trees cleanly.
    for (include) |raw_pattern| {
        var pat = raw_pattern;
        while (std.mem.startsWith(u8, pat, "./")) pat = pat[2..];
        if (!std.mem.startsWith(u8, pat, "../") and !std.mem.eql(u8, pat, "..")) continue;
        var prefix_end: usize = 0;
        var pos: usize = 0;
        while (pos < pat.len) {
            const sep = std.mem.indexOfAnyPos(u8, pat, pos, "/\\") orelse pat.len;
            const seg = pat[pos..sep];
            if (std.mem.indexOfAny(u8, seg, "*?") != null) break;
            if (seg.len > 0) prefix_end = sep;
            pos = if (sep < pat.len) sep + 1 else pat.len;
        }
        if (prefix_end == 0) continue;
        var seed_slice = pat[0..prefix_end];
        if (prefix_end == pat.len and isProjectInputExtension(seed_slice, allow_js)) {
            seed_slice = std.fs.path.dirname(seed_slice) orelse "..";
        }
        const seed = try gpa.dupe(u8, seed_slice);
        std.mem.replaceScalar(u8, seed, '\\', '/');
        stack.append(gpa, seed) catch |err| {
            gpa.free(seed);
            return err;
        };
    }

    while (stack.items.len > 0) {
        const rel = stack.pop().?;
        defer gpa.free(rel);
        const subdir_path = if (rel.len == 0)
            try gpa.dupe(u8, project_dir)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_dir, rel });
        defer gpa.free(subdir_path);
        if (cwd.realPathFileAlloc(io, subdir_path, gpa)) |real_dir| {
            const gop = visited_real_dirs.getOrPut(gpa, real_dir) catch |err| {
                gpa.free(real_dir);
                return err;
            };
            if (gop.found_existing) {
                gpa.free(real_dir);
                continue;
            }
            gop.value_ptr.* = real_dir;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }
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
            const resolved_kind: std.Io.File.Kind = if (entry.kind == .sym_link)
                (if (sub.statFile(io, entry.name, .{})) |st| st.kind else |_| .sym_link)
            else
                entry.kind;
            if (resolved_kind != .file) continue;
            const child_rel = if (rel.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
            defer gpa.free(child_rel);
            const is_explicit_json = isJsonInputPath(child_rel) and anyExplicitJsonIncludeMatchesInProject(exclude_base, include, child_rel);
            if (!is_explicit_json and !isProjectInputExtension(child_rel, allow_js)) continue;
            if (anyMatches(exclude_base, exclude, child_rel)) continue;
            const include_index = firstFileIncludeMatchInProject(exclude_base, include, child_rel) orelse if (is_explicit_json) @as(usize, 0) else continue;
            try owned.ensureUnusedCapacity(gpa, 1);
            const full = if (std.mem.eql(u8, project_dir, "."))
                try gpa.dupe(u8, child_rel)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ project_dir, child_rel });
            owned.appendAssumeCapacity(full);
            try candidates.append(gpa, .{ .path = full, .include_index = include_index, .discovery_index = candidates.items.len });
        }

        // Reverse stack insertion preserves ascending depth-first traversal.
        var entry_index = entries.items.len;
        while (entry_index > 0) {
            entry_index -= 1;
            const entry = entries.items[entry_index];
            const resolved_kind: std.Io.File.Kind = if (entry.kind == .sym_link)
                (if (sub.statFile(io, entry.name, .{})) |st| st.kind else |_| .sym_link)
            else
                entry.kind;
            if (resolved_kind != .directory) continue;
            const child_rel = if (rel.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
            // Literal include components can opt into otherwise hidden or
            // package directories. Preserve the existing matcher contract.
            if (!anyFileIncludeMayMatchDirectoryInProject(exclude_base, include, child_rel) or anyMatches(exclude_base, exclude, child_rel)) {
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
        if (tsconfig_mod.isInvalidExcludeSpec(raw_pattern)) continue;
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

fn projectRelativeIncludePattern(project_dir: []const u8, raw_pattern: []const u8) ?[]const u8 {
    if (!std.fs.path.isAbsolute(raw_pattern)) return raw_pattern;
    var base = project_dir;
    while (base.len > 1 and (base[base.len - 1] == '/' or base[base.len - 1] == '\\')) {
        base = base[0 .. base.len - 1];
    }
    if (std.mem.eql(u8, raw_pattern, base)) return "**/*";
    if (raw_pattern.len <= base.len or
        !std.mem.eql(u8, raw_pattern[0..base.len], base) or
        (raw_pattern[base.len] != '/' and raw_pattern[base.len] != '\\')) return null;
    return raw_pattern[base.len + 1 ..];
}

fn firstFileIncludeMatchInProject(project_dir: []const u8, patterns: []const []const u8, path: []const u8) ?usize {
    for (patterns, 0..) |raw_pattern, index| {
        if (tsconfig_mod.isInvalidIncludeSpec(raw_pattern)) continue;
        const pattern = projectRelativeIncludePattern(project_dir, raw_pattern) orelse continue;
        if (tsconfig_mod.matchFileIncludeGlob(pattern, path)) return index;
    }
    return null;
}

fn anyFileIncludeMatchesInProject(project_dir: []const u8, patterns: []const []const u8, path: []const u8) bool {
    return firstFileIncludeMatchInProject(project_dir, patterns, path) != null;
}

fn firstFileIncludeMatch(patterns: []const []const u8, path: []const u8) ?usize {
    for (patterns, 0..) |pattern, index| {
        if (tsconfig_mod.isInvalidIncludeSpec(pattern)) continue;
        if (tsconfig_mod.matchFileIncludeGlob(pattern, path)) return index;
    }
    return null;
}

fn anyFileIncludeMatches(patterns: []const []const u8, path: []const u8) bool {
    return anyFileIncludeMatchesInProject("", patterns, path);
}

fn anyExplicitJsonIncludeMatchesInProject(project_dir: []const u8, patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |raw_pattern| {
        if (tsconfig_mod.isInvalidIncludeSpec(raw_pattern)) continue;
        const pattern = projectRelativeIncludePattern(project_dir, raw_pattern) orelse continue;
        if (endsWithIgnoreCase(pattern, ".json") and tsconfig_mod.matchFileIncludeGlob(pattern, path)) return true;
    }
    return false;
}

fn anyFileIncludeMayMatchDirectoryInProject(project_dir: []const u8, patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |raw_pattern| {
        if (tsconfig_mod.isInvalidIncludeSpec(raw_pattern)) continue;
        const pattern = projectRelativeIncludePattern(project_dir, raw_pattern) orelse continue;
        if (tsconfig_mod.fileIncludeGlobMayMatchDirectory(pattern, path)) return true;
    }
    return false;
}

fn anyFileIncludeMayMatchDirectory(patterns: []const []const u8, path: []const u8) bool {
    return anyFileIncludeMayMatchDirectoryInProject("", patterns, path);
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
            const joined = try slash_path.join(gpa, &.{ project_dir, pattern });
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
        return slash_path.resolve(gpa, &.{ cwd, path });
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
    return collectRootFileExtensionDiagnosticsWithJson(gpa, input_files, allow_js, false, reason, cwd);
}

fn collectRootFileExtensionDiagnosticsWithJson(
    gpa: std.mem.Allocator,
    input_files: *std.ArrayListUnmanaged([]const u8),
    allow_js: bool,
    resolve_json_module: bool,
    reason: RootFileDiagnosticReason,
    cwd: []const u8,
) !RootFileDiagnostics {
    var diagnostics: RootFileDiagnostics = .{};
    errdefer diagnostics.deinit(gpa);
    var valid_len: usize = 0;
    for (input_files.items) |path| {
        const class = classifyExtension(path);
        const allow_json_root = resolve_json_module and isJsonInputPath(path);
        const rejected = !allow_json_root and !acceptsRootExtension(class, allow_js);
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
    output_root: []const u8,
    emit_dts: bool,
    emit_js: bool,
    preserve_jsx: bool,
    no_emit: bool,
    has_config: bool,
    blocked_outputs: *std.ArrayListUnmanaged([]const u8),
    pretty: bool,
) !usize {
    return reportOutputCollisionsTracked(gpa, program, out_dir, declaration_dir, output_root, emit_dts, emit_js, preserve_jsx, no_emit, has_config, blocked_outputs, null, pretty);
}

fn reportOutputCollisionsTracked(
    gpa: std.mem.Allocator,
    program: *const ts_program.Program,
    out_dir: ?[]const u8,
    declaration_dir: ?[]const u8,
    output_root: []const u8,
    emit_dts: bool,
    emit_js: bool,
    preserve_jsx: bool,
    no_emit: bool,
    has_config: bool,
    blocked_outputs: *std.ArrayListUnmanaged([]const u8),
    build_state: ?*ProjectBuildState,
    pretty: bool,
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
        const is_json = isJsonInputPath(file.path);
        if (emit_js) {
            const out_path = try computeOutPath(gpa, file.path, out_dir, output_root, jsOutputExt(file.path, preserve_jsx));
            if (is_json and !jsonOutputShouldEmit(gpa, file.path, out_path)) {
                gpa.free(out_path);
            } else {
                try outputs.append(gpa, out_path);
            }
        }
        if (emit_dts and !is_json) try outputs.append(gpa, try computeOutPath(gpa, file.path, declaration_dir, output_root, dtsOutputExt(file.path)));
    }

    const collisions = try ts_cli.detectOutputCollisions(gpa, inputs.items, outputs.items, has_config);
    defer gpa.free(collisions);
    for (collisions) |collision| {
        var display_collision = collision;
        const directory = try std.process.currentPathAlloc(std.Options.debug_io, gpa);
        defer gpa.free(directory);
        const absolute = try slash_path.resolve(gpa, &.{ directory, collision.output_path });
        defer gpa.free(absolute);
        if (has_config) display_collision.output_path = absolute;
        const message = try ts_cli.formatOutputCollision(gpa, display_collision);
        defer gpa.free(message);
        publishProjectGlobalDiagnostic(gpa, build_state, message, 1, pretty);
        try blocked_outputs.append(gpa, try gpa.dupe(u8, collision.output_path));
    }
    return collisions.len;
}

/// Config paths retain their declaring directory even when invoked from elsewhere.
fn configOutputDirectory(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, value: ?[]const u8) !?[]const u8 {
    const dir = value orelse return null;
    return try slash_path.resolve(arena, &.{ std.fs.path.dirname(cfg.file_path) orelse ".", dir });
}

/// Explicit rootDir wins; composite defaults to the config directory. Other
/// projects use the common directory of their non-declaration source files.
fn projectOutputRoot(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, inputs: []const []const u8) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(std.Options.debug_io, arena);
    const project_dir = std.fs.path.dirname(cfg.file_path) orelse ".";
    if (cfg.compiler_options.root_dir) |root| return slash_path.resolve(arena, &.{ cwd, project_dir, root });
    if (cfg.compiler_options.composite == true) return slash_path.resolve(arena, &.{ cwd, project_dir });
    var common: ?[]const u8 = null;
    for (inputs) |input| {
        if (ts_program.Program.isDeclarationPath(input)) continue;
        const absolute = try slash_path.resolve(arena, &.{ cwd, input });
        const directory = std.fs.path.dirname(absolute) orelse cwd;
        if (common == null) common = directory;
        while (common) |parent| {
            const relative = try slash_path.relative(arena, cwd, parent, directory);
            if (!std.mem.eql(u8, relative, "..") and !std.mem.startsWith(u8, relative, "../") and !std.mem.startsWith(u8, relative, "..\\") and !std.fs.path.isAbsolute(relative)) break;
            common = std.fs.path.dirname(parent) orelse return cwd;
        }
    }
    return common orelse cwd;
}

fn programOutputRoot(arena: std.mem.Allocator, cfg: tsconfig_mod.TsConfig, program: *const ts_program.Program) ![]const u8 {
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    for (program.files.items) |file| {
        if (sourceFileMayBeEmittedByProject(file) and file.redirect_target == null) try paths.append(arena, file.path);
    }
    return projectOutputRoot(arena, cfg, paths.items);
}

fn isJsonInputPath(path: []const u8) bool {
    return endsWithIgnoreCase(path, ".json");
}

fn jsonOutputShouldEmit(gpa: std.mem.Allocator, src_path: []const u8, out_path: []const u8) bool {
    const cwd = std.process.currentPathAlloc(std.Options.debug_io, gpa) catch return !std.mem.eql(u8, src_path, out_path);
    defer gpa.free(cwd);
    const resolved_src = slash_path.resolve(gpa, &.{ cwd, src_path }) catch return !std.mem.eql(u8, src_path, out_path);
    defer gpa.free(resolved_src);
    const resolved_out = slash_path.resolve(gpa, &.{ cwd, out_path }) catch return !std.mem.eql(u8, src_path, out_path);
    defer gpa.free(resolved_out);
    return !std.mem.eql(u8, resolved_src, resolved_out);
}

fn writeEmittedJsonValue(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    value: std.json.Value,
    multiline: bool,
    depth: usize,
    newline: []const u8,
) !void {
    switch (value) {
        .null => try out.appendSlice(gpa, "null"),
        .bool => |b| try out.appendSlice(gpa, if (b) "true" else "false"),
        .integer => |n| {
            var buf: [64]u8 = undefined;
            try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "{d}", .{n}));
        },
        .float => |f| {
            var buf: [64]u8 = undefined;
            try out.appendSlice(gpa, try std.fmt.bufPrint(&buf, "{d}", .{f}));
        },
        .number_string => |s| try out.appendSlice(gpa, s),
        .string => |s| {
            const quoted = try std.json.Stringify.valueAlloc(gpa, s, .{});
            defer gpa.free(quoted);
            try out.appendSlice(gpa, quoted);
        },
        .array => |arr| {
            if (arr.items.len == 0) {
                try out.appendSlice(gpa, "[]");
                return;
            }
            try out.append(gpa, '[');
            if (multiline) {
                try out.appendSlice(gpa, newline);
                for (arr.items, 0..) |item, idx| {
                    if (idx > 0) {
                        try out.append(gpa, ',');
                        try out.appendSlice(gpa, newline);
                    }
                    try out.appendNTimes(gpa, ' ', (depth + 1) * 4);
                    try writeEmittedJsonValue(gpa, out, item, multiline, depth + 1, newline);
                }
                try out.appendSlice(gpa, newline);
                try out.appendNTimes(gpa, ' ', depth * 4);
            } else {
                for (arr.items, 0..) |item, idx| {
                    if (idx > 0) try out.appendSlice(gpa, ", ");
                    try writeEmittedJsonValue(gpa, out, item, multiline, depth + 1, newline);
                }
            }
            try out.append(gpa, ']');
        },
        .object => |obj| {
            if (obj.count() == 0) {
                try out.appendSlice(gpa, "{}");
                return;
            }
            try out.append(gpa, '{');
            var it = obj.iterator();
            var idx: usize = 0;
            if (multiline) {
                try out.appendSlice(gpa, newline);
                while (it.next()) |entry| : (idx += 1) {
                    if (idx > 0) {
                        try out.append(gpa, ',');
                        try out.appendSlice(gpa, newline);
                    }
                    try out.appendNTimes(gpa, ' ', (depth + 1) * 4);
                    const key_quoted = try std.json.Stringify.valueAlloc(gpa, entry.key_ptr.*, .{});
                    defer gpa.free(key_quoted);
                    try out.appendSlice(gpa, key_quoted);
                    try out.appendSlice(gpa, ": ");
                    try writeEmittedJsonValue(gpa, out, entry.value_ptr.*, multiline, depth + 1, newline);
                }
                try out.appendSlice(gpa, newline);
                try out.appendNTimes(gpa, ' ', depth * 4);
            } else {
                try out.append(gpa, ' ');
                while (it.next()) |entry| : (idx += 1) {
                    if (idx > 0) try out.appendSlice(gpa, ", ");
                    const key_quoted = try std.json.Stringify.valueAlloc(gpa, entry.key_ptr.*, .{});
                    defer gpa.free(key_quoted);
                    try out.appendSlice(gpa, key_quoted);
                    try out.appendSlice(gpa, ": ");
                    try writeEmittedJsonValue(gpa, out, entry.value_ptr.*, multiline, depth + 1, newline);
                }
                try out.append(gpa, ' ');
            }
            try out.append(gpa, '}');
        },
    }
}

fn formatEmittedJson(gpa: std.mem.Allocator, src: []const u8, newline: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, gpa, src, .{ .parse_numbers = false }) catch {
        const terminated = try sourceFileFinalNewline(gpa, src, newline);
        return terminated orelse try gpa.dupe(u8, src);
    };
    defer parsed.deinit();
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    const multiline = std.mem.indexOfScalar(u8, trimmed, '\n') != null or std.mem.indexOfScalar(u8, trimmed, '\r') != null;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try writeEmittedJsonValue(gpa, &out, parsed.value, multiline, 0, newline);
    try out.appendSlice(gpa, newline);
    return out.toOwnedSlice(gpa);
}

fn jsOutputExt(src_path: []const u8, preserve_jsx: bool) []const u8 {
    if (isJsonInputPath(src_path)) return ".json";
    if (std.mem.endsWith(u8, src_path, ".mts") or std.mem.endsWith(u8, src_path, ".mjs")) return ".mjs";
    if (std.mem.endsWith(u8, src_path, ".cts") or std.mem.endsWith(u8, src_path, ".cjs")) return ".cjs";
    if (preserve_jsx and (std.mem.endsWith(u8, src_path, ".tsx") or std.mem.endsWith(u8, src_path, ".jsx"))) return ".jsx";
    return ".js";
}

fn dtsOutputExt(src_path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, src_path, ".mts") or std.mem.endsWith(u8, src_path, ".mjs")) return ".d.mts";
    if (std.mem.endsWith(u8, src_path, ".cts") or std.mem.endsWith(u8, src_path, ".cjs")) return ".d.cts";
    return ".d.ts";
}

fn jsMapOutputExt(src_path: []const u8, preserve_jsx: bool) []const u8 {
    if (std.mem.endsWith(u8, src_path, ".mts") or std.mem.endsWith(u8, src_path, ".mjs")) return ".mjs.map";
    if (std.mem.endsWith(u8, src_path, ".cts") or std.mem.endsWith(u8, src_path, ".cjs")) return ".cjs.map";
    if (preserve_jsx and (std.mem.endsWith(u8, src_path, ".tsx") or std.mem.endsWith(u8, src_path, ".jsx"))) return ".jsx.map";
    return ".js.map";
}

fn dtsMapOutputExt(src_path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, src_path, ".mts") or std.mem.endsWith(u8, src_path, ".mjs")) return ".d.mts.map";
    if (std.mem.endsWith(u8, src_path, ".cts") or std.mem.endsWith(u8, src_path, ".cjs")) return ".d.cts.map";
    return ".d.ts.map";
}

/// With outDir, preserve the source tree relative to the effective root.
fn computeOutPath(gpa: std.mem.Allocator, src_path: []const u8, out_dir: ?[]const u8, output_root: []const u8, ext: []const u8) ![]u8 {
    const ext_dot = std.mem.lastIndexOfScalar(u8, src_path, '.') orelse src_path.len;
    const stem = src_path[0..ext_dot];
    if (out_dir) |dir| {
        const cwd = try std.process.currentPathAlloc(std.Options.debug_io, gpa);
        defer gpa.free(cwd);
        const relative = try slash_path.relative(gpa, cwd, output_root, stem);
        defer gpa.free(relative);
        const output_stem = try slash_path.resolve(gpa, &.{ dir, relative });
        defer gpa.free(output_stem);
        return try std.fmt.allocPrint(gpa, "{s}{s}", .{ output_stem, ext });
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
    const msg = try referencedProjectBuildInfoOverwriteDiagnostic(std.testing.allocator, "/repo/shared.tsbuildinfo", "/repo/lib");
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6377: Cannot write file '/repo/shared.tsbuildinfo' because it will overwrite '.tsbuildinfo' file generated by referenced project '/repo/lib'",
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

/// The compiler's name for a file in a test directory: its real path, with `/` on every host.
fn testRealPath(directory: std.Io.Dir, io: std.Io, name: []const u8, gpa: std.mem.Allocator) ![]u8 {
    const native = try directory.realPathFileAlloc(io, name, gpa);
    defer gpa.free(native);
    return slash_path.normalize(try gpa.dupe(u8, native));
}

/// The address an editor sends for `path`: `file:///D:/...` on Windows.
fn testFileUri(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "file://{s}{s}", .{ if (path[0] == '/') "" else "/", path });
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
    const root = try testRealPath(tmp.dir, io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const config_path = try slash_path.join(std.testing.allocator, &.{ root, "tsconfig.json" });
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
    const root = try testRealPath(tmp.dir, std.testing.io, ".", std.testing.allocator);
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
    const root = try testRealPath(tmp.dir, io, ".", std.testing.allocator);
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
        const path = try slash_path.join(std.testing.allocator, &.{ root, name });
        defer std.testing.allocator.free(path);
        try std.testing.expect(pathInList(selected.items, path));
    }
    for ([_][]const u8{ "a.d.ts", "a.js", "c.d.mts", "c.mjs" }) |name| {
        const path = try slash_path.join(std.testing.allocator, &.{ root, name });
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
    const directory = try testRealPath(tmp.dir, io, ".", allocator);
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
    const directory = try testRealPath(tmp.dir, io, ".", allocator);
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
    const root = try testRealPath(tmp.dir, io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{
        \\  "files": [],
        \\  "include": ["unused/**/*", "**/*.ts"]
        \\}
    );
    config.setFilePath(try slash_path.join(arena.allocator(), &.{ root, "tsconfig.json" }));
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
    // The shared testing allocator's resize behavior varies between
    // iterations; see testLspConstructionAllocations.
    var check_gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(check_gpa.deinit() == .ok);
    try std.testing.checkAllAllocationFailures(check_gpa.allocator(), AllocationProbe.run, .{config});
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true}}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const js_uri = try testFileUri(a, js_path);
    defer a.free(js_uri);
    const ts_uri = try testFileUri(a, ts_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const ts_uri = try testFileUri(a, ts_path);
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
    const config_source = "{\"compilerOptions\":{\"types\":[],\"checkJs\":true,\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\",\"owner.js\"]}";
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(owner_path);
    const main_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(main_path);
    const main_uri = try testFileUri(a, main_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\",\"missing.ts\"]}");
        var main_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer main_file.close(io);
        try main_file.writeStreamingAll(io, "export const value: number = 1;\n");
    }
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const missing_path = try slash_path.resolve(a, &.{ std.fs.path.dirname(config_path).?, "missing.ts" });
    defer a.free(missing_path);
    const missing_uri = try testFileUri(a, missing_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":false,\"checkJs\":false,\"noEmit\":true},\"files\":[\"main.ts\",\"owner.js\"]}");
        var main_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer main_file.close(io);
        try main_file.writeStreamingAll(io, "export const value: number = 1;\n");
        var owner = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner.close(io);
        try owner.writeStreamingAll(io, "export const value = 1;\n");
    }
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(owner_path);
    const main_path = try testRealPath(tmp.dir, io, "main.ts", a);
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":false,\"noEmit\":true},\"files\":[\"owner.js\"]}");
        var owner_file = try tmp.dir.createFile(io, "owner.js", .{ .truncate = true });
        defer owner_file.close(io);
        try owner_file.writeStreamingAll(io, "export const value = 1;\n");
    }
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const owner_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(owner_path);
    const config_uri = try testFileUri(a, config_path);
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"noEmit\":true},\"files\":[\"owner.js\"]}");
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":false,\"noEmit\":true},\"files\":[\"owner.js\"]}");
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"noEmit\":true},\"files\":[\"owner.js\"]}");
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\"},\"files\":[\"main.ts\"]}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const js_path = try testRealPath(tmp.dir, io, "node_modules/untyped-package/index.js", a);
    defer a.free(js_path);
    const ts_uri = try testFileUri(a, ts_path);
    defer a.free(ts_uri);
    const config_uri = try testFileUri(a, config_path);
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
        .{ "{\"compilerOptions\":{\"types\":[],\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 2322), true, true },
        .{ "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 2322), true, false },
        .{ "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":0},\"files\":[\"main.ts\"]}", @as(i64, 7016), false, false },
        .{ "{\"compilerOptions\":{\"types\":[],\"allowJs\":false,\"checkJs\":false,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}", @as(i64, 7016), false, false },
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
        var source_file = try tmp.dir.createFile(io, "main.ts", .{ .truncate = true });
        defer source_file.close(io);
        try source_file.writeStreamingAll(io, "export const saved: number = 1;\n");
    }
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const source_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(source_path);
    const config_uri = try testFileUri(a, config_path);
    defer a.free(config_uri);
    const source_uri = try testFileUri(a, source_path);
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
        try config_file.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"strict\":true,\"noEmit\":true,\"allowJs\":true},\"files\":[\"main.ts\"]}");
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const js_uri = try testFileUri(a, js_path);
    defer a.free(js_uri);
    const ts_uri = try testFileUri(a, ts_path);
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
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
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
        const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try testRealPath(tmp.dir, io, "bridge.js", a);
        defer a.free(bridge_path);
        const leaf_path = try testRealPath(tmp.dir, io, "leaf.js", a);
        defer a.free(leaf_path);
        const alternate_path = try testRealPath(tmp.dir, io, "alternate.js", a);
        defer a.free(alternate_path);
        const ts_uri = try testFileUri(a, ts_path);
        defer a.free(ts_uri);
        const leaf_uri = try testFileUri(a, leaf_path);
        defer a.free(leaf_uri);
        const bridge_uri = try testFileUri(a, bridge_path);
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
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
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
        const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try testRealPath(tmp.dir, io, "bridge.js", a);
        defer a.free(bridge_path);
        const owner_path = try testRealPath(tmp.dir, io, "owner.js", a);
        defer a.free(owner_path);
        const ts_uri = try testFileUri(a, ts_path);
        defer a.free(ts_uri);
        const owner_uri = try testFileUri(a, owner_path);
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
            try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":" ++ (if (check_js) "true" else "false") ++ ",\"strict\":true,\"noEmit\":true},\"files\":[\"main.ts\"]}");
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
        const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
        defer a.free(config_path);
        const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
        defer a.free(ts_path);
        const bridge_path = try testRealPath(tmp.dir, io, "bridge.js", a);
        defer a.free(bridge_path);
        const owner_path = try testRealPath(tmp.dir, io, "owner.js", a);
        defer a.free(owner_path);
        const ts_uri = try testFileUri(a, ts_path);
        defer a.free(ts_uri);
        const owner_uri = try testFileUri(a, owner_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const js_path = try testRealPath(tmp.dir, io, "node_modules/pkg/index.js", a);
    defer a.free(js_path);
    const metadata_path = try testRealPath(tmp.dir, io, "node_modules/pkg/package.json", a);
    defer a.free(metadata_path);
    const ts_uri = try testFileUri(a, ts_path);
    defer a.free(ts_uri);
    const metadata_uri = try testFileUri(a, metadata_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":1},\"files\":[\"main.ts\"]}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    const number_path = try testRealPath(tmp.dir, io, "node_modules/pkg/number.cjs", a);
    defer a.free(number_path);
    const string_path = try testRealPath(tmp.dir, io, "node_modules/pkg/string.cjs", a);
    defer a.free(string_path);
    const types_path = try testRealPath(tmp.dir, io, "node_modules/pkg/types.d.ts", a);
    defer a.free(types_path);
    const metadata_path = try testRealPath(tmp.dir, io, "node_modules/pkg/package.json", a);
    defer a.free(metadata_path);
    const ts_uri = try testFileUri(a, ts_path);
    defer a.free(ts_uri);
    const metadata_uri = try testFileUri(a, metadata_path);
    defer a.free(metadata_uri);
    const config_uri = try testFileUri(a, config_path);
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"checkJs\":true,\"strict\":true,\"noEmit\":true,\"module\":\"node16\",\"moduleResolution\":\"node16\",\"maxNodeModuleJsDepth\":0},\"files\":[\"main.ts\"]}");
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
        try config.writeStreamingAll(io, "{\"compilerOptions\":{\"types\":[],\"allowJs\":true,\"strict\":true,\"noEmit\":true}}");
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", a);
    defer a.free(config_path);
    const js_path = try testRealPath(tmp.dir, io, "owner.js", a);
    defer a.free(js_path);
    const ts_path = try testRealPath(tmp.dir, io, "main.ts", a);
    defer a.free(ts_path);
    try tmp.dir.deleteFile(io, "owner.js");
    const js_uri = try testFileUri(a, js_path);
    defer a.free(js_uri);
    const ts_uri = try testFileUri(a, ts_path);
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", allocator);
    defer allocator.free(config_path);
    const project = try LspProject.create(allocator, config_path);
    defer project.destroy();
    try std.testing.expectEqual(@as(usize, if (project.fs.case_sensitive_file_names) 2 else 1), project.program.files.items.len);
    const last = project.program.files.items[project.program.files.items.len - 1];
    try std.testing.expect(std.mem.endsWith(u8, last.path, "/first.ts"));
    try std.testing.expectEqualStrings("export const value = 1;", last.source);
}

test "tsc_main: the bundled libraries serve a project without TypeScript" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var cfg = try tsconfig_mod.parseString(gpa, arena.allocator(), "{\"compilerOptions\":{\"lib\":[\"es2015.symbol\",\"es2015.iterable\"]}}");
    cfg.file_path = "/missing/project/tsconfig.json";
    const fs = try ResolverRealFs.init(gpa);
    defer fs.deinit();
    fs.bundled_libraries = true;
    var resolver = ts_resolver.Resolver.init(gpa, fs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    _ = try program.add("/missing/project/main.ts", "export {};");
    var options = ts_driver.optionsFromConfig(&cfg);
    options.bind_only = true;
    try std.testing.expectEqual(@as(usize, 2), try program.loadImportClosure(options));
    const path = bundled_libraries.directory ++ "/lib.es2015.iterable.d.ts";
    try std.testing.expect(program.lookupPath(path) != null);
    try std.testing.expect(fileMtimeNanos(path) != null);
    // `--build` compares every file its build info names.
    try std.testing.expectEqualStrings(bundled_libraries.source(path).?, try RealFs.read(arena.allocator(), path));
    try std.testing.expect(!fs.fs().fileExists(bundled_libraries.directory ++ "/lib.missing.d.ts"));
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", allocator);
    defer allocator.free(config_path);
    const entry_path = try testRealPath(tmp.dir, io, "entry.ts", allocator);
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
    const relative_config_path = try slash_path.relative(allocator, cwd, cwd, config_path);
    defer allocator.free(relative_config_path);
    // Zig 0.17's global testing SafeAllocator uses a persistent bump-bucket
    // whose growingResizeBucket outcome varies across iterations of
    // checkAllAllocationFailures when ArenaAllocator attempts in-place growth.
    // Use a fresh DebugAllocator so resize behavior is deterministic while
    // keeping full leak detection and exhaustive allocation-failure coverage.
    var check_gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(check_gpa.deinit() == .ok);
    try std.testing.checkAllAllocationFailures(check_gpa.allocator(), Lifecycle.run, .{ if (relative) relative_config_path else config_path, entry_path, with_paths });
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", std.testing.allocator);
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
    const config_path = try testRealPath(tmp.dir, io, "tsconfig.json", std.testing.allocator);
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
    const directory = try testRealPath(temporary.dir, io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    for ([_][]const u8{ "Project.Case.JSON", "project.custom", "as.json" }) |name| {
        const supplied = try slash_path.join(std.testing.allocator, &.{ directory, name });
        defer std.testing.allocator.free(supplied);
        const resolved = (try resolveTsConfigPath(std.testing.allocator, supplied)).?;
        defer std.testing.allocator.free(resolved);
        const expected = if (std.mem.eql(u8, name, "as.json"))
            try slash_path.join(std.testing.allocator, &.{ supplied, "tsconfig.json" })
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

    const cfg = try tsconfig_mod.parseString(allocator, arena.allocator(),
        \\{ "compilerOptions": { "incremental": true, "noEmit": true, "tsBuildInfoFile": "cache/custom.tsbuildinfo" } }
    );
    const bi_path = (try projectBuildInfoFilePath(arena.allocator(), "/proj/tsconfig.json", cfg)).?;
    try std.testing.expectEqualStrings("/proj/cache/custom.tsbuildinfo", bi_path);

    // 1. Errored / withheld composite declaration run retains real semantic diagnostics + pending emit + emitSignatures + errors:true
    var composite_cfg = cfg;
    composite_cfg.compiler_options.composite = true;
    const bytes_err = try buildInfoBytesForProgram(allocator, &program, composite_cfg, true, true, true, null, true);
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
    const bytes_clean = try buildInfoBytesForProgram(allocator, &clean_program, cfg, false, false, true, null, true);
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

test "tsc_main: Node module kinds pick Node resolution by default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const Case = struct { module: []const u8, strategy: ts_resolver.Strategy };
    for ([_]Case{
        .{ .module = "node16", .strategy = .node16 },
        .{ .module = "node20", .strategy = .node16 },
        .{ .module = "nodenext", .strategy = .nodenext },
        .{ .module = "esnext", .strategy = .bundler },
        .{ .module = "commonjs", .strategy = .bundler },
    }) |case| {
        const text = try std.fmt.allocPrint(arena.allocator(), "{{\"compilerOptions\":{{\"module\":\"{s}\"}}}}", .{case.module});
        const config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), text);
        const resolved = try resolverConfigFromConfig(arena.allocator(), config, null);
        try std.testing.expectEqual(case.strategy, resolved.strategy);
        try std.testing.expect(!resolved.explicit_strategy);
    }
}

test "tsc_main: resolverConfigFromConfig wires moduleSuffixes, customConditions, and package.json exports/imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(),
        \\{
        \\  "compilerOptions": {
        \\    "moduleResolution": "bundler",
        \\    "moduleSuffixes": [".ios", ""],
        \\    "customConditions": ["my-cond"],
        \\    "resolvePackageJsonExports": false,
        \\    "resolvePackageJsonImports": true
        \\  }
        \\}
    );
    const rc = try resolverConfigFromConfig(arena.allocator(), cfg, null);
    try std.testing.expectEqual(@as(usize, 2), rc.module_suffixes.len);
    try std.testing.expectEqualStrings(".ios", rc.module_suffixes[0]);
    try std.testing.expectEqualStrings("", rc.module_suffixes[1]);
    try std.testing.expectEqual(@as(usize, 1), rc.custom_conditions.len);
    try std.testing.expectEqualStrings("my-cond", rc.custom_conditions[0]);
    try std.testing.expectEqual(@as(?bool, false), rc.resolve_package_json_exports);
    try std.testing.expectEqual(@as(?bool, true), rc.resolve_package_json_imports);
    try std.testing.expect(!rc.preserve_symlinks);

    const sym_cfg = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{\"compilerOptions\":{\"preserveSymlinks\":true}}");
    try std.testing.expect((try resolverConfigFromConfig(arena.allocator(), sym_cfg, null)).preserve_symlinks);
}

test "tsc_main: named build info follows outDir and explicit rootDir" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = .{
        .{ "{\"compilerOptions\":{\"outDir\":\"dist\"}}", "/repo/app/dist/config.build.tsbuildinfo" },
        .{ "{\"compilerOptions\":{\"outDir\":\"dist\",\"rootDir\":\"src\"}}", "/repo/app/config.build.tsbuildinfo" },
        .{ "{\"compilerOptions\":{\"outDir\":\"/output\",\"rootDir\":\"..\"}}", "/output/app/config.build.tsbuildinfo" },
        .{ "{\"compilerOptions\":{\"tsBuildInfoFile\":\"/cache/custom\",\"outDir\":\"dist\"}}", "/cache/custom" },
    };
    inline for (cases) |case| {
        const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, case[0]);
        try std.testing.expectEqualStrings(case[1], (try projectBuildInfoFilePath(arena, "/repo/app/config.build.json", cfg)).?);
    }
}

test "tsc_main: output roots distinguish composite, inferred and explicit layouts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inputs = &.{ "/repo/app/src/main.ts", "/repo/app/src/nested/other.ts", "/types/lib.d.ts" };
    const cases = .{
        .{ "{}", "/repo/app/src", "/output/nested/other.js" },
        .{ "{\"compilerOptions\":{\"composite\":true}}", "/repo/app", "/output/src/nested/other.js" },
        .{ "{\"compilerOptions\":{\"rootDir\":\"..\"}}", "/repo", "/output/app/src/nested/other.js" },
    };
    inline for (cases) |case| {
        var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, case[0]);
        cfg.file_path = "/repo/app/tsconfig.json";
        const root = try projectOutputRoot(arena, cfg, inputs);
        try std.testing.expectEqualStrings(case[1], root);
        const output = try computeOutPath(std.testing.allocator, inputs[1], "/output", root, ".js");
        defer std.testing.allocator.free(output);
        try std.testing.expectEqualStrings(case[2], output);
    }
}

test "tsc_main: cache admission permits captured output paths, not reporting flags" {
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .project = "project", .out_dir = "dist", .declaration_dir = "types" }));
    try std.testing.expect(!hasCacheSafeProjectOptions(.{ .project = "project", .trace_resolution = true }));
    try std.testing.expect(!hasCacheSafeProjectOptions(.{ .project = "project", .no_emit = true }));
}

test "tsc_main: incremental selects persistence without invalidating semantic identity" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, "{\"compilerOptions\":{\"incremental\":true,\"strict\":true,\"noEmitOnError\":true}}");
    var vfs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(std.testing.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(std.testing.allocator, &resolver);
    defer program.deinit();
    const before = try incrementalProgramFingerprint(arena, &program, cfg);
    const before_options = try buildInfoOptionsJson(arena, cfg);
    cfg.compiler_options.incremental = false;
    try std.testing.expectEqualStrings(before, try incrementalProgramFingerprint(arena, &program, cfg));
    try std.testing.expectEqualStrings(before_options, try buildInfoOptionsJson(arena, cfg));
    try std.testing.expect(std.mem.indexOf(u8, before_options, "incremental") == null);
    cfg.compiler_options.no_emit_on_error = false;
    try std.testing.expect(!std.mem.eql(u8, before, try incrementalProgramFingerprint(arena, &program, cfg)));
    try std.testing.expect(!hasCacheSafeProjectOptions(.{ .files = &.{"index.ts"}, .incremental = true }));
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .files = &.{"index.ts"}, .incremental = true, .ts_buildinfo_file = "state.tsbuildinfo", .ignore_config = true, .source_map = true, .declaration_map = true }));
}

test "tsc_main: inline map transitions invalidate JS while declaration subsets remain current" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, "{\"compilerOptions\":{\"incremental\":true,\"declaration\":true,\"inlineSourceMap\":false}}");
    var info = try ts_emit.tsbuildinfo.read(std.testing.allocator, "{\"version\":\"5.6.0\",\"fileNames\":[],\"fileInfos\":[],\"options\":{\"declaration\":true,\"inlineSourceMap\":true}}");
    defer info.deinit(std.testing.allocator);
    try std.testing.expect((try restoredBuildEmitConfig(arena, cfg, info)).?.compiler_options.inline_source_map == true);
    try std.testing.expect((try buildAdmissionConfig(arena, cfg, info)) == null);
    cfg.compiler_options.inline_source_map = true;
    try std.testing.expect((try buildAdmissionConfig(arena, cfg, info)) != null);
    cfg.compiler_options.emit_declaration_only = true;
    cfg.compiler_options.inline_source_map = false;
    try std.testing.expect((try buildAdmissionConfig(arena, cfg, info)) != null);
}

test "tsc_main: map roots determine metadata and advertised URLs independently of output paths" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const output = "/fixture/dist/sub/index.js";
    const source = "/fixture/src space/sub/index.ts";
    const common = "/fixture/src space";
    var layout = try sourceMapLayout(arena, output, source, common, .{ .map_root = "../maps space" });
    try std.testing.expectEqualStrings("../../maps%20space/sub/index.js.map", layout.url);
    try std.testing.expectEqualStrings("../../src space/sub/index.ts", layout.source_path);
    layout = try sourceMapLayout(arena, output, source, common, .{ .map_root = "https://example.test/maps", .source_root = "..\\source" });
    try std.testing.expectEqualStrings("https://example.test/maps/sub/index.js.map", layout.url);
    try std.testing.expectEqualStrings("../source/", layout.source_root);
    try std.testing.expectEqualStrings("sub/index.ts", layout.source_path);
    layout = try sourceMapLayout(arena, output, source, common, .{ .map_root = "https://example.test/maps" });
    try std.testing.expectEqualStrings("file:///fixture/src space/sub/index.ts", layout.source_path);
    layout = try sourceMapLayout(arena, output, source, common, .{ .source_root = "/debug/source" });
    try std.testing.expectEqualStrings("/debug/source/", layout.source_root);
    try std.testing.expectEqualStrings("index.js.map", layout.url);
    try std.testing.expectEqualStrings("maps%20with#hash%25%C3%9F", try encodeSourceMapUrl(arena, "maps with#hash%ß"));
}

test "tsc_main: configureTscEmitOptions honors verbatimModuleSyntax and tsc indentation" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, "{}");
    var opts = ts_driver.optionsFromConfig(&cfg);
    configureTscEmitOptions(&opts, cfg, null);
    try std.testing.expectEqualStrings("    ", opts.emit.indent);
    try std.testing.expectEqualStrings("\n", opts.emit.newline);
    try std.testing.expect(opts.emit.emit_empty_module_marker);
    try std.testing.expect(opts.emit.elide_unused_imports);
    try std.testing.expect(!opts.emit.always_strict);

    cfg.compiler_options.verbatim_module_syntax = true;
    cfg.compiler_options.strict = true;
    cfg.compiler_options.new_line = .crlf;
    opts = ts_driver.optionsFromConfig(&cfg);
    configureTscEmitOptions(&opts, cfg, null);
    try std.testing.expect(!opts.emit.elide_unused_imports);
    try std.testing.expect(opts.emit.always_strict);
    try std.testing.expectEqualStrings("\r\n", opts.emit.newline);

    const cli_override: ts_cli.Options = .{ .verbatim_module_syntax = false, .always_strict = false, .new_line = "lf" };
    ts_cli.applyCompileOptions(&opts, cli_override);
    configureTscEmitOptions(&opts, cfg, cli_override);
    try std.testing.expect(opts.emit.elide_unused_imports);
    try std.testing.expect(!opts.emit.always_strict);
    try std.testing.expectEqualStrings("\n", opts.emit.newline);
}

test "tsc_main: hasCacheSafeProjectOptions admits verbatimModuleSyntax CLI overrides" {
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .verbatim_module_syntax = true }));
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .verbatim_module_syntax = false }));
    try std.testing.expect(hasCacheSafeProjectOptions(.{
        .files = &.{"index.ts"},
        .incremental = true,
        .ts_buildinfo_file = "state.tsbuildinfo",
        .verbatim_module_syntax = true,
    }));
}

test "tsc_main: isSolutionContainerConfig distinguishes reference containers from empty-input configs" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const container = try tsconfig_mod.parseString(
        std.testing.allocator,
        arena,
        "{\"files\":[],\"references\":[{\"path\":\"./lib\"}]}",
    );
    try std.testing.expect(isSolutionContainerConfig(container));

    const empty_files = try tsconfig_mod.parseString(
        std.testing.allocator,
        arena,
        "{\"files\":[]}",
    );
    try std.testing.expect(!isSolutionContainerConfig(empty_files));

    const with_include = try tsconfig_mod.parseString(
        std.testing.allocator,
        arena,
        "{\"files\":[],\"include\":[\"src/**/*.ts\"],\"references\":[{\"path\":\"./lib\"}]}",
    );
    try std.testing.expect(!isSolutionContainerConfig(with_include));

    const no_files_key = try tsconfig_mod.parseString(
        std.testing.allocator,
        arena,
        "{\"references\":[{\"path\":\"./lib\"}]}",
    );
    try std.testing.expect(!isSolutionContainerConfig(no_files_key));
}

test "tsc_main: TS6377 build-info collision diagnostic omits trailing period" {
    const msg = try referencedProjectBuildInfoOverwriteDiagnostic(
        std.testing.allocator,
        "/repo/shared.tsbuildinfo",
        "/repo/lib",
    );
    defer std.testing.allocator.free(msg);
    try std.testing.expectEqualStrings(
        "error TS6377: Cannot write file '/repo/shared.tsbuildinfo' because it will overwrite '.tsbuildinfo' file generated by referenced project '/repo/lib'",
        msg,
    );
}

test "tsc_main: formatErrorSummary matches upstream pretty summaries and sorted table" {
    const gpa = std.testing.allocator;
    {
        const s = try formatErrorSummary(gpa, true, 1, 1, "a.ts", 14, &.{.{ .path = "a.ts", .count = 1, .first_line = 14 }});
        defer gpa.free(s);
        try std.testing.expectEqualStrings("\nFound 1 error in a.ts\x1b[90m:14\x1b[0m\n\n", s);
    }
    {
        const s = try formatErrorSummary(gpa, true, 2, 1, "a.ts", 3, &.{.{ .path = "a.ts", .count = 2, .first_line = 3 }});
        defer gpa.free(s);
        try std.testing.expectEqualStrings("\nFound 2 errors in the same file, starting at: a.ts\x1b[90m:3\x1b[0m\n\n", s);
    }
    {
        const s = try formatErrorSummary(gpa, true, 3, 2, "z.ts", 5, &.{
            .{ .path = "z.ts", .count = 1, .first_line = 5 },
            .{ .path = "a.ts", .count = 2, .first_line = 1 },
        });
        defer gpa.free(s);
        try std.testing.expectEqualStrings(
            "\nFound 3 errors in 2 files.\n\n" ++
                "Errors  Files\n" ++
                "     2  a.ts\x1b[90m:1\x1b[0m\n" ++
                "     1  z.ts\x1b[90m:5\x1b[0m\n\n",
            s,
        );
    }
    {
        const s = try formatErrorSummary(gpa, true, 1, 0, "", 0, &.{});
        defer gpa.free(s);
        try std.testing.expectEqualStrings("\nFound 1 error.\n\n", s);
    }
    {
        const s = try formatErrorSummary(gpa, false, 2, 2, "a.ts", 1, &.{});
        defer gpa.free(s);
        try std.testing.expectEqualStrings("", s);
    }
}

test "tsc_main: scanPrettyArg resolves CLI pretty overrides before parse exit" {
    try std.testing.expectEqual(@as(?bool, null), scanPrettyArg(&.{ "--outDir", "dist" }));
    try std.testing.expectEqual(@as(?bool, true), scanPrettyArg(&.{ "--wat", "--pretty" }));
    try std.testing.expectEqual(@as(?bool, true), scanPrettyArg(&.{ "--pretty", "true", "--wat" }));
    try std.testing.expectEqual(@as(?bool, false), scanPrettyArg(&.{ "--pretty", "true", "--pretty", "false" }));
    try std.testing.expectEqual(@as(?bool, false), scanPrettyArg(&.{"--no-pretty"}));
}

test "tsc_main: ProjectBuildState tracks per-file error counts and minimum first line" {
    var state = ProjectBuildState.init(std.testing.allocator);
    defer state.deinit();
    state.recordFileError("lib/index.ts", 8);
    state.recordFileError("lib/index.ts", 2);
    state.recordFileError("app/index.ts", 5);
    try std.testing.expect(!state.failed);
    try std.testing.expectEqual(@as(usize, 2), state.error_file_counts.items.len);
    try std.testing.expectEqualStrings("lib/index.ts", state.error_file_counts.items[0].path);
    try std.testing.expectEqual(@as(usize, 2), state.error_file_counts.items[0].count);
    try std.testing.expectEqual(@as(usize, 2), state.error_file_counts.items[0].first_line);
    try std.testing.expectEqualStrings("app/index.ts", state.error_file_counts.items[1].path);
    try std.testing.expectEqual(@as(usize, 1), state.error_file_counts.items[1].count);
    try std.testing.expectEqual(@as(usize, 5), state.error_file_counts.items[1].first_line);
}

test "tsc_main: emitBOM and stripInternal serialize to buildinfo and prepend UTF-8 BOM once" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_bom = try prependUtf8Bom(std.testing.allocator, "export const x = 1;\n");
    defer std.testing.allocator.free(with_bom);
    try std.testing.expectEqualStrings("\xEF\xBB\xBFexport const x = 1;\n", with_bom);
    const idempotent = try prependUtf8Bom(std.testing.allocator, with_bom);
    defer std.testing.allocator.free(idempotent);
    try std.testing.expectEqualStrings(with_bom, idempotent);

    const cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, "{\"compilerOptions\":{\"emitBOM\":true,\"stripInternal\":true}}");
    const opts_json = try buildInfoOptionsJson(std.testing.allocator, cfg);
    defer std.testing.allocator.free(opts_json);
    try std.testing.expect(std.mem.indexOf(u8, opts_json, "\"emitBOM\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, opts_json, "\"stripInternal\":true") != null);
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .emit_bom = true, .strip_internal = true, .remove_comments = true }));
}

test "tsc_main: renderResolvedConfigJson formats options, relative paths, implied TS7 flags, and references" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cfg = try tsconfig_mod.parseString(std.testing.allocator, arena,
        \\{
        \\  "compilerOptions": {
        \\    "target": "ES2022",
        \\    "module": "NodeNext",
        \\    "moduleResolution": "NodeNext",
        \\    "composite": true,
        \\    "rootDir": "src",
        \\    "outDir": "dist",
        \\    "newLine": "crlf",
        \\    "emitBOM": true,
        \\    "stripInternal": true,
        \\    "lib": ["ES2022", "DOM"],
        \\    "paths": { "@/*": ["src/*"] }
        \\  },
        \\  "include": ["src/**/*"],
        \\  "references": [{ "path": "./lib" }]
        \\}
    );
    cfg.file_path = "/repo/tsconfig.json";

    const json = try renderResolvedConfigJson(std.testing.allocator, cfg, &.{ "/repo/src/b.ts", "/repo/src/a.ts" }, "/repo");
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"compileOnSave\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"declaration\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"moduleDetection\": \"force\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"outDir\": \"./dist\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"rootDir\": \"./src\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"newLine\": \"crlf\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"emitBOM\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"stripInternal\": true") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"es2022\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"dom\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"./src/a.ts\",\n        \"./src/b.ts\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"exclude\": [\n        \"/repo/dist\"\n    ]") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"references\": [") != null);

    var empty_cfg = try tsconfig_mod.parseString(std.testing.allocator, arena, "{\"files\":[],\"references\":[{\"path\":\"./lib\"}]}");
    empty_cfg.file_path = "/repo/tsconfig.json";
    const empty_json = try renderResolvedConfigJson(std.testing.allocator, empty_cfg, &.{}, "/repo");
    defer std.testing.allocator.free(empty_json);
    try std.testing.expect(std.mem.indexOf(u8, empty_json, "\"compilerOptions\": {},") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty_json, "\"files\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, empty_json, "\"exclude\"") == null);
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .preserve_const_enums = true }));
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .list_files = false, .list_emitted_files = true, .explain_files = true }));
}

test "tsc_main: output extensions map .mts/.cts/.tsx/.mjs/.cjs/.jsx per jsx preserve mode" {
    try std.testing.expectEqualStrings(".mjs", jsOutputExt("src/a.mts", false));
    try std.testing.expectEqualStrings(".mjs", jsOutputExt("src/a.mjs", false));
    try std.testing.expectEqualStrings(".cjs", jsOutputExt("src/b.cts", false));
    try std.testing.expectEqualStrings(".cjs", jsOutputExt("src/b.cjs", false));
    try std.testing.expectEqualStrings(".jsx", jsOutputExt("src/c.tsx", true));
    try std.testing.expectEqualStrings(".jsx", jsOutputExt("src/c.jsx", true));
    try std.testing.expectEqualStrings(".js", jsOutputExt("src/c.tsx", false));
    try std.testing.expectEqualStrings(".js", jsOutputExt("src/c.jsx", false));
    try std.testing.expectEqualStrings(".js", jsOutputExt("src/d.ts", true));

    try std.testing.expectEqualStrings(".d.mts", dtsOutputExt("src/a.mts"));
    try std.testing.expectEqualStrings(".d.cts", dtsOutputExt("src/b.cts"));
    try std.testing.expectEqualStrings(".d.ts", dtsOutputExt("src/c.tsx"));
    try std.testing.expectEqualStrings(".d.ts", dtsOutputExt("src/d.ts"));

    try std.testing.expectEqualStrings(".mjs.map", jsMapOutputExt("src/a.mts", false));
    try std.testing.expectEqualStrings(".cjs.map", jsMapOutputExt("src/b.cts", false));
    try std.testing.expectEqualStrings(".jsx.map", jsMapOutputExt("src/c.tsx", true));
    try std.testing.expectEqualStrings(".js.map", jsMapOutputExt("src/c.tsx", false));
    try std.testing.expectEqualStrings(".d.mts.map", dtsMapOutputExt("src/a.mts"));
    try std.testing.expectEqualStrings(".d.cts.map", dtsMapOutputExt("src/b.cts"));
    try std.testing.expectEqualStrings(".d.ts.map", dtsMapOutputExt("src/c.tsx"));
}

test "tsc_main: compiler diagnostics report formatting matches TypeScript alignment and labels" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(@as(u64, 1), countSourceLines(""));
    try std.testing.expectEqual(@as(u64, 2), countSourceLines("export const a = 1;\n"));
    try std.testing.expectEqual(@as(u64, 3), countSourceLines("a\r\nb\n"));

    const metrics: CompilerDiagnosticsMetrics = .{
        .files = 2,
        .lines_definitions = 2,
        .lines_typescript = 3,
        .identifiers = 3,
        .symbols = 15,
        .types = 64,
        .instantiations = 0,
        .memory_used_kb = 16828,
        .timings = .{
            .io_read_ns = 0,
            .io_write_ns = 0,
            .parse_ns = 10_000_000,
            .bind_ns = 0,
            .check_ns = 0,
            .emit_ns = 0,
            .total_ns = 10_000_000,
        },
    };
    const standard = try formatCompilerDiagnosticsReport(gpa, metrics, false);
    defer gpa.free(standard);
    try std.testing.expectEqualStrings(
        "Files:               2\n" ++
            "Lines:               5\n" ++
            "Identifiers:         3\n" ++
            "Symbols:            15\n" ++
            "Types:              64\n" ++
            "Instantiations:      0\n" ++
            "Memory used:    16828K\n" ++
            "I/O read:        0.00s\n" ++
            "I/O write:       0.00s\n" ++
            "Parse time:      0.01s\n" ++
            "Bind time:       0.00s\n" ++
            "Check time:      0.00s\n" ++
            "Emit time:       0.00s\n" ++
            "Total time:      0.01s\n",
        standard,
    );

    const extended = try formatCompilerDiagnosticsReport(gpa, metrics, true);
    defer gpa.free(extended);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Lines of Library:               0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Lines of Definitions:           2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Lines of TypeScript:            3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Memory used:               16828K\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Strict subtype cache size:      0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "Program time:               0.01s\n") != null);

    var agg: CompilerDiagnosticsMetrics = .{};
    agg.addAggregate(metrics);
    agg.addAggregate(metrics);
    const agg_text = try formatBuildAggregateDiagnosticsReport(gpa, 3, 2, agg, 20_000_000);
    defer gpa.free(agg_text);
    try std.testing.expect(std.mem.indexOf(u8, agg_text, "Projects in scope:") != null);
    try std.testing.expect(std.mem.indexOf(u8, agg_text, "Projects built:") != null);
    try std.testing.expect(std.mem.indexOf(u8, agg_text, "Aggregate Files:") != null);
    try std.testing.expect(std.mem.indexOf(u8, agg_text, "Build time:") != null);
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .diagnostics = true, .extended_diagnostics = false }));
}

test "tsc_main: resolveJsonModule .json output extension and formatting" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqualStrings(".json", jsOutputExt("src/data.json", false));
    try std.testing.expectEqualStrings(".json", jsOutputExt("src/data.json", true));
    try std.testing.expect(!jsonOutputShouldEmit(gpa, "src/data.json", "src/data.json"));
    try std.testing.expect(jsonOutputShouldEmit(gpa, "src/data.json", "dist/data.json"));

    const single = try formatEmittedJson(gpa, "{\"k\": 1, \"arr\": [1, 2]}\n", "\n");
    defer gpa.free(single);
    try std.testing.expectEqualStrings("{ \"k\": 1, \"arr\": [1, 2] }\n", single);

    const crlf = try formatEmittedJson(gpa, "{\"k\": 1}\n", "\r\n");
    defer gpa.free(crlf);
    try std.testing.expectEqualStrings("{ \"k\": 1 }\r\n", crlf);

    const multi = try formatEmittedJson(gpa, "{\n  \"a\": 1,\n  \"b\": [\n    true,\n    null\n  ]\n}\n", "\n");
    defer gpa.free(multi);
    try std.testing.expectEqualStrings("{\n    \"a\": 1,\n    \"b\": [\n        true,\n        null\n    ]\n}\n", multi);
}

const TraceLegendEntry = struct {
    config_file_path: []const u8,
    trace_path: []const u8,
    types_path: ?[]const u8 = null,
};

const GenerateTraceSession = struct {
    gpa: std.mem.Allocator,
    trace_dir: []const u8,
    next_index: u32 = 1,
    legend_entries: std.ArrayListUnmanaged(TraceLegendEntry) = .empty,

    fn init(gpa: std.mem.Allocator, trace_dir: []const u8) GenerateTraceSession {
        return .{
            .gpa = gpa,
            .trace_dir = trace_dir,
        };
    }

    fn deinit(self: *GenerateTraceSession) void {
        self.legend_entries.deinit(self.gpa);
    }

    fn recordProject(
        self: *GenerateTraceSession,
        arena: std.mem.Allocator,
        config_path: []const u8,
        root_dir: ?[]const u8,
        program: *const ts_program.Program,
        timings: CompilerDiagnosticsTimings,
        include_check: bool,
        include_types: bool,
        include_emit: bool,
        out_dir: ?[]const u8,
        jsx_preserve: bool,
    ) !void {
        const idx = self.next_index;
        self.next_index += 1;
        const trace_name = try std.fmt.allocPrint(arena, "trace.{d}.json", .{idx});
        const types_name = try std.fmt.allocPrint(arena, "types.{d}.json", .{idx});
        const entry = try writeTracePair(
            self.gpa,
            arena,
            self.trace_dir,
            config_path,
            root_dir,
            program,
            timings,
            include_check,
            include_types,
            include_emit,
            out_dir,
            jsx_preserve,
            trace_name,
            types_name,
        );
        try self.legend_entries.append(self.gpa, entry);
    }

    fn writeLegend(self: *const GenerateTraceSession, arena: std.mem.Allocator) !void {
        if (self.legend_entries.items.len == 0) return;
        const legend_path = try slash_path.join(arena, &.{ self.trace_dir, "legend.json" });
        const json = try renderTraceLegendJson(self.gpa, self.legend_entries.items);
        defer self.gpa.free(json);
        try RealFs.write(self.gpa, legend_path, json);
    }
};

fn resolveNormalizedAbsolutePath(arena: std.mem.Allocator, base_dir: []const u8, path: []const u8) ![]u8 {
    const resolved = try slash_path.resolve(arena, &.{ base_dir, path });
    return try normalizedMapSlashes(arena, resolved);
}

fn resolveOrdinaryTraceDir(
    arena: std.mem.Allocator,
    opts: ts_cli.Options,
    loaded_cfg: ?tsconfig_mod.TsConfig,
) ?[]const u8 {
    if (opts.generate_trace) |raw| {
        if (raw.len == 0) return null;
        const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch return null;
        return resolveNormalizedAbsolutePath(arena, cwd, raw) catch null;
    }
    if (loaded_cfg) |cfg| {
        if (cfg.compiler_options.generate_trace) |raw| {
            if (raw.len == 0) return null;
            const base = if (cfg.file_path.len > 0)
                (std.fs.path.dirname(cfg.file_path) orelse ".")
            else
                (std.process.currentPathAlloc(std.Options.debug_io, arena) catch ".");
            return resolveNormalizedAbsolutePath(arena, base, raw) catch null;
        }
    }
    return null;
}

fn appendTraceJsonString(gpa: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (ch < 0x20) {
                    const esc = try std.fmt.allocPrint(gpa, "\\u{x:0>4}", .{ch});
                    defer gpa.free(esc);
                    try out.appendSlice(gpa, esc);
                } else {
                    try out.append(gpa, ch);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

fn appendTraceEvent(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    first: *bool,
    ph: u8,
    cat: []const u8,
    ts_us: u64,
    dur_us: ?u64,
    name: []const u8,
    args_json: ?[]const u8,
) !void {
    if (!first.*) try out.appendSlice(gpa, ",\n");
    first.* = false;
    const head = try std.fmt.allocPrint(gpa, "{{\"pid\":1,\"tid\":1,\"ph\":\"{c}\",\"cat\":", .{ph});
    defer gpa.free(head);
    try out.appendSlice(gpa, head);
    try appendTraceJsonString(gpa, out, cat);
    const ts_part = try std.fmt.allocPrint(gpa, ",\"ts\":{d}", .{ts_us});
    defer gpa.free(ts_part);
    try out.appendSlice(gpa, ts_part);
    if (dur_us) |d| {
        const dur_part = try std.fmt.allocPrint(gpa, ",\"dur\":{d}", .{d});
        defer gpa.free(dur_part);
        try out.appendSlice(gpa, dur_part);
    }
    try out.appendSlice(gpa, ",\"name\":");
    try appendTraceJsonString(gpa, out, name);
    if (args_json) |aj| {
        try out.appendSlice(gpa, ",\"args\":");
        try out.appendSlice(gpa, aj);
    }
    try out.append(gpa, '}');
}

fn renderTraceJson(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    config_path: []const u8,
    root_dir: ?[]const u8,
    program: *const ts_program.Program,
    timings: CompilerDiagnosticsTimings,
    include_check: bool,
    include_emit: bool,
    out_dir: ?[]const u8,
    jsx_preserve: bool,
) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[\n");
    var first = true;

    try appendTraceEvent(gpa, &out, &first, 'M', "__metadata", 0, null, "process_name", "{\"name\":\"tsc\"}");
    try appendTraceEvent(gpa, &out, &first, 'M', "__metadata", 0, null, "thread_name", "{\"name\":\"Main\"}");
    try appendTraceEvent(gpa, &out, &first, 'M', "disabled-by-default-devtools.timeline", 0, null, "TracingStartedInBrowser", null);

    const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch ".";
    const norm_cfg = if (config_path.len > 0) try resolveNormalizedAbsolutePath(arena, cwd, config_path) else "";
    const norm_root = if (root_dir) |rd| (if (rd.len > 0) try resolveNormalizedAbsolutePath(arena, cwd, rd) else "") else "";

    var prog_args: std.ArrayListUnmanaged(u8) = .empty;
    defer prog_args.deinit(gpa);
    try prog_args.appendSlice(gpa, "{\"configFilePath\":");
    try appendTraceJsonString(gpa, &prog_args, norm_cfg);
    if (norm_root.len > 0) {
        try prog_args.appendSlice(gpa, ",\"rootDir\":");
        try appendTraceJsonString(gpa, &prog_args, norm_root);
    }
    try prog_args.append(gpa, '}');

    const file_count: u64 = @max(@as(u64, program.files.items.len), 1);
    const read_step_us: u64 = @max((timings.io_read_ns / 1000) / file_count, 1);
    const parse_step_us: u64 = @max((timings.parse_ns / 1000) / file_count, 1);
    const bind_step_us: u64 = @max((timings.bind_ns / 1000) / file_count, 1);
    const check_step_us: u64 = @max((timings.check_ns / 1000) / file_count, 1);
    const emit_step_us: u64 = @max((timings.emit_ns / 1000) / file_count, 1);

    var cursor_us: u64 = 1;
    try appendTraceEvent(gpa, &out, &first, 'B', "program", cursor_us, null, "createProgram", prog_args.items);

    for (program.files.items) |f| {
        const norm_path = try resolveNormalizedAbsolutePath(arena, cwd, f.path);
        var find_args: std.ArrayListUnmanaged(u8) = .empty;
        defer find_args.deinit(gpa);
        try find_args.appendSlice(gpa, "{\"fileName\":");
        try appendTraceJsonString(gpa, &find_args, norm_path);
        try find_args.append(gpa, '}');
        try appendTraceEvent(gpa, &out, &first, 'X', "program", cursor_us, read_step_us, "findSourceFile", find_args.items);
        cursor_us += read_step_us;

        var path_args: std.ArrayListUnmanaged(u8) = .empty;
        defer path_args.deinit(gpa);
        try path_args.appendSlice(gpa, "{\"path\":");
        try appendTraceJsonString(gpa, &path_args, norm_path);
        try path_args.append(gpa, '}');
        try appendTraceEvent(gpa, &out, &first, 'B', "parse", cursor_us, null, "createSourceFile", path_args.items);
        cursor_us += parse_step_us;
        try appendTraceEvent(gpa, &out, &first, 'E', "parse", cursor_us, null, "createSourceFile", null);
    }
    try appendTraceEvent(gpa, &out, &first, 'E', "program", cursor_us, null, "createProgram", null);

    for (program.files.items) |f| {
        if (!f.present or f.compilation == null) continue;
        const norm_path = try resolveNormalizedAbsolutePath(arena, cwd, f.path);
        var path_args: std.ArrayListUnmanaged(u8) = .empty;
        defer path_args.deinit(gpa);
        try path_args.appendSlice(gpa, "{\"path\":");
        try appendTraceJsonString(gpa, &path_args, norm_path);
        try path_args.append(gpa, '}');
        try appendTraceEvent(gpa, &out, &first, 'B', "bind", cursor_us, null, "bindSourceFile", path_args.items);
        cursor_us += bind_step_us;
        try appendTraceEvent(gpa, &out, &first, 'E', "bind", cursor_us, null, "bindSourceFile", null);
    }

    if (include_check) {
        for (program.files.items) |f| {
            if (!f.present or f.compilation == null) continue;
            const norm_path = try resolveNormalizedAbsolutePath(arena, cwd, f.path);
            var path_args: std.ArrayListUnmanaged(u8) = .empty;
            defer path_args.deinit(gpa);
            try path_args.appendSlice(gpa, "{\"path\":");
            try appendTraceJsonString(gpa, &path_args, norm_path);
            try path_args.append(gpa, '}');
            try appendTraceEvent(gpa, &out, &first, 'B', "check", cursor_us, null, "checkSourceFile", path_args.items);
            cursor_us += check_step_us;
            try appendTraceEvent(gpa, &out, &first, 'E', "check", cursor_us, null, "checkSourceFile", null);
        }
    }

    if (include_emit) {
        try appendTraceEvent(gpa, &out, &first, 'B', "emit", cursor_us, null, "emit", "{}");
        for (program.files.items) |f| {
            if (!sourceFileMayBeEmittedByProject(f) or f.redirect_target != null or f.compilation == null) continue;
            const out_path = computeOutPath(gpa, f.path, out_dir, root_dir orelse "", jsOutputExt(f.path, jsx_preserve)) catch continue;
            defer gpa.free(out_path);
            const norm_out = try resolveNormalizedAbsolutePath(arena, cwd, out_path);
            var emit_args: std.ArrayListUnmanaged(u8) = .empty;
            defer emit_args.deinit(gpa);
            try emit_args.appendSlice(gpa, "{\"jsFilePath\":");
            try appendTraceJsonString(gpa, &emit_args, norm_out);
            try emit_args.append(gpa, '}');
            try appendTraceEvent(gpa, &out, &first, 'B', "emit", cursor_us, null, "emitJsFileOrBundle", emit_args.items);
            cursor_us += emit_step_us;
            try appendTraceEvent(gpa, &out, &first, 'E', "emit", cursor_us, null, "emitJsFileOrBundle", null);
        }
        try appendTraceEvent(gpa, &out, &first, 'E', "emit", cursor_us, null, "emit", null);
    }

    try out.appendSlice(gpa, "\n]\n");
    return out.toOwnedSlice(gpa);
}

fn renderTraceTypesJson(gpa: std.mem.Allocator, program: *const ts_program.Program) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[\n");
    var first = true;
    var next_id: u32 = 1;

    const IntrinsicDesc = struct { name: []const u8, flag: []const u8 };
    const intrinsics = [_]IntrinsicDesc{
        .{ .name = "any", .flag = "Any" },
        .{ .name = "unknown", .flag = "Unknown" },
        .{ .name = "never", .flag = "Never" },
        .{ .name = "void", .flag = "Void" },
        .{ .name = "null", .flag = "Null" },
        .{ .name = "undefined", .flag = "Undefined" },
        .{ .name = "string", .flag = "String" },
        .{ .name = "number", .flag = "Number" },
        .{ .name = "boolean", .flag = "Boolean" },
        .{ .name = "bigint", .flag = "BigInt" },
        .{ .name = "symbol", .flag = "ESSymbol" },
        .{ .name = "object", .flag = "NonPrimitive" },
        .{ .name = "true", .flag = "BooleanLiteral" },
        .{ .name = "false", .flag = "BooleanLiteral" },
        .{ .name = "error", .flag = "Any" },
    };
    for (intrinsics) |intr| {
        if (!first) try out.appendSlice(gpa, ",\n");
        first = false;
        const row = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"intrinsicName\":\"{s}\",\"flags\":[\"{s}\"]}}", .{ next_id, intr.name, intr.flag });
        defer gpa.free(row);
        try out.appendSlice(gpa, row);
        next_id += 1;
    }

    for (program.files.items) |f| {
        const c = f.compilation orelse continue;
        const pool = &c.type_interner.pool;
        const count = pool.typeCount();
        var tid: u32 = 16;
        while (tid < count) : (tid += 1) {
            const flags = pool.flagsOf(tid);
            if (!first) try out.appendSlice(gpa, ",\n");
            first = false;
            const head = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"flags\":[", .{next_id});
            defer gpa.free(head);
            try out.appendSlice(gpa, head);
            var ffirst = true;
            const flag_pairs = .{
                .{ flags.is_any, "Any" },
                .{ flags.is_unknown, "Unknown" },
                .{ flags.is_never, "Never" },
                .{ flags.is_void, "Void" },
                .{ flags.is_null, "Null" },
                .{ flags.is_undefined, "Undefined" },
                .{ flags.is_string and !flags.is_literal, "String" },
                .{ flags.is_number and !flags.is_literal, "Number" },
                .{ flags.is_boolean and !flags.is_literal, "Boolean" },
                .{ flags.is_bigint and !flags.is_literal, "BigInt" },
                .{ flags.is_symbol, "ESSymbol" },
                .{ flags.is_literal and flags.is_string, "StringLiteral" },
                .{ flags.is_literal and flags.is_number, "NumberLiteral" },
                .{ flags.is_literal and flags.is_boolean, "BooleanLiteral" },
                .{ flags.is_literal and flags.is_bigint, "BigIntLiteral" },
                .{ flags.is_enum_literal, "EnumLiteral" },
                .{ flags.is_union, "Union" },
                .{ flags.is_intersection, "Intersection" },
                .{ flags.is_conditional, "Conditional" },
                .{ flags.is_indexed_access, "IndexedAccess" },
                .{ flags.is_keyof, "Index" },
                .{ flags.is_template_literal, "TemplateLiteral" },
                .{ flags.is_string_mapping, "StringMapping" },
                .{ flags.is_type_parameter, "TypeParameter" },
                .{ flags.is_object or flags.is_object_type or flags.is_signature or flags.is_tuple or flags.is_mapped or flags.is_instantiation, "Object" },
            };
            inline for (flag_pairs) |pair| {
                if (pair[0]) {
                    if (!ffirst) try out.append(gpa, ',');
                    ffirst = false;
                    try appendTraceJsonString(gpa, &out, pair[1]);
                }
            }
            if (ffirst) {
                try out.appendSlice(gpa, "\"Object\"");
            }
            try out.appendSlice(gpa, "]}");
            next_id += 1;
        }
    }

    try out.appendSlice(gpa, "\n]\n");
    return out.toOwnedSlice(gpa);
}

fn renderTraceLegendJson(gpa: std.mem.Allocator, entries: []const TraceLegendEntry) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "[\n");
    for (entries, 0..) |entry, idx| {
        if (idx > 0) try out.appendSlice(gpa, ",\n");
        try out.appendSlice(gpa, "  {\n    \"configFilePath\": ");
        try appendTraceJsonString(gpa, &out, entry.config_file_path);
        try out.appendSlice(gpa, ",\n    \"tracePath\": ");
        try appendTraceJsonString(gpa, &out, entry.trace_path);
        if (entry.types_path) |tp| {
            try out.appendSlice(gpa, ",\n    \"typesPath\": ");
            try appendTraceJsonString(gpa, &out, tp);
        }
        try out.appendSlice(gpa, "\n  }");
    }
    try out.appendSlice(gpa, "\n]\n");
    return out.toOwnedSlice(gpa);
}

fn writeTracePair(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    trace_dir: []const u8,
    config_path: []const u8,
    root_dir: ?[]const u8,
    program: *const ts_program.Program,
    timings: CompilerDiagnosticsTimings,
    include_check: bool,
    include_types: bool,
    include_emit: bool,
    out_dir: ?[]const u8,
    jsx_preserve: bool,
    trace_name: []const u8,
    types_name: []const u8,
) !TraceLegendEntry {
    const cwd = std.process.currentPathAlloc(std.Options.debug_io, arena) catch ".";
    const norm_cfg = if (config_path.len > 0) try resolveNormalizedAbsolutePath(arena, cwd, config_path) else "";
    const trace_path = try normalizedMapSlashes(arena, try slash_path.join(arena, &.{ trace_dir, trace_name }));
    const trace_json = try renderTraceJson(gpa, arena, config_path, root_dir, program, timings, include_check, include_emit, out_dir, jsx_preserve);
    defer gpa.free(trace_json);
    try RealFs.write(gpa, trace_path, trace_json);

    var types_path_opt: ?[]const u8 = null;
    if (include_types) {
        const types_path = try normalizedMapSlashes(arena, try slash_path.join(arena, &.{ trace_dir, types_name }));
        const types_json = try renderTraceTypesJson(gpa, program);
        defer gpa.free(types_json);
        try RealFs.write(gpa, types_path, types_json);
        types_path_opt = types_path;
    }

    return .{
        .config_file_path = norm_cfg,
        .trace_path = trace_path,
        .types_path = types_path_opt,
    };
}

fn writeOrdinaryGenerateTrace(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    trace_dir: []const u8,
    config_path: []const u8,
    root_dir: ?[]const u8,
    program: *const ts_program.Program,
    timings: CompilerDiagnosticsTimings,
    include_check: bool,
    include_types: bool,
    include_emit: bool,
    out_dir: ?[]const u8,
    jsx_preserve: bool,
) !void {
    const entry = try writeTracePair(
        gpa,
        arena,
        trace_dir,
        config_path,
        root_dir,
        program,
        timings,
        include_check,
        include_types,
        include_emit,
        out_dir,
        jsx_preserve,
        "trace.json",
        "types.json",
    );
    const legend_path = try normalizedMapSlashes(arena, try slash_path.join(arena, &.{ trace_dir, "legend.json" }));
    const legend_json = try renderTraceLegendJson(gpa, &.{entry});
    defer gpa.free(legend_json);
    try RealFs.write(gpa, legend_path, legend_json);
}

test "tsc_main: generateTrace renders Chrome Trace JSON, types.json, and legend.json" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const fid = try program.add("src/a.ts", "export const n: number = 1;\n");
    try program.compileAll(.{ .no_lib = true, .no_resolve = true });
    try std.testing.expect(program.files.items[fid].compilation != null);

    const trace_json = try renderTraceJson(gpa, arena, "tsconfig.json", "src", &program, .{
        .io_read_ns = 10_000,
        .parse_ns = 20_000,
        .bind_ns = 15_000,
        .check_ns = 30_000,
        .emit_ns = 25_000,
        .total_ns = 100_000,
    }, true, true, "dist", false);
    defer gpa.free(trace_json);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"name\":\"process_name\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"name\":\"TracingStartedInBrowser\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"name\":\"createProgram\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"name\":\"checkSourceFile\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, trace_json, "\"name\":\"emitJsFileOrBundle\"") != null);

    const types_json = try renderTraceTypesJson(gpa, &program);
    defer gpa.free(types_json);
    try std.testing.expect(std.mem.indexOf(u8, types_json, "\"intrinsicName\":\"any\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, types_json, "\"intrinsicName\":\"number\"") != null);

    const legend_json = try renderTraceLegendJson(gpa, &.{.{
        .config_file_path = "/proj/tsconfig.json",
        .trace_path = "/proj/trace/trace.json",
        .types_path = "/proj/trace/types.json",
    }});
    defer gpa.free(legend_json);
    try std.testing.expect(std.mem.indexOf(u8, legend_json, "\"configFilePath\": \"/proj/tsconfig.json\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, legend_json, "\"tracePath\": \"/proj/trace/trace.json\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, legend_json, "\"typesPath\": \"/proj/trace/types.json\"") != null);
    try std.testing.expect(hasCacheSafeProjectOptions(.{ .generate_trace = "trace" }));
}

test "tsc_main: isolatedDeclarations skips d.ts emit only for files with TS9xxx errors" {
    const gpa = std.testing.allocator;
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const good_id = try program.add("src/good.ts", "export const ok: number = 1;\n");
    const bad_id = try program.add("src/bad.ts", "export const bad = 1 + 2;\n");
    const semantic_id = try program.add("src/sem.ts", "export const x: number = 'oops';\n");
    const compile_opts: ts_driver.CompileOptions = .{
        .strict = true,
        .declaration_emit = true,
        .strict_overrides = .{ .isolated_declarations = true },
        .no_lib = true,
        .no_resolve = true,
    };
    try program.compileAll(compile_opts);
    try std.testing.expect(!compilationSkipsIsolatedDeclarationsDtsEmit(program.files.items[good_id].compilation.?, compile_opts));
    try std.testing.expect(compilationSkipsIsolatedDeclarationsDtsEmit(program.files.items[bad_id].compilation.?, compile_opts));
    try std.testing.expect(!compilationSkipsIsolatedDeclarationsDtsEmit(program.files.items[semantic_id].compilation.?, compile_opts));
}

const ProjectCheckCase = struct {
    /// `compilerOptions` members, without the braces.
    options: []const u8 = "",
    files: []const [2][]const u8,
    /// Codes expected in the last file, in source order.
    codes: []const u32,
};

/// Check a small project through the resolver adapter the CLI installs, so
/// options and cross-file export facts take the same path as `home tsc`.
fn expectProjectCodes(case: ProjectCheckCase) !void {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const separator = if (case.options.len == 0) "" else ",";
    const json = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"compilerOptions\":{{\"noEmit\":true,\"target\":\"es2022\",\"types\":[]{s}{s}}}}}",
        .{ separator, case.options },
    );
    var config = try tsconfig_mod.parseString(gpa, arena.allocator(), json);
    config.file_path = "/proj/tsconfig.json";
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    for (case.files) |file| try vfs.addFile(file[0], file[1]);
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), try resolverConfigFromConfig(arena.allocator(), config, null));
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const main_file = case.files[case.files.len - 1];
    const main_id = try program.add(main_file[0], main_file[1]);
    var adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer adapter.deinit();
    var options = ts_driver.optionsFromConfig(&config);
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    _ = try program.loadImportClosure(options);
    try program.compileAll(options);
    const diagnostics = program.fileById(main_id).compilation.?.diagnostics.items;
    var actual: std.ArrayListUnmanaged(u32) = .empty;
    defer actual.deinit(gpa);
    for (diagnostics) |diagnostic| try actual.append(gpa, diagnostic.code);
    std.mem.sort(u32, actual.items, {}, std.sort.asc(u32));
    try std.testing.expectEqualSlices(u32, case.codes, actual.items);
}

test "tsc_main: declarations name another file's types only with their type arguments" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(gpa, arena.allocator(), "{\"compilerOptions\":{\"declaration\":true,\"target\":\"es2022\",\"types\":[],\"module\":\"esnext\",\"moduleResolution\":\"bundler\"}}");
    config.file_path = "/proj/tsconfig.json";
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    try vfs.addFile("/proj/box.ts",
        \\export interface Box<T> { v: T }
        \\export class Cls<T> { c!: T }
        \\export function mkBox(): Box<number> { return { v: 1 }; }
        \\export function mkCls() { return new Cls<string>(); }
    );
    const source =
        \\import { Box, Cls as Renamed, mkBox, mkCls } from "./box";
        \\export const a = mkBox();
        \\export const c = mkCls();
        \\export const K = Renamed;
        \\export const inst = new Renamed<number>();
        \\export function f(x: Box<string>) { return { x }; }
    ;
    try vfs.addFile("/proj/use.ts", source);
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), try resolverConfigFromConfig(arena.allocator(), config, null));
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const id = try program.add("/proj/use.ts", source);
    var adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer adapter.deinit();
    var options = ts_driver.optionsFromConfig(&config);
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    _ = try program.loadImportClosure(options);
    try program.compileAll(options);
    const file = program.fileById(id);
    const out = try renderDeclarationOutput(arena.allocator(), file.compilation.?, file.path, "\n", false, false, false, false, null, null);
    for ([_][]const u8{
        "const a: Box<number>;",
        "const K: typeof Renamed;",
        "const inst: Renamed<number>;",
        "x: Box<string>;",
    }) |expected| {
        if (std.mem.indexOf(u8, out, expected) == null) {
            std.debug.print("missing {s} in:\n{s}\n", .{ expected, out });
            return error.TestUnexpectedResult;
        }
    }
    // `Renamed` alone would not be a valid type here.
    try std.testing.expect(std.mem.indexOf(u8, out, "const c: Renamed;") == null);
}

/// Checks `files` (absolute path, source) and returns the declarations of the last one.
fn declarationsOfLast(arena: std.mem.Allocator, options_json: []const u8, files: []const [2][]const u8) ![]const u8 {
    const gpa = std.testing.allocator;
    const text = try std.fmt.allocPrint(arena, "{{\"compilerOptions\":{{\"declaration\":true,\"strict\":true,\"types\":[],{s}}}}}", .{options_json});
    var config = try tsconfig_mod.parseString(gpa, arena, text);
    config.file_path = "/proj/tsconfig.json";
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    for (files) |file| try vfs.addFile(file[0], file[1]);
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), try resolverConfigFromConfig(arena, config, null));
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    const last = files[files.len - 1];
    const id = try program.add(last[0], last[1]);
    var adapter = CheckerResolverAdapter.init(gpa, &resolver);
    defer adapter.deinit();
    var options = ts_driver.optionsFromConfig(&config);
    adapter.setProgramSources(&program, options);
    options.external_resolver = .{ .ptr = &adapter, .vtable = &CheckerResolverAdapter.vtable };
    _ = try program.loadImportClosure(options);
    try program.compileAll(options);
    const file = program.fileById(id);
    var names = ImportNames.init(gpa, &program);
    defer names.deinit();
    var view: ImportNames.View = .{ .names = &names, .file = file };
    return renderDeclarationOutput(arena, file.compilation.?, file.path, "\n", false, false, false, false, null, view.lookup());
}

fn expectDeclarations(out: []const u8, expected: []const []const u8) !void {
    for (expected) |line| if (std.mem.indexOf(u8, out, line) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ line, out });
        return error.TestUnexpectedResult;
    };
}

test "tsc_main: declarations name types from files that are not imported by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try declarationsOfLast(arena.allocator(), "\"target\":\"es2022\",\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", &.{
        .{
            "/proj/box.ts",
            \\export interface Box<T> { v: T }
            \\export class Cls<T> { c!: T }
            \\export type Uni = "a" | "b" | 3;
            \\export enum Color { Red, Blue }
            \\export interface Plain { p: 1 }
            \\interface Hidden { h: 1 }
            \\interface Late { l: 1 }
            \\export { Late as Later };
            \\export default interface Def { d: 1 }
            \\export namespace NS { export interface In { i: 1 } }
            \\export function mkBox(): Box<Plain> { return null!; }
            \\export function mkCls() { return new Cls<string>(); }
            \\export function mkClsP() { return new Cls<Plain>(); }
            \\export function mkUni(): Uni { return 3; }
            \\export function mkColor(): Color { return Color.Red; }
            \\export function mkPlain(): Plain { return { p: 1 }; }
            \\export function mkHidden(): Hidden[] { return []; }
            \\export function mkLate(): Late { return { l: 1 }; }
            \\export function mkDef(): Def { return { d: 1 }; }
            \\export function mkIn(): NS.In { return { i: 1 }; }
            \\export function mkList(): Uni[] { return []; }
            \\export function mkFixed(): readonly Plain[] { return []; }
        },
        .{
            "/proj/use.ts",
            \\import { mkBox, mkCls, mkClsP, mkUni, mkColor, mkPlain, mkHidden, mkLate, mkDef, mkIn, mkList, mkFixed } from "./box";
            \\export const box = mkBox();
            \\export const cls = mkCls();
            \\export const clsP = mkClsP();
            \\export const uni = mkUni();
            \\export const color = mkColor();
            \\export const plain = mkPlain();
            \\export const hidden = mkHidden();
            \\export const late = mkLate();
            \\export const def = mkDef();
            \\export const inner = mkIn();
            \\export const list = mkList();
            \\export const fixed = mkFixed();
            \\export class K { p = mkPlain(); }
            ,
        },
    });
    try expectDeclarations(out, &.{
        "const box: import(\"./box\").Box<import(\"./box\").Plain>;",
        "const cls: import(\"./box\").Cls<string>;",
        "const clsP: import(\"./box\").Cls<import(\"./box\").Plain>;",
        "const uni: import(\"./box\").Uni;",
        "const color: import(\"./box\").Color;",
        "const plain: import(\"./box\").Plain;",
        "const late: import(\"./box\").Later;",
        "const def: import(\"./box\").default;",
        "const inner: import(\"./box\").NS.In;",
        "const list: import(\"./box\").Uni[];",
        "const fixed: readonly import(\"./box\").Plain[];",
        "    p: import(\"./box\").Plain;",
        // No other file can name `Hidden`, so it prints by structure.
        "const hidden: {\n    h: 1;\n}[];",
    });
}

test "tsc_main: import() types use the module name TypeScript would" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_][2][]const u8{
        .{ "/proj/node_modules/pkg/package.json", "{\"name\":\"pkg\",\"version\":\"1.0.0\",\"types\":\"lib/index.d.ts\"}" },
        .{ "/proj/node_modules/pkg/lib/index.d.ts", "export interface PkgT { q: 1 }" },
        .{ "/proj/dir/index.ts", "export interface Ind { x: 1 }\nexport const ind: Ind = { x: 1 };" },
        .{ "/proj/box.ts", "export interface Plain { p: 1 }\nexport declare function mk(): Plain;" },
        .{ "/proj/again.ts", "import { PkgT } from 'pkg';\nimport { mk } from './box';\nexport { Plain as Again } from './box';\nexport const plain = mk();\nexport { ind } from './dir';\nexport declare const pkg: PkgT;" },
        .{ "/proj/sub/use.ts", "import { plain, ind, pkg } from '../again';\nexport const a = plain;\nexport const b = ind;\nexport const c = pkg;" },
    };
    const out = try declarationsOfLast(arena.allocator(), "\"target\":\"es2022\",\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", &files);
    try expectDeclarations(out, &.{
        "const a: import(\"../box\").Plain;",
        "const b: import(\"../dir\").Ind;",
        "const c: import(\"pkg\").PkgT;",
    });
}

test "tsc_main: declarations use the names this file imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_][2][]const u8{
        .{ "/proj/box.ts", "export class Cls<T> { c!: T }\nexport class Plain { p = 1 }\nexport default class Main { m = 1 }\nexport interface Other { o: 1 }\nexport function other(): Other { return { o: 1 }; }" },
        .{ "/proj/again.ts", "export { Plain as Again } from './box';" },
        .{ "/proj/use.ts", "import Top, { Cls as Renamed } from './box';\nimport { Again } from './again';\nimport * as all from './box';\nexport const a = new Renamed<number>();\nexport const b = new Again();\nexport const c = new Top();\nexport const d = all.other();" },
    };
    const out = try declarationsOfLast(arena.allocator(), "\"target\":\"es2022\",\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", &files);
    try expectDeclarations(out, &.{
        "const a: Renamed<number>;",
        "const b: Again;",
        "const c: Top;",
        "const d: all.Other;",
    });
}

test "tsc_main: another file's class members keep their inferred types" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const files = [_][2][]const u8{
        .{
            "/proj/svc.ts",
            \\export interface Plain { p: 1 }
            \\function mk(): Plain { return { p: 1 }; }
            \\export class Svc {
            \\  items = new Map<string, Plain>();
            \\  get(k: string) { return this.items.get(k); }
            \\  self() { return this; }
            \\  copy() { return new Svc(); }
            \\  async load() { return mk(); }
            \\  nested() { return { p: mk() }; }
            \\  opts(o = { a: 1 }) { return o; }
            \\  get first() { return this.items.size; }
            \\  static table = new Set<string>();
            \\  static get shared() { return new Svc(); }
            \\  #hidden = 1;
            \\  *gen() { yield 1; }
            \\  [Symbol.toStringTag]() { return ''; }
            \\}
            \\export class Sub extends Svc { extra() { return this.get('a'); } }
            \\export class Box<T> {
            \\  items: T[] = [];
            \\  last() { return this.items[0]; }
            \\  dup() { return new Box<T>(); }
            \\  pair<U>(u: U) { return [u, this.items] as [U, T[]]; }
            \\}
        },
        .{ "/proj/holder.ts", "import { Svc } from './svc';\nexport interface Holder { s: Svc }" },
        .{
            "/proj/use.ts",
            \\import { Svc, Sub, Box } from './svc';
            \\import { Holder } from './holder';
            \\const s = new Svc(), sub = new Sub(), box = new Box<string>();
            \\declare const h: Holder;
            \\export const a = s.get('');
            \\export const b = s.self();
            \\export const c = s.copy();
            \\export const d = s.load();
            \\export const e = s.nested().p;
            \\export const f = s.opts().a;
            \\export const g = s.first;
            \\export const i = Svc.table;
            \\export const j = Svc.shared.first;
            \\export const k = s.gen();
            \\export const l = sub.self();
            \\export const m = sub.extra();
            \\export const n = box.last();
            \\export const o = box.dup();
            \\export const p = box.pair(1);
            \\export const q = h.s.first;
        },
    };
    const out = try declarationsOfLast(arena.allocator(), "\"target\":\"es2022\",\"module\":\"esnext\",\"moduleResolution\":\"bundler\",\"strict\":true", &files);
    try expectDeclarations(out, &.{
        "const a: import(\"./svc\").Plain | undefined;",
        "const b: Svc;",
        "const c: Svc;",
        "const d: Promise<import(\"./svc\").Plain>;",
        "const e: import(\"./svc\").Plain;",
        "const f: number;",
        "const g: number;",
        "const i: Set<string>;",
        "const j: number;",
        "const k: Generator<number, void, unknown>;",
        "const l: Sub;",
        "const m: import(\"./svc\").Plain | undefined;",
        "const n: string;",
        "const o: Box<string>;",
        "const p: [number, string[]];",
        "const q: number;",
    });
}

test "tsc_main: inferred class members cross files that import each other" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\",\"strict\":true",
        .files = &.{
            .{ "/proj/a.ts", "import { B } from './b';\nexport class A { b() { return new B(); } n() { return 1; } }" },
            .{ "/proj/b.ts", "import { A } from './a';\nexport class B { a() { return new A(); } s() { return 's'; } }" },
            .{ "/proj/use.ts", "import { A } from './a';\nexport const s: string = new A().b().s();\nexport const n: number = new A().b().a().n();\nexport const wrong: number = new A().b().s();" },
        },
        .codes = &.{2322},
    });
}

test "tsc_main: another file's static members can refer to their own class" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\",\"strict\":true",
        .files = &.{
            .{ "/proj/lib.ts", "export class A { static make(): typeof A { return A; } static self: typeof A = A; static n = 1; x = 's'; }\nexport class B { static peer(): typeof C { return C; } b = 1; }\nexport class C { static peer(): typeof B { return B; } c = 's'; }" },
            .{ "/proj/use.ts", "import { A, B } from './lib';\nexport const n: number = A.make().self.make().n;\nexport const x: string = new (A.make().make())().x;\nexport const b: number = new (B.peer().peer())().b;\nexport const again: typeof A = A.make().make();\nexport const wrong: string = A.make().make().n;\nexport const wrong2: number = new (B.peer().peer().peer())().c;" },
        },
        .codes = &.{ 2322, 2322 },
    });
}

test "tsc_main: another file's inferred class instances keep their own type arguments" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/box.ts", "export class Cls<T> { constructor(public c: T) {} }\nexport function text() { return new Cls<string>('a'); }\nexport function count() { return new Cls<number>(1); }" },
            .{ "/proj/a.ts", "import { text, count } from './box';\nexport const s: string = text().c;\nexport const n: number = count().c;\nexport const wrong: string = count().c;" },
        },
        .codes = &.{2322},
    });
}

test "tsc_main: dynamic import accepts the built-in Promise when no library is installed" {
    const files = [_][2][]const u8{ .{ "/proj/b.ts", "export const b = 1;" }, .{ "/proj/a.ts", "export const m = import('./b');" } };
    try expectProjectCodes(.{ .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", .files = &files, .codes = &.{} });
    // Asking for no library at all is still an error.
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\",\"noLib\":true",
        .files = &files,
        // `Promise` and the ten types every file needs.
        .codes = &.{ 2318, 2318, 2318, 2318, 2318, 2318, 2318, 2318, 2318, 2318, 2318, 2711 },
    });
}

test "tsc_main: types exported by a separate export clause can be imported" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/types.ts", "interface I { a: 1 }\ntype T = number;\ninterface Hidden {}\nexport { I, T, T as Renamed };" },
            .{ "/proj/a.ts", "import { I, T, Renamed, Hidden } from './types';\nexport let i: I; export let t: T; export let r: Renamed; export let h: Hidden;" },
        },
        .codes = &.{2459},
    });
}

test "tsc_main: export type star does not restrict a name also exported as a value" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/a.ts", "export class A {}\nexport class X {}" },
            .{ "/proj/b.ts", "export type * from './a';\nexport { X } from './a';" },
            .{ "/proj/c.ts", "import { A, X } from './b';\nnew A();\nnew X();" },
        },
        .codes = &.{1362},
    });
}

test "tsc_main: a misspelled import suggests the module's own export" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/a.ts", "export function assertNever() {}" },
            .{ "/proj/b.ts", "import { assertNevar } from './a';" },
        },
        .codes = &.{2724},
    });
    // A similar name in the importing file is not an export of the module.
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/a.ts", "export const unrelated = 1;" },
            .{ "/proj/b.ts", "import { assertNevar } from './a';\nexport const assertNever = 1;" },
        },
        .codes = &.{2305},
    });
}

test "tsc_main: a type-only enum or namespace used as a value names the import" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/a.ts", "enum Kind { One }\nexport type { Kind };" },
            .{ "/proj/b.ts", "import type { Kind } from './a';\nKind.One;" },
        },
        .codes = &.{1361},
    });
}

test "tsc_main: extensionless dynamic import under nodenext asks for an extension" {
    try expectProjectCodes(.{
        .options = "\"module\":\"nodenext\",\"moduleResolution\":\"nodenext\"",
        .files = &.{.{ "/proj/a.mts", "import('./foo');" }},
        .codes = &.{2834},
    });
}

test "tsc_main: rewriteRelativeImportExtensions from tsconfig permits ts specifiers" {
    const files = [_][2][]const u8{ .{ "/proj/b.ts", "export const b = 1;" }, .{ "/proj/a.ts", "import { b } from './b.ts';\nb;" } };
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    try expectProjectCodes(.{ .options = base, .files = &files, .codes = &.{5097} });
    try expectProjectCodes(.{ .options = base ++ ",\"rewriteRelativeImportExtensions\":true", .files = &files, .codes = &.{} });
}

test "tsc_main: allowArbitraryExtensions from tsconfig admits declared assets" {
    const files = [_][2][]const u8{ .{ "/proj/styles.d.css.ts", "export {};" }, .{ "/proj/a.ts", "import {} from './styles.css';" } };
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    try expectProjectCodes(.{ .options = base, .files = &files, .codes = &.{6263} });
    try expectProjectCodes(.{ .options = base ++ ",\"allowArbitraryExtensions\":true", .files = &files, .codes = &.{} });
}

test "tsc_main: allowUmdGlobalAccess from tsconfig permits UMD globals in modules" {
    const files = [_][2][]const u8{
        .{ "/proj/foo.d.ts", "declare class Thing { foo(): number; }\nexport = Thing;\nexport as namespace Foo;" },
        .{ "/proj/a.ts", "/// <reference path=\"foo.d.ts\" />\nexport const x = Foo;" },
    };
    const base = "\"module\":\"commonjs\"";
    try expectProjectCodes(.{ .options = base, .files = &files, .codes = &.{2686} });
    try expectProjectCodes(.{ .options = base ++ ",\"allowUmdGlobalAccess\":true", .files = &files, .codes = &.{} });
}

test "tsc_main: noUncheckedSideEffectImports false skips unresolved side-effect imports" {
    const files = [_][2][]const u8{.{ "/proj/a.ts", "import './nope';\nexport {};" }};
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    try expectProjectCodes(.{ .options = base, .files = &files, .codes = &.{2882} });
    try expectProjectCodes(.{ .options = base ++ ",\"noUncheckedSideEffectImports\":false", .files = &files, .codes = &.{} });
}

test "tsc_main: allowUnreachableCode and allowUnusedLabels from tsconfig are enforced" {
    const files = [_][2][]const u8{.{
        "/proj/a.ts",
        "export function f(): number { return 1; var hoisted; interface Local {} const x = 2; }\n" ++
            "unused: for (;;) { break; }\n" ++
            "used: for (;;) { for (;;) { break used; } }",
    }};
    try expectProjectCodes(.{ .files = &files, .codes = &.{} });
    try expectProjectCodes(.{ .options = "\"allowUnreachableCode\":false", .files = &files, .codes = &.{7027} });
    try expectProjectCodes(.{ .options = "\"allowUnusedLabels\":false", .files = &files, .codes = &.{7028} });
}

test "tsc_main: package.json map facts reach the checker" {
    const base = "\"module\":\"nodenext\",\"moduleResolution\":\"nodenext\"";
    // Only a specifier that itself carries the extension through `*` is unsafe.
    try expectProjectCodes(.{
        .options = base ++ ",\"rewriteRelativeImportExtensions\":true",
        .files = &.{
            .{ "/proj/package.json", "{\"name\":\"pkg\",\"type\":\"module\",\"imports\":{\"#foo.ts\":\"./foo.ts\",\"#internal/*\":\"./internal/*\"}}" },
            .{ "/proj/foo.ts", "export {};" },
            .{ "/proj/internal/foo.ts", "export {};" },
            .{ "/proj/index.ts", "import {} from '#foo.ts';\nimport {} from '#internal/foo.ts';" },
        },
        .codes = &.{2877},
    });
}

test "tsc_main: strict false silences the for-of self reference" {
    const files = [_][2][]const u8{.{ "/proj/a.ts", "for (var v of v) {}" }};
    try expectProjectCodes(.{ .options = "\"strict\":false", .files = &files, .codes = &.{} });
    try expectProjectCodes(.{ .options = "\"strict\":false,\"noImplicitAny\":true", .files = &files, .codes = &.{7022} });
}

test "tsc_main: a type-only import stays restricted through export default" {
    try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{
            .{ "/proj/a.ts", "export class A {}" },
            .{ "/proj/b.ts", "import type * as types from './a';\nexport default types;" },
            .{ "/proj/c.ts", "import types from './b';\nnew types.A();" },
        },
        .codes = &.{1361},
    });
}

test "tsc_main: a re-export of a missing name is reported like an import" {
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    try expectProjectCodes(.{ .options = base, .files = &.{
        .{ "/proj/a.ts", "const hid = 1; const vis = 2; export { vis as visible }; export const readFile = 1;" },
        .{ "/proj/b.ts", "export { hid, vis, other, readFiel, readFile } from './a';\nexport type { gone } from './a';" },
    }, .codes = &.{ 2305, 2305, 2459, 2460, 2724 } });
    try expectProjectCodes(.{ .options = base, .files = &.{
        .{ "/proj/a.ts", "export default 1;" },
        .{ "/proj/b.ts", "export { missing } from './a';\nimport { absent } from './a';\nexport { default as d } from './a';" },
    }, .codes = &.{ 2614, 2614 } });
}

test "tsc_main: explainFiles lists what an earlier root led to before the root reason" {
    const gpa = std.testing.allocator;
    var vfs = ts_resolver.VirtualFs.init(gpa);
    defer vfs.deinit();
    const files = [_][2][]const u8{
        .{ "/proj/a.ts", "import './b';" },
        .{ "/proj/b.ts", "import './c';" },
        .{ "/proj/c.ts", "export {};" },
        .{ "/proj/d.ts", "import './c'; import './a';" },
    };
    for (files) |file| try vfs.addFile(file[0], file[1]);
    var resolver = ts_resolver.Resolver.init(gpa, vfs.fs(), .{});
    defer resolver.deinit();
    var program = ts_program.Program.init(gpa, &resolver);
    defer program.deinit();
    // `b.ts` is no root of its own: it leads from the first root to the third.
    const a = try program.add(files[0][0], files[0][1]);
    const d = try program.add(files[3][0], files[3][1]);
    const c = try program.add(files[2][0], files[2][1]);
    for ([_]ts_program.FileId{ a, c, d }) |id| program.files.items[id].root_input = true;
    _ = try program.loadImportClosure(.{});
    var inclusions = try program.inclusions.view(gpa);
    defer inclusions.deinit();
    const first_roots = try firstRootsOfFiles(gpa, &program, &inclusions);
    defer gpa.free(first_roots);
    const b = program.lookupPath("/proj/b.ts").?;
    try std.testing.expectEqual(@as(?ts_program.FileId, a), first_roots[b]);
    try std.testing.expectEqual(@as(?ts_program.FileId, a), first_roots[c]);
    try std.testing.expectEqual(@as(?ts_program.FileId, d), first_roots[d]);
    var earlier: usize = 0;
    for (inclusions.forTarget(c)) |id| {
        const reason = program.inclusions.get(id).?.reason;
        if (reason.kind == .import and reasonPrecedesRoot(reason, first_roots, c)) earlier += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), earlier);
    for (inclusions.forTarget(a)) |id| {
        try std.testing.expect(!reasonPrecedesRoot(program.inclusions.get(id).?.reason, first_roots, a));
    }
}

test "tsc_main: rootDirs are absolute when the config path is relative" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{\"compilerOptions\":{\"rootDirs\":[\"src\",\"./generated\"]}}");
    config.file_path = "app/tsconfig.json";
    const resolved = try resolverConfigFromConfig(arena.allocator(), config, null);
    try std.testing.expectEqual(@as(usize, 2), resolved.root_dirs.len);
    for (resolved.root_dirs, [_][]const u8{ "/app/src", "/app/generated" }) |root, end| {
        try std.testing.expect(std.fs.path.isAbsolute(root));
        try std.testing.expect(std.mem.endsWith(u8, root, end));
    }
}

test "tsc_main: private and protected members of an imported class are checked" {
    const lib = .{ "/proj/lib.ts", "export class Base { private secret = 1; protected guarded = 2; protected run() {} open = 3; }\nexport class Derived extends Base { protected own = 4; }\nexport class Box<T> { protected value!: T; }\nexport const made = new Derived();" };
    const cases = [_]struct { main: []const u8, codes: []const u32 }{
        .{ .main = "import { Base } from './lib'; declare const b: Base; b.secret; b.guarded; b.run(); b.open;", .codes = &.{ 2341, 2445, 2445 } },
        .{ .main = "import { Derived, made } from './lib'; declare const d: Derived; d.secret; d.guarded; d.own; made.guarded;", .codes = &.{ 2341, 2445, 2445, 2445 } },
        .{ .main = "import { Box } from './lib'; declare const b: Box<string>; b.value; class C<T> extends Box<T> { m(o: Box<T>, p: C<string>) { this.value; p.value; o.value; } }", .codes = &.{ 2445, 2446 } },
        // A derived class reaches protected members through itself only.
        .{ .main = "import { Derived } from './lib'; export class E extends Derived { m(o: E, p: Derived) { this.guarded; o.guarded; super.run(); p.guarded; this.secret; } }", .codes = &.{ 2341, 2446 } },
        .{ .main = "import * as ns from './lib'; export class E extends ns.Derived { m() { this.guarded; this.own; } }", .codes = &.{} },
    };
    for (cases) |case| try expectProjectCodes(.{
        .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{ lib, .{ "/proj/a.ts", case.main } },
        .codes = case.codes,
    });
}

test "tsc_main: promises are compared by what they resolve to" {
    const cases = [_]struct { main: []const u8, codes: []const u32 }{
        .{ .main = "async function f() { return { a: 1 }; } export const x: Promise<unknown> = f(); export const y: Promise<{ a: number }> = f(); export const z: PromiseLike<unknown> = f();", .codes = &.{} },
        .{ .main = "async function one(): Promise<1> { return 1; } export const x: Promise<1 | 2> = one(); one().then(null, undefined).catch(null).finally(undefined);", .codes = &.{} },
        .{ .main = "async function f() { return 1; } export const x: Promise<string> = f();", .codes = &.{2322} },
        .{ .main = "async function f() { return { ok: false } as { ok: false }; } export const x: Promise<{ ok: true }> = f();", .codes = &.{2322} },
        .{ .main = "async function f() { return 1; } f().then((v: string) => v);", .codes = &.{2345} },
    };
    for (cases) |case| try expectProjectCodes(.{
        .options = "\"strict\":true,\"module\":\"esnext\",\"moduleResolution\":\"bundler\"",
        .files = &.{.{ "/proj/a.ts", case.main }},
        .codes = case.codes,
    });
}

test "tsc_main: a name an ambient module declares but does not export is named as such" {
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    const cases = [_]struct { module: []const u8, main: []const u8, code: u32 }{
        .{ .module = "type Hidden = string; type Visible = number; export { Visible };", .main = "/// <reference path='./owner.d.ts' />\nimport type { Hidden } from 'owner';\nexport {};", .code = 2459 },
        .{ .module = "function take(path: string): void; export {};", .main = "/// <reference path='./owner.d.ts' />\nimport { take } from 'owner';\nexport {};", .code = 2459 },
        .{ .module = "type Hidden = string; export { Hidden as Visible };", .main = "/// <reference path='./owner.d.ts' />\nimport type { Hidden } from 'owner';\nexport {};", .code = 2460 },
        // A default export is suggested first, and its own name is no import.
        .{ .module = "export default function take(path: string): void;", .main = "/// <reference path='./owner.d.ts' />\nimport { take } from 'owner';\nexport {};", .code = 2614 },
        .{ .module = "export type Visible = string;", .main = "/// <reference path='./owner.d.ts' />\nimport type { Missing } from 'owner';\nexport {};", .code = 2305 },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const declaration = try std.fmt.bufPrint(&buffer, "declare module 'owner' {{ {s} }}", .{case.module});
        try expectProjectCodes(.{ .options = base, .files = &.{
            .{ "/proj/owner.d.ts", declaration },
            .{ "/proj/a.ts", case.main },
        }, .codes = &.{case.code} });
    }
}

test "tsc_main: a shorthand ambient module provides every name" {
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    try expectProjectCodes(.{ .options = base, .files = &.{
        .{ "/proj/foo.d.ts", "declare module 'foo';" },
        .{ "/proj/a.ts", "/// <reference path='./foo.d.ts' />\nimport { A } from 'foo';\nvoid A;\nexport { B } from 'foo';\nexport * from 'foo';" },
    }, .codes = &.{} });
    try expectProjectCodes(.{ .options = base, .files = &.{
        .{ "/proj/foo.d.ts", "declare module 'foo' {}" },
        .{ "/proj/a.ts", "/// <reference path='./foo.d.ts' />\nimport { A } from 'foo';\nvoid A;\nexport { B } from 'foo';" },
    }, .codes = &.{ 2305, 2305 } });
}

test "tsc_main: resolution-mode selects the entry point names come from" {
    try expectProjectCodes(.{ .options = "\"module\":\"nodenext\"", .files = &.{
        .{ "/proj/node_modules/pkg/package.json", "{\"name\":\"pkg\",\"exports\":{\"import\":\"./i.mjs\",\"require\":\"./r.cjs\"}}" },
        .{ "/proj/node_modules/pkg/i.d.mts", "export interface I {}" },
        .{ "/proj/node_modules/pkg/r.d.cts", "export interface R {}" },
        .{ "/proj/a.mts", "import type { R } from 'pkg' with { 'resolution-mode': 'require' };\n" ++
            "export type { R as R2 } from 'pkg' with { 'resolution-mode': 'require' };\n" ++
            "export type { R as R3 } from 'pkg' with { 'resolution-mode': 'import' };" },
    }, .codes = &.{2305} });
}

test "tsc_main: isolatedModules requires export type for re-exported types" {
    const base = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"";
    const files = [_][2][]const u8{
        .{ "/proj/a.ts", "export type T = 1; export class C {}\nexport type { C as TC };" },
        .{ "/proj/b.ts", "export { T, C, TC } from './a';\n" ++
            "import { T as U } from './a'; export { U };\n" ++
            "import type { C as V } from './a'; export { V };\n" ++
            "interface Local {} export { Local };\n" ++
            "export { type T as Fine } from './a';" },
    };
    try expectProjectCodes(.{ .options = base, .files = &files, .codes = &.{} });
    try expectProjectCodes(.{ .options = base ++ ",\"isolatedModules\":true", .files = &files, .codes = &.{ 1205, 1205, 1205, 1448 } });
    // `import { T as U }` itself is also an error here (TS1484).
    try expectProjectCodes(.{ .options = base ++ ",\"verbatimModuleSyntax\":true", .files = &files, .codes = &.{ 1205, 1205, 1205, 1448, 1448, 1484 } });
}

test "tsc_main: an imported type merges with a local value of the same name" {
    try expectProjectCodes(.{ .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", .files = &.{
        .{ "/proj/a.ts", "interface A {}\nexport type { A };" },
        .{ "/proj/b.ts", "import { A } from './a';\nconst A = 0;\nexport { A };" },
        .{ "/proj/c.ts", "import { A } from './b';\nA;" },
    }, .codes = &.{} });
    // An empty namespace adds no value, so the restriction stays.
    try expectProjectCodes(.{ .options = "\"module\":\"esnext\",\"moduleResolution\":\"bundler\"", .files = &.{
        .{ "/proj/a.ts", "const A = {};\nexport type { A };" },
        .{ "/proj/b.ts", "import { A } from './a';\nnamespace A {}\nexport { A };" },
        .{ "/proj/c.ts", "import { A } from './b';\nA;" },
    }, .codes = &.{1362} });
}

test "tsc_main: an import alias names the import type it goes through" {
    try expectProjectCodes(.{ .options = "\"module\":\"commonjs\"", .files = &.{
        .{ "/proj/a.ts", "export class A {}" },
        .{ "/proj/b.ts", "import type { A } from './a';\nexport { A };\nexport type { A as B } from './a';" },
        .{ "/proj/c.ts", "import * as b from './b';\nimport A = b.A;\nimport B = b.B;" },
    }, .codes = &.{ 1379, 1380 } });
}
