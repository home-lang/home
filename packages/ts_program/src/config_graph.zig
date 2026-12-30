//! Resolve a `tsconfig.json` and its `extends` chain into one effective
//! config, the way tsc's config parser does: array entries merge left to
//! right before the child, inherited file specs and path options are rebased
//! onto the child, and package specifiers resolve through `node_modules`
//! (exports, the `tsconfig` field, then a direct file). Reads go through a
//! resolver `FileSystem`, so the CLI (real disk) and the conformance harness
//! (virtual fixture files) share one implementation.

const std = @import("std");
const builtin = @import("builtin");
const tsconfig = @import("tsconfig");
const ts_resolver = @import("ts_resolver");
const slash_path = ts_resolver.slash_path;

pub const Failure = struct {
    kind: Kind,
    path: []const u8,
    containing_path: []const u8 = "",

    pub const Kind = enum {
        missing,
        circular,
        invalid,
    };
};

pub const Resolution = struct {
    config: ?tsconfig.TsConfig = null,
    config_path: []const u8 = "",
    failure: ?Failure = null,
    /// Arena-owned paths read or probed while resolving this configuration.
    dependencies: []const []const u8 = &.{},
    loaded_dependencies: []const []const u8 = &.{},
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    package_resolver: *ts_resolver.Resolver,
    /// Config sources read so far, keyed by canonical path (arena-owned).
    sources: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    stack: std.ArrayListUnmanaged([]const u8) = .empty,
    parse_diagnostics: std.ArrayListUnmanaged(tsconfig.ValidationDiagnostic) = .empty,

    const MAX_EXTENDS_DEPTH: usize = 64;

    const InternalResolution = struct {
        resolution: Resolution,
        explicit_base_url: bool = false,
    };

    pub fn resolveFile(self: *Context, requested_path: []const u8) !Resolution {
        return (try self.resolveFileInternal(requested_path)).resolution;
    }

    fn resolveFileInternal(self: *Context, requested_path: []const u8) !InternalResolution {
        const config_path = try canonicalPath(self.arena, requested_path);
        const real_path = blk: {
            const rp = self.fs.realpath(self.arena, config_path) catch break :blk config_path;
            break :blk canonicalPath(self.arena, rp) catch config_path;
        };
        const case_sensitive = self.fs.use_case_sensitive_file_names;
        if (self.stack.items.len >= MAX_EXTENDS_DEPTH) {
            const chain = try formatCycleChain(self.arena, self.stack.items, real_path);
            try self.parse_diagnostics.append(self.arena, .{
                .code = 18000,
                .message = try std.fmt.allocPrint(self.arena, "Circularity detected while resolving configuration: {s}", .{chain}),
            });
            return .{
                .resolution = .{
                    .config_path = config_path,
                    .failure = .{ .kind = .circular, .path = chain },
                },
            };
        }
        for (self.stack.items) |ancestor| {
            const same_path = if (case_sensitive)
                std.mem.eql(u8, ancestor, real_path) or std.mem.eql(u8, ancestor, config_path)
            else
                std.ascii.eqlIgnoreCase(ancestor, real_path) or std.ascii.eqlIgnoreCase(ancestor, config_path);
            if (same_path) {
                const chain = try formatCycleChain(self.arena, self.stack.items, real_path);
                try self.parse_diagnostics.append(self.arena, .{
                    .code = 18000,
                    .message = try std.fmt.allocPrint(self.arena, "Circularity detected while resolving configuration: {s}", .{chain}),
                });
                return .{
                    .resolution = .{
                        .config_path = config_path,
                        .failure = .{ .kind = .circular, .path = chain },
                    },
                };
            }
        }

        const file = try self.findFile(config_path) orelse return .{
            .resolution = .{
                .config_path = config_path,
                .failure = .{ .kind = .missing, .path = config_path },
            },
        };
        var own = tsconfig.parseString(self.gpa, self.arena, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .resolution = .{
                    .config_path = config_path,
                    .failure = .{ .kind = .invalid, .path = config_path },
                },
            },
        };
        own.setFilePath(config_path);
        const own_has_explicit_base = own.compiler_options.base_url != null;
        if (own.compiler_option_locations.len != 0) {
            const tagged_locations = try self.arena.alloc(tsconfig.CompilerOptionLocation, own.compiler_option_locations.len);
            for (own.compiler_option_locations, 0..) |loc, i| {
                tagged_locations[i] = loc;
                tagged_locations[i].file_path = config_path;
                tagged_locations[i].source = file;
            }
            own.compiler_option_locations = tagged_locations;
        }
        for (own.option_parse_diagnostics) |*opt_diag| {
            opt_diag.file_path = config_path;
            opt_diag.source = file;
        }
        for (own.json_parse_diagnostics) |diagnostic| {
            try self.parse_diagnostics.append(self.arena, .{ .file_path = config_path, .source = file, .code = diagnostic.code, .message = diagnostic.message, .field = "", .location = .{ .pos = diagnostic.pos, .line = diagnostic.line, .column = diagnostic.column } });
        }
        if (own.invalid_compiler_options_value) |location| {
            try self.parse_diagnostics.append(self.arena, .{ .file_path = config_path, .source = file, .code = 1328, .message = "Property value can only be string literal, numeric literal, 'true', 'false', 'null', object literal or array literal.", .location = location });
        }
        // A root config recovers its own parsed properties. An extended
        // config with syntax errors contributes diagnostics only, matching
        // the SDK's getExtendedConfig boundary before option conversion.
        if (self.stack.items.len != 0 and own.json_parse_diagnostics.len != 0) {
            var empty = tsconfig.parseString(self.gpa, self.arena, "{}") catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => unreachable, // The literal empty object is always valid.
            };
            empty.setFilePath(config_path);
            return .{ .resolution = .{ .config = empty, .config_path = config_path } };
        }
        try normalizeOwnPathOptions(self.arena, &own, config_path);
        if (own.compiler_options.paths != null) {
            own.paths_base_path = try self.arena.dupe(u8, dirname(config_path));
        }

        try self.stack.append(self.gpa, real_path);
        defer _ = self.stack.pop();

        var inherited: ?tsconfig.TsConfig = null;
        var inherited_has_explicit_base = false;
        var failure: ?Failure = null;
        for (own.extends, 0..) |specifier, ext_idx| {
            if (specifier.len == 0) continue;
            const extended_path = try self.resolveExtendsPath(config_path, specifier) orelse {
                if (isDirectJsonExtendsPath(specifier)) {
                    const missing_json_path = if (std.fs.path.isAbsolute(specifier))
                        try canonicalPath(self.arena, specifier)
                    else
                        try slash_path.resolve(self.arena, &.{ dirname(config_path), specifier });
                    try self.parse_diagnostics.append(self.arena, .{
                        .code = 5083,
                        .message = try std.fmt.allocPrint(self.arena, "Cannot read file '{s}'.", .{missing_json_path}),
                    });
                } else {
                    const ext_loc = if (ext_idx < own.extends_locations.len) own.extends_locations[ext_idx] else null;
                    try self.parse_diagnostics.append(self.arena, .{
                        .file_path = config_path,
                        .source = file,
                        .code = 6053,
                        .message = try std.fmt.allocPrint(self.arena, "File '{s}' not found.", .{specifier}),
                        .location = ext_loc,
                    });
                }
                if (failure == null) {
                    failure = .{ .kind = .missing, .path = try self.arena.dupe(u8, specifier), .containing_path = config_path };
                }
                continue;
            };
            const extended = try self.resolveFileInternal(extended_path);
            if (extended.resolution.failure != null and failure == null) {
                failure = extended.resolution.failure;
            }
            const ext_config = extended.resolution.config orelse continue;
            var rebased = try rebaseInheritedConfig(
                self.arena,
                ext_config,
                extended.resolution.config_path,
                config_path,
            );
            rebased.file_path = config_path;
            if (extended.explicit_base_url) {
                inherited_has_explicit_base = true;
            } else if (inherited_has_explicit_base and rebased.compiler_options.base_url != null) {
                // Preserve an earlier extended config's explicit baseUrl over
                // a later extended config's synthetic paths-only origin.
                rebased.compiler_options.base_url = null;
            }
            inherited = if (inherited) |prior|
                try tsconfig.merge(self.arena, prior, rebased)
            else
                rebased;
        }

        var resolved = if (inherited) |base|
            try tsconfig.merge(self.arena, base, own)
        else
            own;
        resolved.file_path = config_path;
        const explicit_base_url = own_has_explicit_base or inherited_has_explicit_base;
        resolved.json_parse_diagnostics = own.json_parse_diagnostics;
        if (self.stack.items.len == 1) {
            try tsconfig.expandConfigDir(self.arena, &resolved, dirname(config_path));
        }
        return .{
            .resolution = .{ .config = resolved, .config_path = config_path, .failure = failure },
            .explicit_base_url = explicit_base_url,
        };
    }

    fn findFile(self: *Context, requested_path: []const u8) !?[]const u8 {
        if (self.sources.get(requested_path)) |cached| return cached;
        const source: ?[]const u8 = if (self.fs.readFile(self.arena, requested_path)) |bytes| bytes else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        try self.sources.put(self.arena, requested_path, source);
        return source;
    }

    fn resolveExtendsPath(
        self: *Context,
        containing_config: []const u8,
        specifier: []const u8,
    ) !?[]const u8 {
        if (specifier.len == 0) return null;
        if (specifier[0] == '.' or std.fs.path.isAbsolute(specifier)) {
            const base = if (std.fs.path.isAbsolute(specifier))
                try canonicalPath(self.arena, specifier)
            else
                try slash_path.resolve(self.arena, &.{ dirname(containing_config), specifier });
            return try self.firstConfigCandidate(base);
        }

        // Prefer package.json `"tsconfig"` / direct config fallback before generic
        // module resolution so `"main": "index.js"` doesn't shadow `"tsconfig"`.
        if (try self.resolvePackageConfigFallback(containing_config, specifier)) |pkg_cfg| {
            return pkg_cfg;
        }
        const package_resolution = self.package_resolver.resolve(specifier, containing_config) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound, error.Ambiguous, error.InvalidSpecifier => null,
        };
        if (package_resolution) |resolved| {
            return try canonicalPath(self.arena, resolved.path);
        }
        return null;
    }

    fn resolvePackageConfigFallback(
        self: *Context,
        containing_config: []const u8,
        specifier: []const u8,
    ) !?[]const u8 {
        const split = ts_resolver.packageNameSplit(specifier);
        if (split.name.len == 0) return null;
        var directory = dirname(containing_config);
        while (true) {
            const package_dir = try slash_path.resolve(
                self.arena,
                &.{ directory, "node_modules", split.name },
            );
            const package_json_path = try slash_path.resolve(
                self.arena,
                &.{ package_dir, "package.json" },
            );
            const package_json = try self.findFile(package_json_path);
            var exports_configured = false;
            if (package_json) |manifest| {
                var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, manifest, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (parsed) |*json| {
                    defer json.deinit();
                    if (json.value == .object) {
                        exports_configured = json.value.object.get("exports") != null;
                        if (split.subpath.len == 0) {
                            if (json.value.object.get("tsconfig")) |value| {
                                if (value == .string) {
                                    const target = try slash_path.resolve(
                                        self.arena,
                                        &.{ package_dir, value.string },
                                    );
                                    if (try self.firstConfigCandidate(target)) |found| return found;
                                }
                            }
                        }
                    }
                }
            }
            // A package exports map is authoritative. If the normal resolver
            // could not match it, do not bypass that rejection with a legacy
            // direct-file probe.
            if (!exports_configured) {
                const target = if (split.subpath.len == 0)
                    package_dir
                else
                    try slash_path.resolve(self.arena, &.{ package_dir, split.subpath });
                if (try self.firstConfigCandidate(target)) |found| return found;
            }

            if (std.mem.eql(u8, directory, "/") or directory.len == 0) break;
            const parent = dirname(directory);
            if (std.mem.eql(u8, parent, directory)) break;
            directory = parent;
        }
        return null;
    }

    fn firstConfigCandidate(self: *Context, base: []const u8) !?[]const u8 {
        if (try self.findFile(base) != null) return base;
        if (!std.mem.endsWith(u8, base, ".json")) {
            const json_path = try std.fmt.allocPrint(self.arena, "{s}.json", .{base});
            if (try self.findFile(json_path) != null) return json_path;
        }
        const directory_config = try slash_path.resolve(self.arena, &.{ base, "tsconfig.json" });
        if (try self.findFile(directory_config) != null) return directory_config;
        return null;
    }
};

