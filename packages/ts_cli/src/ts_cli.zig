//! `home tsc` CLI entry point.
//!
//! Per TS_PARITY_PLAN section 2.1. Drop-in compatible with `tsc` /
//! `tsgo` flag surface. Phase 4.5 ships the most-used flags; the
//! complete ~140-key matrix from section 2.2 fills in incrementally
//! against the typed tsconfig schema.
//!
//! Usage:
//!
//!   home tsc [files…] [options]
//!   home tsc --noEmit            # type-check only
//!   home tsc --watch              # re-emit on file change
//!   home tsc --project=tsconfig.json   # explicit config path
//!
//! Reference diagnostic statuses distinguish skipped outputs (1) from
//! generated outputs (2). Home internal failures use status 3.

const std = @import("std");
const ts_diagnostics = @import("ts_diagnostics");
const ts_driver = @import("ts_driver");
const ts_program = @import("ts_program");
const ts_resolver = @import("ts_resolver");
const tsconfig_mod = @import("tsconfig");
const options_table = @import("options_table.zig");
pub const run_check = @import("run_check.zig");
const codes = ts_diagnostics.codes;

pub const all_options = options_table.all_options;

/// Resolve explicit tsconfig roots without changing their declared order.
/// Unlike positional CLI files, relative entries belong to the config's
/// directory. Both output lists remain caller-owned, including on OOM.
pub fn appendProjectFilePaths(
    gpa: std.mem.Allocator,
    project_dir: []const u8,
    files: []const []const u8,
    inputs: *std.ArrayListUnmanaged([]const u8),
    owned: *std.ArrayListUnmanaged([]u8),
) !void {
    try inputs.ensureUnusedCapacity(gpa, files.len);
    try owned.ensureUnusedCapacity(gpa, files.len);
    for (files) |file| {
        const path = if (std.fs.path.isAbsolute(file))
            try gpa.dupe(u8, file)
        else
            try std.fs.path.resolve(gpa, &.{ project_dir, file });
        owned.appendAssumeCapacity(path);
        inputs.appendAssumeCapacity(path);
    }
}

test "CLI: explicit project roots resolve relative paths and preserve absolute paths and order" {
    var inputs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer inputs.deinit(std.testing.allocator);
    var owned: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (owned.items) |path| std.testing.allocator.free(path);
        owned.deinit(std.testing.allocator);
    }
    try appendProjectFilePaths(std.testing.allocator, "/repo/app", &.{
        "src/first.ts", "../shared/second.ts", "/external/third.ts", "./src/last.ts",
    }, &inputs, &owned);
    try std.testing.expectEqual(@as(usize, 4), owned.items.len);
    const expected = [_][]const u8{
        "/repo/app/src/first.ts", "/repo/shared/second.ts", "/external/third.ts", "/repo/app/src/last.ts",
    };
    try std.testing.expectEqual(expected.len, inputs.items.len);
    for (expected, inputs.items) |want, actual| try std.testing.expectEqualStrings(want, actual);
}

pub const ExitCode = enum(u8) {
    success = 0,
    /// Diagnostics with outputs skipped, including command-line parse errors.
    type_errors = 1,
    /// Diagnostics with outputs generated; the historical name is retained.
    config_error = 2,
    internal_error = 3,
};

/// Match the reference emit-skipped result: program diagnostics use status 1
/// when output is skipped and 2 when ordinary output is generated. Callers
/// carry the emission result, including --noEmit and blocked output, rather
/// than guessing from the presence of diagnostics alone.
pub fn diagnosticsExitCode(emit_skipped: bool) ExitCode {
    return if (emit_skipped) .type_errors else .config_error;
}

test "CLI: diagnostic exit status follows the reference emit-skipped result" {
    try std.testing.expectEqual(ExitCode.type_errors, diagnosticsExitCode(true));
    try std.testing.expectEqual(ExitCode.config_error, diagnosticsExitCode(false));
}

pub const Options = struct {
    /// Files passed positionally on the CLI.
    files: []const []const u8 = &.{},
    /// `--project` / `-p` path to a tsconfig.json.
    project: ?[]const u8 = null,
    /// `--noEmit`. Null preserves the project setting; false overrides it.
    no_emit: ?bool = null,
    /// `--noEmitOnError`. Null preserves the project setting.
    no_emit_on_error: ?bool = null,
    no_lib: ?bool = null,
    /// Borrowed comma-separated library argument; split into config-owned slices.
    lib: ?[]const u8 = null,
    no_resolve: ?bool = null,
    resolve_json_module: ?bool = null,
    /// `--skipLibCheck`. `null` means defer to tsconfig.
    skip_lib_check: ?bool = null,
    /// `--ignoreConfig`. This only suppresses config discovery when source
    /// files are also supplied; without files, tsc still loads the project.
    ignore_config: bool = false,
    /// `--watch` / `-w`.
    watch: bool = false,
    /// `--pretty` / `--no-pretty`. `null` means "auto" (TTY detect).
    pretty: ?bool = null,
    /// `--traceResolution`. Null preserves the project setting.
    trace_resolution: ?bool = null,
    /// `--listFiles`.
    list_files: bool = false,
    /// `--listFilesOnly`.
    list_files_only: bool = false,
    /// `--explainFiles`.
    explain_files: bool = false,
    /// `--showConfig`.
    show_config: bool = false,
    /// `--init`.
    init_config: bool = false,
    /// `--version` / `-v`.
    show_version: bool = false,
    /// `--help` / `-h` / `-?` / `--all`.
    show_help: bool = false,
    show_all_help: bool = false,
    /// `--strict`. Individual toggles remain nullable until option resolution.
    strict: ?bool = null,
    strict_overrides: tsconfig_mod.StrictOptionOverrides = .{},
    /// `--verbatimModuleSyntax`. Null defers to tsconfig/default false.
    verbatim_module_syntax: ?bool = null,
    /// `--isolatedModules`. Null defers to tsconfig/default false.
    isolated_modules: ?bool = null,
    /// `--allowJs`. Null means defer to tsconfig/default false.
    allow_js: ?bool = null,
    /// `--checkJs`. Null means defer to tsconfig/default false; true implies
    /// JavaScript admission when `allowJs` is otherwise unspecified.
    check_js: ?bool = null,
    /// `--target=esXXXX`.
    target: ?[]const u8 = null,
    /// `--outDir=PATH`.
    out_dir: ?[]const u8 = null,
    /// `--module=…`.
    module: ?[]const u8 = null,
    /// `--moduleResolution=…`.
    module_resolution: ?[]const u8 = null,
    /// `--jsx=…`.
    jsx: ?[]const u8 = null,
    /// `--maxNodeModuleJsDepth=N`. Null means defer to tsconfig/default zero.
    max_node_module_js_depth: ?f64 = null,
    /// `--declaration` / `-d`. `null` means defer to tsconfig.
    declaration: ?bool = null,
    /// Suppress JavaScript outputs while retaining declaration outputs.
    emit_declaration_only: ?bool = null,
    /// Explicit declaration output directory, independent of `--outDir`.
    declaration_dir: ?[]const u8 = null,
    /// `--sourceMap`. `null` means defer to tsconfig.
    source_map: ?bool = null,
    /// `--declarationMap`. `null` means defer to tsconfig. When true,
    /// emit a `.d.ts.map` (or `.d.hm.map`) alongside each `.d.ts` /
    /// `.d.hm`. Implies `--declaration` at emit time.
    declaration_map: ?bool = null,
    /// `--incremental` / `-i`. `null` means defer to tsconfig.
    incremental: ?bool = null,
    /// `--tsBuildInfoFile=PATH`. `null` means defer to tsconfig.
    ts_buildinfo_file: ?[]const u8 = null,
    /// Home-only checker controls. Optional values allow tsconfig settings to
    /// survive when the corresponding CLI flag was not supplied.
    home_options: tsconfig_mod.HomeOptions = .{},
};

test "CLI: noLib and noResolve aliases override config and compile options in both directions" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_]bool{ true, false }) |enabled| {
        for ([_][]const u8{ "--noLib", "--NOLIB", "-noLib", "--noResolve", "--NORESOLVE", "-noResolve" }) |flag| {
            const args = [_][]const u8{ flag, if (enabled) "true" else "false" };
            const opts = try parseArgs(T.allocator, &args);
            defer T.allocator.free(opts.files);
            var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
            config.compiler_options.no_lib = !enabled;
            config.compiler_options.no_resolve = !enabled;
            var compiled: ts_driver.CompileOptions = .{ .no_lib = !enabled, .no_resolve = !enabled };
            try applyConfigOverrides(T.allocator, &config, opts);
            applyCompileOptions(&compiled, opts);
            if (optionIs(flag, "--noLib")) {
                try T.expectEqual(@as(?bool, enabled), opts.no_lib);
                try T.expectEqual(@as(?bool, enabled), config.compiler_options.no_lib);
                try T.expectEqual(enabled, compiled.no_lib);
            } else {
                try T.expectEqual(@as(?bool, enabled), opts.no_resolve);
                try T.expectEqual(@as(?bool, enabled), config.compiler_options.no_resolve);
                try T.expectEqual(enabled, compiled.no_resolve);
            }
        }
    }
    try T.expectEqual(@as(?bool, null), (Options{}).no_resolve);
    try T.expectEqual(@as(?bool, null), (Options{}).no_lib);
}

test "CLI: isolatedModules boolean overrides config in both directions" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |enabled| {
        const args = [_][]const u8{ "--isolatedModules", if (enabled) "true" else "false" };
        const opts = try parseArgs(T.allocator, &args);
        defer T.allocator.free(opts.files);
        var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
        config.compiler_options.isolated_modules = !enabled;
        try applyConfigOverrides(T.allocator, &config, opts);
        var compiled = ts_driver.optionsFromConfig(&config);
        applyCompileOptions(&compiled, opts);
        try T.expectEqual(@as(?bool, enabled), opts.isolated_modules);
        try T.expectEqual(@as(?bool, enabled), config.compiler_options.isolated_modules);
        try T.expectEqual(@as(?bool, enabled), compiled.isolated_modules);
    }
    try T.expectEqual(@as(?bool, null), (Options{}).isolated_modules);
}

test "CLI: incremental and tsBuildInfoFile options override config (#1065)" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const args = [_][]const u8{ "-i", "--tsBuildInfoFile", "cache/custom.tsbuildinfo" };
    const opts = try parseArgs(T.allocator, &args);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, true), opts.incremental);
    try T.expectEqualStrings("cache/custom.tsbuildinfo", opts.ts_buildinfo_file.?);

    var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
    try applyConfigOverrides(arena.allocator(), &config, opts);
    try T.expectEqual(@as(?bool, true), config.compiler_options.incremental);
    try T.expectEqualStrings("cache/custom.tsbuildinfo", config.compiler_options.ts_buildinfo_file.?);

    const eq_args = [_][]const u8{ "--incremental", "false", "--tsBuildInfoFile=out.tsbuildinfo" };
    const eq_opts = try parseArgs(T.allocator, &eq_args);
    defer T.allocator.free(eq_opts.files);
    try T.expectEqual(@as(?bool, false), eq_opts.incremental);
    try T.expectEqualStrings("out.tsbuildinfo", eq_opts.ts_buildinfo_file.?);
}

/// Apply command-line compiler options after loading tsconfig. Command-line
/// values win, and each resolved option updates every compiler phase through
/// the driver's shared option mappers.
pub fn applyCompileOptions(compile_opts: *ts_driver.CompileOptions, opts: Options) void {
    compile_opts.strict = opts.strict;
    inline for (comptime std.meta.fieldNames(tsconfig_mod.StrictOptionOverrides)) |field| {
        if (@field(opts.strict_overrides, field)) |value| @field(compile_opts.strict_overrides, field) = value;
    }
    if (opts.verbatim_module_syntax) |value| compile_opts.verbatim_module_syntax = value;
    if (opts.isolated_modules) |value| compile_opts.isolated_modules = value;
    if (opts.no_emit) |value| compile_opts.no_emit = value;
    if (opts.no_lib) |value| compile_opts.no_lib = value;
    if (opts.no_resolve) |value| compile_opts.no_resolve = value;
    if (opts.resolve_json_module) |value| compile_opts.resolve_json_module = value;
    compile_opts.skip_lib_check = opts.skip_lib_check orelse compile_opts.skip_lib_check;
    if (opts.allow_js) |value| compile_opts.allow_js = value;
    if (opts.check_js) |value| {
        compile_opts.check_js = value;
        compile_opts.check_js_disabled = !value;
        if (value and opts.allow_js == null and compile_opts.pub_tsconfig == null) {
            compile_opts.allow_js = true;
        }
    }
    if (opts.target) |value| {
        if (tsconfig_mod.Target.fromString(value)) |target| {
            ts_driver.applyTargetOption(compile_opts, target);
        }
    }
    if (opts.module) |value| {
        if (tsconfig_mod.Module.fromString(value)) |module| {
            ts_driver.applyModuleOption(compile_opts, module);
        }
    }
    if (opts.module_resolution) |value| {
        if (tsconfig_mod.ModuleResolution.fromString(value)) |module_resolution| {
            ts_driver.applyModuleResolutionOption(compile_opts, module_resolution);
        }
    }
    if (opts.jsx) |value| {
        if (tsconfig_mod.Jsx.fromString(value)) |jsx| {
            ts_driver.applyJsxOption(compile_opts, jsx);
        }
    }
    if (opts.max_node_module_js_depth) |value| {
        compile_opts.max_node_module_js_depth = value;
    }
    if (opts.home_options.sound) |value| {
        compile_opts.home_options.sound = value;
    }
    if (opts.home_options.list_unmodeled_any) |value| {
        compile_opts.home_options.list_unmodeled_any = value;
    }
    if (opts.home_options.overload_diagnostics) |value| {
        compile_opts.home_options.overload_diagnostics = value;
    }
}

/// Merge command-line compiler options into the parsed config before any
/// Program phase consumes it. This gives validation, module resolution,
/// checking, and emit the same effective option set and CLI precedence.
pub fn applyConfigOverrides(allocator: std.mem.Allocator, config: *tsconfig_mod.TsConfig, opts: Options) error{OutOfMemory}!void {
    // Allocate before changing any config fields. The config arena owns the
    // slice; validated names use the shared map's canonical static keys.
    const libraries: ?[][]const u8 = if (opts.lib) |raw| blk: {
        var values: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer values.deinit(allocator);
        var parts = std.mem.tokenizeScalar(u8, raw, ',');
        while (parts.next()) |part| {
            const name = std.mem.trim(u8, part, " \t\r\n");
            if (name.len != 0) try values.append(allocator, ts_driver.LibrarySelection.compilerOptionName(name) orelse name);
        }
        break :blk try values.toOwnedSlice(allocator);
    } else null;
    const compiler_options = &config.compiler_options;
    if (libraries) |value| compiler_options.lib = value;
    if (opts.strict) |value| compiler_options.strict = value;
    opts.strict_overrides.apply(compiler_options);
    if (opts.verbatim_module_syntax) |value| compiler_options.verbatim_module_syntax = value;
    if (opts.isolated_modules) |value| compiler_options.isolated_modules = value;
    if (opts.allow_js) |value| compiler_options.allow_js = value;
    if (opts.check_js) |value| compiler_options.check_js = value;
    if (opts.no_emit) |value| compiler_options.no_emit = value;
    if (opts.no_emit_on_error) |value| compiler_options.no_emit_on_error = value;
    if (opts.no_lib) |value| compiler_options.no_lib = value;
    if (opts.no_resolve) |value| compiler_options.no_resolve = value;
    if (opts.resolve_json_module) |value| compiler_options.resolve_json_module = value;
    if (opts.skip_lib_check) |value| compiler_options.skip_lib_check = value;
    if (opts.pretty) |value| compiler_options.pretty = value;
    if (opts.trace_resolution) |value| compiler_options.trace_resolution = value;
    if (opts.target) |value| {
        if (tsconfig_mod.Target.fromString(value)) |target| compiler_options.target = target;
    }
    if (opts.out_dir) |value| compiler_options.out_dir = value;
    if (opts.module) |value| {
        if (tsconfig_mod.Module.fromString(value)) |module| compiler_options.module = module;
    }
    if (opts.module_resolution) |value| {
        if (tsconfig_mod.ModuleResolution.fromString(value)) |module_resolution| compiler_options.module_resolution = module_resolution;
    }
    if (opts.jsx) |value| {
        if (tsconfig_mod.Jsx.fromString(value)) |jsx| compiler_options.jsx = jsx;
    }
    if (opts.max_node_module_js_depth) |value| compiler_options.max_node_module_js_depth = value;
    if (opts.declaration) |value| compiler_options.declaration = value;
    if (opts.emit_declaration_only) |value| compiler_options.emit_declaration_only = value;
    if (opts.declaration_dir) |value| compiler_options.declaration_dir = value;
    if (opts.source_map) |value| compiler_options.source_map = value;
    if (opts.declaration_map) |value| compiler_options.declaration_map = value;
    if (opts.incremental) |value| compiler_options.incremental = value;
    if (opts.ts_buildinfo_file) |value| compiler_options.ts_buildinfo_file = value;
    if (opts.home_options.sound) |value| config.home_options.sound = value;
    if (opts.home_options.list_unmodeled_any) |value| config.home_options.list_unmodeled_any = value;
    if (opts.home_options.overload_diagnostics) |value| config.home_options.overload_diagnostics = value;
}

