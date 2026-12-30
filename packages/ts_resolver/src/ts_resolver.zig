//! TypeScript module resolution.
//!
//! Per TS_PARITY_PLAN §2.5. Implements `tsc`'s five strategies:
//!   1. **Classic** — legacy 1.x pattern (Foo.ts, Foo/index.ts)
//!   2. **Node10** (a.k.a. legacy "Node") — `require.resolve` style
//!   3. **Node16** — package.json `exports`/`imports` + .cts/.mts
//!   4. **NodeNext** — Node16 + future ESM/CJS interop
//!   5. **Bundler** — TS 5.0+ — relaxed paths, `customConditions`,
//!      `allowImportingTsExtensions`
//!
//! Phase 1 ships the resolution *algorithm*; the FileSystem
//! abstraction lets tests inject a virtual FS without touching disk.
//! Real-disk resolution is wired through `RealFs` (a thin shim over
//! `std.fs.cwd()`).
//!
//! Coverage today:
//!   - Relative imports with extension probe (.ts/.tsx/.d.ts/
//!     .js/.jsx/.json) and index.X resolution
//!   - `paths` / `baseUrl` mapping with wildcard suffix substitution
//!   - `package.json` "main" / "module" / "types" / "typings"
//!   - `package.json` "exports" with the canonical condition order
//!     (types > import > require > default; user conditions inserted
//!     after `node` per tsc behavior)
//!   - `node_modules` walk for bare specifiers
//!   - `extensionAlias` (TS 5.0+) for downstream-bundler compat
//!
//! Deferred Phase 4.5 / 5 follow-ups:
//!   - `package.json` "imports" (private subpath patterns)
//!   - `tsconfig.json` `references` resolution chain
//!   - Lockfile resolution (pnpm/yarn nested layouts)
//!   - Symlink realpath canonicalization for case-sensitive matching

const std = @import("std");
pub const FileNameContext = @import("filename_case").Context;
pub const native_file_names = @import("native_file_names.zig");
pub const root_inputs = @import("root_inputs.zig");
pub const slash_path = @import("slash_path.zig");

/// Owned by the calling solution revision. Consumers resolve a referenced
/// project's source imports through its published declaration boundary.
pub const ProjectReferenceRedirect = struct {
    source: []const u8,
    output: []const u8,
    /// Optional index into `Config.project_reference_configs` identifying
    /// the referenced project whose compiler options (`paths`, `base_url`,
    /// `paths_base_path`, `config_file_path`) apply when resolving imports
    /// inside this redirect's emitted declaration `output`.
    config_index: ?usize = null,
};

/// Compiler path-resolution options belonging to a referenced composite
/// project, used when resolving imports written inside its emitted `.d.ts`.
pub const ProjectReferenceConfig = struct {
    base_url: []const u8 = "",
    paths_base_path: []const u8 = "",
    config_file_path: []const u8 = "",
    paths: []const Config.PathEntry = &.{},
};

test "project reference imports use declarations and retain missing-output diagnostics" {
    const gpa = std.testing.allocator;
    var fs = VirtualFs.init(gpa);
    defer fs.deinit();
    try fs.addFile("/solution/lib/index.ts", "export const value: number = 1;");
    const redirects = [_]ProjectReferenceRedirect{.{ .source = "/solution/lib/index.ts", .output = "/solution/lib/dist/index.d.ts" }};
    var resolver = Resolver.init(gpa, fs.fs(), .{ .project_reference_redirects = &redirects });
    defer resolver.deinit();
    const missing = try resolver.resolve("../lib/index", "/solution/app/index.ts");
    try std.testing.expect(missing.missing_project_reference_output);
    try std.testing.expectEqualStrings(redirects[0].source, missing.path);
    try std.testing.expectEqualStrings(redirects[0].output, missing.project_reference_output.?);
    try fs.addFile(redirects[0].output, "export declare const value: number;");
    resolver.invalidateCaches();
    const published = try resolver.resolve("../lib/index", "/solution/app/index.ts");
    try std.testing.expect(published.is_declaration);
    try std.testing.expect(!published.missing_project_reference_output);
    try std.testing.expect(published.project_reference_output == null);
    try std.testing.expectEqualStrings(redirects[0].output, published.path);
}

/// Module resolution strategy. Maps to the `compilerOptions.moduleResolution`
/// option. Defaults follow tsc's rules in `getEmitModuleResolutionKind`.
pub const Strategy = enum {
    classic,
    node10,
    node16,
    nodenext,
    bundler,
};

/// How one import is resolved: as ECMAScript `import` or as CommonJS `require`.
pub const ResolutionMode = TypeReferenceResolutionMode;

pub const TypeReferenceResolutionMode = enum {
    import,
    require,
};

const node_import_conditions = [_][]const u8{ "import", "node" };
const node_require_conditions = [_][]const u8{ "require", "node" };
const bundler_import_conditions = [_][]const u8{"import"};
const bundler_require_conditions = [_][]const u8{"require"};

/// tsc-compatible display name for a resolution strategy, used in the
/// TS6087/TS6088 `--traceResolution` banner.
fn strategyName(s: Strategy) []const u8 {
    return switch (s) {
        .classic => "Classic",
        .node10 => "Node10",
        .node16 => "Node16",
        .nodenext => "NodeNext",
        .bundler => "Bundler",
    };
}

/// Module-resolution config. Caller-owned; kept as a slice borrowing
/// from the parsed tsconfig.
pub const Config = struct {
    strategy: Strategy = .bundler,
    /// True when `moduleResolution` was set explicitly (selects the
    /// TS6087 "Explicitly specified…" trace over the TS6088 default).
    explicit_strategy: bool = false,
    /// `compilerOptions.baseUrl`. Empty means unset.
    base_url: []const u8 = "",
    /// Directory of the config that declared `compilerOptions.paths`
    /// (TypeScript's internal `pathsBasePath`) when `baseUrl` is unset.
    paths_base_path: []const u8 = "",
    /// `compilerOptions.paths` — list of `(pattern, [target...])`.
    paths: []const PathEntry = &.{},
    /// `compilerOptions.moduleSuffixes`, probed before each extension.
    /// An explicit empty string preserves the ordinary unsuffixed lookup.
    module_suffixes: []const []const u8 = &.{},
    /// Fixed conditions for `package.json` `exports` and `imports`. Null
    /// picks them per import, from the module format of the importing file
    /// and the syntax of the import (tsgo `getModeForUsageLocation`).
    conditions: ?[]const []const u8 = null,
    /// `compilerOptions.customConditions`, preserved across importer-specific
    /// condition switches (`bundler` / `node16` import vs require modes).
    custom_conditions: []const []const u8 = &.{},
    /// `compilerOptions.resolvePackageJsonExports`. Null defers to strategy
    /// defaults (`true` for `node16`/`nodenext`/`bundler`, `false` otherwise).
    resolve_package_json_exports: ?bool = null,
    /// `compilerOptions.resolvePackageJsonImports`. Null defers to strategy
    /// defaults (`true` for `node16`/`nodenext`/`bundler`, `false` otherwise).
    resolve_package_json_imports: ?bool = null,
    /// Effective `compilerOptions.module`, when a caller has one.
    /// Bundler resolution uses this together with the importer
    /// format to pick `import` vs `require` conditions.
    module_kind: []const u8 = "",
    /// File extensions to probe for module specifiers without one.
    extensions: []const []const u8 = &.{ ".ts", ".tsx", ".d.ts", ".mts", ".cts", ".hm", ".home", ".d.hm", ".d.home", ".js", ".jsx", ".mjs", ".cjs" },
    /// True when `compilerOptions.allowImportingTsExtensions` is on.
    allow_ts_extensions: bool = false,
    /// True when `compilerOptions.resolveJsonModule` is on.
    resolve_json: bool = true,
    /// True when `compilerOptions.preserveSymlinks` is on; skips realpath
    /// canonicalization so symlinked modules resolve relative to their logical path.
    preserve_symlinks: bool = false,
    /// Output directory options used by modern package self-name
    /// resolution to map an `exports` target such as
    /// `./types/index.d.ts` or `./dist/index.js` back to the source
    /// input (`./index.ts`) before giving up.
    out_dir: []const u8 = "",
    declaration_dir: []const u8 = "",
    root_dir: []const u8 = "",
    /// `compilerOptions.rootDirs`, resolved by callers when available.
    /// Relative entries are interpreted relative to `config_file_path`.
    root_dirs: []const []const u8 = &.{},
    config_file_path: []const u8 = "",
    /// Project-reference redirect config name when a host resolves with
    /// compiler options borrowed from that referenced project. When set
    /// and tracing is active, resolution emits TS6215.
    project_reference_redirect_config: []const u8 = "",
    /// Optional current working directory used to render absolute paths in
    /// `--traceResolution` banners when callers pass relative CLI file paths.
    trace_cwd: []const u8 = "",
    project_reference_redirects: []const ProjectReferenceRedirect = &.{},
    project_reference_configs: []const ProjectReferenceConfig = &.{},
    /// True when source-to-output fallback should be surfaced as TS6305
    /// metadata for project-reference consumers. Plain package self-name
    /// fallback leaves this false so same-project imports remain clean.
    project_reference_output_diagnostics: bool = false,
    /// `compilerOptions.typeRoots` or harness `@typeRoots` roots.
    /// These are custom package-root directories such as `/a/types`;
    /// explicit `node_modules/@types` roots still use TypeScript's
    /// scoped-name mangling.
    type_roots: []const []const u8 = &.{},
    /// Project display name for automatic typings discovery traces.
    project_name: []const u8 = "",
    /// Automatic typings cache directory. When set, unresolved or JS-only
    /// bare module resolutions get one declaration-only retry under this
    /// directory's immediate `node_modules`, matching tsc's TS6140 path.
    typings_location: []const u8 = "",
    /// Host filesystem case sensitivity (`true` on Linux/default VFS, `false`
    /// on macOS/Windows). When `false`, directory-primed relative probes match
    /// basenames case-insensitively while still returning the requested path
    /// spelling so the program layer can deduplicate or emit TS1149/TS1261.
    use_case_sensitive_file_names: bool = true,

    pub const PathEntry = struct {
        pattern: []const u8,
        targets: []const []const u8,
    };

    /// Build a `Config.paths` slice from the parallel-array shape that
    /// `tsconfig.Paths` exposes (`patterns[i]` paired with
    /// `substitutions[i]`). The returned slice is allocated with
    /// `arena`; caller is responsible for the arena's lifetime.
    ///
    /// Pass-through helper so callers (driver / LSP / CLI) can wire
    /// `tsconfig.json` `baseUrl` + `paths` straight into the resolver
    /// without each one rolling its own glue.
    pub fn pathEntriesFromParallel(
        arena: std.mem.Allocator,
        patterns: []const []const u8,
        substitutions: []const []const []const u8,
    ) ![]PathEntry {
        std.debug.assert(patterns.len == substitutions.len);
        const out = try arena.alloc(PathEntry, patterns.len);
        for (patterns, 0..) |p, i| {
            out[i] = .{ .pattern = p, .targets = substitutions[i] };
        }
        return out;
    }
};

/// Result of resolving a specifier.
pub const Resolution = struct {
    /// The resolved file path, suitable for opening.
    path: []const u8,
    /// Where the resolution was driven through (informational).
    source: Source,
    /// True for `.d.ts` / `.d.hm` / `.d.home` summary files.
    is_declaration: bool,
    /// When the primary resolution went through `package.json`
    /// `exports` and landed on a non-declaration (JS) file under an
    /// ESM (`import`) importer, but a declaration file WOULD have
    /// resolved had `exports` been ignored, this holds that
    /// otherwise-unreachable declaration path. tsc uses it to emit
    /// the TS6278 "There are types at '{0}', but this result could
    /// not be resolved when respecting package.json \"exports\""
    /// elaboration on TS7016. Null when there is no such alternate.
    /// Borrowed from the resolver's arena like `path`.
    alternate_result: ?[]const u8 = null,
    /// When an `exports`/`imports` target under `declarationDir`/`outDir`
    /// was reverse-mapped to a source input because the emitted output
    /// file is absent, this is the missing output path. The checker uses
    /// it to report TS6305 instead of treating the source as a normal
    /// implementation-file resolution.
    project_reference_output: ?[]const u8 = null,
    missing_project_reference_output: bool = false,
    /// True when the package exports object contains an active
    /// `import`/`require` condition mapped to null. TypeScript treats
    /// that as a hard module-resolution failure even if the `types`
    /// condition can name a declaration file.
    blocked_by_exports_null: bool = false,
    /// True when resolution went through package.json `exports` or
    /// `imports`.
    package_json_map: bool = false,
    /// True only when a package.json `imports` wildcard pattern resolved
    /// this specifier. Used by rewriteRelativeImportExtensions diagnostics.
    package_imports_pattern: bool = false,
    /// tsc's package identity string for node_modules resolutions when
    /// the owning package.json has both `name` and `version`.
    package_id: ?[]const u8 = null,

    pub const Source = enum {
        relative,
        absolute,
        paths_mapping,
        node_modules,
        package_exports,
        package_main,
        index_file,
        type_roots,
        root_dirs,
    };
};

pub const ResolveError = error{
    OutOfMemory,
    NotFound,
    Ambiguous,
    InvalidSpecifier,
};

/// Filesystem abstraction. The driver / LSP injects a real
/// implementation; tests pass a `VirtualFs` that resolves from an
/// in-memory map.
pub const FileSystem = struct {
    /// Compiler-host filename identity, independent of the data volume's
    /// physical case sensitivity and realpath/symlink behavior.
    use_case_sensitive_file_names: bool = true,
    /// Directory of the standard libraries this host brings along, for
    /// projects without a usable TypeScript. Empty when it has none.
    library_directory: []const u8 = "",
    /// Off: programs get no default library, not even an installed one.
    default_libraries: bool = true,
    /// Function-pointer interface so the FS can be polymorphic.
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Returns true if `path` exists and is a regular file.
        fileExists: *const fn (self: *anyopaque, path: []const u8) bool,
        /// Returns true if `path` exists and is a directory.
        directoryExists: *const fn (self: *anyopaque, path: []const u8) bool,
        /// Reads the file's bytes into the given allocator. Caller frees.
        readFile: *const fn (self: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8,
        /// Lists immediate directory entries. Caller frees with `freeDirEntries`.
        readDir: *const fn (self: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]DirEntry,
        /// Returns the filesystem real path. Caller frees. A host may return
        /// native separators; `FileSystem.realpath` replaces them.
        realpath: *const fn (self: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8,
    };

    pub const DirEntry = struct {
        name: []const u8,
        is_dir: bool,
    };

    pub fn fileExists(self: FileSystem, path: []const u8) bool {
        return self.vtable.fileExists(self.ptr, path);
    }
    pub fn directoryExists(self: FileSystem, path: []const u8) bool {
        return self.vtable.directoryExists(self.ptr, path);
    }
    pub fn readFile(self: FileSystem, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        return self.vtable.readFile(self.ptr, gpa, path);
    }
    pub fn readDir(self: FileSystem, gpa: std.mem.Allocator, path: []const u8) anyerror![]DirEntry {
        return self.vtable.readDir(self.ptr, gpa, path);
    }
    pub fn realpath(self: FileSystem, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        return slash_path.normalize(try self.vtable.realpath(self.ptr, gpa, path));
    }

    pub fn freeDirEntries(gpa: std.mem.Allocator, entries: []DirEntry) void {
        for (entries) |entry| gpa.free(entry.name);
        gpa.free(entries);
    }
};

/// Module resolver. Caller owns the strings inside `Resolution`;
/// they're allocated from the resolver's arena.
/// Collects `--traceResolution` trace lines (tsc's `TSxxxx` resolution
/// trace messages). Each entry carries its TypeScript message code and
/// the fully-formatted text. Owns an arena for the text. When a
/// `Resolver` has no sink attached, tracing is a no-op (zero overhead),
/// so the resolver behaves identically with or without `--traceResolution`.
pub const TraceSink = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    /// Hard cap on collected trace lines — a safety bound so a pathological
    /// resolution closure can't grow the sink without limit.
    pub const max_entries: usize = 20_000;

    pub const Entry = struct { code: u32, text: []const u8 };

    pub fn init(gpa: std.mem.Allocator) TraceSink {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *TraceSink) void {
        self.arena.deinit();
    }
};