/// Resolve `config_path` (absolute) and everything it extends. Returned
/// strings and config slices borrow from `arena`.
pub fn resolve(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    fs: ts_resolver.FileSystem,
    config_path: []const u8,
) !Resolution {
    const config_extensions = [_][]const u8{".json"};
    var package_resolver = ts_resolver.Resolver.init(gpa, fs, .{
        .strategy = .node16,
        .module_kind = "esnext",
        .resolve_json = true,
        .extensions = &config_extensions,
    });
    defer package_resolver.deinit();
    var context = Context{
        .gpa = gpa,
        .arena = arena,
        .fs = fs,
        .package_resolver = &package_resolver,
    };
    defer context.stack.deinit(gpa);
    var result = try context.resolveFile(config_path);
    const dependencies = try arena.alloc([]const u8, context.sources.count());
    var it = context.sources.keyIterator();
    var index: usize = 0;
    while (it.next()) |path| : (index += 1) dependencies[index] = path.*;
    std.sort.pdq([]const u8, dependencies, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.less);
    result.dependencies = dependencies;
    var loaded: std.ArrayListUnmanaged([]const u8) = .empty;
    for (dependencies) |path| if (context.sources.get(path).? != null) try loaded.append(arena, path);
    result.loaded_dependencies = try loaded.toOwnedSlice(arena);
    if (result.config) |*config| {
        var inherited_diagnostics: std.ArrayListUnmanaged(tsconfig.ValidationDiagnostic) = .empty;
        for (context.parse_diagnostics.items) |diagnostic| {
            const is_extends_resolution_diag = diagnostic.code == 6053 or diagnostic.code == 5083 or diagnostic.code == 18000;
            if (is_extends_resolution_diag or !std.mem.eql(u8, diagnostic.file_path, result.config_path)) {
                try inherited_diagnostics.append(arena, diagnostic);
            }
        }
        config.inherited_parse_diagnostics = try inherited_diagnostics.toOwnedSlice(arena);
    }
    return result;
}