/// Effective JavaScript admission for command-line-only programs. Parsed
/// configs use `tsconfig.effectiveAllowJs` after `applyConfigOverrides`.
pub fn effectiveAllowJs(opts: Options) bool {
    return opts.allow_js orelse (opts.check_js orelse false);
}

pub const ParseError = error{
    OutOfMemory,
    UnknownFlag,
    MissingValue,
    ConfigOnlyOption,
    ConfigOnlyBooleanOption,
    InvalidEnumOption,
    WatchOptionTypeMismatch,
};

/// Diagnostic context captured when `parseArgs` aborts. Lets the binary
/// layer render the exact tsc message for the failure (e.g. TS6044 with
/// the canonical option name) rather than a generic `error.MissingValue`
/// string. `missing_value_option` names the flag whose argument was
/// omitted (canonical tsc name, no leading dashes); it is only
/// meaningful when `parseArgs` returns the corresponding parse error.
pub const ParseContext = struct {
    unknown_option: []const u8 = "",
    missing_value_option: []const u8 = "",
    config_only_option: []const u8 = "",
    enum_option: []const u8 = "",
    enum_allowed_values: []const u8 = "",
    watch_option: []const u8 = "",
    watch_option_type: []const u8 = "",
};

/// Parse argv (excluding the program name) into a typed Options.
pub fn parseArgs(gpa: std.mem.Allocator, args: []const []const u8) ParseError!Options {
    var ctx: ParseContext = .{};
    return parseArgsCtx(gpa, args, &ctx);
}

/// Like `parseArgs` but records failure context into `ctx`. On
/// `error.MissingValue` the offending option's canonical name is left
/// in `ctx.missing_value_option` so the caller can emit TS6044.
pub fn parseArgsCtx(gpa: std.mem.Allocator, args: []const []const u8, ctx: *ParseContext) ParseError!Options {
    var opts: Options = .{};
    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer files.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (optionIs(a, "--noEmit")) {
            opts.no_emit = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--incremental") or std.mem.eql(u8, a, "-i")) {
            opts.incremental = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--noEmitOnError")) {
            opts.no_emit_on_error = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--noLib")) {
            opts.no_lib = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--lib")) {
            i += 1;
            if (i >= args.len or (args[i].len > 0 and args[i][0] == '-')) {
                ctx.missing_value_option = "lib";
                return error.MissingValue;
            }
            var parts = std.mem.tokenizeScalar(u8, args[i], ',');
            while (parts.next()) |part| {
                const name = std.mem.trim(u8, part, " \t\r\n");
                if (name.len != 0 and ts_driver.LibrarySelection.compilerOptionName(name) == null) {
                    ctx.enum_option = "lib";
                    ctx.enum_allowed_values = ts_driver.LibrarySelection.allowed_values;
                    return error.InvalidEnumOption;
                }
            }
            opts.lib = args[i];
        } else if (optionIs(a, "--noResolve")) {
            opts.no_resolve = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--resolveJsonModule")) {
            opts.resolve_json_module = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--skipLibCheck")) {
            opts.skip_lib_check = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--ignoreConfig")) {
            opts.ignore_config = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--watch")) {
            opts.watch = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--pretty")) {
            opts.pretty = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-pretty")) {
            opts.pretty = false;
        } else if (optionIs(a, "--traceResolution")) {
            opts.trace_resolution = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-traceResolution")) {
            opts.trace_resolution = false;
        } else if (optionIs(a, "--listFiles")) {
            opts.list_files = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--listFilesOnly")) {
            opts.list_files_only = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--explainFiles")) {
            opts.explain_files = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--showConfig")) {
            opts.show_config = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--init")) {
            opts.init_config = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--version")) {
            opts.show_version = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--help")) {
            opts.show_help = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--all")) {
            opts.show_all_help = parseOptionalBooleanArg(args, &i);
        } else if (parseStrictOptionOverride(args, &i, &opts)) {
            // The shared option map preserves explicit individual values.
        } else if (optionIs(a, "--strict")) {
            opts.strict = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--verbatimModuleSyntax")) {
            opts.verbatim_module_syntax = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-verbatimModuleSyntax")) {
            opts.verbatim_module_syntax = false;
        } else if (optionIs(a, "--isolatedModules")) {
            opts.isolated_modules = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--allowJs")) {
            opts.allow_js = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--checkJs")) {
            opts.check_js = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--maxNodeModuleJsDepth")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "maxNodeModuleJsDepth";
                return error.MissingValue;
            }
            opts.max_node_module_js_depth = parseNumberOption(args[i], "maxNodeModuleJsDepth", ctx) catch
                return error.InvalidEnumOption;
        } else if (parseEqFlag(a, "--maxNodeModuleJsDepth=")) |value| {
            opts.max_node_module_js_depth = parseNumberOption(value, "maxNodeModuleJsDepth", ctx) catch
                return error.InvalidEnumOption;
        } else if (optionIs(a, "--home-sound")) {
            opts.home_options.sound = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-home-sound")) {
            opts.home_options.sound = false;
        } else if (optionIs(a, "--home-list-unmodeled-any")) {
            opts.home_options.list_unmodeled_any = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-home-list-unmodeled-any")) {
            opts.home_options.list_unmodeled_any = false;
        } else if (optionIs(a, "--home-overload-diagnostics") or optionIs(a, "--overloadDiagnosticMode")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "home-overload-diagnostics";
                return error.MissingValue;
            }
            if (std.ascii.eqlIgnoreCase(args[i], "legacy") or std.ascii.eqlIgnoreCase(args[i], "5x")) {
                opts.home_options.overload_diagnostics = .legacy_5x;
            } else if (std.ascii.eqlIgnoreCase(args[i], "native") or std.ascii.eqlIgnoreCase(args[i], "7x")) {
                opts.home_options.overload_diagnostics = .native_7x;
            } else {
                ctx.enum_option = "home-overload-diagnostics";
                ctx.enum_allowed_values = "legacy, native";
                return error.InvalidEnumOption;
            }
        } else if (parseEqFlag(a, "--home-overload-diagnostics=") orelse parseEqFlag(a, "--overloadDiagnosticMode=")) |v| {
            if (std.ascii.eqlIgnoreCase(v, "legacy") or std.ascii.eqlIgnoreCase(v, "5x")) {
                opts.home_options.overload_diagnostics = .legacy_5x;
            } else if (std.ascii.eqlIgnoreCase(v, "native") or std.ascii.eqlIgnoreCase(v, "7x")) {
                opts.home_options.overload_diagnostics = .native_7x;
            } else {
                ctx.enum_option = "home-overload-diagnostics";
                ctx.enum_allowed_values = "legacy, native";
                return error.InvalidEnumOption;
            }
        } else if (optionIs(a, "--project")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "project";
                return error.MissingValue;
            }
            opts.project = args[i];
        } else if (parseEqFlag(a, "--project=")) |v| {
            opts.project = v;
        } else if (optionIs(a, "--target")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "target";
                return error.MissingValue;
            }
            if (!tsconfig_mod.enumOptionValueIsValid("target", args[i])) {
                ctx.enum_option = "target";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("target").?;
                return error.InvalidEnumOption;
            }
            opts.target = args[i];
        } else if (parseEqFlag(a, "--target=")) |v| {
            if (!tsconfig_mod.enumOptionValueIsValid("target", v)) {
                ctx.enum_option = "target";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("target").?;
                return error.InvalidEnumOption;
            }
            opts.target = v;
        } else if (parseEqFlag(a, "--outDir=")) |v| {
            opts.out_dir = v;
        } else if (optionIs(a, "--outDir")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "outDir";
                return error.MissingValue;
            }
            opts.out_dir = args[i];
        } else if (parseEqFlag(a, "--tsBuildInfoFile=")) |v| {
            opts.ts_buildinfo_file = v;
        } else if (optionIs(a, "--tsBuildInfoFile")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "tsBuildInfoFile";
                return error.MissingValue;
            }
            opts.ts_buildinfo_file = args[i];
        } else if (parseEqFlag(a, "--module=")) |v| {
            if (!tsconfig_mod.enumOptionValueIsValid("module", v)) {
                ctx.enum_option = "module";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("module").?;
                return error.InvalidEnumOption;
            }
            opts.module = v;
        } else if (optionIs(a, "--module")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "module";
                return error.MissingValue;
            }
            if (!tsconfig_mod.enumOptionValueIsValid("module", args[i])) {
                ctx.enum_option = "module";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("module").?;
                return error.InvalidEnumOption;
            }
            opts.module = args[i];
        } else if (parseEqFlag(a, "--jsx=")) |v| {
            if (!tsconfig_mod.enumOptionValueIsValid("jsx", v)) {
                ctx.enum_option = "jsx";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("jsx").?;
                return error.InvalidEnumOption;
            }
            opts.jsx = v;
        } else if (parseEqFlag(a, "--moduleResolution=")) |v| {
            if (!tsconfig_mod.enumOptionValueIsValid("moduleResolution", v)) {
                ctx.enum_option = "moduleResolution";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("moduleResolution").?;
                return error.InvalidEnumOption;
            }
            opts.module_resolution = v;
        } else if (optionIs(a, "--moduleResolution")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "moduleResolution";
                return error.MissingValue;
            }
            if (!tsconfig_mod.enumOptionValueIsValid("moduleResolution", args[i])) {
                ctx.enum_option = "moduleResolution";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("moduleResolution").?;
                return error.InvalidEnumOption;
            }
            opts.module_resolution = args[i];
        } else if (optionIs(a, "--jsx")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "jsx";
                return error.MissingValue;
            }
            if (!tsconfig_mod.enumOptionValueIsValid("jsx", args[i])) {
                ctx.enum_option = "jsx";
                ctx.enum_allowed_values = tsconfig_mod.enumOptionAllowedValues("jsx").?;
                return error.InvalidEnumOption;
            }
            opts.jsx = args[i];
        } else if (configOnlyBooleanOptionName(a)) |name| {
            i += 1;
            if (i >= args.len or !(std.mem.eql(u8, args[i], "false") or std.mem.eql(u8, args[i], "null"))) {
                ctx.config_only_option = name;
                return error.ConfigOnlyBooleanOption;
            }
        } else if (optionIs(a, "--paths")) {
            i += 1;
            if (i >= args.len or !std.mem.eql(u8, args[i], "null")) {
                ctx.config_only_option = "paths";
                return error.ConfigOnlyOption;
            }
        } else if (optionIs(a, "--rootDirs")) {
            i += 1;
            if (i >= args.len or !std.mem.eql(u8, args[i], "null")) {
                ctx.config_only_option = "rootDirs";
                return error.ConfigOnlyOption;
            }
        } else if (optionIs(a, "--declaration")) {
            opts.declaration = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--emitDeclarationOnly")) {
            opts.emit_declaration_only = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--declarationDir")) {
            i += 1;
            if (i >= args.len) {
                ctx.missing_value_option = "declarationDir";
                return error.MissingValue;
            }
            opts.declaration_dir = args[i];
        } else if (parseEqFlag(a, "--declarationDir=")) |value| {
            opts.declaration_dir = value;
        } else if (optionIs(a, "--no-declaration")) {
            opts.declaration = false;
        } else if (optionIs(a, "--sourceMap")) {
            opts.source_map = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-sourceMap")) {
            opts.source_map = false;
        } else if (optionIs(a, "--declarationMap")) {
            opts.declaration_map = parseOptionalBooleanArg(args, &i);
        } else if (optionIs(a, "--no-declarationMap")) {
            opts.declaration_map = false;
        } else if (watchOptionFromFlag(a)) |watch| {
            try parseWatchOptionArg(args, &i, watch, ctx);
        } else if (a.len > 0 and a[0] == '-') {
            const name = if (std.mem.startsWith(u8, a, "--")) a[2..] else a[1..];
            const declaration = compilerOptionDeclaration(name) orelse {
                ctx.unknown_option = a;
                return error.UnknownFlag;
            };
            // Options not yet represented by typed fields retain their
            // existing behavior, but the registry owns their argument arity.
            if (std.mem.eql(u8, declaration.kind, "boolean")) {
                _ = parseOptionalBooleanArg(args, &i);
            } else {
                if (i + 1 >= args.len) {
                    ctx.missing_value_option = declaration.name;
                    return error.MissingValue;
                }
                i += 1;
            }
        } else {
            try files.append(gpa, a);
        }
    }
    opts.files = try files.toOwnedSlice(gpa);
    return opts;
}

fn parseStrictOptionOverride(args: []const []const u8, index: *usize, opts: *Options) bool {
    inline for (tsconfig_mod.strict_option_fields) |option| {
        if (optionIs(args[index.*], "--" ++ option.name)) {
            @field(opts.strict_overrides, option.field) = parseOptionalBooleanArg(args, index);
            return true;
        }
    }
    return false;
}

test "CLI: individual strict options retain both values for configured and standalone hosts" {
    inline for (tsconfig_mod.strict_option_fields) |option| {
        for ([_]bool{ false, true }) |enabled| {
            const args = [_][]const u8{ "--" ++ option.name, if (enabled) "true" else "false", "entry.ts" };
            const opts = try parseArgs(T.allocator, &args);
            defer T.allocator.free(opts.files);
            try T.expectEqual(@as(?bool, enabled), @field(opts.strict_overrides, option.field));
            try T.expectEqualStrings("entry.ts", opts.files[0]);
            var arena = std.heap.ArenaAllocator.init(T.allocator);
            defer arena.deinit();
            var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
            @field(cfg.compiler_options, option.field) = !enabled;
            try applyConfigOverrides(T.allocator, &cfg, opts);
            try T.expectEqual(@as(?bool, enabled), @field(cfg.compiler_options, option.field));
            var compiled: ts_driver.CompileOptions = .{};
            applyCompileOptions(&compiled, opts);
            try T.expectEqual(@as(?bool, enabled), @field(compiled.strict_overrides, option.field));
        }
    }
}

/// Resolve supported option identities through the generated declarations.
/// Values and positional paths remain borrowed from the original argv: only
/// the flag name is case-insensitive and permits either one or two dashes.
pub fn optionIs(flag: []const u8, canonical_flag: []const u8) bool {
    if (flag.len == 0 or flag[0] != '-') return false;
    std.debug.assert(std.mem.startsWith(u8, canonical_flag, "--"));
    const prefix_length: usize = if (flag.len > 1 and flag[1] == '-') 2 else 1;
    const name = flag[prefix_length..];
    const canonical_name = canonical_flag[2..];
    if (std.ascii.eqlIgnoreCase(name, canonical_name)) return true;
    for (all_options) |decl| {
        if (decl.short.len != 0 and std.mem.eql(u8, decl.name, canonical_name) and
            std.ascii.eqlIgnoreCase(name, decl.short)) return true;
    }
    return false;
}