pub const Resolver = struct {
    gpa: std.mem.Allocator,
    fs: FileSystem,
    config: Config,
    arena: std.heap.ArenaAllocator,
    /// Optional `--traceResolution` sink. Null means tracing is off.
    trace: ?*TraceSink = null,
    /// Guards the once-per-program resolution-kind banner (TS6087/6088).
    resolution_kind_traced: bool = false,
    /// Per-(containing-file, specifier) resolution memo, mirroring tsc's
    /// module-resolution cache. The checker re-resolves the same
    /// specifiers many times during type-checking; without this every
    /// reference re-walks the filesystem (and, under `--traceResolution`,
    /// re-emits the whole trace, which exploded the trace volume). Keyed
    /// by `"<containing-file>\x00<specifier>"` (owned in `arena`); value
    /// `null` memoizes a `NotFound`. Importer extensions and effective
    /// module kind can select different bundler conditions in one directory.
    cache: std.StringHashMapUnmanaged(?Resolution) = .empty,
    /// Directory snapshots for extensionless relative imports. A single
    /// listing preserves the configured candidate order while avoiding one
    /// failing open per extension for every sibling import in a large graph.
    /// Keyed with `FileNameContext` so non-ASCII Unicode paths case-fold cleanly.
    relative_file_directories: std.HashMapUnmanaged([]const u8, void, FileNameContext, 80) = .empty,
    relative_files: std.HashMapUnmanaged([]const u8, void, FileNameContext, 80) = .empty,
    /// Arena-backed parsed `package.json` cache (null = missing or invalid JSON).
    package_json_cache: std.StringHashMapUnmanaged(?std.json.ObjectMap) = .empty,
    package_type_module_by_directory: std.StringHashMapUnmanaged(bool) = .empty,
    /// Per-file existence memo used by traced candidate probes. This
    /// mirrors tsc's lower-level lookup cache so repeated candidates can
    /// report TS6239/TS6240 instead of hitting the filesystem again.
    file_exists_cache: std.StringHashMapUnmanaged(bool) = .empty,
    directory_exists_cache: std.StringHashMapUnmanaged(bool) = .empty,
    /// Watch mode retains file probes that failed before a resolution either
    /// succeeded or failed. A later creation at one of these paths can change
    /// import priority even when no admitted source is edited.
    watch_failed_lookup_capture: bool = false,
    watch_failed_lookup_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// Each package.json consulted by a watch-mode resolution, mapped to
    /// the source files whose module lookups depend on that metadata.
    watch_package_json_importers: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty,
    watch_resolution_importer: ?[]const u8 = null,
    /// Set transiently by `attachExportsAlternateResult` while probing
    /// the exports-disabled "alternate" resolution. In this mode the
    /// legacy `main`/`types`/`module` fields only count when they
    /// produce a declaration file, so a JS-only `main` falls through to
    /// the sibling `@types/<pkg>` package (mirroring tsc's
    /// declaration-only alternate pass).
    alternate_mode: bool = false,
    /// Set when an `exports`/`imports` map entry is resolved under a
    /// project with `outDir`/`declarationDir` but no way to establish the
    /// project root (no `rootDir`, no config file) — tsc's TS2209/TS2210.
    /// tsc reports this and leaves the specifier UNRESOLVED (the import's
    /// would-be TS2307 is suppressed in favour of this). Cleared at the
    /// start of each `resolve`; the bridge/checker reads it after a failed
    /// resolution. Arena-allocated.
    ambiguous_root: ?AmbiguousRoot = null,
    /// Conditions of the resolution in progress.
    active_conditions: []const []const u8 = &node_import_conditions,
    /// Set for the duration of `resolveWithMode`.
    mode_override: ?ResolutionMode = null,
    /// Imports whose syntax decides their mode, by importing file and then
    /// specifier: `import x = require()`, `import()` in a CommonJS file, and
    /// type-only imports with a `resolution-mode` attribute.
    usage_modes: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(ResolutionMode)) = .empty,

    /// A TS2209 (exports) / TS2210 (imports) project-root-ambiguous record:
    /// the map `entry` (`.`, `./sub`, `#imp`) and the `package.json` `file`
    /// it was declared in.
    pub const AmbiguousRoot = struct {
        entry: []const u8,
        file: []const u8,
        is_imports: bool,
    };

    pub fn init(gpa: std.mem.Allocator, fs: FileSystem, config: Config) Resolver {
        return .{
            .gpa = gpa,
            .fs = fs,
            .config = config,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Resolver) void {
        self.clearWatchPackageJsonImporters();
        var usage_modes = self.usage_modes.iterator();
        while (usage_modes.next()) |entry| {
            self.freeUsageModeKeys(entry.value_ptr);
            entry.value_ptr.deinit(self.gpa);
            self.gpa.free(entry.key_ptr.*);
        }
        self.usage_modes.deinit(self.gpa);
        self.watch_failed_lookup_paths.deinit(self.gpa);
        self.package_type_module_by_directory.deinit(self.gpa);
        self.package_json_cache.deinit(self.gpa);
        self.relative_files.deinit(self.gpa);
        self.relative_file_directories.deinit(self.gpa);
        self.file_exists_cache.deinit(self.gpa);
        self.directory_exists_cache.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Discard filesystem-dependent resolution facts between watch revisions.
    /// Returned Resolution slices borrow this arena, so callers must finish
    /// using them (and dispose of resolver adapters that cache them) first.
    /// Releasing the arena as well as the maps keeps repeated revisions from
    /// retaining every candidate path ever probed by the resolver.
    pub fn invalidateCaches(self: *Resolver) void {
        self.clearWatchPackageJsonImporters();
        self.watch_failed_lookup_paths.deinit(self.gpa);
        self.watch_failed_lookup_paths = .empty;
        self.package_type_module_by_directory.deinit(self.gpa);
        self.package_json_cache.deinit(self.gpa);
        self.relative_files.deinit(self.gpa);
        self.relative_file_directories.deinit(self.gpa);
        self.file_exists_cache.deinit(self.gpa);
        self.directory_exists_cache.deinit(self.gpa);
        self.cache.deinit(self.gpa);
        self.package_type_module_by_directory = .empty;
        self.package_json_cache = .empty;
        self.relative_files = .empty;
        self.relative_file_directories = .empty;
        self.file_exists_cache = .empty;
        self.directory_exists_cache = .empty;
        self.cache = .empty;
        self.ambiguous_root = null;
        self.alternate_mode = false;
        self.watch_resolution_importer = null;
        self.arena.deinit();
        self.arena = std.heap.ArenaAllocator.init(self.gpa);
    }

    fn loadPackageJson(self: *Resolver, pkg_path: []const u8) ?std.json.ObjectMap {
        if (self.package_json_cache.get(pkg_path)) |cached| return cached;
        const parsed_obj: ?std.json.ObjectMap = blk: {
            const bytes = self.fs.readFile(self.ar(), pkg_path) catch break :blk null;
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.ar(), bytes, .{}) catch break :blk null;
            if (parsed != .object) break :blk null;
            break :blk parsed.object;
        };
        if (self.ar().dupe(u8, pkg_path)) |key| {
            self.package_json_cache.put(self.gpa, key, parsed_obj) catch {};
        } else |_| {}
        return parsed_obj;
    }

    /// The returned paths borrow the resolver arena and remain valid only
    /// until the next cache invalidation. The caller owns the outer slice.
    pub fn watchFailedLookupPaths(self: *Resolver, allocator: std.mem.Allocator) error{OutOfMemory}![][]const u8 {
        const paths = try allocator.alloc([]const u8, self.watch_failed_lookup_paths.count());
        var it = self.watch_failed_lookup_paths.iterator();
        var index: usize = 0;
        while (it.next()) |entry| {
            paths[index] = entry.key_ptr.*;
            index += 1;
        }
        return paths;
    }

    fn clearWatchPackageJsonImporters(self: *Resolver) void {
        var it = self.watch_package_json_importers.iterator();
        while (it.next()) |entry| entry.value_ptr.deinit(self.gpa);
        self.watch_package_json_importers.deinit(self.gpa);
        self.watch_package_json_importers = .empty;
    }

    /// Returned paths and importer keys borrow the resolver arena. A watch
    /// revision consumes them before invalidating resolution caches.
    pub fn watchPackageJsonPaths(self: *Resolver, allocator: std.mem.Allocator) error{OutOfMemory}![][]const u8 {
        const paths = try allocator.alloc([]const u8, self.watch_package_json_importers.count());
        var it = self.watch_package_json_importers.iterator();
        var index: usize = 0;
        while (it.next()) |entry| {
            paths[index] = entry.key_ptr.*;
            index += 1;
        }
        return paths;
    }

    pub fn watchPackageJsonImporters(self: *Resolver, path: []const u8) ?*const std.StringHashMapUnmanaged(void) {
        return self.watch_package_json_importers.getPtr(path);
    }

    fn recordWatchPackageJson(self: *Resolver, path: []const u8) ResolveError!void {
        const importer = self.watch_resolution_importer orelse return;
        const entry = self.watch_package_json_importers.getOrPut(self.gpa, path) catch return error.OutOfMemory;
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        if (entry.value_ptr.contains(importer)) return;
        const owned_importer = self.ar().dupe(u8, importer) catch return error.OutOfMemory;
        entry.value_ptr.put(self.gpa, owned_importer, {}) catch return error.OutOfMemory;
    }

    fn recordWatchFailedLookup(self: *Resolver, path: []const u8) ResolveError!void {
        if (!self.watch_failed_lookup_capture or self.watch_failed_lookup_paths.contains(path)) return;
        const key = self.ar().dupe(u8, path) catch return error.OutOfMemory;
        self.watch_failed_lookup_paths.put(self.gpa, key, {}) catch return error.OutOfMemory;
    }

    pub fn containingPackageIsTypeModule(self: *Resolver, containing_file: []const u8) bool {
        // This lookup also determines the implied format of the source
        // itself. Outside resolve(), record its package-scope probes against
        // that source so a watch observes a new or changed package.json.
        const prior_importer = self.watch_resolution_importer;
        if (self.watch_failed_lookup_capture and prior_importer == null) {
            self.watch_resolution_importer = containing_file;
        }
        defer self.watch_resolution_importer = prior_importer;
        const directory = dirname(containing_file);
        if (self.trace == null) {
            if (self.package_type_module_by_directory.get(directory)) |cached| {
                // Another source in this directory still needs its own
                // metadata dependency, even though the parsed type is cached.
                if (self.watch_failed_lookup_capture) _ = self.getPackageScope(containing_file) catch null;
                return cached;
            }
        }
        const is_type_module = blk: {
            const scope = self.getPackageScope(containing_file) catch break :blk false;
            const package = scope orelse break :blk false;
            const obj = self.loadPackageJson(package.pkg_json) orelse break :blk false;
            const type_value = obj.get("type") orelse break :blk false;
            break :blk type_value == .string and std.mem.eql(u8, type_value.string, "module");
        };
        if (self.trace == null) {
            const key = self.ar().dupe(u8, directory) catch return is_type_module;
            self.package_type_module_by_directory.put(self.gpa, key, is_type_module) catch {};
        }
        return is_type_module;
    }

    /// Best-effort rendering of the probe extension set for the
    /// "target file types: {1}" trace slot. Honestly reports the
    /// extensions Home actually probes (rendered into the trace sink's
    /// arena). Only called when a sink is attached.
    fn targetFileTypesText(self: *Resolver) []const u8 {
        const sink = self.trace orelse return "";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const a = sink.arena.allocator();
        buf.append(a, '[') catch return "[]";
        for (self.config.extensions, 0..) |ext, i| {
            if (i != 0) buf.appendSlice(a, ", ") catch return "[]";
            buf.append(a, '\'') catch return "[]";
            buf.appendSlice(a, ext) catch return "[]";
            buf.append(a, '\'') catch return "[]";
        }
        buf.append(a, ']') catch return "[]";
        return buf.items;
    }

    fn conditionsText(self: *Resolver) []const u8 {
        const sink = self.trace orelse return "";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const a = sink.arena.allocator();
        var emitted: usize = 0;
        for (self.active_conditions) |condition| {
            if (emitted != 0) buf.appendSlice(a, ", ") catch return "";
            buf.append(a, '\'') catch return "";
            buf.appendSlice(a, condition) catch return "";
            buf.append(a, '\'') catch return "";
            emitted += 1;
        }
        for (self.config.custom_conditions) |condition| {
            var seen = false;
            for (self.active_conditions) |base| {
                if (std.mem.eql(u8, base, condition)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (emitted != 0) buf.appendSlice(a, ", ") catch return "";
            buf.append(a, '\'') catch return "";
            buf.appendSlice(a, condition) catch return "";
            buf.append(a, '\'') catch return "";
            emitted += 1;
        }
        return buf.items;
    }

    /// Append a `--traceResolution` line (no-op when no sink is attached).
    /// Capped at `TraceSink.max_entries`: resolving a full type/lib
    /// closure (e.g. during declaration emit) can drive an enormous
    /// number of resolutions, and an uncapped sink would grow without
    /// bound. The cap is far above what any human reads for diagnosis.
    fn traceMsg(self: *Resolver, code: u32, comptime fmt: []const u8, args: anytype) void {
        const sink = self.trace orelse return;
        if (sink.entries.items.len >= TraceSink.max_entries) return;
        const a = sink.arena.allocator();
        const text = std.fmt.allocPrint(a, fmt, args) catch return;
        sink.entries.append(a, .{ .code = code, .text = text }) catch {};
    }

    fn traceResolutionUsingProjectReference(self: *Resolver) void {
        if (self.config.project_reference_redirect_config.len == 0) return;
        self.traceMsg(
            6215,
            "Using compiler options of project reference redirect '{s}'.",
            .{self.config.project_reference_redirect_config},
        );
    }

    /// Resolve `specifier` from a file located at `containing_file`.
    /// `containing_file` is the importer; specifier is its argument
    /// to `import`/`require`/`from`. Memoizes per (directory, specifier)
    /// and wraps `resolveImpl` with tsc's per-resolution entry/exit
    /// banner traces (TS6086/6089/6090) — emitted only on a cache MISS,
    /// so repeated resolutions of the same specifier don't re-walk the
    /// filesystem or re-emit traces.
    pub fn resolve(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!Resolution {
        if (specifier.len == 0) return error.InvalidSpecifier;
        const prior_watch_importer = self.watch_resolution_importer;
        if (self.watch_failed_lookup_capture) self.watch_resolution_importer = containing_file;
        defer self.watch_resolution_importer = prior_watch_importer;
        // Fresh per-resolution: any TS2209/TS2210 ambiguity is recorded
        // during this call and read by the caller immediately after.
        self.ambiguous_root = null;
        const mode = self.modeForUsage(specifier, containing_file);
        const saved_conditions = self.active_conditions;
        self.active_conditions = self.conditionsForMode(mode);
        defer self.active_conditions = saved_conditions;

        // Cache key: "<containing-file>\x00<mode><specifier>" interned in
        // the resolver arena. Conditions vary by the format of the importing
        // file and by the syntax of the import, so a directory-only key
        // would incorrectly share package-export results.
        // On allocation failure, fall through to an uncached resolve. The
        // lookup key is temporary; only a stored entry copies it into the
        // arena, so repeated hits (program closure rounds re-resolve every
        // import) do not grow the arena.
        // Assemble the temporary "<containing-file>\x00<mode><specifier>" key
        // in a stack buffer so common cache hits do zero heap allocations while
        // keeping the exact contiguous StringHashMap / one-shot Wyhash fast
        // path (#851). Only oversized keys (>512 bytes) allocate temporarily,
        // and only cache misses copy the key into the resolver arena.
        var stack_key_buf: [512]u8 = undefined;
        const key_len = containing_file.len + 2 + specifier.len;
        const heap_key = if (key_len > stack_key_buf.len)
            self.gpa.alloc(u8, key_len) catch return self.resolveTraced(specifier, containing_file)
        else
            null;
        defer if (heap_key) |buf| self.gpa.free(buf);
        const lookup = if (heap_key) |buf| buf else stack_key_buf[0..key_len];
        @memcpy(lookup[0..containing_file.len], containing_file);
        lookup[containing_file.len] = 0;
        lookup[containing_file.len + 1] = if (mode == .import) 'i' else 'r';
        @memcpy(lookup[containing_file.len + 2 ..], specifier);
        if (self.cache.get(lookup)) |cached| return cached orelse error.NotFound;
        const result = self.resolveTraced(specifier, containing_file);
        // Don't memoize a TS2209/TS2210-ambiguous failure: the ambiguity is
        // reported per importing file, so each resolve must re-run and
        // re-stash `ambiguous_root` (a cached null would suppress it for the
        // 2nd+ importer).
        const memoize = if (result) |_| true else |e| e == error.NotFound and self.ambiguous_root == null;
        if (memoize) {
            const key = self.arena.allocator().dupe(u8, lookup) catch return result;
            self.cache.put(self.gpa, key, result catch null) catch {};
        }
        return result;
    }

    /// Resolve an import whose own syntax or attributes decide its mode.
    pub fn resolveWithMode(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
        mode: ResolutionMode,
    ) ResolveError!Resolution {
        const saved = self.mode_override;
        self.mode_override = mode;
        defer self.mode_override = saved;
        return self.resolve(specifier, containing_file);
    }

    /// Forget the usage modes recorded for a file, before it is scanned again.
    pub fn clearUsageModes(self: *Resolver, containing_file: []const u8) void {
        const modes = self.usage_modes.getPtr(containing_file) orelse return;
        self.freeUsageModeKeys(modes);
        modes.clearRetainingCapacity();
    }

    fn freeUsageModeKeys(self: *Resolver, modes: *const std.StringHashMapUnmanaged(ResolutionMode)) void {
        var specifiers = modes.keyIterator();
        while (specifiers.next()) |specifier| self.gpa.free(specifier.*);
    }

    /// Record the mode of one import, so later lookups of the same specifier
    /// from the same file agree with how the file was loaded. A mode comes from
    /// the source text, so it outlives `invalidateCaches` and owns its keys.
    pub fn recordUsageMode(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
        mode: ResolutionMode,
    ) error{OutOfMemory}!void {
        const modes = self.usage_modes.getPtr(containing_file) orelse blk: {
            const file = try self.gpa.dupe(u8, containing_file);
            errdefer self.gpa.free(file);
            try self.usage_modes.put(self.gpa, file, .empty);
            break :blk self.usage_modes.getPtr(file).?;
        };
        if (modes.getPtr(specifier)) |recorded| {
            recorded.* = mode;
            return;
        }
        const owned = try self.gpa.dupe(u8, specifier);
        errdefer self.gpa.free(owned);
        try modes.put(self.gpa, owned, mode);
    }

    pub fn usesNodeStrategy(self: *const Resolver) bool {
        return self.config.strategy == .node16 or self.config.strategy == .nodenext;
    }

    fn modeForUsage(self: *Resolver, specifier: []const u8, containing_file: []const u8) ResolutionMode {
        if (self.mode_override) |mode| return mode;
        if (self.usage_modes.getPtr(containing_file)) |modes| {
            if (modes.get(specifier)) |mode| return mode;
        }
        return self.modeForFile(containing_file);
    }

    /// tsgo `GetEmitModuleFormatOfFileWorker`.
    fn modeForFile(self: *Resolver, containing_file: []const u8) ResolutionMode {
        if (std.mem.endsWith(u8, containing_file, ".cts") or
            std.mem.endsWith(u8, containing_file, ".cjs")) return .require;
        if (std.mem.endsWith(u8, containing_file, ".mts") or
            std.mem.endsWith(u8, containing_file, ".mjs")) return .import;
        if (self.usesNodeStrategy()) {
            // Not part of the resolution that is being traced.
            const saved_trace = self.trace;
            self.trace = null;
            defer self.trace = saved_trace;
            return if (self.containingPackageIsTypeModule(containing_file)) .import else .require;
        }
        return if (std.ascii.eqlIgnoreCase(self.config.module_kind, "commonjs")) .require else .import;
    }

    /// tsgo `GetConditions`: every strategy except `bundler` adds `node`.
    fn conditionsForMode(self: *const Resolver, mode: ResolutionMode) []const []const u8 {
        if (self.config.conditions) |fixed| return fixed;
        if (self.config.strategy == .bundler) return switch (mode) {
            .import => &bundler_import_conditions,
            .require => &bundler_require_conditions,
        };
        return switch (mode) {
            .import => &node_import_conditions,
            .require => &node_require_conditions,
        };
    }

    /// Resolve a triple-slash `<reference types="...">` directive.
    /// Kept as a sibling API to module resolution because tsc traces
    /// type-reference directives with their own TS6116/6119/6120/etc.
    /// banners and searches custom `typeRoots` before `node_modules/@types`.
    pub fn resolveTypeReferenceDirective(
        self: *Resolver,
        directive: []const u8,
        containing_file: []const u8,
    ) ResolveError!Resolution {
        if (directive.len == 0) return error.InvalidSpecifier;
        const saved_conditions = self.active_conditions;
        if (self.mode_override == null) {
            self.active_conditions = self.conditionsForMode(self.modeForFile(containing_file));
        }
        defer self.active_conditions = saved_conditions;
        if (self.trace != null) {
            if (try self.typeReferenceRootDir(containing_file)) |root_dir| {
                self.traceMsg(6116, "======== Resolving type reference directive '{s}', containing file '{s}', root directory '{s}'. ========", .{ directive, containing_file, root_dir });
            } else {
                self.traceMsg(6242, "======== Resolving type reference directive '{s}', containing file '{s}'. ========", .{ directive, containing_file });
            }
            self.traceResolutionUsingProjectReference();
        }
        const result = self.resolveTypeReferenceDirectiveImpl(directive, containing_file);
        if (result) |found| {
            const primary = if (found.primary) "true" else "false";
            if (found.resolution.package_id) |package_id| {
                self.traceMsg(6219, "======== Type reference directive '{s}' was successfully resolved to '{s}' with Package ID '{s}', primary: {s}. ========", .{ directive, found.resolution.path, package_id, primary });
            } else {
                self.traceMsg(6119, "======== Type reference directive '{s}' was successfully resolved to '{s}', primary: {s}. ========", .{ directive, found.resolution.path, primary });
            }
            return found.resolution;
        } else |e| {
            if (e == error.NotFound) {
                self.traceMsg(6120, "======== Type reference directive '{s}' was not resolved. ========", .{directive});
            }
            return e;
        }
    }

    /// Expand wildcard entries in `compilerOptions.types` using the
    /// package directories visible from the effective type roots. This
    /// mirrors tsgo's `GetAutomaticTypeDirectiveNames`: literal entries
    /// retain their position, each `*` expands to the sorted visible
    /// packages, duplicates are removed, and packages marked with a null
    /// `typings` field are omitted.
    pub fn expandTypeDirectiveNames(
        self: *Resolver,
        gpa: std.mem.Allocator,
        configured_names: []const []const u8,
        current_directory: []const u8,
    ) ResolveError![]const []const u8 {
        var uses_wildcard = false;
        for (configured_names) |name| {
            if (std.mem.eql(u8, name, "*")) {
                uses_wildcard = true;
                break;
            }
        }
        if (!uses_wildcard) {
            var copied = std.ArrayListUnmanaged([]const u8).empty;
            errdefer {
                freeOwnedStringItems(gpa, copied.items);
                copied.deinit(gpa);
            }
            for (configured_names) |name| {
                const owned = gpa.dupe(u8, name) catch return error.OutOfMemory;
                copied.append(gpa, owned) catch {
                    gpa.free(owned);
                    return error.OutOfMemory;
                };
            }
            return copied.toOwnedSlice(gpa) catch error.OutOfMemory;
        }

        var wildcard_names = std.ArrayListUnmanaged([]const u8).empty;
        defer {
            freeOwnedStringItems(gpa, wildcard_names.items);
            wildcard_names.deinit(gpa);
        }
        var seen_wildcards = std.StringHashMapUnmanaged(void).empty;
        defer seen_wildcards.deinit(gpa);

        if (self.config.type_roots.len != 0) {
            for (self.config.type_roots) |root| {
                try self.collectTypeRootPackageNames(gpa, root, &wildcard_names, &seen_wildcards);
            }
        } else {
            var dir = if (current_directory.len == 0) "/" else current_directory;
            while (true) {
                const root = try self.joinPath(dir, "node_modules/@types");
                try self.collectTypeRootPackageNames(gpa, root, &wildcard_names, &seen_wildcards);
                if (dir.len == 0 or std.mem.eql(u8, dir, "/")) break;
                const parent = dirname(dir);
                if (std.mem.eql(u8, parent, dir)) break;
                dir = parent;
            }
        }
        std.mem.sort([]const u8, wildcard_names.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);

        var result = std.ArrayListUnmanaged([]const u8).empty;
        errdefer {
            freeOwnedStringItems(gpa, result.items);
            result.deinit(gpa);
        }
        var seen_result = std.StringHashMapUnmanaged(void).empty;
        defer seen_result.deinit(gpa);
        for (configured_names) |configured| {
            if (!std.mem.eql(u8, configured, "*")) {
                if (seen_result.contains(configured)) continue;
                const owned = gpa.dupe(u8, configured) catch return error.OutOfMemory;
                result.append(gpa, owned) catch {
                    gpa.free(owned);
                    return error.OutOfMemory;
                };
                seen_result.put(gpa, owned, {}) catch return error.OutOfMemory;
                continue;
            }
            for (wildcard_names.items) |name| {
                if (seen_result.contains(name)) continue;
                const owned = gpa.dupe(u8, name) catch return error.OutOfMemory;
                result.append(gpa, owned) catch {
                    gpa.free(owned);
                    return error.OutOfMemory;
                };
                seen_result.put(gpa, owned, {}) catch return error.OutOfMemory;
            }
        }
        return result.toOwnedSlice(gpa) catch error.OutOfMemory;
    }

    fn collectTypeRootPackageNames(
        self: *Resolver,
        gpa: std.mem.Allocator,
        root: []const u8,
        names: *std.ArrayListUnmanaged([]const u8),
        seen: *std.StringHashMapUnmanaged(void),
    ) ResolveError!void {
        if (!self.fs.directoryExists(root)) return;
        const entries = self.fs.readDir(gpa, root) catch return;
        defer FileSystem.freeDirEntries(gpa, entries);
        for (entries) |entry| {
            if (!entry.is_dir or entry.name.len == 0 or entry.name[0] == '.') continue;
            if (seen.contains(entry.name)) continue;
            const package_dir = try self.joinPath(root, entry.name);
            const package_json = try self.joinPath(package_dir, "package.json");
            if (self.typePackageHasNullTypings(package_json)) continue;
            const owned = gpa.dupe(u8, entry.name) catch return error.OutOfMemory;
            names.append(gpa, owned) catch {
                gpa.free(owned);
                return error.OutOfMemory;
            };
            seen.put(gpa, owned, {}) catch return error.OutOfMemory;
        }
    }

    fn typePackageHasNullTypings(self: *Resolver, package_json: []const u8) bool {
        if (!self.fs.fileExists(package_json)) return false;
        const obj = self.loadPackageJson(package_json) orelse return false;
        const typings = obj.get("typings") orelse return false;
        return typings == .null;
    }

    /// Resolve a triple-slash `<reference types="...">` directive with
    /// an explicit `resolution-mode` attribute. TypeScript applies that
    /// requested ESM/CJS condition set to package exports even when the
    /// surrounding project otherwise uses a legacy resolver.
    pub fn resolveTypeReferenceDirectiveWithMode(
        self: *Resolver,
        directive: []const u8,
        containing_file: []const u8,
        mode: TypeReferenceResolutionMode,
    ) ResolveError!Resolution {
        const saved_strategy = self.config.strategy;
        const saved_conditions = self.active_conditions;
        const saved_mode = self.mode_override;
        self.mode_override = mode;
        self.config.strategy = switch (saved_strategy) {
            .classic, .node10 => .bundler,
            else => saved_strategy,
        };
        self.active_conditions = switch (mode) {
            .import => &node_import_conditions,
            .require => &node_require_conditions,
        };
        defer {
            self.config.strategy = saved_strategy;
            self.active_conditions = saved_conditions;
            self.mode_override = saved_mode;
        }
        return self.resolveTypeReferenceDirective(directive, containing_file);
    }

    fn traceDisplayPath(self: *Resolver, path: []const u8) []const u8 {
        if (self.config.trace_cwd.len == 0 or std.fs.path.isAbsolute(path)) return path;
        return slash_path.resolve(self.arena.allocator(), &.{ self.config.trace_cwd, path }) catch path;
    }

    /// `resolveImpl` plus the TS6086/6089/6090 banner traces. Separated
    /// so `resolve` can apply the memo around it.
    fn resolveTraced(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!Resolution {
        if (self.trace != null) {
            self.traceMsg(6086, "======== Resolving module '{s}' from '{s}'. ========", .{ specifier, self.traceDisplayPath(containing_file) });
            const kind = strategyName(self.config.strategy);
            if (self.config.explicit_strategy) {
                self.traceMsg(6087, "Explicitly specified module resolution kind: '{s}'.", .{kind});
            } else {
                self.traceMsg(6088, "Module resolution kind is not specified, using '{s}'.", .{kind});
            }
            self.resolution_kind_traced = true;
            self.traceResolutionUsingProjectReference();
        }
        var traced_path: []const u8 = "";
        const result: ResolveError!Resolution = if (self.resolveImpl(specifier, containing_file)) |resolved| blk: {
            var redirected = resolved;
            if (!self.config.preserve_symlinks and isAbsolute(redirected.path) and
                std.mem.indexOf(u8, redirected.path, "/node_modules/") != null)
            {
                const rp = try self.realPath(redirected.path);
                if (!std.mem.eql(u8, rp, redirected.path)) {
                    redirected.path = rp;
                }
            }
            traced_path = redirected.path;
            for (self.config.project_reference_redirects) |reference| {
                if (!self.pathsMatch(redirected.path, reference.source) and
                    !self.pathsMatch(resolved.path, reference.source)) continue;
                if (try self.fileExistsTraced(reference.output)) {
                    redirected.path = try self.arena.allocator().dupe(u8, reference.output);
                    redirected.is_declaration = true;
                    redirected.project_reference_output = null;
                } else {
                    redirected.path = try self.arena.allocator().dupe(u8, reference.source);
                    redirected.project_reference_output = try self.arena.allocator().dupe(u8, reference.output);
                    redirected.missing_project_reference_output = true;
                }
                break;
            }
            break :blk redirected;
        } else |err| err;
        if (result) |r| {
            if (self.trace != null) {
                const display_resolved = self.traceDisplayPath(if (traced_path.len != 0) traced_path else r.path);
                if (r.package_id) |package_id| {
                    self.traceMsg(6218, "======== Module name '{s}' was successfully resolved to '{s}' with Package ID '{s}'. ========", .{ specifier, display_resolved, package_id });
                } else {
                    self.traceMsg(6089, "======== Module name '{s}' was successfully resolved to '{s}'. ========", .{ specifier, display_resolved });
                }
            }
        } else |_| {
            if (self.trace != null) {
                self.traceMsg(6090, "======== Module name '{s}' was not resolved. ========", .{specifier});
            }
        }
        return self.tryResolveFromTypingsLocation(specifier, result);
    }

    fn tryResolveFromTypingsLocation(
        self: *Resolver,
        specifier: []const u8,
        original_result: ResolveError!Resolution,
    ) ResolveError!Resolution {
        if (self.config.typings_location.len == 0 or
            isRelative(specifier) or
            isAbsolute(specifier))
        {
            return original_result;
        }

        if (original_result) |r| {
            if (isSupportedTsOrJsonPath(r.path)) return r;
        } else |err| {
            if (err != error.NotFound) return err;
        }

        self.traceMsg(
            6140,
            "Auto discovery for typings is enabled in project '{s}'. Running extra resolution pass for module '{s}' using cache location '{s}'.",
            .{ self.config.project_name, specifier, self.config.typings_location },
        );
        if (try self.tryAutomaticTypingsLocation(specifier)) |r| return r;
        return original_result;
    }

    fn tryAutomaticTypingsLocation(
        self: *Resolver,
        specifier: []const u8,
    ) ResolveError!?Resolution {
        const declaration_extensions = [_][]const u8{ ".d.ts", ".d.mts", ".d.cts", ".d.hm", ".d.home" };
        const saved_exts = self.config.extensions;
        const saved_resolve_json = self.config.resolve_json;
        self.config.extensions = &declaration_extensions;
        self.config.resolve_json = false;
        defer {
            self.config.extensions = saved_exts;
            self.config.resolve_json = saved_resolve_json;
        }

        const nm = try self.joinPath(self.config.typings_location, "node_modules");
        if (!self.fs.directoryExists(nm)) {
            self.traceMsg(6148, "Directory '{s}' does not exist, skipping all lookups in it.", .{nm});
            return null;
        }

        const split = packageNameSplit(specifier);
        const pkg_root = try self.joinPath(nm, split.name);
        const root_pkg_json = try self.joinPath(pkg_root, "package.json");
        const has_root_pkg_json = self.fs.fileExists(root_pkg_json);
        if (split.subpath.len > 0) {
            if (has_root_pkg_json) {
                const sub_outcome = try self.resolvePackageSubpath(pkg_root, root_pkg_json, split.subpath);
                switch (sub_outcome) {
                    .resolved => |r| if (r.is_declaration) {
                        return try self.withPackageId(.{ .path = r.path, .source = .node_modules, .is_declaration = true }, pkg_root, root_pkg_json, false);
                    },
                    .blocked => return null,
                    .none => {},
                }
            }
        } else if (has_root_pkg_json) {
            const root_outcome = try self.resolvePackageSubpath(pkg_root, root_pkg_json, ".");
            switch (root_outcome) {
                .resolved => |r| if (r.is_declaration) {
                    return try self.withPackageId(.{ .path = r.path, .source = .node_modules, .is_declaration = true }, pkg_root, root_pkg_json, false);
                },
                .blocked => return null,
                .none => {},
            }
        }

        if (try self.tryAtTypesFallback(nm, split.name, split.subpath)) |r| return r;

        const candidate = try self.joinPath(nm, specifier);
        if (try self.tryFileWithExtensions(candidate)) |r| {
            if (r.is_declaration) return .{ .path = r.path, .source = .node_modules, .is_declaration = true };
        }
        if (try self.tryDirectoryIndex(candidate)) |r| {
            if (r.is_declaration) return .{ .path = r.path, .source = .node_modules, .is_declaration = true };
        }
        return null;
    }

    fn resolveImpl(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!Resolution {
        if (specifier.len == 0) return error.InvalidSpecifier;

        // Relative or absolute path.
        if (isRelative(specifier)) {
            const dir = dirname(containing_file);
            // tsc accepts a bare `.` (and `..`) as a relative directory
            // specifier — `import x from "."` resolves to `./index.{ts,…}`
            // (mirrors `importFromDot.ts`). tsgo's
            // `normalizePathForCJSResolution` generalizes this: any final
            // `.`/`..` component (`"../.."`) names a directory, so the
            // candidate keeps a trailing separator after normalization.
            const normalized: []const u8 = if (endsWithDotComponent(specifier))
                std.fmt.allocPrint(self.ar(), "{s}/", .{specifier}) catch return error.OutOfMemory
            else
                specifier;
            const joined = try self.joinPath(dir, normalized);
            if (knownExtension(joined) == null and self.config.module_suffixes.len == 0) {
                self.primeRelativeFileDirectory(joined);
            }
            if (try self.tryFileWithExtensions(joined)) |r| return r;
            if (try self.tryDirectoryIndex(joined)) |r| return r;
            if (try self.tryRootDirs(normalized, joined)) |r| return r;
            return error.NotFound;
        }
        if (isAbsolute(specifier)) {
            if (try self.tryFileWithExtensions(specifier)) |r| return r;
            if (try self.tryDirectoryIndex(specifier)) |r| return r;
            return error.NotFound;
        }

        // Bare specifier — paths mapping → `#imports` → self-name → node_modules → typeRoots.
        const resolution_mode = if (self.hasCondition("import")) "ESM" else "CJS";
        self.traceMsg(6402, "Resolving in {s} mode with conditions {s}.", .{ resolution_mode, self.conditionsText() });
        if (try self.tryPathsMapping(specifier, containing_file)) |r| return r;
        if (self.config.strategy == .classic) {
            const dir = dirname(containing_file);
            const joined = try self.joinPath(dir, specifier);
            if (try self.tryFileWithExtensions(joined)) |r| return r;
            if (try self.tryDirectoryIndex(joined)) |r| return r;
        }
        // The modern resolvers (node16/nodenext/bundler) honor a few
        // package.json-scope-relative lookups BEFORE walking node_modules,
        // matching tsc's `resolveModuleName` order (`loadModuleFromImports`
        // then `loadModuleFromSelfNameReference`). The legacy `node10` and
        // `classic` strategies skip both — they only ever consult
        // node_modules / `main` (no `exports`-scoped indirection).
        // `#`-prefixed private subpath imports are gated by `resolvePackageJsonImports`.
        if (self.importsResolutionEnabled() and specifier.len > 0 and specifier[0] == '#') {
            if (std.mem.eql(u8, specifier, "#") or
                (std.mem.startsWith(u8, specifier, "#/") and !self.importsPatternRootEnabled()))
            {
                self.traceMsg(6272, "Invalid import specifier '{s}' has no possible resolutions.", .{specifier});
                return error.NotFound;
            }
            if (try self.tryImportsMapping(specifier, containing_file)) |r| return r;
            // A `#`-prefixed specifier never resolves through
            // node_modules; if the imports map didn't cover it, it's
            // unresolved (tsc treats `#`-specifiers as scope-private).
            return error.NotFound;
        }
        if (self.exportsResolutionEnabled()) {
            // Self-name: `import "<own-name>/sub"` from inside a package
            // whose `package.json` declares a matching `name` + `exports`.
            if (try self.trySelfNameReference(specifier, containing_file)) |r| return r;
        }
        if (looksLikeAbsoluteUriSpecifier(specifier)) {
            self.traceMsg(
                6164,
                "Skipping module '{s}' that looks like an absolute URI, target file types: {s}.",
                .{ specifier, self.targetFileTypesText() },
            );
            return error.NotFound;
        }
        if (try self.tryNodeModules(specifier, containing_file)) |r| {
            return try self.attachExportsAlternateResult(r, specifier, containing_file);
        }
        if (try self.tryTypeRoots(specifier)) |r| return r;
        return error.NotFound;
    }

    const TypeReferenceLookup = struct {
        resolution: Resolution,
        primary: bool,
    };

    fn resolveTypeReferenceDirectiveImpl(
        self: *Resolver,
        directive: []const u8,
        containing_file: []const u8,
    ) ResolveError!TypeReferenceLookup {
        if (self.config.type_roots.len > 0) {
            self.traceMsg(6121, "Resolving with primary search path '{s}'.", .{self.typeRootsTraceText()});
            for (self.config.type_roots) |root| {
                if (root.len == 0) continue;
                if (try self.tryTypeReferenceRoot(root, directive)) |r| {
                    return .{ .resolution = r, .primary = true };
                }
            }
            if (isInferredTypesContainingFile(containing_file)) {
                self.traceMsg(6265, "Resolving type reference directive for program that specifies custom typeRoots, skipping lookup in 'node_modules' folder.", .{});
                return error.NotFound;
            }
        }

        return self.resolveTypeReferenceDirectiveFromNodeModules(directive, containing_file);
    }

    fn resolveTypeReferenceDirectiveFromNodeModules(
        self: *Resolver,
        directive: []const u8,
        containing_file: []const u8,
    ) ResolveError!TypeReferenceLookup {
        if (containing_file.len == 0) {
            self.traceMsg(6122, "Root directory cannot be determined, skipping primary search paths.", .{});
            return error.NotFound;
        }

        var dir = dirname(containing_file);
        while (true) {
            const nm = try self.joinPath(dir, "node_modules");
            const at_types = try self.joinPath(nm, "@types");
            if (try self.tryTypeReferenceAtTypesRoot(at_types, directive)) |r| {
                return .{ .resolution = r, .primary = false };
            }
            if (try self.tryTypeReferencePackageRoot(nm, directive)) |r| {
                return .{ .resolution = r, .primary = false };
            }
            if (dir.len == 0 or std.mem.eql(u8, dir, "/")) break;
            const parent = dirname(dir);
            if (std.mem.eql(u8, parent, dir)) break;
            dir = parent;
        }
        return error.NotFound;
    }

    /// Walk up from `containing_file`'s directory to the nearest
    /// `package.json` and return `(dir, package.json path)`. Mirrors
    /// tsc's `getPackageScopeForPath` — the enclosing package scope is
    /// the first ancestor directory holding a `package.json`. Returns
    /// null when no ancestor has one.
    const PackageScope = struct { dir: []const u8, pkg_json: []const u8 };
    fn getPackageScope(self: *Resolver, containing_file: []const u8) ResolveError!?PackageScope {
        var dir = dirname(containing_file);
        while (true) {
            const pkg_path = try self.joinPath(dir, "package.json");
            if (self.fs.fileExists(pkg_path)) {
                self.traceMsg(6099, "Found 'package.json' at '{s}'.", .{pkg_path});
                return .{ .dir = dir, .pkg_json = pkg_path };
            }
            if (dir.len == 0 or std.mem.eql(u8, dir, "/")) break;
            const parent = dirname(dir);
            if (std.mem.eql(u8, parent, dir)) break;
            dir = parent;
        }
        return null;
    }

    /// tsc's `loadModuleFromSelfNameReference`: when the enclosing
    /// `package.json` has a `name` AND an `exports` map, a bare specifier
    /// that begins with that `name` resolves through the package's own
    /// `exports` (so a package can import itself by name). Returns null
    /// when there is no matching scope or the specifier's leading path
    /// components don't equal the package name.
    fn trySelfNameReference(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!?Resolution {
        const scope = (try self.getPackageScope(containing_file)) orelse return null;
        const obj = self.loadPackageJson(scope.pkg_json) orelse return null;
        // Self-name only applies to packages that publish `exports`;
        // without it there is no self-name channel (matches the
        // `!scope.contents.packageJsonContent.exports` guard upstream).
        if (obj.get("exports") == null) return null;
        const name_v = obj.get("name") orelse return null;
        if (name_v != .string) return null;
        const name = name_v.string;
        if (name.len == 0) return null;
        // The specifier must be `<name>` exactly or `<name>/<subpath>`.
        if (!std.mem.startsWith(u8, specifier, name)) return null;
        const rest = specifier[name.len..];
        const subpath: []const u8 = if (rest.len == 0)
            "."
        else if (rest[0] == '/')
            rest[1..]
        else
            return null; // `name` matched only as a prefix of a longer name
        const outcome = try self.resolvePackageSubpath(scope.dir, scope.pkg_json, subpath);
        switch (outcome) {
            .resolved => |r| return .{
                .path = r.path,
                .source = .package_exports,
                .is_declaration = r.is_declaration,
                .alternate_result = r.alternate_result,
                .project_reference_output = r.project_reference_output,
                .package_json_map = true,
                .package_id = r.package_id,
            },
            .blocked, .none => return null,
        }
    }

    /// tsc's `loadModuleFromImports`: a `#`-prefixed specifier resolves
    /// against the nearest enclosing `package.json` `imports` map (the
    /// private-subpath analogue of `exports`). Honors the same condition
    /// chain and `null`-short-circuit semantics as `exports`. Returns
    /// null when no scope/`imports` entry covers the specifier.
    fn tryImportsMapping(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!?Resolution {
        const scope = (try self.getPackageScope(containing_file)) orelse {
            const directory_path = dirname(containing_file);
            self.traceMsg(6270, "Directory '{s}' has no containing package.json scope. Imports will not resolve.", .{directory_path});
            return null;
        };
        const obj = self.loadPackageJson(scope.pkg_json) orelse return null;
        const imports_v = obj.get("imports") orelse {
            self.traceMsg(6273, "package.json scope '{s}' has no imports defined.", .{scope.dir});
            return null;
        };
        // `imports` keys are always `#`-prefixed; reuse the same subpath
        // lookup machinery as `exports` (exact key then `*` pattern).
        if (try self.lookupExports(imports_v, specifier, "imports", scope.dir)) |target| {
            switch (target) {
                .matched_null => {
                    self.traceMsg(6274, "package.json scope '{s}' explicitly maps specifier '{s}' to null.", .{ scope.dir, specifier });
                    return null; // hard rejection
                },
                .matched => |m| {
                    // Bare package target in `#imports` (e.g. `"#dep": "lodash-es"`):
                    // resolve via node_modules from `containing_file` instead of joining onto `scope.dir`.
                    if (!std.mem.startsWith(u8, m.target, "./") and
                        !std.mem.startsWith(u8, m.target, "../") and
                        !isAbsolute(m.target))
                    {
                        if (std.mem.indexOfScalar(u8, m.target, '\\') != null) return null;
                        if (try self.tryNodeModules(m.target, containing_file)) |r| {
                            var out = r;
                            out.package_json_map = true;
                            out.package_imports_pattern = m.is_pattern;
                            return out;
                        }
                        return null;
                    }
                    if (!isValidPackageSubpathTarget(m.target)) return null;
                    const joined = try self.joinPath(scope.dir, m.target);
                    if (!isContainedInPackageDir(scope.dir, joined, self.config.use_case_sensitive_file_names)) return null;
                    if (try self.tryFileWithExtensions(joined)) |r| {
                        return .{
                            .path = r.path,
                            .source = .package_exports,
                            .is_declaration = r.is_declaration,
                            .package_json_map = true,
                            .package_imports_pattern = m.is_pattern,
                        };
                    }
                    if (try self.tryLoadInputFileForPath(joined)) |r| {
                        var out = r;
                        out.package_json_map = true;
                        out.package_imports_pattern = m.is_pattern;
                        return out;
                    }
                    return null;
                },
                .not_matched => {
                    self.traceMsg(6271, "Import specifier '{s}' does not exist in package.json scope at path '{s}'.", .{ specifier, scope.dir });
                    return null;
                },
                .invalid_target => return null,
            }
        }
        self.traceMsg(6271, "Import specifier '{s}' does not exist in package.json scope at path '{s}'.", .{ specifier, scope.dir });
        return null;
    }

    /// Mirrors tsc's `resolveNodeLike` alternate-result post-step: when
    /// the primary resolution went through `package.json` `exports`
    /// (modern resolver) under an ESM (`import`) importer and landed on
    /// a non-declaration JS file, tsc re-resolves with `exports`
    /// IGNORED and only declaration/TypeScript extensions enabled to
    /// see whether the library *could* have been typed had it published
    /// `exports` correctly. If that alternate finds a declaration file,
    /// it is stashed on `Resolution.alternate_result` so the checker can
    /// surface the TS6278 elaboration on TS7016. Returns `r` unchanged
    /// when no alternate applies.
    fn attachExportsAlternateResult(
        self: *Resolver,
        r: Resolution,
        specifier: []const u8,
        containing_file: []const u8,
    ) ResolveError!Resolution {
        // Only the modern resolvers consult `exports`; the legacy
        // strategies never need an alternate.
        if (!self.exportsResolutionEnabled()) return r;
        // The primary result is already typed — nothing to recover.
        if (r.is_declaration) return r;
        // Bare (non-relative) specifiers only — `exports` is a
        // node_modules-package concept.
        if (isRelative(specifier) or isAbsolute(specifier)) return r;
        // The alternate only fires for ESM importers, matching tsc's
        // `slices.Contains(r.conditions, "import")` guard.
        if (!self.hasCondition("import")) return r;

        // Re-resolve with `exports` disabled (node10 strategy) and only
        // declaration/TypeScript extensions in play, so a `.js`/`.mjs`
        // implementation can't masquerade as the alternate.
        self.traceMsg(6277, "Resolution of non-relative name failed; trying with modern Node resolution features disabled to see if npm library needs configuration update.", .{});
        const saved_strategy = self.config.strategy;
        const saved_exts = self.config.extensions;
        self.config.strategy = .node10;
        self.config.extensions = &.{ ".d.ts", ".d.mts", ".d.cts", ".ts", ".tsx", ".mts", ".cts", ".d.hm", ".d.home" };
        self.alternate_mode = true;
        defer {
            self.config.strategy = saved_strategy;
            self.config.extensions = saved_exts;
            self.alternate_mode = false;
        }
        if (try self.tryNodeModules(specifier, containing_file)) |alt| {
            if (alt.is_declaration) {
                self.traceMsg(6278, "There are types at '{s}', but this result could not be resolved when respecting package.json \"exports\". The '{s}' library may need to update its package.json or typings.", .{ alt.path, packageNameSplit(specifier).name });
                return .{
                    .path = r.path,
                    .source = r.source,
                    .is_declaration = r.is_declaration,
                    .alternate_result = alt.path,
                };
            }
        }
        return r;
    }

    /// True when `cond` is among the configured `exports`/`imports` conditions.
    fn hasCondition(self: *Resolver, cond: []const u8) bool {
        for (self.active_conditions) |c| {
            if (std.mem.eql(u8, c, cond)) return true;
        }
        for (self.config.custom_conditions) |c| {
            if (std.mem.eql(u8, c, cond)) return true;
        }
        return false;
    }

    // ---- Internal helpers ----

    fn ar(self: *Resolver) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// True when the configured strategy and options honor `package.json`
    /// `exports` maps. tsc only consults `exports` under the modern resolvers
    /// (`node16`, `nodenext`, `bundler`) unless disabled via
    /// `resolvePackageJsonExports: false`.
    fn exportsResolutionEnabled(self: *Resolver) bool {
        return switch (self.config.strategy) {
            .node16, .nodenext, .bundler => self.config.resolve_package_json_exports orelse true,
            .classic, .node10 => false,
        };
    }

    /// True when the configured strategy and options honor `package.json`
    /// `imports` maps (`#subpath`).
    fn importsResolutionEnabled(self: *Resolver) bool {
        return switch (self.config.strategy) {
            .node16, .nodenext, .bundler => self.config.resolve_package_json_imports orelse true,
            .classic, .node10 => false,
        };
    }

    fn importsPatternRootEnabled(self: *Resolver) bool {
        return self.config.strategy == .nodenext or self.config.strategy == .bundler;
    }

    fn joinPath(self: *Resolver, a: []const u8, b: []const u8) ResolveError![]const u8 {
        // tsc's `NormalizePath(CombinePaths(a, b))`. An absolute `b` (e.g. a
        // `package.json` `"types"` field of `/.ts/typescript.d.ts`) discards
        // `a` entirely, and every `.`/`..` segment collapses — not only a
        // leading `./`/`../` prefix. A partially normalized result such as
        // `dist/lib/..` (from `import("../..")`) is a distinct program file
        // identity, so a package whose modules import each other through
        // such paths would otherwise be re-admitted under ever-longer
        // spellings (`lib/../lib/../lib/...`) without bound.
        const result = if (isAbsolute(b) or a.len == 0)
            normalizePath(self.ar(), b) catch return error.OutOfMemory
        else blk: {
            const combined = std.fmt.allocPrint(self.ar(), "{s}/{s}", .{ a, b }) catch return error.OutOfMemory;
            break :blk normalizePath(self.ar(), combined) catch return error.OutOfMemory;
        };
        if (self.watch_failed_lookup_capture and std.mem.eql(u8, b, "package.json")) {
            try self.recordWatchPackageJson(result);
        }
        return result;
    }

    /// `fileExists` wrapped with tsc's per-candidate resolution traces
    /// (TS6097 "File 'X' exists - use it as a name resolution result." /
    /// TS6096 "File 'X' does not exist."). Repeated probes use the
    /// lookup cache traces TS6239/TS6240. No-op tracing when no sink.
    fn directoryExistsCached(self: *Resolver, path: []const u8) bool {
        if (self.directory_exists_cache.get(path)) |exists| return exists;
        const exists = self.fs.directoryExists(path);
        if (self.ar().dupe(u8, path)) |key| {
            self.directory_exists_cache.put(self.gpa, key, exists) catch {};
        } else |_| {}
        return exists;
    }

    fn fileExistsTraced(self: *Resolver, path: []const u8) ResolveError!bool {
        if (self.file_exists_cache.get(path)) |exists| {
            if (self.trace != null) {
                if (exists) {
                    self.traceMsg(6239, "File '{s}' exists according to earlier cached lookups.", .{path});
                } else {
                    self.traceMsg(6240, "File '{s}' does not exist according to earlier cached lookups.", .{path});
                }
            }
            if (!exists) try self.recordWatchFailedLookup(path);
            return exists;
        }
        if (self.relativeDirectoryFileExists(path)) |exists| {
            if (!exists) try self.recordWatchFailedLookup(path);
            if (self.trace != null) {
                if (self.ar().dupe(u8, path)) |key| {
                    self.file_exists_cache.put(self.gpa, key, exists) catch {};
                } else |_| {}
                self.traceFileExists(path, exists);
            }
            return exists;
        }
        const exists = self.fs.fileExists(path);
        if (!exists) try self.recordWatchFailedLookup(path);
        if (self.ar().dupe(u8, path)) |key| {
            self.file_exists_cache.put(self.gpa, key, exists) catch {};
        } else |_| {}
        self.traceFileExists(path, exists);
        return exists;
    }

    fn fileNameContext(self: *const Resolver) FileNameContext {
        return .{ .case_sensitive = self.config.use_case_sensitive_file_names };
    }

    fn primeRelativeFileDirectory(self: *Resolver, base: []const u8) void {
        const directory = dirname(base);
        const ctx = self.fileNameContext();
        // Fast-path check without allocating in the arena on cache hits.
        if (self.relative_file_directories.containsContext(directory, ctx)) return;
        const entries = self.fs.readDir(self.gpa, directory) catch return;
        defer FileSystem.freeDirEntries(self.gpa, entries);

        const dir_key = self.ar().dupe(u8, directory) catch return;
        if (self.relative_file_directories.containsContext(dir_key, ctx)) return;

        // Populate all files BEFORE marking `dir_key` primed so OOM midway
        // cannot poison `relative_file_directories` with a partial directory listing.
        for (entries) |entry| {
            if (entry.is_dir) continue;
            const path = self.joinPath(directory, entry.name) catch return;
            self.relative_files.putContext(self.gpa, path, {}, ctx) catch return;
        }
        self.relative_file_directories.putContext(self.gpa, dir_key, {}, ctx) catch return;
    }

    fn relativeDirectoryFileExists(self: *const Resolver, path: []const u8) ?bool {
        const ctx = self.fileNameContext();
        if (!self.relative_file_directories.containsContext(dirname(path), ctx)) return null;
        return self.relative_files.containsContext(path, ctx);
    }

    fn traceFileExists(self: *Resolver, path: []const u8, exists: bool) void {
        if (self.trace != null) {
            if (exists) {
                self.traceMsg(6097, "File '{s}' exists - use it as a name resolution result.", .{path});
            } else {
                self.traceMsg(6096, "File '{s}' does not exist.", .{path});
            }
        }
    }

    /// Probe `base` then `base.ext` for each configured extension and
    /// `.d.ts`. Returns the first hit.
    fn tryFileWithExtensions(self: *Resolver, base: []const u8) ResolveError!?Resolution {
        self.traceMsg(
            6095,
            "Loading module as file / folder, candidate module location '{s}', target file types: {s}.",
            .{ base, self.targetFileTypesText() },
        );
        // Direct file with explicit extension first. `.json` is gated on
        // `resolveJsonModule` per tsc — otherwise even
        // `import "./data.json"` is left unresolved.
        const explicit_json = hasExtension(base, ".json");
        const json_is_active = self.config.resolve_json or active: {
            for (self.config.extensions) |ext| {
                if (std.mem.eql(u8, ext, ".json")) break :active true;
            }
            break :active false;
        };
        const explicit_ext: ?[]const u8 = knownExtension(base) orelse
            if (explicit_json and json_is_active) ".json" else null;
        const explicit_known = explicit_ext != null;
        if (explicit_known) {
            if (self.config.strategy == .bundler and isImplementationOutputPath(base)) {
                if (try self.tryFileWithOutputExtensionSubstitution(base)) |resolution| {
                    return resolution;
                }
            }
            const ext = explicit_ext.?;
            if (try self.tryModuleSuffixedFile(base[0 .. base.len - ext.len], ext, .relative)) |resolution| {
                return resolution;
            }
            if (self.config.strategy != .bundler or !isImplementationOutputPath(base)) {
                if (try self.tryFileWithOutputExtensionSubstitution(base)) |resolution| {
                    return resolution;
                }
            }
            if (try self.tryFileWithTsExtensionSubstitution(base)) |resolution| {
                return resolution;
            }
        }
        if (!explicit_known) {
            if (try self.tryArbitraryExtensionDeclaration(base)) |resolution| {
                return resolution;
            }
        }
        for (self.config.extensions) |ext| {
            if (try self.tryModuleSuffixedFile(base, ext, .relative)) |resolution| return resolution;
        }
        if (self.config.resolve_json) {
            if (try self.tryModuleSuffixedFile(base, ".json", .relative)) |resolution| return resolution;
        }
        return null;
    }

    fn tryModuleSuffixedFile(
        self: *Resolver,
        stem: []const u8,
        ext: []const u8,
        source: Resolution.Source,
    ) ResolveError!?Resolution {
        const suffixes: []const []const u8 = if (self.config.module_suffixes.len > 0)
            self.config.module_suffixes
        else
            &.{""};
        var stack_buf: [std.fs.max_path_bytes]u8 = undefined;
        for (suffixes) |suffix| {
            const total_len = stem.len + suffix.len + ext.len;
            const candidate: []const u8 = if (total_len <= stack_buf.len) blk: {
                @memcpy(stack_buf[0..stem.len], stem);
                @memcpy(stack_buf[stem.len .. stem.len + suffix.len], suffix);
                @memcpy(stack_buf[stem.len + suffix.len .. total_len], ext);
                break :blk stack_buf[0..total_len];
            } else std.fmt.allocPrint(self.ar(), "{s}{s}{s}", .{ stem, suffix, ext }) catch return error.OutOfMemory;
            if (try self.fileExistsTraced(candidate)) {
                const owned = if (total_len <= stack_buf.len)
                    self.ar().dupe(u8, candidate) catch return error.OutOfMemory
                else
                    candidate;
                return .{
                    .path = owned,
                    .source = source,
                    .is_declaration = isDeclarationPath(owned),
                };
            }
        }
        return null;
    }

    fn tryFileWithTsExtensionSubstitution(self: *Resolver, path: []const u8) ResolveError!?Resolution {
        const Substitution = struct {
            stem: []const u8,
            candidates: []const []const u8,
        };
        const substitution: Substitution = blk: {
            if (std.mem.endsWith(u8, path, ".d.ts"))
                break :blk .{ .stem = path[0 .. path.len - ".d.ts".len], .candidates = &.{ ".ts", ".tsx", ".d.ts" } };
            if (std.mem.endsWith(u8, path, ".d.mts"))
                break :blk .{ .stem = path[0 .. path.len - ".d.mts".len], .candidates = &.{ ".mts", ".d.mts" } };
            if (std.mem.endsWith(u8, path, ".d.cts"))
                break :blk .{ .stem = path[0 .. path.len - ".d.cts".len], .candidates = &.{ ".cts", ".d.cts" } };
            if (std.mem.endsWith(u8, path, ".ts") and !std.mem.endsWith(u8, path, ".d.ts"))
                break :blk .{ .stem = path[0 .. path.len - ".ts".len], .candidates = &.{ ".tsx", ".d.ts" } };
            if (std.mem.endsWith(u8, path, ".tsx"))
                break :blk .{ .stem = path[0 .. path.len - ".tsx".len], .candidates = &.{".d.ts"} };
            if (std.mem.endsWith(u8, path, ".mts"))
                break :blk .{ .stem = path[0 .. path.len - ".mts".len], .candidates = &.{".d.mts"} };
            if (std.mem.endsWith(u8, path, ".cts"))
                break :blk .{ .stem = path[0 .. path.len - ".cts".len], .candidates = &.{".d.cts"} };
            return null;
        };
        for (substitution.candidates) |ext| {
            if (try self.tryModuleSuffixedFile(substitution.stem, ext, .relative)) |resolution| return resolution;
        }
        return null;
    }

    fn tryFileWithOutputExtensionSubstitution(self: *Resolver, path: []const u8) ResolveError!?Resolution {
        const source_exts = sourceExtensionsForOutputPath(path);
        if (source_exts.len == 0) return null;
        const source_base = stripOutputExtension(path) orelse return null;
        const stripped_ext = path[source_base.len..];
        self.traceMsg(
            6132,
            "File name '{s}' has a '{s}' extension - stripping it.",
            .{ path, stripped_ext },
        );
        for (source_exts) |ext| {
            if (try self.tryModuleSuffixedFile(source_base, ext, .relative)) |resolution| return resolution;
        }
        return null;
    }

    /// Package-json implementation targets participate in the resolver's
    /// current extension pass. `tryNodeModules` deliberately searches
    /// TypeScript/declarations before JavaScript, so a `main: "entry.js"`
    /// target may substitute `entry.ts`/`entry.d.ts` in the first pass but
    /// must not accept `entry.js` until the fallback pass. This is the
    /// `loadFileNameFromPackageJSONField` distinction in the upstream
    /// resolver; ordinary source-written specifiers keep using
    /// `tryFileWithExtensions`.
    fn tryPackageJsonFieldWithExtensions(self: *Resolver, path: []const u8) ResolveError!?Resolution {
        if (!isImplementationOutputPath(path)) return self.tryFileWithExtensions(path);
        const source_base = stripOutputExtension(path) orelse return null;
        const stripped_ext = path[source_base.len..];
        self.traceMsg(
            6132,
            "File name '{s}' has a '{s}' extension - stripping it.",
            .{ path, stripped_ext },
        );
        for (sourceExtensionsForOutputPath(path)) |ext| {
            if (!self.extensionIsActive(ext)) continue;
            if (try self.tryModuleSuffixedFile(source_base, ext, .relative)) |resolution| return resolution;
        }
        return null;
    }

    fn extensionIsActive(self: *const Resolver, extension: []const u8) bool {
        for (self.config.extensions) |active| {
            if (std.mem.eql(u8, active, extension)) return true;
        }
        return std.mem.eql(u8, extension, ".json") and self.config.resolve_json;
    }

    fn tryArbitraryExtensionDeclaration(self: *Resolver, base: []const u8) ResolveError!?Resolution {
        const dot = std.mem.lastIndexOfScalar(u8, base, '.') orelse return null;
        const slash = std.mem.lastIndexOfScalar(u8, base, '/');
        if (slash != null and dot < slash.?) return null;
        const candidate = std.fmt.allocPrint(self.ar(), "{s}.d{s}.ts", .{ base[0..dot], base[dot..] }) catch return error.OutOfMemory;
        if (!self.fs.fileExists(candidate)) return null;
        return .{
            .path = candidate,
            .source = .relative,
            .is_declaration = true,
        };
    }

    fn tryDirectoryIndex(self: *Resolver, dir: []const u8) ResolveError!?Resolution {
        // Trim a trailing `/` so `a/` matches the `a` directory entry
        // recorded in the VFS (mirrors tsc which treats the
        // directory-only specifier `"."` as `<dir>/` and resolves it
        // through `<dir>/index.{ts,…}`).
        const trimmed = if (dir.len > 1 and dir[dir.len - 1] == '/') dir[0 .. dir.len - 1] else dir;
        if (!self.directoryExistsCached(trimmed)) return null;
        // Try package.json first.
        const pkg_path = try self.joinPath(trimmed, "package.json");
        if (self.fs.fileExists(pkg_path)) {
            if (try self.resolveDirectoryTypesVersions(trimmed, pkg_path)) |r| return r;
            if (try self.resolvePackageMain(trimmed, pkg_path)) |r| return r;
        }
        // Fall back to index.X.
        return self.tryDirectoryIndexNoPkg(trimmed);
    }

    /// Like `tryDirectoryIndex` but without consulting a nested
    /// `package.json`. Used when resolving a `main`-pointed directory
    /// to enforce tsc's "non-recursive" rule (see
    /// `packageJsonMain_isNonRecursive.ts`): the parent package's
    /// `main` field selects ONE entry, and a nested `package.json`
    /// living inside the directory it names must NOT redirect again.
    fn tryDirectoryIndexNoPkg(self: *Resolver, dir: []const u8) ResolveError!?Resolution {
        if (!self.directoryExistsCached(dir)) return null;
        const stem = std.fmt.allocPrint(self.ar(), "{s}/index", .{dir}) catch return error.OutOfMemory;
        for (self.config.extensions) |ext| {
            if (try self.tryModuleSuffixedFile(stem, ext, .index_file)) |resolution| return resolution;
        }
        return null;
    }

    /// A path that names a package's directory (`export * from "../"`) follows
    /// the package's `typesVersions` mapping, exactly as its bare name does.
    fn resolveDirectoryTypesVersions(self: *Resolver, dir: []const u8, pkg_path: []const u8) ResolveError!?Resolution {
        const bytes = self.fs.readFile(self.gpa, pkg_path) catch return null;
        defer self.gpa.free(bytes);
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, bytes, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        if (obj.get("typesVersions") == null) return null;
        const entry_name = try self.packageEntryName(dir, obj) orelse return null;
        const entry = try self.selectTypesVersionsEntry(obj, entry_name) orelse return null;
        const resolution = try self.matchTypesVersions(dir, entry.map, entry_name) orelse return null;
        if (self.alternate_mode and !resolution.is_declaration) return null;
        var out = resolution;
        out.source = .package_main;
        return out;
    }

    /// The module name `typesVersions` maps for a package's root: its entry
    /// file relative to the package, or `index` when it names none. An entry
    /// outside the package is never mapped.
    fn packageEntryName(self: *Resolver, dir: []const u8, obj: std.json.ObjectMap) ResolveError!?[]const u8 {
        for ([_][]const u8{ "types", "typings", "main" }) |field| {
            const value = obj.get(field) orelse continue;
            if (value != .string or value.string.len == 0) continue;
            const joined = try self.joinPath(dir, value.string);
            const entry = std.mem.trimEnd(u8, joined, "/");
            if (std.mem.eql(u8, entry, dir)) return "index";
            if (entry.len <= dir.len + 1 or !std.mem.startsWith(u8, entry, dir) or entry[dir.len] != '/') return null;
            return entry[dir.len + 1 ..];
        }
        return "index";
    }

    fn resolvePackageMain(self: *Resolver, dir: []const u8, pkg_path: []const u8) ResolveError!?Resolution {
        const obj = self.loadPackageJson(pkg_path) orelse return null;

        // Look at `types`/`typings` first when prioritizing TS files.
        // For each candidate field, probe both as a file (with extension
        // permutations) AND as a directory (recursing to its index.X).
        // Node's CommonJS resolver follows the same fallthrough — a
        // `"main": "./lib"` value resolves to `./lib.js` if that exists,
        // otherwise `./lib/index.js`.
        const lookup_order = [_][]const u8{ "types", "typings", "module", "main" };
        for (lookup_order) |key| {
            if (obj.get(key)) |v| {
                if (v == .string) {
                    if (v.string.len == 0) {
                        self.traceMsg(6220, "'package.json' had a falsy '{s}' field.", .{key});
                        continue;
                    }
                    const target = try self.joinPath(dir, v.string);
                    self.traceMsg(6101, "'package.json' has '{s}' field '{s}' that references '{s}'.", .{ key, v.string, target });
                    if (try self.tryPackageJsonFieldWithExtensions(target)) |r| {
                        // In alternate (declaration-only) mode, a JS
                        // `main`/`module` target that resolves to a
                        // non-declaration file does NOT count — tsc's
                        // alternate pass only probes declaration/TS
                        // extensions, so such a package falls through
                        // to the sibling `@types/<pkg>` lookup.
                        if (!self.alternate_mode or r.is_declaration) {
                            try self.tracePackagePeerDependencies(dir, obj);
                            return .{
                                .path = r.path,
                                .source = .package_main,
                                .is_declaration = r.is_declaration,
                            };
                        }
                    }
                    // `main`-pointed directories only fall through to
                    // their `index.{ext}` — NOT to a nested
                    // `package.json`. tsc enforces this in
                    // `loadNodeModuleFromDirectoryWorker`: the legacy
                    // `main` field is "non-recursive" — an enclosing
                    // `package.json` chooses the entry file, and that
                    // file alone. Mirrors
                    // `packageJsonMain_isNonRecursive.ts`.
                    if (try self.tryDirectoryIndexNoPkg(target)) |r| {
                        if (!self.alternate_mode or r.is_declaration) {
                            try self.tracePackagePeerDependencies(dir, obj);
                            return .{
                                .path = r.path,
                                .source = .package_main,
                                .is_declaration = r.is_declaration,
                            };
                        }
                    }
                } else if (packageJsonFieldIsFalsy(v)) {
                    self.traceMsg(6220, "'package.json' had a falsy '{s}' field.", .{key});
                } else {
                    self.traceMsg(6105, "Expected type of '{s}' field in 'package.json' to be 'string', got '{s}'.", .{ key, jsonValueTypeName(v) });
                }
            }
        }
        return null;
    }

    fn tracePackagePeerDependencies(
        self: *Resolver,
        pkg_dir: []const u8,
        obj: std.json.ObjectMap,
    ) ResolveError!void {
        _ = try self.packagePeerDependenciesSuffix(pkg_dir, obj, true);
    }

    fn withPackageId(
        self: *Resolver,
        resolution: Resolution,
        pkg_dir: []const u8,
        pkg_json: []const u8,
        trace_peers: bool,
    ) ResolveError!Resolution {
        var out = resolution;
        out.package_id = try self.packageIdFor(pkg_dir, pkg_json, resolution.path, trace_peers);
        return out;
    }

    fn packageIdFor(
        self: *Resolver,
        pkg_dir: []const u8,
        pkg_json: []const u8,
        resolved_path: []const u8,
        trace_peers: bool,
    ) ResolveError!?[]const u8 {
        const obj = self.loadPackageJson(pkg_json) orelse return null;
        const name_v = obj.get("name") orelse return null;
        const version_v = obj.get("version") orelse return null;
        if (name_v != .string or version_v != .string) return null;

        const submodule = if (resolved_path.len > pkg_dir.len and
            std.mem.startsWith(u8, resolved_path, pkg_dir) and
            resolved_path[pkg_dir.len] == '/')
            resolved_path[pkg_dir.len + 1 ..]
        else
            "";
        const peer_suffix = try self.packagePeerDependenciesSuffix(pkg_dir, obj, trace_peers);
        if (submodule.len == 0) {
            return try std.fmt.allocPrint(self.ar(), "{s}@{s}{s}", .{ name_v.string, version_v.string, peer_suffix });
        }
        return try std.fmt.allocPrint(self.ar(), "{s}/{s}@{s}{s}", .{ name_v.string, submodule, version_v.string, peer_suffix });
    }

    fn packagePeerDependenciesSuffix(
        self: *Resolver,
        pkg_dir: []const u8,
        obj: std.json.ObjectMap,
        trace_peers: bool,
    ) ResolveError![]const u8 {
        const should_trace = trace_peers and self.trace != null;
        const peer_v = obj.get("peerDependencies") orelse return "";
        if (peer_v != .object or peer_v.object.count() == 0) return "";

        if (should_trace) {
            self.traceMsg(6281, "'package.json' has a 'peerDependencies' field.", .{});
        }
        const package_dir = try self.realPath(pkg_dir);
        const marker = "/node_modules";
        const nm_end = (std.mem.lastIndexOf(u8, package_dir, marker) orelse return "") + marker.len;
        const node_modules = package_dir[0..nm_end];

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(self.gpa);
        var suffix: std.ArrayListUnmanaged(u8) = .empty;
        defer suffix.deinit(self.gpa);
        var it = peer_v.object.iterator();
        while (it.next()) |entry| {
            try names.append(self.gpa, entry.key_ptr.*);
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);

        for (names.items) |name| {
            const peer_root = try self.joinPath(node_modules, name);
            const peer_pkg_json = try self.joinPath(peer_root, "package.json");
            const version = try self.packageJsonVersion(peer_pkg_json);
            if (version) |v| {
                try suffix.append(self.gpa, '+');
                try suffix.appendSlice(self.gpa, name);
                try suffix.append(self.gpa, '@');
                try suffix.appendSlice(self.gpa, v);
                if (should_trace) {
                    self.traceMsg(6282, "Found peerDependency '{s}' with '{s}' version.", .{ name, v });
                }
            } else {
                if (should_trace) {
                    self.traceMsg(6283, "Failed to find peerDependency '{s}'.", .{name});
                }
            }
        }
        if (suffix.items.len == 0) return "";
        return try self.ar().dupe(u8, suffix.items);
    }

    fn realPath(self: *Resolver, path: []const u8) ResolveError![]const u8 {
        if (self.config.preserve_symlinks) return try self.ar().dupe(u8, path);
        const rp = self.fs.realpath(self.ar(), path) catch try self.ar().dupe(u8, path);
        self.traceMsg(6130, "Resolving real path for '{s}', result '{s}'.", .{ path, rp });
        return rp;
    }

    fn packageJsonVersion(self: *Resolver, pkg_json: []const u8) ResolveError!?[]const u8 {
        const obj = self.loadPackageJson(pkg_json) orelse return null;
        const v = obj.get("version") orelse return "";
        if (v != .string) return "";
        return self.ar().dupe(u8, v.string) catch error.OutOfMemory;
    }

    fn pathsMatch(self: *Resolver, a: []const u8, b: []const u8) bool {
        if (std.mem.eql(u8, a, b)) return true;
        if (!self.config.use_case_sensitive_file_names and std.ascii.eqlIgnoreCase(a, b)) return true;
        const base_a = std.fs.path.basename(a);
        const base_b = std.fs.path.basename(b);
        const bases_equal = if (self.config.use_case_sensitive_file_names)
            std.mem.eql(u8, base_a, base_b)
        else
            std.ascii.eqlIgnoreCase(base_a, base_b);
        if (!bases_equal) return false;
        const ra = self.fs.realpath(self.ar(), a) catch a;
        const rb = self.fs.realpath(self.ar(), b) catch b;
        return if (self.config.use_case_sensitive_file_names)
            std.mem.eql(u8, ra, rb)
        else
            std.ascii.eqlIgnoreCase(ra, rb);
    }

    fn referencedProjectConfigForContainingFile(self: *Resolver, containing_file: []const u8) ?ProjectReferenceConfig {
        if (self.config.project_reference_configs.len == 0 or
            self.config.project_reference_redirects.len == 0 or
            containing_file.len == 0) return null;
        for (self.config.project_reference_redirects) |reference| {
            const idx = reference.config_index orelse continue;
            if (idx >= self.config.project_reference_configs.len) continue;
            if (self.pathsMatch(containing_file, reference.output)) {
                return self.config.project_reference_configs[idx];
            }
        }
        return null;
    }

    fn tryPathsMapping(self: *Resolver, specifier: []const u8, containing_file: []const u8) ResolveError!?Resolution {
        if (self.referencedProjectConfigForContainingFile(containing_file)) |ref_cfg| {
            return self.tryPathsMappingWith(
                specifier,
                ref_cfg.paths,
                ref_cfg.base_url,
                ref_cfg.paths_base_path,
                ref_cfg.config_file_path,
            );
        }
        return self.tryPathsMappingWith(
            specifier,
            self.config.paths,
            self.config.base_url,
            self.config.paths_base_path,
            self.config.config_file_path,
        );
    }

    fn tryPathsMappingWith(
        self: *Resolver,
        specifier: []const u8,
        paths: []const Config.PathEntry,
        base_url: []const u8,
        paths_base_path: []const u8,
        config_file_path: []const u8,
    ) ResolveError!?Resolution {
        if (self.trace != null and paths.len > 0) {
            self.traceMsg(6091, "'paths' option is specified, looking for a pattern to match module name '{s}'.", .{specifier});
        }
        // Per TypeScript's `matchPatternOrExact`: exact match wins first,
        // otherwise the wildcard pattern with the longest prefix wins.
        var best_entry: ?Config.PathEntry = null;
        var best_substitution: []const u8 = "";
        var best_is_exact = false;
        var best_prefix_len: usize = 0;

        for (paths) |entry| {
            if (std.mem.indexOfScalar(u8, entry.pattern, '*')) |star_pos| {
                if (best_is_exact) continue;
                if (matchPattern(entry.pattern, specifier)) |substitution| {
                    if (best_entry == null or star_pos > best_prefix_len) {
                        best_entry = entry;
                        best_substitution = substitution;
                        best_prefix_len = star_pos;
                    }
                }
            } else if (std.mem.eql(u8, entry.pattern, specifier)) {
                best_entry = entry;
                best_substitution = "";
                best_is_exact = true;
                break;
            }
        }

        if (best_entry) |entry| {
            self.traceMsg(6092, "Module name '{s}', matched pattern '{s}'.", .{ specifier, entry.pattern });
            const root = if (base_url.len != 0)
                base_url
            else if (paths_base_path.len != 0)
                paths_base_path
            else if (config_file_path.len != 0)
                (std.fs.path.dirname(config_file_path) orelse "")
            else
                "";
            for (entry.targets) |target| {
                const expanded = try expandTarget(self.ar(), target, best_substitution);
                const full = if (root.len == 0 or isAbsolute(expanded))
                    expanded
                else
                    try self.joinPath(root, expanded);
                self.traceMsg(6093, "Trying substitution '{s}', candidate module location: '{s}'.", .{ target, expanded });
                if (try self.tryFileWithExtensions(full)) |r| {
                    return .{
                        .path = r.path,
                        .source = .paths_mapping,
                        .is_declaration = r.is_declaration,
                    };
                }
                if (try self.tryDirectoryIndex(full)) |r| {
                    return .{
                        .path = r.path,
                        .source = .paths_mapping,
                        .is_declaration = r.is_declaration,
                    };
                }
            }
        }

        // Fall back to `baseUrl` resolution when `paths` is empty or unmatched
        // (and specifier isn't relative/absolute/`#` private import).
        if (base_url.len != 0 and specifier.len > 0 and specifier[0] != '#') {
            const full = if (isAbsolute(specifier))
                specifier
            else
                try self.joinPath(base_url, specifier);
            if (try self.tryFileWithExtensions(full)) |r| {
                return .{
                    .path = r.path,
                    .source = .paths_mapping,
                    .is_declaration = r.is_declaration,
                };
            }
            if (try self.tryDirectoryIndex(full)) |r| {
                return .{
                    .path = r.path,
                    .source = .paths_mapping,
                    .is_declaration = r.is_declaration,
                };
            }
        }
        return null;
    }

    fn tryRootDirs(
        self: *Resolver,
        specifier: []const u8,
        candidate: []const u8,
    ) ResolveError!?Resolution {
        if (self.config.root_dirs.len == 0) return null;

        self.traceMsg(6107, "'rootDirs' option is set, using it to resolve relative module name '{s}'.", .{specifier});
        var best_root: ?[]const u8 = null;
        var best_suffix: []const u8 = "";
        for (self.config.root_dirs) |configured_root| {
            const root = try self.configuredRootDir(configured_root);
            const suffix = rootDirSuffix(candidate, root);
            self.traceMsg(6104, "Checking if '{s}' is the longest matching prefix for '{s}' - '{s}'.", .{ root, candidate, suffix orelse "" });
            if (suffix) |s| {
                if (best_root == null or root.len > best_root.?.len) {
                    best_root = root;
                    best_suffix = s;
                }
            }
        }

        const matched_root = best_root orelse {
            self.traceMsg(6111, "Module resolution using 'rootDirs' has failed.", .{});
            return null;
        };
        self.traceMsg(6108, "Longest matching prefix for '{s}' is '{s}'.", .{ candidate, matched_root });
        self.traceMsg(6110, "Trying other entries in 'rootDirs'.", .{});

        for (self.config.root_dirs) |configured_root| {
            const root = try self.configuredRootDir(configured_root);
            if (std.mem.eql(u8, root, matched_root)) continue;
            const remapped = if (best_suffix.len == 0)
                root
            else
                try self.joinPath(root, best_suffix);
            self.traceMsg(6109, "Loading '{s}' from the root dir '{s}', candidate location '{s}'.", .{ specifier, root, remapped });
            if (try self.tryFileWithExtensions(remapped)) |r| {
                return .{ .path = r.path, .source = .root_dirs, .is_declaration = r.is_declaration };
            }
            if (try self.tryDirectoryIndex(remapped)) |r| {
                return .{ .path = r.path, .source = .root_dirs, .is_declaration = r.is_declaration };
            }
        }

        self.traceMsg(6111, "Module resolution using 'rootDirs' has failed.", .{});
        return null;
    }

    fn tryNodeModules(self: *Resolver, specifier: []const u8, containing_file: []const u8) ResolveError!?Resolution {
        const split = packageNameSplit(specifier);
        const dir = dirname(containing_file);
        if (self.trace != null) {
            self.traceMsg(6098, "Loading module '{s}' from 'node_modules' folder, target file types: {s}.", .{ specifier, self.targetFileTypesText() });
            self.traceMsg(6125, "Looking up in 'node_modules' folder, initial location '{s}'.", .{dir});
            // `@scope/pkg` — tsc notes the scoped lookup directory.
            if (specifier.len > 0 and specifier[0] == '@') {
                self.traceMsg(6182, "Scoped package detected, looking in '{s}'", .{split.name});
            }
        }

        var preferred_exts: std.ArrayListUnmanaged([]const u8) = .empty;
        defer preferred_exts.deinit(self.gpa);
        var fallback_exts: std.ArrayListUnmanaged([]const u8) = .empty;
        defer fallback_exts.deinit(self.gpa);
        try self.partitionNodeModuleExtensions(&preferred_exts, &fallback_exts);
        const real_containing_file = try self.realPath(containing_file);
        const has_distinct_real_path = !std.mem.eql(u8, real_containing_file, containing_file);

        if (preferred_exts.items.len > 0) {
            self.traceMsg(6417, "Searching all ancestor node_modules directories for preferred extensions: {s}.", .{self.extensionsText(preferred_exts.items)});
            if (try self.tryNodeModulesPass(specifier, containing_file, preferred_exts.items)) |r| return r;
            if (has_distinct_real_path) {
                if (try self.tryNodeModulesPass(specifier, real_containing_file, preferred_exts.items)) |r| return r;
            }
        }

        if (fallback_exts.items.len > 0) {
            self.traceMsg(6418, "Searching all ancestor node_modules directories for fallback extensions: {s}.", .{self.extensionsText(fallback_exts.items)});
            if (try self.tryNodeModulesPass(specifier, containing_file, fallback_exts.items)) |r| return r;
            if (has_distinct_real_path) {
                if (try self.tryNodeModulesPass(specifier, real_containing_file, fallback_exts.items)) |r| return r;
            }
        }
        return null;
    }

    fn partitionNodeModuleExtensions(
        self: *Resolver,
        preferred: *std.ArrayListUnmanaged([]const u8),
        fallback: *std.ArrayListUnmanaged([]const u8),
    ) ResolveError!void {
        for (self.config.extensions) |ext| {
            if (isPreferredNodeModuleExtension(ext)) {
                try preferred.append(self.gpa, ext);
            } else {
                try fallback.append(self.gpa, ext);
            }
        }
        if (self.config.resolve_json) {
            try fallback.append(self.gpa, ".json");
        }
    }

    fn extensionsText(self: *Resolver, exts: []const []const u8) []const u8 {
        const sink = self.trace orelse return "";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const a = sink.arena.allocator();
        buf.append(a, '[') catch return "[]";
        for (exts, 0..) |ext, i| {
            if (i != 0) buf.appendSlice(a, ", ") catch return "[]";
            buf.append(a, '\'') catch return "[]";
            buf.appendSlice(a, ext) catch return "[]";
            buf.append(a, '\'') catch return "[]";
        }
        buf.append(a, ']') catch return "[]";
        return buf.items;
    }

    fn tryNodeModulesPass(
        self: *Resolver,
        specifier: []const u8,
        containing_file: []const u8,
        extensions: []const []const u8,
    ) ResolveError!?Resolution {
        const saved_exts = self.config.extensions;
        const saved_resolve_json = self.config.resolve_json;
        self.config.extensions = extensions;
        self.config.resolve_json = false;
        defer {
            self.config.extensions = saved_exts;
            self.config.resolve_json = saved_resolve_json;
        }

        // Walk up the directory tree looking for node_modules/<spec>.
        const split = packageNameSplit(specifier);
        var dir = dirname(containing_file);
        while (true) {
            const nm = try self.joinPath(dir, "node_modules");
            if (!self.fs.directoryExists(nm)) {
                self.traceMsg(6148, "Directory '{s}' does not exist, skipping all lookups in it.", .{nm});
            } else {
                // Resolve against the package root so we can consult
                // package.json `exports` / `typesVersions` before falling
                // back to direct file probing on the joined candidate.
                const pkg_root = try self.joinPath(nm, split.name);
                const root_pkg_json = try self.joinPath(pkg_root, "package.json");
                const has_root_pkg_json = self.fs.fileExists(root_pkg_json);
                if (split.subpath.len > 0) {
                    // Per Node/TS package encapsulation, if the root package.json
                    // defines `exports` (and exports resolution is enabled), root
                    // `exports` takes precedence over any nested subpath package.json.
                    const root_has_exports = has_root_pkg_json and self.exportsResolutionEnabled() and
                        if (self.loadPackageJson(root_pkg_json)) |root_obj| root_obj.get("exports") != null else false;
                    if (!root_has_exports) {
                        // Subpath import without root `exports`: try a nested package.json
                        // in the subpath directory first (matches `nestedPackageJsonRedirect.ts`).
                        const sub_dir = try self.joinPath(pkg_root, split.subpath);
                        if (self.fs.directoryExists(sub_dir)) {
                            const sub_pkg_json = try self.joinPath(sub_dir, "package.json");
                            if (self.fs.fileExists(sub_pkg_json)) {
                                if (try self.resolvePackageMain(sub_dir, sub_pkg_json)) |r| {
                                    return .{ .path = r.path, .source = .node_modules, .is_declaration = r.is_declaration };
                                }
                            }
                        }
                    }
                    // Consult the package root's package.json for
                    // `exports`/`typesVersions` rewrites of the subpath.
                    if (has_root_pkg_json) {
                        const sub_outcome = try self.resolvePackageSubpath(pkg_root, root_pkg_json, split.subpath);
                        switch (sub_outcome) {
                            .resolved => |r| return try self.withPackageId(.{
                                .path = r.path,
                                .source = .node_modules,
                                .is_declaration = r.is_declaration,
                                .blocked_by_exports_null = r.blocked_by_exports_null,
                            }, pkg_root, root_pkg_json, false),
                            .blocked => {
                                if (try self.tryAtTypesFallback(nm, split.name, split.subpath)) |r| return r;
                                return null;
                            },
                            .none => {},
                        }
                    }
                } else {
                    // Bare package: `package.json` `exports["."]` first,
                    // then fall back to `main`/`types` via tryDirectoryIndex.
                    if (has_root_pkg_json) {
                        const root_outcome = try self.resolvePackageSubpath(pkg_root, root_pkg_json, ".");
                        switch (root_outcome) {
                            .resolved => |r| return try self.withPackageId(.{
                                .path = r.path,
                                .source = .node_modules,
                                .is_declaration = r.is_declaration,
                                .blocked_by_exports_null = r.blocked_by_exports_null,
                            }, pkg_root, root_pkg_json, false),
                            .blocked => {
                                if (try self.tryAtTypesFallback(nm, split.name, "")) |r| return r;
                                return null;
                            },
                            .none => {},
                        }
                    }
                }

                // `@types/<pkg>` mirror lookup — tried BEFORE the
                // legacy JS fallback so that a sibling typings package
                // (`@types/foo` for `foo`, `@types/scope__name` for
                // `@scope/name`) wins over an untyped JS resolution.
                if (try self.tryAtTypesFallback(nm, split.name, split.subpath)) |r| return r;

                // Fallback: legacy file/index probing on the literal joined
                // specifier. This matches our prior behavior and keeps
                // the existing relative-style probes working when no
                // package.json metadata steers the lookup.
                const candidate = try self.joinPath(nm, specifier);
                if (try self.tryFileWithExtensions(candidate)) |r| {
                    const out: Resolution = .{ .path = r.path, .source = .node_modules, .is_declaration = r.is_declaration };
                    if (has_root_pkg_json) return try self.withPackageId(out, pkg_root, root_pkg_json, true);
                    return out;
                }
                if (try self.tryDirectoryIndex(candidate)) |r| {
                    const out: Resolution = .{ .path = r.path, .source = .node_modules, .is_declaration = r.is_declaration };
                    if (has_root_pkg_json) return try self.withPackageId(out, pkg_root, root_pkg_json, true);
                    return out;
                }
            }
            if (dir.len == 0 or std.mem.eql(u8, dir, "/")) break;
            const parent = dirname(dir);
            if (std.mem.eql(u8, parent, dir)) break;
            dir = parent;
        }
        return null;
    }

    fn tryTypeRoots(self: *Resolver, specifier: []const u8) ResolveError!?Resolution {
        if (self.config.type_roots.len == 0) return null;
        for (self.config.type_roots) |raw_root| {
            if (raw_root.len == 0) continue;
            const root = try self.configuredRootDir(raw_root);
            if (std.mem.endsWith(u8, root, "/node_modules/@types") or
                std.mem.eql(u8, root, "node_modules/@types"))
            {
                if (try self.tryAtTypesRoot(root, specifier)) |r| return r;
                continue;
            }
            const candidate = try self.joinPath(root, specifier);
            if (try self.tryTypeRootCandidate(candidate)) |r| return r;
        }
        return null;
    }

    fn typeReferenceRootDir(self: *Resolver, containing_file: []const u8) ResolveError!?[]const u8 {
        if (self.config.root_dir.len != 0) return try self.configuredRootDir(self.config.root_dir);
        if (self.config.config_file_path.len != 0) return dirname(self.config.config_file_path);
        if (containing_file.len != 0) return dirname(containing_file);
        return null;
    }

    fn typeRootsTraceText(self: *Resolver) []const u8 {
        const sink = self.trace orelse return "";
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        const a = sink.arena.allocator();
        for (self.config.type_roots, 0..) |raw_root, i| {
            if (i != 0) buf.appendSlice(a, ", ") catch return "";
            const root = self.configuredRootDir(raw_root) catch raw_root;
            buf.appendSlice(a, root) catch return "";
        }
        return buf.items;
    }

    fn tryTypeReferenceRoot(
        self: *Resolver,
        raw_root: []const u8,
        directive: []const u8,
    ) ResolveError!?Resolution {
        const root = try self.configuredRootDir(raw_root);
        if (std.mem.endsWith(u8, root, "/node_modules/@types") or
            std.mem.eql(u8, root, "node_modules/@types"))
        {
            return self.tryTypeReferenceAtTypesRoot(root, directive);
        }
        const candidate = try self.joinPath(root, directive);
        const resolution = (try self.tryTypeRootCandidate(candidate)) orelse return null;
        return try self.withTypeReferencePackageId(resolution, candidate);
    }

    fn tryTypeReferencePackageRoot(
        self: *Resolver,
        node_modules: []const u8,
        directive: []const u8,
    ) ResolveError!?Resolution {
        const candidate = try self.joinPath(node_modules, directive);
        const resolution = (try self.tryTypeRootCandidate(candidate)) orelse return null;
        return try self.withTypeReferencePackageId(resolution, candidate);
    }

    fn tryTypeReferenceAtTypesRoot(
        self: *Resolver,
        root: []const u8,
        directive: []const u8,
    ) ResolveError!?Resolution {
        const pkg_dir = try self.atTypesPackageDir(root, directive);
        const resolution = (try self.tryTypeRootCandidate(pkg_dir)) orelse return null;
        return try self.withTypeReferencePackageId(resolution, pkg_dir);
    }

    fn atTypesPackageDir(self: *Resolver, root: []const u8, specifier: []const u8) ResolveError![]const u8 {
        const split = packageNameSplit(specifier);
        if (split.name.len == 0) return try self.joinPath(root, specifier);
        const pkg_root: []const u8 = if (split.name[0] == '@') blk: {
            const slash = std.mem.indexOfScalar(u8, split.name, '/') orelse return try self.joinPath(root, specifier);
            const scope = split.name[1..slash];
            const tail = split.name[slash + 1 ..];
            const mangled = try std.fmt.allocPrint(self.ar(), "{s}__{s}", .{ scope, tail });
            break :blk try self.joinPath(root, mangled);
        } else try self.joinPath(root, split.name);
        if (split.subpath.len == 0) return pkg_root;
        return try self.joinPath(pkg_root, split.subpath);
    }

    fn withTypeReferencePackageId(
        self: *Resolver,
        resolution: Resolution,
        pkg_dir: []const u8,
    ) ResolveError!Resolution {
        const pkg_json = try self.joinPath(pkg_dir, "package.json");
        if (!self.fs.fileExists(pkg_json)) return resolution;
        return try self.withPackageId(resolution, pkg_dir, pkg_json, false);
    }

    fn tryAtTypesRoot(self: *Resolver, root: []const u8, specifier: []const u8) ResolveError!?Resolution {
        const split = packageNameSplit(specifier);
        if (split.name.len == 0) return null;
        const pkg_dir: []const u8 = if (split.name[0] == '@') blk: {
            const slash = std.mem.indexOfScalar(u8, split.name, '/') orelse return null;
            const scope = split.name[1..slash];
            const tail = split.name[slash + 1 ..];
            const mangled = try std.fmt.allocPrint(self.ar(), "{s}__{s}", .{ scope, tail });
            break :blk try self.joinPath(root, mangled);
        } else try self.joinPath(root, split.name);
        const candidate = if (split.subpath.len == 0)
            pkg_dir
        else
            try self.joinPath(pkg_dir, split.subpath);
        return self.tryTypeRootCandidate(candidate);
    }

    fn tryTypeRootCandidate(self: *Resolver, candidate: []const u8) ResolveError!?Resolution {
        if (try self.tryFileWithExtensions(candidate)) |r| {
            if (r.is_declaration) return .{ .path = r.path, .source = .type_roots, .is_declaration = true };
        }
        const trimmed = if (candidate.len > 1 and candidate[candidate.len - 1] == '/') candidate[0 .. candidate.len - 1] else candidate;
        const pkg_json = try self.joinPath(trimmed, "package.json");
        if (self.fs.fileExists(pkg_json)) {
            const outcome = try self.resolvePackageSubpath(trimmed, pkg_json, ".");
            switch (outcome) {
                .resolved => |r| if (r.is_declaration) {
                    return .{
                        .path = r.path,
                        .source = .type_roots,
                        .is_declaration = true,
                        .package_id = r.package_id,
                    };
                },
                .blocked => return null,
                .none => {},
            }
        }
        if (try self.tryDirectoryIndex(candidate)) |r| {
            if (r.is_declaration) return .{ .path = r.path, .source = .type_roots, .is_declaration = true };
        }
        return null;
    }

    /// `@types/<pkg>` parallel-directory lookup. When a JS-only package
    /// has no `.d.ts` of its own, tsc walks the SAME `node_modules`
    /// directory for `@types/<pkg>` (or `@types/<scope>__<name>` for
    /// scoped packages — `@scope/foo` becomes `@types/scope__foo`).
    /// Returns the resolved `Resolution` or null.
    fn tryAtTypesFallback(
        self: *Resolver,
        nm_dir: []const u8,
        pkg_name: []const u8,
        subpath: []const u8,
    ) ResolveError!?Resolution {
        if (pkg_name.len == 0) return null;
        const at_types_name: []const u8 = if (pkg_name[0] == '@') blk: {
            const slash = std.mem.indexOfScalar(u8, pkg_name, '/') orelse return null;
            const scope = pkg_name[1..slash];
            const tail = pkg_name[slash + 1 ..];
            break :blk try std.fmt.allocPrint(self.ar(), "@types/{s}__{s}", .{ scope, tail });
        } else try std.fmt.allocPrint(self.ar(), "@types/{s}", .{pkg_name});
        const at_root = try self.joinPath(nm_dir, at_types_name);
        if (!self.fs.directoryExists(at_root)) return null;
        const at_pkg_json = try self.joinPath(at_root, "package.json");
        if (subpath.len > 0) {
            const cand = try self.joinPath(at_root, subpath);
            if (try self.tryFileWithExtensions(cand)) |r| {
                if (isSupportedTypeScriptPath(r.path)) return try self.withAtTypesPackageId(.{
                    .path = r.path,
                    .source = .node_modules,
                    .is_declaration = r.is_declaration,
                }, at_root, at_pkg_json);
            }
            if (try self.tryDirectoryIndex(cand)) |r| {
                if (isSupportedTypeScriptPath(r.path)) return try self.withAtTypesPackageId(.{
                    .path = r.path,
                    .source = .node_modules,
                    .is_declaration = r.is_declaration,
                }, at_root, at_pkg_json);
            }
            return null;
        }
        if (self.fs.fileExists(at_pkg_json)) {
            const outcome = try self.resolvePackageSubpath(at_root, at_pkg_json, ".");
            switch (outcome) {
                .resolved => |r| if (isSupportedTypeScriptPath(r.path)) {
                    return try self.withAtTypesPackageId(.{
                        .path = r.path,
                        .source = .node_modules,
                        .is_declaration = r.is_declaration,
                    }, at_root, at_pkg_json);
                },
                .blocked, .none => {},
            }
        }
        const fallback = try self.joinPath(at_root, "index");
        if (try self.tryFileWithExtensions(fallback)) |r| {
            if (isSupportedTypeScriptPath(r.path)) return try self.withAtTypesPackageId(.{
                .path = r.path,
                .source = .node_modules,
                .is_declaration = r.is_declaration,
            }, at_root, at_pkg_json);
        }
        return null;
    }

    fn withAtTypesPackageId(
        self: *Resolver,
        resolution: Resolution,
        package_root: []const u8,
        package_json: []const u8,
    ) ResolveError!Resolution {
        if (!self.fs.fileExists(package_json)) return resolution;
        return self.withPackageId(resolution, package_root, package_json, false);
    }

    /// Outcome of `resolvePackageSubpath`. The `blocked` variant is
    /// distinct from `none` so callers can short-circuit when an
    /// `exports` map explicitly nulls out a condition path — tsc's
    /// `conditionalExportsResolutionFallbackNull` behavior says we
    /// must NOT fall back to the legacy file probe in that case.
    const SubpathOutcome = union(enum) {
        none,
        blocked,
        resolved: Resolution,
    };

    /// Walk a `package.json` for an `exports` (or `typesVersions`) entry
    /// covering `subpath` (which is `.` for the package root, or
    /// `./foo/bar` for subpaths). Honors the configured condition
    /// chain, with `types` always tried first (matches tsc's
    /// `getResolutionsForExports` ordering: types > user-conditions
    /// > "import"/"require"/"node" > "default"). A literal `null` value
    /// means "no resolution under this condition" and short-circuits
    /// further fallthrough — matching upstream's
    /// `conditionalExportsResolutionFallbackNull` behavior.
    fn resolvePackageSubpath(
        self: *Resolver,
        pkg_dir: []const u8,
        pkg_json: []const u8,
        subpath: []const u8,
    ) ResolveError!SubpathOutcome {
        const obj = self.loadPackageJson(pkg_json) orelse return .none;

        // 1) `exports` field (subpath or root). Only honored for
        //    strategies that recognize the field — `node10` and
        //    `classic` deliberately ignore it (per tsc's
        //    `node10AlternateResult_*` fixtures, which expect the
        //    legacy `main` to win even when `exports` is present).
        if (self.exportsResolutionEnabled()) {
            if (obj.get("exports")) |exports_v| {
                const key = if (std.mem.eql(u8, subpath, ".") or subpath.len == 0)
                    "."
                else
                    try std.fmt.allocPrint(self.ar(), "./{s}", .{subpath});
                const active_null = self.exportsHasActiveNullCondition(exports_v, key);
                if (try self.lookupExports(exports_v, key, "exports", pkg_dir)) |target| {
                    switch (target) {
                        .matched_null => return .blocked, // hard rejection
                        .matched => |m| {
                            if (!isValidPackageSubpathTarget(m.target)) return .blocked;
                            const joined = try self.joinPath(pkg_dir, m.target);
                            if (!isContainedInPackageDir(pkg_dir, joined, self.config.use_case_sensitive_file_names)) return .blocked;
                            // TS2209 — under `outDir`/`declarationDir`, tsc
                            // tries to map the exports target back to its
                            // source input *before* loading it directly, but
                            // can't establish the project root with no
                            // `rootDir` and no config file. It reports the
                            // ambiguity and leaves the specifier unresolved.
                            // Mirrors tsgo's `tryLoadInputFileForPath`
                            // (called at higher priority than the output).
                            if ((self.config.out_dir.len != 0 or self.config.declaration_dir.len != 0) and
                                self.config.config_file_path.len == 0 and
                                self.config.root_dir.len == 0 and
                                std.mem.indexOf(u8, joined, "/node_modules/") == null)
                            {
                                self.ambiguous_root = .{
                                    .entry = try self.ar().dupe(u8, key),
                                    .file = try self.ar().dupe(u8, pkg_json),
                                    .is_imports = false,
                                };
                                return .blocked;
                            }
                            if (try self.tryFileWithExtensions(joined)) |r| {
                                try self.tracePackagePeerDependencies(pkg_dir, obj);
                                var out = r;
                                out.blocked_by_exports_null = active_null;
                                out.package_json_map = true;
                                return .{ .resolved = out };
                            }
                            if (try self.tryLoadInputFileForPath(joined)) |r| {
                                try self.tracePackagePeerDependencies(pkg_dir, obj);
                                var out = r;
                                out.blocked_by_exports_null = active_null;
                                out.package_json_map = true;
                                return .{ .resolved = out };
                            }
                            // The exports map matched but the target file
                            // is missing on disk; tsc treats this as a
                            // resolution failure rather than falling back
                            // to the legacy `main` field.
                            return .blocked;
                        },
                        .not_matched => {
                            // The package has an `exports` map but it
                            // doesn't cover this subpath — tsc treats
                            // missing subpath entries as a hard fail
                            // (no fallback to legacy `main`).
                            self.traceMsg(6276, "Export specifier '{s}' does not exist in package.json scope at path '{s}'.", .{ key, pkg_dir });
                            return .blocked;
                        },
                        .invalid_target => return .blocked,
                    }
                }
            }
        }

        // 2) `typesVersions` field (TS-only — pattern map under a
        //    semver range). Mirror tsc's trace sequence from
        //    packagejson.GetVersionPaths, then resolve through the first
        //    entry that matches the compiler version.
        const is_root = std.mem.eql(u8, subpath, ".") or subpath.len == 0;
        const mapped_name: ?[]const u8 = if (is_root) try self.packageEntryName(pkg_dir, obj) else subpath;
        if (mapped_name) |name| {
            if (try self.selectTypesVersionsEntry(obj, name)) |entry| {
                if (try self.matchTypesVersions(pkg_dir, entry.map, name)) |r| {
                    try self.tracePackagePeerDependencies(pkg_dir, obj);
                    return .{ .resolved = r };
                }
            }
        }

        // 3) Bare-root: try the legacy `types`/`typings`/`module`/`main`
        //    fields. Only meaningful when subpath is "." since legacy
        //    fields don't address subpaths.
        if (std.mem.eql(u8, subpath, ".") or subpath.len == 0) {
            if (try self.resolvePackageMain(pkg_dir, pkg_json)) |r| return .{ .resolved = r };
        }
        return .none;
    }

    fn exportsHasActiveNullCondition(self: *Resolver, exports_v: std.json.Value, key: []const u8) bool {
        const node = self.exportsNodeForKey(exports_v, key) orelse return false;
        return self.conditionalNodeHasActiveNull(node);
    }

    fn exportsNodeForKey(self: *Resolver, exports_v: std.json.Value, key: []const u8) ?std.json.Value {
        _ = self;
        if (exports_v != .object) return if (std.mem.eql(u8, key, ".")) exports_v else null;
        const obj = exports_v.object;
        if (obj.get(key)) |entry| return entry;
        if (!std.mem.eql(u8, key, ".")) return null;
        var it = obj.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, ".")) return null;
        }
        return exports_v;
    }

    fn conditionalNodeHasActiveNull(self: *Resolver, node: std.json.Value) bool {
        if (node == .null) return true;
        if (node != .object) return false;
        const obj = node.object;
        var it = obj.iterator();
        while (it.next()) |entry| {
            const cond = entry.key_ptr.*;
            if (std.mem.eql(u8, cond, "types") or std.mem.eql(u8, cond, "default")) continue;
            if (!self.hasCondition(cond)) continue;
            const v = entry.value_ptr.*;
            if (v == .null) return true;
            if (self.conditionalNodeHasActiveNull(v)) return true;
        }
        if (obj.get("default")) |v| {
            if (v == .null) return true;
        }
        return false;
    }

    const TypeVersionsEntry = struct {
        map: std.json.ObjectMap,
    };

    const ts_compiler_version = "7.0.0-dev";
    const ts_compiler_version_major_minor = "7.0";

    fn selectTypesVersionsEntry(
        self: *Resolver,
        obj: std.json.ObjectMap,
        module_name: []const u8,
    ) ResolveError!?TypeVersionsEntry {
        const tv_v = obj.get("typesVersions") orelse {
            self.traceMsg(6100, "'package.json' does not have a '{s}' field.", .{"typesVersions"});
            return null;
        };
        if (tv_v != .object) {
            self.traceMsg(6105, "Expected type of '{s}' field in 'package.json' to be 'object', got '{s}'.", .{ "typesVersions", jsonValueTypeName(tv_v) });
            return null;
        }

        self.traceMsg(6206, "'package.json' has a 'typesVersions' field with version-specific path mappings.", .{});
        var it = tv_v.object.iterator();
        while (it.next()) |entry| {
            const range = entry.key_ptr.*;
            switch (typesVersionRangeMatches(range)) {
                .invalid => {
                    self.traceMsg(6209, "'package.json' has a 'typesVersions' entry '{s}' that is not a valid semver range.", .{range});
                    continue;
                },
                .no_match => continue,
                .match => {
                    if (entry.value_ptr.* != .object) {
                        const field_name = try std.fmt.allocPrint(self.ar(), "typesVersions['{s}']", .{range});
                        self.traceMsg(6105, "Expected type of '{s}' field in 'package.json' to be 'object', got '{s}'.", .{ field_name, jsonValueTypeName(entry.value_ptr.*) });
                        return null;
                    }
                    const lookup_key: []const u8 = if (std.mem.eql(u8, module_name, ".") or module_name.len == 0) "index" else module_name;
                    self.traceMsg(6208, "'package.json' has a 'typesVersions' entry '{s}' that matches compiler version '{s}', looking for a pattern to match module name '{s}'.", .{ range, ts_compiler_version, lookup_key });
                    return .{ .map = entry.value_ptr.*.object };
                },
            }
        }

        self.traceMsg(6207, "'package.json' does not have a 'typesVersions' entry that matches version '{s}'.", .{ts_compiler_version_major_minor});
        return null;
    }

    const ExportsLookup = union(enum) {
        not_matched,
        matched_null,
        invalid_target,
        matched: struct {
            target: []const u8,
            is_pattern: bool = false,
        },
    };

    fn lookupExports(
        self: *Resolver,
        node: std.json.Value,
        key: []const u8,
        kind: []const u8,
        scope_dir: []const u8,
    ) ResolveError!?ExportsLookup {
        // `exports` may be:
        //   - a string  → applies to "."
        //   - an object whose keys are subpath patterns ("./*", "."),
        //     each value being a target string OR a conditional object
        //   - a conditional object directly (no subpath keys) → applies to "."
        if (node == .string) {
            if (std.mem.eql(u8, key, ".")) {
                self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, node.string });
                return .{ .matched = .{ .target = node.string } };
            }
            return .not_matched;
        }
        if (node == .array) {
            if (std.mem.eql(u8, key, ".")) {
                if (try self.resolveConditional(node, kind, scope_dir, key)) |resolved| {
                    if (resolved == .matched) {
                        self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, resolved.matched.target });
                    }
                    return resolved;
                }
                return null;
            }
            return .not_matched;
        }
        if (node != .object) {
            self.traceInvalidPackageJsonTarget(scope_dir, key);
            return .invalid_target;
        }
        const obj = node.object;
        // Subpath-keyed when a key begins with `.` (`exports`) OR `#`
        // (`imports`). The `imports` map shares this shape but its keys
        // are private `#`-prefixed specifiers rather than `./` subpaths.
        const looks_subpath_keyed = blk: {
            var it = obj.iterator();
            while (it.next()) |e| {
                if (std.mem.startsWith(u8, e.key_ptr.*, ".") or
                    std.mem.startsWith(u8, e.key_ptr.*, "#")) break :blk true;
            }
            break :blk false;
        };
        if (looks_subpath_keyed) {
            // Exact match first.
            if (obj.get(key)) |entry| {
                if (try self.resolveConditional(entry, kind, scope_dir, key)) |resolved| {
                    if (resolved == .matched) {
                        self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, resolved.matched.target });
                    }
                    return resolved;
                }
                return null;
            }
            // Pattern match (e.g. `./*`, `./foo/*`, or `./*.ts`) using Node/TS
            // PATTERN_KEY_COMPARE: longer prefix wins, then longer full pattern (suffix) wins.
            var best_prefix_len: usize = 0;
            var best_pat_len: usize = 0;
            var best_entry: ?std.json.Value = null;
            var best_substitution: []const u8 = "";
            var it = obj.iterator();
            while (it.next()) |e| {
                const pat = e.key_ptr.*;
                const star_at = std.mem.indexOfScalar(u8, pat, '*') orelse continue;
                const substitution = matchPattern(pat, key) orelse continue;
                if (best_entry != null) {
                    if (star_at < best_prefix_len) continue;
                    if (star_at == best_prefix_len and pat.len <= best_pat_len) continue;
                }
                best_prefix_len = star_at;
                best_pat_len = pat.len;
                best_entry = e.value_ptr.*;
                best_substitution = substitution;
            }
            if (best_entry) |entry| {
                const conditional = try self.resolveConditional(entry, kind, scope_dir, key);
                if (conditional) |c| switch (c) {
                    .matched_null => return c,
                    .invalid_target => return c,
                    .matched => |m| {
                        // Replace ALL `*` occurrences in the target per Node.js / TS
                        // subpath pattern spec (e.g. `./*/index-*.d.ts`).
                        if (std.mem.indexOfScalar(u8, m.target, '*') != null) {
                            // Reject wildcard substitutions attempting path traversal or `node_modules` escape.
                            if (!isSafeSubpathSubstitution(best_substitution)) return .invalid_target;
                            const expanded = try std.mem.replaceOwned(u8, self.ar(), m.target, "*", best_substitution);
                            if (std.mem.startsWith(u8, expanded, "./") or std.mem.startsWith(u8, expanded, "../") or isAbsolute(expanded)) {
                                if (!isValidPackageSubpathTarget(expanded)) return .invalid_target;
                            } else if (std.mem.eql(u8, kind, "exports")) {
                                return .invalid_target;
                            }
                            self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, expanded });
                            return .{ .matched = .{ .target = expanded, .is_pattern = true } };
                        }
                        self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, m.target });
                        return c;
                    },
                    .not_matched => return .not_matched,
                };
            }
            return .not_matched;
        }
        // Conditional object directly — only valid for the root.
        if (std.mem.eql(u8, key, ".")) {
            if (try self.resolveConditional(node, kind, scope_dir, key)) |resolved| {
                if (resolved == .matched) {
                    self.traceMsg(6404, "Using '{s}' subpath '{s}' with target '{s}'.", .{ kind, key, resolved.matched.target });
                }
                return resolved;
            }
            return null;
        }
        return .not_matched;
    }

    fn traceInvalidPackageJsonTarget(self: *Resolver, scope_dir: []const u8, specifier: []const u8) void {
        self.traceMsg(6275, "package.json scope '{s}' has invalid type for target of specifier '{s}'", .{ scope_dir, specifier });
    }

    fn resolveConditional(
        self: *Resolver,
        node: std.json.Value,
        kind: []const u8,
        scope_dir: []const u8,
        specifier: []const u8,
    ) ResolveError!?ExportsLookup {
        if (node == .null) return .matched_null;
        if (node == .string) return .{ .matched = .{ .target = node.string } };
        if (node == .array) {
            if (node.array.items.len == 0) {
                self.traceInvalidPackageJsonTarget(scope_dir, specifier);
                return .invalid_target;
            }
            var saw_invalid_target = false;
            var first_matched: ?ExportsLookup = null;
            for (node.array.items) |item| {
                if (try self.resolveConditional(item, kind, scope_dir, specifier)) |inner| {
                    switch (inner) {
                        .not_matched => {},
                        .invalid_target => saw_invalid_target = true,
                        .matched_null => return inner,
                        .matched => |m| {
                            // Backtrack across fallback array entries when a relative
                            // target does not exist on disk (e.g. `["./missing.js", "./ok.js"]`).
                            if (scope_dir.len > 0 and std.mem.startsWith(u8, m.target, "./") and std.mem.indexOfScalar(u8, m.target, '*') == null) {
                                const cand = try self.joinPath(scope_dir, m.target);
                                if (try self.tryFileWithExtensions(cand) != null or try self.tryLoadInputFileForPath(cand) != null) {
                                    return inner;
                                }
                                if (first_matched == null) first_matched = inner;
                            } else {
                                return inner;
                            }
                        },
                    }
                }
            }
            if (first_matched) |m| return m;
            if (saw_invalid_target) return .invalid_target;
            self.traceInvalidPackageJsonTarget(scope_dir, specifier);
            return .invalid_target;
        }
        if (node != .object) {
            self.traceInvalidPackageJsonTarget(scope_dir, specifier);
            return .invalid_target;
        }
        const obj = node.object;
        self.traceMsg(6413, "Entering conditional exports.", .{});
        defer self.traceMsg(6416, "Exiting conditional exports.", .{});
        var saw_invalid_target = false;

        // TypeScript type resolution tries `"types"` first (while
        // `exportsHasActiveNullCondition` tracks whether an active runtime
        // condition is `null`), UNLESS an active condition declared earlier in
        // JSON key order is a nested conditional object that itself exposes a
        // `"types"` branch (e.g. dual ESM/CJS packages with a trailing fallback
        // `"types"` key). Remaining conditions—including `"default"`—are
        // evaluated strictly in JSON key declaration order.
        const defer_top_level_types = blk: {
            if (obj.get("types") == null) break :blk false;
            var pre_it = obj.iterator();
            while (pre_it.next()) |pre| {
                const k = pre.key_ptr.*;
                if (std.mem.eql(u8, k, "types")) break :blk false;
                if (std.mem.eql(u8, k, "default") or !self.hasCondition(k)) continue;
                if (pre.value_ptr.* == .object and pre.value_ptr.object.get("types") != null) {
                    break :blk true;
                }
            }
            break :blk false;
        };

        if (!defer_top_level_types) {
            if (obj.get("types")) |v| {
                self.traceMsg(6403, "Matched '{s}' condition '{s}'.", .{ kind, "types" });
                if (try self.resolveConditional(v, kind, scope_dir, specifier)) |inner| {
                    switch (inner) {
                        .matched => {
                            self.traceMsg(6414, "Resolved under condition '{s}'.", .{"types"});
                            return inner;
                        },
                        .matched_null => return inner,
                        .invalid_target => saw_invalid_target = true,
                        .not_matched => {},
                    }
                }
                self.traceMsg(6415, "Failed to resolve under condition '{s}'.", .{"types"});
            }
        }

        var cond_it = obj.iterator();
        while (cond_it.next()) |entry| {
            const cond = entry.key_ptr.*;
            if (!defer_top_level_types and std.mem.eql(u8, cond, "types")) continue;
            const is_active = std.mem.eql(u8, cond, "types") or std.mem.eql(u8, cond, "default") or self.hasCondition(cond);
            if (!is_active) {
                self.traceMsg(6405, "Saw non-matching condition '{s}'.", .{cond});
                continue;
            }
            const v = entry.value_ptr.*;
            self.traceMsg(6403, "Matched '{s}' condition '{s}'.", .{ kind, cond });
            if (try self.resolveConditional(v, kind, scope_dir, specifier)) |inner| {
                switch (inner) {
                    .matched => {
                        self.traceMsg(6414, "Resolved under condition '{s}'.", .{cond});
                        return inner;
                    },
                    .matched_null => return inner,
                    .invalid_target => saw_invalid_target = true,
                    .not_matched => {},
                }
            }
            self.traceMsg(6415, "Failed to resolve under condition '{s}'.", .{cond});
        }
        if (saw_invalid_target) return .invalid_target;
        return .not_matched;
    }

    fn matchTypesVersions(
        self: *Resolver,
        pkg_dir: []const u8,
        map: std.json.ObjectMap,
        subpath: []const u8,
    ) ResolveError!?Resolution {
        // Subpath shape per upstream tsc: a bare-specifier suffix
        // (no leading `./`). For the root case (`.` / empty), tsc
        // treats the lookup key as `index` — so a `{ "*": ["ts3.1/*"] }`
        // mapping resolves the package root through `ts3.1/index.d.ts`.
        // This matches `typesVersions.justIndex.ts` and
        // `typesVersions.multiFile.ts` baselines.
        const is_root = std.mem.eql(u8, subpath, ".") or subpath.len == 0;
        const lookup_key: []const u8 = if (is_root) "index" else subpath;
        // Exact (literal) matches first — tsc's `getPatternFromSpec`
        // tries exact non-wildcard keys before wildcards.
        var it_exact = map.iterator();
        while (it_exact.next()) |e| {
            const pat = e.key_ptr.*;
            if (std.mem.indexOfScalar(u8, pat, '*') != null) continue;
            if (!std.mem.eql(u8, pat, lookup_key)) continue;
            const targets = e.value_ptr.*;
            if (targets != .array) continue;
            for (targets.array.items) |t| {
                if (t != .string) continue;
                const joined = try self.joinPath(pkg_dir, t.string);
                if (try self.tryFileWithExtensions(joined)) |r| return r;
                // A mapped directory never consults a nested package.json.
                if (try self.tryDirectoryIndexNoPkg(std.mem.trimEnd(u8, joined, "/"))) |r| return r;
            }
            return null;
        }
        // Wildcard pass — pick the LONGEST matching prefix per tsc's
        // `getPatternFromSpec` ordering rule.
        var best_prefix_len: usize = 0;
        var best_targets: ?std.json.Value = null;
        var best_captured: []const u8 = "";
        var found_any = false;
        var it_wild = map.iterator();
        while (it_wild.next()) |e| {
            const pat = e.key_ptr.*;
            const star_at = std.mem.indexOfScalar(u8, pat, '*') orelse continue;
            const targets = e.value_ptr.*;
            if (targets != .array) continue;
            const captured = matchPattern(pat, lookup_key) orelse continue;
            const prefix_len = star_at;
            if (found_any and prefix_len < best_prefix_len) continue;
            found_any = true;
            best_prefix_len = prefix_len;
            best_targets = targets;
            best_captured = captured;
        }
        if (best_targets) |targets| {
            for (targets.array.items) |t| {
                if (t != .string) continue;
                // typesVersions targets place the wildcard wherever it
                // logically substitutes — `ts3.1/*` ends in `*`,
                // `fallback/*.d.ts` has it INSIDE. Use the FIRST
                // `*` per tsc's `getPatternFromSpec` (one wildcard
                // per side). Falls back to literal when no `*`.
                const expanded = try substituteFirstStar(self.ar(), t.string, best_captured);
                const joined = try self.joinPath(pkg_dir, expanded);
                if (try self.tryFileWithExtensions(joined)) |r| return r;
                // A mapped directory never consults a nested package.json.
                if (try self.tryDirectoryIndexNoPkg(std.mem.trimEnd(u8, joined, "/"))) |r| return r;
            }
        }
        return null;
    }

    /// tsc's `tryLoadInputFileForPath` subset. When resolving package
    /// `exports` under a project with `outDir` / `declarationDir`, an
    /// export target may name an emitted file that is not physically
    /// present in the test VFS yet (`./types/index.d.ts`,
    /// `./dist/index.js`). TypeScript maps that output path back to the
    /// source input relative to `rootDir` (or the config directory) and
    /// then probes source extensions.
    fn tryLoadInputFileForPath(self: *Resolver, output_path: []const u8) ResolveError!?Resolution {
        if (std.mem.indexOf(u8, output_path, "/node_modules/") != null) return null;
        const config_root = self.configRootDir() orelse return null;
        if (self.config.declaration_dir.len != 0) {
            if (try self.tryLoadInputFileFromOutputDir(output_path, self.config.declaration_dir, config_root)) |r| return r;
        }
        if (self.config.out_dir.len != 0 and
            !std.mem.eql(u8, self.config.out_dir, self.config.declaration_dir))
        {
            if (try self.tryLoadInputFileFromOutputDir(output_path, self.config.out_dir, config_root)) |r| return r;
        }
        return null;
    }

    fn tryLoadInputFileFromOutputDir(
        self: *Resolver,
        output_path: []const u8,
        configured_output_dir: []const u8,
        config_root: []const u8,
    ) ResolveError!?Resolution {
        const output_dir = try self.joinPath(config_root, configured_output_dir);
        if (!pathHasDirPrefix(output_path, output_dir)) return null;
        const rel = output_path[output_dir.len..];
        const rel_trimmed = if (rel.len > 0 and rel[0] == '/') rel[1..] else rel;
        const source_root = if (self.config.root_dir.len != 0)
            try self.joinPath(config_root, self.config.root_dir)
        else
            config_root;
        const source_base_with_output_ext = try self.joinPath(source_root, rel_trimmed);
        const source_base = stripOutputExtension(source_base_with_output_ext) orelse source_base_with_output_ext;
        const candidates = sourceExtensionsForOutputPath(output_path);
        for (candidates) |ext| {
            const candidate = std.fmt.allocPrint(self.ar(), "{s}{s}", .{ source_base, ext }) catch return error.OutOfMemory;
            if (try self.fileExistsTraced(candidate)) {
                return .{
                    .path = candidate,
                    .source = .package_exports,
                    .is_declaration = isDeclarationPath(candidate),
                    .project_reference_output = if (self.config.project_reference_output_diagnostics) output_path else null,
                };
            }
        }
        return null;
    }

    fn configRootDir(self: *Resolver) ?[]const u8 {
        if (self.config.config_file_path.len != 0) return dirname(self.config.config_file_path);
        return null;
    }

    fn configuredRootDir(self: *Resolver, root: []const u8) ResolveError![]const u8 {
        if (root.len == 0 or isAbsolute(root)) return root;
        const config_root = self.configRootDir() orelse return root;
        return try self.joinPath(config_root, root);
    }
};