fn isDirectJsonExtendsPath(specifier: []const u8) bool {
    if (specifier.len == 0) return false;
    if (specifier[0] != '.' and !std.fs.path.isAbsolute(specifier)) return false;
    if (std.mem.endsWith(u8, specifier, "/")) return false;
    return std.mem.endsWith(u8, specifier, ".json");
}

fn formatCycleChain(arena: std.mem.Allocator, stack: []const []const u8, closing_path: []const u8) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(arena);
    for (stack) |entry| {
        try buf.appendSlice(arena, entry);
        try buf.appendSlice(arena, " -> ");
    }
    try buf.appendSlice(arena, closing_path);
    return buf.toOwnedSlice(arena);
}

pub fn formatFailure(gpa: std.mem.Allocator, failure: Failure) ![]u8 {
    return switch (failure.kind) {
        .missing => if (isDirectJsonExtendsPath(failure.path) and failure.containing_path.len != 0) blk: {
            const missing_json_path = if (std.fs.path.isAbsolute(failure.path))
                try canonicalPath(gpa, failure.path)
            else
                try slash_path.resolve(gpa, &.{ dirname(failure.containing_path), failure.path });
            defer gpa.free(missing_json_path);
            break :blk std.fmt.allocPrint(gpa, "error TS5083: Cannot read file '{s}'.", .{missing_json_path});
        } else std.fmt.allocPrint(gpa, "error TS6053: File '{s}' not found.", .{failure.path}),
        .circular => std.fmt.allocPrint(gpa, "error TS18000: Circularity detected while resolving configuration: {s}", .{failure.path}),
        .invalid => std.fmt.allocPrint(gpa, "error TS5083: Cannot read file '{s}'.", .{failure.path}),
    };
}