fn parseEqFlag(a: []const u8, prefix: []const u8) ?[]const u8 {
    const equals = std.mem.indexOfScalar(u8, a, '=') orelse return null;
    if (optionIs(a[0..equals], prefix[0 .. prefix.len - 1])) return a[equals + 1 ..];
    return null;
}

fn parseNumberOption(value: []const u8, option: []const u8, ctx: *ParseContext) error{InvalidNumber}!f64 {
    const number = std.fmt.parseFloat(f64, value) catch {
        ctx.enum_option = option;
        ctx.enum_allowed_values = "number";
        return error.InvalidNumber;
    };
    if (!std.math.isFinite(number)) {
        ctx.enum_option = option;
        ctx.enum_allowed_values = "number";
        return error.InvalidNumber;
    }
    return number;
}

/// TypeScript boolean options default to true when present, but consume an
/// immediately following `true` or `false` value. Other following arguments
/// remain positional inputs.
fn parseOptionalBooleanArg(args: []const []const u8, index: *usize) bool {
    if (index.* + 1 >= args.len) return true;
    const next = args[index.* + 1];
    if (std.mem.eql(u8, next, "true")) {
        index.* += 1;
        return true;
    }
    if (std.mem.eql(u8, next, "false")) {
        index.* += 1;
        return false;
    }
    return true;
}

fn configOnlyBooleanOptionName(a: []const u8) ?[]const u8 {
    if (optionIs(a, "--composite")) return "composite";
    if (optionIs(a, "--disableSourceOfProjectReferenceRedirect")) return "disableSourceOfProjectReferenceRedirect";
    if (optionIs(a, "--disableSolutionSearching")) return "disableSolutionSearching";
    if (optionIs(a, "--disableReferencedProjectLoad")) return "disableReferencedProjectLoad";
    return null;
}

const WatchOptionKind = enum { number, string, boolean, array };

const WatchOption = struct {
    name: []const u8,
    kind: WatchOptionKind,
    value: ?[]const u8 = null,
};

fn watchOptionFromFlag(flag: []const u8) ?WatchOption {
    if (flag.len == 0 or flag[0] != '-') return null;
    const prefix_length: usize = if (flag.len > 1 and flag[1] == '-') 2 else 1;
    var name = flag[prefix_length..];
    var value: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, name, '=')) |eq| {
        value = name[eq + 1 ..];
        name = name[0..eq];
    }
    const declarations = [_]struct { name: []const u8, kind: WatchOptionKind }{
        .{ .name = "watchInterval", .kind = .number },
        .{ .name = "watchFile", .kind = .string },
        .{ .name = "watchDirectory", .kind = .string },
        .{ .name = "fallbackPolling", .kind = .string },
        .{ .name = "synchronousWatchDirectory", .kind = .boolean },
        .{ .name = "excludeDirectories", .kind = .array },
        .{ .name = "excludeFiles", .kind = .array },
    };
    for (declarations) |decl| {
        if (std.ascii.eqlIgnoreCase(name, decl.name)) return .{ .name = decl.name, .kind = decl.kind, .value = value };
    }
    return null;
}

fn parseWatchOptionArg(
    args: []const []const u8,
    index: *usize,
    watch: WatchOption,
    ctx: *ParseContext,
) ParseError!void {
    const value: ?[]const u8 = watch.value orelse blk: {
        if (watch.kind == .boolean) {
            if (index.* + 1 < args.len and
                (std.mem.eql(u8, args[index.* + 1], "true") or
                    std.mem.eql(u8, args[index.* + 1], "false") or
                    std.mem.eql(u8, args[index.* + 1], "null")))
            {
                index.* += 1;
            }
            return;
        }
        if (index.* + 1 >= args.len) {
            ctx.watch_option = watch.name;
            ctx.watch_option_type = watchOptionValueTypeText(watch);
            return error.WatchOptionTypeMismatch;
        }
        index.* += 1;
        break :blk args[index.*];
    };
    if (std.mem.eql(u8, value.?, "null")) return;
    switch (watch.kind) {
        .number => {
            _ = std.fmt.parseInt(i64, value.?, 10) catch {
                ctx.watch_option = watch.name;
                ctx.watch_option_type = "number";
                return error.WatchOptionTypeMismatch;
            };
        },
        .string => {},
        .boolean => {
            if (!std.mem.eql(u8, value.?, "true") and !std.mem.eql(u8, value.?, "false")) {
                ctx.watch_option = watch.name;
                ctx.watch_option_type = "boolean";
                return error.WatchOptionTypeMismatch;
            }
        },
        .array => {},
    }
}

fn watchOptionValueTypeText(watch: WatchOption) []const u8 {
    return switch (watch.kind) {
        .number => "number",
        .string => "string",
        .boolean => "boolean",
        .array => "Array",
    };
}

pub const helpText: []const u8 =
    \\Usage: home tsc [files...] [options]
    \\
    \\Options:
    \\  --project, -p <path>   Compile the project at <path>/tsconfig.json
    \\  --noEmit               Type-check only; do not write output files
    \\  --watch, -w            Watch input files for changes and recompile
    \\  --target <es*>         Target ES version (default es2024)
    \\  --module <kind>        Module form (commonjs / es2022 / nodenext / preserve)
    \\  --outDir <dir>         Output directory for emitted files
    \\  --jsx <mode>           JSX mode (preserve / react / react-jsx / react-jsxdev)
    \\  --sourceMap            Emit a `.js.map` source map alongside each `.js`
    \\  --declarationMap       Emit a `.d.ts.map` / `.d.hm.map` alongside each declaration
    \\  --strict               Enable all --strictXxx options
    \\  --pretty / --no-pretty Force-toggle ANSI-colored diagnostics
    \\  --listFiles            Print all included files and exit
    \\  --listFilesOnly        Same as --listFiles but stops before emit
    \\  --showConfig           Print the resolved tsconfig as JSON
    \\  --init                 Write a default tsconfig.json
    \\  --version, -v          Print version
    \\  --help, -h             Print this help
    \\  --all                  Print every flag including advanced
    \\
;

pub const versionText: []const u8 = blk: {
    const code: u32 = 6029;
    _ = code;
    break :blk "Version 0.1.0";
};

/// Render `home tsc --help` (or `--all`) from the compiler-options table.
///
/// Faithful to tsc: each option's one-line description and its grouping
/// category header are pulled from the diagnostic catalogue (the same
/// `TSxxxx` messages tsc keys its `--help` text to) rather than from
/// hand-written prose. The default view lists only the
/// `ShowInSimplifiedHelpView` options; `--all` lists every option grouped
/// under its category. Caller frees the returned buffer.
pub fn renderHelp(gpa: std.mem.Allocator, all: bool) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(gpa);

    const tsc_header_code: u32 = 6922;
    if (codes.lookup(tsc_header_code)) |ci| {
        try buf.appendSlice(gpa, ci.message);
        try buf.appendSlice(gpa, " - ");
        try buf.appendSlice(gpa, versionText);
        try buf.appendSlice(gpa, "\n\n");
    }
    try buf.appendSlice(gpa, "Usage: home tsc [files...] [options]\n\n");

    if (all) {
        const all_options_code: u32 = 6917;
        const watch_options_code: u32 = 6918;
        const build_options_code: u32 = 6919;
        const watch_intro_code: u32 = 6914;
        const build_intro_code: u32 = 6915;
        const learn_more_code: u32 = 6913;
        try appendHelpSectionMessage(gpa, &buf, all_options_code);
        try appendHelpMessageWithUrl(gpa, &buf, learn_more_code, "https://aka.ms/tsc");
        try appendHelpSectionMessage(gpa, &buf, watch_options_code);
        try appendHelpMessage(gpa, &buf, watch_intro_code);
        try appendHelpSectionMessage(gpa, &buf, build_options_code);
        try appendHelpMessageWithUrl(gpa, &buf, build_intro_code, "https://aka.ms/tsc-composite-builds");
    } else {
        const common_commands_code: u32 = 6916;
        const command_line_flags_code: u32 = 6921;
        const common_compiler_options_code: u32 = 6920;
        const current_project_code: u32 = 6923;
        const specified_files_code: u32 = 6924;
        const build_project_code: u32 = 6925;
        const init_project_code: u32 = 6926;
        const project_path_code: u32 = 6927;
        const expanded_help_code: u32 = 6928;
        const additional_settings_code: u32 = 6929;
        const learn_more_code: u32 = 6913;
        try appendHelpSectionMessage(gpa, &buf, common_commands_code);
        try appendHelpExample(gpa, &buf, "tsc", current_project_code);
        try appendHelpExample(gpa, &buf, "tsc app.ts util.ts", specified_files_code);
        try appendHelpExample(gpa, &buf, "tsc -b", build_project_code);
        try appendHelpExample(gpa, &buf, "tsc --init", init_project_code);
        try appendHelpExample(gpa, &buf, "tsc -p ./path/to/tsconfig.json", project_path_code);
        try appendHelpExample(gpa, &buf, "tsc --help --all", expanded_help_code);
        try appendHelpExample(gpa, &buf, "tsc --noEmit\n  tsc --target esnext", additional_settings_code);
        try appendHelpSectionMessage(gpa, &buf, command_line_flags_code);
        try appendHelpSectionMessage(gpa, &buf, common_compiler_options_code);
        try appendHelpMessageWithUrl(gpa, &buf, learn_more_code, "https://aka.ms/tsc");
    }

    // Collect distinct category codes in first-appearance order so the
    // grouped listing mirrors the reference compiler's decl order.
    var cats: [64]u32 = undefined;
    var ncat: usize = 0;
    for (all_options) |opt| {
        if (opt.category == 0) continue;
        var present = false;
        for (cats[0..ncat]) |c| {
            if (c == opt.category) {
                present = true;
                break;
            }
        }
        if (!present and ncat < cats.len) {
            cats[ncat] = opt.category;
            ncat += 1;
        }
    }

    for (cats[0..ncat]) |cat| {
        // Skip categories with no visible options in this view.
        var any = false;
        for (all_options) |opt| {
            if (opt.category != cat) continue;
            if (!all and !opt.simplified) continue;
            any = true;
            break;
        }
        if (!any) continue;

        if (codes.lookup(cat)) |ci| {
            try buf.append(gpa, '\n');
            try buf.appendSlice(gpa, ci.message);
            try buf.append(gpa, '\n');
        }
        for (all_options) |opt| {
            if (opt.category != cat) continue;
            if (!all and !opt.simplified) continue;
            try renderOption(gpa, &buf, opt);
        }
    }
    if (all) {
        try buf.appendSlice(gpa,
            \\
            \\Home options
            \\  --home-sound                    Enable Home's sound TypeScript rules.
            \\  --home-list-unmodeled-any       Report checker-synthesized `any` values.
            \\
        );
    }
    return buf.toOwnedSlice(gpa);
}

fn appendHelpSectionMessage(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), code: u32) !void {
    if (codes.lookup(code)) |ci| {
        try buf.appendSlice(gpa, ci.message);
        try buf.appendSlice(gpa, "\n\n");
    }
}

fn appendHelpMessage(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), code: u32) !void {
    if (codes.lookup(code)) |ci| {
        try buf.appendSlice(gpa, ci.message);
        try buf.appendSlice(gpa, "\n\n");
    }
}

fn appendHelpMessageWithUrl(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    code: u32,
    url: []const u8,
) !void {
    if (codes.lookup(code)) |ci| {
        try appendDiagnosticMessageReplacingZero(gpa, buf, ci.message, url);
        try buf.appendSlice(gpa, "\n\n");
    }
}

fn appendHelpExample(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), example: []const u8, code: u32) !void {
    try buf.appendSlice(gpa, "  ");
    try buf.appendSlice(gpa, example);
    try buf.append(gpa, '\n');
    if (codes.lookup(code)) |ci| {
        try buf.appendSlice(gpa, "  ");
        try buf.appendSlice(gpa, ci.message);
        try buf.appendSlice(gpa, "\n\n");
    }
}

fn appendDiagnosticMessageReplacingZero(
    gpa: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),
    message: []const u8,
    replacement: []const u8,
) !void {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, message, start, "{0}")) |pos| {
        try buf.appendSlice(gpa, message[start..pos]);
        try buf.appendSlice(gpa, replacement);
        start = pos + 3;
    }
    try buf.appendSlice(gpa, message[start..]);
}

fn renderOption(gpa: std.mem.Allocator, buf: *std.ArrayListUnmanaged(u8), opt: options_table.OptionDecl) !void {
    try buf.appendSlice(gpa, "  --");
    try buf.appendSlice(gpa, opt.name);
    if (opt.short.len > 0) {
        try buf.appendSlice(gpa, ", -");
        try buf.appendSlice(gpa, opt.short);
    }
    try buf.append(gpa, '\n');
    if (opt.code != 0) {
        if (codes.lookup(opt.code)) |ci| {
            try buf.appendSlice(gpa, "      ");
            try buf.appendSlice(gpa, ci.message);
            try buf.append(gpa, '\n');
        }
    }
    if (shouldRenderValueCandidate(opt)) {
        if (valueCandidateLabelCode(opt)) |label_code| {
            if (codes.lookup(label_code)) |label_ci| {
                try buf.appendSlice(gpa, "      ");
                try buf.appendSlice(gpa, label_ci.message);
                try buf.append(gpa, ' ');
                try buf.appendSlice(gpa, opt.possible_values);
                try buf.append(gpa, '\n');
            }
        }
    }
    if (opt.default_code != 0) {
        if (codes.lookup(opt.default_code)) |default_ci| {
            const default_label_code: u32 = 6903;
            try buf.appendSlice(gpa, "      ");
            if (codes.lookup(default_label_code)) |label_ci| {
                try buf.appendSlice(gpa, label_ci.message);
                try buf.append(gpa, ' ');
            }
            try buf.appendSlice(gpa, default_ci.message);
            try buf.append(gpa, '\n');
        }
    }
}

fn shouldRenderValueCandidate(opt: options_table.OptionDecl) bool {
    const command_line_category_code: u32 = 6171;
    if (opt.category == command_line_category_code) return false;
    if (opt.possible_values.len == 0) return false;
    if (std.mem.eql(u8, opt.possible_values, "string") and opt.default_code == 0) return false;
    return true;
}

fn valueCandidateLabelCode(opt: options_table.OptionDecl) ?u32 {
    if (std.mem.eql(u8, opt.kind, "string") or
        std.mem.eql(u8, opt.kind, "number") or
        std.mem.eql(u8, opt.kind, "boolean"))
    {
        const type_label_code: u32 = 6902;
        return type_label_code;
    }
    if (std.mem.eql(u8, opt.kind, "list")) {
        const one_or_more_label_code: u32 = 6901;
        return one_or_more_label_code;
    }
    if (std.mem.eql(u8, opt.kind, "enum")) {
        const one_of_label_code: u32 = 6900;
        return one_of_label_code;
    }
    return null;
}

fn compilerOptionDeclaration(name: []const u8) ?*const options_table.OptionDecl {
    for (&all_options) |*option| {
        if (std.ascii.eqlIgnoreCase(option.name, name) or
            (option.short.len != 0 and std.ascii.eqlIgnoreCase(option.short, name))) return option;
    }
    return null;
}

/// TS5023 uses the authored flag, including its leading dashes.
pub fn unknownCompilerOptionDiagnostic(gpa: std.mem.Allocator, option: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "error TS5023: Unknown compiler option '{s}'.", .{option});
}

/// TS6044: a non-boolean compiler flag was given on the command line
/// with no argument following it (e.g. a trailing `--outDir`). Mirrors
/// the upstream `Compiler_option_0_expects_an_argument` message; `{0}`
/// is the canonical option name (no leading dashes). Caller frees.
pub fn compilerOptionExpectsArgumentDiagnostic(gpa: std.mem.Allocator, option: []const u8) ![]u8 {
    const code: u32 = 6044;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Compiler option '{s}' expects an argument.",
        .{ code, option },
    );
}