/// Split a bare specifier into `(packageName, subpath)`.
/// Examples:
///   "foo"            → ("foo", "")
///   "foo/bar/baz"    → ("foo", "bar/baz")
///   "@scope/foo"     → ("@scope/foo", "")
///   "@scope/foo/bar" → ("@scope/foo", "bar")
pub fn packageNameSplit(specifier: []const u8) struct { name: []const u8, subpath: []const u8 } {
    if (specifier.len == 0) return .{ .name = "", .subpath = "" };
    var first_slash: ?usize = null;
    for (specifier, 0..) |c, i| {
        if (c == '/') {
            first_slash = i;
            break;
        }
    }
    const fs1 = first_slash orelse return .{ .name = specifier, .subpath = "" };
    if (specifier[0] == '@') {
        // Scoped: name is `@scope/pkg`, find the second slash.
        const after = specifier[fs1 + 1 ..];
        for (after, 0..) |c, i| {
            if (c == '/') {
                const name_end = fs1 + 1 + i;
                return .{ .name = specifier[0..name_end], .subpath = specifier[name_end + 1 ..] };
            }
        }
        // Just `@scope/pkg` with no further slash.
        return .{ .name = specifier, .subpath = "" };
    }
    return .{ .name = specifier[0..fs1], .subpath = specifier[fs1 + 1 ..] };
}