fn normalizeOwnPathOptions(
    arena: std.mem.Allocator,
    config: *tsconfig.TsConfig,
    config_path: []const u8,
) !void {
    if (config.compiler_options.base_url) |base_url| {
        config.compiler_options.base_url = try resolveFromConfig(arena, config_path, base_url);
    }
}

fn rebaseInheritedConfig(
    arena: std.mem.Allocator,
    base: tsconfig.TsConfig,
    base_path: []const u8,
    child_path: []const u8,
) !tsconfig.TsConfig {
    var rebased = base;
    if (base.files) |specs| rebased.files = try rebaseSpecs(arena, specs, base_path, child_path);
    if (base.include) |specs| rebased.include = try rebaseSpecs(arena, specs, base_path, child_path);
    if (base.exclude) |specs| rebased.exclude = try rebaseSpecs(arena, specs, base_path, child_path);

    inline for (.{ "out_dir", "declaration_dir", "root_dir", "ts_buildinfo_file" }) |field_name| {
        if (@field(base.compiler_options, field_name)) |value| {
            @field(rebased.compiler_options, field_name) = try rebasePathOption(
                arena,
                value,
                base_path,
                child_path,
            );
        }
    }
    if (base.compiler_options.root_dirs) |paths| {
        rebased.compiler_options.root_dirs = try rebasePathOptions(arena, paths, base_path, child_path);
    }
    if (base.compiler_options.type_roots) |paths| {
        rebased.compiler_options.type_roots = try rebasePathOptions(arena, paths, base_path, child_path);
    }
    // `baseUrl` is normalized to an absolute virtual path when each config is
    // parsed, so it already preserves the declaring config's directory.
    return rebased;
}