/// TS5080: a watch option was supplied without a value or with a value
/// whose primitive type does not match the watch-option declaration.
pub fn watchOptionRequiresValueDiagnostic(gpa: std.mem.Allocator, option: []const u8, value_type: []const u8) ![]u8 {
    const code: u32 = 5080;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Watch option '{s}' requires a value of type {s}.",
        .{ code, option, value_type },
    );
}

/// TS6046: an enum-valued compiler option received an unsupported string.
pub fn argumentForOptionMustBeDiagnostic(gpa: std.mem.Allocator, option: []const u8, allowed_values: []const u8) ![]u8 {
    const code: u32 = 6046;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Argument for '--{s}' option must be: {s}.",
        .{ code, option, allowed_values },
    );
}

/// TS6064: a tsconfig-only option was supplied on the command line
/// with anything other than the special `null` reset value.
pub fn optionCanOnlyBeSpecifiedInTsconfigOrNullDiagnostic(gpa: std.mem.Allocator, option: []const u8) ![]u8 {
    const code: u32 = 6064;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Option '{s}' can only be specified in 'tsconfig.json' file or set to 'null' on command line.",
        .{ code, option },
    );
}

/// TS6230: a boolean tsconfig-only option was supplied on the command line
/// with anything other than the special `false` / `null` reset values.
pub fn optionCanOnlyBeSpecifiedInTsconfigOrFalseOrNullDiagnostic(gpa: std.mem.Allocator, option: []const u8) ![]u8 {
    const code: u32 = 6230;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Option '{s}' can only be specified in 'tsconfig.json' file or set to 'false' or 'null' on command line.",
        .{ code, option },
    );
}

/// TS5054: `--init` was asked to create a `tsconfig.json` but one already
/// exists at `path`. Mirrors tsc's `WriteConfigFile` guard; `{0}` is the
/// normalized absolute path of the existing file. Caller frees.
pub fn tsconfigAlreadyDefinedDiagnostic(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const code: u32 = 5054;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: A 'tsconfig.json' file is already defined at: '{s}'.",
        .{ code, path },
    );
}

/// Default `tsconfig.json` body written by `home tsc --init` when no
/// config exists. A compact, valid superset of tsc's `--init` defaults
/// (the parity-relevant behavior is the TS5054 guard + the created path;
/// the body is a sensible default Home and tsc both accept).
pub const defaultTsconfigContents: []const u8 =
    \\{
    \\  "compilerOptions": {
    \\    "target": "esnext",
    \\    "module": "esnext",
    \\    "moduleResolution": "bundler",
    \\    "strict": true,
    \\    "esModuleInterop": true,
    \\    "skipLibCheck": true,
    \\    "forceConsistentCasingInFileNames": true
    \\  }
    \\}
    \\
;

/// Default `tsconfig.json` body with diagnostic-backed header comments,
/// matching tsgo's generated `--init` scaffold where Home has the
/// corresponding option defaults.
pub fn defaultTsconfigContentsWithDiagnostics(gpa: std.mem.Allocator) ![]u8 {
    const comment_code: u32 = 95110;
    const comment = if (codes.lookup(comment_code)) |ci|
        ci.message
    else
        "Visit https://aka.ms/tsconfig to read more about this file";
    return try std.fmt.allocPrint(
        gpa,
        \\{{
        \\  // {s}
        \\  "compilerOptions": {{
        \\    "target": "esnext",
        \\    "module": "esnext",
        \\    "moduleResolution": "bundler",
        \\    "strict": true,
        \\    "esModuleInterop": true,
        \\    "skipLibCheck": true,
        \\    "forceConsistentCasingInFileNames": true
        \\  }}
        \\}}
        \\
    ,
        .{comment},
    );
}

/// Message printed after `--init` successfully writes a new config.
/// Mirrors tsc's "Created a new tsconfig.json" header + learn-more line.
pub const initCreatedMessage: []const u8 =
    "Created a new tsconfig.json.\nYou can learn more at https://aka.ms/tsconfig";

/// TS5033: an output file could not be written. `{0}` is the path, `{1}`
/// is the underlying OS error text. Mirrors tsc's emitter write-failure
/// diagnostic. Caller frees.
pub fn couldNotWriteFileDiagnostic(gpa: std.mem.Allocator, path: []const u8, err_text: []const u8) ![]u8 {
    const code: u32 = 5033;
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Could not write file '{s}': {s}.",
        .{ code, path, err_text },
    );
}

/// TS5083: a file named on the command line (a `@response-file`) could
/// not be read. `{0}` is the file name. Caller frees.
pub fn cannotReadFileDiagnostic(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const code: u32 = 5083;
    return try std.fmt.allocPrint(gpa, "error TS{d}: Cannot read file '{s}'.", .{ code, path });
}

/// TS6045: a `@response-file` contained a quoted argument with no closing
/// quote. `{0}` is the file name. Caller frees.
pub fn unterminatedResponseFileStringDiagnostic(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const code: u32 = 6045;
    return try std.fmt.allocPrint(gpa, "error TS{d}: Unterminated quoted string in response file '{s}'.", .{ code, path });
}

/// Tokenized result of a `@response-file`'s contents.
pub const ResponseTokens = struct {
    /// Arguments, each borrowing a slice of the input `contents`.
    args: [][]const u8,
    /// True when a quoted argument was opened but never closed (TS6045).
    unterminated: bool,
};

/// Split a response-file body into command-line arguments, mirroring
/// tsc's `parseResponseFile` tokenizer: whitespace-separated tokens, with
/// double-quoted spans taken verbatim (without the quotes). An unquoted
/// run ends at the next byte `<= ' '`. Sets `unterminated` when a quote is
/// left open (the partial token is dropped, as tsc does). `args` borrows
/// from `contents`; the returned slice is gpa-owned (free with `gpa.free`).
pub fn tokenizeResponseFile(gpa: std.mem.Allocator, contents: []const u8) !ResponseTokens {
    var args: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer args.deinit(gpa);
    var unterminated = false;
    var pos: usize = 0;
    const n = contents.len;
    while (pos < n) {
        while (pos < n and contents[pos] <= ' ') pos += 1;
        if (pos >= n) break;
        if (contents[pos] == '"') {
            pos += 1;
            const start = pos;
            while (pos < n and contents[pos] != '"') pos += 1;
            if (pos < n) {
                try args.append(gpa, contents[start..pos]);
                pos += 1;
            } else {
                unterminated = true;
                break;
            }
        } else {
            const start = pos;
            while (pos < n and contents[pos] > ' ') pos += 1;
            try args.append(gpa, contents[start..pos]);
        }
    }
    return .{ .args = try args.toOwnedSlice(gpa), .unterminated = unterminated };
}

/// One output-file collision found by `detectOutputCollisions`.
pub const OutputCollision = struct {
    /// TS5055 (overwrites an input file) or TS5056 (two inputs → one output).
    code: u32,
    /// The offending output path (borrowed from the caller's slice).
    output_path: []const u8,
    /// For TS5055 only: whether to append the TS5068 "add a tsconfig.json"
    /// message chain (tsc adds it when the program has no config file).
    add_tsconfig_hint: bool = false,
};

/// Detect output-file collisions the way tsc's program output-path check
/// does (`verifyEmitFilePath` in program.go):
///   - TS5055 when an emitted output path equals one of the input files
///     (with the TS5068 hint appended when `has_config` is false);
///   - TS5056 when two emitted outputs resolve to the same path.
/// `outputs` is in emit order; both slices hold already-normalized paths
/// (the caller decides case sensitivity by normalizing beforehand).
/// Returns an owned slice; the `output_path` fields borrow from `outputs`.
pub fn detectOutputCollisions(
    gpa: std.mem.Allocator,
    inputs: []const []const u8,
    outputs: []const []const u8,
    has_config: bool,
) ![]OutputCollision {
    var result: std.ArrayListUnmanaged(OutputCollision) = .empty;
    errdefer result.deinit(gpa);
    var seen: std.ArrayListUnmanaged([]const u8) = .empty;
    defer seen.deinit(gpa);

    for (outputs) |out| {
        if (out.len == 0) continue;
        var overwrites_input = false;
        for (inputs) |in| {
            if (std.mem.eql(u8, in, out)) {
                overwrites_input = true;
                break;
            }
        }
        if (overwrites_input) {
            try result.append(gpa, .{
                .code = 5055,
                .output_path = out,
                .add_tsconfig_hint = !has_config,
            });
        }
        var already_seen = false;
        for (seen.items) |s| {
            if (std.mem.eql(u8, s, out)) {
                already_seen = true;
                break;
            }
        }
        if (already_seen) {
            try result.append(gpa, .{ .code = 5056, .output_path = out });
        } else {
            try seen.append(gpa, out);
        }
    }
    return result.toOwnedSlice(gpa);
}

/// Render an `OutputCollision` as its `error TSxxxx: …` line(s). TS5055
/// with `add_tsconfig_hint` appends the TS5068 hint as an indented chain
/// line, matching tsc's message chain. Caller frees.
pub fn formatOutputCollision(gpa: std.mem.Allocator, col: OutputCollision) ![]u8 {
    return switch (col.code) {
        5055 => if (col.add_tsconfig_hint) blk: {
            // The hint is TS5068, attached as a message chain. Render its
            // text from the catalogue so it stays authoritative.
            const hint_code: u32 = 5068;
            break :blk try std.fmt.allocPrint(
                gpa,
                "error TS5055: Cannot write file '{s}' because it would overwrite input file.\n  {s}",
                .{ col.output_path, (codes.lookup(hint_code) orelse unreachable).message },
            );
        } else try std.fmt.allocPrint(
            gpa,
            "error TS5055: Cannot write file '{s}' because it would overwrite input file.",
            .{col.output_path},
        ),
        5056 => try std.fmt.allocPrint(
            gpa,
            "error TS5056: Cannot write file '{s}' because it would be overwritten by multiple input files.",
            .{col.output_path},
        ),
        else => try std.fmt.allocPrint(gpa, "error TS{d}: output file collision: '{s}'.", .{ col.code, col.output_path }),
    };
}

// =============================================================================
// `tsc --build` command-line parsing
// =============================================================================

/// `OptionsForBuild` — the build-specific flags. Boolean unless noted.
/// Mirrors tsgo `internal/tsoptions/declsbuild.go`.
const BuildOptions = struct {
    verbose: bool = false,
    dry: bool = false,
    force: bool = false,
    clean: bool = false,
    builders: ?u32 = null, // number
    stop_build_on_errors: bool = false,
};

/// `commonOptionsWithBuild` ∪ `OptionsForBuild` — every option valid in
/// `tsc --build` mode (tsgo `BuildOpts`). A `-`/`--` flag not in this set
/// is either a compiler-only option (TS5094) or unknown (TS5072/TS5077).
const build_valid_names = [_][]const u8{
    // commonOptionsWithBuild (canonical names)
    "assumeChangesOnlyAffectDirectDependencies", "checkers",            "declaration",
    "declarationMap",                            "deduplicatePackages", "diagnostics",
    "emitDeclarationOnly",                       "explainFiles",        "extendedDiagnostics",
    "generateCpuProfile",                        "generateTrace",       "help",
    "incremental",                               "inlineSourceMap",     "listEmittedFiles",
    "listFiles",                                 "locale",              "noCheck",
    "noEmit",                                    "pprofDir",            "preserveWatchOutput",
    "pretty",                                    "quiet",               "singleThreaded",
    "sourceMap",                                 "traceResolution",     "watch",
    // OptionsForBuild
    "build",                                     "verbose",             "dry",
    "force",                                     "clean",               "builders",
    "stopBuildOnErrors",
};

/// Build-only flags (in `BuildOpts` but not a compiler option) — using one
/// of these in plain `tsc` (no `--build`) is TS5093. `build` is excluded:
/// it is the mode switch, not a misused option.
const build_only_names = [_][]const u8{
    "verbose", "dry", "force", "clean", "builders", "stopBuildOnErrors",
};

/// Resolve a build-mode short alias to its canonical name (tsgo
/// `BuildNameMap`, `allowShort`). Returns the input unchanged if not a
/// recognized short.
fn canonicalBuildName(name: []const u8) []const u8 {
    const pairs = [_]struct { short: []const u8, long: []const u8 }{
        .{ .short = "b", .long = "build" },       .{ .short = "v", .long = "verbose" },
        .{ .short = "d", .long = "dry" },         .{ .short = "f", .long = "force" },
        .{ .short = "h", .long = "help" },        .{ .short = "w", .long = "watch" },
        .{ .short = "i", .long = "incremental" }, .{ .short = "q", .long = "quiet" },
    };
    for (pairs) |p| if (std.mem.eql(u8, name, p.short)) return p.long;
    return name;
}

fn isBuildValidName(name: []const u8) bool {
    for (build_valid_names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Strip leading `-` characters from a flag (`--verbose` → `verbose`).
fn stripDashes(flag: []const u8) []const u8 {
    var s = flag;
    while (s.len > 0 and s[0] == '-') s = s[1..];
    return s;
}

/// If `flag` (a raw `--name` / `-x` argument) names a build-only option,
/// return its canonical name — used by plain `tsc` to emit TS5093. Matches
/// canonical full names only (short aliases mean compiler options like
/// `-d`=declaration in non-build mode).
pub fn buildOnlyOptionInNormalMode(flag: []const u8) ?[]const u8 {
    const name = stripDashes(flag);
    for (build_only_names) |n| if (std.mem.eql(u8, name, n)) return n;
    return null;
}

/// Closest build-option name to `name` within a length-scaled edit
/// distance, or null. Drives the TS5077 "Did you mean" suggestion.
fn closestBuildOptionName(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_dist: usize = std.math.maxInt(usize);
    const threshold = @max(name.len, 2) / 2 + 1;
    for (build_valid_names) |cand| {
        const d = tsconfig_mod.levenshteinIcase(name, cand);
        if (d < best_dist and d <= threshold) {
            best_dist = d;
            best = cand;
        }
    }
    return best;
}

pub const BuildParse = struct {
    options: BuildOptions,
    /// Project paths (positional args); defaults to `["."]` when none given.
    projects: [][]const u8,
    /// Fully-formatted `error TSxxxx: …` lines (gpa-owned, each freed).
    diagnostics: [][]u8,

    pub fn deinit(self: *BuildParse, gpa: std.mem.Allocator) void {
        for (self.diagnostics) |d| gpa.free(d);
        gpa.free(self.diagnostics);
        gpa.free(self.projects);
    }
};

/// Parse a `tsc --build` argument list (the args AFTER the leading
/// `-b`/`--build`), mirroring tsgo `ParseBuildCommandLine` +
/// `createUnknownOptionError`:
///   - unknown option that is a compiler option  → TS5094 (or TS6369 for `build`)
///   - unknown option, close to a build option    → TS5077
///   - unknown option, otherwise                   → TS5072
///   - `builders` without a numeric value          → TS5073
///   - clean+force / clean+verbose                 → TS6370
/// Non-flag args are project paths (default `["."]`). Caller frees via
/// `BuildParse.deinit`.
pub fn parseBuildArgs(gpa: std.mem.Allocator, args: []const []const u8) !BuildParse {
    var opts: BuildOptions = .{};
    var projects: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer projects.deinit(gpa);
    var diags: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (diags.items) |d| gpa.free(d);
        diags.deinit(gpa);
    }

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len == 0) continue;
        if (a[0] != '-') {
            try projects.append(gpa, a);
            continue;
        }
        const raw = stripDashes(a);
        const name = canonicalBuildName(raw);
        if (std.mem.eql(u8, name, "verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, name, "dry")) {
            opts.dry = true;
        } else if (std.mem.eql(u8, name, "force")) {
            opts.force = true;
        } else if (std.mem.eql(u8, name, "clean")) {
            opts.clean = true;
        } else if (std.mem.eql(u8, name, "stopBuildOnErrors")) {
            opts.stop_build_on_errors = true;
        } else if (std.mem.eql(u8, name, "builders")) {
            // Number option: needs a numeric value.
            if (i + 1 < args.len and std.fmt.parseInt(u32, args[i + 1], 10) catch null != null) {
                opts.builders = std.fmt.parseInt(u32, args[i + 1], 10) catch unreachable;
                i += 1;
            } else {
                const code: u32 = 5073;
                try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Build option '{s}' requires a value of type number.", .{ code, name }));
            }
        } else if (isBuildValidName(name)) {
            // Other valid build option (a common option) — accepted; value
            // handling for these is the orchestrator's concern.
        } else if (tsconfig_mod.isKnownCompilerOptionName(name)) {
            if (std.mem.eql(u8, name, "build")) {
                const code: u32 = 6369;
                try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Option '--build' must be the first command line argument.", .{code}));
            } else {
                const code: u32 = 5094;
                try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Compiler option '--{s}' may not be used with '--build'.", .{ code, name }));
            }
        } else if (closestBuildOptionName(name)) |suggestion| {
            const code: u32 = 5077;
            try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Unknown build option '{s}'. Did you mean '{s}'?", .{ code, name, suggestion }));
        } else {
            const code: u32 = 5072;
            try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Unknown build option '{s}'.", .{ code, name }));
        }
    }

    // Nonsensical combinations (tsgo ParseBuildCommandLine).
    if (opts.clean and opts.force) {
        const code: u32 = 6370;
        try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Options '{s}' and '{s}' cannot be combined.", .{ code, "clean", "force" }));
    }
    if (opts.clean and opts.verbose) {
        const code: u32 = 6370;
        try diags.append(gpa, try std.fmt.allocPrint(gpa, "error TS{d}: Options '{s}' and '{s}' cannot be combined.", .{ code, "clean", "verbose" }));
    }

    if (projects.items.len == 0) try projects.append(gpa, ".");

    return .{
        .options = opts,
        .projects = try projects.toOwnedSlice(gpa),
        .diagnostics = try diags.toOwnedSlice(gpa),
    };
}