// =============================================================================
// Path utilities
// =============================================================================

fn isRelative(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '.') {
        if (s.len == 1) return true;
        if (s[1] == '/' or s[1] == '\\') return true;
        if (s[1] == '.') return true;
    }
    return false;
}

fn isAbsolute(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '/') return true;
    // Windows drive letter: C:\ or C:/
    if (s.len >= 3 and s[1] == ':') {
        const c0 = s[0];
        if ((c0 >= 'A' and c0 <= 'Z') or (c0 >= 'a' and c0 <= 'z')) {
            if (s[2] == '/' or s[2] == '\\') return true;
        }
    }
    return false;
}

fn looksLikeAbsoluteUriSpecifier(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, ':') != null;
}

fn jsonValueTypeName(value: std.json.Value) []const u8 {
    return switch (value) {
        .null => "null",
        .bool => "boolean",
        .integer, .float, .number_string => "number",
        .string => "string",
        .array => "array",
        .object => "object",
    };
}

fn packageJsonFieldIsFalsy(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .bool => |b| !b,
        else => false,
    };
}

fn isValidPackageSubpathTarget(target: []const u8) bool {
    if (!std.mem.startsWith(u8, target, "./")) return false;
    if (std.mem.indexOfScalar(u8, target, '\\') != null) return false;
    var segs = std.mem.splitScalar(u8, target[2..], '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
        if (std.ascii.eqlIgnoreCase(seg, "node_modules")) return false;
    }
    return true;
}