fn rebaseSpecs(
    arena: std.mem.Allocator,
    specs: []const []const u8,
    base_path: []const u8,
    child_path: []const u8,
) ![][]const u8 {
    const out = try arena.alloc([]const u8, specs.len);
    for (specs, 0..) |spec, index| {
        out[index] = try rebasePathOption(arena, spec, base_path, child_path);
    }
    return out;
}

fn rebasePathOptions(
    arena: std.mem.Allocator,
    paths: []const []const u8,
    base_path: []const u8,
    child_path: []const u8,
) ![][]const u8 {
    return rebaseSpecs(arena, paths, base_path, child_path);
}

fn rebasePathOption(
    arena: std.mem.Allocator,
    value: []const u8,
    base_path: []const u8,
    child_path: []const u8,
) ![]const u8 {
    if (tsconfig.startsWithConfigDir(value) or std.fs.path.isAbsolute(value)) return value;
    const absolute = try slash_path.resolve(arena, &.{ dirname(base_path), value });
    return slash_path.relative(arena, "/", dirname(child_path), absolute);
}

fn resolveFromConfig(
    arena: std.mem.Allocator,
    config_path: []const u8,
    value: []const u8,
) ![]const u8 {
    // Keep `${configDir}` unexpanded until root config finishes merging.
    if (tsconfig.startsWithConfigDir(value) or std.fs.path.isAbsolute(value)) return value;
    return slash_path.resolve(arena, &.{ dirname(config_path), value });
}

pub fn canonicalPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return slash_path.resolve(arena, &.{path});
    return slash_path.resolve(arena, &.{ "/", path });
}

fn dirname(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "/";
    if (slash == 0) return "/";
    // The root of a Windows drive needs its slash: `C:` is the drive's current directory.
    if (builtin.os.tag == .windows and slash == 2 and path[1] == ':') return path[0..3];
    return path[0..slash];
}