/// A project in the `tsc --build` reference graph.
pub const ProjectNode = struct {
    /// Config path/name (used verbatim in the TS6202 cycle message).
    name: []const u8,
    /// Indices into the node list of the projects this one references.
    deps: []const usize,
};

pub const BuildOrder = struct {
    /// Topological order — each project appears after all its references
    /// (dependencies built first). gpa-owned.
    order: []usize,
    /// When the graph has a cycle, the project names on the circular path
    /// (gpa-owned slice of borrowed names); null otherwise. Drives TS6202.
    cycle: ?[][]const u8,

    pub fn deinit(self: *BuildOrder, gpa: std.mem.Allocator) void {
        gpa.free(self.order);
        if (self.cycle) |c| gpa.free(c);
    }
};

/// Topologically order a project-reference graph (dependencies first),
/// mirroring tsgo's `setupBuildTask` DFS post-order with `analyzing`/
/// `completed` cycle detection. On the first cycle found, `cycle` holds the
/// names on the circular path (for TS6202) and `order` is the partial order.
pub fn topoSortProjects(gpa: std.mem.Allocator, nodes: []const ProjectNode) !BuildOrder {
    const State = enum { unvisited, analyzing, completed };
    const states = try gpa.alloc(State, nodes.len);
    defer gpa.free(states);
    @memset(states, .unvisited);

    var order: std.ArrayListUnmanaged(usize) = .empty;
    errdefer order.deinit(gpa);
    var stack: std.ArrayListUnmanaged(usize) = .empty;
    defer stack.deinit(gpa);
    var cycle: ?[][]const u8 = null;
    errdefer if (cycle) |c| gpa.free(c);

    const Walk = struct {
        fn visit(
            g: std.mem.Allocator,
            ns: []const ProjectNode,
            st: []State,
            ord: *std.ArrayListUnmanaged(usize),
            stk: *std.ArrayListUnmanaged(usize),
            cyc: *?[][]const u8,
            idx: usize,
        ) !void {
            if (st[idx] == .completed) return;
            if (st[idx] == .analyzing) {
                if (cyc.* == null) {
                    // Record the path from the earlier occurrence of `idx`
                    // on the stack through to the current node.
                    var start: usize = 0;
                    for (stk.items, 0..) |s, i| {
                        if (s == idx) {
                            start = i;
                            break;
                        }
                    }
                    var names: std.ArrayListUnmanaged([]const u8) = .empty;
                    for (stk.items[start..]) |s| try names.append(g, ns[s].name);
                    try names.append(g, ns[idx].name); // close the cycle
                    cyc.* = try names.toOwnedSlice(g);
                }
                return;
            }
            st[idx] = .analyzing;
            try stk.append(g, idx);
            for (ns[idx].deps) |dep| {
                try visit(g, ns, st, ord, stk, cyc, dep);
            }
            _ = stk.pop();
            st[idx] = .completed;
            try ord.append(g, idx);
        }
    };

    for (nodes, 0..) |_, i| {
        try Walk.visit(gpa, nodes, states, &order, &stack, &cycle, i);
    }

    return .{ .order = try order.toOwnedSlice(gpa), .cycle = cycle };
}

/// TS6202: a project-reference cycle. `{0}` is the cycle's project names
/// joined by newlines (tsgo `strings.Join(circularityStack, "\n")`).
/// Caller frees.
pub fn projectReferenceCycleDiagnostic(gpa: std.mem.Allocator, cycle_names: []const []const u8) ![]u8 {
    const code: u32 = 6202;
    const joined = try std.mem.join(gpa, "\n", cycle_names);
    defer gpa.free(joined);
    return try std.fmt.allocPrint(
        gpa,
        "error TS{d}: Project references may not form a circular graph. Cycle detected:\n{s}",
        .{ code, joined },
    );
}

pub const RunResult = struct {
    code: ExitCode,
    /// One of `helpText`, `versionText`, or empty.
    stdout_text: []const u8 = "",
    /// Diagnostic message when `code` indicates failure.
    stderr_text: []const u8 = "",
};

/// Process parsed Options and decide what the CLI should do. Pure
/// function — no I/O. The actual binary wraps this with stdout /
/// stderr / disk reads.
pub fn dispatch(opts: Options) RunResult {
    if (opts.show_version) {
        return .{ .code = .success, .stdout_text = versionText };
    }
    if (opts.show_help or opts.show_all_help) {
        return .{ .code = .success, .stdout_text = helpText };
    }
    if (opts.files.len == 0 and opts.project == null and !opts.init_config) {
        return .{
            .code = .config_error,
            .stderr_text = "error: no input files; pass paths or --project=<dir>",
        };
    }
    // The full driver flow lands in a Phase 5 follow-up: load the
    // tsconfig from disk, build a Program over the resolved file
    // graph, run compileAll, then either emit to disk or
    // (if --noEmit) just collate diagnostics.
    return .{ .code = .success };
}

// =============================================================================
// Tests
// =============================================================================

const T = std.testing;

test "parseArgs: positional file paths" {
    const argv = [_][]const u8{ "src/a.ts", "src/b.ts" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(usize, 2), opts.files.len);
    try T.expectEqualStrings("src/a.ts", opts.files[0]);
}

test "parseArgs: --noEmit" {
    const argv = [_][]const u8{"--noEmit"};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, true), opts.no_emit);
}

test "parseArgs: boolean library and config flags preserve positional files" {
    {
        const argv = [_][]const u8{ "--skipLibCheck", "--ignoreConfig", "src/a.ts" };
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, true), opts.skip_lib_check);
        try T.expect(opts.ignore_config);
        try T.expectEqual(@as(usize, 1), opts.files.len);
        try T.expectEqualStrings("src/a.ts", opts.files[0]);
    }
    {
        const argv = [_][]const u8{ "--skipLibCheck", "false", "--ignoreConfig", "false", "src/a.ts" };
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, false), opts.skip_lib_check);
        try T.expect(!opts.ignore_config);
        try T.expectEqual(@as(usize, 1), opts.files.len);
        try T.expectEqualStrings("src/a.ts", opts.files[0]);
    }
    {
        const argv = [_][]const u8{ "--skipLibCheck", "true", "--ignoreConfig", "true", "src/a.ts" };
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, true), opts.skip_lib_check);
        try T.expect(opts.ignore_config);
        try T.expectEqual(@as(usize, 1), opts.files.len);
        try T.expectEqualStrings("src/a.ts", opts.files[0]);
    }
}

test "parseArgs: allowJs and checkJs reach config and compile options" {
    const enabled_argv = [_][]const u8{ "--checkJs", "src/app.js" };
    const enabled = try parseArgs(T.allocator, &enabled_argv);
    defer T.allocator.free(enabled.files);
    try T.expectEqual(@as(?bool, null), enabled.allow_js);
    try T.expectEqual(@as(?bool, true), enabled.check_js);
    try T.expect(effectiveAllowJs(enabled));

    var compile_options: ts_driver.CompileOptions = .{};
    applyCompileOptions(&compile_options, enabled);
    try T.expect(compile_options.allow_js);
    try T.expect(compile_options.check_js);
    try T.expect(!compile_options.check_js_disabled);

    const disabled_argv = [_][]const u8{ "--allowJs", "false", "--checkJs", "false", "src/app.js" };
    const disabled = try parseArgs(T.allocator, &disabled_argv);
    defer T.allocator.free(disabled.files);
    try T.expectEqual(@as(?bool, false), disabled.allow_js);
    try T.expectEqual(@as(?bool, false), disabled.check_js);
    try T.expect(!effectiveAllowJs(disabled));

    applyCompileOptions(&compile_options, disabled);
    try T.expect(!compile_options.allow_js);
    try T.expect(!compile_options.check_js);
    try T.expect(compile_options.check_js_disabled);

    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{ "compilerOptions": { "allowJs": false, "checkJs": false } }
    );
    try applyConfigOverrides(T.allocator, &config, enabled);
    try T.expectEqual(@as(?bool, false), config.compiler_options.allow_js);
    try T.expectEqual(@as(?bool, true), config.compiler_options.check_js);
}

test "parseArgs: verbatimModuleSyntax reaches compile options and overrides config" {
    const enabled_args = [_][]const u8{ "--verbatimModuleSyntax", "src/main.ts" };
    const enabled = try parseArgs(T.allocator, &enabled_args);
    defer T.allocator.free(enabled.files);
    try T.expectEqual(@as(usize, 1), enabled.files.len);
    try T.expectEqualStrings("src/main.ts", enabled.files[0]);
    try T.expectEqual(@as(?bool, true), enabled.verbatim_module_syntax);
    var options: ts_driver.CompileOptions = .{};
    applyCompileOptions(&options, enabled);
    try T.expectEqual(@as(?bool, true), options.verbatim_module_syntax);

    const disabled_args = [_][]const u8{ "--verbatimModuleSyntax", "false", "src/main.ts" };
    const disabled = try parseArgs(T.allocator, &disabled_args);
    defer T.allocator.free(disabled.files);
    try T.expectEqual(@as(?bool, false), disabled.verbatim_module_syntax);
    applyCompileOptions(&options, disabled);
    try T.expectEqual(@as(?bool, false), options.verbatim_module_syntax);

    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{ "compilerOptions": { "verbatimModuleSyntax": true } }
    );
    try applyConfigOverrides(T.allocator, &config, disabled);
    try T.expectEqual(@as(?bool, false), config.compiler_options.verbatim_module_syntax);
}

test "parseArgs: --watch and -w both work" {
    {
        const argv = [_][]const u8{"--watch"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expect(opts.watch);
    }
    {
        const argv = [_][]const u8{"-w"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expect(opts.watch);
    }
}

test "parseArgs: normal watch aliases consume booleans and retain source paths" {
    for ([_][]const u8{ "--watch", "-watch", "-w", "--w", "--WATCH", "--W" }) |flag| {
        for ([_]bool{ false, true }) |enabled| {
            const enabled_args = [_][]const u8{ flag, if (enabled) "true" else "false", "Src/Entry.TS" };
            const enabled_options = try parseArgs(T.allocator, &enabled_args);
            defer T.allocator.free(enabled_options.files);
            try T.expectEqual(enabled, enabled_options.watch);
            try T.expectEqual(@as(usize, 1), enabled_options.files.len);
            try T.expectEqualStrings("Src/Entry.TS", enabled_options.files[0]);
        }
        const present_args = [_][]const u8{ flag, "Src/Entry.TS" };
        const present_options = try parseArgs(T.allocator, &present_args);
        defer T.allocator.free(present_options.files);
        try T.expect(present_options.watch);
        try T.expectEqual(@as(usize, 1), present_options.files.len);
        try T.expectEqualStrings("Src/Entry.TS", present_options.files[0]);
    }
    const literal_args = [_][]const u8{ "--watch", "False", "Src/Entry.TS" };
    const literal_options = try parseArgs(T.allocator, &literal_args);
    defer T.allocator.free(literal_options.files);
    try T.expect(literal_options.watch);
    try T.expectEqual(@as(usize, 2), literal_options.files.len);
    try T.expectEqualStrings("False", literal_options.files[0]);
}

test "parseArgs: explicit boolean compiler values override project settings in every phase" {
    for ([_]bool{ false, true }) |enabled| {
        const value = if (enabled) "true" else "false";
        const argv = [_][]const u8{ "-NOEMIT", value, "--NOEMITONERROR", value, "--TRACERESOLUTION", value, "--STRICT", value, "Src/Entry.TS" };
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, enabled), opts.no_emit);
        try T.expectEqual(@as(?bool, enabled), opts.no_emit_on_error);
        try T.expectEqual(@as(?bool, enabled), opts.trace_resolution);
        try T.expectEqual(@as(?bool, enabled), opts.strict);
        try T.expectEqual(@as(usize, 1), opts.files.len);
        var loop_arena = std.heap.ArenaAllocator.init(T.allocator);
        defer loop_arena.deinit();
        var config = try tsconfig_mod.parseString(T.allocator, loop_arena.allocator(), "{}");
        config.compiler_options.no_emit = !enabled;
        config.compiler_options.no_emit_on_error = !enabled;
        config.compiler_options.trace_resolution = !enabled;
        config.compiler_options.strict = !enabled;
        try applyConfigOverrides(T.allocator, &config, opts);
        try T.expectEqual(@as(?bool, enabled), config.compiler_options.no_emit);
        try T.expectEqual(@as(?bool, enabled), config.compiler_options.no_emit_on_error);
        try T.expectEqual(@as(?bool, enabled), config.compiler_options.trace_resolution);
        try T.expectEqual(@as(?bool, enabled), config.compiler_options.strict);
        var compile_opts: ts_driver.CompileOptions = .{ .no_emit = !enabled, .strict = !enabled };
        applyCompileOptions(&compile_opts, opts);
        try T.expectEqual(enabled, compile_opts.no_emit);
        try T.expectEqual(@as(?bool, enabled), compile_opts.strict);
    }
    const empty = try parseArgs(T.allocator, &.{});
    defer T.allocator.free(empty.files);
    try T.expectEqual(@as(?bool, null), empty.no_emit);
    try T.expectEqual(@as(?bool, null), empty.no_emit_on_error);
    try T.expectEqual(@as(?bool, null), empty.trace_resolution);
    var default_arena = std.heap.ArenaAllocator.init(T.allocator);
    defer default_arena.deinit();
    var default_config = try tsconfig_mod.parseString(T.allocator, default_arena.allocator(), "{}");
    default_config.compiler_options.no_emit = true;
    default_config.compiler_options.no_emit_on_error = true;
    default_config.compiler_options.trace_resolution = true;
    try applyConfigOverrides(T.allocator, &default_config, empty);
    try T.expectEqual(@as(?bool, true), default_config.compiler_options.no_emit);
    try T.expectEqual(@as(?bool, true), default_config.compiler_options.no_emit_on_error);
    try T.expectEqual(@as(?bool, true), default_config.compiler_options.trace_resolution);
    var default_compile_opts: ts_driver.CompileOptions = .{ .no_emit = true };
    applyCompileOptions(&default_compile_opts, empty);
    try T.expect(default_compile_opts.no_emit);
}