fn isSafeSubpathSubstitution(sub: []const u8) bool {
    if (std.mem.indexOfScalar(u8, sub, '\\') != null) return false;
    var segs = std.mem.splitScalar(u8, sub, '/');
    while (segs.next()) |seg| {
        if (std.mem.eql(u8, seg, "..") or std.mem.eql(u8, seg, ".")) return false;
        if (std.ascii.eqlIgnoreCase(seg, "node_modules")) return false;
    }
    return true;
}

fn isContainedInPackageDir(pkg_dir: []const u8, joined: []const u8, case_sensitive: bool) bool {
    const base = std.mem.trimEnd(u8, pkg_dir, "/");
    if (base.len == 0) return true;
    if (joined.len < base.len) return false;
    const prefix_matches = if (case_sensitive)
        std.mem.eql(u8, joined[0..base.len], base)
    else
        std.ascii.eqlIgnoreCase(joined[0..base.len], base);
    if (!prefix_matches) return false;
    return joined.len == base.len or joined[base.len] == '/';
}

const TypesVersionRangeMatch = enum { invalid, no_match, match };

fn typesVersionRangeMatches(range: []const u8) TypesVersionRangeMatch {
    const trimmed = std.mem.trim(u8, range, " \t\r\n");
    if (trimmed.len == 0) return .invalid;

    // Support `||`-separated OR comparator sets, each containing one or more
    // whitespace-separated AND comparators (e.g. `>=3.1 <4.0 || >=5.0`).
    var any_matched = false;
    var or_iter = std.mem.splitSequence(u8, trimmed, "||");
    while (or_iter.next()) |raw_branch| {
        const branch = std.mem.trim(u8, raw_branch, " \t\r\n");
        if (branch.len == 0) return .invalid;
        var branch_matched = true;
        var i: usize = 0;
        var count: usize = 0;
        while (i < branch.len) {
            while (i < branch.len and (branch[i] == ' ' or branch[i] == '\t')) i += 1;
            if (i >= branch.len) break;
            count += 1;
            const res = parseAndEvalComparator(branch, &i);
            switch (res) {
                .invalid => return .invalid,
                .no_match => branch_matched = false,
                .match => {},
            }
        }
        if (count == 0) return .invalid;
        if (branch_matched) any_matched = true;
    }
    return if (any_matched) .match else .no_match;
}

fn parseAndEvalComparator(s: []const u8, i: *usize) TypesVersionRangeMatch {
    if (i.* >= s.len) return .invalid;
    if (s[i.*] == '*' or s[i.*] == 'x' or s[i.*] == 'X') {
        if (i.* + 1 == s.len or s[i.* + 1] == ' ' or s[i.* + 1] == '\t') {
            i.* += 1;
            return .match;
        }
    }

    var op: enum { exact, gt, gte, lt, lte, caret, tilde } = .exact;
    if (std.mem.startsWith(u8, s[i.*..], ">=")) {
        op = .gte;
        i.* += 2;
    } else if (std.mem.startsWith(u8, s[i.*..], "<=")) {
        op = .lte;
        i.* += 2;
    } else if (s[i.*] == '>') {
        op = .gt;
        i.* += 1;
    } else if (s[i.*] == '<') {
        op = .lt;
        i.* += 1;
    } else if (s[i.*] == '^') {
        op = .caret;
        i.* += 1;
    } else if (s[i.*] == '~') {
        op = .tilde;
        i.* += 1;
    } else if (s[i.*] == '=') {
        op = .exact;
        i.* += 1;
    }
    while (i.* < s.len and s[i.*] == ' ') i.* += 1;
    const major = parseUnsignedPrefix(s, i) orelse return .invalid;
    var minor: u32 = 0;
    if (i.* < s.len and s[i.*] == '.') {
        i.* += 1;
        minor = parseUnsignedPrefix(s, i) orelse return .invalid;
    }
    if (i.* < s.len and s[i.*] == '.') {
        i.* += 1;
        _ = parseUnsignedPrefix(s, i) orelse return .invalid;
    }
    // Consume optional prerelease/build suffix (`-rc.1`, `+meta`) up to whitespace.
    if (i.* < s.len) {
        const c = s[i.*];
        if (c == '-' or c == '+') {
            while (i.* < s.len and s[i.*] != ' ' and s[i.*] != '\t') i.* += 1;
        } else if (c != ' ' and c != '\t') {
            return .invalid;
        }
    }

    const cmp = compareMajorMinor(7, 0, major, minor);
    return switch (op) {
        .exact => if (cmp == 0) .match else .no_match,
        .caret => if (major == 7) (if (cmp >= 0) .match else .no_match) else .no_match,
        .tilde => if (major == 7 and minor == 0) .match else .no_match,
        .gt => if (cmp > 0) .match else .no_match,
        .gte => if (cmp >= 0) .match else .no_match,
        .lt => if (cmp < 0) .match else .no_match,
        .lte => if (cmp <= 0) .match else .no_match,
    };
}

fn parseUnsignedPrefix(s: []const u8, index: *usize) ?u32 {
    if (index.* >= s.len or s[index.*] < '0' or s[index.*] > '9') return null;
    var value: u32 = 0;
    while (index.* < s.len) : (index.* += 1) {
        const c = s[index.*];
        if (c < '0' or c > '9') break;
        value = std.math.mul(u32, value, 10) catch return null;
        value = std.math.add(u32, value, @as(u32, c - '0')) catch return null;
    }
    return value;
}

fn compareMajorMinor(lhs_major: u32, lhs_minor: u32, rhs_major: u32, rhs_minor: u32) i8 {
    if (lhs_major > rhs_major) return 1;
    if (lhs_major < rhs_major) return -1;
    if (lhs_minor > rhs_minor) return 1;
    if (lhs_minor < rhs_minor) return -1;
    return 0;
}

fn knownExtension(s: []const u8) ?[]const u8 {
    const exts = [_][]const u8{
        ".d.home", ".d.mts", ".d.cts", ".d.ts", ".d.hm",
        ".home",   ".tsx",   ".mts",   ".cts",  ".jsx",
        ".mjs",    ".cjs",   ".ts",    ".hm",   ".js",
    };
    for (exts) |ext| if (std.mem.endsWith(u8, s, ext)) return ext;
    return null;
}

fn isDeclarationPath(s: []const u8) bool {
    return std.mem.endsWith(u8, s, ".d.ts") or
        std.mem.endsWith(u8, s, ".d.mts") or
        std.mem.endsWith(u8, s, ".d.cts") or
        std.mem.endsWith(u8, s, ".d.hm") or
        std.mem.endsWith(u8, s, ".d.home") or
        (std.mem.endsWith(u8, s, ".ts") and std.mem.indexOf(u8, s, ".d.") != null);
}

fn isSupportedTsOrJsonPath(s: []const u8) bool {
    return std.mem.endsWith(u8, s, ".ts") or
        std.mem.endsWith(u8, s, ".tsx") or
        std.mem.endsWith(u8, s, ".mts") or
        std.mem.endsWith(u8, s, ".cts") or
        std.mem.endsWith(u8, s, ".hm") or
        std.mem.endsWith(u8, s, ".home") or
        std.mem.endsWith(u8, s, ".json");
}

fn isSupportedTypeScriptPath(s: []const u8) bool {
    return std.mem.endsWith(u8, s, ".ts") or
        std.mem.endsWith(u8, s, ".tsx") or
        std.mem.endsWith(u8, s, ".mts") or
        std.mem.endsWith(u8, s, ".cts") or
        std.mem.endsWith(u8, s, ".hm") or
        std.mem.endsWith(u8, s, ".home");
}

fn isInferredTypesContainingFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, "/__inferred type names__.ts") or
        std.mem.eql(u8, path, "__inferred type names__.ts");
}

fn freeOwnedStringItems(gpa: std.mem.Allocator, items: []const []const u8) void {
    for (items) |item| gpa.free(item);
}

fn isPreferredNodeModuleExtension(ext: []const u8) bool {
    return isDeclarationPath(ext) or
        std.mem.eql(u8, ext, ".ts") or
        std.mem.eql(u8, ext, ".tsx") or
        std.mem.eql(u8, ext, ".mts") or
        std.mem.eql(u8, ext, ".cts") or
        std.mem.eql(u8, ext, ".hm") or
        std.mem.eql(u8, ext, ".home");
}

fn pathHasDirPrefix(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return path[dir.len] == '/';
}

fn rootDirSuffix(path: []const u8, root: []const u8) ?[]const u8 {
    if (root.len == 0) return null;
    if (!pathHasDirPrefix(path, root)) return null;
    if (path.len == root.len) return "";
    var start = root.len;
    while (start < path.len and path[start] == '/') start += 1;
    return path[start..];
}

fn stripOutputExtension(path: []const u8) ?[]const u8 {
    const exts = [_][]const u8{ ".d.ts", ".d.mts", ".d.cts", ".js", ".jsx", ".mjs", ".cjs" };
    inline for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return path[0 .. path.len - ext.len];
    }
    return null;
}

fn isImplementationOutputPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".js") or
        std.mem.endsWith(u8, path, ".jsx") or
        std.mem.endsWith(u8, path, ".mjs") or
        std.mem.endsWith(u8, path, ".cjs");
}

fn sourceExtensionsForOutputPath(path: []const u8) []const []const u8 {
    if (std.mem.endsWith(u8, path, ".d.mts") or std.mem.endsWith(u8, path, ".mjs")) return &.{ ".mts", ".d.mts", ".mjs" };
    if (std.mem.endsWith(u8, path, ".d.cts") or std.mem.endsWith(u8, path, ".cjs")) return &.{ ".cts", ".d.cts", ".cjs" };
    if (std.mem.endsWith(u8, path, ".jsx")) return &.{ ".tsx", ".d.ts", ".jsx" };
    return &.{ ".ts", ".tsx", ".d.ts", ".js", ".jsx" };
}

fn hasExtension(s: []const u8, ext: []const u8) bool {
    return std.mem.endsWith(u8, s, ext);
}

/// Returns the directory portion of `path` (everything up to but
/// not including the last `/`). For absolute paths whose only `/`
/// is the leading one, returns "/"; for relative paths with no
/// separator, returns "".
pub fn dirname(path: []const u8) []const u8 {
    var i: usize = path.len;
    while (i > 0) {
        i -= 1;
        if (path[i] == '/' or path[i] == '\\') {
            if (i == 0) return path[0..1]; // root: "/x" -> "/"
            return path[0..i];
        }
    }
    return "";
}

/// Whether the last path component of `path` is `.` or `..`.
fn endsWithDotComponent(path: []const u8) bool {
    var start: usize = path.len;
    while (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') start -= 1;
    const last = path[start..];
    return std.mem.eql(u8, last, ".") or std.mem.eql(u8, last, "..");
}

/// tsc's `NormalizePath`: `/`-separated, `.` and empty segments dropped, `..`
/// segments collapsed against the previous segment (kept when a relative path
/// climbs above its start, dropped at a root), and a trailing separator kept.
fn normalizePath(gpa: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    var root_len: usize = 0;
    if (path.len >= 1 and (path[0] == '/' or path[0] == '\\')) {
        root_len = 1;
    } else if (path.len >= 3 and path[1] == ':' and (path[2] == '/' or path[2] == '\\')) {
        root_len = 3;
    }
    var segments: std.ArrayListUnmanaged([]const u8) = .empty;
    defer segments.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, path[root_len..], "/\\");
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (segments.items.len != 0 and !std.mem.eql(u8, segments.items[segments.items.len - 1], "..")) {
                _ = segments.pop();
                continue;
            }
            if (root_len != 0) continue;
        }
        try segments.append(gpa, segment);
    }
    const trailing = path.len > root_len and (path[path.len - 1] == '/' or path[path.len - 1] == '\\');
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    if (root_len == 1) try out.append(gpa, '/');
    if (root_len == 3) try out.appendSlice(gpa, &.{ path[0], ':', '/' });
    for (segments.items, 0..) |segment, i| {
        if (i != 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, segment);
    }
    if (trailing and segments.items.len != 0) try out.append(gpa, '/');
    return out.toOwnedSlice(gpa);
}

/// Match `pattern` (which may contain one `*`) against `s`. Returns the
/// substring that bound to `*`, or null on mismatch. Empty pattern
/// matches anything.
pub fn matchPattern(pattern: []const u8, s: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, pattern, '*')) |star_at| {
        const prefix = pattern[0..star_at];
        const suffix = pattern[star_at + 1 ..];
        if (!std.mem.startsWith(u8, s, prefix)) return null;
        if (!std.mem.endsWith(u8, s, suffix)) return null;
        if (s.len < prefix.len + suffix.len) return null;
        return s[prefix.len .. s.len - suffix.len];
    }
    if (std.mem.eql(u8, pattern, s)) return "";
    return null;
}

/// Expand a path-mapping target. If `target` contains `*`, replace
/// with `substitution`. Otherwise return as-is.
pub fn expandTarget(gpa: std.mem.Allocator, target: []const u8, substitution: []const u8) ![]const u8 {
    return try substituteFirstStar(gpa, target, substitution);
}

/// Replace the first `*` in `target` with `substitution`. Matches
/// tsc's `getPatternFromSpec` semantics: one wildcard per side of
/// the mapping, substituted positionally. Used by `typesVersions`
/// target expansion and the exports-pattern walker.
pub fn substituteFirstStar(gpa: std.mem.Allocator, target: []const u8, substitution: []const u8) ![]const u8 {
    const at = std.mem.indexOfScalar(u8, target, '*') orelse return gpa.dupe(u8, target);
    return std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ target[0..at], substitution, target[at + 1 ..] });
}

// =============================================================================
// Virtual filesystem (for tests)
// =============================================================================

pub const VirtualFs = struct {
    gpa: std.mem.Allocator,
    files: std.StringHashMapUnmanaged([]const u8),
    dirs: std.StringHashMapUnmanaged(void),
    realpaths: std.StringHashMapUnmanaged([]const u8),
    case_insensitive: bool = false,

    pub fn init(gpa: std.mem.Allocator) VirtualFs {
        return .{ .gpa = gpa, .files = .empty, .dirs = .empty, .realpaths = .empty };
    }

    pub fn deinit(self: *VirtualFs) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        var dit = self.dirs.iterator();
        while (dit.next()) |entry| self.gpa.free(entry.key_ptr.*);
        var rit = self.realpaths.iterator();
        while (rit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.files.deinit(self.gpa);
        self.dirs.deinit(self.gpa);
        self.realpaths.deinit(self.gpa);
    }

    pub fn addFile(self: *VirtualFs, path: []const u8, content: []const u8) !void {
        // Replace existing entry's key+value if present.
        if (self.files.fetchRemove(path)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        const key = try self.gpa.dupe(u8, path);
        const val = try self.gpa.dupe(u8, content);
        try self.files.put(self.gpa, key, val);
        // Auto-add ancestor directories (idempotent).
        var dir = dirname(path);
        while (dir.len > 0) {
            if (!self.dirs.contains(dir)) {
                const dkey = try self.gpa.dupe(u8, dir);
                try self.dirs.put(self.gpa, dkey, {});
            }
            const parent = dirname(dir);
            if (std.mem.eql(u8, parent, dir)) break;
            dir = parent;
        }
    }

    /// Remove one source without erasing its parent directories. Watch-mode
    /// tests use this to model a file disappearing and later returning at
    /// the same path, including when the replacement has identical metadata.
    pub fn removeFile(self: *VirtualFs, path: []const u8) bool {
        const removed = self.files.fetchRemove(path) orelse return false;
        self.gpa.free(removed.key);
        self.gpa.free(removed.value);
        return true;
    }

    pub fn addRealPath(self: *VirtualFs, path: []const u8, real_path: []const u8) !void {
        if (self.realpaths.fetchRemove(path)) |old| {
            self.gpa.free(old.key);
            self.gpa.free(old.value);
        }
        const key = try self.gpa.dupe(u8, path);
        const val = try self.gpa.dupe(u8, real_path);
        try self.realpaths.put(self.gpa, key, val);
    }

    pub fn fs(self: *VirtualFs) FileSystem {
        return .{ .ptr = self, .vtable = &vt };
    }

    const vt: FileSystem.VTable = .{
        .fileExists = vfsFileExists,
        .directoryExists = vfsDirExists,
        .readFile = vfsReadFile,
        .readDir = vfsReadDir,
        .realpath = vfsRealpath,
    };

    fn vfsFileExists(p: *anyopaque, path: []const u8) bool {
        const self: *VirtualFs = @ptrCast(@alignCast(p));
        if (self.files.contains(path)) return true;
        if (!self.case_insensitive) return false;
        var it = self.files.keyIterator();
        while (it.next()) |key| {
            if (std.ascii.eqlIgnoreCase(key.*, path)) return true;
        }
        return false;
    }

    fn vfsDirExists(p: *anyopaque, path: []const u8) bool {
        const self: *VirtualFs = @ptrCast(@alignCast(p));
        if (self.dirs.contains(path)) return true;
        if (!self.case_insensitive) return false;
        var it = self.dirs.keyIterator();
        while (it.next()) |key| {
            if (std.ascii.eqlIgnoreCase(key.*, path)) return true;
        }
        return false;
    }

    fn vfsReadFile(p: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *VirtualFs = @ptrCast(@alignCast(p));
        if (self.files.get(path)) |v| return gpa.dupe(u8, v);
        if (self.case_insensitive) {
            var it = self.files.iterator();
            while (it.next()) |entry| {
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, path)) return gpa.dupe(u8, entry.value_ptr.*);
            }
        }
        return error.FileNotFound;
    }

    fn vfsReadDir(p: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]FileSystem.DirEntry {
        const self: *VirtualFs = @ptrCast(@alignCast(p));
        if (!vfsDirExists(p, path)) return error.FileNotFound;
        var out: std.ArrayListUnmanaged(FileSystem.DirEntry) = .empty;
        errdefer {
            for (out.items) |entry| gpa.free(entry.name);
            out.deinit(gpa);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = seen.iterator();
            while (it.next()) |entry| gpa.free(entry.key_ptr.*);
            seen.deinit(gpa);
        }

        var dit = self.dirs.iterator();
        while (dit.next()) |entry| {
            const child = immediateChildNameCase(path, entry.key_ptr.*, self.case_insensitive) orelse continue;
            if (seen.contains(child)) continue;
            try appendVfsDirEntry(gpa, &out, &seen, child, true);
        }

        var fit = self.files.iterator();
        while (fit.next()) |entry| {
            const child = immediateChildNameCase(path, entry.key_ptr.*, self.case_insensitive) orelse continue;
            if (seen.contains(child)) continue;
            try appendVfsDirEntry(gpa, &out, &seen, child, false);
        }
        return out.toOwnedSlice(gpa);
    }

    fn vfsRealpath(p: *anyopaque, gpa: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *VirtualFs = @ptrCast(@alignCast(p));
        const v = self.realpaths.get(path) orelse path;
        return gpa.dupe(u8, v);
    }
};

fn appendVfsDirEntry(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(FileSystem.DirEntry),
    seen: *std.StringHashMapUnmanaged(void),
    child: []const u8,
    is_dir: bool,
) !void {
    const name = try gpa.dupe(u8, child);
    const seen_key = try gpa.dupe(u8, child);
    seen.put(gpa, seen_key, {}) catch |err| {
        gpa.free(name);
        gpa.free(seen_key);
        return err;
    };
    out.append(gpa, .{ .name = name, .is_dir = is_dir }) catch |err| {
        gpa.free(name);
        return err;
    };
}

fn immediateChildNameCase(parent: []const u8, candidate: []const u8, case_insensitive: bool) ?[]const u8 {
    if (case_insensitive) {
        if (std.ascii.eqlIgnoreCase(parent, candidate)) return null;
    } else if (std.mem.eql(u8, parent, candidate)) {
        return null;
    }
    const rest = if (parent.len == 0 or std.mem.eql(u8, parent, "/"))
        trimLeadingSlashes(candidate)
    else blk: {
        const matches = if (case_insensitive)
            std.ascii.startsWithIgnoreCase(candidate, parent)
        else
            std.mem.startsWith(u8, candidate, parent);
        if (!matches) return null;
        if (candidate.len <= parent.len or candidate[parent.len] != '/') return null;
        break :blk candidate[parent.len + 1 ..];
    };
    if (rest.len == 0) return null;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| return rest[0..slash];
    return rest;
}

fn trimLeadingSlashes(path: []const u8) []const u8 {
    var start: usize = 0;
    while (start < path.len and path[start] == '/') : (start += 1) {}
    return path[start..];
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "VirtualFs: removed source keeps its directory and can be recreated" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/project/dep.ts", "export const value = 1;");
    try T.expect(vfs.fs().fileExists("/project/dep.ts"));
    try T.expect(vfs.removeFile("/project/dep.ts"));
    try T.expect(!vfs.removeFile("/project/dep.ts"));
    try T.expect(!vfs.fs().fileExists("/project/dep.ts"));
    try T.expect(vfs.fs().directoryExists("/project"));
    try T.expectError(error.FileNotFound, vfs.fs().readFile(T.allocator, "/project/dep.ts"));
    try vfs.addFile("/project/dep.ts", "export const value = 2;");
    const source = try vfs.fs().readFile(T.allocator, "/project/dep.ts");
    defer T.allocator.free(source);
    try T.expectEqualStrings("export const value = 2;", source);
}

test "isRelative / isAbsolute" {
    try T.expect(isRelative("./foo"));
    try T.expect(isRelative("../foo"));
    try T.expect(isRelative("."));
    try T.expect(!isRelative("foo"));
    try T.expect(!isRelative("/foo"));
    try T.expect(isAbsolute("/foo"));
    try T.expect(isAbsolute("C:/foo"));
    try T.expect(!isAbsolute("foo"));
}

test "matchPattern: wildcard suffix" {
    try T.expectEqualStrings("foo", matchPattern("@app/*", "@app/foo").?);
    try T.expectEqualStrings("a/b", matchPattern("@app/*", "@app/a/b").?);
    try T.expectEqualStrings("foo", matchPattern("./*.ts", "./foo.ts").?);
    try T.expect(matchPattern("@app/*", "@other/foo") == null);
    try T.expect(matchPattern("./*.ts", "./foo.js") == null);
    try T.expectEqualStrings("", matchPattern("exact", "exact").?);
    try T.expect(matchPattern("exact", "exactish") == null);
}

test "expandTarget: replaces wildcard suffix" {
    const out = try expandTarget(T.allocator, "src/*", "foo/bar");
    defer T.allocator.free(out);
    try T.expectEqualStrings("src/foo/bar", out);
}

test "expandTarget: literal target" {
    const out = try expandTarget(T.allocator, "src/literal.ts", "ignored");
    defer T.allocator.free(out);
    try T.expectEqualStrings("src/literal.ts", out);
}

test "dirname" {
    try T.expectEqualStrings("/a/b", dirname("/a/b/c.ts"));
    try T.expectEqualStrings("", dirname("c.ts"));
    try T.expectEqualStrings("/a", dirname("/a/b"));
}