test "config_graph: child paths without baseUrl resolve relative to child dir, not parent synthetic paths base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer fs.deinit();

    // Case 1: Parent has paths without baseUrl; child extends parent and declares its own paths without baseUrl.
    try fs.addFile("/repo/tsconfig.json",
        \\{"compilerOptions":{"paths":{"@pkg/core":["./packages/core/src"]}}}
    );
    try fs.addFile("/repo/packages/app/tsconfig.json",
        \\{"extends":"../../tsconfig.json","compilerOptions":{"paths":{"@pkg/core":["../core/src"]}}}
    );
    const child_own = try resolve(std.testing.allocator, arena.allocator(), fs.fs(), "/repo/packages/app/tsconfig.json");
    try std.testing.expect(child_own.failure == null);
    const cfg1 = child_own.config orelse return error.TestExpectedSome;
    try std.testing.expectEqual(@as(?[]const u8, null), cfg1.compiler_options.base_url);
    try std.testing.expectEqualStrings("/repo/packages/app", cfg1.paths_base_path.?);
    try std.testing.expectEqualStrings("../core/src", cfg1.compiler_options.paths.?.substitutions[0][0]);

    // Case 2: Child extends parent with paths (no baseUrl) and does NOT override paths -> keeps parent dir.
    try fs.addFile("/repo/packages/inherit/tsconfig.json",
        \\{"extends":"../../tsconfig.json","compilerOptions":{"noEmit":true}}
    );
    const child_inherit = try resolve(std.testing.allocator, arena.allocator(), fs.fs(), "/repo/packages/inherit/tsconfig.json");
    try std.testing.expect(child_inherit.failure == null);
    const cfg2 = child_inherit.config orelse return error.TestExpectedSome;
    try std.testing.expectEqual(@as(?[]const u8, null), cfg2.compiler_options.base_url);
    try std.testing.expectEqualStrings("/repo", cfg2.paths_base_path.?);

    // Case 3: Parent has explicit baseUrl; child declares its own paths without baseUrl -> preserves parent explicit baseUrl.
    try fs.addFile("/repo/base-explicit/tsconfig.json",
        \\{"compilerOptions":{"baseUrl":".","paths":{"@pkg/core":["./root-core/src"]}}}
    );
    try fs.addFile("/repo/base-explicit/sub/tsconfig.json",
        \\{"extends":"../tsconfig.json","compilerOptions":{"paths":{"@pkg/core":["./alt-core/src"]}}}
    );
    const child_explicit = try resolve(std.testing.allocator, arena.allocator(), fs.fs(), "/repo/base-explicit/sub/tsconfig.json");
    try std.testing.expect(child_explicit.failure == null);
    const cfg3 = child_explicit.config orelse return error.TestExpectedSome;
    try std.testing.expectEqualStrings("/repo/base-explicit", cfg3.compiler_options.base_url.?);
}

test "config graph: inherited build info path keeps its declaring directory" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tsconfig.parseString(std.testing.allocator, arena,
        \\{"compilerOptions":{"tsBuildInfoFile":"cache/base.tsbuildinfo","outDir":"../output","rootDir":"../app"}}
    );
    const rebased = try rebaseInheritedConfig(arena, base, "/repo/settings/base.json", "/repo/app/tsconfig.json");
    try std.testing.expectEqualStrings("../settings/cache/base.tsbuildinfo", rebased.compiler_options.ts_buildinfo_file.?);
    try std.testing.expectEqualStrings("../output", rebased.compiler_options.out_dir.?);
    try std.testing.expectEqualStrings("", rebased.compiler_options.root_dir.?);
    const absolute = try tsconfig.parseString(std.testing.allocator, arena,
        \\{"compilerOptions":{"tsBuildInfoFile":"/cache/state.tsbuildinfo"}}
    );
    const kept = try rebaseInheritedConfig(arena, absolute, "/repo/settings/base.json", "/repo/app/tsconfig.json");
    try std.testing.expectEqualStrings("/cache/state.tsbuildinfo", kept.compiler_options.ts_buildinfo_file.?);
}

test "config graph: watch dependencies retain missing probes and inherited parse locations" {
    const T = std.testing;
    var fs = ts_resolver.VirtualFs.init(T.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/tsconfig.json", "{\"extends\":\"./base.json\",\"compilerOptions\":{\"incremental\":true},\"files\":[\"main.ts\"]}");
    {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const missing = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/tsconfig.json");
        try T.expectEqual(Failure.Kind.missing, missing.failure.?.kind);
        try T.expectEqual(@as(?bool, true), missing.config.?.compiler_options.incremental);
        var found_base = false;
        for (missing.dependencies) |path| if (std.mem.eql(u8, path, "/repo/base.json")) {
            found_base = true;
        };
        try T.expect(found_base);
    }
    try fs.addFile("/repo/base.json", "{\"compilerOptions\": ");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const recovered = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/tsconfig.json");
    try T.expect(recovered.failure == null);
    try T.expectEqual(@as(usize, 2), recovered.loaded_dependencies.len);
    const cfg = recovered.config.?;
    try T.expect(cfg.invalid_compiler_options_location == null);
    try T.expectEqual(@as(usize, 3), cfg.inherited_parse_diagnostics.len);
    for (cfg.inherited_parse_diagnostics) |diagnostic| try T.expectEqualStrings("/repo/base.json", diagnostic.file_path);
    try fs.addFile("/repo/base.json", "{\"compilerOptions\":{\"noEmit\":true}");
    const partial = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/tsconfig.json");
    try T.expect(partial.config.?.compiler_options.no_emit == null);
    try T.expectEqual(@as(usize, 1), partial.config.?.inherited_parse_diagnostics.len);
}

fn testConfigDependencyAllocationFailures(gpa: std.mem.Allocator, fs: ts_resolver.FileSystem) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const result = try resolve(gpa, arena.allocator(), fs, "/repo/tsconfig.json");
    try std.testing.expect(result.failure == null);
    try std.testing.expectEqual(@as(usize, 2), result.loaded_dependencies.len);
}