test "parseArgs: normal option identity preserves borrowed values and canonical diagnostics" {
    for ([_][]const u8{ "-p", "--P", "-PROJECT", "--project" }) |flag| {
        const project_options = try parseArgs(T.allocator, &.{ flag, "Config/Case.JSON" });
        defer T.allocator.free(project_options.files);
        try T.expectEqualStrings("Config/Case.JSON", project_options.project.?);
    }
    const argv = [_][]const u8{ "--P=Config/Case.JSON", "--M=CommonJS", "--T", "ESNext", "Src/Entry.TS" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("Config/Case.JSON", opts.project.?);
    try T.expectEqualStrings("CommonJS", opts.module.?);
    try T.expectEqualStrings("ESNext", opts.target.?);
    try T.expect(opts.project.?.ptr == argv[0].ptr + 4);
    try T.expect(opts.module.?.ptr == argv[1].ptr + 4);
    try T.expectEqualStrings("Src/Entry.TS", opts.files[0]);
    var context: ParseContext = .{};
    try T.expectError(error.MissingValue, parseArgsCtx(T.allocator, &.{"--P"}, &context));
    try T.expectEqualStrings("project", context.missing_value_option);
    context = .{};
    try T.expectError(error.ConfigOnlyBooleanOption, parseArgsCtx(T.allocator, &.{"-COMPOSITE"}, &context));
    try T.expectEqualStrings("composite", context.config_only_option);
}

test "parseArgsCtx: watch names keep canonical diagnostics and source paths" {
    var context: ParseContext = .{};
    try T.expectError(error.WatchOptionTypeMismatch, parseArgsCtx(T.allocator, &.{ "-WATCHINTERVAL", "bad" }, &context));
    try T.expectEqualStrings("watchInterval", context.watch_option);
    try T.expectEqualStrings("number", context.watch_option_type);
    context = .{};
    try T.expectError(error.WatchOptionTypeMismatch, parseArgsCtx(T.allocator, &.{"--WATCHFILE"}, &context));
    try T.expectEqualStrings("watchFile", context.watch_option);
    try T.expectEqualStrings("string", context.watch_option_type);
    const opts = try parseArgs(T.allocator, &.{ "-SYNCHRONOUSWATCHDIRECTORY", "false", "Src/Entry.TS" });
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(usize, 1), opts.files.len);
    try T.expectEqualStrings("Src/Entry.TS", opts.files[0]);
}

test "parseArgs: --project=path" {
    const argv = [_][]const u8{"--project=./tsconfig.json"};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("./tsconfig.json", opts.project.?);
}

test "parseArgs: --project path (separate value)" {
    const argv = [_][]const u8{ "-p", "tsconfig.json" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("tsconfig.json", opts.project.?);
}

test "parseArgs: --target / --module / --outDir / --jsx" {
    const argv = [_][]const u8{ "--target=es2022", "--module=esnext", "--outDir=dist", "--jsx=react-jsx" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("es2022", opts.target.?);
    try T.expectEqualStrings("esnext", opts.module.?);
    try T.expectEqualStrings("dist", opts.out_dir.?);
    try T.expectEqualStrings("react-jsx", opts.jsx.?);
}

test "parseArgs: maxNodeModuleJsDepth accepts number forms and overrides config" {
    const separate_argv = [_][]const u8{ "--maxNodeModuleJsDepth", "-1" };
    const separate = try parseArgs(T.allocator, &separate_argv);
    defer T.allocator.free(separate.files);
    try T.expectEqual(@as(?f64, -1), separate.max_node_module_js_depth);

    const equals_argv = [_][]const u8{"--maxNodeModuleJsDepth=2.5"};
    const equals = try parseArgs(T.allocator, &equals_argv);
    defer T.allocator.free(equals.files);
    try T.expectEqual(@as(?f64, 2.5), equals.max_node_module_js_depth);

    var compile_opts: ts_driver.CompileOptions = .{ .max_node_module_js_depth = 4 };
    applyCompileOptions(&compile_opts, equals);
    try T.expectEqual(@as(f64, 2.5), compile_opts.max_node_module_js_depth);
}

test "parseArgsCtx: maxNodeModuleJsDepth rejects non-numbers" {
    var ctx: ParseContext = .{};
    const argv = [_][]const u8{"--maxNodeModuleJsDepth=deep"};
    try T.expectError(error.InvalidEnumOption, parseArgsCtx(T.allocator, &argv, &ctx));
    try T.expectEqualStrings("maxNodeModuleJsDepth", ctx.enum_option);
    try T.expectEqualStrings("number", ctx.enum_allowed_values);
}

test "CLI options: target and jsx reach checking and emit" {
    const argv = [_][]const u8{ "--target", "es2022", "--jsx", "react" };
    const cli_opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(cli_opts.files);

    var compile_opts: ts_driver.CompileOptions = .{};
    applyCompileOptions(&compile_opts, cli_opts);
    var compilation = try ts_driver.compileSource(
        T.allocator,
        \\declare var React: any;
        \\declare namespace JSX { interface IntrinsicElements { span: {}; } }
        \\class Box { #value = 1; read() { return this.#value; } }
        \\const element = <span />;
    ,
        compile_opts,
    );
    defer {
        compilation.deinit();
        T.allocator.destroy(compilation);
    }

    for (compilation.diagnostics.items) |diagnostic| {
        try T.expect(diagnostic.code != 18028);
        try T.expect(diagnostic.code != 17004);
    }
    try T.expect(std.mem.indexOf(u8, compilation.js, "#value = 1") != null);
    try T.expect(std.mem.indexOf(u8, compilation.js, "React.createElement(\"span\", null)") != null);
}

test "CLI options: target and jsx override tsconfig coherently" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const config = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{ "compilerOptions": { "target": "es5", "jsx": "preserve" } }
    );
    var compile_opts = ts_driver.optionsFromConfig(&config);
    try T.expect(!compile_opts.syntax_target_es2015);
    try T.expectEqual(.es5, compile_opts.emit.es_target);
    try T.expect(compile_opts.jsx_preserve_option);
    applyCompileOptions(&compile_opts, .{ .target = "es2022", .jsx = "react" });

    try T.expect(compile_opts.syntax_target_es2015);
    try T.expectEqual(.es2022, compile_opts.emit.es_target);
    try T.expect(compile_opts.jsx_option_present);
    try T.expect(!compile_opts.jsx_preserve_option);
    try T.expectEqual(.classic, compile_opts.emit.jsx_runtime);
}

test "CLI options: config overrides feed validation resolution checking and emit" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
        \\{ "compilerOptions": { "strict": false, "module": "commonjs", "moduleResolution": "node", "target": "es2015", "jsx": "preserve", "maxNodeModuleJsDepth": 1 } }
    );
    const cli_opts: Options = .{
        .strict = true,
        .module = "node16",
        .module_resolution = "node16",
        .target = "es2022",
        .jsx = "react",
        .max_node_module_js_depth = 2,
    };
    try applyConfigOverrides(T.allocator, &config, cli_opts);

    try T.expectEqual(@as(?bool, true), config.compiler_options.strict);
    try T.expectEqual(@as(?tsconfig_mod.Module, .node16), config.compiler_options.module);
    try T.expectEqual(@as(?tsconfig_mod.ModuleResolution, .node16), config.compiler_options.module_resolution);
    try T.expectEqual(@as(?tsconfig_mod.Target, .es2022), config.compiler_options.target);
    try T.expectEqual(@as(?tsconfig_mod.Jsx, .react), config.compiler_options.jsx);
    try T.expectEqual(@as(?f64, 2), config.compiler_options.max_node_module_js_depth);
    const validation_diagnostics = try config.validate(T.allocator);
    defer tsconfig_mod.freeValidationDiagnostics(T.allocator, validation_diagnostics);
    try T.expectEqual(@as(usize, 0), validation_diagnostics.len);

    var compile_opts = ts_driver.optionsFromConfig(&config);
    applyCompileOptions(&compile_opts, cli_opts);
    try T.expectEqualStrings("node16", compile_opts.module_kind);
    try T.expectEqualStrings("node16", compile_opts.module_resolution);
    try T.expectEqual(.esm, compile_opts.emit.module_kind);
    try T.expectEqual(.es2022, compile_opts.emit.es_target);
    try T.expectEqual(.classic, compile_opts.emit.jsx_runtime);
    try T.expectEqual(@as(f64, 2), compile_opts.max_node_module_js_depth);
}

test "parseArgs: --pretty and --no-pretty" {
    {
        const argv = [_][]const u8{"--pretty"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, true), opts.pretty);
    }
    {
        const argv = [_][]const u8{"--no-pretty"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, false), opts.pretty);
    }
    {
        // tsc's `--pretty false` consumes the value instead of treating
        // `false` as an input file.
        const argv = [_][]const u8{ "--pretty", "false", "a.ts" };
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, false), opts.pretty);
        try T.expectEqual(@as(usize, 1), opts.files.len);
        try T.expectEqualStrings("a.ts", opts.files[0]);
    }
}

test "parseArgs: --traceResolution toggles resolver tracing" {
    const argv = [_][]const u8{"--traceResolution"};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, true), opts.trace_resolution);
}

test "parseArgs: --pretty default + tsc_main resolution semantics" {
    // No flag -> null (auto). tsc_main resolves null/true to pretty,
    // and only `--no-pretty` (opts.pretty == false) falls back to the
    // single-line `formatDefault` shape — this test pins down both
    // halves of that resolution rule so the wiring can't drift.
    const argv = [_][]const u8{};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, null), opts.pretty);
    try T.expect((opts.pretty orelse true) == true);

    const argv_no = [_][]const u8{"--no-pretty"};
    const opts_no = try parseArgs(T.allocator, &argv_no);
    defer T.allocator.free(opts_no.files);
    try T.expect((opts_no.pretty orelse true) == false);
}

test "parseArgs: --sourceMap / --no-sourceMap" {
    {
        const argv = [_][]const u8{"--sourceMap"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, true), opts.source_map);
    }
    {
        const argv = [_][]const u8{"--no-sourceMap"};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expectEqual(@as(?bool, false), opts.source_map);
    }
}

test "parseArgs: --strict" {
    const argv = [_][]const u8{"--strict"};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, true), opts.strict);
}

test "CLI: declaration-only build flags retain positional roots and override config" {
    const argv = [_][]const u8{
        "--declaration", "--emitDeclarationOnly", "--declarationDir", "types", "--outDir", "js", "index.ts",
    };
    const opts = try parseArgs(std.testing.allocator, &argv);
    defer std.testing.allocator.free(opts.files);
    try std.testing.expectEqual(@as(usize, 1), opts.files.len);
    try std.testing.expectEqualStrings("index.ts", opts.files[0]);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var config = try tsconfig_mod.parseString(std.testing.allocator, arena.allocator(), "{}");
    try applyConfigOverrides(T.allocator, &config, opts);
    try std.testing.expectEqual(@as(?bool, true), config.compiler_options.declaration);
    try std.testing.expectEqual(@as(?bool, true), config.compiler_options.emit_declaration_only);
    try std.testing.expectEqualStrings("types", config.compiler_options.declaration_dir.?);
    try std.testing.expectEqualStrings("js", config.compiler_options.out_dir.?);

    const reset_args = [_][]const u8{
        "--emitDeclarationOnly", "false", "--declaration", "false", "--declarationMap", "false", "--sourceMap", "false", "--declarationDir=other", "index.ts",
    };
    const reset = try parseArgs(std.testing.allocator, &reset_args);
    defer std.testing.allocator.free(reset.files);
    try applyConfigOverrides(T.allocator, &config, reset);
    try std.testing.expectEqual(@as(?bool, false), config.compiler_options.declaration);
    try std.testing.expectEqual(@as(?bool, false), config.compiler_options.emit_declaration_only);
    try std.testing.expectEqual(@as(?bool, false), config.compiler_options.declaration_map);
    try std.testing.expectEqual(@as(?bool, false), config.compiler_options.source_map);
    try std.testing.expectEqualStrings("other", config.compiler_options.declaration_dir.?);
    try std.testing.expectEqual(@as(usize, 1), reset.files.len);
    try std.testing.expectEqualStrings("index.ts", reset.files[0]);
}

test "CLI: missing declaration directory reports TS6044 ownership" {
    var context: ParseContext = .{};
    try std.testing.expectError(error.MissingValue, parseArgsCtx(std.testing.allocator, &.{"--declarationDir"}, &context));
    try std.testing.expectEqualStrings("declarationDir", context.missing_value_option);
}

test "parseArgs: Home options support explicit enable and disable" {
    const argv = [_][]const u8{
        "--home-sound",
        "false",
        "--home-list-unmodeled-any",
        "index.ts",
    };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);

    try T.expectEqual(@as(?bool, false), opts.home_options.sound);
    try T.expectEqual(@as(?bool, true), opts.home_options.list_unmodeled_any);
    try T.expectEqual(@as(usize, 1), opts.files.len);
    try T.expectEqualStrings("index.ts", opts.files[0]);

    var compile_opts: ts_driver.CompileOptions = .{
        .home_options = .{ .sound = true, .list_unmodeled_any = true },
    };
    applyCompileOptions(&compile_opts, .{ .home_options = .{ .sound = false } });
    try T.expectEqual(@as(?bool, false), compile_opts.home_options.sound);
    try T.expectEqual(@as(?bool, true), compile_opts.home_options.list_unmodeled_any);
}

test "renderHelp: Home options only appear in expanded help" {
    const regular = try renderHelp(T.allocator, false);
    defer T.allocator.free(regular);
    try T.expect(std.mem.indexOf(u8, regular, "--home-sound") == null);

    const expanded = try renderHelp(T.allocator, true);
    defer T.allocator.free(expanded);
    try T.expect(std.mem.indexOf(u8, expanded, "--home-sound") != null);
    try T.expect(std.mem.indexOf(u8, expanded, "--home-list-unmodeled-any") != null);
}

test "parseArgs: --version sets show_version" {
    const argv = [_][]const u8{"--version"};
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expect(opts.show_version);
}

test "parseArgs: --help / -h / -?" {
    const variants = [_][]const u8{ "--help", "-h", "-?" };
    for (variants) |flag| {
        const argv = [_][]const u8{flag};
        const opts = try parseArgs(T.allocator, &argv);
        defer T.allocator.free(opts.files);
        try T.expect(opts.show_help);
    }
}

test "parseArgs: mixed flags + files" {
    const argv = [_][]const u8{ "--noEmit", "a.ts", "--strict", "b.ts" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(?bool, true), opts.no_emit);
    try T.expectEqual(@as(?bool, true), opts.strict);
    try T.expectEqual(@as(usize, 2), opts.files.len);
    try T.expectEqualStrings("a.ts", opts.files[0]);
    try T.expectEqualStrings("b.ts", opts.files[1]);
}