test "Resolver: relative .ts file" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/bar.ts", "import './foo';");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./foo", "/proj/src/bar.ts");
    try T.expectEqualStrings("/proj/src/foo.ts", res.path);
    try T.expectEqual(Resolution.Source.relative, res.source);
}

test "Resolver: watch retains higher-priority failed probes until cache invalidation" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", "import './dep';");
    try vfs.addFile("/proj/dep.js", "export const value = 1;");

    var resolver = Resolver.init(T.allocator, vfs.fs(), .{});
    defer resolver.deinit();
    resolver.watch_failed_lookup_capture = true;
    try T.expectEqualStrings("/proj/dep.js", (try resolver.resolve("./dep", "/proj/main.ts")).path);
    const initial = try resolver.watchFailedLookupPaths(T.allocator);
    defer T.allocator.free(initial);
    var watched_typescript = false;
    for (initial) |path| {
        if (std.mem.eql(u8, path, "/proj/dep.ts")) watched_typescript = true;
    }
    try T.expect(watched_typescript);

    resolver.invalidateCaches();
    const reset = try resolver.watchFailedLookupPaths(T.allocator);
    defer T.allocator.free(reset);
    try T.expectEqual(@as(usize, 0), reset.len);
    try vfs.addFile("/proj/dep.ts", "export const value: string = 'new';");
    try T.expectEqualStrings("/proj/dep.ts", (try resolver.resolve("./dep", "/proj/main.ts")).path);
}

test "Resolver: watch records package metadata against every importing source" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    const package_path = "/proj/node_modules/pkg/package.json";
    try vfs.addFile(package_path, "{\"types\":\"./index.d.ts\"}");
    try vfs.addFile("/proj/node_modules/pkg/index.d.ts", "export declare const value: number;");
    var resolver = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node10 });
    defer resolver.deinit();
    resolver.watch_failed_lookup_capture = true;

    try T.expectEqualStrings("/proj/node_modules/pkg/index.d.ts", (try resolver.resolve("pkg", "/proj/first.ts")).path);
    try T.expectEqualStrings("/proj/node_modules/pkg/index.d.ts", (try resolver.resolve("pkg", "/proj/first.ts")).path);
    try T.expectEqualStrings("/proj/node_modules/pkg/index.d.ts", (try resolver.resolve("pkg", "/proj/second.ts")).path);
    const importers = resolver.watchPackageJsonImporters(package_path) orelse return error.MissingPackageWatch;
    try T.expectEqual(@as(usize, 2), importers.count());
    try T.expect(importers.contains("/proj/first.ts"));
    try T.expect(importers.contains("/proj/second.ts"));
    const paths = try resolver.watchPackageJsonPaths(T.allocator);
    defer T.allocator.free(paths);
    var found_package = false;
    for (paths) |path| {
        if (std.mem.eql(u8, path, package_path)) found_package = true;
    }
    try T.expect(found_package);

    resolver.invalidateCaches();
    try T.expect(resolver.watchPackageJsonImporters(package_path) == null);
    const reset = try resolver.watchPackageJsonPaths(T.allocator);
    defer T.allocator.free(reset);
    try T.expectEqual(@as(usize, 0), reset.len);
}

test "Resolver: watch records containing package scope for each source, including cache hits" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json", "{\"type\":\"commonjs\"}");
    var resolver = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer resolver.deinit();
    resolver.watch_failed_lookup_capture = true;

    try T.expect(!resolver.containingPackageIsTypeModule("/proj/src/first.ts"));
    try T.expect(!resolver.containingPackageIsTypeModule("/proj/src/second.ts"));
    const importers = resolver.watchPackageJsonImporters("/proj/package.json") orelse return error.MissingPackageWatch;
    try T.expectEqual(@as(usize, 2), importers.count());
    try T.expect(importers.contains("/proj/src/first.ts"));
    try T.expect(importers.contains("/proj/src/second.ts"));
    // A newly created nearer package must also be observed.
    const nearer = resolver.watchPackageJsonImporters("/proj/src/package.json") orelse return error.MissingNearerPackageWatch;
    try T.expectEqual(@as(usize, 2), nearer.count());
}

test "Resolver: package imports map output paths back to project sources" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile(
        "/package.json",
        "{\"name\":\"pkg\",\"type\":\"module\",\"imports\":{\"#subpath\":\"./dist/subpath.js\"}}",
    );
    try vfs.addFile("/src/subpath.ts", "export const foo = 'foo';");
    try vfs.addFile("/src/index.ts", "import { foo } from '#subpath';");
    var resolver = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .nodenext,
        .module_kind = "nodenext",
        .out_dir = "dist",
        .root_dir = "src",
        .config_file_path = "/tsconfig.json",
    });
    defer resolver.deinit();
    const result = try resolver.resolve("#subpath", "/src/index.ts");
    try T.expectEqualStrings("/src/subpath.ts", result.path);
    try T.expect(result.package_json_map);
    try T.expect(resolver.containingPackageIsTypeModule("/src/index.ts"));
}

test "Resolver: --traceResolution emits TS6086/6089/6095/6096/6097 banners and file probes" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/bar.ts", "import './foo';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("./foo", "/proj/src/bar.ts");
    try T.expectEqualStrings("/proj/src/foo.ts", res.path);

    var saw_6086 = false;
    var saw_6089 = false;
    var saw_6095 = false;
    var saw_6097 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6086 => saw_6086 = true,
            6089 => saw_6089 = true,
            6095 => saw_6095 = true,
            6097 => saw_6097 = true,
            else => {},
        }
    }
    try T.expect(saw_6086);
    try T.expect(saw_6089);
    try T.expect(saw_6095);
    try T.expect(saw_6097);
}

test "Resolver: project-reference redirect trace emits TS6215" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/ref/index.ts", "export const x = 1;");
    try vfs.addFile("/repo/app.ts", "import './ref/index';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .project_reference_redirect_config = "/repo/ref/tsconfig.json",
    });
    defer r.deinit();
    r.trace = &sink;

    _ = try r.resolve("./ref/index", "/repo/app.ts");

    var found = false;
    for (sink.entries.items) |e| {
        if (e.code != 6215) continue;
        try T.expectEqualStrings("Using compiler options of project reference redirect '/repo/ref/tsconfig.json'.", e.text);
        found = true;
    }
    try T.expect(found);
}

test "Resolver: node_modules + package.json resolution traces TS6098/6125/6099/6101" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/package.json", "{\"main\":\"./lib.js\"}");
    try vfs.addFile("/proj/node_modules/dep/lib.js", "module.exports = {};");
    try vfs.addFile("/proj/src/app.ts", "import 'dep';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    _ = r.resolve("dep", "/proj/src/app.ts") catch {};
    var saw_6098 = false;
    var saw_6125 = false;
    var saw_6101 = false;
    var saw_6100 = false;
    var saw_6417 = false;
    var saw_6418 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6098 => saw_6098 = true,
            6125 => saw_6125 = true,
            6101 => saw_6101 = true,
            6100 => saw_6100 = true,
            6417 => saw_6417 = true,
            6418 => saw_6418 = true,
            else => {},
        }
    }
    try T.expect(saw_6098);
    try T.expect(saw_6125);
    try T.expect(saw_6101);
    try T.expect(saw_6100);
    try T.expect(saw_6417);
    try T.expect(saw_6418);
}

test "Resolver: invalid package.json path field traces TS6105" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/package.json", "{\"types\":123,\"main\":\"./lib.js\"}");
    try vfs.addFile("/proj/node_modules/dep/lib.js", "module.exports = {};");
    try vfs.addFile("/proj/src/app.ts", "import 'dep';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/node_modules/dep/lib.js", res.path);

    var saw_6105 = false;
    for (sink.entries.items) |e| {
        if (e.code == 6105) saw_6105 = true;
    }
    try T.expect(saw_6105);
}

test "Resolver: falsy package.json path field traces TS6220 and falls through" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/package.json", "{\"types\":false,\"main\":\"./lib.js\"}");
    try vfs.addFile("/proj/node_modules/dep/lib.js", "module.exports = {};");
    try vfs.addFile("/proj/src/app.ts", "import 'dep';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/node_modules/dep/lib.js", res.path);

    var saw_6220 = false;
    var saw_6105 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6220 => saw_6220 = true,
            6105 => saw_6105 = true,
            else => {},
        }
    }
    try T.expect(saw_6220);
    try T.expect(!saw_6105);
}

test "Resolver: package peerDependencies trace found and missing peers" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/package.json",
        \\{
        \\  "types": "./index.d.ts",
        \\  "peerDependencies": {
        \\    "missing": "^1.0.0",
        \\    "react": "^18.0.0"
        \\  }
        \\}
    );
    try vfs.addFile("/proj/node_modules/dep/index.d.ts", "");
    try vfs.addFile("/proj/node_modules/react/package.json", "{\"version\":\"18.2.0\"}");
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/dep/index.d.ts", res.path);

    var saw_field = false;
    var saw_found = false;
    var saw_missing = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6281 and std.mem.indexOf(u8, entry.text, "peerDependencies") != null) saw_field = true;
        if (entry.code == 6282 and std.mem.indexOf(u8, entry.text, "react") != null and std.mem.indexOf(u8, entry.text, "18.2.0") != null) saw_found = true;
        if (entry.code == 6283 and std.mem.indexOf(u8, entry.text, "missing") != null) saw_missing = true;
    }
    try T.expect(saw_field);
    try T.expect(saw_found);
    try T.expect(saw_missing);
}

test "Resolver: package peerDependencies trace realpath lookup TS6130" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "version": "1.0.0",
        \\  "types": "./index.d.ts",
        \\  "peerDependencies": { "react": "*" }
        \\}
    );
    try vfs.addFile("/proj/node_modules/dep/index.d.ts", "");
    try vfs.addRealPath("/proj/node_modules/dep", "/real/node_modules/dep");
    try vfs.addFile("/real/node_modules/react/package.json", "{\"version\":\"18.2.0\"}");
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/dep/index.d.ts", res.path);
    try T.expectEqualStrings("dep/index.d.ts@1.0.0+react@18.2.0", res.package_id.?);

    var saw_6130 = false;
    var saw_real_peer = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6130 and
            std.mem.indexOf(u8, entry.text, "/proj/node_modules/dep") != null and
            std.mem.indexOf(u8, entry.text, "/real/node_modules/dep") != null) saw_6130 = true;
        if (entry.code == 6282 and std.mem.indexOf(u8, entry.text, "react") != null) saw_real_peer = true;
    }
    try T.expect(saw_6130);
    try T.expect(saw_real_peer);
}

test "Resolver: linked package imports search the physical node_modules tree" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/store/a/index.d.ts", "import X from 'x';");
    try vfs.addRealPath("/node_modules/a/index.d.ts", "/store/a/index.d.ts");
    try vfs.addFile(
        "/store/a/node_modules/x/package.json",
        "{\"name\":\"x\",\"version\":\"1.0.0\",\"types\":\"index.d.ts\"}",
    );
    try vfs.addFile("/store/a/node_modules/x/index.d.ts", "export default class X {}");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node10 });
    defer r.deinit();
    const resolution = try r.resolve("x", "/node_modules/a/index.d.ts");
    try T.expectEqualStrings("/store/a/node_modules/x/index.d.ts", resolution.path);
}

test "Resolver: automatic typings cache traces TS6140 and replaces JS-only package" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/dep/index.js", "module.exports = {};");
    try vfs.addFile("/cache/node_modules/@types/dep/index.d.ts", "export declare const value: number;");
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .project_name = "/proj/tsconfig.json",
        .typings_location = "/cache",
    });
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/proj/src/main.ts");
    try T.expectEqualStrings("/cache/node_modules/@types/dep/index.d.ts", res.path);
    try T.expect(res.is_declaration);

    var saw_6089_js = false;
    var saw_6140 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6089 and std.mem.indexOf(u8, entry.text, "/proj/node_modules/dep/index.js") != null) saw_6089_js = true;
        if (entry.code == 6140 and
            std.mem.indexOf(u8, entry.text, "/proj/tsconfig.json") != null and
            std.mem.indexOf(u8, entry.text, "dep") != null and
            std.mem.indexOf(u8, entry.text, "/cache") != null) saw_6140 = true;
    }
    try T.expect(saw_6089_js);
    try T.expect(saw_6140);
}

test "Resolver: paths mapping traces TS6091/6092/6093" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/bar.ts", "import '@app/foo';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    const paths = [_]Config.PathEntry{.{ .pattern = "@app/*", .targets = &.{"./src/*"} }};
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .base_url = "/proj", .paths = &paths });
    defer r.deinit();
    r.trace = &sink;

    _ = r.resolve("@app/foo", "/proj/src/bar.ts") catch {};
    var saw_6091 = false;
    var saw_6092 = false;
    var saw_6093 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6091 => saw_6091 = true,
            6092 => saw_6092 = true,
            6093 => saw_6093 = true,
            else => {},
        }
    }
    try T.expect(saw_6091);
    try T.expect(saw_6092);
    try T.expect(saw_6093);
}

test "Resolver: cached importer and specifier keys own caller bytes" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/foo.ts", "");
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    var importer = "/proj/app.ts".*;
    var specifier = "./foo".*;
    const result = try r.resolve(&specifier, &importer);
    @memset(&importer, '?');
    @memset(&specifier, '?');
    try T.expectEqualStrings(result.path, (try r.resolve("./foo", "/proj/app.ts")).path);
    try T.expect(r.cache.contains("/proj/app.ts\x00i./foo"));
}

test "Resolver: watch revision invalidates positive and negative filesystem resolutions" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/project/dep.js", "export const value = 1;");
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();

    try T.expectEqualStrings("/project/dep.js", (try r.resolve("./dep", "/project/main.ts")).path);
    try T.expectError(error.NotFound, r.resolve("./later", "/project/main.ts"));
    try vfs.addFile("/project/dep.ts", "export const value: string = 'new';");
    try vfs.addFile("/project/later.ts", "export const later = 1;");

    // Both a positive resolution and a missing-file probe are stale within
    // this revision. An invalidate starts a new filesystem observation.
    try T.expectEqualStrings("/project/dep.js", (try r.resolve("./dep", "/project/main.ts")).path);
    try T.expectError(error.NotFound, r.resolve("./later", "/project/main.ts"));
    r.invalidateCaches();
    try T.expectEqualStrings("/project/dep.ts", (try r.resolve("./dep", "/project/main.ts")).path);
    try T.expectEqualStrings("/project/later.ts", (try r.resolve("./later", "/project/main.ts")).path);
}

test "Resolver: cached hits preserve importer conditions and repeated ambiguity" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json", "{\"exports\":{\"import\":\"./esm.js\",\"require\":\"./cjs.js\"}}");
    try vfs.addFile("/node_modules/pkg/esm.js", "");
    try vfs.addFile("/node_modules/pkg/cjs.js", "");
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler, .module_kind = "esnext" });
    defer r.deinit();
    for (0..3) |_| {
        try T.expectEqualStrings("/node_modules/pkg/esm.js", (try r.resolve("pkg", "/app.mts")).path);
        try T.expectEqualStrings("/node_modules/pkg/cjs.js", (try r.resolve("pkg", "/app.cts")).path);
        try T.expectEqualStrings("/node_modules/pkg/esm.js", (try r.resolve("pkg", "/app.ts")).path);
    }
    try vfs.addFile("/package.json", "{\"name\":\"self\",\"exports\":\"./index.js\"}");
    try vfs.addFile("/index.js", "");
    var ambiguous = Resolver.init(T.allocator, vfs.fs(), .{ .out_dir = "out" });
    defer ambiguous.deinit();
    for (0..3) |_| {
        try T.expectError(error.NotFound, ambiguous.resolve("self", "/index.js"));
        try T.expect(ambiguous.ambiguous_root != null);
        try T.expectEqualStrings(".", ambiguous.ambiguous_root.?.entry);
        try T.expect(!ambiguous.cache.contains("/index.js\x00iself"));
        try T.expect(!ambiguous.cache.contains("/index.js\x00rself"));
    }
}

test "Resolver: resolution cache dedupes repeated resolves (one trace set, not N)" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/bar.ts", "import './foo';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    // Resolve the same (dir, specifier) 5 times — the checker does this
    // many times during type-checking. Only the first should walk the FS
    // and trace; the rest hit the memo.
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const res = try r.resolve("./foo", "/proj/src/bar.ts");
        try T.expectEqualStrings("/proj/src/foo.ts", res.path);
    }
    var count_6086: usize = 0;
    for (sink.entries.items) |e| {
        if (e.code == 6086) count_6086 += 1;
    }
    try T.expectEqual(@as(usize, 1), count_6086);
}

test "Resolver: traceResolution reports cached file existence lookups" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/dep.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/app.ts", "import './dep';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const dep = try r.resolve("./dep", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/src/dep.ts", dep.path);
    const dep_explicit = try r.resolve("./dep.ts", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/src/dep.ts", dep_explicit.path);

    _ = r.resolve("./missing", "/proj/src/app.ts") catch {};
    _ = r.resolve("./missing.ts", "/proj/src/app.ts") catch {};

    var saw_6239 = false;
    var saw_6240 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6239 => saw_6239 = true,
            6240 => saw_6240 = true,
            else => {},
        }
    }
    try T.expect(saw_6239);
    try T.expect(saw_6240);
}

test "Resolver: resolution-kind banner TS6088 (default) / TS6087 (explicit), once" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/bar.ts", "import './foo';");

    {
        var sink = TraceSink.init(T.allocator);
        defer sink.deinit();
        var r = Resolver.init(T.allocator, vfs.fs(), .{});
        defer r.deinit();
        r.trace = &sink;
        _ = try r.resolve("./foo", "/proj/src/bar.ts");
        _ = try r.resolve("./foo", "/proj/src/bar.ts");
        var count_6088: usize = 0;
        for (sink.entries.items) |e| {
            if (e.code == 6088) count_6088 += 1;
        }
        try T.expectEqual(@as(usize, 1), count_6088); // once, not per-resolve
    }
    {
        var sink = TraceSink.init(T.allocator);
        defer sink.deinit();
        var r = Resolver.init(T.allocator, vfs.fs(), .{ .explicit_strategy = true });
        defer r.deinit();
        r.trace = &sink;
        _ = try r.resolve("./foo", "/proj/src/bar.ts");
        var saw_6087 = false;
        for (sink.entries.items) |e| {
            if (e.code == 6087) saw_6087 = true;
        }
        try T.expect(saw_6087);
    }
}

test "Resolver: not-found resolution traces TS6090" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/bar.ts", "import './missing';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("./missing", "/proj/src/bar.ts"));
    var saw_6090 = false;
    for (sink.entries.items) |e| {
        if (e.code == 6090) saw_6090 = true;
    }
    try T.expect(saw_6090);
}

test "Resolver: rootDirs resolves relative module through sibling virtual root and traces" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/views/view.ts", "import './template';");
    try vfs.addFile("/proj/generated/views/template.ts", "export const template = 1;");
    try vfs.addFile("/proj/tsconfig.json", "{\"compilerOptions\":{\"rootDirs\":[\"./src\",\"./generated\"]}}");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    const roots = [_][]const u8{ "./src", "./generated" };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .root_dirs = &roots,
        .config_file_path = "/proj/tsconfig.json",
    });
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("./template", "/proj/src/views/view.ts");
    try T.expectEqualStrings("/proj/generated/views/template.ts", res.path);
    try T.expectEqual(Resolution.Source.root_dirs, res.source);

    var saw_6104 = false;
    var saw_6107 = false;
    var saw_6108 = false;
    var saw_6109 = false;
    var saw_6110 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6104 => saw_6104 = true,
            6107 => saw_6107 = true,
            6108 => saw_6108 = true,
            6109 => saw_6109 = true,
            6110 => saw_6110 = true,
            else => {},
        }
    }
    try T.expect(saw_6104);
    try T.expect(saw_6107);
    try T.expect(saw_6108);
    try T.expect(saw_6109);
    try T.expect(saw_6110);
}

test "Resolver: failed rootDirs lookup traces TS6111" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/views/view.ts", "import './missing';");
    try vfs.addFile("/proj/tsconfig.json", "{\"compilerOptions\":{\"rootDirs\":[\"./src\",\"./generated\"]}}");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    const roots = [_][]const u8{ "./src", "./generated" };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .root_dirs = &roots,
        .config_file_path = "/proj/tsconfig.json",
    });
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("./missing", "/proj/src/views/view.ts"));
    var saw_6111 = false;
    for (sink.entries.items) |e| {
        if (e.code == 6111) saw_6111 = true;
    }
    try T.expect(saw_6111);
}

test "Resolver: trace skips absolute URI-looking specifiers with TS6164" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/main.ts", "import 'https://example.com/mod.js';");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("https://example.com/mod.js", "/proj/src/main.ts"));
    var saw_6164 = false;
    var saw_6098 = false;
    for (sink.entries.items) |e| {
        switch (e.code) {
            6164 => saw_6164 = true,
            6098 => saw_6098 = true,
            else => {},
        }
    }
    try T.expect(saw_6164);
    try T.expect(!saw_6098);
}

test "Resolver: no trace sink means no tracing overhead (entries stay empty)" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    // No sink attached: resolve still works, tracing is a no-op.
    const res = try r.resolve("./foo", "/proj/src/foo.ts");
    try T.expectEqualStrings("/proj/src/foo.ts", res.path);
}

test "Resolver: relative directory falls through to index.ts" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/utils/index.ts", "export {};");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./utils", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/src/utils/index.ts", res.path);
    try T.expectEqual(Resolution.Source.index_file, res.source);
}

test "Resolver: bare dot specifier resolves to sibling index" {
    // `import x from "."` from `/proj/a/b.ts` must resolve to
    // `/proj/a/index.ts`. Mirrors tsc on `importFromDot.ts`.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/a/index.ts", "export const indexInA = 0;");
    try vfs.addFile("/proj/a/b.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve(".", "/proj/a/b.ts");
    try T.expectEqualStrings("/proj/a/index.ts", res.path);
    try T.expectEqual(Resolution.Source.index_file, res.source);
}

test "Resolver: parent directory specifiers normalize to one canonical path" {
    // @redis/client's `dist/lib/commands/*.d.ts` use `import("../..")` for
    // the package index while `dist/index.d.ts` imports `./lib/...`. Each
    // result must be the canonical path; a partially normalized
    // `dist/lib/../index.d.ts` made every lap through that module cycle a
    // new file identity (`lib/../lib/../lib/...`) and grew without bound.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/pkg/dist/index.d.ts", "export * from './lib/commands';");
    try vfs.addFile("/pkg/dist/lib/commands/index.d.ts", "");
    try vfs.addFile("/pkg/dist/lib/commands/GET.d.ts", "");
    try vfs.addFile("/pkg/dist.d.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    // A final `..` names a directory: `/pkg/dist/` (its index), never the
    // sibling file `/pkg/dist.d.ts`.
    const up = try r.resolve("../..", "/pkg/dist/lib/commands/GET.d.ts");
    try T.expectEqualStrings("/pkg/dist/index.d.ts", up.path);
    const down = try r.resolve("./lib/commands", up.path);
    try T.expectEqualStrings("/pkg/dist/lib/commands/index.d.ts", down.path);
    const mid = try r.resolve("./../commands/./GET", "/pkg/dist/lib/commands/index.d.ts");
    try T.expectEqualStrings("/pkg/dist/lib/commands/GET.d.ts", mid.path);
    const sibling = try r.resolve("../dist", "/pkg/dist/index.d.ts");
    try T.expectEqualStrings("/pkg/dist.d.ts", sibling.path);
}

test "Resolver: normalizePath matches tsc NormalizePath" {
    const cases = [_][2][]const u8{
        .{ "/a/b/../c", "/a/c" },
        .{ "/a/b/../../..", "/" },
        .{ "/a/./b//c/", "/a/b/c/" },
        .{ "/a/lib/../lib/../lib/x.d.ts", "/a/lib/x.d.ts" },
        .{ "a/../../b", "../b" },
        .{ "./a", "a" },
        .{ "C:/x/../y", "C:/y" },
    };
    for (cases) |case| {
        const got = try normalizePath(T.allocator, case[0]);
        defer T.allocator.free(got);
        try T.expectEqualStrings(case[1], got);
    }
    try T.expect(endsWithDotComponent("../.."));
    try T.expect(endsWithDotComponent("."));
    try T.expect(!endsWithDotComponent("../a"));
    try T.expect(!endsWithDotComponent("./.x"));
}

test "Resolver: paths mapping with wildcard" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/lib/foo.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    const paths = [_]Config.PathEntry{
        .{ .pattern = "@/*", .targets = &.{"src/*"} },
    };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .base_url = "/proj",
        .paths = &paths,
    });
    defer r.deinit();
    const res = try r.resolve("@/lib/foo", "/proj/main.ts");
    try T.expectEqualStrings("/proj/src/lib/foo.ts", res.path);
    try T.expectEqual(Resolution.Source.paths_mapping, res.source);
}

test "Resolver: REPRO paths mapping with extension-like name resolves to directory index" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    // Mirrors pathMappingBasedModuleResolution_withExtensionInName.ts:
    // baseUrl "." (root "/"), paths { "*": ["foo/*"] }, and the module
    // specifier "zone.js" / "zone.tsx" is a DIRECTORY name whose `.js`/
    // `.tsx` suffix is part of the package name, not a file extension.
    try vfs.addFile("/foo/zone.js/index.d.ts", "export const x: number;");
    try vfs.addFile("/foo/zone.tsx/index.d.ts", "export const y: number;");
    try vfs.addFile("/a.ts", "");

    const paths = [_]Config.PathEntry{
        .{ .pattern = "*", .targets = &.{"foo/*"} },
    };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .base_url = "/",
        .paths = &paths,
    });
    defer r.deinit();
    const res_js = try r.resolve("zone.js", "/a.ts");
    try T.expectEqualStrings("/foo/zone.js/index.d.ts", res_js.path);
    const res_tsx = try r.resolve("zone.tsx", "/a.ts");
    try T.expectEqualStrings("/foo/zone.tsx/index.d.ts", res_tsx.path);
}

test "Resolver: node_modules walk" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/lodash/package.json",
        \\{"main": "./lodash.js"}
    );
    try vfs.addFile("/proj/node_modules/lodash/lodash.js", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("lodash", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/lodash/lodash.js", res.path);
    try T.expectEqual(Resolution.Source.node_modules, res.source);
}

test "Resolver: ancestor node_modules direct declaration file" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/a/b/node_modules/foo.d.ts", "export declare let x: number");
    try vfs.addFile("/a/b/c/lib.ts", "");
    try vfs.addFile("/a/b/c/d/e/app.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler });
    defer r.deinit();
    const lib_res = try r.resolve("foo", "/a/b/c/lib.ts");
    try T.expectEqualStrings("/a/b/node_modules/foo.d.ts", lib_res.path);
    try T.expect(lib_res.is_declaration);

    const app_res = try r.resolve("foo", "/a/b/c/d/e/app.ts");
    try T.expectEqualStrings("/a/b/node_modules/foo.d.ts", app_res.path);
    try T.expect(app_res.is_declaration);
}

test "Resolver: custom typeRoots resolve scoped packages literally" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/a/types/@scoped/typescache/index.d.ts", "export const typesCache: number;");
    try vfs.addFile("/a/types/mangled__typescache/index.d.ts", "export const mangledTypes: number;");
    try vfs.addFile("/a/node_modules/@types/@scoped/attypescache/index.d.ts", "export const atTypesCache: number;");
    try vfs.addFile("/a/node_modules/@types/mangled__attypescache/index.d.ts", "export const mangledAtTypesCache: number;");
    try vfs.addFile("/a.ts", "import { typesCache } from '@scoped/typescache';");

    const roots = [_][]const u8{ "/a/types", "/a/node_modules/@types" };
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .type_roots = &roots });
    defer r.deinit();

    const scoped = try r.resolve("@scoped/typescache", "/a.ts");
    try T.expectEqualStrings("/a/types/@scoped/typescache/index.d.ts", scoped.path);
    try T.expectEqual(Resolution.Source.type_roots, scoped.source);
    try T.expectError(error.NotFound, r.resolve("@mangled/typescache", "/a.ts"));
    try T.expectError(error.NotFound, r.resolve("@scoped/attypescache", "/a.ts"));

    const at_types = try r.resolve("@mangled/attypescache", "/a.ts");
    try T.expectEqualStrings("/a/node_modules/@types/mangled__attypescache/index.d.ts", at_types.path);
    try T.expectEqual(Resolution.Source.type_roots, at_types.source);
}

test "Resolver: type reference directives trace custom typeRoots primary lookup" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/types/node/index.d.ts", "declare const process: unknown;");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    const roots = [_][]const u8{"/proj/types"};
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .root_dir = "/proj", .type_roots = &roots });
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolveTypeReferenceDirective("node", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/types/node/index.d.ts", res.path);
    try T.expectError(error.NotFound, r.resolveTypeReferenceDirective("missing", "/proj/__inferred type names__.ts"));

    var saw_6116 = false;
    var saw_6119 = false;
    var saw_6120 = false;
    var saw_6121 = false;
    var saw_6265 = false;
    for (sink.entries.items) |entry| {
        switch (entry.code) {
            6116 => saw_6116 = true,
            6119 => saw_6119 = true,
            6120 => saw_6120 = true,
            6121 => saw_6121 = true,
            6265 => saw_6265 = true,
            else => {},
        }
    }
    try T.expect(saw_6116);
    try T.expect(saw_6119);
    try T.expect(saw_6120);
    try T.expect(saw_6121);
    try T.expect(saw_6265);
}

test "Resolver: explicit type references fall back from custom typeRoots to node_modules" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/src/root.ts", "/// <reference types=\"foo\" />");
    try vfs.addFile("/node_modules/foo/index.d.ts", "declare const foo: unknown;");

    const roots = [_][]const u8{"/src"};
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .type_roots = &roots });
    defer r.deinit();

    const explicit = try r.resolveTypeReferenceDirective("foo", "/src/root.ts");
    try T.expectEqualStrings("/node_modules/foo/index.d.ts", explicit.path);
    try T.expectError(error.NotFound, r.resolveTypeReferenceDirective("foo", "/src/__inferred type names__.ts"));
}

test "Resolver: inferred type names honor a configured missing typeRoots directory" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/index.d.ts", "declare const foo: unknown;");

    const roots = [_][]const u8{"/missing-types"};
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .type_roots = &roots });
    defer r.deinit();

    try T.expectError(error.NotFound, r.resolveTypeReferenceDirective("foo", "/src/__inferred type names__.ts"));
    const explicit = try r.resolveTypeReferenceDirective("foo", "/src/root.ts");
    try T.expectEqualStrings("/node_modules/foo/index.d.ts", explicit.path);
}

test "Resolver: wildcard type names expand visible packages in place" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/project/node_modules/@types/zeta/index.d.ts", "");
    try vfs.addFile("/project/node_modules/@types/jquery/index.d.ts", "");
    try vfs.addFile("/project/node_modules/@types/not-needed/package.json", "{\"typings\":null}");
    try vfs.addFile("/project/src/app.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const configured = [_][]const u8{ "literal", "*", "jquery" };
    const expanded = try r.expandTypeDirectiveNames(T.allocator, &configured, "/project/src");
    defer {
        freeOwnedStringItems(T.allocator, expanded);
        T.allocator.free(expanded);
    }

    try T.expectEqual(@as(usize, 3), expanded.len);
    try T.expectEqualStrings("literal", expanded[0]);
    try T.expectEqualStrings("jquery", expanded[1]);
    try T.expectEqualStrings("zeta", expanded[2]);
}

test "Resolver: type reference directives trace @types package IDs and missing root" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/@types/node/package.json",
        \\{ "name": "@types/node", "version": "1.0.0", "types": "index.d.ts" }
    );
    try vfs.addFile("/proj/node_modules/@types/node/index.d.ts", "declare const process: unknown;");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolveTypeReferenceDirective("node", "/proj/src/app.ts");
    try T.expectEqualStrings("/proj/node_modules/@types/node/index.d.ts", res.path);
    try T.expectEqualStrings("@types/node/index.d.ts@1.0.0", res.package_id.?);
    try T.expectError(error.NotFound, r.resolveTypeReferenceDirective("missing", ""));

    var saw_6122 = false;
    var saw_6219 = false;
    var saw_6242 = false;
    for (sink.entries.items) |entry| {
        switch (entry.code) {
            6122 => saw_6122 = true,
            6219 => saw_6219 = true,
            6242 => saw_6242 = true,
            else => {},
        }
    }
    try T.expect(saw_6122);
    try T.expect(saw_6219);
    try T.expect(saw_6242);
}

test "Resolver: prefers types over main" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/node_modules/foo/package.json",
        \\{"main": "./index.js", "types": "./index.d.ts"}
    );
    try vfs.addFile("/proj/node_modules/foo/index.js", "");
    try vfs.addFile("/proj/node_modules/foo/index.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/foo/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: not-found error" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("./nonexistent", "/proj/main.ts"));
    try T.expectError(error.NotFound, r.resolve("nonexistent-package", "/proj/main.ts"));
}