test "config graph: dependency capture releases partial allocations" {
    var fs = ts_resolver.VirtualFs.init(std.testing.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/tsconfig.json", "{\"extends\":\"./base.json\"}");
    try fs.addFile("/repo/base.json", "{\"compilerOptions\":{\"noEmitOnError\":true}}");
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testConfigDependencyAllocationFailures, .{fs.fs()});
}

fn testCyclicAndMissingExtendsAllocationFailures(gpa: std.mem.Allocator, fs: ts_resolver.FileSystem) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const res = try resolve(gpa, arena.allocator(), fs, "/repo/tsconfig.json");
    try std.testing.expectEqual(Failure.Kind.circular, res.failure.?.kind);
    try std.testing.expect(res.config != null);
    try std.testing.expectEqual(@as(?bool, true), res.config.?.compiler_options.declaration);
    try std.testing.expectEqual(@as(usize, 3), res.config.?.inherited_parse_diagnostics.len);
}

test "config graph: cyclic and missing array extends recover config options and release OOM allocations" {
    const T = std.testing;
    var fs = ts_resolver.VirtualFs.init(T.allocator);
    defer fs.deinit();
    try fs.addFile(
        "/repo/tsconfig.json",
        "{\n  \"extends\": [\"./ok.json\", \"./a.json\", \"./missing.json\", \"./missing\"],\n  \"compilerOptions\": { \"strict\": true }\n}",
    );
    try fs.addFile(
        "/repo/pkg.json",
        "{\n  \"extends\": [\"./ok.json\", \"@missing/pkg/base.json\"],\n  \"compilerOptions\": { \"strict\": true }\n}",
    );
    try fs.addFile("/repo/ok.json", "{\"compilerOptions\":{\"declaration\":true}}");
    try fs.addFile("/repo/a.json", "{\"extends\":\"./b.json\"}");
    try fs.addFile("/repo/b.json", "{\"extends\":\"./a.json\"}");

    {
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const res = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/tsconfig.json");
        try T.expectEqual(Failure.Kind.circular, res.failure.?.kind);
        try T.expectEqualStrings("/repo/tsconfig.json -> /repo/a.json -> /repo/b.json -> /repo/a.json", res.failure.?.path);
        const cfg = res.config.?;
        try T.expectEqual(@as(?bool, true), cfg.compiler_options.declaration);
        try T.expectEqual(@as(?bool, true), cfg.compiler_options.strict);
        try T.expectEqual(@as(usize, 3), cfg.inherited_parse_diagnostics.len);
        try T.expectEqual(@as(u32, 18000), cfg.inherited_parse_diagnostics[0].code);
        try T.expectEqualStrings(
            "Circularity detected while resolving configuration: /repo/tsconfig.json -> /repo/a.json -> /repo/b.json -> /repo/a.json",
            cfg.inherited_parse_diagnostics[0].message,
        );
        try T.expectEqual(@as(u32, 5083), cfg.inherited_parse_diagnostics[1].code);
        try T.expectEqualStrings("Cannot read file '/repo/missing.json'.", cfg.inherited_parse_diagnostics[1].message);
        try T.expectEqual(@as(u32, 6053), cfg.inherited_parse_diagnostics[2].code);
        try T.expectEqualStrings("File './missing' not found.", cfg.inherited_parse_diagnostics[2].message);
        try T.expectEqualStrings("/repo/tsconfig.json", cfg.inherited_parse_diagnostics[2].file_path);
        try T.expectEqual(@as(u32, 2), cfg.inherited_parse_diagnostics[2].location.?.line);

        const pkg_res = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/pkg.json");
        try T.expectEqual(@as(usize, 1), pkg_res.config.?.inherited_parse_diagnostics.len);
        try T.expectEqual(@as(u32, 6053), pkg_res.config.?.inherited_parse_diagnostics[0].code);
        try T.expectEqualStrings("File '@missing/pkg/base.json' not found.", pkg_res.config.?.inherited_parse_diagnostics[0].message);
        try T.expectEqualStrings("/repo/pkg.json", pkg_res.config.?.inherited_parse_diagnostics[0].file_path);
        try T.expectEqual(@as(u32, 2), pkg_res.config.?.inherited_parse_diagnostics[0].location.?.line);
    }

    var check_gpa: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(check_gpa.deinit() == .ok);
    try std.testing.checkAllAllocationFailures(check_gpa.allocator(), testCyclicAndMissingExtendsAllocationFailures, .{fs.fs()});
}