test "parseArgs: --listFiles / --listFilesOnly / --showConfig / --init" {
    const argv = [_][]const u8{ "--listFiles", "--listFilesOnly", "--showConfig", "--init" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expect(opts.list_files);
    try T.expect(opts.list_files_only);
    try T.expect(opts.show_config);
    try T.expect(opts.init_config);
}

test "parseArgsCtx: trailing --outDir captures missing-value option for TS6044" {
    var ctx: ParseContext = .{};
    const argv = [_][]const u8{"--outDir"};
    try T.expectError(error.MissingValue, parseArgsCtx(T.allocator, &argv, &ctx));
    try T.expectEqualStrings("outDir", ctx.missing_value_option);
}

test "parseArgsCtx: trailing value-flags each report their canonical name" {
    const cases = [_]struct { flag: []const u8, name: []const u8 }{
        .{ .flag = "--project", .name = "project" },
        .{ .flag = "-p", .name = "project" },
        .{ .flag = "--target", .name = "target" },
        .{ .flag = "--module", .name = "module" },
        .{ .flag = "--jsx", .name = "jsx" },
        .{ .flag = "--maxNodeModuleJsDepth", .name = "maxNodeModuleJsDepth" },
    };
    for (cases) |c| {
        var ctx: ParseContext = .{};
        const argv = [_][]const u8{c.flag};
        try T.expectError(error.MissingValue, parseArgsCtx(T.allocator, &argv, &ctx));
        try T.expectEqualStrings(c.name, ctx.missing_value_option);
    }
}

test "parseArgsCtx: flag with a value does not set missing-value option" {
    var ctx: ParseContext = .{};
    const argv = [_][]const u8{ "--outDir", "dist" };
    const opts = try parseArgsCtx(T.allocator, &argv, &ctx);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("dist", opts.out_dir.?);
    try T.expectEqualStrings("", ctx.missing_value_option);
}

test "parseArgsCtx: invalid enum option values report TS6046 context" {
    const cases = [_]struct { flag: []const u8, value: []const u8, name: []const u8 }{
        .{ .flag = "--module", .value = "nope", .name = "module" },
        .{ .flag = "--moduleResolution", .value = "nope", .name = "moduleResolution" },
        .{ .flag = "--target", .value = "nope", .name = "target" },
        .{ .flag = "--jsx", .value = "nope", .name = "jsx" },
    };
    for (cases) |c| {
        var ctx: ParseContext = .{};
        const argv = [_][]const u8{ c.flag, c.value };
        try T.expectError(error.InvalidEnumOption, parseArgsCtx(T.allocator, &argv, &ctx));
        try T.expectEqualStrings(c.name, ctx.enum_option);
        try T.expect(ctx.enum_allowed_values.len > 0);
    }
}

test "parseArgsCtx: enum option equals forms validate and parse" {
    const argv = [_][]const u8{ "--module=preserve", "--moduleResolution=bundler", "--target=es2025", "--jsx=react-jsx" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqualStrings("preserve", opts.module.?);
    try T.expectEqualStrings("bundler", opts.module_resolution.?);
    try T.expectEqualStrings("es2025", opts.target.?);
    try T.expectEqualStrings("react-jsx", opts.jsx.?);
}

test "parseArgsCtx: watch option type mismatch reports TS5080 context" {
    var ctx_number: ParseContext = .{};
    const bad_number = [_][]const u8{ "--watchInterval", "soon" };
    try T.expectError(error.WatchOptionTypeMismatch, parseArgsCtx(T.allocator, &bad_number, &ctx_number));
    try T.expectEqualStrings("watchInterval", ctx_number.watch_option);
    try T.expectEqualStrings("number", ctx_number.watch_option_type);

    var ctx_enum_missing: ParseContext = .{};
    const missing_enum = [_][]const u8{"--fallbackPolling"};
    try T.expectError(error.WatchOptionTypeMismatch, parseArgsCtx(T.allocator, &missing_enum, &ctx_enum_missing));
    try T.expectEqualStrings("fallbackPolling", ctx_enum_missing.watch_option);
    try T.expectEqualStrings("string", ctx_enum_missing.watch_option_type);
}

test "parseArgsCtx: watch options consume values without becoming files" {
    const argv = [_][]const u8{
        "--watchFile",
        "UseFsEvents",
        "--watchInterval=1000",
        "--synchronousWatchDirectory",
        "false",
        "--excludeFiles",
        "**/*.generated.ts",
        "index.ts",
    };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(usize, 1), opts.files.len);
    try T.expectEqualStrings("index.ts", opts.files[0]);
}

test "parseArgsCtx: tsconfig-only options reject non-null command-line values" {
    const cases = [_]struct { flag: []const u8, name: []const u8 }{
        .{ .flag = "--paths", .name = "paths" },
        .{ .flag = "--rootDirs", .name = "rootDirs" },
    };
    for (cases) |c| {
        var ctx: ParseContext = .{};
        const argv = [_][]const u8{ c.flag, "foo" };
        try T.expectError(error.ConfigOnlyOption, parseArgsCtx(T.allocator, &argv, &ctx));
        try T.expectEqualStrings(c.name, ctx.config_only_option);
    }
}

test "parseArgsCtx: tsconfig-only options reject missing command-line values" {
    var ctx: ParseContext = .{};
    const argv = [_][]const u8{"--paths"};
    try T.expectError(error.ConfigOnlyOption, parseArgsCtx(T.allocator, &argv, &ctx));
    try T.expectEqualStrings("paths", ctx.config_only_option);
}

test "parseArgsCtx: tsconfig-only options accept null command-line reset" {
    const argv = [_][]const u8{ "--paths", "null", "--rootDirs", "null", "index.ts" };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(usize, 1), opts.files.len);
    try T.expectEqualStrings("index.ts", opts.files[0]);
}

test "parseArgsCtx: boolean tsconfig-only options reject true command-line values" {
    const cases = [_]struct { flag: []const u8, name: []const u8 }{
        .{ .flag = "--composite", .name = "composite" },
        .{ .flag = "--disableSourceOfProjectReferenceRedirect", .name = "disableSourceOfProjectReferenceRedirect" },
        .{ .flag = "--disableSolutionSearching", .name = "disableSolutionSearching" },
        .{ .flag = "--disableReferencedProjectLoad", .name = "disableReferencedProjectLoad" },
    };
    for (cases) |c| {
        var ctx: ParseContext = .{};
        const argv = [_][]const u8{ c.flag, "true" };
        try T.expectError(error.ConfigOnlyBooleanOption, parseArgsCtx(T.allocator, &argv, &ctx));
        try T.expectEqualStrings(c.name, ctx.config_only_option);
    }
}

test "parseArgsCtx: boolean tsconfig-only options reject missing command-line values" {
    var ctx: ParseContext = .{};
    const argv = [_][]const u8{"--composite"};
    try T.expectError(error.ConfigOnlyBooleanOption, parseArgsCtx(T.allocator, &argv, &ctx));
    try T.expectEqualStrings("composite", ctx.config_only_option);
}

test "parseArgsCtx: boolean tsconfig-only options accept false or null command-line reset" {
    const argv = [_][]const u8{
        "--composite",
        "false",
        "--disableReferencedProjectLoad",
        "null",
        "index.ts",
    };
    const opts = try parseArgs(T.allocator, &argv);
    defer T.allocator.free(opts.files);
    try T.expectEqual(@as(usize, 1), opts.files.len);
    try T.expectEqualStrings("index.ts", opts.files[0]);
}

test "compilerOptionExpectsArgumentDiagnostic: TS6044 message text" {
    const msg = try compilerOptionExpectsArgumentDiagnostic(T.allocator, "outDir");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS6044: Compiler option 'outDir' expects an argument.",
        msg,
    );
}

test "watchOptionRequiresValueDiagnostic: TS5080 message text" {
    const msg = try watchOptionRequiresValueDiagnostic(T.allocator, "watchInterval", "number");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS5080: Watch option 'watchInterval' requires a value of type number.",
        msg,
    );
}

test "argumentForOptionMustBeDiagnostic: TS6046 message text" {
    const msg = try argumentForOptionMustBeDiagnostic(T.allocator, "moduleResolution", "'node16', 'nodenext', 'bundler'");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS6046: Argument for '--moduleResolution' option must be: 'node16', 'nodenext', 'bundler'.",
        msg,
    );
}

test "optionCanOnlyBeSpecifiedInTsconfigOrNullDiagnostic: TS6064 message text" {
    const msg = try optionCanOnlyBeSpecifiedInTsconfigOrNullDiagnostic(T.allocator, "paths");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS6064: Option 'paths' can only be specified in 'tsconfig.json' file or set to 'null' on command line.",
        msg,
    );
}

test "optionCanOnlyBeSpecifiedInTsconfigOrFalseOrNullDiagnostic: TS6230 message text" {
    const msg = try optionCanOnlyBeSpecifiedInTsconfigOrFalseOrNullDiagnostic(T.allocator, "composite");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS6230: Option 'composite' can only be specified in 'tsconfig.json' file or set to 'false' or 'null' on command line.",
        msg,
    );
}

test "dispatch: --version returns versionText to stdout" {
    var opts: Options = .{};
    opts.show_version = true;
    const r = dispatch(opts);
    try T.expectEqual(ExitCode.success, r.code);
    try T.expectEqualStrings("Version 0.1.0", r.stdout_text);
}

test "dispatch: --help returns helpText to stdout" {
    var opts: Options = .{};
    opts.show_help = true;
    const r = dispatch(opts);
    try T.expectEqual(ExitCode.success, r.code);
    try T.expect(std.mem.indexOf(u8, r.stdout_text, "Usage:") != null);
}

test "dispatch: missing input is a config error" {
    const opts: Options = .{};
    const r = dispatch(opts);
    try T.expectEqual(ExitCode.config_error, r.code);
    try T.expect(std.mem.indexOf(u8, r.stderr_text, "no input files") != null);
}

test "dispatch: --project sets up a compile run" {
    var opts: Options = .{};
    opts.project = "tsconfig.json";
    const r = dispatch(opts);
    try T.expectEqual(ExitCode.success, r.code);
}

test "options_table: every description/category code resolves in the catalogue" {
    // A row's `.code` / `.category` must point at a real catalogue entry —
    // a dangling code would render a blank `--help` line. (`0` means the
    // upstream decl carried no description, e.g. tsgo-only flags absent
    // from the upstream-derived catalogue.)
    for (all_options) |opt| {
        if (opt.code != 0) try T.expect(codes.lookup(opt.code) != null);
        if (opt.category != 0) try T.expect(codes.lookup(opt.category) != null);
        if (opt.default_code != 0) try T.expect(codes.lookup(opt.default_code) != null);
    }
}

test "renderHelp: simplified view renders simplified option descriptions" {
    const help = try renderHelp(T.allocator, false);
    defer T.allocator.free(help);
    try T.expect(std.mem.indexOf(u8, help, "tsc: The TypeScript Compiler") != null);
    try T.expect(std.mem.indexOf(u8, help, "Usage:") != null);
    try T.expect(std.mem.indexOf(u8, help, "COMMON COMMANDS") != null);
    try T.expect(std.mem.indexOf(u8, help, "Compiles the current project (tsconfig.json in the working directory.)") != null);
    try T.expect(std.mem.indexOf(u8, help, "Compiles the TypeScript project located at the specified path.") != null);
    try T.expect(std.mem.indexOf(u8, help, "COMMAND LINE FLAGS") != null);
    try T.expect(std.mem.indexOf(u8, help, "COMMON COMPILER OPTIONS") != null);
    try T.expect(std.mem.indexOf(u8, help, "You can learn about all of the compiler options at https://aka.ms/tsc") != null);
    try T.expect(std.mem.indexOf(u8, help, "type: boolean") != null);
    try T.expect(std.mem.indexOf(u8, help, "one of: es6/es2015") != null);
    try T.expect(std.mem.indexOf(u8, help, "one or more: es5") != null);
    // `--watch` / `--strict` are ShowInSimplifiedHelpView; their catalogue
    // descriptions must appear in the default view.
    try T.expect(std.mem.indexOf(u8, help, "Watch input files.") != null);
    try T.expect(std.mem.indexOf(u8, help, "Enable all strict type-checking options.") != null);
    try T.expect(std.mem.indexOf(u8, help, "--build, -b") != null);
    try T.expect(std.mem.indexOf(u8, help, "Build one or more projects and their dependencies, if out of date") != null);
    // `traceResolution` is not ShowInSimplifiedHelpView — it must NOT leak
    // into the default view.
    try T.expect(std.mem.indexOf(u8, help, "--traceResolution") == null);
}

test "renderHelp: --all view includes advanced options and category headers" {
    const help = try renderHelp(T.allocator, true);
    defer T.allocator.free(help);
    try T.expect(std.mem.indexOf(u8, help, "ALL COMPILER OPTIONS") != null);
    try T.expect(std.mem.indexOf(u8, help, "WATCH OPTIONS") != null);
    try T.expect(std.mem.indexOf(u8, help, "BUILD OPTIONS") != null);
    try T.expect(std.mem.indexOf(u8, help, "Including --watch, -w will start watching the current project for the file changes.") != null);
    try T.expect(std.mem.indexOf(u8, help, "https://aka.ms/tsc-composite-builds") != null);
    // `traceResolution` is advanced-only; it appears under --all.
    try T.expect(std.mem.indexOf(u8, help, "--traceResolution") != null);
    try T.expect(std.mem.indexOf(u8, help, "Log paths used during the 'moduleResolution' process.") != null);
    // Simplified options still render under --all too.
    try T.expect(std.mem.indexOf(u8, help, "--target, -t") != null);
}

test "renderHelp: --all view renders diagnostic-backed default descriptions" {
    const help = try renderHelp(T.allocator, true);
    defer T.allocator.free(help);
    try T.expect(std.mem.indexOf(u8, help, "--resolvePackageJsonExports") != null);
    try T.expect(std.mem.indexOf(u8, help, "default: `true` when 'moduleResolution' is 'node16', 'nodenext', or 'bundler'; otherwise `false`.") != null);
}

test "renderHelp: option names carry their short alias" {
    const help = try renderHelp(T.allocator, false);
    defer T.allocator.free(help);
    try T.expect(std.mem.indexOf(u8, help, "--watch, -w") != null);
}

test "tsconfigAlreadyDefinedDiagnostic: TS5054 message text" {
    const msg = try tsconfigAlreadyDefinedDiagnostic(T.allocator, "/proj/tsconfig.json");
    defer T.allocator.free(msg);
    try T.expectEqualStrings(
        "error TS5054: A 'tsconfig.json' file is already defined at: '/proj/tsconfig.json'.",
        msg,
    );
}

test "defaultTsconfigContents parses as a tsconfig object" {
    // --init must write a config Home itself can load.
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), defaultTsconfigContents);
    try T.expect(!cfg.root_not_object);
    try T.expectEqual(@as(?bool, true), cfg.compiler_options.strict);
}

test "defaultTsconfigContentsWithDiagnostics includes TS95110 header" {
    const text = try defaultTsconfigContentsWithDiagnostics(T.allocator);
    defer T.allocator.free(text);
    try T.expect(std.mem.indexOf(u8, text, "// Visit https://aka.ms/tsconfig to read more about this file") != null);

    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), text);
    try T.expect(!cfg.root_not_object);
    try T.expectEqual(@as(?bool, true), cfg.compiler_options.strict);
}

test "couldNotWriteFileDiagnostic: TS5033 message text" {
    const msg = try couldNotWriteFileDiagnostic(T.allocator, "dist/a.js", "AccessDenied");
    defer T.allocator.free(msg);
    try T.expectEqualStrings("error TS5033: Could not write file 'dist/a.js': AccessDenied.", msg);
}

test "detectOutputCollisions: TS5055 when output overwrites an input" {
    const inputs = [_][]const u8{ "src/a.ts", "src/b.js" };
    // Emitting a.ts to a.js (fine) but b.js would overwrite the input b.js.
    const outputs = [_][]const u8{ "src/a.js", "src/b.js" };
    const cols = try detectOutputCollisions(T.allocator, &inputs, &outputs, true);
    defer T.allocator.free(cols);
    try T.expectEqual(@as(usize, 1), cols.len);
    try T.expectEqual(@as(u32, 5055), cols[0].code);
    try T.expectEqualStrings("src/b.js", cols[0].output_path);
    try T.expect(!cols[0].add_tsconfig_hint); // has_config = true
}

test "detectOutputCollisions: TS5055 adds the TS5068 hint without a config" {
    const inputs = [_][]const u8{"a.js"};
    const outputs = [_][]const u8{"a.js"};
    const cols = try detectOutputCollisions(T.allocator, &inputs, &outputs, false);
    defer T.allocator.free(cols);
    try T.expectEqual(@as(usize, 1), cols.len);
    try T.expectEqual(@as(u32, 5055), cols[0].code);
    try T.expect(cols[0].add_tsconfig_hint);
}