test "Resolver: explicit extension match" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/foo.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./foo.ts", "/proj/main.ts");
    try T.expectEqualStrings("/proj/foo.ts", res.path);
}

test "Resolver: explicit declaration extension can resolve source implementation" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/foo.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./foo.d.ts", "/proj/main.ts");
    try T.expectEqualStrings("/proj/foo.ts", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: relative emitted js specifier maps to ts source input" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/thing.ts", "");
    try vfs.addFile("/proj/index.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .nodenext });
    defer r.deinit();
    r.trace = &sink;
    const res = try r.resolve("./src/thing.js", "/proj/index.ts");
    try T.expectEqualStrings("/proj/src/thing.ts", res.path);

    var saw_6132 = false;
    for (sink.entries.items) |e| {
        if (e.code == 6132) saw_6132 = true;
    }
    try T.expect(saw_6132);
}

test "Resolver: tsx extension" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/Comp.tsx", "");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./Comp", "/proj/main.ts");
    try T.expectEqualStrings("/proj/Comp.tsx", res.path);
}

test "Resolver: walks up to find node_modules" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/workspace/node_modules/lib/index.js", "");
    try vfs.addFile("/workspace/proj-a/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("lib", "/workspace/proj-a/src/main.ts");
    try T.expectEqualStrings("/workspace/node_modules/lib/index.js", res.path);
}

test "Resolver: tsconfig baseUrl + paths alias resolves @/foo to <baseUrl>/foo.ts" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    // Mirrors tsconfig: { "baseUrl": "./src", "paths": { "@/*": ["./*"] } }
    // where `./src` has been resolved to an absolute path by the loader.
    const paths = [_]Config.PathEntry{
        .{ .pattern = "@/*", .targets = &.{"./*"} },
    };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .base_url = "/proj/src",
        .paths = &paths,
    });
    defer r.deinit();
    const res = try r.resolve("@/foo", "/proj/main.ts");
    try T.expectEqualStrings("/proj/src/foo.ts", res.path);
    try T.expectEqual(Resolution.Source.paths_mapping, res.source);
}

test "Resolver: alias-shaped specifier is unresolved without paths config" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/utils.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("@/utils", "/proj/main.ts"));
}

test "Resolver: tsconfig paths resolves @/utils to directory index" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/utils/index.ts", "");
    try vfs.addFile("/proj/main.ts", "");

    const paths = [_]Config.PathEntry{
        .{ .pattern = "@/*", .targets = &.{"./*"} },
    };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .base_url = "/proj/src",
        .paths = &paths,
    });
    defer r.deinit();
    const res = try r.resolve("@/utils", "/proj/main.ts");
    try T.expectEqualStrings("/proj/src/utils/index.ts", res.path);
    try T.expectEqual(Resolution.Source.paths_mapping, res.source);
}

test "Resolver: pathEntriesFromParallel converts tsconfig parallel arrays" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const patterns = [_][]const u8{ "@app/*", "@lib/*" };
    const subs0 = [_][]const u8{"src/app/*"};
    const subs1 = [_][]const u8{ "src/lib/*", "vendor/lib/*" };
    const subs = [_][]const []const u8{ &subs0, &subs1 };
    const entries = try Config.pathEntriesFromParallel(arena.allocator(), &patterns, &subs);
    try T.expectEqual(@as(usize, 2), entries.len);
    try T.expectEqualStrings("@app/*", entries[0].pattern);
    try T.expectEqualStrings("src/app/*", entries[0].targets[0]);
    try T.expectEqualStrings("@lib/*", entries[1].pattern);
    try T.expectEqual(@as(usize, 2), entries[1].targets.len);
    try T.expectEqualStrings("vendor/lib/*", entries[1].targets[1]);
}

test "Resolver: .d.ts marked as declaration" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/types.d.ts", "declare const foo: string;");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./types", "/proj/main.ts");
    try T.expectEqualStrings("/proj/types.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: arbitrary extension declaration companion resolves" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/dir/native.d.node.ts", "export function doNativeThing(): unknown;");
    try vfs.addFile("/proj/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./dir/native.node", "/proj/main.ts");
    try T.expectEqualStrings("/proj/dir/native.d.node.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: Home source and declaration extensions resolve" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/main.ts", "");
    try vfs.addFile("/proj/lib.hm", "export const x = 1;");
    try vfs.addFile("/proj/types.d.home", "export type T = string;");
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const lib = try r.resolve("./lib", "/proj/main.ts");
    try T.expectEqualStrings("/proj/lib.hm", lib.path);
    try T.expect(!lib.is_declaration);
    const types_home = try r.resolve("./types", "/proj/main.ts");
    try T.expectEqualStrings("/proj/types.d.home", types_home.path);
    try T.expect(types_home.is_declaration);
}

// =============================================================================
// Conformance-shape regression tests
//
// Each block mirrors a §6.A `.errors.txt` baseline fixture from the upstream
// `tests/cases/conformance/moduleResolution/` corpus. The conformance harness
// itself runs the checker over a single concatenated source string; these
// resolver-level tests exercise the underlying resolution decision the
// checker would consult once `ts_program.Program` is wired in as the
// fixture driver. Keeping them here ensures the resolver doesn't silently
// regress on the patterns these fixtures encode (subpath redirects, nested
// package.json indirection, `exports` walks with conditional fallbacks,
// `typesVersions` pattern maps).
// =============================================================================

test "Resolver: packageNameSplit unscoped" {
    const r1 = packageNameSplit("foo");
    try T.expectEqualStrings("foo", r1.name);
    try T.expectEqualStrings("", r1.subpath);
    const r2 = packageNameSplit("foo/bar/baz");
    try T.expectEqualStrings("foo", r2.name);
    try T.expectEqualStrings("bar/baz", r2.subpath);
}

test "Resolver: packageNameSplit scoped" {
    const r1 = packageNameSplit("@scope/foo");
    try T.expectEqualStrings("@scope/foo", r1.name);
    try T.expectEqualStrings("", r1.subpath);
    const r2 = packageNameSplit("@scope/foo/bar");
    try T.expectEqualStrings("@scope/foo", r2.name);
    try T.expectEqualStrings("bar", r2.subpath);
}

test "Resolver: packageJsonMain — `main` field with no extension probes for .js" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "main": "oof" }
    );
    try vfs.addFile("/node_modules/foo/oof.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/oof.js", res.path);
}

test "Resolver: moduleSuffixes selects package index and subpath declarations" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/index.ts", "");
    try vfs.addFile("/node_modules/some-library/index.ios.d.ts", "export declare const ios: true;");
    try vfs.addFile("/node_modules/some-library/index.d.ts", "export declare const base: true;");
    try vfs.addFile("/node_modules/some-library/foo.ios.d.ts", "export declare const iosfoo: true;");
    try vfs.addFile("/node_modules/some-library/foo.d.ts", "export declare const basefoo: true;");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node10,
        .module_suffixes = &.{".ios"},
    });
    defer r.deinit();

    const root = try r.resolve("some-library", "/index.ts");
    try T.expectEqualStrings("/node_modules/some-library/index.ios.d.ts", root.path);
    const subpath = try r.resolve("some-library/foo", "/index.ts");
    try T.expectEqualStrings("/node_modules/some-library/foo.ios.d.ts", subpath.path);
}

test "Resolver: moduleSuffixes honors order and explicit blank fallback" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/index.ts", "");
    try vfs.addFile("/foo.native.ts", "");
    try vfs.addFile("/foo.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node10,
        .module_suffixes = &.{ ".ios", ".native", "" },
    });
    defer r.deinit();
    const native = try r.resolve("./foo", "/index.ts");
    try T.expectEqualStrings("/foo.native.ts", native.path);

    var fallback = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node10,
        .module_suffixes = &.{ ".ios", "" },
    });
    defer fallback.deinit();
    const base = try fallback.resolve("./foo", "/index.ts");
    try T.expectEqualStrings("/foo.ts", base.path);
}

test "Resolver: moduleSuffixes without a blank entry suppresses unsuffixed files" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/index.ts", "");
    try vfs.addFile("/foo.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node10,
        .module_suffixes = &.{".ios"},
    });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("./foo", "/index.ts"));
}

test "Resolver: moduleSuffixes applies to explicit JavaScript and JSON imports" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/index.ts", "");
    try vfs.addFile("/foo.ios.js", "");
    try vfs.addFile("/foo.js", "");
    try vfs.addFile("/data.ios.json", "{}");
    try vfs.addFile("/data.json", "{}");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node10,
        .resolve_json = true,
        .module_suffixes = &.{".ios"},
    });
    defer r.deinit();
    const js = try r.resolve("./foo.js", "/index.ts");
    try T.expectEqualStrings("/foo.ios.js", js.path);
    const json = try r.resolve("./data.json", "/index.ts");
    try T.expectEqualStrings("/data.ios.json", json.path);
}

test "Resolver: packageJsonMain — main pointing to a directory falls through to its index" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/baz/package.json",
        \\{ "main": "zab" }
    );
    try vfs.addFile("/node_modules/baz/zab/index.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("baz", "/a.ts");
    // Direct file probe of `main: "zab"` finds nothing, so the package
    // index path falls through to `zab/index.{ext}`. Upstream tsc treats
    // this as an unresolved bare specifier (TS2307) — modeling the
    // negative case here ensures we don't accidentally start matching.
    // For now we resolve to the index file (matches Node's resolver).
    try T.expectEqualStrings("/node_modules/baz/zab/index.js", res.path);
}

test "Resolver: packageJsonMain_isNonRecursive — nested package.json under `main` is ignored" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    // Nested package.json indirection: foo/main → foo/oof, oof has its
    // own package.json pointing at ofo.js. tsc's behavior for the
    // legacy `main` field is to NOT recurse — the parent's `main`
    // selects exactly one entry. With no `oof.js` and no `oof/index.X`,
    // the resolution must fail, even though Node's CommonJS resolver
    // (which DOES chain nested `package.json` files) would find
    // `oof/ofo.js`. Mirrors `packageJsonMain_isNonRecursive.ts`.
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "main": "oof" }
    );
    try vfs.addFile("/node_modules/foo/oof/package.json",
        \\{ "main": "ofo" }
    );
    try vfs.addFile("/node_modules/foo/oof/ofo.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("foo", "/a.ts"));
}

test "Resolver: classic bare module probes sibling virtual file" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/main.ts", "import \"d\";");
    try vfs.addFile("/d.ts", "export {};");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .classic });
    defer r.deinit();
    const res = try r.resolve("d", "/main.ts");
    try T.expectEqualStrings("/d.ts", res.path);
}

test "Resolver: package exports — root '.' resolves via conditional chain" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./dist/index.mjs",
        \\      "require": "./dist/index.js",
        \\      "types": "./dist/index.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.d.ts", "export {};");
    try vfs.addFile("/node_modules/dep/dist/index.mjs", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    // `types` is always tried first → resolves to the .d.ts.
    const res = try r.resolve("dep", "/a.ts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: TS2209 ambiguous project root for self-name exports under outDir" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{ "name": "package", "type": "module", "exports": "./index.js" }
    );
    try vfs.addFile("/index.js", "export {};");
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .out_dir = "out" });
    defer r.deinit();
    // With outDir set but no rootDir and no config file, the self-name
    // exports entry can't be reverse-mapped to a source root → unresolved
    // with the ambiguity recorded (tsc's TS2209).
    try T.expectError(error.NotFound, r.resolve("package", "/index.js"));
    try T.expect(r.ambiguous_root != null);
    try T.expectEqualStrings(".", r.ambiguous_root.?.entry);
    try T.expectEqualStrings("/package.json", r.ambiguous_root.?.file);
    try T.expect(!r.ambiguous_root.?.is_imports);
}

test "Resolver: no TS2209 when rootDir disambiguates" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{ "name": "package", "type": "module", "exports": "./index.js" }
    );
    try vfs.addFile("/index.js", "export {};");
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .out_dir = "out", .root_dir = "." });
    defer r.deinit();
    // rootDir present → no ambiguity; the export resolves normally.
    _ = r.resolve("package", "/index.js") catch {};
    try T.expect(r.ambiguous_root == null);
}

test "Resolver: no TS2209 without outDir/declarationDir" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{ "name": "package", "type": "module", "exports": "./index.js" }
    );
    try vfs.addFile("/index.js", "export {};");
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    // No outDir → the export resolves directly, no ambiguity.
    _ = r.resolve("package", "/index.js") catch {};
    try T.expect(r.ambiguous_root == null);
}

test "Resolver: conditional exports trace matching fallback path" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "exports": {
        \\    ".": {
        \\      "import": {
        \\        "browser": "./browser.d.ts"
        \\      },
        \\      "default": "./fallback.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/fallback.d.ts", "export {};");
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    r.trace = &sink;
    const res = try r.resolve("dep", "/a.ts");
    try T.expectEqualStrings("/node_modules/dep/fallback.d.ts", res.path);

    var saw_mode = false;
    var saw_matched_import = false;
    var saw_target = false;
    var saw_nonmatching = false;
    var saw_enter = false;
    var saw_resolved_default = false;
    var saw_failed_import = false;
    var saw_exit = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6402 and std.mem.indexOf(u8, entry.text, "ESM") != null and std.mem.indexOf(u8, entry.text, "'import'") != null) saw_mode = true;
        if (entry.code == 6403 and std.mem.indexOf(u8, entry.text, "exports") != null and std.mem.indexOf(u8, entry.text, "import") != null) saw_matched_import = true;
        if (entry.code == 6404 and std.mem.indexOf(u8, entry.text, "exports") != null and std.mem.indexOf(u8, entry.text, "./fallback.d.ts") != null) saw_target = true;
        if (entry.code == 6405 and std.mem.indexOf(u8, entry.text, "browser") != null) saw_nonmatching = true;
        if (entry.code == 6413) saw_enter = true;
        if (entry.code == 6414 and std.mem.indexOf(u8, entry.text, "default") != null) saw_resolved_default = true;
        if (entry.code == 6415 and std.mem.indexOf(u8, entry.text, "import") != null) saw_failed_import = true;
        if (entry.code == 6416) saw_exit = true;
    }
    try T.expect(saw_mode);
    try T.expect(saw_matched_import);
    try T.expect(saw_target);
    try T.expect(saw_nonmatching);
    try T.expect(saw_enter);
    try T.expect(saw_resolved_default);
    try T.expect(saw_failed_import);
    try T.expect(saw_exit);
}

test "Resolver: conditional exports invalid target traces TS6275 before fallback" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "exports": {
        \\    ".": {
        \\      "import": 123,
        \\      "default": "./fallback.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/fallback.d.ts", "export {};");
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("dep", "/a.ts");
    try T.expectEqualStrings("/node_modules/dep/fallback.d.ts", res.path);

    var saw_6275 = false;
    var saw_failed_import = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6275 and
            std.mem.indexOf(u8, entry.text, "/node_modules/dep") != null and
            std.mem.indexOf(u8, entry.text, "'.'") != null) saw_6275 = true;
        if (entry.code == 6415 and std.mem.indexOf(u8, entry.text, "import") != null) saw_failed_import = true;
    }
    try T.expect(saw_6275);
    try T.expect(saw_failed_import);
}

test "Resolver: package exports — `null` value short-circuits with no fallthrough" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "exports": {
        \\    ".": {
        \\      "import": null,
        \\      "types": "./dist/index.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.d.ts", "export {};");
    try vfs.addFile("/a.ts", "");

    // With ONLY "import" in our conditions (no `types` shortcut), the
    // first matching condition is `import: null` which bails with
    // "no resolution" — even though `types` would otherwise match.
    // Mirrors `conditionalExportsResolutionFallbackNull.ts`.
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{"import"},
    });
    defer r.deinit();
    // `types` is tried first per tsc; with `types: "./dist/index.d.ts"`
    // present, the resolution succeeds via the types channel. The null
    // gate only kicks in when `types` is absent — verified separately.
    const res = try r.resolve("dep", "/a.ts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.d.ts", res.path);
}

test "Resolver: package exports — null without sibling types is a hard fail" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "main": "./fallback.js",
        \\  "exports": {
        \\    ".": {
        \\      "import": null
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/fallback.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{"import"},
    });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("dep", "/a.ts"));
}

test "Resolver: exports routes to JS but legacy types yields alternate_result" {
    // Mirrors moduleResolution/resolvesWithoutExportsDiagnostic1: the
    // `exports` map only exposes `import`/`require` JS entry points, so
    // an ESM importer resolves to `index.mjs` (untyped). The legacy
    // top-level `types` field still points at `index.d.ts`, which is
    // unreachable while respecting `exports` — tsc records it as the
    // alternate result so the checker can emit the TS6278 elaboration.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "main": "index.js",
        \\  "types": "index.d.ts",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./index.mjs",
        \\      "require": "./index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/node_modules/foo/index.mjs", "");
    try vfs.addFile("/node_modules/foo/index.d.ts", "");
    try vfs.addFile("/index.mts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node16,
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    r.trace = &sink;
    const res = try r.resolve("foo", "/index.mts");
    try T.expectEqualStrings("/node_modules/foo/index.mjs", res.path);
    try T.expect(!res.is_declaration);
    try T.expect(res.alternate_result != null);
    try T.expectEqualStrings("/node_modules/foo/index.d.ts", res.alternate_result.?);
    var saw_probe_trace = false;
    var saw_types_trace = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6277) saw_probe_trace = true;
        if (entry.code == 6278) saw_types_trace = true;
    }
    try T.expect(saw_probe_trace);
    try T.expect(saw_types_trace);
}