test "config graph: relative .json missing extends reports TS5083 while extensionless reports located TS6053" {
    const T = std.testing;
    var fs = ts_resolver.VirtualFs.init(T.allocator);
    defer fs.deinit();
    try fs.addFile("/repo/with-json.json", "{\n  \"extends\": \"./missing.json\"\n}");
    try fs.addFile("/repo/without-json.json", "{\n  \"extends\": \"./missing\"\n}");

    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const with_json = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/with-json.json");
    try T.expectEqual(@as(usize, 1), with_json.config.?.inherited_parse_diagnostics.len);
    try T.expectEqual(@as(u32, 5083), with_json.config.?.inherited_parse_diagnostics[0].code);
    try T.expectEqualStrings("Cannot read file '/repo/missing.json'.", with_json.config.?.inherited_parse_diagnostics[0].message);
    try T.expect(with_json.config.?.inherited_parse_diagnostics[0].location == null);

    const without_json = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/without-json.json");
    try T.expectEqual(@as(usize, 1), without_json.config.?.inherited_parse_diagnostics.len);
    try T.expectEqual(@as(u32, 6053), without_json.config.?.inherited_parse_diagnostics[0].code);
    try T.expectEqualStrings("File './missing' not found.", without_json.config.?.inherited_parse_diagnostics[0].message);
    try T.expectEqual(@as(u32, 2), without_json.config.?.inherited_parse_diagnostics[0].location.?.line);
}

test "config graph: inherited paths keep paths_base_path without fabricating baseUrl and expand configDir" {
    const T = std.testing;
    var fs = ts_resolver.VirtualFs.init(T.allocator);
    defer fs.deinit();
    try fs.addFile(
        "/repo/configs/base.json",
        "{\"compilerOptions\":{\"paths\":{\"@lib/*\":[\"../real/*\"]}}}",
    );
    try fs.addFile(
        "/repo/tsconfig.json",
        "{\"extends\":\"./configs/base.json\",\"compilerOptions\":{\"strict\":true}}",
    );
    try fs.addFile(
        "/repo/shared/grand.json",
        "{\"compilerOptions\":{\"rootDir\":\"${configDir}/src\",\"outDir\":\"${configDir}/dist\",\"paths\":{\"@app/*\":[\"${configDir}/src/*\"]}},\"include\":[\"${configDir}/src/**/*\"]}",
    );
    try fs.addFile("/repo/configs/mid.json", "{\"extends\":\"../shared/grand.json\"}");
    try fs.addFile("/repo/app.json", "{\"extends\":\"./configs/mid.json\"}");

    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();

    const inherited = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/tsconfig.json");
    const cfg = inherited.config.?;
    try T.expectEqual(@as(?[]const u8, null), cfg.compiler_options.base_url);
    try T.expectEqualStrings("/repo/configs", cfg.paths_base_path.?);
    try T.expectEqualStrings("../real/*", cfg.compiler_options.paths.?.substitutions[0][0]);

    const templated = try resolve(T.allocator, arena.allocator(), fs.fs(), "/repo/app.json");
    const tcfg = templated.config.?;
    try T.expectEqual(@as(?[]const u8, null), tcfg.compiler_options.base_url);
    try T.expectEqualStrings("./src", tcfg.compiler_options.root_dir.?);
    try T.expectEqualStrings("./dist", tcfg.compiler_options.out_dir.?);
    try T.expectEqualStrings("/repo/src/*", tcfg.compiler_options.paths.?.substitutions[0][0]);
    try T.expectEqualStrings("/repo/src/**/*", tcfg.include.?[0]);
}