test "detectOutputCollisions: TS5056 when two inputs map to the same output" {
    const inputs = [_][]const u8{ "src/a.ts", "src/a.tsx" };
    // Both emit to the same a.js.
    const outputs = [_][]const u8{ "dist/a.js", "dist/a.js" };
    const cols = try detectOutputCollisions(T.allocator, &inputs, &outputs, true);
    defer T.allocator.free(cols);
    try T.expectEqual(@as(usize, 1), cols.len);
    try T.expectEqual(@as(u32, 5056), cols[0].code);
    try T.expectEqualStrings("dist/a.js", cols[0].output_path);
}

test "detectOutputCollisions: clean outputs produce no diagnostics" {
    const inputs = [_][]const u8{ "src/a.ts", "src/b.ts" };
    const outputs = [_][]const u8{ "dist/a.js", "dist/b.js" };
    const cols = try detectOutputCollisions(T.allocator, &inputs, &outputs, true);
    defer T.allocator.free(cols);
    try T.expectEqual(@as(usize, 0), cols.len);
}

test "cannotReadFileDiagnostic / unterminatedResponseFileStringDiagnostic message text" {
    const m1 = try cannotReadFileDiagnostic(T.allocator, "args.txt");
    defer T.allocator.free(m1);
    try T.expectEqualStrings("error TS5083: Cannot read file 'args.txt'.", m1);
    const m2 = try unterminatedResponseFileStringDiagnostic(T.allocator, "args.txt");
    defer T.allocator.free(m2);
    try T.expectEqualStrings("error TS6045: Unterminated quoted string in response file 'args.txt'.", m2);
}

test "tokenizeResponseFile: whitespace and quoted args" {
    const r = try tokenizeResponseFile(T.allocator, "  --strict\n  --outDir \"my dir\"\t--noEmit ");
    defer T.allocator.free(r.args);
    try T.expect(!r.unterminated);
    try T.expectEqual(@as(usize, 4), r.args.len);
    try T.expectEqualStrings("--strict", r.args[0]);
    try T.expectEqualStrings("--outDir", r.args[1]);
    try T.expectEqualStrings("my dir", r.args[2]);
    try T.expectEqualStrings("--noEmit", r.args[3]);
}

test "tokenizeResponseFile: unterminated quote flags TS6045 and drops the partial token" {
    const r = try tokenizeResponseFile(T.allocator, "--outDir \"unclosed");
    defer T.allocator.free(r.args);
    try T.expect(r.unterminated);
    try T.expectEqual(@as(usize, 1), r.args.len);
    try T.expectEqualStrings("--outDir", r.args[0]);
}

test "tokenizeResponseFile: empty / whitespace-only yields no args" {
    const r = try tokenizeResponseFile(T.allocator, "   \n\t  ");
    defer T.allocator.free(r.args);
    try T.expect(!r.unterminated);
    try T.expectEqual(@as(usize, 0), r.args.len);
}

fn buildDiagHas(p: BuildParse, needle: []const u8) bool {
    for (p.diagnostics) |d| {
        if (std.mem.indexOf(u8, d, needle) != null) return true;
    }
    return false;
}

test "parseBuildArgs: valid build flags set options, no diagnostics" {
    var p = try parseBuildArgs(T.allocator, &.{ "--verbose", "--force", "--builders", "4", "./proj" });
    defer p.deinit(T.allocator);
    try T.expect(p.options.verbose);
    try T.expect(p.options.force);
    try T.expectEqual(@as(?u32, 4), p.options.builders);
    try T.expectEqual(@as(usize, 1), p.projects.len);
    try T.expectEqualStrings("./proj", p.projects[0]);
    try T.expectEqual(@as(usize, 0), p.diagnostics.len);
}

test "parseBuildArgs: short aliases resolve (-v/-f/-b)" {
    var p = try parseBuildArgs(T.allocator, &.{ "-v", "-f" });
    defer p.deinit(T.allocator);
    try T.expect(p.options.verbose);
    try T.expect(p.options.force);
    try T.expectEqual(@as(usize, 0), p.diagnostics.len);
}

test "parseBuildArgs: no projects defaults to '.'" {
    var p = try parseBuildArgs(T.allocator, &.{"--dry"});
    defer p.deinit(T.allocator);
    try T.expectEqual(@as(usize, 1), p.projects.len);
    try T.expectEqualStrings(".", p.projects[0]);
}

test "parseBuildArgs: TS5094 for a compiler option in build mode" {
    var p = try parseBuildArgs(T.allocator, &.{"--strict"});
    defer p.deinit(T.allocator);
    try T.expect(buildDiagHas(p, "error TS5094: Compiler option '--strict' may not be used with '--build'."));
}

test "parseBuildArgs: TS5073 when builders has no numeric value" {
    var p = try parseBuildArgs(T.allocator, &.{ "--builders", "--verbose" });
    defer p.deinit(T.allocator);
    try T.expect(buildDiagHas(p, "error TS5073: Build option 'builders' requires a value of type number."));
    try T.expect(p.options.verbose); // --verbose still parsed
}

test "parseBuildArgs: TS5077 did-you-mean for a near-miss build option" {
    var p = try parseBuildArgs(T.allocator, &.{"--verbos"});
    defer p.deinit(T.allocator);
    try T.expect(buildDiagHas(p, "error TS5077: Unknown build option 'verbos'. Did you mean 'verbose'?"));
}

test "parseBuildArgs: TS5072 for a wholly-unknown build option" {
    var p = try parseBuildArgs(T.allocator, &.{"--zzzqqq"});
    defer p.deinit(T.allocator);
    try T.expect(buildDiagHas(p, "error TS5072: Unknown build option 'zzzqqq'."));
}

test "parseBuildArgs: TS6370 for clean+force and clean+verbose" {
    var p = try parseBuildArgs(T.allocator, &.{ "--clean", "--force" });
    defer p.deinit(T.allocator);
    try T.expect(buildDiagHas(p, "error TS6370: Options 'clean' and 'force' cannot be combined."));
    var p2 = try parseBuildArgs(T.allocator, &.{ "--clean", "--verbose" });
    defer p2.deinit(T.allocator);
    try T.expect(buildDiagHas(p2, "error TS6370: Options 'clean' and 'verbose' cannot be combined."));
}

test "topoSortProjects: dependencies are ordered before dependents" {
    // app → lib → core. Build order must be core, lib, app.
    const nodes = [_]ProjectNode{
        .{ .name = "app", .deps = &.{1} },
        .{ .name = "lib", .deps = &.{2} },
        .{ .name = "core", .deps = &.{} },
    };
    var r = try topoSortProjects(T.allocator, &nodes);
    defer r.deinit(T.allocator);
    try T.expect(r.cycle == null);
    try T.expectEqual(@as(usize, 3), r.order.len);
    // core (2) before lib (1) before app (0)
    try T.expectEqual(@as(usize, 2), r.order[0]);
    try T.expectEqual(@as(usize, 1), r.order[1]);
    try T.expectEqual(@as(usize, 0), r.order[2]);
}

test "topoSortProjects: diamond graph orders each dep before dependents" {
    // a → b,c ; b → d ; c → d. d must come first, a last.
    const nodes = [_]ProjectNode{
        .{ .name = "a", .deps = &.{ 1, 2 } },
        .{ .name = "b", .deps = &.{3} },
        .{ .name = "c", .deps = &.{3} },
        .{ .name = "d", .deps = &.{} },
    };
    var r = try topoSortProjects(T.allocator, &nodes);
    defer r.deinit(T.allocator);
    try T.expect(r.cycle == null);
    try T.expectEqual(@as(usize, 3), r.order[0]); // d first
    try T.expectEqual(@as(usize, 0), r.order[r.order.len - 1]); // a last
}

test "topoSortProjects: detects a cycle and reports the path" {
    // a → b → c → a.
    const nodes = [_]ProjectNode{
        .{ .name = "a", .deps = &.{1} },
        .{ .name = "b", .deps = &.{2} },
        .{ .name = "c", .deps = &.{0} },
    };
    var r = try topoSortProjects(T.allocator, &nodes);
    defer r.deinit(T.allocator);
    try T.expect(r.cycle != null);
    const c = r.cycle.?;
    // Path starts and ends at the same node (a … a).
    try T.expectEqualStrings(c[0], c[c.len - 1]);
    try T.expect(c.len >= 4); // a, b, c, a
}

test "projectReferenceCycleDiagnostic: TS6202 message joins names with newlines" {
    const names = [_][]const u8{ "a/tsconfig.json", "b/tsconfig.json", "a/tsconfig.json" };
    const msg = try projectReferenceCycleDiagnostic(T.allocator, &names);
    defer T.allocator.free(msg);
    try T.expect(std.mem.startsWith(u8, msg, "error TS6202: Project references may not form a circular graph. Cycle detected:\n"));
    try T.expect(std.mem.indexOf(u8, msg, "a/tsconfig.json\nb/tsconfig.json\na/tsconfig.json") != null);
}

test "buildOnlyOptionInNormalMode: detects build-only flags for TS5093" {
    try T.expectEqualStrings("verbose", buildOnlyOptionInNormalMode("--verbose").?);
    try T.expectEqualStrings("clean", buildOnlyOptionInNormalMode("--clean").?);
    // A compiler option / non-build flag → null.
    try T.expect(buildOnlyOptionInNormalMode("--strict") == null);
    try T.expect(buildOnlyOptionInNormalMode("--noEmit") == null);
    // Short `-d` is declaration in normal mode, NOT build-only `dry`.
    try T.expect(buildOnlyOptionInNormalMode("-d") == null);
}

test "formatOutputCollision: TS5055 / TS5068 hint / TS5056 message text" {
    const m1 = try formatOutputCollision(T.allocator, .{ .code = 5055, .output_path = "a.js" });
    defer T.allocator.free(m1);
    try T.expectEqualStrings("error TS5055: Cannot write file 'a.js' because it would overwrite input file.", m1);

    const m2 = try formatOutputCollision(T.allocator, .{ .code = 5055, .output_path = "a.js", .add_tsconfig_hint = true });
    defer T.allocator.free(m2);
    try T.expect(std.mem.indexOf(u8, m2, "error TS5055:") != null);
    try T.expect(std.mem.indexOf(u8, m2, "Adding a tsconfig.json file will help organize") != null);
    try T.expect(std.mem.indexOf(u8, m2, "https://aka.ms/tsconfig") != null);

    const m3 = try formatOutputCollision(T.allocator, .{ .code = 5056, .output_path = "a.js" });
    defer T.allocator.free(m3);
    try T.expectEqualStrings("error TS5056: Cannot write file 'a.js' because it would be overwritten by multiple input files.", m3);
}

test "CLI: JSON resolution boolean aliases override config and direct options" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "--resolveJsonModule", "--RESOLVEJSONMODULE", "-resolveJsonModule" }) |flag| {
        for ([_]bool{ true, false }) |enabled| {
            const opts = try parseArgs(T.allocator, &.{ flag, if (enabled) "true" else "false" });
            defer T.allocator.free(opts.files);
            var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
            cfg.compiler_options.resolve_json_module = !enabled;
            var direct: ts_driver.CompileOptions = .{};
            try applyConfigOverrides(T.allocator, &cfg, opts);
            applyCompileOptions(&direct, opts);
            try T.expectEqual(@as(?bool, enabled), cfg.compiler_options.resolve_json_module);
            try T.expectEqual(enabled, ts_driver.effectiveResolveJsonModule(direct));
        }
    }
}

test {
    _ = run_check;
}

test "parseArgsCtx: unknown options fail before consuming an input file" {
    var ctx: ParseContext = .{};
    const result = parseArgsCtx(T.allocator, &.{ "--invalidRootControlOption", "main.ts" }, &ctx) catch |err| {
        try T.expectEqual(error.UnknownFlag, err);
        try T.expectEqualStrings("--invalidRootControlOption", ctx.unknown_option);
        return;
    };
    defer T.allocator.free(result.files);
    return error.TestExpectedUnknownFlag;
}

test "parseArgs: known boolean metadata does not consume a positional file" {
    for ([_][]const []const u8{
        &.{ "--extendedDiagnostics", "main.ts" },
        &.{ "--extendedDiagnostics", "false", "main.ts" },
        &.{ "--locale", "en", "main.ts" },
    }) |args| {
        const result = try parseArgs(T.allocator, args);
        defer T.allocator.free(result.files);
        try T.expectEqual(@as(usize, 1), result.files.len);
        try T.expectEqualStrings("main.ts", result.files[0]);
    }
}

test "parseArgsCtx: unknown flag after positional files releases partial argument storage" {
    var ctx: ParseContext = .{};
    try T.expectError(error.UnknownFlag, parseArgsCtx(T.allocator, &.{ "main.ts", "--invalidRootControlOption" }, &ctx));
    try T.expectEqualStrings("--invalidRootControlOption", ctx.unknown_option);
}

test "unknownCompilerOptionDiagnostic: TS5023 retains authored option spelling" {
    const message = try unknownCompilerOptionDiagnostic(T.allocator, "--invalidRootControlOption");
    defer T.allocator.free(message);
    try T.expectEqualStrings("error TS5023: Unknown compiler option '--invalidRootControlOption'.", message);
}

test "CLI: library lists replace project selection and preserve aliases" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "--lib", "--LIB", "-lib" }) |flag| {
        const opts = try parseArgs(T.allocator, &.{ flag, "ES5, ES2015.Promise", "main.ts" });
        defer T.allocator.free(opts.files);
        var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
            \\{"compilerOptions":{"lib":["ES2015.Symbol"]}}
        );
        try applyConfigOverrides(arena.allocator(), &cfg, opts);
        const libraries = cfg.compiler_options.lib.?;
        try T.expectEqual(@as(usize, 2), libraries.len);
        try T.expectEqualStrings("es5", libraries[0]);
        try T.expectEqualStrings("es2015.promise", libraries[1]);
        try T.expectEqualStrings("main.ts", opts.files[0]);
    }
    const opts = try parseArgs(T.allocator, &.{ "--lib", "ES5", "--lib", "" });
    defer T.allocator.free(opts.files);
    var cfg = try tsconfig_mod.parseString(T.allocator, arena.allocator(), "{}");
    try applyConfigOverrides(arena.allocator(), &cfg, opts);
    try T.expectEqual(@as(usize, 0), cfg.compiler_options.lib.?.len);
    var context: ParseContext = .{};
    try T.expectError(error.InvalidEnumOption, parseArgsCtx(T.allocator, &.{ "--lib", "invalid-library" }, &context));
    try T.expectEqualStrings("lib", context.enum_option);
    try T.expectError(error.MissingValue, parseArgsCtx(T.allocator, &.{"--lib"}, &context));
    try T.expectError(error.InvalidEnumOption, parseArgsCtx(T.allocator, &.{ "--lib", "lib.es5.d.ts" }, &context));
    const unicode = try parseArgs(T.allocator, &.{ "--lib", "ES5,ES2015.İTERABLE" });
    defer T.allocator.free(unicode.files);
    try applyConfigOverrides(arena.allocator(), &cfg, unicode);
    try T.expectEqualStrings("es2015.iterable", cfg.compiler_options.lib.?[1]);
}

test "CLI: library config overrides roll back on every allocation failure" {
    const Lifecycle = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(T.allocator);
            defer arena.deinit();
            var config = try tsconfig_mod.parseString(T.allocator, arena.allocator(),
                \\{"compilerOptions":{"lib":["es5"],"noLib":true}}
            );
            const original = config.compiler_options.lib.?;
            applyConfigOverrides(allocator, &config, .{ .lib = "es5,es2015.promise", .no_lib = false }) catch |err| {
                try T.expect(config.compiler_options.lib.?.ptr == original.ptr);
                try T.expectEqual(@as(?bool, true), config.compiler_options.no_lib);
                return err;
            };
            defer allocator.free(config.compiler_options.lib.?);
            try T.expectEqual(@as(?bool, false), config.compiler_options.no_lib);
            try T.expectEqual(@as(usize, 2), config.compiler_options.lib.?.len);
            try T.expectEqualStrings("es2015.promise", config.compiler_options.lib.?[1]);
        }
    };
    try T.checkAllAllocationFailures(T.allocator, Lifecycle.run, .{});
}