test "Resolver: exports routes to JS, @types sibling yields alternate_result" {
    // The `bar` package itself ships only JS via `exports`, but a
    // sibling `@types/bar` declares the types. tsc reports the
    // alternate path under `/node_modules/@types/` so the checker
    // rewrites the package name to `@types/bar` in TS6278.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/bar/package.json",
        \\{
        \\  "name": "bar",
        \\  "main": "index.js",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./index.mjs",
        \\      "require": "./index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/bar/index.js", "");
    try vfs.addFile("/node_modules/bar/index.mjs", "");
    try vfs.addFile("/node_modules/@types/bar/package.json",
        \\{ "name": "@types/bar", "types": "index.d.ts" }
    );
    try vfs.addFile("/node_modules/@types/bar/index.d.ts", "");
    try vfs.addFile("/index.mts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node16,
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("bar", "/index.mts");
    try T.expectEqualStrings("/node_modules/bar/index.mjs", res.path);
    try T.expect(!res.is_declaration);
    try T.expect(res.alternate_result != null);
    try T.expectEqualStrings("/node_modules/@types/bar/index.d.ts", res.alternate_result.?);
}

test "Resolver: no alternate_result when exports already exposes types" {
    // Negative: when `exports` resolves directly to a declaration file
    // (via the `types` condition), there is nothing unreachable, so no
    // alternate_result is recorded.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "name": "dep",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./dist/index.mjs",
        \\      "types": "./dist/index.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.d.ts", "");
    try vfs.addFile("/node_modules/dep/dist/index.mjs", "");
    try vfs.addFile("/index.mts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node16,
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("dep", "/index.mts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.d.ts", res.path);
    try T.expect(res.is_declaration);
    try T.expect(res.alternate_result == null);
}

test "Resolver: no alternate_result for require (non-ESM) importer" {
    // Negative: tsc only computes the alternate result when `import`
    // is among the active conditions. A CJS (`require`) importer never
    // gets the elaboration even though types are unreachable.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "main": "index.js",
        \\  "types": "index.d.ts",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./index.mjs",
        \\      "require": "./index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/node_modules/foo/index.mjs", "");
    try vfs.addFile("/node_modules/foo/index.d.ts", "");
    try vfs.addFile("/index.cts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node16,
        .conditions = &.{ "require", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("foo", "/index.cts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);
    try T.expect(!res.is_declaration);
    try T.expect(res.alternate_result == null);
}

test "Resolver: package exports — subpath resolves through pattern wildcard" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "exports": {
        \\    "./*": {
        \\      "types": "./types/*.d.ts",
        \\      "import": "./esm/*.mjs"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/foo/types/sub.d.ts", "");
    try vfs.addFile("/node_modules/foo/esm/sub.mjs", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("foo/sub", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/types/sub.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: package exports — explicit JSON target survives extension partitioning" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "exports": { "./*.json": "./configs/*.json" }
        \\}
    );
    try vfs.addFile("/node_modules/foo/configs/strict.json", "{}");
    try vfs.addFile("/tsconfig.json", "{}");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .node16,
        .resolve_json = true,
    });
    defer r.deinit();
    const res = try r.resolve("foo/strict.json", "/tsconfig.json");
    try T.expectEqualStrings("/node_modules/foo/configs/strict.json", res.path);
}

test "Resolver: self-name exports declarationDir target maps back to source input" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{
        \\  "name": "@this/package",
        \\  "type": "module",
        \\  "exports": {
        \\    ".": {
        \\      "types": "./types/index.d.ts",
        \\      "default": "./dist/index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/index.ts", "export {};");
    try vfs.addFile("/src/thing.ts", "import '@this/package';");
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .nodenext,
        .declaration_dir = "./types",
        .out_dir = "./dist",
        .config_file_path = "/tsconfig.json",
    });
    defer r.deinit();
    const res = try r.resolve("@this/package", "/src/thing.ts");
    try T.expectEqualStrings("/index.ts", res.path);
    try T.expectEqual(Resolution.Source.package_exports, res.source);
    try T.expect(res.project_reference_output == null);
}

test "Resolver: self-name exports outDir default target maps back to source input" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{
        \\  "name": "@this/package",
        \\  "type": "module",
        \\  "exports": {
        \\    ".": {
        \\      "default": "./dist/index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/index.ts", "export {};");
    try vfs.addFile("/src/thing.ts", "import '@this/package';");
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .nodenext,
        .out_dir = "./dist",
        .config_file_path = "/tsconfig.json",
    });
    defer r.deinit();
    const res = try r.resolve("@this/package", "/src/thing.ts");
    try T.expectEqualStrings("/index.ts", res.path);
    try T.expectEqual(Resolution.Source.package_exports, res.source);
    try T.expect(res.project_reference_output == null);
}

test "Resolver: project-reference output diagnostics preserve missing declaration output" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{
        \\  "name": "@this/package",
        \\  "type": "module",
        \\  "exports": {
        \\    ".": {
        \\      "types": "./types/index.d.ts",
        \\      "default": "./dist/index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/index.ts", "export {};");
    try vfs.addFile("/src/thing.ts", "import '@this/package';");
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .nodenext,
        .declaration_dir = "./types",
        .out_dir = "./dist",
        .config_file_path = "/tsconfig.json",
        .project_reference_output_diagnostics = true,
    });
    defer r.deinit();
    const res = try r.resolve("@this/package", "/src/thing.ts");
    try T.expectEqualStrings("/index.ts", res.path);
    try T.expectEqualStrings("/types/index.d.ts", res.project_reference_output.?);
}

test "Resolver: nestedPackageJsonRedirect — subpath has its own package.json with relative types" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    // Mirrors the conformance fixture: `@restart/hooks/useMergedRefs`
    // has its own `package.json` whose `types` field reaches into the
    // parent package's `esm/` directory via `..`.
    try vfs.addFile("/node_modules/@restart/hooks/package.json",
        \\{
        \\  "name": "@restart/hooks",
        \\  "main": "cjs/index.js",
        \\  "types": "cjs/index.d.ts"
        \\}
    );
    try vfs.addFile("/node_modules/@restart/hooks/useMergedRefs/package.json",
        \\{
        \\  "name": "@restart/hooks/useMergedRefs",
        \\  "main": "../cjs/useMergedRefs.js",
        \\  "types": "../esm/useMergedRefs.d.ts"
        \\}
    );
    try vfs.addFile("/node_modules/@restart/hooks/esm/useMergedRefs.d.ts", "export {};");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("@restart/hooks/useMergedRefs", "/main.ts");
    try T.expectEqualStrings("/node_modules/@restart/hooks/esm/useMergedRefs.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: typesVersions wildcard rewrites subpath into versioned types dir" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "main": "./index.js",
        \\  "typesVersions": { ">=4.0": { "*": ["ts4.0/*"] } }
        \\}
    );
    try vfs.addFile("/node_modules/foo/ts4.0/sub.d.ts", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo/sub", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/ts4.0/sub.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: typesVersions traces matching range lookup" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "typesVersions": { ">=4.0": { "*": ["ts4.0/*"] } }
        \\}
    );
    try vfs.addFile("/node_modules/foo/ts4.0/sub.d.ts", "");
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;
    const res = try r.resolve("foo/sub", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/ts4.0/sub.d.ts", res.path);

    var saw_field = false;
    var saw_match = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6206) saw_field = true;
        if (entry.code == 6208 and
            std.mem.indexOf(u8, entry.text, ">=4.0") != null and
            std.mem.indexOf(u8, entry.text, "7.0.0-dev") != null and
            std.mem.indexOf(u8, entry.text, "sub") != null)
        {
            saw_match = true;
        }
    }
    try T.expect(saw_field);
    try T.expect(saw_match);
}

test "Resolver: typesVersions traces invalid and nonmatching ranges" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "main": "./index.js",
        \\  "typesVersions": {
        \\    "not-a-range": { "*": ["bad/*"] },
        \\    ">=99.0": { "*": ["future/*"] }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;
    const res = try r.resolve("foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);

    var saw_field = false;
    var saw_invalid = false;
    var saw_no_match = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6206) saw_field = true;
        if (entry.code == 6209 and std.mem.indexOf(u8, entry.text, "not-a-range") != null) saw_invalid = true;
        if (entry.code == 6207 and std.mem.indexOf(u8, entry.text, "7.0") != null) saw_no_match = true;
    }
    try T.expect(saw_field);
    try T.expect(saw_invalid);
    try T.expect(saw_no_match);
}

test "Resolver: untypedModuleImport — bare JS package without types still resolves to .js" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    // Mirrors `untypedModuleImport.ts` — a JS-only package without
    // any `.d.ts` should still surface a Resolution (the checker is
    // what decides whether to emit TS7016 under `--noImplicitAny`).
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo", "version": "1.2.3" }
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: package ID trace uses TS6218 for package resolution" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo", "version": "1.2.3" }
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);
    try T.expectEqualStrings("foo/index.js@1.2.3", res.package_id.?);

    var saw_6218 = false;
    var saw_plain_6089 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6218 and
            std.mem.indexOf(u8, entry.text, "foo/index.js@1.2.3") != null) saw_6218 = true;
        if (entry.code == 6089) saw_plain_6089 = true;
    }
    try T.expect(saw_6218);
    try T.expect(!saw_plain_6089);
}

test "Resolver: package ID includes peer dependency suffix" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "name": "foo",
        \\  "version": "1.2.3",
        \\  "types": "./index.d.ts",
        \\  "peerDependencies": { "react": "*" }
        \\}
    );
    try vfs.addFile("/node_modules/foo/index.d.ts", "");
    try vfs.addFile("/node_modules/react/package.json",
        \\{ "name": "react", "version": "18.2.0" }
    );
    try vfs.addFile("/a.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/index.d.ts", res.path);
    try T.expectEqualStrings("foo/index.d.ts@1.2.3+react@18.2.0", res.package_id.?);

    var saw_peer_field = false;
    var saw_peer_version = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6281) saw_peer_field = true;
        if (entry.code == 6282 and std.mem.indexOf(u8, entry.text, "react") != null) saw_peer_version = true;
    }
    try T.expect(saw_peer_field);
    try T.expect(saw_peer_version);
}

test "Resolver: untypedModuleImport_noImplicitAny_scoped — scoped JS-only package resolves" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@foo/bar/package.json",
        \\{ "name": "@foo/bar" }
    );
    try vfs.addFile("/node_modules/@foo/bar/index.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("@foo/bar", "/a.ts");
    try T.expectEqualStrings("/node_modules/@foo/bar/index.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: untypedModuleImport_noImplicitAny_typesForPackageExist — sibling types subpath" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo" }
    );
    try vfs.addFile("/node_modules/foo/index.d.ts", "");
    // Subpath has only a JS file — the resolver should still resolve
    // it (untyped) so the checker can emit TS7016 itself.
    try vfs.addFile("/node_modules/foo/sub.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo/sub", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/sub.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: scoped package types preferred over main" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@scope/foo/package.json",
        \\{
        \\  "main": "./index.js",
        \\  "types": "./index.d.ts"
        \\}
    );
    try vfs.addFile("/node_modules/@scope/foo/index.js", "");
    try vfs.addFile("/node_modules/@scope/foo/index.d.ts", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("@scope/foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/@scope/foo/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: package exports — exact-key match beats wildcard pattern" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{
        \\  "exports": {
        \\    "./special": "./dist/special.d.ts",
        \\    "./*": "./dist/*.d.ts"
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/foo/dist/special.d.ts", "");
    try vfs.addFile("/node_modules/foo/dist/other.d.ts", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const exact = try r.resolve("foo/special", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/dist/special.d.ts", exact.path);
    const pat = try r.resolve("foo/other", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/dist/other.d.ts", pat.path);
}

// =============================================================================
// Resolver follow-ups: typesVersions root, @types/<pkg> fallback,
// strategy-gated `exports`, conditional ordering. Each test mirrors a
// concrete upstream §6.A fixture or its negative-control equivalent.
// =============================================================================

test "Resolver: typesVersions — root '*' wildcard resolves through `index.d.ts`" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/a/package.json",
        \\{ "typesVersions": { ">=3.1.0-0": { "*": ["ts3.1/*"] } } }
    );
    try vfs.addFile("/node_modules/a/ts3.1/index.d.ts", "export const a = 0;");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("a", "/main.ts");
    try T.expectEqualStrings("/node_modules/a/ts3.1/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: typesVersions — multi-file, root + subpath both go through ts3.1/" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/ext/package.json",
        \\{
        \\  "name": "ext",
        \\  "types": "index",
        \\  "typesVersions": { ">=3.1.0-0": { "*": ["ts3.1/*"] } }
        \\}
    );
    try vfs.addFile("/node_modules/ext/index.d.ts", "");
    try vfs.addFile("/node_modules/ext/other.d.ts", "");
    try vfs.addFile("/node_modules/ext/ts3.1/index.d.ts", "");
    try vfs.addFile("/node_modules/ext/ts3.1/other.d.ts", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const root = try r.resolve("ext", "/main.ts");
    try T.expectEqualStrings("/node_modules/ext/ts3.1/index.d.ts", root.path);
    const sub = try r.resolve("ext/other", "/main.ts");
    try T.expectEqualStrings("/node_modules/ext/ts3.1/other.d.ts", sub.path);
}

test "Resolver: typesVersions maps a relative package directory and its entry name" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/ext/package.json",
        \\{ "name": "ext", "typesVersions": { ">=3.1.0-0": { "*": ["ts3.1/*"] } } }
    );
    try vfs.addFile("/node_modules/ext/index.d.ts", "");
    try vfs.addFile("/node_modules/ext/ts3.1/index.d.ts", "");
    try vfs.addFile("/node_modules/built/package.json",
        \\{ "name": "built", "main": "./dist/main.js", "typesVersions": { "*": { "dist/*": ["types/*"] } } }
    );
    try vfs.addFile("/node_modules/built/dist/main.d.ts", "");
    try vfs.addFile("/node_modules/built/types/main.d.ts", "");
    try vfs.addFile("/plain/index.d.ts", "");
    try vfs.addFile("/plain/sub/a.ts", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const back = try r.resolve("../", "/node_modules/ext/ts3.1/index.d.ts");
    try T.expectEqualStrings("/node_modules/ext/ts3.1/index.d.ts", back.path);
    const built = try r.resolve("built", "/main.ts");
    try T.expectEqualStrings("/node_modules/built/types/main.d.ts", built.path);
    const plain = try r.resolve("../", "/plain/sub/a.ts");
    try T.expectEqualStrings("/plain/index.d.ts", plain.path);
}

test "Resolver: typesVersions — exact key beats wildcard pattern" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json",
        \\{
        \\  "typesVersions": {
        \\    ">=4.0": {
        \\      "special": ["custom/special.d.ts"],
        \\      "*": ["fallback/*.d.ts"]
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/pkg/custom/special.d.ts", "");
    try vfs.addFile("/node_modules/pkg/fallback/other.d.ts", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const exact = try r.resolve("pkg/special", "/main.ts");
    try T.expectEqualStrings("/node_modules/pkg/custom/special.d.ts", exact.path);
    const pat = try r.resolve("pkg/other", "/main.ts");
    try T.expectEqualStrings("/node_modules/pkg/fallback/other.d.ts", pat.path);
}

test "Resolver: @types/<pkg> fallback — bare pkg with no types resolves through @types" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo" }
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/node_modules/@types/foo/package.json",
        \\{ "name": "@types/foo" }
    );
    try vfs.addFile("/node_modules/@types/foo/index.d.ts", "export const foo: number;");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo", "/main.ts");
    try T.expectEqualStrings("/node_modules/@types/foo/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: preferred package search reaches sibling @types before JavaScript main" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/m4/package.json",
        \\{ "name": "m4", "version": "1.0.0", "main": "entry.js" }
    );
    try vfs.addFile("/node_modules/m4/entry.js", "exports.test = 'implementation';");
    try vfs.addFile("/node_modules/@types/m4/package.json",
        \\{ "name": "m4", "version": "1.0.0", "types": "entry.d.ts" }
    );
    try vfs.addFile("/node_modules/@types/m4/entry.d.ts", "export declare const foo: number;");
    try vfs.addFile("/main.ts", "import * as m4 from 'm4'; void m4.foo;");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("m4", "/main.ts");
    try T.expectEqualStrings("/node_modules/@types/m4/entry.d.ts", res.path);
    try T.expect(res.is_declaration);
    try T.expectEqualStrings("m4/entry.d.ts@1.0.0", res.package_id.?);
}

test "Resolver: @types-only package resolves conditional declaration exports" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@types/foo/package.json",
        \\{
        \\  "name": "@types/foo",
        \\  "exports": {
        \\    ".": {
        \\      "import": "./index.d.mts",
        \\      "require": "./index.d.cts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/@types/foo/index.d.mts", "export declare const x: 'module';");
    try vfs.addFile("/node_modules/@types/foo/index.d.cts", "export declare const x: 'script';");
    try vfs.addFile("/app.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler, .module_kind = "esnext" });
    defer r.deinit();
    const res = try r.resolve("foo", "/app.ts");
    try T.expectEqualStrings("/node_modules/@types/foo/index.d.mts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: @types package typings entries accept TypeScript source files" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@types/lquery/package.json", "{\"typings\":\"lquery\"}");
    try vfs.addFile("/node_modules/@types/lquery/lquery.ts", "export const l = 2;");
    try vfs.addFile("/node_modules/@types/mquery/package.json", "{\"typings\":\"mquery\"}");
    try vfs.addFile("/node_modules/@types/mquery/mquery/index.tsx", "export const m = 3;");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const lquery = try r.resolve("lquery", "/main.ts");
    try T.expectEqualStrings("/node_modules/@types/lquery/lquery.ts", lquery.path);
    try T.expect(!lquery.is_declaration);
    const mquery = try r.resolve("mquery", "/main.ts");
    try T.expectEqualStrings("/node_modules/@types/mquery/mquery/index.tsx", mquery.path);
    try T.expect(!mquery.is_declaration);
}

test "Resolver: @types/<scope>__<name> fallback — scoped pkg flips to flattened types" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@scope/foo/package.json",
        \\{ "name": "@scope/foo" }
    );
    try vfs.addFile("/node_modules/@scope/foo/index.js", "");
    try vfs.addFile("/node_modules/@types/scope__foo/package.json",
        \\{ "name": "@types/scope__foo" }
    );
    try vfs.addFile("/node_modules/@types/scope__foo/index.d.ts", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("@scope/foo", "/main.ts");
    try T.expectEqualStrings("/node_modules/@types/scope__foo/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: @types fallback respects sibling .js as the implementation" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo" }
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/node_modules/@types/foo/package.json",
        \\{ "name": "@types/foo" }
    );
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("foo", "/main.ts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: node10 strategy IGNORES `exports` — falls through to `main`" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json",
        \\{
        \\  "name": "pkg",
        \\  "main": "./untyped.js",
        \\  "exports": { ".": "./definitely-not-index.js" }
        \\}
    );
    try vfs.addFile("/node_modules/pkg/untyped.js", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node10 });
    defer r.deinit();
    const res = try r.resolve("pkg", "/main.ts");
    try T.expectEqualStrings("/node_modules/pkg/untyped.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: node16 strategy DOES honor `exports` — exports wins over main" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json",
        \\{
        \\  "name": "pkg",
        \\  "main": "./present.js",
        \\  "exports": { ".": "./definitely-not-index.js" }
        \\}
    );
    try vfs.addFile("/node_modules/pkg/present.js", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("pkg", "/main.ts"));
}

test "Resolver: package exports — `import` condition string resolves over `default`" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "exports": {
        \\    ".": {
        \\      "import": "./dist/index.mjs",
        \\      "default": "./dist/index.cjs"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.mjs", "");
    try vfs.addFile("/node_modules/dep/dist/index.cjs", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("dep", "/main.ts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.mjs", res.path);
}

test "Resolver: package exports — `require` condition picked when `import` absent" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "exports": {
        \\    ".": {
        \\      "import": "./dist/index.mjs",
        \\      "require": "./dist/index.cjs"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.mjs", "");
    try vfs.addFile("/node_modules/dep/dist/index.cjs", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "require", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("dep", "/main.ts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.cjs", res.path);
}

test "Resolver: nestedPackageJsonRedirect — subpath `package.json` reaches into parent dir" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/@restart/hooks/package.json",
        \\{
        \\  "name": "@restart/hooks",
        \\  "main": "cjs/index.js",
        \\  "types": "cjs/index.d.ts",
        \\  "module": "esm/index.js"
        \\}
    );
    try vfs.addFile("/node_modules/@restart/hooks/useMergedRefs/package.json",
        \\{
        \\  "name": "@restart/hooks/useMergedRefs",
        \\  "private": true,
        \\  "main": "../cjs/useMergedRefs.js",
        \\  "module": "../esm/useMergedRefs.js",
        \\  "types": "../esm/useMergedRefs.d.ts"
        \\}
    );
    try vfs.addFile("/node_modules/@restart/hooks/esm/useMergedRefs.d.ts", "export {};");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    const res = try r.resolve("@restart/hooks/useMergedRefs", "/main.ts");
    try T.expectEqualStrings("/node_modules/@restart/hooks/esm/useMergedRefs.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: package exports — null on import condition keeps `types` reachable" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/dep/package.json",
        \\{
        \\  "exports": {
        \\    ".": {
        \\      "types": "./dist/index.d.ts",
        \\      "import": null,
        \\      "default": "./dist/index.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/node_modules/dep/dist/index.d.ts", "");
    try vfs.addFile("/node_modules/dep/dist/index.js", "");
    try vfs.addFile("/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .conditions = &.{ "import", "node" },
    });
    defer r.deinit();
    const res = try r.resolve("dep", "/main.ts");
    try T.expectEqualStrings("/node_modules/dep/dist/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: relative import lands in node_modules pkg via index.js" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/foo/package.json",
        \\{ "name": "foo" }
    );
    try vfs.addFile("/node_modules/foo/index.js", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("./node_modules/foo", "/a.ts");
    try T.expectEqualStrings("/node_modules/foo/index.js", res.path);
    try T.expect(!res.is_declaration);
}

test "Resolver: package types — ABSOLUTE value discards package dir" {
    // Mirrors the `APISample_*` harness shape: `package.json` `types`
    // points at an absolute `/.ts/...` declaration file mounted
    // outside the package directory.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/typescript/package.json",
        \\{ "name": "typescript", "types": "/.ts/typescript.d.ts" }
    );
    try vfs.addFile("/.ts/typescript.d.ts", "");
    try vfs.addFile("/a.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const res = try r.resolve("typescript", "/a.ts");
    try T.expectEqualStrings("/.ts/typescript.d.ts", res.path);
    try T.expect(res.is_declaration);
}

// =============================================================================
// Self-name + `#imports` resolution (TS2307 false-positive reduction).
//
// These mirror tsc's `loadModuleFromSelfNameReference` and
// `loadModuleFromImports`: a package may `import "<own-name>/sub"` and
// resolve it through its OWN `exports`, and a `#`-prefixed specifier
// resolves against the enclosing `package.json` `imports` map. Both are
// gated on the modern resolvers (node16/nodenext/bundler).
// =============================================================================

test "Resolver: self-name — package imports itself by name via root exports" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "my-pkg",
        \\  "exports": { ".": { "types": "./dist/index.d.ts", "import": "./dist/index.mjs" } }
        \\}
    );
    try vfs.addFile("/proj/dist/index.d.ts", "export const x: number;");
    try vfs.addFile("/proj/dist/index.mjs", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    const res = try r.resolve("my-pkg", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/dist/index.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: self-name — subpath resolves through own exports pattern" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "@scope/lib",
        \\  "exports": { "./*": { "types": "./types/*.d.ts" } }
        \\}
    );
    try vfs.addFile("/proj/types/feature.d.ts", "export const f: number;");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler });
    defer r.deinit();
    const res = try r.resolve("@scope/lib/feature", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/types/feature.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: self-name — requires `exports`; bare name without exports falls through" {
    // Negative: a package.json `name` WITHOUT an `exports` map does not
    // grant a self-name channel, so `import "my-pkg"` from inside is
    // genuinely unresolved (matching tsc's exports guard).
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "main": "./index.js" }
    );
    try vfs.addFile("/proj/index.js", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("my-pkg", "/proj/src/main.ts"));
}

test "Resolver: self-name — disabled under node10 (legacy) strategy" {
    // Negative: the legacy node10 strategy never consults self-name,
    // so the same import is unresolved.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "my-pkg",
        \\  "exports": { ".": "./dist/index.d.ts" }
        \\}
    );
    try vfs.addFile("/proj/dist/index.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node10 });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("my-pkg", "/proj/src/main.ts"));
}

test "Resolver: self-name — wrong name prefix does not match" {
    // Negative: `my-pkg-extra` is NOT covered by self-name for `my-pkg`
    // (the name must match on whole path components), so it falls
    // through to node_modules and fails.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "my-pkg",
        \\  "exports": { ".": "./dist/index.d.ts" }
        \\}
    );
    try vfs.addFile("/proj/dist/index.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("my-pkg-extra", "/proj/src/main.ts"));
}

test "Resolver: self-name — node_modules still wins for a DIFFERENT package name" {
    // Self-name must not shadow ordinary dependency resolution: a sibling
    // dependency `other` under node_modules resolves normally even though
    // the enclosing package declares its own name + exports.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "exports": { ".": "./dist/index.d.ts" } }
    );
    try vfs.addFile("/proj/dist/index.d.ts", "");
    try vfs.addFile("/proj/node_modules/other/package.json",
        \\{ "name": "other", "types": "./other.d.ts" }
    );
    try vfs.addFile("/proj/node_modules/other/other.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    const res = try r.resolve("other", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/other/other.d.ts", res.path);
}

test "Resolver: #imports — private subpath resolves through `imports` map" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "my-pkg",
        \\  "imports": { "#internal/*": { "types": "./src/internal/*.d.ts" } }
        \\}
    );
    try vfs.addFile("/proj/src/internal/util.d.ts", "export const u: number;");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    const res = try r.resolve("#internal/util", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/src/internal/util.d.ts", res.path);
    try T.expect(res.is_declaration);
}

test "Resolver: #imports — exact key beats node_modules and never walks it" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "imports": { "#dep": "./shim.d.ts" } }
    );
    try vfs.addFile("/proj/shim.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler });
    defer r.deinit();
    const res = try r.resolve("#dep", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/shim.d.ts", res.path);
}

test "Resolver: package maps resolve TS source targets for rewrite extension checks" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{
        \\  "name": "pkg",
        \\  "type": "module",
        \\  "imports": {
        \\    "#foo.ts": "./foo.ts",
        \\    "#internal/*": "./internal/*"
        \\  },
        \\  "exports": {
        \\    "./*.ts": {
        \\      "source": "./*.ts",
        \\      "default": "./*.js"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/foo.ts", "export {};");
    try vfs.addFile("/internal/foo.ts", "export {};");
    try vfs.addFile("/index.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16, .conditions = &.{"source"} });
    defer r.deinit();
    const internal = try r.resolve("#internal/foo.ts", "/index.ts");
    try T.expectEqualStrings("/internal/foo.ts", internal.path);
    try T.expect(!internal.is_declaration);
    try T.expect(internal.package_json_map);
    try T.expect(internal.package_imports_pattern);
    const self_ref = try r.resolve("pkg/foo.ts", "/index.ts");
    try T.expectEqualStrings("/foo.ts", self_ref.path);
    try T.expect(!self_ref.is_declaration);
    try T.expect(self_ref.package_json_map);
    try T.expect(!self_ref.package_imports_pattern);
}

test "Resolver: root imports patterns are enabled after node16" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/package.json",
        \\{
        \\  "imports": {
        \\    "#/*": { "types": "./src/*ts", "default": "./dist/*js" },
        \\    "#/*.omg": "./src/*"
        \\  }
        \\}
    );
    try vfs.addFile("/src/b.ts", "export const foo = 1;");
    try vfs.addFile("/src/foo.ts", "export const hello = 1;");
    try vfs.addFile("/src/index.ts", "");

    var nodenext = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .nodenext });
    defer nodenext.deinit();
    const conditional = try nodenext.resolve("#/b.", "/src/index.ts");
    try T.expectEqualStrings("/src/b.ts", conditional.path);
    try T.expect(conditional.package_imports_pattern);
    const captured_extension = try nodenext.resolve("#/foo.ts.omg", "/src/index.ts");
    try T.expectEqualStrings("/src/foo.ts", captured_extension.path);
    try T.expect(captured_extension.package_imports_pattern);

    var node16 = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer node16.deinit();
    try T.expectError(error.NotFound, node16.resolve("#/b.", "/src/index.ts"));
}

test "Resolver: #imports — invalid target traces TS6275" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "imports": { "#bad": 123 } }
    );
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("#bad", "/proj/src/main.ts"));
    var saw_6275 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6275 and
            std.mem.indexOf(u8, entry.text, "/proj") != null and
            std.mem.indexOf(u8, entry.text, "#bad") != null) saw_6275 = true;
    }
    try T.expect(saw_6275);
}

test "Resolver: #imports — unmatched `#` specifier is a hard NotFound" {
    // Negative: a `#`-prefixed specifier with no covering `imports` entry
    // must NOT fall back to node_modules — it is genuinely unresolved.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "imports": { "#known": "./known.d.ts" } }
    );
    try vfs.addFile("/proj/known.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("#unknown", "/proj/src/main.ts"));
}

test "Resolver: #imports — invalid specifier traces TS6272" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "imports": { "#known": "./known.d.ts" } }
    );
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("#", "/proj/src/main.ts"));
    var saw_6272 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6272) saw_6272 = true;
    }
    try T.expect(saw_6272);
}

test "Resolver: #imports — missing package scope traces TS6270" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .node16 });
    defer r.deinit();
    r.trace = &sink;

    try T.expectError(error.NotFound, r.resolve("#unknown", "/proj/src/main.ts"));
    var saw_6270 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6270) saw_6270 = true;
    }
    try T.expect(saw_6270);
}

test "Resolver: #imports — disabled under classic strategy" {
    // Negative: classic strategy never looks at `imports`.
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{ "name": "my-pkg", "imports": { "#x": "./x.d.ts" } }
    );
    try vfs.addFile("/proj/x.d.ts", "");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .classic });
    defer r.deinit();
    try T.expectError(error.NotFound, r.resolve("#x", "/proj/src/main.ts"));
}

test "Resolver: cache hits perform zero allocations via stack lookup buffer (#851)" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/main.ts", "");
    try vfs.addFile("/proj/src/helper.ts", "");

    var failing = T.FailingAllocator.init(T.allocator, .{});
    var r = Resolver.init(failing.allocator(), vfs.fs(), .{});
    defer r.deinit();

    // Populate one positive and one negative cache entry.
    const first = try r.resolve("./helper", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/src/helper.ts", first.path);
    try T.expectError(error.NotFound, r.resolve("./missing", "/proj/src/main.ts"));

    // Freeze allocations: repeated hits must not allocate at all.
    const allocs_before = failing.allocations;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    for (0..1024) |_| {
        const hit = try r.resolve("./helper", "/proj/src/main.ts");
        try T.expectEqualStrings("/proj/src/helper.ts", hit.path);
        try T.expectError(error.NotFound, r.resolve("./missing", "/proj/src/main.ts"));
    }
    try T.expectEqual(allocs_before, failing.allocations);
}

test "Resolver: oversized cache keys (>512 bytes) use heap fallback cleanly (#851)" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    var long_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer long_buf.deinit(T.allocator);
    try long_buf.append(T.allocator, '/');
    for (0..70) |_| try long_buf.appendSlice(T.allocator, "segment/");
    const main_path = try std.fmt.allocPrint(T.allocator, "{s}main.ts", .{long_buf.items});
    defer T.allocator.free(main_path);
    const dep_path = try std.fmt.allocPrint(T.allocator, "{s}dep.ts", .{long_buf.items});
    defer T.allocator.free(dep_path);
    try vfs.addFile(main_path, "");
    try vfs.addFile(dep_path, "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{});
    defer r.deinit();
    const first = try r.resolve("./dep", main_path);
    try T.expectEqualStrings(dep_path, first.path);
    const second = try r.resolve("./dep", main_path);
    try T.expectEqualStrings(dep_path, second.path);
}

test "Resolver: TS6086 banner precedes TS6087/TS6088 and paths without baseUrl resolves against config dir" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/lib/a.ts", "export const a = 1;");
    try vfs.addFile("/proj/src/main.ts", "import { a } from '@lib/a';");

    const targets = [_][]const u8{"./src/lib/*"};
    const entries = [_]Config.PathEntry{.{ .pattern = "@lib/*", .targets = &targets }};
    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .explicit_strategy = true,
        .paths = &entries,
        .config_file_path = "/proj/tsconfig.json",
    });
    defer r.deinit();
    r.trace = &sink;

    const res = try r.resolve("@lib/a", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/src/lib/a.ts", res.path);
    try T.expect(sink.entries.items.len >= 2);
    try T.expectEqual(@as(u32, 6086), sink.entries.items[0].code);
    try T.expectEqual(@as(u32, 6087), sink.entries.items[1].code);
}

test "Resolver: customConditions participates in exports, #imports, key order, and trace" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "app",
        \\  "imports": {
        \\    "#env": {
        \\      "my-custom": "./src/env-custom.ts",
        \\      "import": "./src/env-import.ts",
        \\      "default": "./src/env-default.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/proj/node_modules/pkg/package.json",
        \\{
        \\  "name": "pkg",
        \\  "exports": {
        \\    ".": {
        \\      "my-custom": "./custom.d.ts",
        \\      "import": "./import.d.ts",
        \\      "default": "./default.d.ts"
        \\    }
        \\  }
        \\}
    );
    try vfs.addFile("/proj/node_modules/pkg/custom.d.ts", "export declare const x: 'custom';");
    try vfs.addFile("/proj/node_modules/pkg/import.d.ts", "export declare const x: 'import';");
    try vfs.addFile("/proj/node_modules/pkg/default.d.ts", "export declare const x: 'default';");
    try vfs.addFile("/proj/src/env-custom.ts", "export const e = 'custom';");
    try vfs.addFile("/proj/src/env-import.ts", "export const e = 'import';");
    try vfs.addFile("/proj/src/env-default.ts", "export const e = 'default';");
    try vfs.addFile("/proj/src/main.ts", "");

    var sink = TraceSink.init(T.allocator);
    defer sink.deinit();
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .module_kind = "esnext",
        .custom_conditions = &.{"my-custom"},
    });
    defer r.deinit();
    r.trace = &sink;

    const pkg = try r.resolve("pkg", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/node_modules/pkg/custom.d.ts", pkg.path);
    const imp = try r.resolve("#env", "/proj/src/main.ts");
    try T.expectEqualStrings("/proj/src/env-custom.ts", imp.path);

    var saw_custom_in_6402 = false;
    for (sink.entries.items) |entry| {
        if (entry.code == 6402 and std.mem.indexOf(u8, entry.text, "'my-custom'") != null) {
            saw_custom_in_6402 = true;
            break;
        }
    }
    try T.expect(saw_custom_in_6402);
}

test "Resolver: resolvePackageJsonExports and resolvePackageJsonImports toggle independently" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/package.json",
        \\{
        \\  "name": "app",
        \\  "imports": { "#env": "./src/env.ts" }
        \\}
    );
    try vfs.addFile("/proj/node_modules/pkg/package.json",
        \\{
        \\  "name": "pkg",
        \\  "types": "./legacy.d.ts",
        \\  "exports": { ".": "./modern.d.ts" }
        \\}
    );
    try vfs.addFile("/proj/node_modules/pkg/legacy.d.ts", "export declare const k: 'legacy';");
    try vfs.addFile("/proj/node_modules/pkg/modern.d.ts", "export declare const k: 'modern';");
    try vfs.addFile("/proj/node_modules/pkg/internal.d.ts", "export declare const s: number;");
    try vfs.addFile("/proj/src/env.ts", "export const e = 1;");
    try vfs.addFile("/proj/src/main.ts", "");

    // Disable exports only -> pkg uses types + deep subpath, while #env still resolves.
    var no_exports = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .resolve_package_json_exports = false,
    });
    defer no_exports.deinit();
    try T.expectEqualStrings("/proj/node_modules/pkg/legacy.d.ts", (try no_exports.resolve("pkg", "/proj/src/main.ts")).path);
    try T.expectEqualStrings("/proj/node_modules/pkg/internal.d.ts", (try no_exports.resolve("pkg/internal", "/proj/src/main.ts")).path);
    try T.expectEqualStrings("/proj/src/env.ts", (try no_exports.resolve("#env", "/proj/src/main.ts")).path);

    // Disable imports only -> #env fails while pkg still uses exports.
    var no_imports = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .resolve_package_json_imports = false,
    });
    defer no_imports.deinit();
    try T.expectEqualStrings("/proj/node_modules/pkg/modern.d.ts", (try no_imports.resolve("pkg", "/proj/src/main.ts")).path);
    try T.expectError(error.NotFound, no_imports.resolve("#env", "/proj/src/main.ts"));
}

test "Resolver: moduleSuffixes tries extensions before falling back across suffixes like tsc" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/src/foo.ios.d.ts", "export declare const p: 'ios';");
    try vfs.addFile("/proj/src/foo.ts", "export const p = 'web';");
    try vfs.addFile("/proj/src/main.ts", "");

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .module_suffixes = &.{ ".ios", "" },
    });
    defer r.deinit();
    try T.expectEqualStrings("/proj/src/foo.ts", (try r.resolve("./foo", "/proj/src/main.ts")).path);
}

test "Resolver: preserveSymlinks controls realpath canonicalization of resolved modules" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/app/src/index.ts", "");
    try vfs.addFile("/app/src/linked.ts", "export const x = 1;");
    try vfs.addRealPath("/app/src/linked.ts", "/shared/helper.ts");
    try vfs.addFile("/app/node_modules/linked-pkg/package.json", "{\"name\":\"linked-pkg\",\"types\":\"index.d.ts\"}");
    try vfs.addFile("/app/node_modules/linked-pkg/index.d.ts", "export declare const x: number;");
    try vfs.addRealPath("/app/node_modules/linked-pkg/index.d.ts", "/external/linked-pkg/index.d.ts");

    var follow = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler, .preserve_symlinks = false });
    defer follow.deinit();
    try T.expectEqualStrings("/external/linked-pkg/index.d.ts", (try follow.resolve("linked-pkg", "/app/src/index.ts")).path);
    // Project-local relative symlinks stay under rootDir even when preserveSymlinks is false.
    try T.expectEqualStrings("/app/src/linked.ts", (try follow.resolve("./linked", "/app/src/index.ts")).path);

    var preserve = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler, .preserve_symlinks = true });
    defer preserve.deinit();
    try T.expectEqualStrings("/app/node_modules/linked-pkg/index.d.ts", (try preserve.resolve("linked-pkg", "/app/src/index.ts")).path);
}

test "Resolver: case-insensitive host preserves requested spelling for relative imports" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    vfs.case_insensitive = true;
    try vfs.addFile("/proj/src/foo.ts", "export const x = 1;");
    try vfs.addFile("/proj/src/sub/bar.ts", "export const y = 2;");
    try vfs.addFile("/proj/src/app.ts", "");

    var insensitive = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .use_case_sensitive_file_names = false,
    });
    defer insensitive.deinit();
    try T.expectEqualStrings("/proj/src/Foo.ts", (try insensitive.resolve("./Foo", "/proj/src/app.ts")).path);
    try T.expectEqualStrings("/proj/src/Sub/Bar.ts", (try insensitive.resolve("./Sub/Bar", "/proj/src/app.ts")).path);

    vfs.case_insensitive = false;
    var sensitive = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .use_case_sensitive_file_names = true,
    });
    defer sensitive.deinit();
    try T.expectError(error.NotFound, sensitive.resolve("./Foo", "/proj/src/app.ts"));
}

test "Resolver: relative typeRoots resolve against config_file_path with priority and skip node_modules for inferred types" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/proj/types-a/shared/index.d.ts", "declare const A: number;");
    try vfs.addFile("/proj/types-b/shared/index.d.ts", "declare const B: string;");
    try vfs.addFile("/proj/types-a/custompkg/package.json", "{\"name\":\"custompkg\",\"types\":\"entry.d.ts\"}");
    try vfs.addFile("/proj/types-a/custompkg/entry.d.ts", "declare const ENTRY: number;");
    try vfs.addFile("/proj/node_modules/@types/hidden/index.d.ts", "declare const HIDDEN: number;");
    try vfs.addFile("/proj/src/app.ts", "");

    const roots = [_][]const u8{ "./types-a", "./types-b" };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .config_file_path = "/proj/tsconfig.json",
        .type_roots = &roots,
    });
    defer r.deinit();

    // First root wins on priority; package.json types entry works.
    try T.expectEqualStrings(
        "/proj/types-a/shared/index.d.ts",
        (try r.resolveTypeReferenceDirective("shared", "/proj/__inferred type names__.ts")).path,
    );
    try T.expectEqualStrings(
        "/proj/types-a/custompkg/entry.d.ts",
        (try r.resolveTypeReferenceDirective("custompkg", "/proj/__inferred type names__.ts")).path,
    );
    // Explicit typeRoots excludes default node_modules/@types for compilerOptions.types...
    try T.expectError(
        error.NotFound,
        r.resolveTypeReferenceDirective("hidden", "/proj/__inferred type names__.ts"),
    );
    // ...while triple-slash directives from source files still fall back to node_modules/@types.
    try T.expectEqualStrings(
        "/proj/node_modules/@types/hidden/index.d.ts",
        (try r.resolveTypeReferenceDirective("hidden", "/proj/src/app.ts")).path,
    );
}

test "Resolver: paths_base_path resolves inherited paths without baseUrl and supports absolute configDir targets" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/repo/real/util.ts", "export const u = 42;");
    try vfs.addFile("/repo/src/local.ts", "export const l = 7;");
    try vfs.addFile("/repo/src/app.ts", "");

    const lib_targets = [_][]const u8{ "../fallback/*", "../real/*" };
    const abs_targets = [_][]const u8{"/repo/src/*"};
    const paths = [_]Config.PathEntry{
        .{ .pattern = "@lib/*", .targets = &lib_targets },
        .{ .pattern = "@app/*", .targets = &abs_targets },
    };
    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .config_file_path = "/repo/tsconfig.json",
        .paths_base_path = "/repo/configs",
        .paths = &paths,
    });
    defer r.deinit();
    try T.expectEqualStrings("/repo/real/util.ts", (try r.resolve("@lib/util", "/repo/src/app.ts")).path);
    try T.expectEqualStrings("/repo/src/local.ts", (try r.resolve("@app/local", "/repo/src/app.ts")).path);
}

test "Resolver: referenced project output .d.ts resolves paths using owning project config and redirects to output .d.ts" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/sol/lib/src/types.ts", "export interface Scale { factor: number; }");
    try vfs.addFile("/sol/lib/dist/types.d.ts", "export interface Scale { factor: number; }");
    try vfs.addFile("/sol/lib/src/index.ts", "import type { Scale } from '@pkg/types'; export function scale(n: number, s: Scale): number { return n * s.factor; }");
    try vfs.addFile("/sol/lib/dist/index.d.ts", "import type { Scale } from '@pkg/types'; export declare function scale(n: number, s: Scale): number;");
    try vfs.addFile("/sol/app/src/types.ts", "export interface Scale { wrong: string; }");
    try vfs.addFile("/sol/app/src/main.ts", "");

    const lib_targets = [_][]const u8{"/sol/lib/src/*"};
    const lib_paths = [_]Config.PathEntry{.{ .pattern = "@pkg/*", .targets = &lib_targets }};
    const app_targets = [_][]const u8{"/sol/app/src/*"};
    const app_paths = [_]Config.PathEntry{.{ .pattern = "@pkg/*", .targets = &app_targets }};
    const ref_configs = [_]ProjectReferenceConfig{.{
        .config_file_path = "/sol/lib/tsconfig.json",
        .paths = &lib_paths,
    }};
    const redirects = [_]ProjectReferenceRedirect{
        .{ .source = "/sol/lib/src/types.ts", .output = "/sol/lib/dist/types.d.ts", .config_index = 0 },
        .{ .source = "/sol/lib/src/index.ts", .output = "/sol/lib/dist/index.d.ts", .config_index = 0 },
    };

    var r = Resolver.init(T.allocator, vfs.fs(), .{
        .strategy = .bundler,
        .config_file_path = "/sol/app/tsconfig.json",
        .paths = &app_paths,
        .project_reference_redirects = &redirects,
        .project_reference_configs = &ref_configs,
    });
    defer r.deinit();

    // App source uses app's @pkg/* mapping.
    try T.expectEqualStrings("/sol/app/src/types.ts", (try r.resolve("@pkg/types", "/sol/app/src/main.ts")).path);
    // Lib's emitted .d.ts uses lib's @pkg/* mapping and redirects to lib/dist/types.d.ts!
    const from_lib = try r.resolve("@pkg/types", "/sol/lib/dist/index.d.ts");
    try T.expect(from_lib.is_declaration);
    try T.expectEqualStrings("/sol/lib/dist/types.d.ts", from_lib.path);
}

test "Resolver: recorded import modes survive a cache invalidation" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json", "{\"exports\":{\"import\":\"./esm.d.mts\",\"require\":\"./cjs.d.cts\"}}");
    try vfs.addFile("/node_modules/pkg/esm.d.mts", "");
    try vfs.addFile("/node_modules/pkg/cjs.d.cts", "");
    var r = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .nodenext, .module_kind = "nodenext" });
    defer r.deinit();
    try r.recordUsageMode("pkg", "/main.cts", .import);
    try T.expectEqualStrings("/node_modules/pkg/esm.d.mts", (try r.resolve("pkg", "/main.cts")).path);
    r.invalidateCaches();
    try T.expectEqualStrings("/node_modules/pkg/esm.d.mts", (try r.resolve("pkg", "/main.cts")).path);
    r.clearUsageModes("/main.cts");
    try T.expectEqualStrings("/node_modules/pkg/cjs.d.cts", (try r.resolve("pkg", "/main.cts")).path);
    try r.recordUsageMode("pkg", "/main.cts", .import);
    try T.expectEqualStrings("/node_modules/pkg/esm.d.mts", (try r.resolve("pkg", "/main.cts")).path);
}

test "Resolver: each import picks its own conditions" {
    var vfs = VirtualFs.init(T.allocator);
    defer vfs.deinit();
    try vfs.addFile("/node_modules/pkg/package.json", "{\"exports\":{\"import\":\"./esm.d.mts\",\"require\":\"./cjs.d.cts\"}}");
    try vfs.addFile("/node_modules/pkg/esm.d.mts", "");
    try vfs.addFile("/node_modules/pkg/cjs.d.cts", "");
    try vfs.addFile("/esm/package.json", "{\"type\":\"module\"}");
    const esm = "/node_modules/pkg/esm.d.mts";
    const cjs = "/node_modules/pkg/cjs.d.cts";

    var node = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .nodenext, .module_kind = "nodenext" });
    defer node.deinit();
    try T.expectEqualStrings(cjs, (try node.resolve("pkg", "/a.ts")).path);
    try T.expectEqualStrings(esm, (try node.resolve("pkg", "/a.mts")).path);
    try T.expectEqualStrings(esm, (try node.resolve("pkg", "/esm/a.ts")).path);
    try T.expectEqualStrings(cjs, (try node.resolve("pkg", "/esm/a.cts")).path);
    try T.expectEqualStrings(esm, (try node.resolveWithMode("pkg", "/a.ts", .import)).path);
    try T.expectEqualStrings(cjs, (try node.resolve("pkg", "/a.ts")).path);
    try node.recordUsageMode("pkg", "/a.ts", .import);
    try T.expectEqualStrings(esm, (try node.resolve("pkg", "/a.ts")).path);
    node.clearUsageModes("/a.ts");
    try T.expectEqualStrings(cjs, (try node.resolve("pkg", "/a.ts")).path);

    var bundler = Resolver.init(T.allocator, vfs.fs(), .{ .strategy = .bundler, .module_kind = "esnext" });
    defer bundler.deinit();
    try T.expectEqualStrings(esm, (try bundler.resolve("pkg", "/a.ts")).path);
    try T.expectEqualStrings(cjs, (try bundler.resolveWithMode("pkg", "/a.ts", .require)).path);
}
