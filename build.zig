const std = @import("std");
const native_bindings = @import("build-support/native_bindings.zig");

/// Node compatibility identity reported by every Home-owned runtime. Keep the
/// reduced repository-tool realm and the full Bun-compatible realm on this
/// single value so build-target boundaries cannot drift independently.
const reported_nodejs_version = "26.3.0";

/// Compile flags for the vendored SQLite amalgamation (Bun's feature set:
/// fast, small, threadsafe). Applied only when statically compiling sqlite3.c
/// on Linux/Windows/cross targets; macOS links the system libsqlite3 instead.
const sqlite_amalgamation_flags = [_][]const u8{
    "-Oz",
    "-ffunction-sections",
    "-fdata-sections",
    "-fno-unwind-tables",
    "-fno-asynchronous-unwind-tables",
    "-fomit-frame-pointer",
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_ENABLE_COLUMN_METADATA=1",
    "-DSQLITE_MAX_VARIABLE_NUMBER=250000",
    "-DSQLITE_ENABLE_RTREE=1",
    "-DSQLITE_ENABLE_FTS3=1",
    "-DSQLITE_ENABLE_FTS3_PARENTHESIS=1",
    "-DSQLITE_ENABLE_FTS5=1",
    "-DSQLITE_ENABLE_JSON1=1",
    "-DSQLITE_ENABLE_MATH_FUNCTIONS=1",
    "-DSQLITE_ENABLE_UPDATE_DELETE_LIMIT=1",
    "-DSQLITE_UDL_CAPABLE_PARSER=1",
    "-DSQLITE_DQS=0",
    "-DSQLITE_OMIT_DEPRECATED=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION=1",
    "-DSQLITE_OMIT_PROGRESS_CALLBACK=1",
    "-DSQLITE_OMIT_SHARED_CACHE=1",
    "-DSQLITE_OMIT_UTF16=1",
    "-Wno-incompatible-pointer-types-discards-qualifiers",
};

/// Resolve the active Xcode macOS SDK path. Panics if it can't be found -
/// only called from macOS-only branches.
fn macosSdkPath(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    return std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result) orelse
        std.debug.panic("could not locate macOS SDK via xcrun; is Xcode installed?", .{});
}

/// Link the system SQLite of macOS. Zig looks through the SDK by itself only for
/// a native target, so a cross build (Intel from Apple silicon) needs its paths,
/// for the frameworks that are linked next to SQLite too.
fn linkMacosSqlite(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    if (b.graph.host.result.os.tag == .macos and !target.query.isNative()) {
        const sdk = macosSdkPath(b, target);
        module.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr", "lib" }) });
        module.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System", "Library", "Frameworks" }) });
    }
    module.linkSystemLibrary("sqlite3", .{});
}

/// Helper function to create a package module with optional zig-test-framework
fn createPackage(
    b: *std.Build,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    test_framework: ?*std.Build.Module,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path(path),
        .target = target,
        .optimize = optimize,
    });
    // Add zig-test-framework if available
    if (test_framework) |tf| {
        module.addImport("zig-test-framework", tf);
    }
    return module;
}

fn testMatches(filter: ?[]const u8, name: []const u8) bool {
    if (filter) |needle| {
        return needle.len == 0 or std.mem.indexOf(u8, name, needle) != null;
    }
    return true;
}

fn splitTestFilters(b: *std.Build, csv: []const u8) []const []const u8 {
    const count = std.mem.count(u8, csv, ",") + 1;
    const filters = b.allocator.alloc([]const u8, count) catch @panic("out of memory");
    var parts = std.mem.splitScalar(u8, csv, ',');
    for (filters) |*filter| {
        const needle = std.mem.trim(u8, parts.next().?, " \t");
        if (needle.len == 0) @panic("ts-lsp-test-filters contains an empty filter");
        filter.* = needle;
    }
    return filters;
}

fn dependOnTest(
    test_step: *std.Build.Step,
    run_step: *std.Build.Step,
    filter: ?[]const u8,
    name: []const u8,
) void {
    if (testMatches(filter, name)) {
        test_step.dependOn(run_step);
    }
}

// Native JSC link: instead of Apple's system JavaScriptCore.framework (which
// lacks Bun's custom `Bun__*`/`JSC__*` bindings), link Bun's own built C++
// objects + the vendored WebKit static libs (+ Rust lib + macOS frameworks).
// Paths point at a local Bun release build (`bun scripts/build.ts --profile=release`).
// Gated: if the artifacts are absent we fall back to the system framework on macOS.
// Hermetic native runtime artifacts live under `.native/runtime/<os>-<arch>/{obj,webkit/lib}`
// (populated by `bun scripts/fetch-native-runtime-artifacts.mjs` from pinned, checksummed
// releases). Override at build time with `-Dnative-runtime-root=<path>` or the
// `HOME_NATIVE_RUNTIME_ROOT` / `HOME_BUN_OBJ_ROOT` / `HOME_BUN_WEBKIT_LIB` env vars.
const native_runtime_root_default = ".native/runtime";
const bun_obj_root_default = "~/Code/bun/build/release/obj";

// Pinned WebKit ABI version (`WEBKIT_VERSION`). JSC's ABI — the `JSType` enum table
// asserted in `packages/runtime/src/native/jstype_abi.cpp` above all — is only valid
// for this exact pinned build.
const bun_webkit_version = "cd821fecca0d39c8";
const link_bun_rust_archive = false;

fn targetOsArchSlug(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const os = switch (target.result.os.tag) {
        .linux => "linux",
        .windows => "windows",
        else => "macos",
    };
    const arch = switch (target.result.cpu.arch) {
        .x86_64 => "x64",
        else => "arm64",
    };
    return b.fmt("{s}-{s}", .{ os, arch });
}

fn resolveNativeRuntimePaths(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    cli_runtime_root: ?[]const u8,
) struct { obj_root: []const u8, webkit_lib: []const u8 } {
    const slug = targetOsArchSlug(b, target);
    const root_override = cli_runtime_root orelse b.graph.environ_map.get("HOME_NATIVE_RUNTIME_ROOT");
    if (root_override) |rt_root| {
        const expanded = expandTilde(b, rt_root);
        return .{
            .obj_root = b.fmt("{s}/{s}/obj", .{ expanded, slug }),
            .webkit_lib = b.fmt("{s}/{s}/webkit/lib", .{ expanded, slug }),
        };
    }

    // Prefer repo-local hermetic `.native/runtime/<os>-<arch>/` over legacy developer paths.
    const io = std.Io.Threaded.global_single_threaded.io();
    const hermetic_obj = b.fmt("{s}/{s}/obj", .{ native_runtime_root_default, slug });
    const hermetic_webkit_lib = b.fmt("{s}/{s}/webkit/lib", .{ native_runtime_root_default, slug });
    const has_hermetic = blk: {
        std.Io.Dir.cwd().access(io, b.fmt("{s}/{s}/webkit/include/JavaScriptCore/JSType.h", .{ native_runtime_root_default, slug }), .{}) catch break :blk false;
        break :blk true;
    };
    if (has_hermetic) {
        return .{
            .obj_root = hermetic_obj,
            .webkit_lib = hermetic_webkit_lib,
        };
    }

    return .{
        .obj_root = expandTilde(b, b.graph.environ_map.get("HOME_BUN_OBJ_ROOT") orelse bun_obj_root_default),
        .webkit_lib = expandTilde(b, b.graph.environ_map.get("HOME_BUN_WEBKIT_LIB") orelse defaultWebkitLib(b, target)),
    };
}

/// Expand a leading `~/` (or a bare `~`) through $HOME so the machine-specific
/// artifact defaults above resolve on any contributor's machine.
fn expandTilde(b: *std.Build, path: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, path, "~")) return path;
    const home = b.graph.environ_map.get("HOME") orelse return path;
    if (path.len == 1) return home;
    if (path[1] != '/') return path; // `~user/` expansion is not supported
    return b.fmt("{s}{s}", .{ home, path[1..] });
}

/// Bun names its WebKit cache `webkit-<version>-<os>-<arch>`, so the default
/// has to follow the build target rather than assume the host.
fn defaultWebkitLib(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    const os = switch (target.result.os.tag) {
        .linux => "linux",
        .windows => "windows",
        else => "macos",
    };
    const arch = switch (target.result.cpu.arch) {
        .x86_64 => "x64",
        else => "arm64",
    };
    return b.fmt("~/.bun/build-cache/webkit-{s}-{s}-{s}/lib", .{ bun_webkit_version, os, arch });
}

const native_vendor_roots = [_][]const u8{
    "vendor/tinycc/", // bun:ffi JIT backend (with environment.enable_tinycc)
    "vendor/mimalloc/", // real mi_* (Phase 12.2 re-attach); shim exports gate off under enable_jsc
    "vendor/boringssl/",
    "vendor/cares/",
    "vendor/hdrhistogram/",
    "vendor/highway/",
    "vendor/libarchive/",
    "vendor/libdeflate/",
    "vendor/libjpeg-turbo/",
    "vendor/libspng/",
    "vendor/libwebp/",
    "vendor/lsqpack/",
    "vendor/lshpack/",
    "vendor/lsquic/",
    "vendor/picohttpparser/",
    "vendor/tinycc/",
    "vendor/zstd/",
};

const native_skip_paths = [_][]const u8{
    "codegen/WebCoreJSBuiltins.cpp.o", // contains Home-owned core stream builtin bodies
    "src/jsc/bindings/uv-posix-stubs.c.o",
    "packages/bun-usockets/src/eventing/epoll_kqueue.c.o", // compiled from Home
    "packages/bun-usockets/src/context.c.o", // compiled from Home
    "packages/bun-usockets/src/loop.c.o", // compiled from Home

    "src/jsc/bindings/napi.cpp.o",
    "src/jsc/bindings/BunProcess.cpp.o", // compiled from Home's implementation below
    "unified/UnifiedSource-src_jsc_bindings-1.cpp.o", // contains the Home-owned builtin registry
    "unified/UnifiedSource-src_jsc_bindings-0.cpp.o", // contains Home-owned WorkerGlobalScope
    "unified/UnifiedSource-src_jsc_bindings-5.cpp.o", // contains Home-owned terminal width
    "unified/UnifiedSource-src_jsc_modules-0.cpp.o", // contains Home-owned util type predicates
    "unified/UnifiedSource-src_jsc_bindings-2.cpp.o", // contains Home-owned StringDecoder
    "unified/UnifiedSource-src_jsc_bindings-3.cpp.o", // contains Home-owned async-context host functions
    "unified/UnifiedSource-src_jsc_bindings-4.cpp.o", // contains Home-owned ScriptExecutionContext
    "unified/UnifiedSource-src_jsc_bindings_webcore-0.cpp.o", // contains Home-owned BroadcastChannel and registry
    "unified/UnifiedSource-src_jsc_bindings_webcore-1.cpp.o", // contains Home-owned AbortSignal and JSBroadcastChannel
    "unified/UnifiedSource-src_jsc_bindings_webcore-2.cpp.o", // contains Home-owned JSMessagePort and JSMessageEvent
    "unified/UnifiedSource-src_jsc_bindings_webcore-3.cpp.o", // contains Home-owned MessagePort, MessageEvent and JSWorker
    "unified/UnifiedSource-src_jsc_bindings_webcore-4.cpp.o", // contains Home-owned MessagePortPipe
    "unified/UnifiedSource-src_jsc_bindings_webcore-5.cpp.o", // contains Home-owned Worker
    "unified/UnifiedSource-src_uws_sys-0.cpp.o", // contains Home-owned uWS parser and C ABI
    "unified/UnifiedSource-src_jsc_bindings_node_crypto-0.cpp.o", // contains Home-owned Node crypto
    "unified/UnifiedSource-src_jsc_bindings_node_crypto-1.cpp.o", // contains Home-owned Node crypto key objects
    "src/jsc/bindings/ProcessBindingConstants.cpp.o", // compiled from Home
    "src/jsc/bindings/ProcessBindingUV.cpp.o", // compiled from Home
    "src/jsc/bindings/JSBuffer.cpp.o", // compiled from Home
    "src/jsc/bindings/sqlite/JSSQLStatement.cpp.o", // compiled from Home
    "src/jsc/bindings/ZigGlobalObject.cpp.o", // full global implementation compiled from Home
    "src/jsc/bindings/webcore/JSPerformance.cpp.o", // compiled from Home
    "src/jsc/bindings/webcore/ResourceTiming.cpp.o", // compiled from Home
    "src/jsc/bindings/webcore/PerformanceResourceTiming.cpp.o", // compiled from Home
    "src/jsc/bindings/webcore/NetworkLoadMetrics.cpp.o", // compiled from Home
    "src/jsc/bindings/webcore/SerializedScriptValue.cpp.o", // contains Home-owned KeyObject structured cloning
};

fn shouldLinkBunObject(path: []const u8) bool {
    for (native_skip_paths) |skip| {
        if (std.mem.eql(u8, path, skip)) return false;
    }

    if (std.mem.startsWith(u8, path, "vendor/")) {
        for (native_vendor_roots) |root| {
            if (std.mem.startsWith(u8, path, root)) return true;
        }
        return false;
    }

    return true;
}

/// Links Bun's private JSC/WebCore object graph when its pinned native build is
/// available. The return value records whether Bun-specific callback invariants
/// (such as its thread-local AtomStringTable repair) are available to Zig code.
fn linkBunNative(b: *std.Build, m: *std.Build.Module, target: std.Build.ResolvedTarget, have_lolhtml: bool, cli_runtime_root: ?[]const u8) bool {
    m.linkSystemLibrary("c++", .{});
    m.linkSystemLibrary("uv", .{});
    if (target.result.os.tag == .macos) {
        m.linkSystemLibrary("icucore", .{});
    } else {
        m.linkSystemLibrary("icuuc", .{});
        m.linkSystemLibrary("icui18n", .{});
    }

    // Resolve hermetic runtime object dir + WebKit lib dir (prefers `-Dnative-runtime-root`,
    // `.native/runtime/<os>-<arch>`, or `HOME_NATIVE_RUNTIME_ROOT`, falling back to legacy paths).
    const rt_paths = resolveNativeRuntimePaths(b, target, cli_runtime_root);
    const bun_obj_root = rt_paths.obj_root;
    const bun_webkit_lib = rt_paths.webkit_lib;
    const bun_webkit_root = std.fs.path.dirname(bun_webkit_lib) orelse bun_webkit_lib;
    // Native selection observes SDK presence and a recursive object listing.
    // The pinned maker leaves metadata/directory configuration dependencies
    // unimplemented. Declare these untracked observations with the build API
    // so restored or removed artifacts cannot leave a stale native graph.
    b.graph.poisonCache();

    m.addIncludePath(.{ .cwd_relative = b.fmt("{s}/include", .{bun_webkit_root}) });

    // Fork std: filesystem moved to `std.Io.Dir` (io-parameterized).
    const io = std.Io.Threaded.global_single_threaded.io();

    // Linking Bun's objects against a WebKit that is merely absent produces a
    // link failure; linking them against the WRONG WebKit compiles and then
    // misreads every JSC cell tag. Neither is worth diagnosing from the
    // resulting wall of C++ errors, so name the expected build up front.
    const jstype_header = b.fmt("{s}/include/JavaScriptCore/JSType.h", .{bun_webkit_root});
    const header_check = if (std.fs.path.isAbsolute(jstype_header))
        std.Io.Dir.accessAbsolute(io, jstype_header, .{})
    else
        std.Io.Dir.cwd().access(io, jstype_header, .{});
    header_check catch {
        if (target.result.os.tag == .macos) m.linkFramework("JavaScriptCore", .{});
        std.debug.print(
            \\warn: pinned WebKit ({s}) not found at {s}; falling back to system JavaScriptCore (macOS only).
            \\      Populate hermetic checksummed artifacts for your target with:
            \\        bun scripts/fetch-native-runtime-artifacts.mjs --target {s}
            \\      or set HOME_NATIVE_RUNTIME_ROOT / HOME_BUN_WEBKIT_LIB.
            \\
        , .{ bun_webkit_version, bun_webkit_lib, targetOsArchSlug(b, target) });
        return false;
    };

    // If Bun's objects aren't present, fall back to the system framework.
    var dir = (if (std.fs.path.isAbsolute(bun_obj_root))
        std.Io.Dir.openDirAbsolute(io, bun_obj_root, .{ .iterate = true })
    else
        std.Io.Dir.cwd().openDir(io, bun_obj_root, .{ .iterate = true })) catch {
        if (target.result.os.tag == .macos) m.linkFramework("JavaScriptCore", .{});
        std.debug.print("warn: Bun native objects not found at {s}; using system JavaScriptCore\n", .{bun_obj_root});
        return false;
    };
    defer dir.close(io);

    // This target lets CI verify and cache owned C++ units independently of
    // the full compiler executable. The executable links these same objects.
    const native_binding_step = b.step("native-runtime-bindings", "Compile Home-owned native runtime binding objects");
    const owned_objects = [_]std.Build.LazyPath{
        native_bindings.processObject(b, bun_obj_root, bun_webkit_root),
        native_bindings.registryObject(b, bun_obj_root),
        native_bindings.scriptExecutionContextObject(b, bun_obj_root),
        native_bindings.napiObject(b, bun_obj_root),
        native_bindings.globalGcObject(b, bun_obj_root),
        native_bindings.inspectorControllerObject(b, bun_obj_root),
        native_bindings.globalObject(b, bun_obj_root),
        native_bindings.messagePortObject(b, bun_obj_root),
        native_bindings.messagePortPipeObject(b, bun_obj_root),
        native_bindings.workerObject(b, bun_obj_root),
        native_bindings.workerScopeObject(b, bun_obj_root),
        native_bindings.jsMessagePortObject(b, bun_obj_root),
        native_bindings.jsAbortSignalObject(b, bun_obj_root),
        native_bindings.broadcastChannelObject(b, bun_obj_root),
        native_bindings.uwsObject(b, bun_obj_root),
        native_bindings.socketLoopObject(b, bun_obj_root),
        native_bindings.cryptoObject0(b, bun_obj_root),
        native_bindings.cryptoObject1(b, bun_obj_root),
        native_bindings.serializedScriptValueObject(b, bun_obj_root),
        native_bindings.asyncHooksObject(b, bun_obj_root),
        native_bindings.stringWidthObject(b, bun_obj_root),
        native_bindings.utilTypesObject(b, bun_obj_root),
        native_bindings.stringDecoderObject(b, bun_obj_root),
        native_bindings.coreBuiltinsObject(b, bun_obj_root),
        native_bindings.sqliteStatementObject(b, bun_obj_root),
        native_bindings.bufferObject(b, bun_obj_root),
        native_bindings.processConstantsObject(b, bun_obj_root),
        native_bindings.processUvObject(b, bun_obj_root),
    };
    if (target.result.os.tag != .windows) {
        const poll_object = native_bindings.pollObject(b, bun_obj_root);
        poll_object.addStepDependencies(native_binding_step);
        m.addObjectFile(poll_object);
    }
    const context_object = native_bindings.socketContextObject(b, bun_obj_root);
    context_object.addStepDependencies(native_binding_step);
    m.addObjectFile(context_object);
    for (native_bindings.resourceTimingObjects(b, bun_obj_root)) |object| {
        object.addStepDependencies(native_binding_step);
        m.addObjectFile(object);
    }
    for (owned_objects) |object| {
        object.addStepDependencies(native_binding_step);
        m.addObjectFile(object);
    }

    var walker = dir.walk(b.allocator) catch return true;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".o")) continue;
        if (!shouldLinkBunObject(entry.path)) continue;
        m.addObjectFile(.{ .cwd_relative = b.fmt("{s}/{s}", .{ bun_obj_root, entry.path }) });
    }

    m.addCSourceFile(.{
        .file = b.path("packages/runtime/src/native/napi_weak_home_dups.cpp"),
        .flags = &.{ "-std=c++20", "-Wno-unused-parameter" },
        .language = .cpp,
    });

    // Weak `Bun__*` visible-width/grapheme forwarders → Home's strong `home__*`
    // exports. Definer-agnostic fallback so the link works whether or not the
    // Bun obj set provides these symbols (bun-zig.o). See #66 / visible.zig.
    m.addCSourceFile(.{
        .file = b.path("packages/runtime/src/native/width_weak_home_dups.cpp"),
        .flags = &.{ "-std=c++20", "-Wno-unused-parameter" },
        .language = .cpp,
    });

    // Node's domainToASCII/domainToUnicode require ICU UTS #46 validation,
    // which is stricter than merely reading a hostname back from WebKit URL.
    m.addCSourceFile(.{
        .file = b.path("packages/runtime/src/native/idna.cpp"),
        .flags = &.{ "-std=c++20", "-Wno-unused-parameter" },
        .language = .cpp,
    });

    m.addCSourceFile(.{
        .file = b.path("packages/runtime/src/native/jstype_abi.cpp"),
        .flags = &.{"-std=c++20"},
        .language = .cpp,
    });

    // WebKit static libs (JavaScriptCore engine + WTF + bmalloc).
    m.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libJavaScriptCore.a", .{bun_webkit_lib}) });
    m.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libWTF.a", .{bun_webkit_lib}) });
    m.addObjectFile(.{ .cwd_relative = b.fmt("{s}/libbmalloc.a", .{bun_webkit_lib}) });

    // lol-html C API (Rust) — the 96 `lol_html_*` symbols HTMLRewriter needs.
    // Isolated staticlib built from bun's `vendor/lolhtml/c-api`; it bundles its
    // own Rust std and pulls in NONE of bun's ABI (only `lol_html` as a dep), so
    // it links cleanly alongside Home's ZigGeneratedClasses (unlike the full
    // `libbun_rust.a`, whose 2200+ symbols collide). Replaces the former
    // native_stubs noops (kept as gated fallbacks when this lib is absent).
    // Regenerate with `scripts/build-lolhtml.sh`.
    if (have_lolhtml) {
        m.addObjectFile(.{ .cwd_relative = ".native/liblolhtml.a" });
    }

    // Bun's Rust static lib (bun_css/clap/etc.) is kept opt-in during the Home
    // runtime port because it also exports generated Bun ABI symbols now owned
    // by Home's ZigGeneratedClasses module.
    if (link_bun_rust_archive) {
        m.addObjectFile(.{ .cwd_relative = ".native/libbun_rust_no_main.a" });
    }

    if (target.result.os.tag == .macos) {
        for ([_][]const u8{
            "CoreFoundation", "Security",     "SystemConfiguration",
            "IOKit",          "CoreServices", "Foundation",
            "CoreText",       "CoreGraphics", "Metal",
        }) |fw| m.linkFramework(fw, .{});
    }

    return true;
}

/// Link zlib. Unix hosts have it; Windows has no system copy, so build it from a source checkout.
/// `optimize` is separate from the build's own mode because this is third-party C.
fn linkZlib(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const root_option = b.option([]const u8, "zlib-root", "Path to the zlib source checkout for Windows (defaults to HOME_ZLIB_ROOT or pantry/zlib)");
    if (target.result.os.tag != .windows) return module.linkSystemLibrary("z", .{});
    const root = root_option orelse b.graph.environ_map.get("HOME_ZLIB_ROOT") orelse "pantry/zlib";
    const library = b.addLibrary(.{
        .name = "z",
        .linkage = .static,
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    for ([_][]const u8{ "adler32", "compress", "crc32", "deflate", "infback", "inffast", "inflate", "inftrees", "trees", "uncompr", "zutil" }) |name| {
        library.root_module.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ root, b.fmt("{s}.c", .{name}) }) }, .flags = &.{} });
    }
    module.linkLibrary(library);
}

/// The TLS sessions of zig-tls, with its assembly: what tool_tls_engine.zig builds on.
fn createZigTls(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const io = std.Io.Threaded.global_single_threaded.io();
    const home_dir = b.graph.environ_map.get("HOME") orelse "";
    const root = for ([_][]const u8{
        b.option([]const u8, "zig-tls-root", "Path to the zig-tls checkout (defaults to HOME_ZIG_TLS_ROOT, pantry/zig-tls or $HOME/Code/Libraries/zig-tls)") orelse "",
        b.graph.environ_map.get("HOME_ZIG_TLS_ROOT") orelse "",
        "pantry/zig-tls",
        b.pathJoin(&.{ home_dir, "Code", "Libraries", "zig-tls" }),
    }) |candidate| {
        if (candidate.len == 0) continue;
        if (std.Io.Dir.cwd().access(io, b.pathJoin(&.{ candidate, "src", "session.zig" }), .{})) |_| break candidate else |_| {}
    } else "pantry/zig-tls"; // `pantry install` puts it there. Steps without the runtime do without.
    const file = struct {
        fn file(owner: *std.Build, base: []const u8, sub_path: []const u8) std.Build.LazyPath {
            return .{ .cwd_relative = owner.pathJoin(&.{ base, "src", sub_path }) };
        }
    }.file;

    const arch = target.result.cpu.arch;
    const os = target.result.os.tag;
    const has_assembly = (arch == .aarch64 and (os == .macos or os == .linux)) or (arch == .x86_64 and os == .linux);
    const options = b.addOptions();
    // On Intel Macs zig-tls has no use for it either.
    options.addOption(bool, "hw_crypto_asm", !(arch == .x86_64 and os == .macos));
    options.addOption(bool, "bedrock_c_mul_base", false);
    const module = b.createModule(.{ .root_source_file = file(b, root, "session.zig"), .target = target, .optimize = optimize, .link_libc = true });
    module.addOptions("build_options", options);
    if (!has_assembly) return module;
    const suffix = if (os == .macos) "apple" else "linux";
    if (arch == .aarch64) {
        module.addIncludePath(file(b, root, "crypto/aarch64/include"));
        for ([_][]const u8{ "aesv8-gcm-armv8", "ghashv8-armv8", "aesv8-armv8", "p256-armv8-asm" }) |name|
            module.addAssemblyFile(file(b, root, b.fmt("crypto/aarch64/{s}-{s}.S", .{ name, suffix })));
    } else {
        module.addIncludePath(file(b, root, "crypto/x86_64/include"));
        for ([_][]const u8{ "aes-gcm-avx2-x86_64", "aesni-x86_64", "p256-x86_64-asm" }) |name|
            module.addAssemblyFile(file(b, root, b.fmt("crypto/x86_64/{s}-{s}.S", .{ name, suffix })));
        for ([_][]const u8{ "fiat_p256_adx_mul", "fiat_p256_adx_sqr" }) |name|
            module.addAssemblyFile(file(b, root, b.fmt("crypto/x86_64/{s}.S", .{name})));
    }
    return module;
}

/// Pickier's native Zig lint engine (`~/Code/Tools/pickier/packages/zig/src/native/pipeline.zig`),
/// reused directly by `home lint` for TS/JS linting and shared reporter/directive parity (D018).
fn createPickierNative(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) ?*std.Build.Module {
    const io = std.Io.Threaded.global_single_threaded.io();
    const home_dir = b.graph.environ_map.get("HOME") orelse "";
    const root = for ([_][]const u8{
        b.option([]const u8, "pickier-root", "Path to the pickier checkout (defaults to HOME_PICKIER_ROOT, pantry/pickier or $HOME/Code/Tools/pickier)") orelse "",
        b.graph.environ_map.get("HOME_PICKIER_ROOT") orelse "",
        "pantry/pickier",
        b.pathJoin(&.{ home_dir, "Code", "Tools", "pickier" }),
    }) |candidate| {
        if (candidate.len == 0) continue;
        if (std.Io.Dir.cwd().access(io, b.pathJoin(&.{ candidate, "packages", "zig", "src", "native", "pipeline.zig" }), .{})) |_| break candidate else |_| {}
    } else return null;

    return b.createModule(.{
        .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ root, "packages", "zig", "src", "native", "pipeline.zig" }) },
        .target = target,
        .optimize = optimize,
    });
}

fn linkZigJs(b: *std.Build, m: *std.Build.Module, root: []const u8) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const candidates = [_][]const u8{
        b.pathJoin(&.{ root, "zig-out", "lib", "libzig-js.a" }),
        b.pathJoin(&.{ root, "zig-out", "lib", "zig-js.lib" }),
    };
    for (candidates) |archive| {
        if (std.Io.Dir.cwd().access(io, archive, .{})) |_| {
            m.addObjectFile(.{ .cwd_relative = archive });
            return;
        } else |_| {}
    }
    std.debug.panic(
        "zig-js engine selected but libzig-js.a / zig-js.lib is missing under {s}/zig-out/lib; run `zig build` in {s} or pass -Dzig-js-root=/path/to/zig-js",
        .{ root, root },
    );
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip_executables = b.option(bool, "strip", "Strip symbols from Home compiler executables") orelse false;

    // ========================================================================
    // Workspace-Level Dependencies
    // ========================================================================

    // Try to find zig-test-framework (optional)
    // If not found, packages will build without test framework support
    const test_framework_path = b.option(
        []const u8,
        "test-framework-path",
        "Path to zig-test-framework (optional)",
    );
    const test_filter = b.option(
        []const u8,
        "filter",
        "Only run umbrella test artifacts whose package name contains this substring",
    );
    const codegen_test_filter = b.option(
        []const u8,
        "codegen-test-filter",
        "Only compile/run codegen tests whose name contains this substring",
    );
    const ts_conformance_test_filter = b.option(
        []const u8,
        "ts-conformance-test-filter",
        "Only compile/run ts_conformance tests whose name contains this substring",
    );
    const strip_ts_conformance_tests = b.option(bool, "ts-conformance-strip", "Strip conformance test symbols to reduce compiler memory") orelse false;
    const ts_checker_test_filter = b.option(
        []const u8,
        "ts-checker-test-filter",
        "Only compile/run ts_checker tests whose name contains this substring",
    );
    const ts_program_test_filter = b.option(
        []const u8,
        "ts-program-test-filter",
        "Only compile/run ts_program tests whose name contains this substring",
    );
    const ts_lsp_test_filter = b.option(
        []const u8,
        "ts-lsp-test-filter",
        "Only compile/run ts_lsp tests whose name contains this substring",
    );
    const ts_lsp_test_filters = b.option(
        []const u8,
        "ts-lsp-test-filters",
        "Comma-separated substrings for a ts_lsp test shard",
    );
    if (ts_lsp_test_filter != null and ts_lsp_test_filters != null)
        @panic("choose either ts-lsp-test-filter or ts-lsp-test-filters");
    const ts_driver_test_filter = b.option(
        []const u8,
        "ts-driver-test-filter",
        "Only compile/run ts_driver tests whose name contains this substring",
    );
    const home_test_test_filter = b.option(
        []const u8,
        "home-test-test-filter",
        "Only compile/run home_test tests whose name contains this substring",
    );
    const home_rt_test_filter = b.option(
        []const u8,
        "home-rt-test-filter",
        "Only compile/run home_rt tests whose name contains this substring",
    );

    const zig_test_framework: ?*std.Build.Module = if (test_framework_path) |path|
        b.createModule(.{
            .root_source_file = .{ .cwd_relative = path },
        })
    else
        null;

    // Build options for conditional compilation
    const enable_craft = b.option(bool, "craft", "Enable Craft integration") orelse false;
    const craft_path = b.option([]const u8, "craft-path", "Path to Craft library") orelse
        "../craft/packages/zig";

    // Debugging and diagnostics
    const debug_logging = b.option(bool, "debug-log", "Enable verbose debug logging") orelse false;
    const memory_tracking = b.option(bool, "track-memory", "Enable memory allocation tracking") orelse false;

    // Performance options
    const enable_ir_cache = b.option(bool, "ir-cache", "Enable IR caching for faster recompilation") orelse true;
    const parallel_build = b.option(bool, "parallel", "Enable parallel compilation") orelse true;
    const strip_home_tsc = b.option(bool, "home-tsc-strip", "Strip symbols from the home-tsc executable") orelse strip_executables;

    // Safety options
    // Zig 0.17 moved the build-facing optimize enum to `std.lang.Optimize`,
    // whose tags are lowercase, while older supported dev builds return
    // `std.builtin.OptimizeMode` with title-case tags. The semantic tag name is
    // stable across that API transition.
    const opt_debug: @TypeOf(optimize) = if (@hasField(@TypeOf(optimize), "debug")) .debug else .Debug;
    const opt_safe: @TypeOf(optimize) = if (@hasField(@TypeOf(optimize), "safe")) .safe else .ReleaseSafe;
    const opt_fast: @TypeOf(optimize) = if (@hasField(@TypeOf(optimize), "fast")) .fast else .ReleaseFast;
    const opt_small: @TypeOf(optimize) = if (@hasField(@TypeOf(optimize), "small")) .small else .ReleaseSmall;
    const extra_safety = b.option(bool, "extra-safety", "Enable additional runtime safety checks") orelse
        std.ascii.eqlIgnoreCase(@tagName(optimize), "debug");

    // Profiling
    const enable_profiling = b.option(bool, "profile", "Enable profiling instrumentation") orelse false;

    // Coverage and sanitizers
    const enable_coverage = b.option(bool, "coverage", "Enable code coverage instrumentation") orelse false;
    const enable_sanitize_address = b.option(bool, "sanitize-address", "Enable AddressSanitizer for memory error detection") orelse false;
    const enable_sanitize_undefined = b.option(bool, "sanitize-undefined", "Enable UndefinedBehaviorSanitizer") orelse false;
    const enable_sanitize_thread = b.option(bool, "sanitize-thread", "Enable ThreadSanitizer for data race detection") orelse false;

    // The production Bun-compatible runtime keeps its existing JSC switch.
    // Repository tooling uses the separate public-C runner selected below so a
    // zig-js build never drags in Home's private/generated WebKit surface.
    const engine_io = std.Io.Threaded.global_single_threaded.io();
    const native_runtime_root_opt = b.option(
        []const u8,
        "native-runtime-root",
        "Hermetic directory containing pinned native runtime artifacts (<root>/<os>-<arch>/{obj,webkit/lib})",
    );
    const explicit_enable_jsc = b.option(bool, "enable_jsc", "Enable a native JavaScript engine (legacy compatibility option)");
    const has_bun_native_prereqs = blk: {
        // Support native JSC linking on BOTH macOS and Linux when hermetic artifacts are present (#791).
        if (target.result.os.tag != .macos and target.result.os.tag != .linux) break :blk false;
        b.root.root_dir.handle.access(engine_io, ".native/liblolhtml.a", .{}) catch break :blk false;
        const rt_paths = resolveNativeRuntimePaths(b, target, native_runtime_root_opt);
        const bun_obj_root = rt_paths.obj_root;
        const bun_webkit_lib = rt_paths.webkit_lib;
        const bun_webkit_root = std.fs.path.dirname(bun_webkit_lib) orelse bun_webkit_lib;
        const header_path = b.fmt("{s}/include/JavaScriptCore/JSType.h", .{bun_webkit_root});
        if (std.fs.path.isAbsolute(header_path)) {
            std.Io.Dir.accessAbsolute(engine_io, header_path, .{}) catch break :blk false;
        } else {
            std.Io.Dir.cwd().access(engine_io, header_path, .{}) catch break :blk false;
        }
        if (std.fs.path.isAbsolute(bun_obj_root)) {
            var obj_dir = std.Io.Dir.openDirAbsolute(engine_io, bun_obj_root, .{ .iterate = false }) catch break :blk false;
            obj_dir.close(engine_io);
        } else {
            var obj_dir = std.Io.Dir.cwd().openDir(engine_io, bun_obj_root, .{ .iterate = false }) catch break :blk false;
            obj_dir.close(engine_io);
        }
        break :blk true;
    };
    const pantry_zig_js_root = "pantry/zig-js";
    const have_pantry_zig_js = blk: {
        std.Io.Dir.cwd().access(engine_io, "pantry/zig-js/zig-out/lib/libzig-js.a", .{}) catch break :blk false;
        break :blk true;
    };
    const configured_zig_js_root = b.option([]const u8, "zig-js-root", "Path to the zig-js package or checkout (defaults to pantry/zig-js, HOME_ZIG_JS_ROOT, or $HOME/Code/Libraries/zig-js)") orelse
        b.graph.environ_map.get("HOME_ZIG_JS_ROOT") orelse blk: {
        if (have_pantry_zig_js) break :blk pantry_zig_js_root;
        const home_dir = b.graph.environ_map.get("HOME") orelse break :blk "";
        break :blk b.pathJoin(&.{ home_dir, "Code", "Libraries", "zig-js" });
    };
    const default_zig_js_archive = if (configured_zig_js_root.len == 0)
        ""
    else
        b.pathJoin(&.{ configured_zig_js_root, "zig-out", "lib", "libzig-js.a" });
    const have_zig_js = default_zig_js_archive.len != 0 and
        blk: {
            std.Io.Dir.cwd().access(engine_io, default_zig_js_archive, .{}) catch break :blk false;
            break :blk true;
        };
    const legacy_enable_jsc = explicit_enable_jsc orelse (!have_zig_js and has_bun_native_prereqs);
    const tool_js_engine = b.option([]const u8, "tool-js-engine", "Repository-tool JavaScript engine: zig-js or jsc") orelse
        if (have_zig_js) "zig-js" else "jsc";
    const tool_use_zig_js = std.mem.eql(u8, tool_js_engine, "zig-js");
    const tool_use_jsc = std.mem.eql(u8, tool_js_engine, "jsc");
    if (!tool_use_zig_js and !tool_use_jsc) {
        std.debug.panic("unknown tool-js-engine '{s}'; expected zig-js or jsc", .{tool_js_engine});
    }
    if (tool_use_zig_js and configured_zig_js_root.len == 0) {
        std.debug.panic("zig-js engine selected but no checkout root is configured; pass -Dzig-js-root=/path/to/zig-js", .{});
    }
    const enable_jsc = legacy_enable_jsc;

    // Faithful macro support. Defaults to the upstream-faithful `true`.
    // Setting `-Denable_macros=false` gates `FeatureFlags.is_macro_enabled`
    // so the transpile path can comptime-eliminate the macro -> resolver ->
    // package-manager -> network -> event-loop -> bake cone.
    const enable_macros = b.option(bool, "enable_macros", "Enable JS/TS macro support (default true; the faithful default)") orelse true;

    // Create package modules using helper function (with zig-test-framework)
    const lexer_pkg = createPackage(b, "packages/lexer/src/lexer.zig", target, optimize, zig_test_framework);
    const ast_pkg = createPackage(b, "packages/ast/src/ast.zig", target, optimize, zig_test_framework);
    const parser_pkg = createPackage(b, "packages/parser/src/parser.zig", target, optimize, zig_test_framework);
    parser_pkg.link_libc = true; // The module resolver looks files up with access().
    const diagnostics_pkg = createPackage(b, "packages/diagnostics/src/diagnostics.zig", target, optimize, zig_test_framework);
    const types_pkg = createPackage(b, "packages/types/src/type_system.zig", target, optimize, zig_test_framework);
    const interpreter_pkg = createPackage(b, "packages/interpreter/src/interpreter.zig", target, optimize, zig_test_framework);
    interpreter_pkg.link_libc = true; // clock_gettime, getenv
    const comptime_pkg = createPackage(b, "packages/comptime/src/comptime.zig", target, optimize, zig_test_framework);
    const generics_pkg = createPackage(b, "packages/generics/src/generic_system.zig", target, optimize, zig_test_framework);
    const codegen_pkg = createPackage(b, "packages/codegen/src/codegen.zig", target, optimize, zig_test_framework);
    codegen_pkg.link_libc = true; // The native allocator maps memory and reads the environment.
    const linker_pkg = createPackage(b, "packages/linker/src/linker.zig", target, optimize, zig_test_framework);
    const build_cli_options_pkg = createPackage(b, "src/build_cli_options.zig", target, optimize, zig_test_framework);
    const crypto_compat_pkg = createPackage(b, "packages/runtime/src/jsc/crypto_compat.zig", target, optimize, zig_test_framework);
    const lto_pkg = createPackage(b, "packages/build/src/lto.zig", target, optimize, zig_test_framework);
    const compiler_pkg = createPackage(b, "packages/compiler/src/borrow_check_pass.zig", target, optimize, zig_test_framework);
    const optimizer_pkg = createPackage(b, "packages/optimizer/src/pass_manager.zig", target, optimize, zig_test_framework);
    const config_pkg = createPackage(b, "packages/config/src/config.zig", target, optimize, zig_test_framework);
    const formatter_pkg = createPackage(b, "packages/formatter/src/formatter.zig", target, optimize, zig_test_framework);
    const linter_pkg = createPackage(b, "packages/linter/src/linter.zig", target, optimize, zig_test_framework);
    const macros_pkg = createPackage(b, "packages/macros/src/macro_system.zig", target, optimize, zig_test_framework);
    macros_pkg.addImport("ast", ast_pkg);
    const traits_pkg = createPackage(b, "packages/traits/src/traits.zig", target, optimize, zig_test_framework);
    const type_inference_pkg = createPackage(b, "packages/types/src/type_inference.zig", target, optimize, zig_test_framework);
    const pkg_manager_pkg = createPackage(b, "packages/pkg/src/package_manager.zig", target, optimize, zig_test_framework);
    pkg_manager_pkg.link_libc = true; // clock_gettime, getenv
    const queue_pkg = createPackage(b, "packages/queue/src/queue.zig", target, optimize, zig_test_framework);
    const database_pkg = createPackage(b, "packages/database/src/database.zig", target, optimize, zig_test_framework);
    {
        // SQLite strategy mirrors Bun: macOS uses the system libsqlite3; Linux,
        // Windows and any cross-compile statically link the vendored amalgamation.
        // We translate-c the *vendored* header for ALL targets, so no system
        // <sqlite3.h> needs to be on the host include path (Zig ships the libc
        // headers translate-c needs, so this works when cross-compiling too).
        const sqlite_c = b.addTranslateC(.{
            .root_source_file = b.path("packages/database/vendor/sqlite3.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        database_pkg.addImport("c", sqlite_c.createModule());
        database_pkg.link_libc = true;
        if (target.result.os.tag == .macos) {
            linkMacosSqlite(b, database_pkg, target);
        } else {
            database_pkg.addCSourceFile(.{
                .file = b.path("packages/database/vendor/sqlite3.c"),
                .flags = &sqlite_amalgamation_flags,
            });
        }
    }
    const cache_pkg = createPackage(b, "packages/cache/src/ir_cache.zig", target, optimize, zig_test_framework);
    const cache_driver_pkg = createPackage(b, "packages/cache/src/cache.zig", target, optimize, zig_test_framework);
    cache_driver_pkg.link_libc = true; // getenv
    const incremental_cache_pkg = createPackage(b, "packages/cache/src/incremental.zig", target, optimize, zig_test_framework);
    const dependency_tracker_pkg = createPackage(b, "packages/cache/src/dependency_tracker.zig", target, optimize, zig_test_framework);
    const threading_futex_pkg = createPackage(b, "packages/threading/src/futex.zig", target, optimize, zig_test_framework);
    const threading_pkg = createPackage(b, "packages/threading/src/threading.zig", target, optimize, zig_test_framework);
    threading_pkg.addImport("threading_futex", threading_futex_pkg);
    const async_pkg = createPackage(b, "packages/async/src/async.zig", target, optimize, zig_test_framework);
    async_pkg.addImport("threading_futex", threading_futex_pkg);
    const scheduler_pkg = createPackage(b, "packages/scheduler/src/scheduler.zig", target, optimize, zig_test_framework);
    scheduler_pkg.addImport("threading", threading_pkg);
    const events_pkg = createPackage(b, "packages/events/src/events.zig", target, optimize, zig_test_framework);
    events_pkg.addImport("threading", threading_pkg);
    const memory_pkg = createPackage(b, "packages/memory/src/memory.zig", target, optimize, zig_test_framework);
    const intrinsics_pkg = createPackage(b, "packages/intrinsics/src/intrinsics.zig", target, optimize, zig_test_framework);
    const ffi_pkg = createPackage(b, "packages/ffi/src/ffi.zig", target, optimize, zig_test_framework);
    // The public FFI module declares and calls libc symbols. Keep that link
    // requirement on the reusable module so every consumer gets the shipped
    // configuration instead of relying on test or executable roots to add it.
    ffi_pkg.link_libc = true;
    const math_pkg = createPackage(b, "packages/math/src/math.zig", target, optimize, zig_test_framework);
    const env_pkg = createPackage(b, "packages/env/src/env.zig", target, optimize, zig_test_framework);
    env_pkg.link_libc = true;
    const signal_pkg = createPackage(b, "packages/signal/src/signal.zig", target, optimize, zig_test_framework);
    const mac_pkg = createPackage(b, "packages/mac/src/mac.zig", target, optimize, zig_test_framework);
    const timing_pkg = createPackage(b, "packages/timing/src/timing.zig", target, optimize, zig_test_framework);
    const ipv6_pkg = createPackage(b, "packages/ipv6/src/ipv6.zig", target, optimize, zig_test_framework);
    const drivers_pkg = createPackage(b, "packages/drivers/src/main.zig", target, optimize, zig_test_framework);
    const variadic_pkg = createPackage(b, "packages/variadic/src/variadic.zig", target, optimize, zig_test_framework);
    const inline_pkg = createPackage(b, "packages/inline/src/inline.zig", target, optimize, zig_test_framework);
    const platform_pkg = createPackage(b, "packages/platform/src/platform.zig", target, optimize, zig_test_framework);

    // TS-parity Phase 0 infrastructure packages (see docs/TS_PARITY_PLAN.md).
    // These have no dependencies on the rest of the codebase; they form the
    // shared substrate that the future TS frontend, HIR, query DB, and
    // performance engineering work builds on top of.
    const arena_pkg = createPackage(b, "packages/arena/src/arena.zig", target, optimize, zig_test_framework);
    const string_interner_pkg = createPackage(b, "packages/string_interner/src/string_interner.zig", target, optimize, zig_test_framework);
    const hir_pkg = createPackage(b, "packages/hir/src/hir.zig", target, optimize, zig_test_framework);
    hir_pkg.addImport("string_interner", string_interner_pkg);
    const query_pkg = createPackage(b, "packages/query/src/query.zig", target, optimize, zig_test_framework);
    // TS-parity Phase 0.7 — extracted parser modules. Tests run as their
    // own root so they're picked up by `zig build test`.
    const parsers_precedence_pkg = createPackage(b, "packages/parser/src/parsers/precedence.zig", target, optimize, zig_test_framework);
    parsers_precedence_pkg.addImport("lexer", lexer_pkg);
    // TS-parity Phase 0.8 — extracted codegen submodules.
    const native_layouts_pkg = createPackage(b, "packages/codegen/src/native/layouts.zig", target, optimize, zig_test_framework);
    native_layouts_pkg.addImport("ast", ast_pkg);
    const codegen_regalloc_pkg = createPackage(b, "packages/codegen/src/regalloc.zig", target, optimize, zig_test_framework);

    // TS-parity Phase 1 — TypeScript frontend packages.
    const ts_lexer_pkg = createPackage(b, "packages/ts_lexer/src/ts_lexer.zig", target, optimize, zig_test_framework);
    const ts_parser_pkg = createPackage(b, "packages/ts_parser/src/ts_parser.zig", target, optimize, zig_test_framework);
    ts_parser_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_parser_pkg.addImport("hir", hir_pkg);
    ts_parser_pkg.addImport("string_interner", string_interner_pkg);
    const ts_parser_prec_pkg = createPackage(b, "packages/ts_parser/src/precedence.zig", target, optimize, zig_test_framework);
    ts_parser_prec_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_parser_prec_pkg.addImport("hir", hir_pkg);
    const d_ts_pkg = createPackage(b, "packages/d_ts/src/d_ts.zig", target, optimize, zig_test_framework);
    d_ts_pkg.addImport("hir", hir_pkg);
    d_ts_pkg.addImport("string_interner", string_interner_pkg);
    d_ts_pkg.addImport("ts_lexer", ts_lexer_pkg);
    d_ts_pkg.addImport("ts_parser", ts_parser_pkg);
    const tsconfig_jsonc_pkg = createPackage(b, "packages/tsconfig/src/jsonc.zig", target, optimize, zig_test_framework);
    // Filename identity is a shared primitive, independent of config loading
    // and resolution. Import one module so both owners use the same policy.
    const filename_case_pkg = createPackage(b, "packages/ts_resolver/src/filename_case.zig", target, optimize, zig_test_framework);
    const tsconfig_pkg = createPackage(b, "packages/tsconfig/src/tsconfig.zig", target, optimize, zig_test_framework);
    tsconfig_pkg.addImport("jsonc", tsconfig_jsonc_pkg);
    tsconfig_pkg.addImport("filename_case", filename_case_pkg);
    // TS-parity Phase 1.E follow-up — module resolver.
    const ts_resolver_pkg = createPackage(b, "packages/ts_resolver/src/ts_resolver.zig", target, optimize, zig_test_framework);
    ts_resolver_pkg.addImport("filename_case", filename_case_pkg);

    // Tier 0 `bun` compat shim — top-level peer of `bundler` so
    // any package that needs to compile against vendored Bun source
    // can `@import("compat")` (or wire it in under the
    // `bun` import name). Restored as a top-level package after the
    // initial vendored-bundler cleanup mistakenly removed it.
    const compat_pkg = createPackage(b, "packages/compat/src/compat.zig", target, optimize, zig_test_framework);

    // TS-parity Phase 2 — binder + symbol table.
    const binder_pkg = createPackage(b, "packages/binder/src/binder.zig", target, optimize, zig_test_framework);
    binder_pkg.addImport("hir", hir_pkg);
    binder_pkg.addImport("string_interner", string_interner_pkg);
    binder_pkg.addImport("ts_lexer", ts_lexer_pkg);
    binder_pkg.addImport("ts_parser", ts_parser_pkg);

    // TS-parity Phase 3 — type system foundation.
    const ts_checker_pkg = createPackage(b, "packages/ts_checker/src/ts_checker.zig", target, optimize, zig_test_framework);
    ts_checker_pkg.addImport("hir", hir_pkg);
    ts_checker_pkg.addImport("string_interner", string_interner_pkg);
    ts_checker_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_checker_pkg.addImport("filename_case", filename_case_pkg);
    ts_checker_pkg.addImport("ts_parser", ts_parser_pkg);
    ts_checker_pkg.addImport("binder", binder_pkg);

    // TS-parity Phase 4 — JS / .d.ts emit + Home .d.hm.
    const ts_emit_pkg = createPackage(b, "packages/ts_emit/src/ts_emit.zig", target, optimize, zig_test_framework);
    ts_emit_pkg.addImport("hir", hir_pkg);
    ts_emit_pkg.addImport("string_interner", string_interner_pkg);
    ts_emit_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_emit_pkg.addImport("ts_parser", ts_parser_pkg);
    // Reuse the owned pure-data ECMAScript classifier, without runtime/JSC imports.
    const js_identifiers_pkg = createPackage(b, "packages/runtime/src/js_parser/lexer/identifier.zig", target, optimize, zig_test_framework);
    ts_emit_pkg.addImport("js_identifiers", js_identifiers_pkg);

    // zig-dtsx fast-path .d.ts emitter — installed via pantry at
    // pantry/zig-dtsx/. `pantry add zig-dtsx` populates the directory;
    // CI restores it before build. Single-module root file
    // (zig_dtsx.zig) re-exports scanner + emitter; Zig requires each
    // file to belong to exactly one module so we can't expose
    // scanner and emitter as separate modules without duplication.
    const zig_dtsx_io = std.Io.Threaded.global_single_threaded.io();
    const zig_dtsx_source: std.Build.LazyPath = if (std.Io.Dir.cwd().access(zig_dtsx_io, "pantry/zig-dtsx/src/zig_dtsx.zig", .{})) |_|
        b.path("pantry/zig-dtsx/src/zig_dtsx.zig")
    else |_|
        // pantry/ is gitignored, so fresh checkouts / machines without
        // `pantry add @stacksjs/zig-dtsx` fall back to the committed
        // local stub (empty .d.ts output) so the build stays portable.
        b.path("packages/ts_emit/vendor/zig_dtsx_stub.zig");
    const dtsx_pkg = b.createModule(.{
        .root_source_file = zig_dtsx_source,
        .target = target,
        .optimize = optimize,
    });
    ts_emit_pkg.addImport("zig_dtsx", dtsx_pkg);
    ts_emit_pkg.addImport("ts_checker", ts_checker_pkg);

    const d_hm_pkg = createPackage(b, "packages/d_hm/src/d_hm.zig", target, optimize, zig_test_framework);
    d_hm_pkg.addImport("hir", hir_pkg);
    d_hm_pkg.addImport("string_interner", string_interner_pkg);
    // Tests inside d_hm parse TypeScript surface syntax into HIR (the
    // shared substrate) and verify the .d.hm re-printer renders Home
    // syntax. The ts_lexer/ts_parser deps are test-only.
    d_hm_pkg.addImport("ts_lexer", ts_lexer_pkg);
    d_hm_pkg.addImport("ts_parser", ts_parser_pkg);
    d_ts_pkg.addImport("d_hm", d_hm_pkg);

    // TS-parity Phase 4.5 — driver wiring lex → parse → bind → emit.
    const ts_driver_pkg = createPackage(b, "packages/ts_driver/src/ts_driver.zig", target, optimize, zig_test_framework);
    ts_driver_pkg.addImport("hir", hir_pkg);
    ts_driver_pkg.addImport("string_interner", string_interner_pkg);
    ts_driver_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_driver_pkg.addImport("ts_parser", ts_parser_pkg);
    ts_driver_pkg.addImport("binder", binder_pkg);
    ts_driver_pkg.addImport("ts_emit", ts_emit_pkg);
    ts_driver_pkg.addImport("tsconfig", tsconfig_pkg);
    ts_driver_pkg.addImport("ts_checker", ts_checker_pkg);

    // Main unified `home` executable — hoisted here so the native JS/TS
    // runtime module (`tool_runner`), runtime smoke steps, compiler frontend,
    // and AOT pipeline all attach directly to the single `home` binary.
    const exe = b.addExecutable(.{
        .name = "home",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = optimize,
        }),
    });
    // Link libc: the compiler and embedded JS/TS runtime use the Zig std
    // allocator + POSIX/OS APIs.
    exe.root_module.link_libc = true;
    exe.stack_size = 32 * 1024 * 1024;
    if (enable_sanitize_thread) exe.root_module.sanitize_thread = true;
    if (enable_sanitize_undefined) exe.root_module.sanitize_c = .full;
    if (extra_safety) exe.root_module.error_tracing = true;

    // Embedded JS/TS runtime module (`tool_runner`), wired directly into the
    // single `home` binary (replacing the retired `home-tool` and `home-app`
    // binaries; Epic #1070 Phase 7). Unsupported tool backends must not
    // prevent independent build targets such as home-tsc from configuring on
    // Linux or Windows.
    var tool_runner_lib_opt: ?*std.Build.Step.Compile = null;
    var tool_compat_pkg_opt: ?*std.Build.Module = null;
    var tool_yaml_parser_pkg_opt: ?*std.Build.Module = null;
    var tool_errno_mod_opt: ?*std.Build.Module = null;
    var minified_js_mod_opt: ?*std.Build.Module = null;
    if (tool_use_zig_js or target.result.os.tag == .macos) {
        const tool_build_options = b.addOptions();
        tool_build_options.addOption(bool, "enable_jsc", true);
        tool_build_options.addOption(bool, "use_zig_js", tool_use_zig_js);
        tool_build_options.addOption(bool, "use_bun_jsc", false);
        tool_build_options.addOption([]const u8, "js_engine", tool_js_engine);
        tool_build_options.addOption([]const u8, "reported_nodejs_version", reported_nodejs_version);
        const tool_build_options_module = tool_build_options.createModule();
        const tool_compat_pkg = createPackage(b, "packages/runtime/src/jsc/tool_compat.zig", target, optimize, zig_test_framework);
        tool_compat_pkg.addImport("build_options", tool_build_options_module);
        tool_compat_pkg_opt = tool_compat_pkg;
        const tool_yaml_parser_pkg = createPackage(b, "packages/runtime/src/parsers/yaml.zig", target, optimize, zig_test_framework);
        tool_yaml_parser_pkg.addImport("bun", tool_compat_pkg);
        tool_yaml_parser_pkg_opt = tool_yaml_parser_pkg;
        const tool_glob_support_pkg = createPackage(b, "packages/runtime/src/tool_glob_support.zig", target, optimize, zig_test_framework);
        tool_glob_support_pkg.addImport("home", tool_glob_support_pkg);
        tool_glob_support_pkg.addImport("bun", tool_glob_support_pkg);
        const tool_glob_matcher_pkg = createPackage(b, "packages/runtime/src/glob/matcher.zig", target, optimize, zig_test_framework);
        tool_glob_matcher_pkg.addImport("home", tool_glob_support_pkg);
        const tool_markdown_parser_pkg = createPackage(b, "packages/runtime/src/tool_markdown_parser.zig", target, optimize, zig_test_framework);
        tool_markdown_parser_pkg.addImport("bun", tool_compat_pkg);
        const tool_sqlite_native_pkg = createPackage(b, "packages/database/src/sqlite.zig", target, optimize, zig_test_framework);
        tool_sqlite_native_pkg.addImport("c", database_pkg.import_table.get("c").?);
        tool_sqlite_native_pkg.link_libc = true;
        if (target.result.os.tag == .macos) {
            linkMacosSqlite(b, tool_sqlite_native_pkg, target);
        } else {
            tool_sqlite_native_pkg.addCSourceFile(.{
                .file = b.path("packages/database/vendor/sqlite3.c"),
                .flags = &sqlite_amalgamation_flags,
            });
        }
        const tool_runtime_pkg = createPackage(b, "packages/runtime/src/jsc/tool_runtime.zig", target, optimize, zig_test_framework);
        if (target.result.os.tag != .windows) {
            const tool_errno_c = b.addTranslateC(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_errno.h"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            });
            const tool_errno_mod = tool_errno_c.createModule();
            tool_errno_mod_opt = tool_errno_mod;
            tool_runtime_pkg.addImport("tool_errno_native", tool_errno_mod);
        } else {
            tool_runtime_pkg.linkSystemLibrary("ws2_32", .{});
            tool_runtime_pkg.linkSystemLibrary("crypt32", .{});
            tool_runtime_pkg.linkSystemLibrary("bcrypt", .{});
            tool_runtime_pkg.linkSystemLibrary("advapi32", .{});
        }
        tool_runtime_pkg.addImport("bun", tool_compat_pkg);
        if (target.result.os.tag != .windows) tool_runtime_pkg.addImport("zig_tls", createZigTls(b, target, optimize));
        tool_runtime_pkg.addImport("tool_glob_matcher", tool_glob_matcher_pkg);
        tool_runtime_pkg.addImport("tool_markdown_parser", tool_markdown_parser_pkg);
        tool_runtime_pkg.addImport("build_options", tool_build_options_module);
        tool_runtime_pkg.addImport("tsconfig", tsconfig_pkg);
        tool_runtime_pkg.addImport("ts_resolver", ts_resolver_pkg);
        const ts_config_graph_pkg = b.createModule(.{
            .root_source_file = b.path("packages/ts_program/src/config_graph.zig"),
            .target = target,
            .optimize = optimize,
        });
        ts_config_graph_pkg.addImport("tsconfig", tsconfig_pkg);
        ts_config_graph_pkg.addImport("ts_resolver", ts_resolver_pkg);
        tool_runtime_pkg.addImport("ts_config_graph", ts_config_graph_pkg);
        tool_runtime_pkg.strip = strip_executables;
        tool_runtime_pkg.addImport("tool_yaml_parser", tool_yaml_parser_pkg);
        // Minify embedded JS runtime shims at build time (ASI-safe comment and
        // whitespace stripping) to cut binary size and cold-boot JS parse cost.
        const minify_js_tool = b.addExecutable(.{
            .name = "minify-js",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/tools/minify_js.zig"),
                .target = b.graph.host,
                .optimize = opt_fast,
            }),
        });
        const run_minify_js = b.addRunArtifact(minify_js_tool);
        const minified_jsc_dir = run_minify_js.addOutputDirectoryArg("minified_jsc");
        const embedded_jsc_files = [_][]const u8{
            "packages/runtime/src/jsc/tool_events.js",
            "packages/runtime/src/jsc/tool_buffer.js",
            "packages/runtime/src/jsc/tool_string_decoder.js",
            "packages/runtime/src/jsc/tool_tty.js",
            "packages/runtime/src/jsc/tool_streams.js",
            "packages/runtime/src/jsc/tool_zlib.js",
            "packages/runtime/src/jsc/tool_glob.js",
            "packages/runtime/src/jsc/tool_file.js",
            "packages/runtime/src/jsc/tool_async_hooks.js",
            "packages/runtime/src/jsc/tool_performance.js",
            "packages/runtime/src/jsc/tool_markdown.js",
            "packages/runtime/src/jsc/tool_timers.js",
            "packages/runtime/src/jsc/tool_spawn.js",
            "packages/runtime/src/jsc/tool_exec.js",
            "packages/runtime/src/jsc/tool_sqlite.js",
            "packages/runtime/src/jsc/tool_v8.js",
            "packages/runtime/src/jsc/tool_net.js",
            "packages/runtime/src/jsc/tool_dns.js",
            "packages/runtime/src/jsc/tool_path_win32.js",
            "packages/runtime/src/jsc/tool_vm.js",
            "packages/runtime/src/jsc/tool_function_mocks.js",
            "packages/runtime/src/jsc/tool_parse_args.js",
            "packages/runtime/src/jsc/tool_inspect.js",
            "packages/runtime/src/jsc/tool_node_extras.js",
            "packages/runtime/src/jsc/tool_bun_extras.js",
            "packages/runtime/src/jsc/tool_bun_test.js",
            "packages/runtime/src/jsc/tool_net_dgram.js",
            "packages/runtime/src/jsc/tool_http_wire.js",
            "packages/runtime/src/jsc/tool_node_tls.js",
            "packages/runtime/src/jsc/tool_node_http2.js",
            "packages/runtime/src/jsc/tool_node_wasi.js",
            "packages/runtime/src/jsc/tool_node_stream_iter.js",
            "packages/runtime/src/jsc/tool_node_crypto_ext.js",
            "packages/runtime/src/jsc/tool_node_vm.js",
            "packages/runtime/src/jsc/tool_node_readline.js",
            "packages/runtime/src/jsc/tool_node_dns.js",
            "packages/runtime/src/jsc/tool_node_cluster.js",
            "packages/runtime/src/jsc/tool_node_zlib_ext.js",
            "packages/runtime/src/jsc/tool_node_inspector_repl.js",
            "packages/runtime/src/jsc/tool_node_ws.js",
            "packages/runtime/src/jsc/tool_node_urlpattern.js",
            "packages/runtime/src/jsc/tool_node_worker_threads.js",
            "packages/runtime/src/jsc/tool_node_sqlite.js",
            "packages/runtime/src/jsc/tool_node_testing_internals.js",
            "packages/runtime/src/jsc/tool_node_fs_ext.js",
            "packages/runtime/src/jsc/tool_node_binding.js",
            "packages/runtime/src/jsc/tool_node_v8_ext.js",
            "packages/runtime/src/jsc/tool_node_qs_puny_dc.js",
            "packages/runtime/src/jsc/tool_node_stream_ext.js",
            "packages/runtime/src/jsc/tool_text_decoder_ext.js",
            "packages/runtime/src/jsc/tool_node_url_ext.js",
            "packages/runtime/src/jsc/tool_node_cp_ext.js",
            "packages/runtime/src/jsc/tool_node_misc_ext.js",
            "packages/runtime/src/jsc/tool_node_compat_lazy.js",
            "packages/runtime/src/jsc/tool_modules.js",
            "packages/runtime/src/jsc/tool_transpiler.js",
            "packages/runtime/src/jsc/tool_node_compat_ext.js",
            "packages/runtime/src/jsc/tool_builtins.js",
            "packages/runtime/src/jsc/tool_app_host.js",
            "packages/runtime/src/jsc/tool_app_host_win.js",
        };
        for (embedded_jsc_files) |js_path| {
            run_minify_js.addFileArg(b.path(js_path));
        }
        const minified_js_module = b.createModule(.{
            .root_source_file = minified_jsc_dir.path(b, "minified_js.zig"),
        });
        minified_js_mod_opt = minified_js_module;

        tool_runtime_pkg.addImport("tool_sqlite_native", tool_sqlite_native_pkg);
        tool_runtime_pkg.addImport("minified_js", minified_js_module);
        tool_runtime_pkg.link_libc = true;
        if (tool_use_zig_js) {
            linkZigJs(b, tool_runtime_pkg, configured_zig_js_root);
        } else {
            tool_runtime_pkg.linkFramework("JavaScriptCore", .{});
        }

        const tool_runner_pkg = b.createModule(.{
            .root_source_file = b.path("packages/runtime/src/jsc/tool_runner.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_executables,
            .link_libc = true,
        });
        tool_runner_pkg.addImport("tool_runtime", tool_runtime_pkg);
        tool_runner_pkg.addImport("build_options", tool_build_options_module);
        const tool_runner_lib = b.addLibrary(.{
            .linkage = .static,
            .name = "home-tool-runner",
            .root_module = tool_runner_pkg,
        });
        tool_runner_lib_opt = tool_runner_lib;
        if (!enable_jsc) {
            exe.root_module.linkLibrary(tool_runner_lib);
            if (tool_use_zig_js) {
                linkZigJs(b, exe.root_module, configured_zig_js_root);
            } else {
                exe.root_module.linkFramework("JavaScriptCore", .{});
            }
            if (target.result.os.tag == .macos) {
                linkMacosSqlite(b, exe.root_module, target);
            }
            if (target.result.os.tag == .windows) {
                exe.root_module.linkSystemLibrary("ws2_32", .{});
                exe.root_module.linkSystemLibrary("crypt32", .{});
                exe.root_module.linkSystemLibrary("bcrypt", .{});
                exe.root_module.linkSystemLibrary("advapi32", .{});
            }
        }
        const warning_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/process.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "bun", .module = tool_compat_pkg },
                    .{ .name = "build_options", .module = tool_build_options_module },
                },
            }),
            .filters = &.{"process.emitWarning fires a warning event with code/detail"},
        });
        if (tool_use_zig_js) linkZigJs(b, warning_tests.root_module, configured_zig_js_root) else warning_tests.root_module.linkFramework("JavaScriptCore", .{});
        const run_warning_tests = b.addRunArtifact(warning_tests);
        b.step("home-runtime-warning-test", "Verify actual queued warning events at the public C host boundary").dependOn(&run_warning_tests.step);
        const run_home_app_compat_smoke = b.addRunArtifact(exe);
        run_home_app_compat_smoke.addArgs(&.{ "packages/runtime/test/home_app_smoke.js" });
        run_home_app_compat_smoke.expectStdOutEqual("HOME APP RUNTIME SMOKE OK\n");
        const run_home_tool_smoke = b.addRunArtifact(exe);
        run_home_tool_smoke.setCwd(b.path(""));
        run_home_tool_smoke.addArgs(&.{ "run", "packages/runtime/src/jsc/tool_smoke.ts" });
        const run_home_tool_package_smoke = b.addRunArtifact(exe);
        run_home_tool_package_smoke.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_package_smoke.addArgs(&.{ "run", "main.ts" });
        const home_runtime_smoke_step = b.step("home-runtime-smoke", "Run Home's unified JS/TS runtime smoke test suite");
        home_runtime_smoke_step.dependOn(&run_warning_tests.step);
        home_runtime_smoke_step.dependOn(&run_home_app_compat_smoke.step);
        const launch_site_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_launch_site.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(launch_site_tests).step);
        const source_nul = b.step("home-tool-source-nul", "Verify length-preserving source strings at the public C host boundary");
        const source_nul_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/evaluate.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "bun", .module = tool_compat_pkg },
                    .{ .name = "build_options", .module = tool_build_options_module },
                },
            }),
            .filters = &.{"evaluate embedded NUL"},
        });
        if (tool_use_zig_js) linkZigJs(b, source_nul_tests.root_module, configured_zig_js_root) else source_nul_tests.root_module.linkFramework("JavaScriptCore", .{});
        source_nul.dependOn(&b.addRunArtifact(source_nul_tests).step);
        const run_source_nul = b.addRunArtifact(exe);
        run_source_nul.addArgs(&.{ "run", "packages/runtime/test/tool_modules/source_nul.mjs", "--transpile" });
        run_source_nul.expectStdOutEqual("SOURCE NUL RESULTS {\"checks\":16,\"passed\":16,\"failures\":[]}\nSOURCE NUL TRANSPILE RESULTS {\"checks\":5,\"passed\":5,\"failures\":[]}\nSOURCE NUL 16 EXECUTED CHECKS OK\n");
        source_nul.dependOn(&run_source_nul.step);
        home_runtime_smoke_step.dependOn(source_nul);
        const runtime_jsdoc = b.step("home-tool-runtime-jsdoc", "Verify runtime comments remain separate from checked JSDoc diagnostics");
        const run_runtime_jsdoc = b.addRunArtifact(exe);
        run_runtime_jsdoc.addArgs(&.{ "run", "packages/runtime/test/tool_modules/jsdoc_runtime.mjs", "--transpile" });
        run_runtime_jsdoc.expectStdOutEqual("RUNTIME JSDOC RESULTS {\"checks\":19,\"passed\":19,\"failures\":[]}\nRUNTIME JSDOC TRANSPILE RESULTS {\"checks\":17,\"passed\":17,\"failures\":[]}\nRUNTIME JSDOC 19 EXECUTED CHECKS OK\n");
        runtime_jsdoc.dependOn(&run_runtime_jsdoc.step);
        home_runtime_smoke_step.dependOn(runtime_jsdoc);
        const setter_defaults = b.step("home-tool-setter-defaults", "Verify executable setter defaults and real accessor syntax errors");
        const run_setter_defaults = b.addRunArtifact(exe);
        run_setter_defaults.addArgs(&.{ "run", "packages/runtime/test/tool_modules/setter_runtime.mjs", "--transpile" });
        run_setter_defaults.expectStdOutEqual("SETTER DEFAULT RESULTS {\"checks\":22,\"passed\":22,\"failures\":[]}\nSETTER DEFAULT TRANSPILE RESULTS {\"checks\":23,\"passed\":23,\"failures\":[]}\nSETTER DEFAULT 22 EXECUTED CHECKS OK\n");
        setter_defaults.dependOn(&run_setter_defaults.step);
        home_runtime_smoke_step.dependOn(setter_defaults);
        const unicode_property = b.step("home-tool-unicode-property", "Verify Unicode string keys remain valid JavaScript property names");
        const run_unicode_property = b.addRunArtifact(exe);
        run_unicode_property.addArgs(&.{ "run", "packages/runtime/test/tool_modules/unicode_property.mjs", "--transpile" });
        run_unicode_property.expectStdOutEqual("UNICODE PROPERTY RESULTS {\"vectors\":30,\"checks\":44,\"passed\":44,\"failures\":[]}\nUNICODE PROPERTY TRANSPILE RESULTS {\"checks\":46,\"passed\":46,\"failures\":[]}\nUNICODE PROPERTY 44 EXECUTED CHECKS OK\n");
        unicode_property.dependOn(&run_unicode_property.step);
        home_runtime_smoke_step.dependOn(unicode_property);
        const builtin_modules = b.step("home-tool-builtin-modules", "Verify builtin discovery against real module loads and unsupported namespace refusals");
        const run_builtin_modules = b.addRunArtifact(exe);
        run_builtin_modules.addArgs(&.{ "run-profile", "packages/runtime/test/tool_modules/node_builtin_modules.mjs", "--home-profile" });
        run_builtin_modules.expectStdOutEqual("NODE BUILTIN MODULES 42 CHECKS OK\nESM BUILTIN MODULES 7 CHECKS OK\nHOME BUILTIN INVENTORY ALL REAL NAMES LOADED; REFUSALS OK\n");
        builtin_modules.dependOn(&run_builtin_modules.step);
        home_runtime_smoke_step.dependOn(builtin_modules);
        const deprecations_fixture = b.addSystemCommand(&.{"python3"});
        deprecations_fixture.addFileArg(b.path("packages/runtime/test/tool_deprecations_fixture.py"));
        deprecations_fixture.addArtifactArg(exe);
        deprecations_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&deprecations_fixture.step);
        const native_addon_fixture = b.addSystemCommand(&.{"python3"});
        native_addon_fixture.addFileArg(b.path("packages/runtime/test/tool_native_addon_fixture.py"));
        native_addon_fixture.addArtifactArg(exe);
        native_addon_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/native_addon_refusals.cjs"));
        home_runtime_smoke_step.dependOn(&native_addon_fixture.step);
        b.step("home-tool-native-addon-refusals", "Refuse unavailable native formats without executing source or populating cache").dependOn(&native_addon_fixture.step);
        const deprecations_step = b.step("home-tool-deprecations-smoke", "Verify real warning events, deprecation forwarding, stderr and fatal policy");
        deprecations_step.dependOn(&deprecations_fixture.step);
        deprecations_step.dependOn(&run_warning_tests.step);
        const timer_step = b.step("home-tool-timers-smoke", "Verify kernel timer tasks, cancellation, liveness and fatal callbacks");
        inline for (.{
            .{ "timers.mjs", "OK actual timer deadlines, cancellation, callback jobs, values and aliases\n" },
            .{ "timers_interval.mjs", "OK actual recurring timer deadlines, self-cancellation, aliases and references\n" },
            .{ "timers_unsupported.mjs", "OK owned immediate exports and unsupported timer signal APIs remain explicit\n" },
        }) |case| {
            const run_timer = b.addRunArtifact(exe);
            run_timer.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_timer.addArgs(&.{ "run", case[0] });
            run_timer.expectStdOutEqual(case[1]);
            timer_step.dependOn(&run_timer.step);
        }
        inline for (.{
            .{ "unref", 0, "registered unreferenced\n" },
            .{ "unref-live", 0, "unreferenced fired\nreferenced fired\n" },
            .{ "clear-ref", 0, "cleared reference state\n" },
            .{ "handled", 23, "monitor\nhandled identity\nlater timer\nexit 23\n" },
            .{ "fatal", 1, "exit 1\n" },
            .{ "handler-throw", 7, "" },
        }) |case| {
            const run_timer = b.addRunArtifact(exe);
            run_timer.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_timer.addArgs(&.{ "run", "timers_exit.cjs", case[0] });
            run_timer.expectExitCode(case[1]);
            run_timer.expectStdOutEqual(case[2]);
            timer_step.dependOn(&run_timer.step);
        }
        home_runtime_smoke_step.dependOn(timer_step);
        const run_readdir = b.addSystemCommand(&.{"python3"});
        run_readdir.addFileArg(b.path("packages/runtime/test/tool_readdir_fixture.py"));
        run_readdir.addArtifactArg(exe);
        run_readdir.addFileArg(b.path("packages/runtime/test/tool_modules/fs_readdir.mjs"));
        run_readdir.expectStdOutEqual("OK actual directory names, seven entry predicates, symlinks, mutations and OS errors\n");
        home_runtime_smoke_step.dependOn(&run_readdir.step);
        const run_realpath = b.addSystemCommand(&.{"python3"});
        run_realpath.addFileArg(b.path("packages/runtime/test/tool_realpath_fixture.py"));
        run_realpath.addArtifactArg(exe);
        run_realpath.addFileArg(b.path("packages/runtime/test/tool_modules/fs_realpath.mjs"));
        run_realpath.expectStdOutEqual("OK actual canonical paths, symlink traversal/mutation, native alias, errno and promise rejections\n");
        home_runtime_smoke_step.dependOn(&run_realpath.step);
        const run_stat_sync = b.addSystemCommand(&.{"python3"});
        run_stat_sync.addFileArg(b.path("packages/runtime/test/tool_stat_fixture.py"));
        run_stat_sync.addArtifactArg(exe);
        run_stat_sync.addFileArg(b.path("packages/runtime/test/tool_modules/fs_stat_sync.mjs"));
        run_stat_sync.expectStdOutEqual("OK native sync stat and lstat, seven predicates, metadata, symlinks, mutations and actual errno\n");
        home_runtime_smoke_step.dependOn(&run_stat_sync.step);
        const run_stat_callback = b.addSystemCommand(&.{"python3"});
        run_stat_callback.addFileArg(b.path("packages/runtime/test/tool_stat_fixture.py"));
        run_stat_callback.addArtifactArg(exe);
        run_stat_callback.addFileArg(b.path("packages/runtime/test/tool_modules/promisify_stat.mjs"));
        run_stat_callback.expectStdOutEqual("OK native callback stat/lstat, errno, deferred delivery and genuine promisify contracts\n");
        home_runtime_smoke_step.dependOn(&run_stat_callback.step);
        const run_stat_callback_throw = b.addRunArtifact(exe);
        run_stat_callback_throw.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_stat_callback_throw.addArgs(&.{ "run", "fs_stat_callback_throw.cjs" });
        run_stat_callback_throw.expectStdOutEqual("OK native stat callback exception dispatch\n");
        home_runtime_smoke_step.dependOn(&run_stat_callback_throw.step);
        const run_read_buffer = b.addSystemCommand(&.{"python3"});
        run_read_buffer.addFileArg(b.path("packages/runtime/test/tool_read_buffer_fixture.py"));
        run_read_buffer.addArtifactArg(exe);
        run_read_buffer.addFileArg(b.path("packages/runtime/test/tool_modules/fs_read_buffer.mjs"));
        run_read_buffer.expectStdOutEqual("OK native sync and promised Buffer reads, exact bytes, UTF8 and OS errors\n");
        home_runtime_smoke_step.dependOn(&run_read_buffer.step);
        const run_access = b.addSystemCommand(&.{"python3"});
        run_access.addFileArg(b.path("packages/runtime/test/tool_access_fixture.py"));
        run_access.addArtifactArg(exe);
        run_access.addFileArg(b.path("packages/runtime/test/tool_modules/fs_access.mjs"));
        run_access.expectStdOutEqual("OK native access permissions, all mode bits, aliases, symlinks, errno and rejected promises\n");
        home_runtime_smoke_step.dependOn(&run_access.step);
        const run_access_callback = b.addSystemCommand(&.{"python3"});
        run_access_callback.addFileArg(b.path("packages/runtime/test/tool_access_fixture.py"));
        run_access_callback.addArtifactArg(exe);
        run_access_callback.addFileArg(b.path("packages/runtime/test/tool_modules/fs_access_callback.mjs"));
        run_access_callback.expectStdOutEqual("OK callback access, actual permissions and errno, all modes, mutation and promisify\n");
        home_runtime_smoke_step.dependOn(&run_access_callback.step);
        const run_access_callback_throw = b.addRunArtifact(exe);
        run_access_callback_throw.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_access_callback_throw.addArgs(&.{ "run", "fs_access_callback_throw.cjs" });
        run_access_callback_throw.expectStdOutEqual("OK native access callback exception dispatch\n");
        home_runtime_smoke_step.dependOn(&run_access_callback_throw.step);
        const run_append = b.addSystemCommand(&.{"python3"});
        run_append.addFileArg(b.path("packages/runtime/test/tool_append_fixture.py"));
        run_append.addArtifactArg(exe);
        run_append.addFileArg(b.path("packages/runtime/test/tool_modules/fs_append_file.mjs"));
        run_append.expectStdOutEqual("OK actual append bytes, UTF-8, binary views, descriptor offsets, flags and OS errors\n");
        home_runtime_smoke_step.dependOn(&run_append.step);
        const run_creation_modes = b.addSystemCommand(&.{"python3"});
        run_creation_modes.addFileArg(b.path("packages/runtime/test/tool_mode_fixture.py"));
        run_creation_modes.addArtifactArg(exe);
        run_creation_modes.addFileArg(b.path("packages/runtime/test/tool_modules/fs_creation_modes.mjs"));
        run_creation_modes.expectStdOutEqual("OK native file/directory creation modes, umasks, existing nodes and invalid-mode rejection\n");
        home_runtime_smoke_step.dependOn(&run_creation_modes.step);
        const run_descriptors = b.addSystemCommand(&.{"python3"});
        run_descriptors.addFileArg(b.path("packages/runtime/test/tool_descriptor_fixture.py"));
        run_descriptors.addArtifactArg(exe);
        run_descriptors.addFileArg(b.path("packages/runtime/test/tool_modules/fs_descriptors.mjs"));
        run_descriptors.expectStdOutEqual("OK native descriptors, exact bytes, kernel append, inherited handles and syscall errors\n");
        home_runtime_smoke_step.dependOn(&run_descriptors.step);
        inline for (.{
            .{ "entry.mjs", "OK actual string/numeric/merged enum exports, namespace identity and lexical module binding\n" },
            .{ "entry.cjs", "OK actual CJS enum exports and namespace members\n" },
        }) |case| {
            const run_enum_exports = b.addRunArtifact(exe);
            run_enum_exports.addArg("run");
            run_enum_exports.addFileArg(b.path("packages/runtime/test/tool_modules/enum_exports/" ++ case[0]));
            run_enum_exports.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&run_enum_exports.step);
        }
        const run_async_property_names = b.addRunArtifact(exe);
        run_async_property_names.addArgs(&.{ "run", "packages/runtime/test/tool_modules/async_property_names.mjs" });
        run_async_property_names.expectStdOutEqual("OK actual async keyword, literal, computed and generator methods\n");
        home_runtime_smoke_step.dependOn(&run_async_property_names.step);
        const run_decimal_property_keys = b.addRunArtifact(exe);
        run_decimal_property_keys.addArgs(&.{ "run", "packages/runtime/test/tool_modules/decimal_property_keys.mjs" });
        run_decimal_property_keys.expectStdOutEqual("OK exact decimal string keys and actual Number exponent keys\n");
        home_runtime_smoke_step.dependOn(&run_decimal_property_keys.step);
        const run_bun_env = b.addRunArtifact(exe);
        run_bun_env.addArg("run");
        run_bun_env.addFileArg(b.path("packages/runtime/test/tool_modules/bun_env.mjs"));
        run_bun_env.setEnvironmentVariable("ECOSYSTEM_ENV_WITNESS", "native-witness");
        run_bun_env.expectStdOutEqual("OK actual OS environment aliases, descriptor, mutation and native child forwarding\n");
        home_runtime_smoke_step.dependOn(&run_bun_env.step);
        const run_os_platform = b.addRunArtifact(exe);
        run_os_platform.addArg("run");
        run_os_platform.addFileArg(b.path("packages/runtime/test/tool_modules/os_platform.mjs"));
        run_os_platform.expectStdOutEqual("OK native OS platform source, aliases and Node process-property semantics\n");
        home_runtime_smoke_step.dependOn(&run_os_platform.step);
        const run_jsdoc_boundaries = b.addRunArtifact(exe);
        run_jsdoc_boundaries.addArg("run");
        run_jsdoc_boundaries.addFileArg(b.path("packages/runtime/test/tool_modules/jsdoc_literal_boundaries.mjs"));
        run_jsdoc_boundaries.expectStdOutEqual("OK JSDoc literal boundaries and actual nested regexp execution\n");
        home_runtime_smoke_step.dependOn(&run_jsdoc_boundaries.step);
        const run_quoted_property_names = b.addRunArtifact(exe);
        run_quoted_property_names.addArg("run");
        run_quoted_property_names.addFileArg(b.path("packages/runtime/test/tool_modules/quoted_property_names.mjs"));
        run_quoted_property_names.expectStdOutEqual("OK exact quoted property names and TypeScript character map\n");
        home_runtime_smoke_step.dependOn(&run_quoted_property_names.step);
        const run_inline_expressions = b.addRunArtifact(exe);
        run_inline_expressions.addArg("run");
        run_inline_expressions.addFileArg(b.path("packages/runtime/test/tool_modules/inline_expression_statements.mjs"));
        run_inline_expressions.expectStdOutEqual("OK inline expression statement grouping and actual destructuring effects\n");
        home_runtime_smoke_step.dependOn(&run_inline_expressions.step);
        inline for (.{
            .{ "contextual_type_assignment.mjs", "OK actual contextual type assignments across blocks and exported function bodies\n" },
            .{ "contextual_type_alias.ts", "OK actual type aliases erase without consuming contextual assignments\n" },
        }) |case| {
            const run_contextual_type = b.addRunArtifact(exe);
            run_contextual_type.addArg("run");
            run_contextual_type.addFileArg(b.path("packages/runtime/test/tool_modules/" ++ case[0]));
            run_contextual_type.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&run_contextual_type.step);
        }
        const run_async_property_newline = b.addRunArtifact(exe);
        run_async_property_newline.addArgs(&.{ "run", "packages/runtime/test/tool_modules/async_property_newline.cjs" });
        run_async_property_newline.expectExitCode(1);
        run_async_property_newline.expectStdOutEqual("");
        home_runtime_smoke_step.dependOn(&run_async_property_newline.step);
        const tool_file_tests = b.addTest(.{
            .name = "home-tool-file-io-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_fs.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        tool_file_tests.root_module.addAnonymousImport("tool_file_text_reference", .{
            .root_source_file = b.path("packages/runtime/test/tool_file_text_reference.zig"),
        });
        const tool_file_test_bin = b.step("home-tool-file-io-test-bin", "Compile the native filesystem tests without running them");
        tool_file_test_bin.dependOn(&b.addInstallArtifact(tool_file_tests, .{}).step);
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_file_tests).step);
        const run_native_copy = b.addSystemCommand(&.{"python3"});
        run_native_copy.addFileArg(b.path("packages/runtime/test/tool_copy_fixture.py"));
        run_native_copy.addArtifactArg(exe);
        run_native_copy.addFileArg(b.path("packages/runtime/test/tool_modules/node_cp.mjs"));
        run_native_copy.addFileArg(b.path("packages/runtime/test/tool_modules/node_cp_unsupported.mjs"));
        run_native_copy.expectStdOutEqual("NODE CP 49 CHECKS OK\nNODE CP UNSUPPORTED 12 CHECKS OK\nHOST CP INDEPENDENT 9 MiB FILE HASHES OK\n");
        home_runtime_smoke_step.dependOn(&run_native_copy.step);
        const tool_sqlite_tests = b.addTest(.{
            .name = "home-tool-native-sqlite-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_sqlite_pool.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        tool_sqlite_tests.root_module.addImport("tool_sqlite_native", tool_sqlite_native_pkg);
        const exec_capture_tests = b.addTest(.{
            .name = "home-tool-exec-capture-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_exec_capture.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const exec_capture_step = b.step("home-tool-exec-capture-test", "Verify genuine duplex pipe transport, limits and ownership");
        exec_capture_step.dependOn(&b.addRunArtifact(exec_capture_tests).step);
        home_runtime_smoke_step.dependOn(exec_capture_step);
        const exec_capture_fixture = b.addSystemCommand(&.{"python3"});
        exec_capture_fixture.addFileArg(b.path("packages/runtime/test/tool_exec_fixture.py"));
        exec_capture_fixture.addArtifactArg(exe);
        exec_capture_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_exec_capture.mjs"));
        exec_capture_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_exec_mirror.mjs"));
        exec_capture_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_exec_unsupported.mjs"));
        exec_capture_fixture.addFileArg(b.path("packages/runtime/test/tool_exec_child.py"));
        home_runtime_smoke_step.dependOn(&exec_capture_fixture.step);
        b.step("home-tool-exec-capture-smoke", "Verify genuine binary child input/output and explicit unsupported modes").dependOn(&exec_capture_fixture.step);
        const spawn_sync_fixture = b.addSystemCommand(&.{"python3"});
        spawn_sync_fixture.addFileArg(b.path("packages/runtime/test/tool_spawn_sync_fixture.py"));
        spawn_sync_fixture.addArtifactArg(exe);
        spawn_sync_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_spawn_sync.cjs"));
        spawn_sync_fixture.addArg("--home-profile");
        home_runtime_smoke_step.dependOn(&spawn_sync_fixture.step);
        b.step("home-tool-spawn-sync-smoke", "Verify actual Node synchronous child transport, results and native descriptor ownership").dependOn(&spawn_sync_fixture.step);
        const exec_shell_fixture = b.addSystemCommand(&.{"python3"});
        exec_shell_fixture.addFileArg(b.path("packages/runtime/test/tool_exec_shell_fixture.py"));
        exec_shell_fixture.addArtifactArg(exe);
        exec_shell_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_exec_shell.mjs"));
        home_runtime_smoke_step.dependOn(&exec_shell_fixture.step);
        b.step("home-tool-exec-shell-smoke", "Verify real shell command execution, IO and inherited descriptors").dependOn(&exec_shell_fixture.step);

        const sqlite_test_step = b.step("home-tool-sqlite-test", "Run real native SQLite ownership and data tests");
        sqlite_test_step.dependOn(&b.addRunArtifact(tool_sqlite_tests).step);
        home_runtime_smoke_step.dependOn(sqlite_test_step);
        const sqlite_fixture = b.addSystemCommand(&.{"python3"});
        sqlite_fixture.addFileArg(b.path("packages/runtime/test/tool_sqlite_fixture.py"));
        sqlite_fixture.addArtifactArg(exe);
        sqlite_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/bun_sqlite_contract.mjs"));
        sqlite_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/bun_sqlite_reopen.mjs"));
        home_runtime_smoke_step.dependOn(&sqlite_fixture.step);
        const sqlite_unsupported = b.addRunArtifact(exe);
        sqlite_unsupported.setCwd(b.path("packages/runtime/test/tool_modules"));
        sqlite_unsupported.addArgs(&.{ "run-profile", "bun_sqlite_unsupported.mjs" });
        sqlite_unsupported.expectStdOutEqual("HOME SQLITE UNSUPPORTED 11 REFUSALS OK\n");
        home_runtime_smoke_step.dependOn(&sqlite_unsupported.step);

        const tool_dns_tests = b.addTest(.{
            .name = "home-tool-system-lookup-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_dns_lookup.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_dns_tests).step);
        const tool_dns_fixture = b.addSystemCommand(&.{"python3"});
        tool_dns_fixture.addFileArg(b.path("packages/runtime/test/tool_dns_fixture.py"));
        tool_dns_fixture.addArtifactArg(exe);
        tool_dns_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&tool_dns_fixture.step);
        b.step("home-tool-dns-lookup-smoke", "Verify actual system lookup, physical host answers and promise liveness").dependOn(&tool_dns_fixture.step);
        const tool_cpu_tests = b.addTest(.{
            .name = "home-tool-cpu-availability-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_cpu.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_cpu_tests).step);
        const tool_cpu_info_tests = b.addTest(.{
            .name = "home-tool-cpu-information-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_cpu_info.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_cpu_info_tests).step);
        const run_cpu_information = b.addSystemCommand(&.{"python3"});
        run_cpu_information.addFileArg(b.path("packages/runtime/test/tool_cpu_info_fixture.py"));
        run_cpu_information.addArtifactArg(exe);
        run_cpu_information.addFileArg(b.path("packages/runtime/test/tool_modules/node_cpu_information.mjs"));
        run_cpu_information.expectStdOutEqual("NODE CPU INFORMATION 14 CHECKS OK\nNATIVE CPU SNAPSHOT MATCHES HOST\n");
        home_runtime_smoke_step.dependOn(&run_cpu_information.step);
        const tool_child_tests = b.addTest(.{
            .name = "home-tool-child-lifecycle-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_child_pool.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const child_test_bin = b.step("home-tool-child-lifecycle-test-bin", "Compile native child lifecycle tests without running them");
        child_test_bin.dependOn(&b.addInstallArtifact(tool_child_tests, .{}).step);
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_child_tests).step);
        const run_spawn = b.addSystemCommand(&.{"python3"});
        run_spawn.addFileArg(b.path("packages/runtime/test/tool_spawn_fixture.py"));
        run_spawn.addArtifactArg(exe);
        run_spawn.expectStdOutEqual("OK real child lifecycle, inherited I/O, owner-loop liveness, cleanup and refusals\n");
        home_runtime_smoke_step.dependOn(&run_spawn.step);
        const run_util_types = b.addRunArtifact(exe);
        run_util_types.addArg("run");
        run_util_types.addFileArg(b.path(if (tool_use_zig_js) "packages/runtime/test/tool_modules/util_types.mjs" else "packages/runtime/test/tool_modules/util_types_unsupported.mjs"));
        run_util_types.expectStdOutEqual(if (tool_use_zig_js) "OK native Promise/Proxy brands, revoked proxies, zero traps and unchanged rejection state\n" else "OK explicit unsupported native brand inspection on JSC reference backend\n");
        home_runtime_smoke_step.dependOn(&run_util_types.step);
        const run_file_utf8_native = b.addRunArtifact(exe);
        run_file_utf8_native.addArgs(&.{ "run", "packages/runtime/test/tool_modules/bun_file_utf8_native.mjs" });
        run_file_utf8_native.expectStdOutEqual("OK actual file UTF-8 matches 65536 byte pairs and multibyte boundaries\n");
        home_runtime_smoke_step.dependOn(&run_file_utf8_native.step);
        const tool_glob_matcher_tests = b.addTest(.{ .name = "home-tool-glob-matcher-tests", .root_module = tool_glob_matcher_pkg });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_glob_matcher_tests).step);
        const tool_glob_walk_tests = b.addTest(.{
            .name = "home-tool-glob-walk-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_glob_walk.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        tool_glob_walk_tests.root_module.addImport("tool_glob_matcher", tool_glob_matcher_pkg);
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_glob_walk_tests).step);
        inline for (.{
            .{ "glob_contract.mjs", "OK actual filesystem glob sync async options and matching\n" },
            .{ "glob_unsupported.mjs", "OK explicit unsupported glob scans remain errors\n" },
        }) |case| {
            const run_home_tool_glob = b.addRunArtifact(exe);
            run_home_tool_glob.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_glob.addArgs(&.{ "run", case[0] });
            run_home_tool_glob.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&run_home_tool_glob.step);
        }
        const run_home_tool_file = b.addRunArtifact(exe);
        run_home_tool_file.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_file.addArgs(&.{ "run", "bun_file_contract.mjs" });
        run_home_tool_file.expectStdOutEqual("OK real Bun file reads, bytes, metadata and failures\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_file.step);
        const run_home_tool_write = b.addRunArtifact(exe);
        run_home_tool_write.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_write.addArgs(&.{ "run", "bun_write_contract.mjs" });
        run_home_tool_write.expectStdOutEqual("OK real Bun pathname writes, byte counts, truncation and failures\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_write.step);
        b.step("home-tool-bun-write-smoke", "Verify actual pathname writes and byte acknowledgements").dependOn(&run_home_tool_write.step);
        const run_home_tool_write_unsupported = b.addRunArtifact(exe);
        run_home_tool_write_unsupported.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_write_unsupported.addArgs(&.{ "run-profile", "bun_write_unsupported.mjs" });
        run_home_tool_write_unsupported.expectStdOutEqual("OK unsupported Bun writes remain explicit failures\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_write_unsupported.step);
        b.step("home-tool-bun-write-profile-smoke", "Verify unsupported write forms remain failures").dependOn(&run_home_tool_write_unsupported.step);
        const run_home_tool_write_modes = b.addSystemCommand(&.{ "/bin/sh", "-c", "umask 0\nexec \"$@\"", "home-write-modes" });
        run_home_tool_write_modes.addArtifactArg(exe);
        run_home_tool_write_modes.addArgs(&.{ "run", "packages/runtime/test/tool_modules/bun_write_creation_mode.mjs" });
        run_home_tool_write_modes.expectStdOutEqual("OK Bun pathname creation modes before umask\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_write_modes.step);
        b.step("home-tool-bun-write-mode-smoke", "Verify real creation modes in an isolated umask-zero process").dependOn(&run_home_tool_write_modes.step);
        const run_home_tool_file_buffer = b.addRunArtifact(exe);
        run_home_tool_file_buffer.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_file_buffer.addArgs(&.{ "run", "bun_file_buffer_independent.mjs" });
        run_home_tool_file_buffer.expectStdOutEqual("OK file reads independent of public Buffer methods\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_file_buffer.step);
        const markdown_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("packages/runtime/test/tool_markdown.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tool_markdown_parser", .module = tool_markdown_parser_pkg }},
        }) });
        const run_markdown_tests = b.addRunArtifact(markdown_tests);
        home_runtime_smoke_step.dependOn(&run_markdown_tests.step);
        const markdown_test_step = b.step("home-tool-markdown-test", "Test the owned native HTML renderer and allocation ownership");
        markdown_test_step.dependOn(&run_markdown_tests.step);
        const run_markdown = b.addRunArtifact(exe);
        run_markdown.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_markdown.addArgs(&.{ "run", "bun_markdown.mjs" });
        run_markdown.expectStdOutEqual("OK actual Markdown HTML 217 text/options + 265 binary cases and input contracts\n");
        home_runtime_smoke_step.dependOn(&run_markdown.step);
        const run_markdown_limits = b.addRunArtifact(exe);
        run_markdown_limits.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_markdown_limits.addArgs(&.{ "run", "bun_markdown_buffer_limits.mjs" });
        run_markdown_limits.expectStdOutEqual("OK Markdown reentrant buffer detachment is explicitly refused\n");
        home_runtime_smoke_step.dependOn(&run_markdown_limits.step);
        const run_string_escape_units = b.addRunArtifact(exe);
        run_string_escape_units.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_string_escape_units.addArgs(&.{ "run", "string_escape_units.mjs" });
        run_string_escape_units.expectStdOutEqual("OK 16 escaped/literal strings, property keys and function code units\n");
        home_runtime_smoke_step.dependOn(&run_string_escape_units.step);
        const run_parenthesized_return = b.addRunArtifact(exe);
        run_parenthesized_return.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_parenthesized_return.addArgs(&.{ "run", "parenthesized_return.ts" });
        run_parenthesized_return.expectStdOutEqual("OK Home parenthesized function return annotations\n");
        home_runtime_smoke_step.dependOn(&run_parenthesized_return.step);
        const run_contextual_identifiers = b.addRunArtifact(exe);
        run_contextual_identifiers.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_contextual_identifiers.addArgs(&.{ "run", "contextual_identifiers.mjs" });
        run_contextual_identifiers.expectStdOutEqual("OK contextual identifier object values, arrays, shorthand and arrows\n");
        home_runtime_smoke_step.dependOn(&run_contextual_identifiers.step);
        const run_home_tool_bun_argv = b.addRunArtifact(exe);
        run_home_tool_bun_argv.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_bun_argv.addArgs(&.{ "run", "bun_argv.mjs", "first", "second space" });
        run_home_tool_bun_argv.expectStdOutEqual("OK actual Bun argv identity and arguments\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_bun_argv.step);
        // This capability gate is explicit: requesting it on a backend without
        // an actual rejection checkpoint fails, rather than skipping cases.
        const home_tool_rejections_step = b.step("home-tool-rejections-smoke", "Verify actual unhandled-rejection status and events");
        // This gate must fail on a backend without actual execution snapshots.
        const home_tool_async_context_step = b.step("home-tool-async-context-smoke", "Verify genuine async-context propagation through engine jobs");
        const run_timer_context = b.addRunArtifact(exe);
        run_timer_context.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_timer_context.addArgs(&.{ "run", "timers_async_context.mjs" });
        run_timer_context.expectStdOutEqual("OK actual timer context across callbacks, nested tasks, jobs, awaits and exceptions\n");
        home_tool_async_context_step.dependOn(&run_timer_context.step);
        const run_immediate_context = b.addSystemCommand(&.{"python3"});
        run_immediate_context.addFileArg(b.path("packages/runtime/test/tool_immediates_fixture.py"));
        run_immediate_context.addArtifactArg(exe);
        run_immediate_context.addFileArg(b.path("packages/runtime/test/tool_modules/immediates_async_context.mjs"));
        run_immediate_context.addArg("--context");
        home_tool_async_context_step.dependOn(&run_immediate_context.step);
        inline for (.{ .{ "reject", 1, "exit 1\n" }, .{ "reject-listener", 0, "rejected identity\nexit 0\n" } }) |case| {
            const run_immediate_rejection = b.addRunArtifact(exe);
            run_immediate_rejection.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_immediate_rejection.addArg("run");
            run_immediate_rejection.addFileArg(b.path("packages/runtime/test/tool_modules/node_immediates.mjs"));
            run_immediate_rejection.addArg(case[0]);
            run_immediate_rejection.expectExitCode(case[1]);
            run_immediate_rejection.expectStdOutEqual(case[2]);
            home_tool_rejections_step.dependOn(&run_immediate_rejection.step);
        }
        inline for (.{
            .{ "reject", 1, "exit 1\n" },
            .{ "reject-listener", 0, "rejected identity\nexit 0\n" },
        }) |case| {
            const run_timer_rejection = b.addRunArtifact(exe);
            run_timer_rejection.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_timer_rejection.addArgs(&.{ "run", "timers_exit.cjs", case[0] });
            run_timer_rejection.expectExitCode(case[1]);
            run_timer_rejection.expectStdOutEqual(case[2]);
            home_tool_rejections_step.dependOn(&run_timer_rejection.step);
        }
        const run_home_tool_async_context = b.addRunArtifact(exe);
        run_home_tool_async_context.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_async_context.addArgs(&.{ "run", "async_context.mjs" });
        run_home_tool_async_context.expectStdOutEqual("OK actual async context across await, callbacks, siblings, exit and species\n");
        home_tool_async_context_step.dependOn(&run_home_tool_async_context.step);
        inline for (.{
            .{ "error", 1, "exit 1\n" },
            .{ "undefined", 1, "exit 1\n" },
            .{ "chain", 1, "exit 1\n" },
            .{ "async", 1, "exit 1\n" },
            .{ "handled", 0, "handled\nexit 0\n" },
            .{ "microtask-handled", 0, "microtask handled\nexit 0\n" },
            .{ "listener", 0, "notification identity\nexit 0\n" },
            .{ "uncaught", 21, "monitor\nuncaught identity\nexit 21\n" },
            .{ "wrapped", 22, "wrapped rejection\nexit 22\n" },
            .{ "listener-throw", 1, "exit 1\n" },
            .{ "handler-throw", 7, "" },
            .{ "second", 1, "first notification\nexit 1\n" },
        }) |case| {
            const run_home_tool_rejection = b.addRunArtifact(exe);
            run_home_tool_rejection.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_rejection.addArgs(&.{ "run", "unhandled_rejection.cjs", case[0] });
            run_home_tool_rejection.expectExitCode(case[1]);
            run_home_tool_rejection.expectStdOutEqual(case[2]);
            home_tool_rejections_step.dependOn(&run_home_tool_rejection.step);
        }
        home_runtime_smoke_step.dependOn(&run_home_tool_smoke.step);
        home_runtime_smoke_step.dependOn(&run_home_tool_package_smoke.step);
        const run_home_tool_argv = b.addRunArtifact(exe);
        run_home_tool_argv.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_argv.addArgs(&.{ "run", "../tool_modules/./argv_entry.cjs", "first", "second" });
        run_home_tool_argv.expectStdOutEqual("OK absolute entry guard\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_argv.step);
        const run_home_tool_meta_smoke = b.addRunArtifact(exe);
        run_home_tool_meta_smoke.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_meta_smoke.addArgs(&.{ "run", "import_meta_entry.ts" });
        home_runtime_smoke_step.dependOn(&run_home_tool_meta_smoke.step);
        const run_home_tool_transpile_smoke = b.addRunArtifact(exe);
        run_home_tool_transpile_smoke.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_transpile_smoke.addArgs(&.{ "run", "runtime_transpile_entry.ts" });
        home_runtime_smoke_step.dependOn(&run_home_tool_transpile_smoke.step);
        const run_home_tool_computed_sequences = b.addRunArtifact(exe);
        run_home_tool_computed_sequences.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_computed_sequences.addArgs(&.{ "run", "computed_property_sequences.ts" });
        run_home_tool_computed_sequences.expectStdOutEqual("OK computed sequence keys, getters, setters, fields and binding order\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_computed_sequences.step);
        const run_home_tool_sequence_statements = b.addRunArtifact(exe);
        run_home_tool_sequence_statements.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_sequence_statements.addArgs(&.{ "run", "sequence_expression_statements.ts" });
        run_home_tool_sequence_statements.expectStdOutEqual("OK sequence expression statements preserve grouping and side-effect order\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_sequence_statements.step);
        const run_home_tool_performance = b.addRunArtifact(exe);
        run_home_tool_performance.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_performance.addArgs(&.{ "run", "performance_clock.mjs" });
        run_home_tool_performance.expectStdOutEqual("OK actual native monotonic Performance clock\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_performance.step);
        const run_home_tool_user_timing = b.addRunArtifact(exe);
        run_home_tool_user_timing.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_user_timing.addArgs(&.{ "run", "user_timing.mjs" });
        run_home_tool_user_timing.expectStdOutEqual("OK real native User Timing marks, entries, order, queries, clearing, brands and validation\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_user_timing.step);
        const run_home_tool_overloads = b.addRunArtifact(exe);
        run_home_tool_overloads.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_overloads.addArgs(&.{ "run", "overload_entry.ts" });
        run_home_tool_overloads.expectStdOutEqual("OK actual exported overload bindings\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_overloads.step);
        const run_home_tool_ambient = b.addRunArtifact(exe);
        run_home_tool_ambient.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_ambient.addArgs(&.{ "run", "ambient_entry.ts" });
        run_home_tool_ambient.expectStdOutEqual("OK actual ambient augmentation erasure\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_ambient.step);
        const run_home_tool_comments = b.addRunArtifact(exe);
        run_home_tool_comments.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_comments.addArgs(&.{ "run", "comment_boundary_entry.ts" });
        run_home_tool_comments.expectStdOutEqual("OK bounded leading documentation emission\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_comments.step);
        const run_home_tool_declaration_scope = b.addRunArtifact(exe);
        run_home_tool_declaration_scope.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_declaration_scope.addArgs(&.{ "run", "declaration_scope.mjs" });
        run_home_tool_declaration_scope.expectStdOutEqual("OK actual nested declaration scope and initialization\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_declaration_scope.step);
        const run_home_tool_object_prefix = b.addRunArtifact(exe);
        run_home_tool_object_prefix.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_object_prefix.addArgs(&.{ "run", "object_prefix.mjs" });
        run_home_tool_object_prefix.expectStdOutEqual("OK actual object prefix update values and order\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_object_prefix.step);
        const run_home_tool_basename = b.addRunArtifact(exe);
        run_home_tool_basename.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_basename.addArgs(&.{ "run", "path_basename.mjs" });
        run_home_tool_basename.expectStdOutEqual("OK actual POSIX basename and suffix boundaries\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_basename.step);
        const run_home_tool_extname = b.addRunArtifact(exe);
        run_home_tool_extname.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_extname.addArgs(&.{ "run", "path_extname.mjs" });
        run_home_tool_extname.expectStdOutEqual("OK actual POSIX extname lexical boundaries, aliases and validation\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_extname.step);
        const source_extensions = b.step("home-tool-source-extensions", "Verify TypeScript source extension substitution and exact package boundaries");
        const run_source_extensions = b.addRunArtifact(exe);
        run_source_extensions.addArgs(&.{ "run", "packages/runtime/test/tool_modules/js_extension_resolution/entry.mjs" });
        run_source_extensions.expectStdOutEqual("JS EXTENSION RESULTS {\"cases\":25,\"checks\":54,\"passed\":54,\"failures\":[]}\nJS EXTENSION 54 EXECUTED CHECKS OK\n");
        source_extensions.dependOn(&run_source_extensions.step);
        const run_extension_guards = b.addRunArtifact(exe);
        run_extension_guards.addArgs(&.{ "run", "packages/runtime/test/tool_modules/js_extension_resolution/guards.mjs" });
        run_extension_guards.expectStdOutEqual("JS EXTENSION PACKAGE RESULTS {\"checks\":5,\"passed\":5,\"failures\":[]}\nJS EXTENSION PACKAGE GUARDS 5 CHECKS OK\n");
        source_extensions.dependOn(&run_extension_guards.step);
        home_runtime_smoke_step.dependOn(source_extensions);
        const transpiler_sync = b.step("home-tool-transpiler-sync", "Verify real in-memory TypeScript transforms and explicit unsupported options");
        const run_transpiler_sync = b.addRunArtifact(exe);
        run_transpiler_sync.addArgs(&.{ "run-profile", "packages/runtime/test/tool_modules/transpiler_sync.mjs", "--home-refusals" });
        run_transpiler_sync.expectStdOutEqual("TRANSPILE SYNC RESULTS {\"checks\":20,\"passed\":20,\"failures\":[]}\nTRANSPILE EXPLICIT REFUSALS 16\nTRANSPILE 20 EXECUTED CHECKS OK\n");
        transpiler_sync.dependOn(&run_transpiler_sync.step);
        home_runtime_smoke_step.dependOn(transpiler_sync);
        const late_static_imports = b.step("home-tool-late-static-imports", "Verify initialized static bindings before module body code");
        const late_import_emit_tests = b.addTest(.{
            .name = "home-tool-static-import-emission-tests",
            .root_module = ts_emit_pkg,
            .filters = &.{"commonjs host static import"},
        });
        late_static_imports.dependOn(&b.addRunArtifact(late_import_emit_tests).step);
        const run_late_static_imports = b.addRunArtifact(exe);
        run_late_static_imports.addArgs(&.{ "run", "packages/runtime/test/tool_modules/late_static_imports/entry.mjs" });
        run_late_static_imports.expectStdOutEqual("LATE STATIC IMPORT RESULTS {\"checks\":19,\"passed\":19,\"failures\":[]}\nLATE STATIC IMPORT 19 CHECKS OK\n");
        late_static_imports.dependOn(&run_late_static_imports.step);
        home_runtime_smoke_step.dependOn(late_static_imports);
        const run_home_tool_module_scope = b.addRunArtifact(exe);
        run_home_tool_module_scope.setCwd(b.path("packages/runtime/test/tool_modules/module_scope"));
        run_home_tool_module_scope.addArgs(&.{ "run", "entry.mjs" });
        run_home_tool_module_scope.expectStdOutEqual("OK actual ESM binding scopes and preserved CommonJS parameters: 9 modules\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_module_scope.step);
        const run_home_tool_syntax_smoke = b.addRunArtifact(exe);
        run_home_tool_syntax_smoke.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_syntax_smoke.addArgs(&.{ "run", "runtime_invalid_syntax.js" });
        run_home_tool_syntax_smoke.expectExitCode(1);
        home_runtime_smoke_step.dependOn(&run_home_tool_syntax_smoke.step);
        const run_home_tool_interop_smoke = b.addRunArtifact(exe);
        run_home_tool_interop_smoke.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_interop_smoke.addArgs(&.{ "run", "interop_entry.ts" });
        home_runtime_smoke_step.dependOn(&run_home_tool_interop_smoke.step);
        const run_home_tool_mixed_imports = b.addRunArtifact(exe);
        run_home_tool_mixed_imports.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_mixed_imports.addArgs(&.{ "run", "mixed_imports_entry.mjs" });
        run_home_tool_mixed_imports.expectStdOutEqual("OK mixed import bindings 42\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_mixed_imports.step);
        inline for (.{
            .{ "node_stream_flow.mjs", "{\"data\":\"AB\",\"finished\":true,\"ended\":true}\n" },
            .{ "node_stream_backpressure.mjs", "{\"accepted\":false,\"trace\":[\"write:a\",\"ack:a\",\"drain\",\"write:b\",\"ack:b\"],\"finished\":true}\n" },
            .{ "node_stream_failure.mjs", "OK actual pipeline error identity and cleanup\n" },
            .{ "node_stream_contract.mjs", @embedFile("packages/runtime/test/tool_modules/node_stream_contract.expected.json") },
            .{ "node_stream_errors.mjs", @embedFile("packages/runtime/test/tool_modules/node_stream_errors.expected.json") },
        }) |case| {
            const run_home_tool_stream = b.addRunArtifact(exe);
            run_home_tool_stream.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_stream.addArgs(&.{ "run", case[0] });
            run_home_tool_stream.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&run_home_tool_stream.step);
        }
        const run_home_tool_pending_stream = b.addRunArtifact(exe);
        run_home_tool_pending_stream.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_pending_stream.addArgs(&.{ "run", "node_stream_pending.mjs" });
        run_home_tool_pending_stream.expectExitCode(1);
        run_home_tool_pending_stream.expectStdOutEqual("waiting for actual write acknowledgment\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_pending_stream.step);
        const compression_tests = b.addTest(.{
            .name = "home-tool-compression-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_gzip.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const compression_step = b.step("home-tool-compression-test", "Verify real bounded native codecs and allocation cleanup");
        compression_step.dependOn(&b.addRunArtifact(compression_tests).step);
        home_runtime_smoke_step.dependOn(compression_step);
        const raw_deflate_fixture = b.addSystemCommand(&.{"python3"});
        raw_deflate_fixture.addFileArg(b.path("packages/runtime/test/tool_deflate_raw_fixture.py"));
        raw_deflate_fixture.addArtifactArg(exe);
        raw_deflate_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_deflate_raw.mjs"));
        home_runtime_smoke_step.dependOn(&raw_deflate_fixture.step);
        b.step("home-tool-deflate-raw-smoke", "Decode actual raw-deflate outputs independently and verify callbacks").dependOn(&raw_deflate_fixture.step);
        const run_home_tool_gzip = b.addRunArtifact(exe);
        run_home_tool_gzip.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_gzip.addArgs(&.{ "run", "node_gzip_contract.mjs" });
        run_home_tool_gzip.expectStdOutEqual("OK real gzip bytes, independent decoding, validation and pipelines\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_gzip.step);
        const tool_exports_tests = b.addTest(.{
            .name = "home-tool-package-exports-tests",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/runtime/src/jsc/tool_package_exports.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_exports_tests).step);
        if (target.result.os.tag != .windows) {
            const tool_emit_cache_tests = b.addTest(.{
                .name = "home-tool-emit-cache-tests",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("packages/runtime/src/jsc/tool_emit_cache.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_emit_cache_tests).step);
            const tool_child_start_tests = b.addTest(.{
                .name = "home-tool-child-start-tests",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("packages/runtime/src/jsc/tool_child_start.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            home_runtime_smoke_step.dependOn(&b.addRunArtifact(tool_child_start_tests).step);
            const run_home_tool_emit_cache = b.addRunArtifact(exe);
            run_home_tool_emit_cache.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_emit_cache.addArgs(&.{ "run", "emit_cache.mjs" });
            run_home_tool_emit_cache.expectStdOutEqual("OK emitted modules kept between runs\n");
            home_runtime_smoke_step.dependOn(&run_home_tool_emit_cache.step);
            const run_utf8_encoding = b.addRunArtifact(exe);
            run_utf8_encoding.addArgs(&.{ "run", "packages/runtime/test/tool_modules/utf8_encoding.mjs" });
            run_utf8_encoding.expectStdOutEqual("OK text encoded as UTF-8\n");
            home_runtime_smoke_step.dependOn(&run_utf8_encoding.step);

            const run_escape_html = b.addRunArtifact(exe);
            run_escape_html.addArgs(&.{ "run", "packages/runtime/test/tool_modules/escape_html.mjs" });
            run_escape_html.expectStdOutEqual("OK text escaped for HTML\n");
            home_runtime_smoke_step.dependOn(&run_escape_html.step);

            const run_file_status = b.addRunArtifact(exe);
            run_file_status.addArgs(&.{ "run", "packages/runtime/test/tool_modules/file_status.mjs" });
            run_file_status.expectStdOutEqual("OK file status and hashes\n");
            home_runtime_smoke_step.dependOn(&run_file_status.step);

            const run_read_text = b.addRunArtifact(exe);
            run_read_text.addArgs(&.{ "run", "packages/runtime/test/tool_modules/read_text.mjs" });
            run_read_text.expectStdOutEqual("OK files read as text\n");
            home_runtime_smoke_step.dependOn(&run_read_text.step);

            const run_background_lookup = b.addRunArtifact(exe);
            run_background_lookup.addArgs(&.{ "run", "packages/runtime/test/tool_modules/background_lookup.mjs" });
            run_background_lookup.expectStdOutEqual("OK names looked up in the background\n");
            home_runtime_smoke_step.dependOn(&run_background_lookup.step);
        }
        const run_home_tool_exports = b.addRunArtifact(exe);
        run_home_tool_exports.setCwd(b.path("packages/runtime/test/tool_modules/package_exports"));
        run_home_tool_exports.addArgs(&.{ "run", "entry.mjs" });
        run_home_tool_exports.expectStdOutEqual("OK actual package exports conditions, patterns and blocked targets\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_exports.step);
        for ([_][]const []const u8{
            &.{ "run", "entry.mjs", "prod", "--conditions", "argument-value" },
            &.{ "--conditions", "development", "--conditions=first", "--conditions", "second", "run", "entry.mjs", "dev", "--conditions", "argument-value" },
            &.{ "--conditions=development,first", "run", "entry.mjs", "literal", "--conditions", "argument-value" },
        }, [_][]const u8{ "prod", "dev", "literal" }) |args, mode| {
            const run_conditions = b.addRunArtifact(exe);
            run_conditions.setCwd(b.path("packages/runtime/test/tool_modules/custom_conditions"));
            run_conditions.addArgs(args);
            run_conditions.expectStdOutEqual(b.fmt("OK actual custom package conditions {s}\n", .{mode}));
            home_runtime_smoke_step.dependOn(&run_conditions.step);
        }

        inline for (.{ "require-only", "blocked", "missing-array", "extensionless", "directory" }) |name| {
            const run_home_tool_export_rejection = b.addRunArtifact(exe);
            run_home_tool_export_rejection.setCwd(b.path("packages/runtime/test/tool_modules/package_exports"));
            run_home_tool_export_rejection.addArgs(&.{ "run", "reject-" ++ name ++ ".mjs" });
            run_home_tool_export_rejection.expectExitCode(1);
            home_runtime_smoke_step.dependOn(&run_home_tool_export_rejection.step);
        }
        inline for (.{
            .{ "entry.mjs", "OK actual dynamic import graphs namespaces referrers and failures\n" },
            .{ "unsupported.mjs", "OK unsupported dynamic import forms remain explicit errors\n" },
        }) |case| {
            const run_home_tool_dynamic_import = b.addRunArtifact(exe);
            run_home_tool_dynamic_import.setCwd(b.path("packages/runtime/test/tool_modules/dynamic_import"));
            run_home_tool_dynamic_import.addArgs(&.{ "run", case[0] });
            run_home_tool_dynamic_import.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&run_home_tool_dynamic_import.step);
        }
        inline for (.{ "reject-entry.mjs", "pending-entry.mjs" }) |entry| {
            const run_home_tool_dynamic_rejection = b.addRunArtifact(exe);
            run_home_tool_dynamic_rejection.setCwd(b.path("packages/runtime/test/tool_modules/dynamic_import"));
            run_home_tool_dynamic_rejection.addArgs(&.{ "run", entry });
            run_home_tool_dynamic_rejection.expectExitCode(1);
            home_runtime_smoke_step.dependOn(&run_home_tool_dynamic_rejection.step);
        }
        const run_home_tool_imports_smoke = b.addRunArtifact(exe);
        run_home_tool_imports_smoke.setCwd(b.path("packages/runtime/test/tool_modules/package_imports"));
        run_home_tool_imports_smoke.addArgs(&.{ "run", "entry.cjs" });
        home_runtime_smoke_step.dependOn(&run_home_tool_imports_smoke.step);
        const run_home_tool_eval_exit = b.addRunArtifact(exe);
        run_home_tool_eval_exit.addArgs(&.{ "eval", "process.exitCode = 23;" });
        run_home_tool_eval_exit.expectExitCode(23);
        home_runtime_smoke_step.dependOn(&run_home_tool_eval_exit.step);
        inline for (.{
            .{ "Promise.resolve().then(function() { process.exitCode = 19; });", 19 },
            .{ "process.nextTick(function() { process.exitCode = 17; });", 17 },
        }) |case| {
            const run_home_tool_deferred_exit = b.addRunArtifact(exe);
            run_home_tool_deferred_exit.addArgs(&.{ "eval", case[0] });
            run_home_tool_deferred_exit.expectExitCode(case[1]);
            home_runtime_smoke_step.dependOn(&run_home_tool_deferred_exit.step);
        }
        inline for (.{ .{ "23", 23 }, .{ "-1", 255 }, .{ "256", 0 }, .{ "257", 1 } }) |case| {
            const run_home_tool_exit = b.addRunArtifact(exe);
            run_home_tool_exit.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_exit.addArgs(&.{ "run", "natural_exit.cjs", case[0] });
            run_home_tool_exit.expectExitCode(case[1]);
            run_home_tool_exit.expectStdOutEqual("OK home-tool natural exit\n");
            home_runtime_smoke_step.dependOn(&run_home_tool_exit.step);
        }
        inline for (.{
            .{ "error", 1, "exit 1\n" },
            .{ "undefined", 1, "exit 1\n" },
            .{ "monitor", 1, "monitor\nexit 1\n" },
            .{ "handled", 21, "monitor\nhandled\nlater\n" },
            .{ "handler-throw", 7, "" },
            .{ "monitor-throw", 7, "" },
            .{ "override", 23, "exit 1\n" },
            .{ "exit-throw", 1, "exit 1\n" },
            .{ "invalid", 0, "TypeError ERR_INVALID_ARG_TYPE\n" },
        }) |case| {
            const run_home_tool_tick = b.addRunArtifact(exe);
            run_home_tool_tick.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_home_tool_tick.addArgs(&.{ "run", "next_tick_failure.cjs", case[0] });
            run_home_tool_tick.expectExitCode(case[1]);
            run_home_tool_tick.expectStdOutEqual(case[2]);
            home_runtime_smoke_step.dependOn(&run_home_tool_tick.step);
        }
        const run_home_tool_exit_listener = b.addRunArtifact(exe);
        run_home_tool_exit_listener.addArgs(&.{ "eval", "process.exitCode = 5; process.on('exit', function(code) { if (code !== 5) throw new Error('wrong exit event code'); process.exitCode = 7; console.log('OK exit listener'); });" });
        run_home_tool_exit_listener.expectExitCode(7);
        run_home_tool_exit_listener.expectStdOutEqual("OK exit listener\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_exit_listener.step);
        const run_home_tool_exit_throw = b.addRunArtifact(exe);
        run_home_tool_exit_throw.addArgs(&.{ "eval", "process.on('exit', function() { throw new Error('exit listener witness'); });" });
        run_home_tool_exit_throw.expectExitCode(1);
        home_runtime_smoke_step.dependOn(&run_home_tool_exit_throw.step);
        const run_home_tool_process_module = b.addRunArtifact(exe);
        run_home_tool_process_module.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_process_module.addArgs(&.{ "run", "node_process_entry.mjs" });
        run_home_tool_process_module.expectStdOutEqual("OK home-tool process module identity\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_process_module.step);
        const chdir_fixture = b.addSystemCommand(&.{"python3"});
        chdir_fixture.addFileArg(b.path("packages/runtime/test/tool_chdir_fixture.py"));
        chdir_fixture.addArtifactArg(exe);
        chdir_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_process_chdir.mjs"));
        chdir_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_process_chdir_profile.mjs"));
        home_runtime_smoke_step.dependOn(&chdir_fixture.step);
        b.step("home-tool-chdir-smoke", "Verify real process cwd, child inheritance and anchored modules").dependOn(&chdir_fixture.step);
        const os_abi_fixture = b.addSystemCommand(&.{"python3"});
        os_abi_fixture.addFileArg(b.path("packages/runtime/test/tool_os_abi_fixture.py"));
        os_abi_fixture.addArtifactArg(exe);
        os_abi_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_os_abi.mjs"));
        home_runtime_smoke_step.dependOn(&os_abi_fixture.step);
        b.step("home-tool-os-abi-smoke", "Verify real compiled architecture and endianness against the executable header").dependOn(&os_abi_fixture.step);
        const kernel_release_fixture = b.addSystemCommand(&.{"python3"});
        kernel_release_fixture.addFileArg(b.path("packages/runtime/test/tool_os_release_fixture.py"));
        kernel_release_fixture.addArtifactArg(exe);
        kernel_release_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/os_release.cjs"));
        home_runtime_smoke_step.dependOn(&kernel_release_fixture.step);
        b.step("home-tool-kernel-release-smoke", "Verify actual uname release and OS module/primitive identity").dependOn(&kernel_release_fixture.step);
        const user_info_fixture = b.addSystemCommand(&.{"python3"});
        user_info_fixture.addFileArg(b.path("packages/runtime/test/tool_os_user_info_fixture.py"));
        user_info_fixture.addArtifactArg(exe);
        user_info_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/os_user_info.cjs"));
        home_runtime_smoke_step.dependOn(&user_info_fixture.step);
        b.step("home-tool-user-info-smoke", "Verify native effective-account IDs and encoded bytes against Python pwd").dependOn(&user_info_fixture.step);
        const run_home_tool_os = b.addRunArtifact(exe);
        run_home_tool_os.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_os.addArgs(&.{ "run", "node_os_entry.mjs" });
        run_home_tool_os.expectStdOutEqual("OK home-tool POSIX home directory\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_os.step);
        for ([_][2][]const u8{
            .{ "entry.mjs", "OK home-tool inherited tsconfig paths\n" },
            .{ "nested/entry.cjs", "OK home-tool nearest tsconfig paths\n" },
            .{ "baseurl/entry.mjs", "OK home-tool tsconfig baseUrl anchor\n" },
            .{ "arrays/entry.mjs", "OK home-tool inherited tsconfig paths\n" },
        }) |case| {
            const positive = b.addRunArtifact(exe);
            positive.setCwd(b.path("packages/runtime/test/tool_modules/tsconfig_paths"));
            positive.addArgs(&.{ "run", case[0] });
            positive.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&positive.step);
        }
        for ([_][]const u8{ "cycle/entry.cjs", "malformed/entry.cjs", "missing/entry.cjs", "declaration/entry.cjs", "invalid-options/entry.cjs" }) |case| {
            const negative = b.addRunArtifact(exe);
            negative.setCwd(b.path("packages/runtime/test/tool_modules/tsconfig_paths"));
            negative.addArgs(&.{ "run", case });
            negative.expectExitCode(1);
            negative.expectStdOutEqual("");
            home_runtime_smoke_step.dependOn(&negative.step);
        }
        const run_home_tool_events = b.addRunArtifact(exe);
        run_home_tool_events.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_events.addArgs(&.{ "run", "node_events_entry.cjs" });
        run_home_tool_events.expectStdOutEqual(@embedFile("packages/runtime/test/tool_modules/node_events.expected.json"));
        home_runtime_smoke_step.dependOn(&run_home_tool_events.step);
        const run_home_tool_events_esm = b.addRunArtifact(exe);
        run_home_tool_events_esm.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_events_esm.addArgs(&.{ "run", "node_events_esm.mjs" });
        run_home_tool_events_esm.expectStdOutEqual("OK home-tool ESM EventEmitter identity\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_events_esm.step);
        const run_home_tool_tty = b.addRunArtifact(exe);
        run_home_tool_tty.setStdIn(.{ .bytes = "" });
        run_home_tool_tty.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_tty.addArgs(&.{ "run", "node_tty_entry.mjs", "pipe" });
        run_home_tool_tty.expectStdOutEqual("{\"descriptors\":[false,false,false],\"invalid\":[false,false,false,false,false,false,false,false,false,false,false,false,false]}\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_tty.step);
        const run_home_tool_buffer = b.addRunArtifact(exe);
        run_home_tool_buffer.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_buffer.addArgs(&.{ "run", "node_buffer_entry.cjs" });
        run_home_tool_buffer.expectStdOutEqual(@embedFile("packages/runtime/test/tool_modules/node_buffer.expected.json"));
        home_runtime_smoke_step.dependOn(&run_home_tool_buffer.step);
        const run_home_tool_buffer_esm = b.addRunArtifact(exe);
        run_home_tool_buffer_esm.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_buffer_esm.addArgs(&.{ "run", "node_buffer_esm.mjs" });
        run_home_tool_buffer_esm.expectStdOutEqual("OK home-tool ESM Buffer identity\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_buffer_esm.step);
        const buffer_unsafe_fixture = b.addSystemCommand(&.{"python3"});
        buffer_unsafe_fixture.addFileArg(b.path("packages/runtime/test/tool_buffer_unsafe_fixture.py"));
        buffer_unsafe_fixture.addArtifactArg(exe);
        buffer_unsafe_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_buffer_unsafe.mjs"));
        home_runtime_smoke_step.dependOn(&buffer_unsafe_fixture.step);
        b.step("home-tool-buffer-unsafe-smoke", "Verify genuine managed Buffer allocations and physical binary bytes").dependOn(&buffer_unsafe_fixture.step);
        const buffer_writes_fixture = b.addSystemCommand(&.{"python3"});
        buffer_writes_fixture.addFileArg(b.path("packages/runtime/test/tool_buffer_writes_fixture.py"));
        buffer_writes_fixture.addArtifactArg(exe);
        buffer_writes_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_buffer_writes.mjs"));
        home_runtime_smoke_step.dependOn(&buffer_writes_fixture.step);
        b.step("home-tool-buffer-writes-smoke", "Verify real fixed-width integer byte writes and native file encodings").dependOn(&buffer_writes_fixture.step);
        const buffer_copy_fixture = b.addSystemCommand(&.{"python3"});
        buffer_copy_fixture.addFileArg(b.path("packages/runtime/test/tool_buffer_copy_fixture.py"));
        buffer_copy_fixture.addArtifactArg(exe);
        buffer_copy_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_buffer_copy.mjs"));
        home_runtime_smoke_step.dependOn(&buffer_copy_fixture.step);
        b.step("home-tool-buffer-copy-smoke", "Verify real overlapping byte copies and independent physical output").dependOn(&buffer_copy_fixture.step);
        const shared_copy_fixture = b.addSystemCommand(&.{"python3"});
        shared_copy_fixture.addFileArg(b.path("packages/runtime/test/tool_buffer_copy_fixture.py"));
        shared_copy_fixture.addArtifactArg(exe);
        shared_copy_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_buffer_copy.mjs"));
        shared_copy_fixture.addArg("--shared");
        const shared_copy_step = b.step("home-tool-buffer-copy-shared-smoke", "Require actual SharedArrayBuffer alias-copy capability");
        shared_copy_step.dependOn(&shared_copy_fixture.step);
        // The selected zig-js profile supports shared buffers. Requesting this
        // explicit capability on JSC still fails, rather than inventing it.
        if (tool_use_zig_js) home_runtime_smoke_step.dependOn(shared_copy_step);
        const immediate_fixture = b.addSystemCommand(&.{"python3"});
        immediate_fixture.addFileArg(b.path("packages/runtime/test/tool_immediates_fixture.py"));
        immediate_fixture.addArtifactArg(exe);
        immediate_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_immediates.mjs"));
        home_runtime_smoke_step.dependOn(&immediate_fixture.step);
        b.step("home-tool-immediates-smoke", "Verify real owned check-phase batches, refs and failures").dependOn(&immediate_fixture.step);
        const run_home_tool_crypto = b.addRunArtifact(exe);
        run_home_tool_crypto.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_crypto.addArgs(&.{ "run", "node_crypto_entry.cjs" });
        run_home_tool_crypto.expectStdOutEqual(@embedFile("packages/runtime/test/tool_modules/node_crypto.expected.json"));
        home_runtime_smoke_step.dependOn(&run_home_tool_crypto.step);
        const run_home_tool_crypto_esm = b.addRunArtifact(exe);
        run_home_tool_crypto_esm.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_crypto_esm.addArgs(&.{ "run", "node_crypto_esm.mjs" });
        run_home_tool_crypto_esm.expectStdOutEqual("OK home-tool ESM OS entropy\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_crypto_esm.step);
        const run_home_tool_readline = b.addRunArtifact(exe);
        run_home_tool_readline.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_readline.addArgs(&.{ "run", "node_readline_entry.cjs" });
        run_home_tool_readline.expectStdOutEqual(@embedFile("packages/runtime/test/tool_modules/node_readline.expected.json"));
        home_runtime_smoke_step.dependOn(&run_home_tool_readline.step);
        const run_home_tool_readline_esm = b.addRunArtifact(exe);
        run_home_tool_readline_esm.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_readline_esm.addArgs(&.{ "run", "node_readline_esm.mjs" });
        run_home_tool_readline_esm.expectStdOutEqual("\x1b[1G\x1b[1D\x1b[2B\x1b[2K\x1b[0J");
        home_runtime_smoke_step.dependOn(&run_home_tool_readline_esm.step);
        const run_home_tool_util = b.addRunArtifact(exe);
        run_home_tool_util.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_util.addArgs(&.{ "run", "node_util_entry.cjs" });
        run_home_tool_util.expectStdOutEqual(@embedFile("packages/runtime/test/tool_modules/node_util.expected.json"));
        home_runtime_smoke_step.dependOn(&run_home_tool_util.step);
        const run_home_tool_util_esm = b.addRunArtifact(exe);
        run_home_tool_util_esm.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_util_esm.addArgs(&.{ "run", "node_util_esm.mjs" });
        run_home_tool_util_esm.expectStdOutEqual("OK home-tool ESM VT controls\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_util_esm.step);
        const util_inherits_fixture = b.addSystemCommand(&.{"python3"});
        util_inherits_fixture.addFileArg(b.path("packages/runtime/test/tool_util_inherits_fixture.py"));
        util_inherits_fixture.addArtifactArg(exe);
        util_inherits_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_util_inherits.mjs"));
        home_runtime_smoke_step.dependOn(&util_inherits_fixture.step);
        b.step("home-tool-util-inherits-smoke", "Verify genuine legacy prototype inheritance and descriptor ordering").dependOn(&util_inherits_fixture.step);
        const parse_args_fixture = b.addSystemCommand(&.{"python3"});
        parse_args_fixture.addFileArg(b.path("packages/runtime/test/tool_parse_args_fixture.py"));
        parse_args_fixture.addArtifactArg(exe);
        parse_args_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/util_parse_args.cjs"));
        home_runtime_smoke_step.dependOn(&parse_args_fixture.step);
        b.step("home-tool-parse-args-smoke", "Verify real Node-oracle argv parsing, tokens, validation and module identity").dependOn(&parse_args_fixture.step);
        const run_home_tool_fs = b.addRunArtifact(exe);
        run_home_tool_fs.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_fs.addArgs(&.{ "run", "node_fs_entry.cjs" });
        run_home_tool_fs.expectStdOutEqual("OK home-tool node:fs UTF-8 reads\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_fs.step);
        const run_home_tool_fs_promises = b.addRunArtifact(exe);
        run_home_tool_fs_promises.addArgs(&.{ "run", "packages/runtime/test/tool_modules/node_fs_promises_entry.mjs" });
        run_home_tool_fs_promises.expectStdOutEqual("OK home-tool native filesystem promises\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_fs_promises.step);
        const run_home_tool_rename = b.addRunArtifact(exe);
        run_home_tool_rename.addArgs(&.{ "run", "packages/runtime/test/tool_modules/node_fs_rename.mjs" });
        run_home_tool_rename.expectStdOutEqual("OK native promised file and directory renames\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_rename.step);
        b.step("home-tool-rename-smoke", "Verify actual file and directory moves and failures").dependOn(&run_home_tool_rename.step);
        const run_fs_write_file = b.addRunArtifact(exe);
        run_fs_write_file.addArgs(&.{ "run", "packages/runtime/test/tool_modules/fs_write_file.mjs" });
        run_fs_write_file.expectStdOutEqual("OK actual file writes, UTF-8, 11 typed ranges, DataView, truncation and rejections\n");
        home_runtime_smoke_step.dependOn(&run_fs_write_file.step);
        const run_fs_write_file_limits = b.addRunArtifact(exe);
        run_fs_write_file_limits.addArgs(&.{ "run", "packages/runtime/test/tool_modules/fs_write_file_limits.mjs" });
        run_fs_write_file_limits.expectStdOutEqual("OK unsupported file-write options are refused before writing\n");
        home_runtime_smoke_step.dependOn(&run_fs_write_file_limits.step);
        const run_home_tool_create_require = b.addRunArtifact(exe);
        run_home_tool_create_require.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_create_require.addArgs(&.{ "run", "node_module_entry.cjs" });
        run_home_tool_create_require.expectStdOutEqual("OK home-tool anchored createRequire\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_create_require.step);
        const run_home_tool_module_constructor = b.addRunArtifact(exe);
        run_home_tool_module_constructor.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_module_constructor.addArgs(&.{ "run", "node_module_constructor.mjs" });
        // Print the actual inventory instead of capturing a synthetic result.
        home_runtime_smoke_step.dependOn(&run_home_tool_module_constructor.step);
        const run_home_tool_dotted_filenames = b.addRunArtifact(exe);
        run_home_tool_dotted_filenames.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_dotted_filenames.addArgs(&.{ "run", "cjs_dotted_filenames.mjs" });
        home_runtime_smoke_step.dependOn(&run_home_tool_dotted_filenames.step);
        const run_home_tool_dot_directories = b.addRunArtifact(exe);
        run_home_tool_dot_directories.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_dot_directories.addArgs(&.{ "run", "cjs_dot_directories/bin/check.cjs" });
        run_home_tool_dot_directories.expectStdOutEqual("OK CommonJS dot directories, main, index, resolve, cache and createRequire\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_dot_directories.step);
        const run_home_tool_assertions = b.addRunArtifact(exe);
        run_home_tool_assertions.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_assertions.addArgs(&.{ "run", "assert_core.mjs" });
        run_home_tool_assertions.expectStdOutEqual("OK core assertions 678 actual truthiness, SameValue, negative, error and argument checks\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_assertions.step);
        const strict_assert_fixture = b.addSystemCommand(&.{"python3"});
        strict_assert_fixture.addFileArg(b.path("packages/runtime/test/tool_assert_strict_fixture.py"));
        strict_assert_fixture.addArtifactArg(exe);
        strict_assert_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/assert_strict.mjs"));
        home_runtime_smoke_step.dependOn(&strict_assert_fixture.step);
        b.step("home-tool-assert-strict-smoke", "Verify real strict callable namespaces and negative assertions").dependOn(&strict_assert_fixture.step);
        const v8_fixture = b.addSystemCommand(&.{"python3"});
        v8_fixture.addFileArg(b.path("packages/runtime/test/tool_v8_fixture.py"));
        v8_fixture.addArtifactArg(exe);
        v8_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        v8_fixture.addArg(if (std.mem.eql(u8, tool_js_engine, "zig-js")) "zig-js" else "jsc");
        home_runtime_smoke_step.dependOn(&v8_fixture.step);
        b.step("home-tool-v8-smoke", "Verify real binary serialization and explicit provider limits").dependOn(&v8_fixture.step);
        const base64_fixture = b.addSystemCommand(&.{"python3"});
        base64_fixture.addFileArg(b.path("packages/runtime/test/tool_buffer_base64_fixture.py"));
        base64_fixture.addArtifactArg(exe);
        base64_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_buffer_base64.mjs"));
        home_runtime_smoke_step.dependOn(&base64_fixture.step);
        b.step("home-tool-buffer-base64-smoke", "Verify actual base64 bytes and Node decoding oracles").dependOn(&base64_fixture.step);
        const exec_diagnostics_fixture = b.addSystemCommand(&.{"python3"});
        exec_diagnostics_fixture.addFileArg(b.path("packages/runtime/test/tool_exec_diagnostics_fixture.py"));
        exec_diagnostics_fixture.addArtifactArg(exe);
        exec_diagnostics_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/exec_diagnostics.cjs"));
        home_runtime_smoke_step.dependOn(&exec_diagnostics_fixture.step);
        b.step("home-tool-exec-diagnostics-smoke", "Verify real captured command failures retain Node diagnostics and raw data").dependOn(&exec_diagnostics_fixture.step);
        const console_assert_fixture = b.addSystemCommand(&.{"python3"});
        console_assert_fixture.addFileArg(b.path("packages/runtime/test/tool_console_assert_fixture.py"));
        console_assert_fixture.addArtifactArg(exe);
        console_assert_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/console_assert.cjs"));
        console_assert_fixture.addArg("--home-profile");
        home_runtime_smoke_step.dependOn(&console_assert_fixture.step);
        b.step("home-tool-console-assert-smoke", "Verify real console assertion stderr bytes and conditional dispatch against Node").dependOn(&console_assert_fixture.step);
        const native_constants_fixture = b.addSystemCommand(&.{"python3"});
        native_constants_fixture.addFileArg(b.path("packages/runtime/test/tool_native_constants_fixture.py"));
        native_constants_fixture.addArtifactArg(exe);
        native_constants_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/native_constants.mjs"));
        native_constants_fixture.addArg("--home-profile");
        home_runtime_smoke_step.dependOn(&native_constants_fixture.step);
        b.step("home-tool-native-constants-smoke", "Verify target errno and filesystem constants against physical OS operations").dependOn(&native_constants_fixture.step);
        const fs_mutations_fixture = b.addSystemCommand(&.{"python3"});
        fs_mutations_fixture.addFileArg(b.path("packages/runtime/test/tool_fs_mutations_fixture.py"));
        fs_mutations_fixture.addArtifactArg(exe);
        fs_mutations_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/fs_callback_mutations.mjs"));
        fs_mutations_fixture.addArg("--home-profile");
        home_runtime_smoke_step.dependOn(&fs_mutations_fixture.step);
        b.step("home-tool-fs-mutations-smoke", "Verify callback filesystem bytes, inode identity, errors and task liveness").dependOn(&fs_mutations_fixture.step);
        const tty_stream_fixture = b.addSystemCommand(&.{"python3"});
        tty_stream_fixture.addFileArg(b.path("packages/runtime/test/tool_tty_stream_fixture.py"));
        tty_stream_fixture.addArtifactArg(exe);
        tty_stream_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_tty_stream.mjs"));
        tty_stream_fixture.addArg("--home-profile");
        home_runtime_smoke_step.dependOn(&tty_stream_fixture.step);
        b.step("home-tool-tty-stream-smoke", "Verify native PTY output, window sizes and terminal color oracles").dependOn(&tty_stream_fixture.step);
        const string_decoder_fixture = b.addSystemCommand(&.{"python3"});
        string_decoder_fixture.addFileArg(b.path("packages/runtime/test/tool_string_decoder_fixture.py"));
        string_decoder_fixture.addArtifactArg(exe);
        string_decoder_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/node_string_decoder.mjs"));
        home_runtime_smoke_step.dependOn(&string_decoder_fixture.step);
        b.step("home-tool-string-decoder-smoke", "Verify incremental byte decoding against Node and physical UTF-8 oracles").dependOn(&string_decoder_fixture.step);
        const callback_reads_fixture = b.addSystemCommand(&.{"python3"});
        callback_reads_fixture.addFileArg(b.path("packages/runtime/test/tool_fs_callback_reads_fixture.py"));
        callback_reads_fixture.addArtifactArg(exe);
        callback_reads_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&callback_reads_fixture.step);
        b.step("home-tool-fs-callback-reads-smoke", "Verify native callback reads, physical bytes and fatal policy").dependOn(&callback_reads_fixture.step);
        const win32_path_fixture = b.addSystemCommand(&.{"python3"});
        win32_path_fixture.addFileArg(b.path("packages/runtime/test/tool_win32_path_fixture.py"));
        win32_path_fixture.addArtifactArg(exe);
        win32_path_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&win32_path_fixture.step);
        b.step("home-tool-path-win32-smoke", "Verify lexical Windows normalization against the pinned Node oracle").dependOn(&win32_path_fixture.step);
        const function_mocks_fixture = b.addSystemCommand(&.{"python3"});
        function_mocks_fixture.addFileArg(b.path("packages/runtime/test/tool_function_mocks_fixture.py"));
        function_mocks_fixture.addArtifactArg(exe);
        function_mocks_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&function_mocks_fixture.step);
        b.step("home-tool-function-mocks-smoke", "Verify real function call traces and method spy restoration").dependOn(&function_mocks_fixture.step);
        const arrow_heads_fixture = b.addRunArtifact(exe);
        arrow_heads_fixture.addArg("run");
        arrow_heads_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/arrow_object_heads.mts"));
        arrow_heads_fixture.expectStdOutEqual("ARROW OBJECT HEAD 20 CHECKS OK\nTYPED ARROW OBJECT HEAD 4 CHECKS OK\n");
        home_runtime_smoke_step.dependOn(&arrow_heads_fixture.step);
        b.step("home-tool-arrow-head-smoke", "Execute object-leading arrow bodies after JS and TypeScript emission").dependOn(&arrow_heads_fixture.step);
        const conditional_arms_fixture = b.addRunArtifact(exe);
        conditional_arms_fixture.addArg("run");
        conditional_arms_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/conditional_arms.mts"));
        conditional_arms_fixture.expectStdOutEqual("CONDITIONAL ARM 18 CHECKS OK\nTYPED CONDITIONAL ARROW 4 CHECKS OK\n");
        home_runtime_smoke_step.dependOn(&conditional_arms_fixture.step);
        b.step("home-tool-conditional-arms-smoke", "Execute ternary expressions and typed arrows without borrowing later blocks").dependOn(&conditional_arms_fixture.step);
        const compact_types_fixture = b.addRunArtifact(exe);
        compact_types_fixture.addArg("run");
        compact_types_fixture.addFileArg(b.path("packages/runtime/test/tool_modules/compact_type_closers.mts"));
        compact_types_fixture.expectStdOutEqual("COMPACT TYPE CLOSER 12 CHECKS OK\n");
        home_runtime_smoke_step.dependOn(&compact_types_fixture.step);
        b.step("home-tool-compact-types-smoke", "Execute compact generic return arrows and preserve assignments and shifts").dependOn(&compact_types_fixture.step);
        const vm_step = b.step("home-tool-vm-smoke", "Verify actual global Scripts and explicit VM capability refusals");
        inline for (.{ .{ "vm_script.mjs", "VM SCRIPT 20 CHECKS OK\n" }, .{ "vm_refusals.mjs", "VM REFUSAL 12 CHECKS OK\n" } }) |fixture| {
            const run_vm = b.addRunArtifact(exe);
            run_vm.addArg("run");
            run_vm.addFileArg(b.path("packages/runtime/test/tool_modules/" ++ fixture[0]));
            run_vm.expectStdOutEqual(fixture[1]);
            home_runtime_smoke_step.dependOn(&run_vm.step);
            vm_step.dependOn(&run_vm.step);
        }
        const net_fixture = b.addSystemCommand(&.{"python3"});
        net_fixture.addFileArg(b.path("packages/runtime/test/tool_net_fixture.py"));
        net_fixture.addArtifactArg(exe);
        net_fixture.addDirectoryArg(b.path("packages/runtime/test/tool_modules"));
        home_runtime_smoke_step.dependOn(&net_fixture.step);
        b.step("home-tool-net-addresses-smoke", "Verify numeric IP and BlockList operations against independent address oracles").dependOn(&net_fixture.step);
        const run_home_tool_assertion_failure = b.addRunArtifact(exe);
        run_home_tool_assertion_failure.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_assertion_failure.addArgs(&.{ "run", "assert_failure.cjs" });
        run_home_tool_assertion_failure.expectExitCode(1);
        home_runtime_smoke_step.dependOn(&run_home_tool_assertion_failure.step);
        const run_home_tool_tmpdir = b.addRunArtifact(exe);
        run_home_tool_tmpdir.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_tmpdir.addArgs(&.{ "run", "os_tmpdir.mjs" });
        run_home_tool_tmpdir.expectStdOutEqual("OK POSIX os.tmpdir 14 environment, precedence, lexical and repeated-call cases\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_tmpdir.step);
        const run_home_tool_constants = b.addRunArtifact(exe);
        run_home_tool_constants.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_constants.addArgs(&.{ "run", "fs_constants.mjs" });
        run_home_tool_constants.expectStdOutEqual("OK native POSIX filesystem constants, aliases, descriptors, platform flags and actual metadata\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_constants.step);
        const run_home_tool_global_alias = b.addRunArtifact(exe);
        run_home_tool_global_alias.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_global_alias.addArgs(&.{ "run", "node_global.cjs" });
        run_home_tool_global_alias.expectStdOutEqual("OK actual Node global alias, descriptor, shared mutations, eval and deletion\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_global_alias.step);
        const run_home_tool_path_url = b.addRunArtifact(exe);
        run_home_tool_path_url.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_path_url.addArgs(&.{ "run", "node_path_url_entry.cjs" });
        run_home_tool_path_url.expectStdOutEqual("OK home-tool POSIX path and file URL operations\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_path_url.step);
        const file_url_step = b.step("home-tool-file-url-smoke", "Verify actual provider-backed POSIX file URLs and explicit unsupported options");
        const run_file_url_fs = b.addRunArtifact(exe);
        run_file_url_fs.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_file_url_fs.addArgs(&.{ "run", "node_file_url_fs.mjs" });
        // The script checks its inventory and throws on any failed operation.
        // Inherit stdout so CI retains the actual executed check count.
        file_url_step.dependOn(&run_file_url_fs.step);
        const run_module_url = b.addRunArtifact(exe);
        run_module_url.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_module_url.addArgs(&.{ "run", "node_module_url.mjs" });
        file_url_step.dependOn(&run_module_url.step);
        inline for (.{
            .{ "node_path_to_url.mjs", "OK Home provider-backed POSIX file URLs: 282 paths, 9 invalid paths, 6 relative paths, 3 runtime surrogate controls and retained constructor\n" },
            .{ "node_path_to_url_profile.mjs", "OK Home file URL options remain explicitly unsupported\n" },
        }) |case| {
            const run_file_url = b.addRunArtifact(exe);
            run_file_url.setCwd(b.path("packages/runtime/test/tool_modules"));
            run_file_url.addArgs(&.{ "run", case[0] });
            run_file_url.expectStdOutEqual(case[1]);
            file_url_step.dependOn(&run_file_url.step);
        }

        const run_home_tool_path_parse = b.addRunArtifact(exe);
        run_home_tool_path_parse.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_path_parse.addArgs(&.{ "run", "path_parse.mjs" });
        run_home_tool_path_parse.expectStdOutEqual("OK POSIX path.parse lexical roots, directories, extensions, unicode and validation\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_path_parse.step);
        const run_home_tool_path_relative = b.addRunArtifact(exe);
        run_home_tool_path_relative.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_path_relative.addArgs(&.{ "run", "path_relative.mjs" });
        run_home_tool_path_relative.expectStdOutEqual("OK POSIX path.relative, segment boundaries, cwd, roots, unicode and validation\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_path_relative.step);
        const run_home_tool_child = b.addRunArtifact(exe);
        run_home_tool_child.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_child.addArgs(&.{ "run", "node_child_entry.cjs" });
        run_home_tool_child.expectStdOutEqual("real inherited child output\nOK home-tool inherited child execution\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_child.step);
        const run_home_tool_yaml = b.addRunArtifact(exe);
        run_home_tool_yaml.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_yaml.addArgs(&.{ "run", "yaml_entry.cjs" });
        run_home_tool_yaml.expectStdOutEqual("OK home-tool native YAML parsing\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_yaml.step);
        const run_home_tool_async = b.addRunArtifact(exe);
        run_home_tool_async.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_async.addArgs(&.{ "run", "async/order.mjs" });
        run_home_tool_async.expectStdOutEqual("OK home-tool async module evaluation\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_async.step);
        for ([_][2][]const u8{
            .{ "siblings.mjs", "OK home-tool independent async siblings\n" },
            .{ "for-await.mjs", "OK home-tool top-level for await\n" },
            .{ "await-precedence.mjs", "OK home-tool await result precedence\n" },
        }) |case| {
            const positive = b.addRunArtifact(exe);
            positive.setCwd(b.path("packages/runtime/test/tool_modules/async"));
            positive.addArgs(&.{ "run", case[0] });
            positive.expectStdOutEqual(case[1]);
            home_runtime_smoke_step.dependOn(&positive.step);
        }
        const run_home_tool_sync_async = b.addRunArtifact(exe);
        run_home_tool_sync_async.setCwd(b.path("packages/runtime/test/tool_modules"));
        run_home_tool_sync_async.addArgs(&.{ "run", "async/sync-require.cjs" });
        run_home_tool_sync_async.expectStdOutEqual("OK home-tool rejects synchronous async graph\n");
        home_runtime_smoke_step.dependOn(&run_home_tool_sync_async.step);
        for ([_][]const u8{ "rejected.mjs", "undefined.mjs", "pending.mjs", "dependency-rejected.mjs", "cycle-a.mjs", "cjs-await.cjs" }) |case| {
            const negative = b.addRunArtifact(exe);
            negative.setCwd(b.path("packages/runtime/test/tool_modules/async"));
            negative.addArgs(&.{ "run", case });
            negative.expectExitCode(1);
            negative.expectStdOutEqual("");
            home_runtime_smoke_step.dependOn(&negative.step);
        }
    } else {
        const unsupported = b.addFail("home JS/TS runtime requires zig-js on this platform; pass -Dtool-js-engine=zig-js -Dzig-js-root=/path/to/zig-js");
        b.step("home-runtime-smoke", "Run Home's unified JS/TS runtime smoke test suite").dependOn(&unsupported.step);
    }

    // TS-parity Phase 4 — tsc-compatible diagnostic formatter.
    const ts_diagnostics_pkg = createPackage(b, "packages/ts_diagnostics/src/ts_diagnostics.zig", target, optimize, zig_test_framework);

    // TS-parity Phase 4.5 — multi-file program graph.
    const ts_program_pkg = createPackage(b, "packages/ts_program/src/ts_program.zig", target, optimize, zig_test_framework);
    ts_program_pkg.addImport("hir", hir_pkg);
    ts_program_pkg.addImport("ts_driver", ts_driver_pkg);
    ts_program_pkg.addImport("ts_parser", ts_parser_pkg);
    ts_program_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_program_pkg.addImport("ts_resolver", ts_resolver_pkg);
    ts_program_pkg.addImport("tsconfig", tsconfig_pkg);
    ts_program_pkg.addImport("d_hm", d_hm_pkg);
    // Cross-module declaration-emit privacy (`cannot be named`) needs to
    // walk a resolved module's bound namespace member scopes.
    ts_program_pkg.addImport("binder", binder_pkg);

    // TS-parity §5.A.1 — Salsa-style incremental wrapper around
    // ts_program. Demonstrates per-file content-hash caching so
    // repeated `query()` calls skip unchanged files.
    const ts_query_pkg = createPackage(b, "packages/ts_query/src/ts_query.zig", target, optimize, zig_test_framework);
    ts_query_pkg.addImport("ts_program", ts_program_pkg);
    ts_query_pkg.addImport("ts_driver", ts_driver_pkg);
    ts_query_pkg.addImport("ts_resolver", ts_resolver_pkg);

    // TS-parity Phase 4.5 — `home tsc` CLI.
    const ts_cli_pkg = createPackage(b, "packages/ts_cli/src/ts_cli.zig", target, optimize, zig_test_framework);
    ts_cli_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);
    ts_cli_pkg.addImport("ts_driver", ts_driver_pkg);
    ts_cli_pkg.addImport("ts_program", ts_program_pkg);
    ts_cli_pkg.addImport("ts_resolver", ts_resolver_pkg);
    ts_cli_pkg.addImport("tsconfig", tsconfig_pkg);

    // TS-parity Phase 6 — conformance harness.
    const ts_conformance_pkg = createPackage(b, "packages/ts_conformance/src/ts_conformance.zig", target, optimize, zig_test_framework);
    ts_conformance_pkg.link_libc = true;
    ts_conformance_pkg.addImport("hir", hir_pkg);
    ts_conformance_pkg.addImport("ts_driver", ts_driver_pkg);
    ts_conformance_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);
    // Multi-file fixtures route through the program graph + resolver
    // so module lookups flow through the same `ts_resolver` path a
    // real `home tsc` invocation would take. Single-file fixtures
    // fall through to the legacy `ts_driver.compileSource` route.
    ts_conformance_pkg.addImport("ts_program", ts_program_pkg);
    ts_conformance_pkg.addImport("ts_resolver", ts_resolver_pkg);
    ts_conformance_pkg.addImport("ts_checker", ts_checker_pkg);
    ts_conformance_pkg.addImport("tsconfig", tsconfig_pkg);

    // TS-parity Phase 5 §5.7 — watch mode foundation.
    const ts_watch_pkg = createPackage(b, "packages/ts_watch/src/ts_watch.zig", target, optimize, zig_test_framework);

    // TS-parity Phase 8 — LSP foundation.
    const ts_lsp_pkg = createPackage(b, "packages/ts_lsp/src/ts_lsp.zig", target, optimize, zig_test_framework);
    ts_lsp_pkg.addImport("hir", hir_pkg);
    ts_lsp_pkg.addImport("ts_program", ts_program_pkg);
    ts_lsp_pkg.addImport("ts_driver", ts_driver_pkg);
    ts_lsp_pkg.addImport("tsconfig", tsconfig_pkg);
    ts_lsp_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);
    ts_lsp_pkg.addImport("ts_resolver", ts_resolver_pkg);
    ts_lsp_pkg.addImport("ts_checker", ts_checker_pkg);
    ts_lsp_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_lsp_pkg.addImport("string_interner", string_interner_pkg);

    // TS-parity Phase 5 §11.6 — persistent compilation cache.
    const ts_cache_pkg = createPackage(b, "packages/ts_cache/src/ts_cache.zig", target, optimize, zig_test_framework);
    ts_cache_pkg.link_libc = true;
    // ts_driver consumes ts_cache for the emitWithCache fast path.
    ts_driver_pkg.addImport("ts_cache", ts_cache_pkg);
    // ts_program uses ts_cache for the multi-file emitAllToCache path.
    ts_program_pkg.addImport("ts_cache", ts_cache_pkg);

    // TS-parity Phase 8 — LSP wire-protocol JSON-RPC server.
    const ts_lsp_server_pkg = createPackage(b, "packages/ts_lsp_server/src/ts_lsp_server.zig", target, optimize, zig_test_framework);
    ts_lsp_server_pkg.addImport("ts_lsp", ts_lsp_pkg);
    ts_lsp_server_pkg.addImport("ts_program", ts_program_pkg);
    ts_lsp_server_pkg.addImport("ts_resolver", ts_resolver_pkg);
    ts_lsp_server_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);

    // TS-parity Phase 4.5 — bundler skeleton.
    const bundler_pkg = createPackage(b, "packages/bundler/src/bundler.zig", target, optimize, zig_test_framework);
    bundler_pkg.addImport("ts_program", ts_program_pkg);
    bundler_pkg.addImport("ts_resolver", ts_resolver_pkg);
    bundler_pkg.addImport("ts_driver", ts_driver_pkg);

    // Vendored Bun bundler sources under `bundler/src/` import
    // `@import("bun")` — wire that to the top-level `compat` shim
    // so the Tier 0 files (IndexStringMap.zig, PathToSourceIndexMap.zig)
    // compile. The `compat_tests.zig` test root sits at
    // `bundler/src/` so its relative `@import("bun/X.zig")` calls
    // pull in the vendored files; both the root and the recursed files
    // share the same import map, so `bun` resolves uniformly.
    const bundler_compat_pkg = createPackage(b, "packages/bundler/src/compat_tests.zig", target, optimize, zig_test_framework);
    bundler_compat_pkg.addImport("bun", compat_pkg);

    // TS-parity Phase 4.5+ — `home_test` (Bun's `bun:test` Zig source).
    // Vendored copy of upstream `bun/src/runtime/test_runner/*.zig`
    // (93 files) plus `bun/src/runtime/cli/test_command.zig` and the
    // `jest.classes.ts` bridge. MIT — see
    // packages/home_test/src/LICENSE.bun.md. Bun is shifting its core
    // to Rust; we own the Zig fork from here.
    //
    // For now we expose only the public facade
    // (packages/home_test/src/home_test.zig) as a buildable test
    // artifact; the vendored Bun runtime port lives at
    // packages/runtime/ where Chris's third-wave port batches land.
    const home_test_pkg = createPackage(b, "packages/home_test/src/home_test.zig", target, optimize, zig_test_framework);
    home_test_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier0_pkg = createPackage(b, "packages/home_test/src/bun_tier0_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier0_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier1_pkg = createPackage(b, "packages/home_test/src/bun_tier1_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier1_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_order_pkg = createPackage(b, "packages/home_test/src/bun_tier2_order_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_order_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_collection_pkg = createPackage(b, "packages/home_test/src/bun_tier2_collection_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_collection_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_done_callback_pkg = createPackage(b, "packages/home_test/src/bun_tier2_done_callback_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_done_callback_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_debug_pkg = createPackage(b, "packages/home_test/src/bun_tier2_debug_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_debug_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_diff_format_pkg = createPackage(b, "packages/home_test/src/bun_tier2_diff_format_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_diff_format_pkg.addImport("bun", compat_pkg);
    const home_test_bun_tier2_execution_pkg = createPackage(b, "packages/home_test/src/bun_tier2_execution_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_execution_pkg.addImport("bun", compat_pkg);
    // The diff printer they share reads the clock through libc.
    for ([_]*std.Build.Module{
        home_test_pkg,
        home_test_bun_tier0_pkg,
        home_test_bun_tier1_pkg,
        home_test_bun_tier2_order_pkg,
        home_test_bun_tier2_collection_pkg,
        home_test_bun_tier2_done_callback_pkg,
        home_test_bun_tier2_debug_pkg,
        home_test_bun_tier2_diff_format_pkg,
        home_test_bun_tier2_execution_pkg,
    }) |module| module.link_libc = true;
    const home_test_bun_expect_matcher_scaffold_pkg = createPackage(b, "packages/home_test/src/bun/expect_matcher_scaffold.zig", target, optimize, zig_test_framework);
    const home_test_bun_tier2_expect_matchers_pkg = createPackage(b, "packages/home_test/src/bun_tier2_expect_matchers_tests.zig", target, optimize, zig_test_framework);
    home_test_bun_tier2_expect_matchers_pkg.addImport("bun", home_test_bun_expect_matcher_scaffold_pkg);

    // ====================================================================
    // TypeScript compiler. Users run it as `home tsc` (or through a
    // `tsc` / `home-tsc` symlink to `home`); the `tsc_main` module is
    // imported into the `home` executable below. The standalone
    // `home-tsc` executable is not installed by default: it exists only
    // for the frontend benchmark harness (`zig build home-tsc`).
    // ====================================================================
    const tsc_main_imports = [_]struct { []const u8, *std.Build.Module }{
        .{ "ts_cli", ts_cli_pkg },
        .{ "ts_program", ts_program_pkg },
        .{ "ts_resolver", ts_resolver_pkg },
        .{ "ts_driver", ts_driver_pkg },
        .{ "ts_diagnostics", ts_diagnostics_pkg },
        .{ "ts_emit", ts_emit_pkg },
        .{ "tsconfig", tsconfig_pkg },
        .{ "ts_watch", ts_watch_pkg },
        .{ "d_hm", d_hm_pkg },
        // `home lsp` serves TypeScript through tsc_main.LspProject.
        .{ "ts_lsp", ts_lsp_pkg },
        .{ "ts_lsp_server", ts_lsp_server_pkg },
    };
    const tsc_main_pkg = b.createModule(.{
        .root_source_file = b.path("packages/ts_cli/src/tsc_main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_home_tsc,
        .error_tracing = if (strip_home_tsc) false else null,
    });
    if (strip_home_tsc) {
        // Propagate strip and disable per-module error tracing across the
        // heavy TypeScript frontend modules so Zig does not emit DWARF debug
        // info and error-return-trace metadata for 300K+ lines of ts_checker
        // when `-Dstrip=true` / `-Dhome-tsc-strip=true` is requested (#855).
        for ([_]*std.Build.Module{
            ts_checker_pkg,
            ts_emit_pkg,
            ts_driver_pkg,
            ts_program_pkg,
            ts_cli_pkg,
            ts_lsp_pkg,
            ts_lsp_server_pkg,
        }) |mod| {
            mod.strip = true;
            mod.error_tracing = false;
        }
    }
    for (tsc_main_imports) |imp| tsc_main_pkg.addImport(imp[0], imp[1]);

    const home_tsc_exe = b.addExecutable(.{
        .name = "home-tsc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/ts_cli/src/tsc_main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip_home_tsc,
            .error_tracing = if (strip_home_tsc) false else null,
        }),
    });
    // Deep recursive generic libraries (e.g. Zod 4.x) exceed macOS's 8 MiB
    // default main-thread stack in recursive relation/substitution paths (#921).
    home_tsc_exe.stack_size = 32 * 1024 * 1024;
    for (tsc_main_imports) |imp| home_tsc_exe.root_module.addImport(imp[0], imp[1]);
    // Dedicated step so the TS compiler can be built in isolation,
    // independent of the runtime exes (`home`/`database`/…) which may be
    // mid-migration on a given Zig toolchain: `zig build home-tsc`.
    const home_tsc_step = b.step("home-tsc", "Build the standalone home-tsc benchmark binary (users run `home tsc`)");
    home_tsc_step.dependOn(&b.addInstallArtifact(home_tsc_exe, .{}).step);

    const volatile_pkg = createPackage(b, "packages/volatile/src/volatile.zig", target, optimize, zig_test_framework);
    const pantry_pkg = createPackage(b, "packages/pantry/src/pantry.zig", target, optimize, zig_test_framework);
    const collections_pkg = createPackage(b, "packages/collections/src/collection.zig", target, optimize, zig_test_framework);
    const io_collections_pkg = createPackage(b, "packages/collections/src/lib.zig", target, optimize, zig_test_framework);
    const io_pkg = createPackage(b, "packages/io/src/lib.zig", target, optimize, zig_test_framework);
    io_pkg.addImport("collections", io_collections_pkg);
    const test_file_discovery_pkg = createPackage(b, "packages/testing/src/test_file_discovery.zig", target, optimize, zig_test_framework);
    const test_discovery_pkg = createPackage(b, "packages/testing/src/test_discovery.zig", target, optimize, zig_test_framework);
    test_discovery_pkg.addImport("ast", ast_pkg);
    const assertions_pkg = createPackage(b, "packages/testing/src/assertions.zig", target, optimize, zig_test_framework);
    const testing_framework_pkg = createPackage(b, "packages/testing/src/framework.zig", target, optimize, zig_test_framework);
    const modern_test_pkg = createPackage(b, "packages/testing/src/modern_test.zig", target, optimize, zig_test_framework);
    const vitest_pkg = createPackage(b, "packages/testing/src/vitest.zig", target, optimize, zig_test_framework);
    const cached_test_runner_pkg = createPackage(b, "packages/testing/src/runner.zig", target, optimize, zig_test_framework);
    cached_test_runner_pkg.link_libc = true; // kill
    const test_runner_pkg = createPackage(b, "packages/testing/src/test_runner.zig", target, optimize, zig_test_framework);
    test_runner_pkg.addImport("ast", ast_pkg);
    test_runner_pkg.addImport("interpreter", interpreter_pkg);
    const test_executor_pkg = createPackage(b, "packages/testing/src/test_executor.zig", target, optimize, zig_test_framework);
    test_executor_pkg.addImport("ast", ast_pkg);
    test_executor_pkg.addImport("interpreter", interpreter_pkg);
    test_executor_pkg.addImport("test_discovery", test_discovery_pkg);
    const testing_cli_pkg = createPackage(b, "packages/testing/src/cli.zig", target, optimize, zig_test_framework);
    testing_cli_pkg.addImport("cached_test_runner", cached_test_runner_pkg);
    testing_cli_pkg.addImport("test_file_discovery", test_file_discovery_pkg);
    testing_cli_pkg.addImport("test_discovery", test_discovery_pkg);
    testing_cli_pkg.addImport("test_executor", test_executor_pkg);
    testing_cli_pkg.addImport("ast", ast_pkg);
    testing_cli_pkg.addImport("lexer", lexer_pkg);
    testing_cli_pkg.addImport("parser", parser_pkg);
    const home_test_exe = b.addExecutable(.{
        .name = "home-test",
        .root_module = testing_cli_pkg,
    });
    const home_test_cli_step = b.step("home-test", "Build and install Home's test runner");
    home_test_cli_step.dependOn(&b.addInstallArtifact(home_test_exe, .{}).step);
    const fuzz_pkg = createPackage(b, "packages/fuzz/src/fuzz.zig", target, optimize, zig_test_framework);
    const json_pkg = createPackage(b, "packages/json/src/json.zig", target, optimize, zig_test_framework);
    const toml_pkg = createPackage(b, "packages/toml/src/toml.zig", target, optimize, zig_test_framework);
    const file_pkg = createPackage(b, "packages/file/src/file.zig", target, optimize, zig_test_framework);
    file_pkg.link_libc = true; // fcntl
    const modules_pkg = createPackage(b, "packages/modules/src/module_system.zig", target, optimize, zig_test_framework);
    modules_pkg.addImport("ast", ast_pkg);
    modules_pkg.addImport("lexer", lexer_pkg);
    modules_pkg.addImport("parser", parser_pkg);
    const network_pkg = createPackage(b, "packages/network/src/network.zig", target, optimize, zig_test_framework);
    const network_pool_pkg = createPackage(b, "packages/network/src/pool.zig", target, optimize, zig_test_framework);
    const http_pkg = createPackage(b, "packages/http/src/http.zig", target, optimize, zig_test_framework);

    // Cloud infrastructure package
    const cloud_pkg = createPackage(b, "packages/cloud/src/cloud.zig", target, optimize, zig_test_framework);

    // Graphics packages (for games)
    const opengl_pkg = createPackage(b, "packages/graphics/src/opengl.zig", target, optimize, zig_test_framework);
    opengl_pkg.addImport("ffi", ffi_pkg);
    const openal_pkg = createPackage(b, "packages/graphics/src/openal.zig", target, optimize, zig_test_framework);
    openal_pkg.addImport("ffi", ffi_pkg);
    const cocoa_pkg = createPackage(b, "packages/mac/src/cocoa.zig", target, optimize, zig_test_framework);
    cocoa_pkg.addImport("ffi", ffi_pkg);
    const input_pkg = createPackage(b, "packages/graphics/src/input.zig", target, optimize, zig_test_framework);
    input_pkg.addImport("cocoa", cocoa_pkg);
    const renderer_pkg = createPackage(b, "packages/graphics/src/renderer.zig", target, optimize, zig_test_framework);
    const particles_pkg = createPackage(b, "packages/graphics/src/particles.zig", target, optimize, zig_test_framework);
    const shaders_pkg = createPackage(b, "packages/graphics/src/shaders.zig", target, optimize, zig_test_framework);

    // Image processing package
    const image_pkg = createPackage(b, "packages/image/src/image.zig", target, optimize, zig_test_framework);
    image_pkg.link_libc = true;
    linkZlib(b, image_pkg, target, opt_fast);

    // Home Runtime (Phase 12 substrate — Bun source copy in progress)
    // home_rt imports itself: copied-from-Bun source uses both
    // `@import("home_rt")` (older copied files rewritten at copy time) and
    // `@import("bun")` (verbatim copied files). Both aliases resolve to the
    // Home aggregator while preserving upstream provenance in source files.
    const home_rt_pkg = createPackage(b, "packages/runtime/src/home.zig", target, optimize, zig_test_framework);
    home_rt_pkg.addImport("home", home_rt_pkg);
    home_rt_pkg.addImport("bun", home_rt_pkg);
    home_rt_pkg.addImport("js_identifiers", js_identifiers_pkg);
    // Only the JSC build of the harness facade reaches home_rt. Importing it
    // regardless links home_rt's codecs (brotli, zstd) into `home`, which never
    // calls them: the binary then names the build machine's own copies and does
    // not start anywhere else, and a cross-compile fails looking for them.
    if (enable_jsc) {
        home_test_pkg.addImport("home", home_rt_pkg);
        home_test_pkg.addImport("home_rt", home_rt_pkg);
    }
    // JSC bring-up: the `ZigGeneratedClasses` module that `jsc/jsc.zig` imports
    // is generated by Bun's `src/codegen/generate-classes.ts`. The vendored
    // output lives at `.generated/ZigGeneratedClasses.zig`; it imports `bun`
    // (→ home_rt), so wire the aliases through.
    const zig_generated_classes = b.createModule(.{
        .root_source_file = b.path("packages/runtime/src/.generated/ZigGeneratedClasses.zig"),
        .target = target,
        .optimize = optimize,
    });
    zig_generated_classes.addImport("bun", home_rt_pkg);
    zig_generated_classes.addImport("home", home_rt_pkg);
    home_rt_pkg.addImport("ZigGeneratedClasses", zig_generated_classes);

    // Game development packages (order matters for dependencies)
    const game_assets_pkg = createPackage(b, "packages/game/src/assets.zig", target, optimize, zig_test_framework);
    game_assets_pkg.addImport("image", image_pkg);
    const game_replay_pkg = createPackage(b, "packages/game/src/replay.zig", target, optimize, zig_test_framework);
    const game_mods_pkg = createPackage(b, "packages/game/src/mods.zig", target, optimize, zig_test_framework);
    const game_loop_pkg = createPackage(b, "packages/game/src/game_loop.zig", target, optimize, zig_test_framework);
    const game_deterministic_pkg = createPackage(b, "packages/game/src/deterministic.zig", target, optimize, zig_test_framework);
    const game_ai_pkg = createPackage(b, "packages/game/src/ai.zig", target, optimize, zig_test_framework);
    const game_ecs_pkg = createPackage(b, "packages/game/src/ecs.zig", target, optimize, zig_test_framework);
    const game_network_pkg = createPackage(b, "packages/game/src/network.zig", target, optimize, zig_test_framework);

    // game_pkg depends on assets, replay, mods
    const game_pkg = createPackage(b, "packages/game/src/game.zig", target, optimize, zig_test_framework);
    game_pkg.addImport("game_assets", game_assets_pkg);
    game_pkg.addImport("game_replay", game_replay_pkg);
    game_pkg.addImport("game_mods", game_mods_pkg);
    game_pkg.addImport("game_deterministic", game_deterministic_pkg);

    // pathfinding depends on game (for Vec2)
    const game_pathfinding_pkg = createPackage(b, "packages/game/src/pathfinding.zig", target, optimize, zig_test_framework);
    game_pathfinding_pkg.addImport("game", game_pkg);

    // Setup dependencies between packages
    ast_pkg.addImport("lexer", lexer_pkg);
    dependency_tracker_pkg.addImport("ast", ast_pkg);
    parser_pkg.addImport("lexer", lexer_pkg);
    parser_pkg.addImport("ast", ast_pkg);
    diagnostics_pkg.addImport("ast", ast_pkg);
    parser_pkg.addImport("diagnostics", diagnostics_pkg);
    parser_pkg.addImport("macros", macros_pkg);
    types_pkg.addImport("ast", ast_pkg);
    types_pkg.addImport("diagnostics", diagnostics_pkg);
    types_pkg.addImport("traits", traits_pkg);
    types_pkg.addImport("lexer", lexer_pkg);
    types_pkg.addImport("parser", parser_pkg);
    types_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);
    types_pkg.addImport("d_ts", d_ts_pkg);
    types_pkg.addImport("d_hm", d_hm_pkg);
    traits_pkg.addImport("ast", ast_pkg);
    interpreter_pkg.addImport("ast", ast_pkg);
    interpreter_pkg.addImport("threading", threading_pkg);
    comptime_pkg.addImport("ast", ast_pkg);
    types_pkg.addImport("comptime", comptime_pkg);
    type_inference_pkg.addImport("ast", ast_pkg);
    type_inference_pkg.addImport("traits", traits_pkg);
    type_inference_pkg.addImport("types", types_pkg);
    generics_pkg.addImport("ast", ast_pkg);
    generics_pkg.addImport("types", types_pkg);
    generics_pkg.addImport("traits", traits_pkg);
    codegen_pkg.addImport("ast", ast_pkg);
    codegen_pkg.addImport("lexer", lexer_pkg);
    codegen_pkg.addImport("parser", parser_pkg);
    codegen_pkg.addImport("types", types_pkg);
    codegen_pkg.addImport("comptime", comptime_pkg);
    codegen_pkg.addImport("generics", generics_pkg);
    build_cli_options_pkg.addImport("codegen", codegen_pkg);
    compiler_pkg.addImport("ast", ast_pkg);
    compiler_pkg.addImport("types", types_pkg);
    compiler_pkg.addImport("diagnostics", diagnostics_pkg);
    compiler_pkg.addImport("traits", traits_pkg);
    optimizer_pkg.addImport("ast", ast_pkg);
    formatter_pkg.addImport("ast", ast_pkg);
    formatter_pkg.addImport("lexer", lexer_pkg);
    formatter_pkg.addImport("parser", parser_pkg);
    linter_pkg.addImport("ast", ast_pkg);
    linter_pkg.addImport("lexer", lexer_pkg);
    linter_pkg.addImport("parser", parser_pkg);
    linter_pkg.addImport("config", config_pkg);
    const pickier_native_mod = createPickierNative(b, target, optimize);
    const linter_opts = b.addOptions();
    linter_opts.addOption(bool, "has_pickier_native", pickier_native_mod != null);
    linter_pkg.addOptions("linter_build_options", linter_opts);
    if (pickier_native_mod) |pm| {
        linter_pkg.addImport("pickier_native", pm);
    }

    const linter_unit_tests = b.addTest(.{ .root_module = linter_pkg });
    const run_linter_unit_tests = b.addRunArtifact(linter_unit_tests);
    const test_linter_step = b.step("test-linter", "Run Home linter and Pickier bridge unit tests");
    test_linter_step.dependOn(&run_linter_unit_tests.step);
    memory_pkg.addImport("threading", threading_pkg);

    // Zero-JIT Modular AOT Runtime (`libhome-aot-rt`, Epic #1070 Phase 1: #1074-#1078)
    const aot_rt_pkg = b.createModule(.{
        .root_source_file = b.path("packages/runtime/src/aot_rt/aot_rt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const home_aot_rt_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "home-aot-rt",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/runtime/src/aot_rt/aot_rt.zig"),
            .target = target,
            .optimize = if (optimize == opt_debug) opt_fast else optimize,
            .strip = true,
            .unwind_tables = .none,
            .link_libc = true,
        }),
    });
    // The system libraries `packages/ts_aot/src/linker_driver.zig` names for compiled programs.
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "bcrypt", "advapi32", "userenv", "ntdll", "ws2_32" }) |name| {
            aot_rt_pkg.linkSystemLibrary(name, .{});
            home_aot_rt_lib.root_module.linkSystemLibrary(name, .{});
        }
    }
    home_aot_rt_lib.link_function_sections = true;
    home_aot_rt_lib.link_data_sections = true;
    const home_aot_rt_step = b.step("home-aot-rt", "Build Home's zero-JIT modular AOT runtime static archive (libhome-aot-rt.a)");
    home_aot_rt_step.dependOn(&b.addInstallArtifact(home_aot_rt_lib, .{}).step);
    const run_home_aot_rt_smoke = b.addSystemCommand(&.{ "node", "--test", "tests/aot/e2e/aot-pipeline.test.mjs", "tests/aot/e2e/home-compile-e2e.test.mjs" });
    run_home_aot_rt_smoke.step.dependOn(home_aot_rt_step);
    run_home_aot_rt_smoke.step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    const home_aot_rt_smoke_step = b.step("home-aot-rt-smoke", "Run Home's zero-JIT AOT runtime and end-to-end native compilation smoke test");
    home_aot_rt_smoke_step.dependOn(&run_home_aot_rt_smoke.step);

    // TypeScript HIR-to-native AOT compiler (#800, #815, #1070)
    const ts_aot_pkg = b.createModule(.{
        .root_source_file = b.path("packages/ts_aot/src/ts_aot.zig"),
        .target = target,
        .optimize = optimize,
    });
    ts_aot_pkg.addImport("hir", hir_pkg);
    ts_aot_pkg.addImport("string_interner", string_interner_pkg);
    ts_aot_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_aot_pkg.addImport("ts_parser", ts_parser_pkg);
    ts_aot_pkg.addImport("ts_diagnostics", ts_diagnostics_pkg);
    ts_aot_pkg.addImport("codegen", codegen_pkg);
    ts_aot_pkg.addImport("aot_rt", aot_rt_pkg);

    // Isolated static archive for TypeScript CLI (`home tsc`), `home lsp` TS
    // language service, and `home run --check` (#855 bounded-memory builds).
    const tsc_cli_bridge_mod = b.createModule(.{
        .root_source_file = b.path("src/tsc_cli_bridge.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_executables,
        .link_libc = true,
    });
    tsc_cli_bridge_mod.addImport("tsc_main", tsc_main_pkg);
    tsc_cli_bridge_mod.addImport("ts_lsp_server", ts_lsp_server_pkg);
    tsc_cli_bridge_mod.addImport("ts_driver", ts_driver_pkg);
    tsc_cli_bridge_mod.addImport("hir", hir_pkg);
    const tsc_cli_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "home-tsc-cli",
        .root_module = tsc_cli_bridge_mod,
    });

    // Isolated static archive for the whole-program JS/TS AOT compiler (#855, #1070).
    const ts_aot_bridge_mod = b.createModule(.{
        .root_source_file = b.path("src/ts_aot_bridge.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip_executables,
        .link_libc = true,
    });
    ts_aot_bridge_mod.addImport("ts_aot", ts_aot_pkg);
    ts_aot_bridge_mod.addImport("codegen", codegen_pkg);
    const ts_aot_lib = b.addLibrary(.{
        .linkage = .static,
        .name = "home-ts-aot",
        .root_module = ts_aot_bridge_mod,
    });

    // Serialize heavy static archive compilations so bounded-memory builds
    // never spike by compiling multiple large Zig/LLVM graphs concurrently (#855).
    if (tool_runner_lib_opt) |tr_lib| {
        tsc_cli_lib.step.dependOn(&tr_lib.step);
    }
    ts_aot_lib.step.dependOn(&tsc_cli_lib.step);

    // Add package imports to the main unified `home` executable (hoisted above)
    exe.root_module.addImport("lexer", lexer_pkg);
    exe.root_module.addImport("ast", ast_pkg);
    exe.root_module.addImport("parser", parser_pkg);
    exe.root_module.addImport("types", types_pkg);
    exe.root_module.addImport("interpreter", interpreter_pkg);
    exe.root_module.addImport("codegen", codegen_pkg);
    exe.root_module.addImport("compiler", compiler_pkg);
    exe.root_module.addImport("optimizer", optimizer_pkg);
    exe.root_module.addImport("formatter", formatter_pkg);
    exe.root_module.addImport("linter", linter_pkg);
    exe.root_module.addImport("macros", macros_pkg);
    exe.root_module.addImport("traits", traits_pkg);
    exe.root_module.addImport("threading", threading_pkg);
    exe.root_module.addImport("diagnostics", diagnostics_pkg);
    exe.root_module.addImport("comptime", comptime_pkg);
    exe.root_module.addImport("pkg_manager", pkg_manager_pkg);
    exe.root_module.addImport("queue", queue_pkg);
    exe.root_module.addImport("database", database_pkg);
    exe.root_module.addImport("ir_cache", cache_pkg);
    exe.root_module.addImport("collections", collections_pkg);
    exe.root_module.addImport("json", json_pkg);
    exe.root_module.addImport("file", file_pkg);
    exe.root_module.addImport("network", network_pkg);
    exe.root_module.addImport("http", http_pkg);
    exe.root_module.addImport("cloud", cloud_pkg);
    exe.root_module.addImport("home_test", home_test_pkg);
    exe.root_module.linkLibrary(tsc_cli_lib);
    exe.root_module.linkLibrary(ts_aot_lib);
    // `home eval`/`home run` reach the native JSC runtime through home_rt.
    // Only attach home_rt directly to exe when `enable_jsc` is active.
    if (enable_jsc) {
        exe.root_module.addImport("home", home_rt_pkg);
        exe.root_module.addImport("home_rt", home_rt_pkg);
    }

    // Create build options module for conditional compilation
    const build_options = b.addOptions();
    // HTML rewriting and bundling are part of the JavaScript runtime. A
    // missing native parser must fail configuration instead of producing a
    // successful runtime build whose HTML APIs cannot execute.
    const have_lolhtml = blk: {
        // Fork std: filesystem is io-parameterized (std.Io.Dir).
        const io = std.Io.Threaded.global_single_threaded.io();
        b.root.root_dir.handle.access(io, ".native/liblolhtml.a", .{}) catch |err| {
            if (enable_jsc) {
                std.debug.print("error: the JavaScript runtime requires .native/liblolhtml.a ({s}); run scripts/build-lolhtml.sh before building\n", .{@errorName(err)});
                std.process.exit(1);
            }
            break :blk false;
        };
        break :blk true;
    };
    const use_bun_jsc = enable_jsc and linkBunNative(b, home_rt_pkg, target, have_lolhtml, native_runtime_root_opt);
    if (enable_jsc and !use_bun_jsc) {
        std.debug.print(
            \\error: -Denable_jsc=true requires Bun's native WebKit headers and compiled objects
            \\       (HOME_BUN_WEBKIT_LIB and HOME_BUN_OBJ_ROOT). Falling back to system JavaScriptCore
            \\       would fail at link time with unresolved Bun native symbols.
            \\       For a compiler-only or freestanding kernel build, pass -Denable_jsc=false
            \\       (or omit -Denable_jsc when Bun native objects are not present).
            \\
        , .{});
        std.process.exit(1);
    }
    build_options.addOption(bool, "have_lolhtml", have_lolhtml);
    build_options.addOption(bool, "enable_craft", enable_craft);
    build_options.addOption(bool, "debug_logging", debug_logging);
    build_options.addOption(bool, "memory_tracking", memory_tracking);
    build_options.addOption(bool, "enable_ir_cache", enable_ir_cache);
    build_options.addOption(bool, "parallel_build", parallel_build);
    build_options.addOption(bool, "extra_safety", extra_safety);
    build_options.addOption(bool, "enable_profiling", enable_profiling);
    build_options.addOption(bool, "enable_coverage", enable_coverage);
    build_options.addOption(bool, "enable_sanitize_address", enable_sanitize_address);
    build_options.addOption(bool, "enable_sanitize_undefined", enable_sanitize_undefined);
    build_options.addOption(bool, "enable_sanitize_thread", enable_sanitize_thread);
    const home_has_tool_runner = !enable_jsc and (tool_use_zig_js or target.result.os.tag == .macos);
    const home_use_zig_js = home_has_tool_runner and tool_use_zig_js;
    build_options.addOption(bool, "enable_jsc", enable_jsc);
    build_options.addOption(bool, "use_zig_js", home_use_zig_js);
    build_options.addOption(bool, "has_tool_runner", home_has_tool_runner);
    build_options.addOption(bool, "use_bun_jsc", use_bun_jsc);
    build_options.addOption(bool, "use_mimalloc", use_bun_jsc);
    build_options.addOption([]const u8, "js_engine", if (enable_jsc) "jsc" else if (home_has_tool_runner) tool_js_engine else "none");
    build_options.addOption(bool, "enable_macros", enable_macros);
    build_options.addOption(bool, "override_no_export_cpp_apis", false);
    build_options.addOption(bool, "zig_self_hosted_backend", false);
    // Keep every Home-owned Node compatibility surface on the exact version
    // reported by the pinned Bun 1.4.0 engine (4982b91e37). Environment,
    // process, package-manager child environments, and N-API all consume this
    // single build option.
    build_options.addOption([]const u8, "reported_nodejs_version", reported_nodejs_version);
    build_options.addOption(bool, "baseline", false);
    build_options.addOption([]const u8, "sha", "4982b91e3702094330f3be3883354c52b8c01323");
    build_options.addOption(bool, "is_canary", false);
    build_options.addOption([]const u8, "canary_revision", "");
    build_options.addOption([]const u8, "base_path", "");
    build_options.addOption(bool, "enable_logs", debug_logging or std.ascii.eqlIgnoreCase(@tagName(optimize), "debug"));
    build_options.addOption(bool, "enable_asan", enable_sanitize_address);
    build_options.addOption(bool, "enable_fuzzilli", false);
    build_options.addOption(bool, "enable_tinycc", false);
    build_options.addOption([]const u8, "codegen_path", "");
    build_options.addOption(bool, "codegen_embed", false);
    build_options.addOption(u8, "tracy_callstack_depth", 0);
    build_options.addOption(std.SemanticVersion, "version", .{
        .major = 1,
        .minor = 4,
        .patch = 0,
    });
    const build_options_module = build_options.createModule();

    // Add build options to executable
    exe.root_module.addImport("build_options", build_options_module);
    home_rt_pkg.addImport("build_options", build_options_module);
    home_test_pkg.addImport("build_options", build_options_module);
    home_rt_pkg.link_libc = true;
    // Bun's own process spawning. Its compiled bindings bring it along; other
    // builds compile the same sources.
    switch (target.result.os.tag) {
        .linux, .macos, .freebsd => if (!use_bun_jsc) {
            home_rt_pkg.link_libcpp = true;
            home_rt_pkg.addCSourceFile(.{
                .file = b.path("packages/runtime/src/native/spawn.cpp"),
                .flags = &.{"-std=c++20"},
                .language = .cpp,
            });
        },
        else => {},
    }
    if (target.result.os.tag == .macos) {
        const hb_io = std.Io.Threaded.global_single_threaded.io();
        if (std.Io.Dir.cwd().access(hb_io, "/opt/homebrew/lib", .{})) |_| {
            home_rt_pkg.addLibraryPath(.{ .cwd_relative = "/opt/homebrew/lib" });
        } else |_| {}
    }
    // Also search `$HOME/.local/{lib,include}` for the native deps
    // (z / brotli / zstd / uv). Machines without Homebrew can install
    // them there (build from source → `--prefix=$HOME/.local`); a
    // missing path is harmless to the linker. Keeps the build portable.
    if (b.graph.environ_map.get("HOME")) |home_dir| {
        home_rt_pkg.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ home_dir, ".local", "lib" }) });
        home_rt_pkg.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ home_dir, ".local", "include" }) });
    }
    home_rt_pkg.linkSystemLibrary("z", .{});
    home_rt_pkg.linkSystemLibrary("brotlidec", .{});
    home_rt_pkg.linkSystemLibrary("brotlienc", .{});
    home_rt_pkg.linkSystemLibrary("zstd", .{});

    // Build the Bun-compatible runtime independently from Home's language
    // compiler frontend. Runtime parity work should not have to compile and
    // link the parser, type checker, code generator, LSP, and package suite
    // merely to exercise a Node builtin through the native VM.
    const runtime_exe = b.addExecutable(.{
        .name = "home-runtime",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/runtime/src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = optimize,
        }),
    });
    runtime_exe.root_module.link_libc = true;
    runtime_exe.root_module.addImport("bun", home_rt_pkg);
    runtime_exe.root_module.addImport("home", home_rt_pkg);
    runtime_exe.root_module.addImport("home_rt", home_rt_pkg);
    runtime_exe.root_module.addImport("build_options", build_options_module);

    const install_runtime_exe = b.addInstallArtifact(runtime_exe, .{});
    const runtime_step = b.step("home-runtime", "Build and install the standalone Bun-compatible runtime");
    runtime_step.dependOn(&install_runtime_exe.step);

    // Link Craft if enabled
    if (enable_craft) {
        std.debug.print("✅ Craft integration enabled\n", .{});
        std.debug.print("   Path: {s}\n", .{craft_path});

        // Add Craft include path
        const craft_src_path = b.fmt("{s}/src", .{craft_path});
        exe.root_module.addIncludePath(b.path(craft_src_path));

        // Link system libraries based on platform
        switch (target.result.os.tag) {
            .macos => {
                exe.root_module.linkFramework("Cocoa", .{});
                exe.root_module.linkFramework("WebKit", .{});
            },
            .linux => {
                exe.root_module.linkSystemLibrary("gtk-3", .{});
                exe.root_module.linkSystemLibrary("webkit2gtk-4.1", .{});
            },
            .windows => {
                exe.root_module.linkSystemLibrary("webview2", .{});
            },
            else => {},
        }
    }

    const install_home_exe = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&install_home_exe.step);

    // Create 'hm' and 'homecheck' aliases on the explicit `home` step so default
    // `zig build` does not copy the full ~30 MB binary three times.
    const install_hm_symlink = b.addInstallBinFile(exe.getEmittedBin(), "hm");
    install_hm_symlink.step.dependOn(&exe.step);

    const install_homecheck_symlink = b.addInstallBinFile(exe.getEmittedBin(), "homecheck");
    install_homecheck_symlink.step.dependOn(&exe.step);

    const home_step = b.step("home", "Build and install the complete Home compiler and runtime");
    home_step.dependOn(&install_home_exe.step);
    home_step.dependOn(&install_hm_symlink.step);
    home_step.dependOn(&install_homecheck_symlink.step);

    // Run command
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the Home compiler");
    run_step.dependOn(&run_cmd.step);

    // Test suite - use home module as root
    const home_module = b.createModule(.{
        .root_source_file = b.path("src/home.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (zig_test_framework) |tf| {
        home_module.addImport("zig-test-framework", tf);
    }
    home_module.addImport("lexer", lexer_pkg);
    home_module.addImport("ast", ast_pkg);
    home_module.addImport("parser", parser_pkg);
    home_module.addImport("types", types_pkg);
    home_module.addImport("interpreter", interpreter_pkg);
    home_module.addImport("codegen", codegen_pkg);

    // Create basics modules for tests and examples
    const http_router_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/http_router.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (zig_test_framework) |tf| {
        http_router_module.addImport("zig-test-framework", tf);
    }

    const craft_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/craft.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (zig_test_framework) |tf| {
        craft_module.addImport("zig-test-framework", tf);
    }

    const basics_crypto_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/crypto.zig"),
        .target = target,
        .optimize = optimize,
    });

    const basics_session_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/session.zig"),
        .target = target,
        .optimize = optimize,
    });

    const basics_middleware_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/middleware.zig"),
        .target = target,
        .optimize = optimize,
    });

    const basics_filesystem_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/filesystem.zig"),
        .target = target,
        .optimize = optimize,
    });

    const basics_datetime_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/datetime.zig"),
        .target = target,
        .optimize = optimize,
    });

    const basics_ini_parser_module = b.createModule(.{
        .root_source_file = b.path("packages/basics/src/ini_parser.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Lexer tests
    const lexer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/lexer/tests/lexer_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    lexer_tests.root_module.addImport("src_lexer", lexer_pkg);

    const run_lexer_tests = b.addRunArtifact(lexer_tests);

    // Parser tests
    const parser_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/parser/tests/parser_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    parser_tests.root_module.addImport("home", home_module);
    parser_tests.root_module.link_libc = true;
    if (zig_test_framework) |tf| {
        parser_tests.root_module.addImport("zig-test-framework", tf);
    }

    const run_parser_tests = b.addRunArtifact(parser_tests);

    const types_control_flow_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/types/tests/control_flow_checker_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    types_control_flow_tests.root_module.addImport("home", home_module);
    const run_types_control_flow_tests = b.addRunArtifact(types_control_flow_tests);

    const types_assert_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/types/tests/assert_checker_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    types_assert_tests.root_module.addImport("home", home_module);
    const run_types_assert_tests = b.addRunArtifact(types_assert_tests);

    const types_contracts_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/types/tests/contracts_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    types_contracts_tests.root_module.addImport("home", home_module);
    const run_types_contracts_tests = b.addRunArtifact(types_contracts_tests);

    const types_inference_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/types/tests/type_inference_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    types_inference_tests.root_module.addImport("ast", ast_pkg);
    types_inference_tests.root_module.addImport("type_inference", type_inference_pkg);
    types_inference_tests.root_module.addImport("types", types_pkg);
    const run_types_inference_tests = b.addRunArtifact(types_inference_tests);

    const type_system_unit_tests = b.addTest(.{
        .root_module = types_pkg,
    });
    const run_type_system_unit_tests = b.addRunArtifact(type_system_unit_tests);
    const test_type_system_step = b.step("test-type-system", "Run Home type_system and parser unit tests");
    test_type_system_step.dependOn(&run_type_system_unit_tests.step);
    test_type_system_step.dependOn(&run_parser_tests.step);
    test_type_system_step.dependOn(&run_types_inference_tests.step);
    test_type_system_step.dependOn(&run_types_contracts_tests.step);

    // HTTP Router tests
    const http_router_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/http_router_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    http_router_tests.root_module.addImport("http_router", http_router_module);
    if (zig_test_framework) |tf| {
        http_router_tests.root_module.addImport("zig-test-framework", tf);
    }

    const run_http_router_tests = b.addRunArtifact(http_router_tests);

    // Craft tests
    const craft_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/craft_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    craft_tests.root_module.addImport("craft", craft_module);
    if (zig_test_framework) |tf| {
        craft_tests.root_module.addImport("zig-test-framework", tf);
    }

    const run_craft_tests = b.addRunArtifact(craft_tests);

    // Basics cryptography tests
    const basics_crypto_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/crypto_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_crypto_tests.root_module.addImport("basics_crypto", basics_crypto_module);

    const run_basics_crypto_tests = b.addRunArtifact(basics_crypto_tests);

    const basics_session_tests = b.addTest(.{
        .root_module = basics_session_module,
    });

    const run_basics_session_tests = b.addRunArtifact(basics_session_tests);

    const basics_middleware_tests = b.addTest(.{
        .root_module = basics_middleware_module,
    });

    const run_basics_middleware_tests = b.addRunArtifact(basics_middleware_tests);

    const basics_filesystem_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/filesystem_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_filesystem_tests.root_module.addImport("basics_filesystem", basics_filesystem_module);

    const run_basics_filesystem_tests = b.addRunArtifact(basics_filesystem_tests);

    const basics_fs_util_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/fs_util_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_fs_util_tests.root_module.addImport("basics_fs_util", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/fs.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_fs_util_tests = b.addRunArtifact(basics_fs_util_tests);

    const basics_json_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/json_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_json_tests.root_module.addImport("basics_json", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/json.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_json_tests = b.addRunArtifact(basics_json_tests);

    const basics_temporal_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/temporal_io_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_temporal_tests.root_module.link_libc = true;
    basics_temporal_tests.root_module.addImport("basics_temporal", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/temporal.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_temporal_tests = b.addRunArtifact(basics_temporal_tests);
    run_basics_temporal_tests.has_side_effects = true;

    const basics_core_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/src/basics.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_core_tests.root_module.link_libc = true;
    const run_basics_core_tests = b.addRunArtifact(basics_core_tests);
    run_basics_core_tests.has_side_effects = true;

    const basics_fs_facade_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/fs_facade_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_fs_facade_tests.root_module.link_libc = true;
    basics_fs_facade_tests.root_module.addImport("basics", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/basics.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_fs_facade_tests = b.addRunArtifact(basics_fs_facade_tests);
    run_basics_fs_facade_tests.has_side_effects = true;

    const basics_memory_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/memory_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_memory_tests.root_module.link_libc = true;
    basics_memory_tests.root_module.addImport("basics_memory", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/memory.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_memory_tests = b.addRunArtifact(basics_memory_tests);

    const basics_process_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_exec_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_tests.root_module.link_libc = true;
    basics_process_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_tests = b.addRunArtifact(basics_process_tests);
    run_basics_process_tests.has_side_effects = true;

    const basics_process_input_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_input_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_input_tests.root_module.link_libc = true;
    basics_process_input_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_input_tests = b.addRunArtifact(basics_process_input_tests);
    run_basics_process_input_tests.has_side_effects = true;

    const basics_process_lifecycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_lifecycle_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_lifecycle_tests.root_module.link_libc = true;
    basics_process_lifecycle_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_lifecycle_tests = b.addRunArtifact(basics_process_lifecycle_tests);
    run_basics_process_lifecycle_tests.has_side_effects = true;

    const basics_process_pipe_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_pipe_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_pipe_tests.root_module.link_libc = true;
    basics_process_pipe_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_pipe_tests = b.addRunArtifact(basics_process_pipe_tests);
    run_basics_process_pipe_tests.has_side_effects = true;

    const basics_process_context_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_context_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_context_tests.root_module.link_libc = true;
    basics_process_context_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_context_tests = b.addRunArtifact(basics_process_context_tests);
    run_basics_process_context_tests.has_side_effects = true;

    const basics_process_signal_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/basics/tests/process_signal_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    basics_process_signal_tests.root_module.link_libc = true;
    basics_process_signal_tests.root_module.addImport("basics_process", b.createModule(.{
        .root_source_file = b.path("packages/basics/src/process.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const run_basics_process_signal_tests = b.addRunArtifact(basics_process_signal_tests);
    run_basics_process_signal_tests.has_side_effects = true;

    const basics_datetime_tests = b.addTest(.{
        .root_module = basics_datetime_module,
    });
    const run_basics_datetime_tests = b.addRunArtifact(basics_datetime_tests);

    const basics_ini_parser_tests = b.addTest(.{
        .root_module = basics_ini_parser_module,
    });
    const run_basics_ini_parser_tests = b.addRunArtifact(basics_ini_parser_tests);

    // Package Manager tests
    const package_manager_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/pkg/tests/package_manager_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    package_manager_tests.root_module.addImport("package_manager", pkg_manager_pkg);

    const run_package_manager_tests = b.addRunArtifact(package_manager_tests);

    // Queue tests
    const queue_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/queue/tests/queue_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    queue_tests.root_module.addImport("queue", queue_pkg);
    queue_tests.root_module.link_libc = true;

    const run_queue_tests = b.addRunArtifact(queue_tests);

    // AST tests
    const ast_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/ast/tests/ast_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ast_tests.root_module.addImport("ast", ast_pkg);

    const run_ast_tests = b.addRunArtifact(ast_tests);

    // Diagnostics tests
    const diagnostics_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/diagnostics/tests/diagnostics_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    diagnostics_tests.root_module.addImport("diagnostics", diagnostics_pkg);

    const run_diagnostics_tests = b.addRunArtifact(diagnostics_tests);

    // Interpreter tests
    const interpreter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/interpreter/tests/interpreter_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    interpreter_tests.root_module.addImport("interpreter", interpreter_pkg);
    interpreter_tests.root_module.addImport("parser", parser_pkg);
    interpreter_tests.root_module.addImport("lexer", lexer_pkg);
    interpreter_tests.root_module.addImport("ast", ast_pkg);

    const run_interpreter_tests = b.addRunArtifact(interpreter_tests);

    // Formatter tests
    const formatter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/formatter/tests/formatter_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    formatter_tests.root_module.addImport("formatter", formatter_pkg);

    const run_formatter_tests = b.addRunArtifact(formatter_tests);

    // Codegen tests
    const codegen_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/codegen/tests/codegen_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = if (codegen_test_filter) |needle| &.{needle} else &.{},
    });
    codegen_tests.root_module.addImport("codegen", codegen_pkg);
    codegen_tests.root_module.addImport("ast", ast_pkg);
    codegen_tests.root_module.addImport("lexer", lexer_pkg);
    codegen_tests.root_module.addImport("parser", parser_pkg);
    codegen_tests.root_module.addImport("types", types_pkg);
    codegen_tests.root_module.addImport("comptime", comptime_pkg);

    const run_codegen_tests = b.addRunArtifact(codegen_tests);

    const linker_tests = b.addTest(.{ .root_module = linker_pkg });
    const run_linker_tests = b.addRunArtifact(linker_tests);

    const linker_integration_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/linker/tests/linker_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    linker_integration_tests.root_module.addImport("linker", linker_pkg);
    const run_linker_integration_tests = b.addRunArtifact(linker_integration_tests);

    const build_cli_options_tests = b.addTest(.{ .root_module = build_cli_options_pkg });
    const run_build_cli_options_tests = b.addRunArtifact(build_cli_options_tests);

    const borrow_check_thread_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/compiler/tests/borrow_check_thread_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    borrow_check_thread_tests.root_module.addImport("lexer", lexer_pkg);
    borrow_check_thread_tests.root_module.addImport("parser", parser_pkg);
    borrow_check_thread_tests.root_module.addImport("diagnostics", diagnostics_pkg);
    borrow_check_thread_tests.root_module.addImport("compiler", compiler_pkg);
    const run_borrow_check_thread_tests = b.addRunArtifact(borrow_check_thread_tests);

    const crypto_compat_tests = b.addTest(.{ .root_module = crypto_compat_pkg });
    const run_crypto_compat_tests = b.addRunArtifact(crypto_compat_tests);

    const lto_tests = b.addTest(.{ .root_module = lto_pkg });
    const run_lto_tests = b.addRunArtifact(lto_tests);

    const home_rt_no_jsc_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/home_rt_no_jsc_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_home_rt_no_jsc_tests = b.addRunArtifact(home_rt_no_jsc_tests);

    const cache_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/cache/tests/cache_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cache_tests.root_module.addImport("cache", cache_driver_pkg);
    cache_tests.root_module.addImport("incremental_cache", incremental_cache_pkg);
    cache_tests.root_module.addImport("dependency_tracker", dependency_tracker_pkg);
    cache_tests.root_module.addImport("ast", ast_pkg);
    cache_tests.root_module.addImport("ir_cache", cache_pkg);
    const run_cache_tests = b.addRunArtifact(cache_tests);

    const io_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/io/tests/io_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    io_tests.root_module.addImport("io", io_pkg);
    const run_io_tests = b.addRunArtifact(io_tests);

    const test_file_discovery_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/test_file_discovery_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_file_discovery_tests.root_module.addImport("test_file_discovery", test_file_discovery_pkg);
    const run_test_file_discovery_tests = b.addRunArtifact(test_file_discovery_tests);

    const test_discovery_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/test_discovery_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_discovery_tests.root_module.addImport("test_discovery", test_discovery_pkg);
    test_discovery_tests.root_module.addImport("ast", ast_pkg);
    test_discovery_tests.root_module.addImport("lexer", lexer_pkg);
    test_discovery_tests.root_module.addImport("parser", parser_pkg);
    const run_test_discovery_tests = b.addRunArtifact(test_discovery_tests);

    const assertions_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/assertions_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    assertions_tests.root_module.addImport("assertions", assertions_pkg);
    const run_assertions_tests = b.addRunArtifact(assertions_tests);

    const assertions_unit_tests = b.addTest(.{ .root_module = assertions_pkg });
    const run_assertions_unit_tests = b.addRunArtifact(assertions_unit_tests);
    run_assertions_tests.step.dependOn(&run_assertions_unit_tests.step);

    const testing_framework_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/framework_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    testing_framework_tests.root_module.addImport("testing_framework", testing_framework_pkg);
    const run_testing_framework_tests = b.addRunArtifact(testing_framework_tests);

    const testing_framework_unit_tests = b.addTest(.{ .root_module = testing_framework_pkg });
    const run_testing_framework_unit_tests = b.addRunArtifact(testing_framework_unit_tests);
    run_testing_framework_tests.step.dependOn(&run_testing_framework_unit_tests.step);

    const modern_test_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/modern_test_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    modern_test_tests.root_module.addImport("modern_test", modern_test_pkg);
    const run_modern_test_tests = b.addRunArtifact(modern_test_tests);

    const modern_test_unit_tests = b.addTest(.{ .root_module = modern_test_pkg });
    const run_modern_test_unit_tests = b.addRunArtifact(modern_test_unit_tests);
    run_modern_test_tests.step.dependOn(&run_modern_test_unit_tests.step);

    const vitest_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/vitest_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    vitest_tests.root_module.addImport("vitest", vitest_pkg);
    const run_vitest_tests = b.addRunArtifact(vitest_tests);

    const vitest_compatibility_suites = [_][]const u8{
        "packages/testing/tests/test_framework.zig",
        "packages/testing/tests/test_matchers.zig",
        "packages/testing/tests/test_mocks.zig",
        "packages/testing/tests/test_snapshots.zig",
    };
    for (vitest_compatibility_suites) |source_path| {
        const compatibility_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source_path),
                .target = target,
                .optimize = optimize,
            }),
        });
        compatibility_tests.root_module.addImport("vitest", vitest_pkg);
        const run_compatibility_tests = b.addRunArtifact(compatibility_tests);
        run_vitest_tests.step.dependOn(&run_compatibility_tests.step);
    }

    const vitest_unit_tests = b.addTest(.{ .root_module = vitest_pkg });
    const run_vitest_unit_tests = b.addRunArtifact(vitest_unit_tests);
    run_vitest_tests.step.dependOn(&run_vitest_unit_tests.step);

    const cached_test_runner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/cached_runner_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cached_test_runner_tests.root_module.addImport("cached_test_runner", cached_test_runner_pkg);
    const run_cached_test_runner_tests = b.addRunArtifact(cached_test_runner_tests);

    const cached_test_runner_unit_tests = b.addTest(.{ .root_module = cached_test_runner_pkg });
    const run_cached_test_runner_unit_tests = b.addRunArtifact(cached_test_runner_unit_tests);
    run_cached_test_runner_tests.step.dependOn(&run_cached_test_runner_unit_tests.step);

    const test_runner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/test_runner_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_runner_tests.root_module.addImport("test_runner", test_runner_pkg);
    test_runner_tests.root_module.addImport("ast", ast_pkg);
    test_runner_tests.root_module.addImport("lexer", lexer_pkg);
    test_runner_tests.root_module.addImport("parser", parser_pkg);
    const run_test_runner_tests = b.addRunArtifact(test_runner_tests);

    const test_runner_unit_tests = b.addTest(.{ .root_module = test_runner_pkg });
    const run_test_runner_unit_tests = b.addRunArtifact(test_runner_unit_tests);
    run_test_runner_tests.step.dependOn(&run_test_runner_unit_tests.step);

    const test_executor_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/test_executor_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_executor_tests.root_module.addImport("test_executor", test_executor_pkg);
    test_executor_tests.root_module.addImport("test_discovery", test_discovery_pkg);
    test_executor_tests.root_module.addImport("ast", ast_pkg);
    test_executor_tests.root_module.addImport("lexer", lexer_pkg);
    test_executor_tests.root_module.addImport("parser", parser_pkg);
    const run_test_executor_tests = b.addRunArtifact(test_executor_tests);

    const test_executor_unit_tests = b.addTest(.{ .root_module = test_executor_pkg });
    const run_test_executor_unit_tests = b.addRunArtifact(test_executor_unit_tests);
    run_test_executor_tests.step.dependOn(&run_test_executor_unit_tests.step);

    const testing_cli_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/testing/tests/cli_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    testing_cli_tests.root_module.addImport("testing_cli", testing_cli_pkg);
    testing_cli_tests.root_module.addImport("cached_test_runner", cached_test_runner_pkg);
    const run_testing_cli_tests = b.addRunArtifact(testing_cli_tests);

    const testing_cli_unit_tests = b.addTest(.{ .root_module = testing_cli_pkg });
    const run_testing_cli_unit_tests = b.addRunArtifact(testing_cli_unit_tests);
    run_testing_cli_tests.step.dependOn(&run_testing_cli_unit_tests.step);

    const fuzz_package_unit_tests = b.addTest(.{ .root_module = fuzz_pkg });
    const run_fuzz_package_unit_tests = b.addRunArtifact(fuzz_package_unit_tests);

    const fuzz_package_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/fuzz/tests/fuzz_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fuzz_package_tests.root_module.addImport("fuzz", fuzz_pkg);
    const run_fuzz_package_tests = b.addRunArtifact(fuzz_package_tests);
    run_fuzz_package_tests.step.dependOn(&run_fuzz_package_unit_tests.step);

    const toml_tests = b.addTest(.{
        .root_module = toml_pkg,
    });
    const run_toml_tests = b.addRunArtifact(toml_tests);

    // ARM64 assembler tests (issue #5)
    const arm64_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/codegen/tests/arm64_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    arm64_tests.root_module.addImport("codegen", codegen_pkg);
    // Needed for the JIT smoke tests' libc calls (mmap, pthread_jit_write_protect_np,
    // sys_icache_invalidate). Harmless on hosts where the JIT tests are skipped.
    arm64_tests.root_module.link_libc = true;

    const run_arm64_tests = b.addRunArtifact(arm64_tests);

    // Database tests (requires sqlite3 - skip on Windows and cross-compilation)
    const run_database_tests = if (target.result.os.tag != .windows and target.query.isNative()) blk: {
        const database_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/database/tests/database_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        database_tests.root_module.addImport("database", database_pkg);
        for ([_][]const u8{ "migrations", "orm", "typed_orm" }) |name| {
            const module = createPackage(b, b.fmt("packages/database/src/{s}.zig", .{name}), target, optimize, zig_test_framework);
            module.addImport("database", database_pkg);
            database_tests.root_module.addImport(name, module);
        }
        database_tests.root_module.linkSystemLibrary("sqlite3", .{});
        database_tests.root_module.link_libc = true;

        break :blk b.addRunArtifact(database_tests);
    } else null;

    // Threading tests
    const threading_tests = b.addTest(.{
        .root_module = threading_pkg,
    });

    const run_threading_tests = b.addRunArtifact(threading_tests);

    // Async executor tests
    const async_tests = b.addTest(.{
        .root_module = async_pkg,
    });

    const run_async_tests = b.addRunArtifact(async_tests);

    // Scheduler and event-dispatch tests
    const scheduler_tests = b.addTest(.{
        .root_module = scheduler_pkg,
    });
    const run_scheduler_tests = b.addRunArtifact(scheduler_tests);

    const events_tests = b.addTest(.{
        .root_module = events_pkg,
    });
    const run_events_tests = b.addRunArtifact(events_tests);

    // Memory allocator tests
    const memory_tests = b.addTest(.{
        .root_module = memory_pkg,
    });

    const run_memory_tests = b.addRunArtifact(memory_tests);

    // Intrinsics tests
    const intrinsics_tests = b.addTest(.{
        .root_module = intrinsics_pkg,
    });

    const run_intrinsics_tests = b.addRunArtifact(intrinsics_tests);

    // FFI tests
    const ffi_tests = b.addTest(.{
        .root_module = ffi_pkg,
    });

    const run_ffi_tests = b.addRunArtifact(ffi_tests);

    // Math tests
    const math_tests = b.addTest(.{
        .root_module = math_pkg,
    });

    const run_math_tests = b.addRunArtifact(math_tests);

    const image_tests = b.addTest(.{
        .root_module = image_pkg,
    });

    const run_image_tests = b.addRunArtifact(image_tests);

    const image_async_result_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/image/tests/async_result_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    image_async_result_tests.root_module.addImport("image", image_pkg);
    const run_image_async_result_tests = b.addRunArtifact(image_async_result_tests);
    run_image_async_result_tests.has_side_effects = true;

    const file_package_tests = b.addTest(.{ .root_module = file_pkg });
    const run_file_package_tests = b.addRunArtifact(file_package_tests);
    run_file_package_tests.has_side_effects = true;

    const file_io_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/file/tests/file_io_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    file_io_tests.root_module.addImport("file", file_pkg);
    const run_file_io_tests = b.addRunArtifact(file_io_tests);
    run_file_io_tests.has_side_effects = true;
    run_file_io_tests.step.dependOn(&run_file_package_tests.step);

    const modules_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/modules/tests/modules_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    modules_tests.root_module.addImport("modules", modules_pkg);
    const run_modules_tests = b.addRunArtifact(modules_tests);
    run_modules_tests.has_side_effects = true;

    // Env tests
    const env_tests = b.addTest(.{
        .root_module = env_pkg,
    });

    const run_env_tests = b.addRunArtifact(env_tests);

    // Signal tests
    const signal_tests = b.addTest(.{
        .root_module = signal_pkg,
    });

    const run_signal_tests = b.addRunArtifact(signal_tests);

    // Cloud tests
    const cloud_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/cloud/tests/cloudformation_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cloud_tests.root_module.addImport("cloud", cloud_pkg);

    const run_cloud_tests = b.addRunArtifact(cloud_tests);

    // MAC tests
    const mac_tests = b.addTest(.{
        .root_module = mac_pkg,
    });

    const run_mac_tests = b.addRunArtifact(mac_tests);

    const test_step = b.step("test", "Run all tests");

    // `home tsc` output streams: like tsc, diagnostics go to stdout in the
    // plain `file(line,col): error TSxxxx` form when stdout is not a
    // terminal, with no summary and nothing on stderr. The environment is
    // cleared so an inherited FORCE_COLOR / NO_COLOR can't change the default.
    const tsc_streams_step = b.step("test-tsc-streams", "Check compiler diagnostic and stdout/stderr contracts");
    const bundled_libraries = b.addRunArtifact(home_tsc_exe);
    const bundled_build = b.addRunArtifact(home_tsc_exe);
    const bundled_rebuild = b.addRunArtifact(home_tsc_exe);
    const bundled_trace = b.addRunArtifact(home_tsc_exe);
    {
        // Diagnostics with skipped output use native TypeScript status 1.
        const streams_dir = b.path("packages/ts_cli/testdata/streams");
        const collision_abs_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/streams/collision/a.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, collision_abs_path, '\\', '/');
        const type_error = b.addRunArtifact(home_tsc_exe);
        type_error.setCwd(streams_dir);
        type_error.clearEnvironment();
        type_error.addArgs(&.{ "--noEmit", "--ignoreConfig", "type_error.ts" });
        type_error.expectStdOutEqual("type_error.ts(1,7): error TS2322: Type 'string' is not assignable to type 'number'.\n");
        type_error.expectStdErrEqual("");
        type_error.expectExitCode(1);
        tsc_streams_step.dependOn(&type_error.step);

        const home_sound = b.addRunArtifact(home_tsc_exe);
        home_sound.setCwd(streams_dir);
        home_sound.clearEnvironment();
        home_sound.addArgs(&.{ "--noEmit", "--ignoreConfig", "--home-sound", "home_sound.ts" });
        home_sound.expectStdOutEqual("home_sound.ts(1,14): error HM9001: Explicit 'any' is not permitted in Home sound mode.\n");
        home_sound.expectStdErrEqual("");
        home_sound.expectExitCode(1);
        tsc_streams_step.dependOn(&home_sound.step);

        const clean = b.addRunArtifact(home_tsc_exe);
        clean.setCwd(streams_dir);
        clean.clearEnvironment();
        clean.addArgs(&.{ "--noEmit", "--ignoreConfig", "clean.ts" });
        clean.expectStdOutEqual("");
        clean.expectStdErrEqual("");
        clean.expectExitCode(0);
        tsc_streams_step.dependOn(&clean.step);

        const collision = b.addRunArtifact(home_tsc_exe);
        collision.setCwd(streams_dir);
        collision.clearEnvironment();
        collision.addArgs(&.{ "--noLib", "--listFilesOnly", "--project", "collision/tsconfig.json" });
        collision.expectStdOutEqual(b.fmt(
            "error TS5055: Cannot write file '{s}' because it would overwrite input file.\n{s}\n",
            .{ collision_abs_path, collision_abs_path },
        ));
        collision.expectStdErrEqual("");
        collision.expectExitCode(1);
        tsc_streams_step.dependOn(&collision.step);

        const allow_js = b.addRunArtifact(home_tsc_exe);
        allow_js.setCwd(streams_dir);
        allow_js.clearEnvironment();
        allow_js.addArgs(&.{ "--noLib", "--allowJs", "--noEmit", "--listFilesOnly", "--ignoreConfig", "collision/a.js" });
        allow_js.expectStdOutEqual(b.fmt("{s}\n", .{collision_abs_path}));
        allow_js.expectStdErrEqual("");
        allow_js.expectExitCode(0);
        tsc_streams_step.dependOn(&allow_js.step);

        const check_js = b.addRunArtifact(home_tsc_exe);
        check_js.setCwd(streams_dir);
        check_js.clearEnvironment();
        check_js.addArgs(&.{ "--checkJs", "--noEmit", "--ignoreConfig", "check_js.js" });
        check_js.expectStdOutEqual("check_js.js(2,7): error TS2322: Type 'string' is not assignable to type 'number'.\n");
        check_js.expectStdErrEqual("");
        check_js.expectExitCode(1);
        tsc_streams_step.dependOn(&check_js.step);

        // Checked-JS owner diagnostics are compiled before their TS importer,
        // but tsc prints the importer first after sorting by source path.
        const imported_index = b.addRunArtifact(home_tsc_exe);
        imported_index.setCwd(b.path("packages/ts_cli/testdata/issue846-index"));
        imported_index.clearEnvironment();
        imported_index.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        imported_index.expectStdOutEqual(
            \\main.ts(5,1): error TS2322: Type 'string' is not assignable to type 'number'.
            \\main.ts(6,1): error TS2322: Type 'string' is not assignable to type 'number'.
            \\main.ts(8,1): error TS2542: Index signature in type '{ readonly [key: string]: number; }' only permits reading.
            \\main.ts(9,1): error TS2542: Index signature in type '{ readonly [key: string]: number; }' only permits reading.
            \\main.ts(12,1): error TS2322: Type 'number' is not assignable to type 'string'.
            \\main.ts(15,1): error TS2322: Type 'string' is not assignable to type 'number'.
            \\owner.js(4,1): error TS2322: Type 'string' is not assignable to type 'number'.
            \\
        );
        imported_index.expectStdErrEqual("");
        imported_index.expectExitCode(1);
        tsc_streams_step.dependOn(&imported_index.step);

        // A checked-JS owner keeps named and string-index members together,
        // including inside a nested object. A concrete mutable member also
        // takes precedence over a readonly index for dot and literal access.
        const mixed_object_index_dir = b.path("packages/ts_cli/testdata/issue846-mixed-object-index");
        const mixed_object_index_consumer =
            "main.ts(5,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(6,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(11,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(12,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(16,1): error TS2542: Index signature in type '{ readonly [key: string]: number; known: number; }' only permits reading.\n";
        const mixed_object_index_owner =
            "owner.js(3,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "owner.js(7,1): error TS2322: Type 'string' is not assignable to type 'number'.\n";
        inline for (.{ true, false }) |mixed_check_js| {
            const mixed_object_index = b.addRunArtifact(home_tsc_exe);
            mixed_object_index.setCwd(mixed_object_index_dir);
            mixed_object_index.clearEnvironment();
            mixed_object_index.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false", "--checkJs", if (mixed_check_js) "true" else "false" });
            mixed_object_index.expectStdOutEqual(mixed_object_index_consumer ++ if (mixed_check_js) mixed_object_index_owner else "");
            mixed_object_index.expectStdErrEqual("");
            mixed_object_index.expectExitCode(1);
            tsc_streams_step.dependOn(&mixed_object_index.step);
        }

        // A project without its own TypeScript checks against the bundled
        // library files, with neither false nor missed errors.
        const bundled_libraries_project = b.addWriteFiles();
        _ = bundled_libraries_project.addCopyDirectory(b.path("packages/ts_cli/testdata/bundled-libraries"), "", .{});
        // An empty nearest installation keeps this repository's own one out.
        _ = bundled_libraries_project.add("node_modules/typescript/package.json", "{}");
        bundled_libraries.setCwd(bundled_libraries_project.getDirectory());
        bundled_libraries.clearEnvironment();
        bundled_libraries.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        bundled_libraries.expectStdOutEqual("");
        bundled_libraries.expectStdErrEqual("");
        bundled_libraries.expectExitCode(0);
        tsc_streams_step.dependOn(&bundled_libraries.step);

        // The bundled files exist only in the executable. A finished project
        // that used them is up to date, and tracing can still list its types.
        const bundled_build_project = b.addWriteFiles();
        _ = bundled_build_project.add("node_modules/typescript/package.json", "{}");
        _ = bundled_build_project.add("value.ts", "export const value: number = 1;\n");
        _ = bundled_build_project.add("main.ts", "import { value } from './value';\nexport const sum: number = value + 1;\n");
        _ = bundled_build_project.add("tsconfig.json",
            \\{"compilerOptions":{"composite":true,"outDir":"out","lib":["es5"],"types":[]},"files":["main.ts","value.ts"]}
        );
        _ = bundled_build_project.add("trace.json",
            \\{"compilerOptions":{"noEmit":true,"lib":["es5"],"types":[]},"files":["main.ts","value.ts"]}
        );
        for ([_]*std.Build.Step.Run{ bundled_build, bundled_rebuild, bundled_trace }) |run| {
            run.setCwd(bundled_build_project.getDirectory());
            run.clearEnvironment();
            run.expectStdErrEqual("");
            run.expectExitCode(0);
            tsc_streams_step.dependOn(&run.step);
        }
        bundled_build.addArgs(&.{"--build"});
        bundled_build.expectStdOutEqual("");
        bundled_rebuild.addArgs(&.{ "--build", "--verbose" });
        bundled_rebuild.expectStdOutMatch("Project 'tsconfig.json' is up to date");
        bundled_rebuild.step.dependOn(&bundled_build.step);
        bundled_trace.addArgs(&.{ "-p", "trace.json", "--pretty", "false", "--generateTrace", "trace" });
        bundled_trace.expectStdOutEqual("");

        // `pretty` in the config formats the errors as well as the summary,
        // and the command line overrides it.
        const pretty_project = b.addWriteFiles();
        _ = pretty_project.add("main.ts", "export const x = ;\n");
        _ = pretty_project.add("base.json",
            \\{"compilerOptions":{"pretty":true}}
        );
        _ = pretty_project.add("tsconfig.json",
            \\{"extends":"./base.json","compilerOptions":{"noEmit":true,"types":[]},"files":["main.ts"]}
        );
        inline for (.{
            .{ &[_][]const u8{ "-p", "tsconfig.json" }, "\x1b[96mmain.ts\x1b[0m:\x1b[93m1\x1b[0m:\x1b[93m18\x1b[0m - \x1b[91merror\x1b[0m\x1b[90m TS1109: \x1b[0mExpression expected.\n\n" ++
                "\x1b[7m1\x1b[0m export const x = ;\n\x1b[7m \x1b[0m \x1b[91m                 ~\x1b[0m\n\n\nFound 1 error in main.ts\x1b[90m:1\x1b[0m\n\n" },
            .{ &[_][]const u8{ "-p", "tsconfig.json", "--pretty", "false" }, "main.ts(1,18): error TS1109: Expression expected.\n" },
        }) |case| {
            const config_pretty = b.addRunArtifact(home_tsc_exe);
            config_pretty.setCwd(pretty_project.getDirectory());
            config_pretty.clearEnvironment();
            config_pretty.addArgs(case[0]);
            config_pretty.expectStdOutEqual(case[1]);
            config_pretty.expectStdErrEqual("");
            config_pretty.expectExitCode(1);
            tsc_streams_step.dependOn(&config_pretty.step);
        }

        // #957: checked and unchecked JavaScript collection exports must
        // retain their generic arguments through both module systems.
        const collections_dir = b.path("packages/ts_cli/testdata/issue957-collections");
        const commonjs_collections_output =
            "commonjs-consumer.ts(3,30): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "commonjs-consumer.ts(4,25): error TS2339: Property 'set' does not exist on type 'ReadonlyMap<string, number>'.\n" ++
            "commonjs-consumer.ts(5,21): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "commonjs-consumer.ts(6,25): error TS2339: Property 'add' does not exist on type 'ReadonlySet<number>'.\n" ++
            "commonjs-consumer.ts(7,36): error TS2345: Argument of type 'string' is not assignable to parameter of type '{ value: number; }'.\n" ++
            "commonjs-consumer.ts(8,25): error TS2345: Argument of type 'string' is not assignable to parameter of type '{ id: number; }'.\n";
        const esm_collections_output =
            "esm-consumer.ts(3,18): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "esm-consumer.ts(4,13): error TS2339: Property 'set' does not exist on type 'ReadonlyMap<string, number>'.\n" ++
            "esm-consumer.ts(5,9): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "esm-consumer.ts(6,13): error TS2339: Property 'add' does not exist on type 'ReadonlySet<number>'.\n" ++
            "esm-consumer.ts(7,24): error TS2345: Argument of type 'string' is not assignable to parameter of type '{ value: number; }'.\n" ++
            "esm-consumer.ts(8,13): error TS2345: Argument of type 'string' is not assignable to parameter of type '{ id: number; }'.\n";
        inline for (.{
            .{ "tsconfig-commonjs.json", commonjs_collections_output },
            .{ "tsconfig-commonjs-no-checkjs.json", commonjs_collections_output },
            .{ "tsconfig-esm.json", esm_collections_output },
            .{ "tsconfig-esm-no-checkjs.json", esm_collections_output },
        }) |case| {
            const collections = b.addRunArtifact(home_tsc_exe);
            collections.setCwd(collections_dir);
            collections.clearEnvironment();
            collections.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            collections.expectStdOutEqual(case[1]);
            collections.expectStdErrEqual("");
            collections.expectExitCode(1);
            tsc_streams_step.dependOn(&collections.step);
        }

        // An explicit JS root and a two-hop JS import closure are admitted;
        // the unrelated sibling is not. JS checking is independent of
        // admission, and checkJs alone enables JavaScript sources.
        const closure_dir = b.path("packages/ts_cli/testdata/issue846-closure");
        const checked_closure_output =
            "leaf.js(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "root.js(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n";
        inline for (.{
            .{ "tsconfig.json", checked_closure_output },
            .{ "tsconfig-no-checkjs.json", "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" },
            .{ "tsconfig-implicit-checkjs.json", checked_closure_output },
        }) |case| {
            const closure = b.addRunArtifact(home_tsc_exe);
            closure.setCwd(closure_dir);
            closure.clearEnvironment();
            closure.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            closure.expectStdOutEqual(case[1]);
            closure.expectStdErrEqual("");
            closure.expectExitCode(1);
            tsc_streams_step.dependOn(&closure.step);
        }
        // A two-hop imported JavaScript owner supplies the importer's type
        // even when diagnostics in JavaScript are disabled.
        const transitive_revision_dir = b.path("packages/ts_cli/testdata/issue846-transitive-revision");
        inline for (.{ "tsconfig.json", "tsconfig-no-checkjs.json" }) |config_name| {
            const transitive_revision = b.addRunArtifact(home_tsc_exe);
            transitive_revision.setCwd(transitive_revision_dir);
            transitive_revision.clearEnvironment();
            transitive_revision.addArgs(&.{ "-p", config_name, "--pretty", "false" });
            transitive_revision.expectStdOutEqual("main.ts(3,7): error TS2322: Type 'number' is not assignable to type 'string'.\n");
            transitive_revision.expectStdErrEqual("");
            transitive_revision.expectExitCode(1);
            tsc_streams_step.dependOn(&transitive_revision.step);
        }
        // Removing every import edge does not retire a JavaScript file that
        // the project lists as an explicit root. TypeScript 5.7.3 still
        // reports the root's own checked-JS diagnostic.
        const root_only = b.addRunArtifact(home_tsc_exe);
        root_only.setCwd(closure_dir);
        root_only.clearEnvironment();
        root_only.addArgs(&.{ "-p", "tsconfig-root-only.json", "--pretty", "false" });
        root_only.expectStdOutEqual("root.js(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n");
        root_only.expectStdErrEqual("");
        root_only.expectExitCode(1);
        tsc_streams_step.dependOn(&root_only.step);
        const rejected_root_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-closure/root.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, rejected_root_path, '\\', '/');
        const rejected_config_root = b.addRunArtifact(home_tsc_exe);
        rejected_config_root.setCwd(closure_dir);
        rejected_config_root.clearEnvironment();
        rejected_config_root.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false", "--allowJs", "false", "--checkJs", "false" });
        rejected_config_root.expectStdOutEqual(b.fmt(
            "error TS6504: File '{s}' is a JavaScript file. Did you mean to enable the 'allowJs' option?\n" ++
                "  The file is in the program because:\n" ++
                "    Part of 'files' list in tsconfig.json\n",
            .{rejected_root_path},
        ));
        rejected_config_root.expectStdErrEqual("");
        rejected_config_root.expectExitCode(1);
        tsc_streams_step.dependOn(&rejected_config_root.step);
        const missing_root_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-closure/missing.ts") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, missing_root_path, '\\', '/');
        const missing_config_root = b.addRunArtifact(home_tsc_exe);
        missing_config_root.setCwd(closure_dir);
        missing_config_root.clearEnvironment();
        missing_config_root.addArgs(&.{ "-p", "tsconfig-missing-root.json", "--pretty", "false" });
        missing_config_root.expectStdOutEqual(b.fmt(
            "error TS6053: File '{s}' not found.\n" ++
                "  The file is in the program because:\n" ++
                "    Part of 'files' list in tsconfig.json\n",
            .{missing_root_path},
        ));
        missing_config_root.expectStdErrEqual("");
        missing_config_root.expectExitCode(1);
        tsc_streams_step.dependOn(&missing_config_root.step);
        const missing_positional_root = b.addRunArtifact(home_tsc_exe);
        missing_positional_root.setCwd(closure_dir);
        missing_positional_root.clearEnvironment();
        missing_positional_root.addArgs(&.{ "--ignoreConfig", "--pretty", "false", "--noEmit", "missing.ts" });
        missing_positional_root.expectStdOutEqual(
            "error TS6053: File 'missing.ts' not found.\n" ++
                "  The file is in the program because:\n" ++
                "    Root file specified for compilation\n",
        );
        missing_positional_root.expectStdErrEqual("");
        missing_positional_root.expectExitCode(2);
        tsc_streams_step.dependOn(&missing_positional_root.step);
        const mixed_rejected_roots = b.addRunArtifact(home_tsc_exe);
        mixed_rejected_roots.setCwd(closure_dir);
        mixed_rejected_roots.clearEnvironment();
        mixed_rejected_roots.addArgs(&.{ "-p", "tsconfig-missing-root.json", "--pretty", "false", "--allowJs", "false", "--checkJs", "false" });
        mixed_rejected_roots.expectStdOutEqual(b.fmt(
            "error TS6053: File '{s}' not found.\n" ++
                "  The file is in the program because:\n" ++
                "    Part of 'files' list in tsconfig.json\n" ++
                "error TS6504: File '{s}' is a JavaScript file. Did you mean to enable the 'allowJs' option?\n" ++
                "  The file is in the program because:\n" ++
                "    Part of 'files' list in tsconfig.json\n",
            .{ missing_root_path, rejected_root_path },
        ));
        mixed_rejected_roots.expectStdErrEqual("");
        mixed_rejected_roots.expectExitCode(1);
        tsc_streams_step.dependOn(&mixed_rejected_roots.step);
        const syntax_before_missing = b.addRunArtifact(home_tsc_exe);
        syntax_before_missing.setCwd(closure_dir);
        syntax_before_missing.clearEnvironment();
        syntax_before_missing.addArgs(&.{ "-p", "tsconfig-missing-root-syntax.json", "--pretty", "false" });
        syntax_before_missing.expectStdOutEqual("bad-syntax.ts(1,16): error TS1109: Expression expected.\n");
        syntax_before_missing.expectStdErrEqual("");
        syntax_before_missing.expectExitCode(1);
        tsc_streams_step.dependOn(&syntax_before_missing.step);
        const bridge_abs_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-closure/bridge.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, bridge_abs_path, '\\', '/');
        const closure_no_resolve = b.addRunArtifact(home_tsc_exe);
        closure_no_resolve.setCwd(closure_dir);
        closure_no_resolve.clearEnvironment();
        closure_no_resolve.addArgs(&.{ "-p", "tsconfig-no-resolve.json", "--pretty", "false" });
        closure_no_resolve.expectStdOutEqual(b.fmt(
            "main.ts(1,23): error TS7016: Could not find a declaration file for module './bridge.js'. '{s}' implicitly has an 'any' type.\n" ++
                "root.js(2,14): error TS2322: Type 'string' is not assignable to type 'number'.\n",
            .{bridge_abs_path},
        ));
        closure_no_resolve.expectStdErrEqual("");
        closure_no_resolve.expectExitCode(1);
        tsc_streams_step.dependOn(&closure_no_resolve.step);
        const widget_abs_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-closure/widget.jsx") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, widget_abs_path, '\\', '/');
        const closure_no_jsx = b.addRunArtifact(home_tsc_exe);
        closure_no_jsx.setCwd(closure_dir);
        closure_no_jsx.clearEnvironment();
        closure_no_jsx.addArgs(&.{ "-p", "tsconfig-no-jsx.json", "--pretty", "false" });
        closure_no_jsx.expectStdOutEqual(b.fmt(
            "jsx.ts(1,24): error TS6142: Module './widget.jsx' was resolved to '{s}', but '--jsx' is not set.\n",
            .{widget_abs_path},
        ));
        closure_no_jsx.expectStdErrEqual("");
        closure_no_jsx.expectExitCode(1);
        tsc_streams_step.dependOn(&closure_no_jsx.step);
        const jsx_without_allow_js = b.addRunArtifact(home_tsc_exe);
        jsx_without_allow_js.setCwd(closure_dir);
        jsx_without_allow_js.clearEnvironment();
        jsx_without_allow_js.addArgs(&.{ "-p", "tsconfig-jsx-no-allowjs.json", "--pretty", "false" });
        jsx_without_allow_js.expectStdOutEqual(b.fmt(
            "jsx.ts(1,24): error TS7016: Could not find a declaration file for module './widget.jsx'. '{s}' implicitly has an 'any' type.\n",
            .{widget_abs_path},
        ));
        jsx_without_allow_js.expectStdErrEqual("");
        jsx_without_allow_js.expectExitCode(1);
        tsc_streams_step.dependOn(&jsx_without_allow_js.step);
        inline for (.{ "tsconfig-checkjs-no-allowjs.json", "tsconfig-checkjs-no-allowjs-reversed.json" }) |config_name| {
            const conflicting_js_options = b.addRunArtifact(home_tsc_exe);
            conflicting_js_options.setCwd(closure_dir);
            conflicting_js_options.clearEnvironment();
            conflicting_js_options.addArgs(&.{ "-p", config_name, "--pretty", "false" });
            conflicting_js_options.expectStdOutEqual(b.fmt(
                "{s}(3,5): error TS5052: Option 'checkJs' cannot be specified without specifying option 'allowJs'.\n",
                .{config_name},
            ));
            conflicting_js_options.expectStdErrEqual("");
            conflicting_js_options.expectExitCode(1);
            tsc_streams_step.dependOn(&conflicting_js_options.step);
        }

        // A bare JavaScript package is untyped at the default node_modules
        // depth, but its whole CommonJS export is typed once admitted. The
        // equivalent relative import exercises the same source-owned type.
        const untyped_package_dir = b.path("packages/ts_cli/testdata/issue846-untyped-package");
        const package_index_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-untyped-package/node_modules/untyped-package/index.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, package_index_path, '\\', '/');
        const untyped_package = b.addRunArtifact(home_tsc_exe);
        untyped_package.setCwd(untyped_package_dir);
        untyped_package.clearEnvironment();
        untyped_package.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        untyped_package.expectStdOutEqual(b.fmt(
            "main.ts(1,19): error TS7016: Could not find a declaration file for module 'untyped-package'. '{s}' implicitly has an 'any' type.\n" ++
                "  Try `npm i --save-dev @types/untyped-package` if it exists or add a new declaration (.d.ts) file containing `declare module 'untyped-package';`\n",
            .{package_index_path},
        ));
        untyped_package.expectStdErrEqual("");
        untyped_package.expectExitCode(1);
        tsc_streams_step.dependOn(&untyped_package.step);
        inline for (.{
            .{ "tsconfig-depth-one.json", "main.ts(2,7)" },
            .{ "tsconfig-local.json", "consumer.ts(2,7)" },
        }) |case| {
            const admitted_package = b.addRunArtifact(home_tsc_exe);
            admitted_package.setCwd(untyped_package_dir);
            admitted_package.clearEnvironment();
            admitted_package.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            admitted_package.expectStdOutEqual(case[1] ++ ": error TS2322: Type 'number' is not assignable to type 'string'.\n");
            admitted_package.expectStdErrEqual("");
            admitted_package.expectExitCode(1);
            tsc_streams_step.dependOn(&admitted_package.step);
        }

        // Package-owned JavaScript is untyped until admitted, then its named
        // exports preserve both read and write types. ESM packages also
        // require TS1479 when imported from a Node16 CommonJS-format file;
        // an excluded JS implementation must report only TS7016.
        inline for (.{
            .{ "untyped-named", "named.ts", "index.js", "tsconfig-named-zero.json", "tsconfig-named-one.json", "tsconfig-named-one-no-checkjs.json", false },
            .{ "untyped-esm", "esm.ts", "index.mjs", "tsconfig-esm.json", "tsconfig-esm.json", "tsconfig-esm.json", true },
            .{ "untyped-esm-js", "esm-js.ts", "index.js", "tsconfig-esm-js.json", "tsconfig-esm-js.json", "tsconfig-esm-js.json", true },
        }) |case| {
            const package_name = case[0];
            const source_name = case[1];
            const package_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-untyped-package/node_modules/" ++ package_name ++ "/" ++ case[2]) catch @panic("OOM");
            if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, package_path, '\\', '/');

            const excluded = b.addRunArtifact(home_tsc_exe);
            excluded.setCwd(untyped_package_dir);
            excluded.clearEnvironment();
            excluded.addArgs(&.{ "-p", case[3], "--pretty", "false" });
            excluded.expectStdOutEqual(b.fmt(
                "{s}(1,21): error TS7016: Could not find a declaration file for module '{s}'. '{s}' implicitly has an 'any' type.\n" ++
                    "  Try `npm i --save-dev @types/{s}` if it exists or add a new declaration (.d.ts) file containing `declare module '{s}';`\n",
                .{ source_name, package_name, package_path, package_name, package_name },
            ));
            excluded.expectStdErrEqual("");
            excluded.expectExitCode(1);
            tsc_streams_step.dependOn(&excluded.step);

            inline for (.{ false, true }) |disable_check_js| {
                const admitted = b.addRunArtifact(home_tsc_exe);
                admitted.setCwd(untyped_package_dir);
                admitted.clearEnvironment();
                admitted.addArgs(&.{ "-p", case[if (disable_check_js) 5 else 4] });
                if (case[6]) admitted.addArgs(&.{ "--maxNodeModuleJsDepth", "1" });
                if (disable_check_js and case[6]) admitted.addArgs(&.{ "--checkJs", "false" });
                admitted.addArgs(&.{ "--pretty", "false" });
                const format_error = if (case[6]) b.fmt(
                    "{s}(1,21): error TS1479: The current file is a CommonJS module whose imports will produce 'require' calls; however, the referenced file is an ECMAScript module and cannot be imported with 'require'. Consider writing a dynamic 'import(\"{s}\")' call instead.\n" ++
                        "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{{ \"type\": \"module\" }}`.\n",
                    .{ source_name, package_name },
                ) else "";
                admitted.expectStdOutEqual(b.fmt(
                    "{s}{s}(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                        "{s}(5,1): error TS2322: Type 'string' is not assignable to type 'number'.\n",
                    .{ format_error, source_name, source_name },
                ));
                admitted.expectStdErrEqual("");
                admitted.expectExitCode(1);
                tsc_streams_step.dependOn(&admitted.step);
            }
        }

        // Identical admitted JS sources have different Node16 import formats
        // solely because of their package metadata. These are the exact
        // TypeScript 5.7.3 streams for both package.json type variants.
        const metadata_dir = b.path("packages/ts_cli/testdata/issue846-package-metadata");
        inline for (.{
            .{ "tsconfig-esm.json", "main-esm.ts", "main-esm.ts(1,21): error TS1479: The current file is a CommonJS module whose imports will produce 'require' calls; however, the referenced file is an ECMAScript module and cannot be imported with 'require'. Consider writing a dynamic 'import(\"pkg-esm\")' call instead.\n" ++
                "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{ \"type\": \"module\" }`.\n" },
            .{ "tsconfig-cjs.json", "main-cjs.ts", "" },
        }) |case| {
            const metadata_format = b.addRunArtifact(home_tsc_exe);
            metadata_format.setCwd(metadata_dir);
            metadata_format.clearEnvironment();
            metadata_format.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            metadata_format.expectStdOutEqual(case[2] ++ case[1] ++ "(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                case[1] ++ "(5,1): error TS2322: Type 'string' is not assignable to type 'number'.\n");
            metadata_format.expectStdErrEqual("");
            metadata_format.expectExitCode(1);
            tsc_streams_step.dependOn(&metadata_format.step);
        }

        const package_exports = b.addRunArtifact(home_tsc_exe);
        package_exports.setCwd(b.path("packages/ts_cli/testdata/issue846-package-exports"));
        package_exports.clearEnvironment();
        package_exports.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        package_exports.expectStdOutEqual("");
        package_exports.expectStdErrEqual("");
        package_exports.expectExitCode(0);
        tsc_streams_step.dependOn(&package_exports.step);
        const excluded_exports_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-package-exports/node_modules/pkg/number.cjs") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, excluded_exports_path, '\\', '/');
        const excluded_exports = b.addRunArtifact(home_tsc_exe);
        excluded_exports.setCwd(b.path("packages/ts_cli/testdata/issue846-package-exports"));
        excluded_exports.clearEnvironment();
        excluded_exports.addArgs(&.{ "-p", "tsconfig-depth-zero.json", "--pretty", "false" });
        excluded_exports.expectStdOutEqual(b.fmt(
            "main.ts(1,21): error TS7016: Could not find a declaration file for module 'pkg'. '{s}' implicitly has an 'any' type.\n" ++
                "  Try `npm i --save-dev @types/pkg` if it exists or add a new declaration (.d.ts) file containing `declare module 'pkg';`\n",
            .{excluded_exports_path},
        ));
        excluded_exports.expectStdErrEqual("");
        excluded_exports.expectExitCode(1);
        tsc_streams_step.dependOn(&excluded_exports.step);

        // The same admitted ESM owner reaches `import = require`, type-only
        // import declarations, and `typeof import(...)` through distinct
        // checker paths. Depth zero remains TS7016, with no phantom module
        // namespace members after recovery; admitted JS reports TS1471 or
        // TS1541/TS1542 and their exact TypeScript message chains.
        const untyped_esm_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-untyped-package/node_modules/untyped-esm/index.mjs") catch @panic("OOM");
        if (target.result.os.tag == .windows) std.mem.replaceScalar(u8, untyped_esm_path, '\\', '/');
        inline for (.{
            .{ "tsconfig-import-equals.json", "import-equals.ts", "(1,22)", "" },
            .{ "tsconfig-import-type.json", "import-type.ts", "(1,26)", "(3,37)" },
        }) |case| {
            const excluded = b.addRunArtifact(home_tsc_exe);
            excluded.setCwd(untyped_package_dir);
            excluded.clearEnvironment();
            excluded.addArgs(&.{ "-p", case[0], "--maxNodeModuleJsDepth", "0", "--pretty", "false" });
            const first_untyped = b.fmt(
                "{s}{s}: error TS7016: Could not find a declaration file for module 'untyped-esm'. '{s}' implicitly has an 'any' type.\n" ++
                    "  Try `npm i --save-dev @types/untyped-esm` if it exists or add a new declaration (.d.ts) file containing `declare module 'untyped-esm';`\n",
                .{ case[1], case[2], untyped_esm_path },
            );
            const second_untyped = if (case[3].len > 0) b.fmt(
                "{s}{s}: error TS7016: Could not find a declaration file for module 'untyped-esm'. '{s}' implicitly has an 'any' type.\n" ++
                    "  Try `npm i --save-dev @types/untyped-esm` if it exists or add a new declaration (.d.ts) file containing `declare module 'untyped-esm';`\n",
                .{ case[1], case[3], untyped_esm_path },
            ) else "";
            excluded.expectStdOutEqual(b.fmt("{s}{s}", .{ first_untyped, second_untyped }));
            excluded.expectStdErrEqual("");
            excluded.expectExitCode(1);
            tsc_streams_step.dependOn(&excluded.step);

            inline for (.{ false, true }) |disable_check_js| {
                const admitted = b.addRunArtifact(home_tsc_exe);
                admitted.setCwd(untyped_package_dir);
                admitted.clearEnvironment();
                admitted.addArgs(&.{ "-p", case[0] });
                if (disable_check_js) admitted.addArgs(&.{ "--checkJs", "false" });
                admitted.addArgs(&.{ "--pretty", "false" });
                const expected = if (case[3].len == 0)
                    "import-equals.ts(1,22): error TS1471: Module 'untyped-esm' cannot be imported using this construct. The specifier only resolves to an ES module, which cannot be imported with 'require'. Use an ECMAScript import instead.\n"
                else
                    "import-type.ts(1,26): error TS1541: Type-only import of an ECMAScript module from a CommonJS module must have a 'resolution-mode' attribute.\n" ++
                        "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{ \"type\": \"module\" }`.\n" ++
                        "import-type.ts(3,37): error TS1542: Type import of an ECMAScript module from a CommonJS module must have a 'resolution-mode' attribute.\n" ++
                        "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{ \"type\": \"module\" }`.\n";
                admitted.expectStdOutEqual(expected);
                admitted.expectStdErrEqual("");
                admitted.expectExitCode(1);
                tsc_streams_step.dependOn(&admitted.step);
            }
        }
        inline for (.{ .{ false, false }, .{ false, true }, .{ true, false } }) |mode| {
            const indexed_import_type = b.addRunArtifact(home_tsc_exe);
            indexed_import_type.setCwd(untyped_package_dir);
            indexed_import_type.clearEnvironment();
            indexed_import_type.addArgs(&.{ "-p", "tsconfig-import-type-indexed.json" });
            if (mode[0]) {
                indexed_import_type.addArgs(&.{ "--maxNodeModuleJsDepth", "0" });
            } else if (mode[1]) {
                indexed_import_type.addArgs(&.{ "--checkJs", "false" });
            }
            indexed_import_type.addArgs(&.{ "--pretty", "false" });
            const expected = if (mode[0]) b.fmt(
                "import-type-indexed.ts(1,26): error TS7016: Could not find a declaration file for module 'untyped-esm'. '{s}' implicitly has an 'any' type.\n" ++
                    "  Try `npm i --save-dev @types/untyped-esm` if it exists or add a new declaration (.d.ts) file containing `declare module 'untyped-esm';`\n" ++
                    "import-type-indexed.ts(3,34): error TS7016: Could not find a declaration file for module 'untyped-esm'. '{s}' implicitly has an 'any' type.\n" ++
                    "  Try `npm i --save-dev @types/untyped-esm` if it exists or add a new declaration (.d.ts) file containing `declare module 'untyped-esm';`\n",
                .{ untyped_esm_path, untyped_esm_path },
            ) else "import-type-indexed.ts(1,26): error TS1541: Type-only import of an ECMAScript module from a CommonJS module must have a 'resolution-mode' attribute.\n" ++
                "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{ \"type\": \"module\" }`.\n" ++
                "import-type-indexed.ts(3,34): error TS1542: Type import of an ECMAScript module from a CommonJS module must have a 'resolution-mode' attribute.\n" ++
                "  To convert this file to an ECMAScript module, change its file extension to '.mts' or create a local package.json file with `{ \"type\": \"module\" }`.\n";
            indexed_import_type.expectStdOutEqual(expected);
            indexed_import_type.expectStdErrEqual("");
            indexed_import_type.expectExitCode(1);
            tsc_streams_step.dependOn(&indexed_import_type.step);
        }

        // An explicitly listed JavaScript root is admitted even at the
        // default node_modules depth, while its imports are not. checkJs
        // alone implies allowJs, so it diagnoses both excluded requires.
        const explicit_depth_dir = b.path("packages/ts_cli/testdata/issue846-explicit-depth");
        const local_js_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-explicit-depth/node_modules/m1/local.js") catch @panic("OOM");
        const m2_js_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-explicit-depth/node_modules/m2/index.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) {
            std.mem.replaceScalar(u8, local_js_path, '\\', '/');
            std.mem.replaceScalar(u8, m2_js_path, '\\', '/');
        }
        const depth_one_output =
            "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(6,7): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{
            .{ "tsconfig.json", "", @as(u8, 0) },
            .{ "tsconfig-depth-one.json", depth_one_output, @as(u8, 1) },
            .{ "tsconfig-implicit-checkjs-depth-one.json", depth_one_output, @as(u8, 1) },
        }) |case| {
            const explicit_depth = b.addRunArtifact(home_tsc_exe);
            explicit_depth.setCwd(explicit_depth_dir);
            explicit_depth.clearEnvironment();
            explicit_depth.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            explicit_depth.expectStdOutEqual(case[1]);
            explicit_depth.expectStdErrEqual("");
            explicit_depth.expectExitCode(case[2]);
            tsc_streams_step.dependOn(&explicit_depth.step);
        }
        const implicit_checkjs_depth_zero = b.addRunArtifact(home_tsc_exe);
        implicit_checkjs_depth_zero.setCwd(explicit_depth_dir);
        implicit_checkjs_depth_zero.clearEnvironment();
        implicit_checkjs_depth_zero.addArgs(&.{ "-p", "tsconfig-implicit-checkjs.json", "--pretty", "false" });
        implicit_checkjs_depth_zero.expectStdOutEqual(b.fmt(
            "node_modules/m1/index.js(1,23): error TS7016: Could not find a declaration file for module './local'. '{s}' implicitly has an 'any' type.\n" ++
                "node_modules/m1/index.js(2,22): error TS7016: Could not find a declaration file for module 'm2'. '{s}' implicitly has an 'any' type.\n",
            .{ local_js_path, m2_js_path },
        ));
        implicit_checkjs_depth_zero.expectStdErrEqual("");
        implicit_checkjs_depth_zero.expectExitCode(1);
        tsc_streams_step.dependOn(&implicit_checkjs_depth_zero.step);

        // A second package hop is excluded until the depth reaches two.
        // Checked JS reports TS7016 at the current admission frontier;
        // once both hops enter the Program, its inferred value is typed.
        const transitive_depth_dir = b.path("packages/ts_cli/testdata/issue846-transitive-depth");
        const transitive_m1_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-transitive-depth/node_modules/m1/index.js") catch @panic("OOM");
        const transitive_m2_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-transitive-depth/node_modules/m2/index.js") catch @panic("OOM");
        const transitive_m3_path = b.root.joinString(b.allocator, "packages/ts_cli/testdata/issue846-transitive-depth/node_modules/m3/index.js") catch @panic("OOM");
        if (target.result.os.tag == .windows) {
            std.mem.replaceScalar(u8, transitive_m1_path, '\\', '/');
            std.mem.replaceScalar(u8, transitive_m2_path, '\\', '/');
            std.mem.replaceScalar(u8, transitive_m3_path, '\\', '/');
        }
        inline for (.{
            .{ "tsconfig.json", "node_modules/m1/index.js(1,22): error TS7016: Could not find a declaration file for module 'm2'. '{s}' implicitly has an 'any' type.\n", transitive_m2_path },
            .{ "tsconfig-depth-one.json", "node_modules/m2/index.js(1,22): error TS7016: Could not find a declaration file for module 'm3'. '{s}' implicitly has an 'any' type.\n", transitive_m3_path },
        }) |case| {
            const transitive_depth = b.addRunArtifact(home_tsc_exe);
            transitive_depth.setCwd(transitive_depth_dir);
            transitive_depth.clearEnvironment();
            transitive_depth.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            transitive_depth.expectStdOutEqual(b.fmt(case[1], .{case[2]}));
            transitive_depth.expectStdErrEqual("");
            transitive_depth.expectExitCode(1);
            tsc_streams_step.dependOn(&transitive_depth.step);
        }
        const transitive_depth_two = b.addRunArtifact(home_tsc_exe);
        transitive_depth_two.setCwd(transitive_depth_dir);
        transitive_depth_two.clearEnvironment();
        transitive_depth_two.addArgs(&.{ "-p", "tsconfig-depth-two.json", "--pretty", "false" });
        transitive_depth_two.expectStdOutEqual("main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n");
        transitive_depth_two.expectStdErrEqual("");
        transitive_depth_two.expectExitCode(1);
        tsc_streams_step.dependOn(&transitive_depth_two.step);

        // With only the TypeScript consumer as a root, the first admitted
        // package itself uses a depth level. The frontier moves one hop
        // later than in the explicit-JavaScript-root controls above.
        inline for (.{
            .{ "0", "main.ts(1,23): error TS7016: Could not find a declaration file for module 'm1'. '{s}' implicitly has an 'any' type.\n", transitive_m1_path },
            .{ "1", "node_modules/m1/index.js(1,22): error TS7016: Could not find a declaration file for module 'm2'. '{s}' implicitly has an 'any' type.\n", transitive_m2_path },
            .{ "2", "node_modules/m2/index.js(1,22): error TS7016: Could not find a declaration file for module 'm3'. '{s}' implicitly has an 'any' type.\n", transitive_m3_path },
        }) |case| {
            const transitive_import_only = b.addRunArtifact(home_tsc_exe);
            transitive_import_only.setCwd(transitive_depth_dir);
            transitive_import_only.clearEnvironment();
            transitive_import_only.addArgs(&.{ "-p", "tsconfig-import-only.json", "--pretty", "false", "--maxNodeModuleJsDepth", case[0] });
            transitive_import_only.expectStdOutEqual(b.fmt(case[1], .{case[2]}));
            transitive_import_only.expectStdErrEqual("");
            transitive_import_only.expectExitCode(1);
            tsc_streams_step.dependOn(&transitive_import_only.step);
        }
        const transitive_import_only_three = b.addRunArtifact(home_tsc_exe);
        transitive_import_only_three.setCwd(transitive_depth_dir);
        transitive_import_only_three.clearEnvironment();
        transitive_import_only_three.addArgs(&.{ "-p", "tsconfig-import-only.json", "--pretty", "false", "--maxNodeModuleJsDepth", "3" });
        transitive_import_only_three.expectStdOutEqual("main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n");
        transitive_import_only_three.expectStdErrEqual("");
        transitive_import_only_three.expectExitCode(1);
        tsc_streams_step.dependOn(&transitive_import_only_three.step);

        // Disabling owner-side JS diagnostics must not disable inference
        // from admitted JS. A TS importer still gets TS7016 at depth zero;
        // deeper partial chains are silent until the value is fully typed.
        inline for (.{
            .{ "0", b.fmt("main.ts(1,23): error TS7016: Could not find a declaration file for module 'm1'. '{s}' implicitly has an 'any' type.\n", .{transitive_m1_path}), @as(u8, 1) },
            .{ "1", "", @as(u8, 0) },
            .{ "2", "", @as(u8, 0) },
            .{ "3", "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n", @as(u8, 1) },
        }) |case| {
            const transitive_without_check_js = b.addRunArtifact(home_tsc_exe);
            transitive_without_check_js.setCwd(transitive_depth_dir);
            transitive_without_check_js.clearEnvironment();
            transitive_without_check_js.addArgs(&.{ "-p", "tsconfig-import-only.json", "--pretty", "false", "--allowJs", "true", "--checkJs", "false", "--maxNodeModuleJsDepth", case[0] });
            transitive_without_check_js.expectStdOutEqual(case[1]);
            transitive_without_check_js.expectStdErrEqual("");
            transitive_without_check_js.expectExitCode(case[2]);
            tsc_streams_step.dependOn(&transitive_without_check_js.step);
        }

        // JSDoc function templates must retain their source-owned type
        // parameters and constraints across the import boundary. Disabling
        // checkJs removes only the owner-side error, not importer typing.
        const generic_functions_dir = b.path("packages/ts_cli/testdata/issue846-generic-functions");
        const generic_consumer_output =
            "main.ts(5,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(6,35): error TS2345: Argument of type 'boolean' is not assignable to parameter of type 'string | number'.\n" ++
            "main.ts(8,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(10,1): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(11,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(12,7): error TS2322: Type 'string' is not assignable to type 'number'.\n";
        inline for (.{ true, false }) |generic_check_js| {
            const generic_functions = b.addRunArtifact(home_tsc_exe);
            generic_functions.setCwd(generic_functions_dir);
            generic_functions.clearEnvironment();
            generic_functions.addArgs(&.{ "-p", if (generic_check_js) "tsconfig.json" else "tsconfig-no-checkjs.json", "--pretty", "false" });
            generic_functions.expectStdOutEqual(generic_consumer_output ++ if (generic_check_js)
                "owner.js(20,14): error TS2322: Type 'string' is not assignable to type 'number'.\n"
            else
                "");
            generic_functions.expectStdErrEqual("");
            generic_functions.expectExitCode(1);
            tsc_streams_step.dependOn(&generic_functions.step);
        }

        // Two snapshots of an inferred JSDoc-generic return have opposite
        // importer errors. Program/LSP tests edit one logical owner path
        // between these bodies and verify diagnostic republication.
        const generic_revision_dir = b.path("packages/ts_cli/testdata/issue846-generic-revision");
        inline for (.{
            .{ "tsconfig-direct.json", "main-direct.ts(4,7): error TS2322: Type 'string' is not assignable to type 'string[]'.\n" },
            .{ "tsconfig-array.json", "main-array.ts(3,7): error TS2322: Type 'string[]' is not assignable to type 'string'.\n" },
        }) |case| {
            const generic_revision = b.addRunArtifact(home_tsc_exe);
            generic_revision.setCwd(generic_revision_dir);
            generic_revision.clearEnvironment();
            generic_revision.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            generic_revision.expectStdOutEqual(case[1]);
            generic_revision.expectStdErrEqual("");
            generic_revision.expectExitCode(1);
            tsc_streams_step.dependOn(&generic_revision.step);
        }

        // Optional and rest JSDoc parameters keep their arity and argument
        // types in admitted JavaScript imports, even with checkJs disabled.
        const function_parameters_dir = b.path("packages/ts_cli/testdata/issue846-function-parameters");
        const function_parameters_output =
            "main.ts(5,1): error TS2554: Expected 1-2 arguments, but got 0.\n" ++
            "main.ts(6,10): error TS2345: Argument of type 'number' is not assignable to parameter of type 'string'.\n" ++
            "main.ts(7,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(9,14): error TS2345: Argument of type 'number' is not assignable to parameter of type 'string'.\n" ++
            "main.ts(10,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(11,16): error TS2554: Expected 1-2 arguments, but got 3.\n";
        inline for (.{ "tsconfig.json", "tsconfig-no-checkjs.json" }) |config| {
            const function_parameters = b.addRunArtifact(home_tsc_exe);
            function_parameters.setCwd(function_parameters_dir);
            function_parameters.clearEnvironment();
            function_parameters.addArgs(&.{ "-p", config, "--pretty", "false" });
            function_parameters.expectStdOutEqual(function_parameters_output);
            function_parameters.expectStdErrEqual("");
            function_parameters.expectExitCode(1);
            tsc_streams_step.dependOn(&function_parameters.step);
        }

        // The implementation's broad JSDoc signature is not callable from an
        // importer. Both checkJs modes expose the two public overloads, their
        // source parameter names, and the same TS2769 chain as tsc 5.7.3.
        const jsdoc_overload_dir = b.path("packages/ts_cli/testdata/issue846-jsdoc-overload");
        const jsdoc_overload_output =
            "main.ts(5,9): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(value: string): string', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'string'.\n" ++
            "  Overload 2 of 2, '(value: number): number', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'number'.\n" ++
            "main.ts(6,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{ "tsconfig.json", "tsconfig-no-checkjs.json" }) |config| {
            const jsdoc_overload = b.addRunArtifact(home_tsc_exe);
            jsdoc_overload.setCwd(jsdoc_overload_dir);
            jsdoc_overload.clearEnvironment();
            jsdoc_overload.addArgs(&.{ "-p", config, "--pretty", "false" });
            jsdoc_overload.expectStdOutEqual(jsdoc_overload_output);
            jsdoc_overload.expectStdErrEqual("");
            jsdoc_overload.expectExitCode(1);
            tsc_streams_step.dependOn(&jsdoc_overload.step);
        }
        // TypeScript also accepts separate adjacent blocks for each overload
        // and the implementation. Their order and public-only call surface
        // must survive the owner-to-importer transfer in both checkJs modes.
        const adjacent_overload_output =
            "adjacent-main.ts(5,9): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(value: string): string', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'string'.\n" ++
            "  Overload 2 of 2, '(value: number): number', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'number'.\n" ++
            "adjacent-main.ts(6,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "adjacent-main.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{ "tsconfig-adjacent.json", "tsconfig-adjacent-no-checkjs.json" }) |config| {
            const adjacent_overload = b.addRunArtifact(home_tsc_exe);
            adjacent_overload.setCwd(jsdoc_overload_dir);
            adjacent_overload.clearEnvironment();
            adjacent_overload.addArgs(&.{ "-p", config, "--pretty", "false" });
            adjacent_overload.expectStdOutEqual(adjacent_overload_output);
            adjacent_overload.expectStdErrEqual("");
            adjacent_overload.expectExitCode(1);
            tsc_streams_step.dependOn(&adjacent_overload.step);
        }

        // A generic JSDoc overload belongs to its public signature, not the
        // implementation. TypeScript 5.7.3 infers T from the array argument
        // under both checkJs modes and retains the non-generic alternative.
        const generic_overload_output =
            "generic-main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "generic-main.ts(6,7): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(value: unknown[]): unknown', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'unknown[]'.\n" ++
            "  Overload 2 of 2, '(value: string): string', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'string'.\n";
        inline for (.{ "tsconfig-generic.json", "tsconfig-generic-no-checkjs.json" }) |config| {
            const generic_overload = b.addRunArtifact(home_tsc_exe);
            generic_overload.setCwd(jsdoc_overload_dir);
            generic_overload.clearEnvironment();
            generic_overload.addArgs(&.{ "-p", config, "--pretty", "false" });
            generic_overload.expectStdOutEqual(generic_overload_output);
            generic_overload.expectStdErrEqual("");
            generic_overload.expectExitCode(1);
            tsc_streams_step.dependOn(&generic_overload.step);
        }

        // Separate JSDoc blocks each own an independent generic parameter.
        // A constraint failure must reject the second public overload while
        // retaining both candidates in TypeScript's TS2769 diagnostic.
        const adjacent_generic_overload_output =
            "adjacent-generic-main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "adjacent-generic-main.ts(6,8): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(value: unknown[]): unknown', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'unknown[]'.\n" ++
            "  Overload 2 of 2, '(value: string): string', gave the following error.\n" ++
            "    Argument of type 'boolean' is not assignable to parameter of type 'string'.\n";
        inline for (.{ "tsconfig-adjacent-generic.json", "tsconfig-adjacent-generic-no-checkjs.json" }) |config| {
            const adjacent_generic_overload = b.addRunArtifact(home_tsc_exe);
            adjacent_generic_overload.setCwd(jsdoc_overload_dir);
            adjacent_generic_overload.clearEnvironment();
            adjacent_generic_overload.addArgs(&.{ "-p", config, "--pretty", "false" });
            adjacent_generic_overload.expectStdOutEqual(adjacent_generic_overload_output);
            adjacent_generic_overload.expectStdErrEqual("");
            adjacent_generic_overload.expectExitCode(1);
            tsc_streams_step.dependOn(&adjacent_generic_overload.step);
        }

        // Callback methods on imported readonly and mutable arrays accept
        // TypeScript's optional thisArg but still reject a third argument.
        const array_thisarg_dir = b.path("packages/ts_cli/testdata/issue846-array-thisarg");
        inline for (.{ "tsconfig.json", "tsconfig-no-checkjs.json" }) |config_name| {
            const array_thisarg = b.addRunArtifact(home_tsc_exe);
            array_thisarg.setCwd(array_thisarg_dir);
            array_thisarg.clearEnvironment();
            array_thisarg.addArgs(&.{ "-p", config_name, "--pretty", "false" });
            array_thisarg.expectStdOutEqual(
                "main.ts(17,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                    "main.ts(18,50): error TS2554: Expected 1-2 arguments, but got 3.\n",
            );
            array_thisarg.expectStdErrEqual("");
            array_thisarg.expectExitCode(1);
            tsc_streams_step.dependOn(&array_thisarg.step);
        }

        // A checked JavaScript default expression must retain its source-owned
        // object shape through direct and re-exported import closure routes.
        const default_closure_dir = b.path("packages/ts_cli/testdata/issue846-default-closure");
        const default_closure_output =
            "main.ts(6,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(7,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(8,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(9,1): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{
            .{ "tsconfig.json", default_closure_output },
            .{ "tsconfig-no-checkjs.json", default_closure_output },
            .{ "tsconfig-direct.json", "direct.ts(3,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                "direct.ts(4,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" },
        }) |case| {
            const default_closure = b.addRunArtifact(home_tsc_exe);
            default_closure.setCwd(default_closure_dir);
            default_closure.clearEnvironment();
            default_closure.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            default_closure.expectStdOutEqual(case[1]);
            default_closure.expectStdErrEqual("");
            default_closure.expectExitCode(1);
            tsc_streams_step.dependOn(&default_closure.step);
        }

        // An anonymous checked-JS default class retains its JSDoc method
        // parameter through direct and re-exported imports. Exact tsc 5.7.3
        // diagnostics hold with either owner diagnostic mode.
        const default_class_dir = b.path("packages/ts_cli/testdata/issue846-default-class");
        const default_class_output =
            "main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(6,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(7,9): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        const default_class_direct_output =
            "direct.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "direct.ts(6,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "direct.ts(7,9): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        inline for (.{
            .{ "tsconfig.json", default_class_output },
            .{ "tsconfig-no-checkjs.json", default_class_output },
            .{ "tsconfig-direct.json", default_class_direct_output },
        }) |case| {
            const default_class = b.addRunArtifact(home_tsc_exe);
            default_class.setCwd(default_class_dir);
            default_class.clearEnvironment();
            default_class.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            default_class.expectStdOutEqual(case[1]);
            default_class.expectStdErrEqual("");
            default_class.expectExitCode(1);
            tsc_streams_step.dependOn(&default_class.step);
        }
        // JSDoc attached before an anonymous default function's `export`
        // declaration must type its parameter and flow through importers.
        // Direct, re-exported, explicit-root, implicit-checkJs, and unchecked
        // owner modes are exact TypeScript 5.7.3 CLI controls.
        const default_function_dir = b.path("packages/ts_cli/testdata/issue846-default-function");
        const default_function_output =
            "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(5,8): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        const default_function_direct_output =
            "direct.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "direct.ts(5,8): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        inline for (.{
            .{ "tsconfig.json", default_function_output },
            .{ "tsconfig-no-checkjs.json", default_function_output },
            .{ "tsconfig-checkjs-only.json", default_function_output },
            .{ "tsconfig-explicit.json", default_function_output },
            .{ "tsconfig-direct.json", default_function_direct_output },
        }) |case| {
            const default_function = b.addRunArtifact(home_tsc_exe);
            default_function.setCwd(default_function_dir);
            default_function.clearEnvironment();
            default_function.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            default_function.expectStdOutEqual(case[1]);
            default_function.expectStdErrEqual("");
            default_function.expectExitCode(1);
            tsc_streams_step.dependOn(&default_function.step);
        }
        // The #959 contextual-overload oracle pins the complete TypeScript
        // 5.7.3 chain, its call-site anchor, and the callback-body errors.
        const overload_context_dir = b.path("packages/ts_cli/testdata/issue959-overload-context");
        const overload_context_output =
            "main.ts(9,1): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(point: [(number | undefined)?], tag: \"numeric\"): boolean', gave the following error.\n" ++
            "    Argument of type '\"text\"' is not assignable to parameter of type '\"numeric\"'.\n" ++
            "  Overload 2 of 2, '(point: [(string | undefined)?], tag: \"text\"): boolean', gave the following error.\n" ++
            "    Type 'number | undefined' is not assignable to type 'string | undefined'.\n" ++
            "      Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(9,17): error TS18048: 'y' is possibly 'undefined'.\n" ++
            "main.ts(9,19): error TS2339: Property 'length' does not exist on type 'number'.\n";
        const overload_context = b.addRunArtifact(home_tsc_exe);
        overload_context.setCwd(overload_context_dir);
        overload_context.clearEnvironment();
        overload_context.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        overload_context.expectStdOutEqual(overload_context_output);
        overload_context.expectStdErrEqual("");
        overload_context.expectExitCode(1);
        tsc_streams_step.dependOn(&overload_context.step);
        // If overload candidates reject different argument spans, the
        // diagnostic belongs to the call even when each mismatch is direct.
        const different_arguments_output =
            "different-arguments.ts(4,1): error TS2769: No overload matches this call.\n" ++
            "  Overload 1 of 2, '(value: number, mode: \"number\"): void', gave the following error.\n" ++
            "    Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "  Overload 2 of 2, '(value: string, mode: \"string\"): void', gave the following error.\n" ++
            "    Argument of type '\"number\"' is not assignable to parameter of type '\"string\"'.\n";
        const different_arguments = b.addRunArtifact(home_tsc_exe);
        different_arguments.setCwd(overload_context_dir);
        different_arguments.clearEnvironment();
        different_arguments.addArgs(&.{ "-p", "tsconfig-different-arguments.json", "--pretty", "false" });
        different_arguments.expectStdOutEqual(different_arguments_output);
        different_arguments.expectStdErrEqual("");
        different_arguments.expectExitCode(1);
        tsc_streams_step.dependOn(&different_arguments.step);
        // Readonly array members remain distinct from mutable Array after
        // importing a checked-JS owner or a local declaration. All outputs
        // are pinned to TypeScript 5.7.3.
        const readonly_array_dir = b.path("packages/ts_cli/testdata/issue846-readonly-array");
        const readonly_import_output =
            "main.ts(4,1): error TS2542: Index signature in type 'readonly number[]' only permits reading.\n" ++
            "main.ts(5,16): error TS2339: Property 'push' does not exist on type 'readonly number[]'.\n" ++
            "main.ts(6,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(7,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(8,13): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        const readonly_local_output =
            "local.ts(2,16): error TS2339: Property 'push' does not exist on type 'readonly number[]'.\n" ++
            "local.ts(3,1): error TS2542: Index signature in type 'readonly number[]' only permits reading.\n" ++
            "local.ts(4,7): error TS2322: Type '\"push\"' is not assignable to type 'keyof readonly number[]'.\n";
        const readonly_augmentation_output =
            "augmentation.ts(11,56): error TS2339: Property 'firstOrUndefined' does not exist on type 'number[]'.\n" ++
            "augmentation.ts(12,16): error TS2339: Property 'push' does not exist on type 'readonly number[]'.\n";
        const readonly_callback_output =
            "callback.ts(3,9): error TS2339: Property 'push' does not exist on type 'readonly number[]'.\n" ++
            "callback.ts(4,9): error TS4104: The type 'readonly number[]' is 'readonly' and cannot be assigned to the mutable type 'number[]'.\n";
        const readonly_entries_output =
            "entries.ts(6,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "entries.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "entries.ts(12,7): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        const readonly_concat_output =
            "concat.ts(5,7): error TS2322: Type 'number[]' is not assignable to type 'string[]'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n" ++
            "concat.ts(6,31): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "concat.ts(6,34): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "concat.ts(11,7): error TS2322: Type 'NumericIndex' is not assignable to type 'StringIndex'.\n" ++
            "  'number' index signatures are incompatible.\n" ++
            "    Type 'number' is not assignable to type 'string'.\n";
        const readonly_flat_map_output =
            "flat-map.ts(12,7): error TS2322: Type 'number[]' is not assignable to type 'string[]'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n";
        const readonly_flat_map_this_output =
            "flat-map-this.ts(6,9): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "flat-map-this.ts(31,6): error TS2322: Type 'string' is not assignable to type 'number'.\n";
        const readonly_generic_scope_output =
            "generic-scope.ts(9,7): error TS2322: Type 'number[]' is not assignable to type 'string[]'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n";
        const readonly_predicate_output =
            "predicate.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "predicate.ts(8,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "predicate.ts(11,7): error TS2322: Type 'string | number' is not assignable to type 'number'.\n" ++
            "  Type 'string' is not assignable to type 'number'.\n";
        const readonly_every_predicate_output =
            "every-predicate.ts(7,9): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "every-predicate.ts(13,9): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "every-predicate.ts(18,9): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "every-predicate.ts(23,9): error TS2322: Type 'string | number' is not assignable to type 'number'.\n" ++
            "  Type 'string' is not assignable to type 'number'.\n";
        const readonly_predicate_search_output =
            "predicate-search.ts(16,7): error TS2322: Type 'number | undefined' is not assignable to type 'string | undefined'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n" ++
            "predicate-search.ts(17,7): error TS2322: Type 'number | undefined' is not assignable to type 'string | undefined'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n" ++
            "predicate-search.ts(18,7): error TS2322: Type 'number | undefined' is not assignable to type 'string | undefined'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n" ++
            "predicate-search.ts(19,7): error TS2322: Type 'number | undefined' is not assignable to type 'string | undefined'.\n" ++
            "  Type 'number' is not assignable to type 'string'.\n" ++
            "predicate-search.ts(20,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "predicate-search.ts(22,7): error TS2322: Type 'string | number | undefined' is not assignable to type 'number | undefined'.\n" ++
            "  Type 'string' is not assignable to type 'number'.\n" ++
            "predicate-search.ts(28,7): error TS2322: Type 'number | undefined' is not assignable to type 'number'.\n" ++
            "  Type 'undefined' is not assignable to type 'number'.\n";
        inline for (.{
            .{ "tsconfig.json", readonly_import_output },
            .{ "tsconfig-no-checkjs.json", readonly_import_output },
            .{ "tsconfig-local.json", readonly_local_output },
            .{ "tsconfig-augmentation.json", readonly_augmentation_output },
            .{ "tsconfig-callback.json", readonly_callback_output },
            .{ "tsconfig-entries.json", readonly_entries_output },
            .{ "tsconfig-concat.json", readonly_concat_output },
            .{ "tsconfig-flat-map.json", readonly_flat_map_output },
            .{ "tsconfig-flat-map-no-checkjs.json", readonly_flat_map_output },
            .{ "tsconfig-flat-map-this.json", readonly_flat_map_this_output },
            .{ "tsconfig-flat-map-this-no-checkjs.json", readonly_flat_map_this_output },
            .{ "tsconfig-generic-scope.json", readonly_generic_scope_output },
            .{ "tsconfig-generic-scope-no-checkjs.json", readonly_generic_scope_output },
            .{ "tsconfig-predicate.json", readonly_predicate_output },
            .{ "tsconfig-predicate-no-checkjs.json", readonly_predicate_output },
            .{ "tsconfig-every-predicate.json", readonly_every_predicate_output },
            .{ "tsconfig-every-predicate-no-checkjs.json", readonly_every_predicate_output },
            .{ "tsconfig-predicate-search.json", readonly_predicate_search_output },
            .{ "tsconfig-predicate-search-no-checkjs.json", readonly_predicate_search_output },
        }) |case| {
            const readonly_array = b.addRunArtifact(home_tsc_exe);
            readonly_array.setCwd(readonly_array_dir);
            readonly_array.clearEnvironment();
            readonly_array.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            readonly_array.expectStdOutEqual(case[1]);
            readonly_array.expectStdErrEqual("");
            readonly_array.expectExitCode(1);
            tsc_streams_step.dependOn(&readonly_array.step);
        }
        const readonly_surface = b.addRunArtifact(home_tsc_exe);
        readonly_surface.setCwd(readonly_array_dir);
        readonly_surface.clearEnvironment();
        readonly_surface.addArgs(&.{ "-p", "tsconfig-surface.json", "--pretty", "false" });
        readonly_surface.expectStdOutEqual(
            "surface.ts(13,24): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
                "surface.ts(14,32): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
                "surface.ts(15,7): error TS2322: Type 'number[]' is not assignable to type 'string'.\n",
        );
        readonly_surface.expectStdErrEqual("");
        readonly_surface.expectExitCode(1);
        tsc_streams_step.dependOn(&readonly_surface.step);

        // A typedef-backed checked-JS object must transfer its resolved
        // union and optional-member types into the TypeScript importer.
        // Owner diagnostics can be on or off without losing the shape.
        const typed_owners_dir = b.path("packages/ts_cli/testdata/issue846-typed-owners");
        const union_owner_output =
            "union-consumer.ts(3,1): error TS2322: Type 'boolean' is not assignable to type 'string | number'.\n" ++
            "union-consumer.ts(4,1): error TS2322: Type 'false' is not assignable to type 'string | number | undefined'.\n" ++
            "union-consumer.ts(5,7): error TS2322: Type 'string | number' is not assignable to type 'boolean'.\n" ++
            "  Type 'string' is not assignable to type 'boolean'.\n" ++
            "union-consumer.ts(6,7): error TS2322: Type 'string | number | undefined' is not assignable to type 'number'.\n" ++
            "  Type 'undefined' is not assignable to type 'number'.\n";
        inline for (.{ "tsconfig-union.json", "tsconfig-union-no-checkjs.json" }) |config| {
            const typed_union = b.addRunArtifact(home_tsc_exe);
            typed_union.setCwd(typed_owners_dir);
            typed_union.clearEnvironment();
            typed_union.addArgs(&.{ "-p", config, "--pretty", "false" });
            typed_union.expectStdOutEqual(union_owner_output);
            typed_union.expectStdErrEqual("");
            typed_union.expectExitCode(1);
            tsc_streams_step.dependOn(&typed_union.step);
        }

        // Checked JS class methods retain JSDoc parameter types and inferred
        // results after crossing the class-schema import boundary.
        const class_owner_output =
            "class-consumer.ts(4,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "class-consumer.ts(5,13): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "class-consumer.ts(6,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "class-consumer.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{ true, false }) |class_check_js| {
            const typed_class = b.addRunArtifact(home_tsc_exe);
            typed_class.setCwd(typed_owners_dir);
            typed_class.clearEnvironment();
            typed_class.addArgs(&.{ "-p", "tsconfig-class.json", "--pretty", "false", "--checkJs", if (class_check_js) "true" else "false" });
            typed_class.expectStdOutEqual(class_owner_output);
            typed_class.expectStdErrEqual("");
            typed_class.expectExitCode(1);
            tsc_streams_step.dependOn(&typed_class.step);
        }

        // The alternate owner gives the same class a string signature. It is
        // also the second state in the Program/LSP source-revision tests.
        const class_string_output =
            "class-consumer-string.ts(4,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "class-consumer-string.ts(4,35): error TS2345: Argument of type 'number' is not assignable to parameter of type 'string'.\n";
        inline for (.{ true, false }) |class_check_js| {
            const typed_class = b.addRunArtifact(home_tsc_exe);
            typed_class.setCwd(typed_owners_dir);
            typed_class.clearEnvironment();
            typed_class.addArgs(&.{ "-p", "tsconfig-class-string.json", "--pretty", "false", "--checkJs", if (class_check_js) "true" else "false" });
            typed_class.expectStdOutEqual(class_string_output);
            typed_class.expectStdErrEqual("");
            typed_class.expectExitCode(1);
            tsc_streams_step.dependOn(&typed_class.step);
        }

        const static_class_output =
            "static-consumer.ts(3,16): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
            "static-consumer.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "static-consumer.ts(5,1): error TS2322: Type 'number' is not assignable to type 'boolean'.\n";
        inline for (.{ true, false }) |class_check_js| {
            const typed_static = b.addRunArtifact(home_tsc_exe);
            typed_static.setCwd(typed_owners_dir);
            typed_static.clearEnvironment();
            typed_static.addArgs(&.{ "-p", "tsconfig-static.json", "--pretty", "false", "--checkJs", if (class_check_js) "true" else "false" });
            typed_static.expectStdOutEqual(static_class_output);
            typed_static.expectStdErrEqual("");
            typed_static.expectExitCode(1);
            tsc_streams_step.dependOn(&typed_static.step);
        }

        // JSDoc object members imported from checked JS keep readonly and
        // optional write constraints. The local control pins the same
        // diagnostic rule without module-resolution involvement.
        const object_constraints_dir = b.path("packages/ts_cli/testdata/issue846-object-constraints");
        const imported_object_constraints = b.addRunArtifact(home_tsc_exe);
        imported_object_constraints.setCwd(object_constraints_dir);
        imported_object_constraints.clearEnvironment();
        imported_object_constraints.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        imported_object_constraints.expectStdOutEqual(
            "main.ts(4,8): error TS2540: Cannot assign to 'id' because it is a read-only property.\n" ++
                "main.ts(5,1): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                "main.ts(6,1): error TS2322: Type '\"bad\"' is not assignable to type 'boolean | undefined'.\n" ++
                "main.ts(7,7): error TS2322: Type 'boolean | undefined' is not assignable to type 'boolean'.\n" ++
                "  Type 'undefined' is not assignable to type 'boolean'.\n" ++
                "main.ts(8,8): error TS2339: Property 'extra' does not exist on type '{ readonly id: number; label: string; optional?: boolean | undefined; }'.\n",
        );
        imported_object_constraints.expectStdErrEqual("");
        imported_object_constraints.expectExitCode(1);
        tsc_streams_step.dependOn(&imported_object_constraints.step);
        const nested_constraints_dir = b.path("packages/ts_cli/testdata/issue846-nested-constraints");
        const nested_constraints_output =
            "main.ts(4,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
            "main.ts(6,7): error TS2322: Type 'number' is not assignable to type 'boolean'.\n" ++
            "main.ts(7,13): error TS2540: Cannot assign to 'name' because it is a read-only property.\n" ++
            "main.ts(11,18): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n";
        inline for (.{ "true", "false" }) |check_js_flag| {
            const nested_constraints = b.addRunArtifact(home_tsc_exe);
            nested_constraints.setCwd(nested_constraints_dir);
            nested_constraints.clearEnvironment();
            nested_constraints.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false", "--checkJs", check_js_flag });
            nested_constraints.expectStdOutEqual(nested_constraints_output);
            nested_constraints.expectStdErrEqual("");
            nested_constraints.expectExitCode(1);
            tsc_streams_step.dependOn(&nested_constraints.step);
        }
        const local_object_constraints = b.addRunArtifact(home_tsc_exe);
        local_object_constraints.setCwd(object_constraints_dir);
        local_object_constraints.clearEnvironment();
        local_object_constraints.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "local-matrix.ts" });
        local_object_constraints.expectStdOutEqual(
            "local-matrix.ts(2,1): error TS2322: Type '\"bad\"' is not assignable to type 'boolean | undefined'.\n" ++
                "local-matrix.ts(3,1): error TS2322: Type '1' is not assignable to type 'boolean | undefined'.\n" ++
                "local-matrix.ts(4,1): error TS2322: Type 'null' is not assignable to type 'boolean | undefined'.\n" ++
                "local-matrix.ts(7,1): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
                "local-matrix.ts(8,1): error TS2322: Type 'boolean' is not assignable to type 'number'.\n" ++
                "local-matrix.ts(9,1): error TS2322: Type 'null' is not assignable to type 'number | undefined'.\n" ++
                "local-matrix.ts(12,1): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
                "local-matrix.ts(13,1): error TS2322: Type 'boolean' is not assignable to type 'string'.\n" ++
                "local-matrix.ts(14,1): error TS2322: Type 'null' is not assignable to type 'string | undefined'.\n",
        );
        local_object_constraints.expectStdErrEqual("");
        local_object_constraints.expectExitCode(1);
        tsc_streams_step.dependOn(&local_object_constraints.step);

        // Checked CommonJS exports preserve the source owner's inferred
        // collection arguments in the TypeScript consumer. The other export
        // shapes are controls for the same whole-export admission path.
        const whole_export_consumer_output =
            \\main.ts(6,7): error TS2322: Type 'string' is not assignable to type 'number'.
            \\main.ts(7,7): error TS2322: Type 'number' is not assignable to type 'string'.
            \\main.ts(8,7): error TS2322: Type 'number' is not assignable to type 'string'.
            \\main.ts(9,11): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.
            \\main.ts(10,11): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.
            \\main.ts(11,21): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.
            \\
        ;
        inline for (.{
            .{ "tsconfig.json", whole_export_consumer_output ++ "map.js(2,29): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" },
            .{ "tsconfig-no-checkjs.json", whole_export_consumer_output },
            .{ "tsconfig-named-no-checkjs.json", "named-consumer.ts(2,11): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" },
            .{ "tsconfig-function-exports.json", "function-consumer.ts(3,8): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
                "function-consumer.ts(4,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" ++
                "function-consumer.ts(5,9): error TS2345: Argument of type 'string' is not assignable to parameter of type 'number'.\n" ++
                "function-consumer.ts(6,7): error TS2322: Type 'string' is not assignable to type 'number'.\n" },
        }) |case| {
            const whole_export_shapes = b.addRunArtifact(home_tsc_exe);
            whole_export_shapes.setCwd(b.path("packages/ts_cli/testdata/issue846-whole-export-shapes"));
            whole_export_shapes.clearEnvironment();
            whole_export_shapes.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            whole_export_shapes.expectStdOutEqual(case[1]);
            whole_export_shapes.expectStdErrEqual("");
            whole_export_shapes.expectExitCode(1);
            tsc_streams_step.dependOn(&whole_export_shapes.step);
        }

        // CommonJS whole-export schemas retain inferred object fields and
        // leading JSDoc readonly/optional modifiers in either checkJs mode.
        // A later property write is ordinary CommonJS augmentation, not a
        // TypeScript `export =` conflict (TS2309).
        const commonjs_object_dir = b.path("packages/ts_cli/testdata/issue846-commonjs-object");
        const inferred_commonjs_output =
            "main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(5,1): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "main.ts(6,7): error TS2339: Property 'missing' does not exist on type '{ count: number; label: string; }'.\n";
        const typed_commonjs_output =
            "typed-main.ts(4,7): error TS2540: Cannot assign to 'count' because it is a read-only property.\n" ++
            "typed-main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "typed-main.ts(6,7): error TS2322: Type 'string | undefined' is not assignable to type 'string'.\n" ++
            "  Type 'undefined' is not assignable to type 'string'.\n" ++
            "typed-main.ts(7,1): error TS2322: Type 'number' is not assignable to type 'string'.\n";
        inline for (.{
            .{ "tsconfig.json", inferred_commonjs_output },
            .{ "tsconfig-no-checkjs.json", inferred_commonjs_output },
            .{ "tsconfig-typed.json", typed_commonjs_output },
            .{ "tsconfig-typed-no-checkjs.json", typed_commonjs_output },
        }) |case| {
            const commonjs_object = b.addRunArtifact(home_tsc_exe);
            commonjs_object.setCwd(commonjs_object_dir);
            commonjs_object.clearEnvironment();
            commonjs_object.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            commonjs_object.expectStdOutEqual(case[1]);
            commonjs_object.expectStdErrEqual("");
            commonjs_object.expectExitCode(1);
            tsc_streams_step.dependOn(&commonjs_object.step);
        }
        inline for (.{ "tsconfig-written.json", "tsconfig-written-no-checkjs.json", "tsconfig-mixed.json" }) |config| {
            const commonjs_augmentation = b.addRunArtifact(home_tsc_exe);
            commonjs_augmentation.setCwd(commonjs_object_dir);
            commonjs_augmentation.clearEnvironment();
            commonjs_augmentation.addArgs(&.{ "-p", config, "--pretty", "false" });
            commonjs_augmentation.expectStdOutEqual("");
            commonjs_augmentation.expectStdErrEqual("");
            commonjs_augmentation.expectExitCode(0);
            tsc_streams_step.dependOn(&commonjs_augmentation.step);
        }

        // Inferred CommonJS whole exports acquire later named properties,
        // including through the `exports` alias. The imported property keeps
        // its checked type; a whole export with an explicit JSDoc object type
        // remains closed. Exact TypeScript 5.7.3 owner/importer streams.
        const commonjs_expando_dir = b.path("packages/ts_cli/testdata/issue965-commonjs-expando");
        const function_expando_output =
            "function-main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "function-main.ts(6,1): error TS2322: Type 'string' is not assignable to type '() => number'.\n";
        const alias_expando_output =
            "alias-main.ts(5,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "alias-main.ts(6,1): error TS2322: Type 'string' is not assignable to type '() => number'.\n";
        const object_expando_output =
            "object-main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "object-main.ts(5,1): error TS2322: Type '\"wrong\"' is not assignable to type '2'.\n";
        const class_expando_output =
            "class-main.ts(4,7): error TS2322: Type 'number' is not assignable to type 'string'.\n" ++
            "class-main.ts(5,1): error TS2322: Type '\"wrong\"' is not assignable to type '1'.\n";
        const closed_expando_output =
            "typed-main.ts(3,33): error TS2339: Property 'extra' does not exist on type '{ count: number; }'.\n" ++
            "typed-owner.js(3,16): error TS2339: Property 'extra' does not exist on type '{ count: number; }'.\n";
        const unchecked_closed_expando_output =
            "typed-main.ts(3,33): error TS2339: Property 'extra' does not exist on type '{ count: number; }'.\n";
        const unknown_expando_output =
            "alias-unknown.js(1,25): error TS2339: Property 'missing' does not exist on type 'Window & typeof globalThis'.\n" ++
            "alias-unknown.js(2,15): error TS2304: Cannot find name 'missing'.\n";
        inline for (.{
            .{ "tsconfig-function.json", function_expando_output, false },
            .{ "tsconfig-alias.json", alias_expando_output, false },
            .{ "tsconfig-object.json", object_expando_output, false },
            .{ "tsconfig-class.json", class_expando_output, false },
            .{ "tsconfig-typed.json", closed_expando_output, false },
            .{ "tsconfig-reexport.json", "", false },
            .{ "tsconfig-unknown.json", unknown_expando_output, false },
            .{ "tsconfig-function.json", function_expando_output, true },
            .{ "tsconfig-alias.json", alias_expando_output, true },
            .{ "tsconfig-object.json", object_expando_output, true },
            .{ "tsconfig-class.json", class_expando_output, true },
            .{ "tsconfig-typed.json", unchecked_closed_expando_output, true },
        }) |case| {
            const commonjs_expando = b.addRunArtifact(home_tsc_exe);
            commonjs_expando.setCwd(commonjs_expando_dir);
            commonjs_expando.clearEnvironment();
            commonjs_expando.addArgs(&.{ "-p", case[0], "--pretty", "false" });
            if (case[2]) commonjs_expando.addArgs(&.{ "--checkJs", "false" });
            commonjs_expando.expectStdOutEqual(case[1]);
            commonjs_expando.expectStdErrEqual("");
            commonjs_expando.expectExitCode(if (case[1].len == 0) 0 else 1);
            tsc_streams_step.dependOn(&commonjs_expando.step);
        }

        // Mixed readonly string/number indices keep their own write rules
        // through checked-JS imports, local declarations, generics, and
        // inheritance. This is the exact TypeScript 5.7.3 CLI oracle.
        const mixed_index = b.addRunArtifact(home_tsc_exe);
        mixed_index.setCwd(b.path("packages/ts_cli/testdata/issue846-mixed-index"));
        mixed_index.clearEnvironment();
        mixed_index.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        mixed_index.expectStdOutEqual(
            \\local.ts(3,1): error TS2542: Index signature in type 'ReadonlyStrings' only permits reading.
            \\local.ts(10,1): error TS2542: Index signature in type 'ReadonlyNumbers' only permits reading.
            \\local.ts(11,1): error TS2542: Index signature in type 'ReadonlyNumbers' only permits reading.
            \\local.ts(18,1): error TS2542: Index signature in type 'ReadonlyStringClass' only permits reading.
            \\local.ts(28,1): error TS2542: Index signature in type 'ReadonlyNumberClass' only permits reading.
            \\local.ts(29,1): error TS2542: Index signature in type 'ReadonlyNumberClass' only permits reading.
            \\local.ts(34,1): error TS2542: Index signature in type 'GenericDerived<number>' only permits reading.
            \\local.ts(45,1): error TS2542: Index signature in type 'DerivedMixed' only permits reading.
            \\local.ts(46,1): error TS2542: Index signature in type 'DerivedMixed' only permits reading.
            \\local.ts(52,1): error TS2542: Index signature in type 'ReadonlySymbols' only permits reading.
            \\local.ts(56,1): error TS2542: Index signature in type 'ReadonlyStringSymbols' only permits reading.
            \\main.ts(3,1): error TS2542: Index signature in type '{ readonly [key: string]: number; [index: number]: number; }' only permits reading.
            \\main.ts(7,1): error TS2542: Index signature in type '{ [key: string]: number; readonly [index: number]: number; }' only permits reading.
            \\main.ts(8,1): error TS2542: Index signature in type '{ [key: string]: number; readonly [index: number]: number; }' only permits reading.
            \\main.ts(13,1): error TS2542: Index signature in type '{ readonly [key: string]: number; [index: number]: number; }' only permits reading.
            \\
        );
        mixed_index.expectStdErrEqual("");
        mixed_index.expectExitCode(1);
        tsc_streams_step.dependOn(&mixed_index.step);

        // The same admitted JS export is checked in both mutable and
        // readonly-index forms. These streams match TypeScript 5.7.3 exactly;
        // Program/LSP tests cover editing one logical owner path between them.
        const index_revision_dir = b.path("packages/ts_cli/testdata/issue846-index-revision");
        const index_revision_number = b.addRunArtifact(home_tsc_exe);
        index_revision_number.setCwd(index_revision_dir);
        index_revision_number.clearEnvironment();
        index_revision_number.addArgs(&.{ "-p", "tsconfig-number.json", "--pretty", "false" });
        index_revision_number.expectStdOutEqual("");
        index_revision_number.expectStdErrEqual("");
        index_revision_number.expectExitCode(0);
        tsc_streams_step.dependOn(&index_revision_number.step);

        const index_revision_string = b.addRunArtifact(home_tsc_exe);
        index_revision_string.setCwd(index_revision_dir);
        index_revision_string.clearEnvironment();
        index_revision_string.addArgs(&.{ "-p", "tsconfig-string.json", "--pretty", "false" });
        index_revision_string.expectStdOutEqual(
            \\main-string.ts(3,7): error TS2322: Type 'string' is not assignable to type 'number'.
            \\main-string.ts(4,1): error TS2322: Type 'number' is not assignable to type 'string'.
            \\main-string.ts(5,1): error TS2322: Type 'number' is not assignable to type 'string'.
            \\main-string.ts(5,1): error TS2542: Index signature in type '{ readonly [key: string]: string; known: string; }' only permits reading.
            \\
        );
        index_revision_string.expectStdErrEqual("");
        index_revision_string.expectExitCode(1);
        tsc_streams_step.dependOn(&index_revision_string.step);

        // A forward-declared generic interface must refresh its inherited
        // string, number, and symbol write permissions independently.
        const refreshed_index = b.addRunArtifact(home_tsc_exe);
        refreshed_index.setCwd(b.path("packages/ts_cli/testdata/issue846-mixed-index"));
        refreshed_index.clearEnvironment();
        refreshed_index.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "refresh-domain.ts" });
        refreshed_index.expectStdOutEqual(
            \\refresh-domain.ts(6,1): error TS2542: Index signature in type 'Beta<number>' only permits reading.
            \\refresh-domain.ts(16,1): error TS2542: Index signature in type 'NumberResult<number>' only permits reading.
            \\refresh-domain.ts(17,1): error TS2542: Index signature in type 'NumberResult<number>' only permits reading.
            \\refresh-domain.ts(26,1): error TS2542: Index signature in type 'SymbolResult<number>' only permits reading.
            \\
        );
        refreshed_index.expectStdErrEqual("");
        refreshed_index.expectExitCode(1);
        tsc_streams_step.dependOn(&refreshed_index.step);

        const forward_generic_dir = b.path("packages/ts_cli/testdata/issue952-forward-generic-index");
        const forward_generic_index = b.addRunArtifact(home_tsc_exe);
        forward_generic_index.setCwd(forward_generic_dir);
        forward_generic_index.clearEnvironment();
        forward_generic_index.addArgs(&.{ "-p", "tsconfig.json", "--pretty", "false" });
        forward_generic_index.expectStdOutEqual("repro.ts(6,1): error TS2542: Index signature in type 'Beta<number>' only permits reading.\n");
        forward_generic_index.expectStdErrEqual("");
        forward_generic_index.expectExitCode(1);
        tsc_streams_step.dependOn(&forward_generic_index.step);

        inline for (.{ "simple.ts", "recursive.ts" }) |control_file| {
            const forward_generic_control = b.addRunArtifact(home_tsc_exe);
            forward_generic_control.setCwd(forward_generic_dir);
            forward_generic_control.clearEnvironment();
            forward_generic_control.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", control_file });
            forward_generic_control.expectStdOutEqual("");
            forward_generic_control.expectStdErrEqual("");
            forward_generic_control.expectExitCode(0);
            tsc_streams_step.dependOn(&forward_generic_control.step);
        }
        const forward_generic_negative = b.addRunArtifact(home_tsc_exe);
        forward_generic_negative.setCwd(forward_generic_dir);
        forward_generic_negative.clearEnvironment();
        forward_generic_negative.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "invalid.ts" });
        forward_generic_negative.expectStdOutEqual("invalid.ts(5,1): error TS2322: Type 'number' is not assignable to type 'string'.\n");
        forward_generic_negative.expectStdErrEqual("");
        forward_generic_negative.expectExitCode(1);
        tsc_streams_step.dependOn(&forward_generic_negative.step);

        const generic_index_dir = b.path("packages/ts_cli/testdata/issue953-recursive-index");
        const generic_index_repro = b.addRunArtifact(home_tsc_exe);
        generic_index_repro.setCwd(generic_index_dir);
        generic_index_repro.clearEnvironment();
        generic_index_repro.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "repro.ts" });
        generic_index_repro.expectStdOutEqual("repro.ts(6,1): error TS2542: Index signature in type 'Beta<number>' only permits reading.\n");
        generic_index_repro.expectStdErrEqual("");
        generic_index_repro.expectExitCode(1);
        tsc_streams_step.dependOn(&generic_index_repro.step);

        const generic_index_compatible = b.addRunArtifact(home_tsc_exe);
        generic_index_compatible.setCwd(generic_index_dir);
        generic_index_compatible.clearEnvironment();
        generic_index_compatible.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "compatible.ts" });
        generic_index_compatible.expectStdOutEqual("");
        generic_index_compatible.expectStdErrEqual("");
        generic_index_compatible.expectExitCode(0);
        tsc_streams_step.dependOn(&generic_index_compatible.step);

        const generic_index_invalid = b.addRunArtifact(home_tsc_exe);
        generic_index_invalid.setCwd(generic_index_dir);
        generic_index_invalid.clearEnvironment();
        generic_index_invalid.addArgs(&.{ "--ignoreConfig", "--strict", "--noEmit", "--pretty", "false", "invalid.ts" });
        generic_index_invalid.expectStdOutEqual("invalid.ts(3,3): error TS2413: 'number' index type '() => T' is not assignable to 'string' index type 'T'.\n");
        generic_index_invalid.expectStdErrEqual("");
        generic_index_invalid.expectExitCode(1);
        tsc_streams_step.dependOn(&generic_index_invalid.step);

        const direct_js_rejection = b.addRunArtifact(home_tsc_exe);
        direct_js_rejection.setCwd(streams_dir);
        direct_js_rejection.clearEnvironment();
        direct_js_rejection.addArgs(&.{ "--noEmit", "--ignoreConfig", "collision/a.js" });
        direct_js_rejection.expectStdOutEqual(
            \\error TS6504: File 'collision/a.js' is a JavaScript file. Did you mean to enable the 'allowJs' option?
            \\  The file is in the program because:
            \\    Root file specified for compilation
            \\
        );
        direct_js_rejection.expectStdErrEqual("");
        direct_js_rejection.expectExitCode(2);
        tsc_streams_step.dependOn(&direct_js_rejection.step);

        const option_and_extension = b.addRunArtifact(home_tsc_exe);
        option_and_extension.setCwd(streams_dir);
        option_and_extension.clearEnvironment();
        option_and_extension.addArgs(&.{ "--noEmit", "--listFilesOnly", "--project", "option_and_extension/tsconfig.json" });
        option_and_extension.expectStdOutMatch(
            \\option_and_extension/input.js' is a JavaScript file. Did you mean to enable the 'allowJs' option?
            \\  The file is in the program because:
            \\    Part of 'files' list in tsconfig.json
            \\option_and_extension/tsconfig.json(2,24): error TS5102: Option 'outFile' has been removed. Please remove it from your configuration.
            \\
        );
        option_and_extension.expectStdOutMatch("option_and_extension/input.ts\n");
        option_and_extension.expectStdErrEqual("");
        option_and_extension.expectExitCode(1);
        tsc_streams_step.dependOn(&option_and_extension.step);
    }
    // These runs read authored fixtures through their working directories.
    // Execute them again even when the compiler artifact is unchanged.
    for (tsc_streams_step.dependencies.items) |dependency| {
        const run = dependency.cast(std.Build.Step.Run) orelse continue;
        run.has_side_effects = true;
        // Loading the libraries takes a debug compiler many seconds. Optimized
        // builds run every check with them.
        const needs_libraries = run == bundled_libraries or run == bundled_build or run == bundled_rebuild or run == bundled_trace;
        if (optimize == opt_debug and !needs_libraries) run.setEnvironmentVariable("HOME_TSC_TEST_NO_DEFAULT_LIBRARIES", "1");
    }
    dependOnTest(test_step, tsc_streams_step, test_filter, "tsc_streams");

    // `home lsp --stdio` end to end: one server for both languages. Frames
    // for a TypeScript project (main.ts imports util.ts) and a `.home` file
    // are piped in; TypeScript requests must reach the TypeScript service
    // and `.home` requests Home's handler. The URIs are relative to the
    // fixture directory the server runs in (editors send absolute ones);
    // the file:// form is POSIX-only, so Windows skips this check.
    const home_lsp_step = b.step("test-home-lsp", "Check home lsp serves TypeScript and .home documents");
    if (target.result.os.tag != .windows) {
        const main_uri = "file://main.ts";
        const home_uri = "file://app.home";
        const js_uri = "file://plain.js";
        // Plain JavaScript (no checkJs, no `// @ts-check`) is not type-checked.
        const js_text = "let count = 1;\ncount = \"one\";\nexport {};\n";
        const main_text = "import { double } from './util';\nconst total: number = double(21);\nconst label: string = double(2);\nconst loose: any = 1;\nvoid total;\nvoid label;\nvoid loose;\nexport {};\n";
        const bodies = [_][]const u8{
            \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}
            ,
            b.fmt(
                \\{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"{s}","languageId":"typescript","version":1,"text":{f}}}}}}}
            , .{ main_uri, std.json.fmt(main_text, .{}) }),
            b.fmt(
                \\{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"{s}","languageId":"javascript","version":1,"text":{f}}}}}}}
            , .{ js_uri, std.json.fmt(js_text, .{}) }),
            b.fmt(
                \\{{"jsonrpc":"2.0","id":2,"method":"textDocument/hover","params":{{"textDocument":{{"uri":"{s}"}},"position":{{"line":1,"character":8}}}}}}
            , .{main_uri}),
            b.fmt(
                \\{{"jsonrpc":"2.0","id":3,"method":"textDocument/definition","params":{{"textDocument":{{"uri":"{s}"}},"position":{{"line":1,"character":24}}}}}}
            , .{main_uri}),
            b.fmt(
                \\{{"jsonrpc":"2.0","id":4,"method":"textDocument/hover","params":{{"textDocument":{{"uri":"{s}"}},"position":{{"line":1,"character":3}}}}}}
            , .{home_uri}),
            \\{"jsonrpc":"2.0","id":5,"method":"shutdown"}
            ,
            \\{"jsonrpc":"2.0","method":"exit"}
            ,
        };
        var stdin: std.ArrayListUnmanaged(u8) = .empty;
        for (bodies) |body| {
            stdin.appendSlice(b.allocator, b.fmt("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body })) catch @panic("OOM");
        }

        const lsp = b.addRunArtifact(exe);
        lsp.setCwd(b.path("packages/ts_cli/testdata/lsp"));
        lsp.addArgs(&.{ "lsp", "--stdio" });
        lsp.setStdIn(.{ .bytes = stdin.items });
        // Merged capabilities: TypeScript's, plus `.home`'s `:` and `@`.
        lsp.addCheck(.{ .expect_stdout_match = "\"triggerCharacters\":[\".\",\" \",\":\",\"@\"]" });
        // didOpen publishes the TypeScript error.
        lsp.addCheck(.{ .expect_stdout_match = "\"method\":\"textDocument/publishDiagnostics\"" });
        lsp.addCheck(.{ .expect_stdout_match = "\"code\":2322" });
        lsp.addCheck(.{ .expect_stdout_match = "\"code\":\"HM9001\"" });
        lsp.addCheck(.{ .expect_stdout_match = "\"source\":\"home\"" });
        lsp.addCheck(.{ .expect_stdout_match = "const total: number" });
        // Definition crosses into the imported file.
        lsp.addCheck(.{ .expect_stdout_match = "util.ts\"" });
        // Plain JavaScript gets no type errors, as with tsc without checkJs.
        lsp.addCheck(.{ .expect_stdout_match = "\"uri\":\"file://plain.js\",\"diagnostics\":[]" });
        // The `.home` document is answered by Home's handler.
        lsp.addCheck(.{ .expect_stdout_match = "Home language server" });
        lsp.addCheck(.{ .expect_stdout_match = "\"id\":5,\"result\":null" });
        lsp.expectStdErrEqual("");
        lsp.expectExitCode(0);
        home_lsp_step.dependOn(&lsp.step);
    }
    dependOnTest(test_step, home_lsp_step, test_filter, "home_lsp");
    const native_binding_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("build-support/native_bindings.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_native_binding_tests = b.addRunArtifact(native_binding_tests);
    dependOnTest(test_step, &run_native_binding_tests.step, test_filter, "native-bindings");
    dependOnTest(test_step, &run_lexer_tests.step, test_filter, "lexer");
    dependOnTest(test_step, &run_parser_tests.step, test_filter, "parser");
    dependOnTest(test_step, &run_types_control_flow_tests.step, test_filter, "types_control_flow");
    dependOnTest(test_step, &run_types_assert_tests.step, test_filter, "types_assert");
    dependOnTest(test_step, &run_types_contracts_tests.step, test_filter, "types_contracts");
    dependOnTest(test_step, &run_types_inference_tests.step, test_filter, "types_inference");
    dependOnTest(test_step, &run_http_router_tests.step, test_filter, "http_router");
    dependOnTest(test_step, &run_craft_tests.step, test_filter, "craft");
    dependOnTest(test_step, &run_basics_crypto_tests.step, test_filter, "basics_crypto");
    dependOnTest(test_step, &run_basics_session_tests.step, test_filter, "basics_session");
    dependOnTest(test_step, &run_basics_middleware_tests.step, test_filter, "basics_middleware");
    dependOnTest(test_step, &run_basics_filesystem_tests.step, test_filter, "basics_filesystem");
    dependOnTest(test_step, &run_basics_fs_util_tests.step, test_filter, "basics_fs_util");
    dependOnTest(test_step, &run_basics_json_tests.step, test_filter, "basics_json");
    dependOnTest(test_step, &run_basics_temporal_tests.step, test_filter, "basics_temporal");
    dependOnTest(test_step, &run_basics_core_tests.step, test_filter, "basics_core");
    dependOnTest(test_step, &run_basics_fs_facade_tests.step, test_filter, "basics_fs_facade");
    dependOnTest(test_step, &run_basics_memory_tests.step, test_filter, "basics_memory");
    dependOnTest(test_step, &run_basics_process_tests.step, test_filter, "basics_process");
    dependOnTest(test_step, &run_basics_process_input_tests.step, test_filter, "basics_process_input");
    dependOnTest(test_step, &run_basics_process_lifecycle_tests.step, test_filter, "basics_process_lifecycle");
    dependOnTest(test_step, &run_basics_process_pipe_tests.step, test_filter, "basics_process_pipe");
    dependOnTest(test_step, &run_basics_process_context_tests.step, test_filter, "basics_process_context");
    dependOnTest(test_step, &run_basics_process_signal_tests.step, test_filter, "basics_process_signal");
    dependOnTest(test_step, &run_basics_datetime_tests.step, test_filter, "basics_datetime");
    dependOnTest(test_step, &run_basics_ini_parser_tests.step, test_filter, "basics_ini_parser");
    dependOnTest(test_step, &run_package_manager_tests.step, test_filter, "package_manager");
    dependOnTest(test_step, &run_queue_tests.step, test_filter, "queue");
    dependOnTest(test_step, &run_ast_tests.step, test_filter, "ast");
    dependOnTest(test_step, &run_diagnostics_tests.step, test_filter, "diagnostics");
    dependOnTest(test_step, &run_interpreter_tests.step, test_filter, "interpreter");
    dependOnTest(test_step, &run_formatter_tests.step, test_filter, "formatter");
    // Kernel target abstraction tests (x86_64 & aarch64 freestanding, MMIO & barriers — #582, #583, #584)
    const kernel_target_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/codegen/src/kernel_target.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_kernel_target_tests = b.addRunArtifact(kernel_target_tests);
    dependOnTest(test_step, &run_kernel_target_tests.step, test_filter, "codegen");
    dependOnTest(test_step, &run_codegen_tests.step, test_filter, "codegen");
    dependOnTest(test_step, &run_linker_tests.step, test_filter, "linker");
    dependOnTest(test_step, &run_linker_integration_tests.step, test_filter, "linker_integration");
    dependOnTest(test_step, &run_build_cli_options_tests.step, test_filter, "build_cli_options");
    dependOnTest(test_step, &run_borrow_check_thread_tests.step, test_filter, "borrow_check");
    dependOnTest(test_step, &run_crypto_compat_tests.step, test_filter, "crypto_compat");
    dependOnTest(test_step, &run_lto_tests.step, test_filter, "lto");
    dependOnTest(test_step, &run_home_rt_no_jsc_tests.step, test_filter, "home_rt_no_jsc");
    dependOnTest(test_step, &run_cache_tests.step, test_filter, "cache");
    dependOnTest(test_step, &run_io_tests.step, test_filter, "io_package");
    dependOnTest(test_step, &run_test_file_discovery_tests.step, test_filter, "test_file_discovery");
    dependOnTest(test_step, &run_test_discovery_tests.step, test_filter, "test_declaration_discovery");
    dependOnTest(test_step, &run_assertions_tests.step, test_filter, "testing_assertions");
    dependOnTest(test_step, &run_testing_framework_tests.step, test_filter, "testing_framework");
    dependOnTest(test_step, &run_modern_test_tests.step, test_filter, "testing_modern");
    dependOnTest(test_step, &run_vitest_tests.step, test_filter, "testing_vitest");

    const vitest_examples_step = b.step("testing-vitest-examples", "Build and run Vitest-compatible examples");
    const vitest_examples = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "vitest-example", .path = "packages/testing/examples/vitest_example.zig" },
        .{ .name = "vitest-matchers-showcase", .path = "packages/testing/examples/matchers_showcase.zig" },
    };
    for (vitest_examples) |example| {
        const executable = b.addExecutable(.{
            .name = example.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(example.path),
                .target = target,
                .optimize = optimize,
            }),
        });
        executable.root_module.addImport("vitest", vitest_pkg);
        const run_example = b.addRunArtifact(executable);
        vitest_examples_step.dependOn(&run_example.step);
    }
    dependOnTest(test_step, vitest_examples_step, test_filter, "testing_vitest_examples");

    dependOnTest(test_step, &run_cached_test_runner_tests.step, test_filter, "testing_cached_runner");
    dependOnTest(test_step, &run_test_runner_tests.step, test_filter, "testing_runner");
    dependOnTest(test_step, &run_test_executor_tests.step, test_filter, "testing_executor");
    dependOnTest(test_step, &run_testing_cli_tests.step, test_filter, "testing_cli");
    dependOnTest(test_step, &run_fuzz_package_tests.step, test_filter, "fuzz_package");
    dependOnTest(test_step, &run_toml_tests.step, test_filter, "toml");
    dependOnTest(test_step, &run_arm64_tests.step, test_filter, "arm64");
    if (run_database_tests) |db_tests| dependOnTest(test_step, &db_tests.step, test_filter, "database");
    dependOnTest(test_step, &run_threading_tests.step, test_filter, "threading");
    dependOnTest(test_step, &run_async_tests.step, test_filter, "async");
    dependOnTest(test_step, &run_scheduler_tests.step, test_filter, "scheduler");
    dependOnTest(test_step, &run_events_tests.step, test_filter, "events");
    dependOnTest(test_step, &run_memory_tests.step, test_filter, "memory");
    dependOnTest(test_step, &run_intrinsics_tests.step, test_filter, "intrinsics");
    dependOnTest(test_step, &run_ffi_tests.step, test_filter, "ffi");
    dependOnTest(test_step, &run_math_tests.step, test_filter, "math");
    dependOnTest(test_step, &run_image_tests.step, test_filter, "image");
    dependOnTest(test_step, &run_image_async_result_tests.step, test_filter, "image_async_result");
    dependOnTest(test_step, &run_file_io_tests.step, test_filter, "file_package");
    dependOnTest(test_step, &run_modules_tests.step, test_filter, "modules");
    dependOnTest(test_step, &run_env_tests.step, test_filter, "env");
    dependOnTest(test_step, &run_signal_tests.step, test_filter, "signal");
    dependOnTest(test_step, &run_cloud_tests.step, test_filter, "cloud");
    dependOnTest(test_step, &run_mac_tests.step, test_filter, "mac");

    // Game package tests
    const game_loop_tests = b.addTest(.{ .root_module = game_loop_pkg });
    const run_game_loop_tests = b.addRunArtifact(game_loop_tests);
    dependOnTest(test_step, &run_game_loop_tests.step, test_filter, "game_loop");

    const game_deterministic_tests = b.addTest(.{ .root_module = game_deterministic_pkg });
    const run_game_deterministic_tests = b.addRunArtifact(game_deterministic_tests);
    dependOnTest(test_step, &run_game_deterministic_tests.step, test_filter, "game_deterministic");

    const game_ai_tests = b.addTest(.{ .root_module = game_ai_pkg });
    const run_game_ai_tests = b.addRunArtifact(game_ai_tests);
    dependOnTest(test_step, &run_game_ai_tests.step, test_filter, "game_ai");

    const game_ecs_tests = b.addTest(.{ .root_module = game_ecs_pkg });
    const run_game_ecs_tests = b.addRunArtifact(game_ecs_tests);
    dependOnTest(test_step, &run_game_ecs_tests.step, test_filter, "game_ecs");

    const game_replay_tests = b.addTest(.{ .root_module = game_replay_pkg });
    const run_game_replay_tests = b.addRunArtifact(game_replay_tests);
    dependOnTest(test_step, &run_game_replay_tests.step, test_filter, "game_replay");

    const graphics_particles_tests = b.addTest(.{ .root_module = particles_pkg });
    const run_graphics_particles_tests = b.addRunArtifact(graphics_particles_tests);
    dependOnTest(test_step, &run_graphics_particles_tests.step, test_filter, "graphics_particles");

    // Home Runtime substrate tests
    const home_rt_test_filters: []const []const u8 = if (home_rt_test_filter) |needle| &.{needle} else &.{};
    const home_rt_tests = b.addTest(.{
        .root_module = home_rt_pkg,
        .filters = home_rt_test_filters,
    });
    const home_rt_test_launcher = b.addExecutable(.{
        .name = "home-rt-test-launcher",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/home_test/src/home_rt_test_launcher.zig"),
            .target = b.graph.host,
            .optimize = opt_safe,
        }),
    });
    // Pantry Zig's server-mode test runner deadlocks for the native-linked
    // home_rt binary before it sends the metadata query. A tiny host launcher
    // keeps terminal mode cross-platform while passing the emitted Home path to
    // native corpus children without relying on the install prefix.
    const run_home_rt_tests = std.Build.Step.Run.create(b, "run test home_rt");
    run_home_rt_tests.addFileArg(home_rt_test_launcher.getEmittedBin());
    run_home_rt_tests.addFileArg(exe.getEmittedBin());
    run_home_rt_tests.addFileArg(home_rt_tests.getEmittedBin());
    // NOTE: `b.graph.random_seed` is no longer exposed to build.zig's configure
    // phase in this toolchain (the random seed is now a make-phase-only concept
    // in the compiler's private Graph). Preserve the `--seed=` argument with the
    // toolchain's default seed value (0) so the test runner still receives one.
    run_home_rt_tests.addArg(b.fmt("--seed=0x{x}", .{@as(u32, 0)}));
    dependOnTest(test_step, &run_home_rt_tests.step, test_filter, "home_rt");

    if (enable_jsc) {
        // These native graph controls do not launch runtime children. Keep a
        // dedicated gate so verifying release layout does not require building
        // the entire optimized language CLI as an unrelated prerequisite.
        const bake_graph_tests = b.addTest(.{
            .root_module = home_rt_pkg,
            .filters = &.{"Bake ClientFile"},
        });
        const run_bake_graph_tests = std.Build.Step.Run.create(b, "run native Bake graph tests");
        run_bake_graph_tests.addFileArg(home_rt_test_launcher.getEmittedBin());
        run_bake_graph_tests.addFileArg(.{ .relative = .{ .base = .install_bin, .sub_path = "home" } });
        run_bake_graph_tests.addFileArg(bake_graph_tests.getEmittedBin());
        run_bake_graph_tests.addArg("--seed=0x0");
        const bake_graph_step = b.step("test-bake-graph", "Test native Bake graph layout and reference ownership");
        bake_graph_step.dependOn(&run_bake_graph_tests.step);
    }

    // Timing attack mitigation tests
    const timing_tests = b.addTest(.{ .root_module = timing_pkg });
    const run_timing_tests = b.addRunArtifact(timing_tests);
    dependOnTest(test_step, &run_timing_tests.step, test_filter, "timing");

    // IPv6 networking tests
    const ipv6_tests = b.addTest(.{ .root_module = ipv6_pkg });
    const run_ipv6_tests = b.addRunArtifact(ipv6_tests);
    dependOnTest(test_step, &run_ipv6_tests.step, test_filter, "ipv6");

    // Core network and connection pool tests
    const network_tests = b.addTest(.{ .root_module = network_pkg });
    const run_network_tests = b.addRunArtifact(network_tests);
    dependOnTest(test_step, &run_network_tests.step, test_filter, "network");

    const network_pool_tests = b.addTest(.{ .root_module = network_pool_pkg });
    const run_network_pool_tests = b.addRunArtifact(network_pool_tests);
    dependOnTest(test_step, &run_network_pool_tests.step, test_filter, "network_pool");

    // Hardware drivers tests
    const drivers_tests = b.addTest(.{ .root_module = drivers_pkg });
    const run_drivers_tests = b.addRunArtifact(drivers_tests);
    dependOnTest(test_step, &run_drivers_tests.step, test_filter, "drivers");

    // Variadic functions tests
    const variadic_tests = b.addTest(.{ .root_module = variadic_pkg });
    const run_variadic_tests = b.addRunArtifact(variadic_tests);
    dependOnTest(test_step, &run_variadic_tests.step, test_filter, "variadic");

    // Inline functions tests
    const inline_tests = b.addTest(.{ .root_module = inline_pkg });
    const run_inline_tests = b.addRunArtifact(inline_tests);
    dependOnTest(test_step, &run_inline_tests.step, test_filter, "inline");

    // Platform-specific code blocks tests
    const platform_tests = b.addTest(.{ .root_module = platform_pkg });
    const run_platform_tests = b.addRunArtifact(platform_tests);
    dependOnTest(test_step, &run_platform_tests.step, test_filter, "platform");

    // TS-parity Phase 0 infrastructure tests
    const arena_tests = b.addTest(.{ .root_module = arena_pkg });
    const run_arena_tests = b.addRunArtifact(arena_tests);
    dependOnTest(test_step, &run_arena_tests.step, test_filter, "arena");

    const string_interner_tests = b.addTest(.{ .root_module = string_interner_pkg });
    const run_string_interner_tests = b.addRunArtifact(string_interner_tests);
    dependOnTest(test_step, &run_string_interner_tests.step, test_filter, "string_interner");

    const hir_tests = b.addTest(.{ .root_module = hir_pkg });
    const run_hir_tests = b.addRunArtifact(hir_tests);
    dependOnTest(test_step, &run_hir_tests.step, test_filter, "hir");

    const query_tests = b.addTest(.{ .root_module = query_pkg });
    const run_query_tests = b.addRunArtifact(query_tests);
    dependOnTest(test_step, &run_query_tests.step, test_filter, "query");

    const parsers_precedence_tests = b.addTest(.{ .root_module = parsers_precedence_pkg });
    const run_parsers_precedence_tests = b.addRunArtifact(parsers_precedence_tests);
    dependOnTest(test_step, &run_parsers_precedence_tests.step, test_filter, "parsers_precedence");

    const native_layouts_tests = b.addTest(.{ .root_module = native_layouts_pkg });
    const run_native_layouts_tests = b.addRunArtifact(native_layouts_tests);
    dependOnTest(test_step, &run_native_layouts_tests.step, test_filter, "native_layouts");

    const codegen_regalloc_tests = b.addTest(.{ .root_module = codegen_regalloc_pkg });
    const run_codegen_regalloc_tests = b.addRunArtifact(codegen_regalloc_tests);
    dependOnTest(test_step, &run_codegen_regalloc_tests.step, test_filter, "codegen_regalloc");

    const ts_lexer_tests = b.addTest(.{ .root_module = ts_lexer_pkg });
    const run_ts_lexer_tests = b.addRunArtifact(ts_lexer_tests);
    dependOnTest(test_step, &run_ts_lexer_tests.step, test_filter, "ts_lexer");

    const ts_source_edit_pkg = createPackage(b, "packages/ts_parser/src/source_edit.zig", target, optimize, zig_test_framework);
    ts_source_edit_pkg.addImport("ts_lexer", ts_lexer_pkg);
    ts_source_edit_pkg.addImport("hir", hir_pkg);
    ts_source_edit_pkg.addImport("string_interner", string_interner_pkg);
    const ts_source_edit_tests = b.addTest(.{ .root_module = ts_source_edit_pkg, .filters = &.{"source edit:"} });
    const ts_source_edit_step = b.step("test:ts-source-edit", "Preserve authored TypeScript config bytes during property edits");
    const run_ts_source_edit_tests = b.addRunArtifact(ts_source_edit_tests);
    ts_source_edit_step.dependOn(&run_ts_source_edit_tests.step);
    dependOnTest(test_step, &run_ts_source_edit_tests.step, test_filter, "ts_parser_source_edit");

    const ts_parser_tests = b.addTest(.{ .root_module = ts_parser_pkg });
    const run_ts_parser_tests = b.addRunArtifact(ts_parser_tests);
    dependOnTest(test_step, &run_ts_parser_tests.step, test_filter, "ts_parser");

    const ts_parser_prec_tests = b.addTest(.{ .root_module = ts_parser_prec_pkg });
    const run_ts_parser_prec_tests = b.addRunArtifact(ts_parser_prec_tests);
    dependOnTest(test_step, &run_ts_parser_prec_tests.step, test_filter, "ts_parser_precedence");

    const d_ts_tests = b.addTest(.{ .root_module = d_ts_pkg });
    const run_d_ts_tests = b.addRunArtifact(d_ts_tests);
    dependOnTest(test_step, &run_d_ts_tests.step, test_filter, "d_ts");

    const tsconfig_jsonc_tests = b.addTest(.{ .root_module = tsconfig_jsonc_pkg });
    const run_tsconfig_jsonc_tests = b.addRunArtifact(tsconfig_jsonc_tests);
    dependOnTest(test_step, &run_tsconfig_jsonc_tests.step, test_filter, "tsconfig_jsonc");

    const filename_case_tests = b.addTest(.{ .root_module = filename_case_pkg });
    const run_filename_case_tests = b.addRunArtifact(filename_case_tests);
    dependOnTest(test_step, &run_filename_case_tests.step, test_filter, "filename_case");

    const tsconfig_tests = b.addTest(.{ .root_module = tsconfig_pkg });
    const run_tsconfig_tests = b.addRunArtifact(tsconfig_tests);
    dependOnTest(test_step, &run_tsconfig_tests.step, test_filter, "tsconfig");

    const binder_tests = b.addTest(.{ .root_module = binder_pkg });
    const run_binder_tests = b.addRunArtifact(binder_tests);
    dependOnTest(test_step, &run_binder_tests.step, test_filter, "binder");

    const compat_tests = b.addTest(.{ .root_module = compat_pkg });
    const run_compat_tests = b.addRunArtifact(compat_tests);
    dependOnTest(test_step, &run_compat_tests.step, test_filter, "compat");

    const ts_checker_test_filters: []const []const u8 = if (ts_checker_test_filter) |needle| &.{needle} else &.{};
    const ts_checker_tests = b.addTest(.{
        .root_module = ts_checker_pkg,
        .filters = ts_checker_test_filters,
    });
    const run_ts_checker_tests = b.addRunArtifact(ts_checker_tests);
    dependOnTest(test_step, &run_ts_checker_tests.step, test_filter, "ts_checker");

    const ts_emit_tests = b.addTest(.{ .root_module = ts_emit_pkg });
    const run_ts_emit_tests = b.addRunArtifact(ts_emit_tests);
    dependOnTest(test_step, &run_ts_emit_tests.step, test_filter, "ts_emit");

    const d_hm_tests = b.addTest(.{ .root_module = d_hm_pkg });
    const run_d_hm_tests = b.addRunArtifact(d_hm_tests);
    dependOnTest(test_step, &run_d_hm_tests.step, test_filter, "d_hm");

    const ts_driver_test_filters: []const []const u8 = if (ts_driver_test_filter) |needle| &.{needle} else &.{};
    const ts_driver_tests = b.addTest(.{ .root_module = ts_driver_pkg, .filters = ts_driver_test_filters });
    const run_ts_driver_tests = b.addRunArtifact(ts_driver_tests);
    dependOnTest(test_step, &run_ts_driver_tests.step, test_filter, "ts_driver");

    const ts_resolver_tests = b.addTest(.{ .root_module = ts_resolver_pkg });
    const run_ts_resolver_tests = b.addRunArtifact(ts_resolver_tests);
    dependOnTest(test_step, &run_ts_resolver_tests.step, test_filter, "ts_resolver");

    const ts_diagnostics_tests = b.addTest(.{ .root_module = ts_diagnostics_pkg });
    const run_ts_diagnostics_tests = b.addRunArtifact(ts_diagnostics_tests);
    dependOnTest(test_step, &run_ts_diagnostics_tests.step, test_filter, "ts_diagnostics");

    const ts_program_tests = b.addTest(.{
        .root_module = ts_program_pkg,
        .filters = if (ts_program_test_filter) |needle| &.{needle} else &.{},
    });
    const run_ts_program_tests = b.addRunArtifact(ts_program_tests);
    dependOnTest(test_step, &run_ts_program_tests.step, test_filter, "ts_program");

    const ts_query_tests = b.addTest(.{ .root_module = ts_query_pkg });
    const run_ts_query_tests = b.addRunArtifact(ts_query_tests);
    dependOnTest(test_step, &run_ts_query_tests.step, test_filter, "ts_query");

    const ts_cli_tests = b.addTest(.{ .root_module = ts_cli_pkg });
    const run_ts_cli_tests = b.addRunArtifact(ts_cli_tests);
    dependOnTest(test_step, &run_ts_cli_tests.step, test_filter, "ts_cli");
    // tsc_main (the `home tsc` driver and `home lsp`'s TypeScript project).
    const tsc_main_tests = b.addTest(.{ .root_module = tsc_main_pkg });
    const run_tsc_main_tests = b.addRunArtifact(tsc_main_tests);
    run_tsc_main_tests.has_side_effects = true;
    dependOnTest(test_step, &run_tsc_main_tests.step, test_filter, "tsc_main");

    const ts_conformance_test_filters: []const []const u8 = if (ts_conformance_test_filter) |needle| &.{needle} else &.{};
    const ts_conformance_tests = b.addTest(.{
        .root_module = ts_conformance_pkg,
        .filters = ts_conformance_test_filters,
    });
    if (strip_ts_conformance_tests) ts_conformance_tests.root_module.strip = true;
    const install_ts_conformance_tests = b.addInstallArtifact(ts_conformance_tests, .{ .dest_sub_path = "ts-conformance-tests" });
    const ts_conformance_test_bin = b.step("ts-conformance-test-bin", "Build the conformance test runner without executing tests");
    ts_conformance_test_bin.dependOn(&install_ts_conformance_tests.step);
    const run_ts_conformance_tests = b.addRunArtifact(ts_conformance_tests);
    // The conformance executable selects smoke, category, full-corpus, exact,
    // slice, and fixture-filter modes from HOME_TS_CONFORMANCE_* at runtime.
    // Those inherited variables are not inputs to Zig's Run-step cache, so a
    // cached two-fixture survey could otherwise satisfy a later 1,000-case
    // exact command without executing it. Every requested conformance gate
    // must observe the caller's current environment.
    run_ts_conformance_tests.has_side_effects = true;
    dependOnTest(test_step, &run_ts_conformance_tests.step, test_filter, "ts_conformance");

    const ts_watch_tests = b.addTest(.{ .root_module = ts_watch_pkg });
    const run_ts_watch_tests = b.addRunArtifact(ts_watch_tests);
    run_ts_watch_tests.has_side_effects = true;
    dependOnTest(test_step, &run_ts_watch_tests.step, test_filter, "ts_watch");
    const ts_watch_lifecycle_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/ts_watch/tests/watch_lifecycle_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ts_watch_lifecycle_tests.root_module.addImport("ts_watch", ts_watch_pkg);
    const run_ts_watch_lifecycle_tests = b.addRunArtifact(ts_watch_lifecycle_tests);
    run_ts_watch_lifecycle_tests.has_side_effects = true;
    dependOnTest(test_step, &run_ts_watch_lifecycle_tests.step, test_filter, "ts_watch_lifecycle");

    const ts_watch_program_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/ts_cli/tests/watch_program_tracking_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    ts_watch_program_tests.root_module.addImport("tsc_main", tsc_main_pkg);
    ts_watch_program_tests.root_module.addImport("ts_program", ts_program_pkg);
    ts_watch_program_tests.root_module.addImport("ts_resolver", ts_resolver_pkg);
    ts_watch_program_tests.root_module.addImport("ts_driver", ts_driver_pkg);
    ts_watch_program_tests.root_module.addImport("ts_watch", ts_watch_pkg);
    const run_ts_watch_program_tests = b.addRunArtifact(ts_watch_program_tests);
    run_ts_watch_program_tests.has_side_effects = true;
    dependOnTest(test_step, &run_ts_watch_program_tests.step, test_filter, "ts_watch_program");

    const ts_lsp_tests = b.addTest(.{
        .root_module = ts_lsp_pkg,
        .filters = if (ts_lsp_test_filters) |needles| splitTestFilters(b, needles) else if (ts_lsp_test_filter) |needle| &.{needle} else &.{},
    });
    const run_ts_lsp_tests = b.addRunArtifact(ts_lsp_tests);
    dependOnTest(test_step, &run_ts_lsp_tests.step, test_filter, "ts_lsp");
    // -Dfilter uses substring matching, so "ts_lsp" also selects the server
    // artifact. Keep this exact step for bounded, single-artifact runs.
    const ts_lsp_step = b.step("test-ts-lsp", "Run only the TypeScript LSP package tests");
    ts_lsp_step.dependOn(&run_ts_lsp_tests.step);

    const ts_cache_tests = b.addTest(.{ .root_module = ts_cache_pkg });
    const run_ts_cache_tests = b.addRunArtifact(ts_cache_tests);
    dependOnTest(test_step, &run_ts_cache_tests.step, test_filter, "ts_cache");

    const ts_lsp_server_tests = b.addTest(.{ .root_module = ts_lsp_server_pkg });
    if (testMatches(test_filter, "ts_lsp") and testMatches(test_filter, "ts_lsp_server")) {
        // Keep the two large compiler frontends from overlapping when both
        // suites are selected, including the normal single-job test command.
        ts_lsp_server_tests.step.dependOn(&ts_lsp_tests.step);
    }
    const run_ts_lsp_server_tests = b.addRunArtifact(ts_lsp_server_tests);
    dependOnTest(test_step, &run_ts_lsp_server_tests.step, test_filter, "ts_lsp_server");
    const ts_lsp_server_step = b.step("test-ts-lsp-server", "Run only the TypeScript LSP server tests");
    ts_lsp_server_step.dependOn(&run_ts_lsp_server_tests.step);

    const bundler_tests = b.addTest(.{ .root_module = bundler_pkg });
    const run_bundler_tests = b.addRunArtifact(bundler_tests);
    dependOnTest(test_step, &run_bundler_tests.step, test_filter, "bundler");

    const bundler_compat_tests = b.addTest(.{ .root_module = bundler_compat_pkg });
    const run_bundler_compat_tests = b.addRunArtifact(bundler_compat_tests);
    dependOnTest(test_step, &run_bundler_compat_tests.step, test_filter, "bundler_compat");

    // Keep the native harness ABI exports independent of test selection.
    const home_test_test_filters: []const []const u8 = if (home_test_test_filter) |needle| &.{needle} else &.{};
    const home_test_test_root = createPackage(b, "packages/home_test/src/test_root.zig", target, optimize, zig_test_framework);
    home_test_test_root.addImport("bun", compat_pkg);
    home_test_test_root.addImport("home", home_rt_pkg);
    home_test_test_root.addImport("home_rt", home_rt_pkg);
    home_test_test_root.addImport("build_options", build_options_module);
    const home_test_tests = b.addTest(.{ .root_module = home_test_test_root, .filters = home_test_test_filters });
    const run_home_test_tests = b.addRunArtifact(home_test_tests);
    run_home_test_tests.step.dependOn(&install_home_exe.step);
    dependOnTest(test_step, &run_home_test_tests.step, test_filter, "home_test");
    const home_test_step = b.step("test-home-harness", "Run the Home test harness unit artifact");
    home_test_step.dependOn(&run_home_test_tests.step);

    const home_test_bun_tier0_tests = b.addTest(.{
        .root_module = home_test_bun_tier0_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier0_tests = b.addRunArtifact(home_test_bun_tier0_tests);
    dependOnTest(test_step, &run_home_test_bun_tier0_tests.step, test_filter, "home_test_bun_tier0");

    const home_test_bun_tier1_tests = b.addTest(.{
        .root_module = home_test_bun_tier1_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier1_tests = b.addRunArtifact(home_test_bun_tier1_tests);
    dependOnTest(test_step, &run_home_test_bun_tier1_tests.step, test_filter, "home_test_bun_tier1");

    const home_test_bun_tier2_order_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_order_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_order_tests = b.addRunArtifact(home_test_bun_tier2_order_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_order_tests.step, test_filter, "home_test_bun_tier2_order");

    const home_test_bun_tier2_collection_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_collection_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_collection_tests = b.addRunArtifact(home_test_bun_tier2_collection_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_collection_tests.step, test_filter, "home_test_bun_tier2_collection");

    const home_test_bun_tier2_done_callback_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_done_callback_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_done_callback_tests = b.addRunArtifact(home_test_bun_tier2_done_callback_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_done_callback_tests.step, test_filter, "home_test_bun_tier2_done_callback");

    const home_test_bun_tier2_debug_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_debug_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_debug_tests = b.addRunArtifact(home_test_bun_tier2_debug_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_debug_tests.step, test_filter, "home_test_bun_tier2_debug");

    const home_test_bun_tier2_diff_format_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_diff_format_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_diff_format_tests = b.addRunArtifact(home_test_bun_tier2_diff_format_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_diff_format_tests.step, test_filter, "home_test_bun_tier2_diff_format");

    const home_test_bun_tier2_execution_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_execution_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_execution_tests = b.addRunArtifact(home_test_bun_tier2_execution_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_execution_tests.step, test_filter, "home_test_bun_tier2_execution");

    const home_test_bun_tier2_expect_matchers_tests = b.addTest(.{
        .root_module = home_test_bun_tier2_expect_matchers_pkg,
        .filters = &.{"copied Bun"},
    });
    const run_home_test_bun_tier2_expect_matchers_tests = b.addRunArtifact(home_test_bun_tier2_expect_matchers_tests);
    dependOnTest(test_step, &run_home_test_bun_tier2_expect_matchers_tests.step, test_filter, "home_test_bun_tier2_expect_matchers");

    // Volatile operations tests
    const volatile_tests = b.addTest(.{ .root_module = volatile_pkg });
    const run_volatile_tests = b.addRunArtifact(volatile_tests);
    dependOnTest(test_step, &run_volatile_tests.step, test_filter, "volatile");

    // Pantry tests
    const pantry_tests = b.addTest(.{ .root_module = pantry_pkg });
    const run_pantry_tests = b.addRunArtifact(pantry_tests);
    dependOnTest(test_step, &run_pantry_tests.step, test_filter, "pantry");

    // Multi-core non-blocking HTTP server tests (#808)
    const http_server_mod = b.createModule(.{
        .root_source_file = b.path("packages/http/src/server.zig"),
        .target = target,
        .optimize = optimize,
    });
    http_server_mod.link_libc = true;
    const http_server_tests = b.addTest(.{ .root_module = http_server_mod });
    const run_http_server_tests = b.addRunArtifact(http_server_tests);
    dependOnTest(test_step, &run_http_server_tests.step, test_filter, "http");

    // Zero-JIT AOT runtime unit & 100k moving-nursery GC tests (#1074-#1078)
    const aot_rt_tests = b.addTest(.{ .root_module = aot_rt_pkg });
    const run_aot_rt_tests = b.addRunArtifact(aot_rt_tests);
    dependOnTest(test_step, &run_aot_rt_tests.step, test_filter, "aot_rt");

    // TypeScript HIR-to-native AOT compiler spike & hybrid runtime tests (#800, #815, #1070)
    const ts_aot_tests = b.addTest(.{ .root_module = ts_aot_pkg });
    const run_ts_aot_tests = b.addRunArtifact(ts_aot_tests);
    dependOnTest(test_step, &run_ts_aot_tests.step, test_filter, "ts_aot");

    // Cross-compile runtime release target URL & SHA-256 verification tests (#792)
    const compile_target_mod = b.createModule(.{
        .root_source_file = b.path("packages/runtime/src/options_types/home_release_target.zig"),
        .target = target,
        .optimize = optimize,
    });
    const compile_target_tests = b.addTest(.{ .root_module = compile_target_mod });
    const run_compile_target_tests = b.addRunArtifact(compile_target_tests);
    dependOnTest(test_step, &run_compile_target_tests.step, test_filter, "compile_target");

    // WebAssembly (wasm32-wasi) backend unit tests & browser playground compiler (#12)
    const wasm_codegen_test_mod = b.createModule(.{
        .root_source_file = b.path("packages/codegen/src/wasm.zig"),
        .target = target,
        .optimize = optimize,
    });
    wasm_codegen_test_mod.addImport("ast", ast_pkg);
    const wasm_codegen_tests = b.addTest(.{ .root_module = wasm_codegen_test_mod });
    const run_wasm_codegen_tests = b.addRunArtifact(wasm_codegen_tests);
    dependOnTest(test_step, &run_wasm_codegen_tests.step, test_filter, "wasm_codegen");

    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_opt: std.builtin.OptimizeMode = if (@hasField(std.builtin.OptimizeMode, "release_small")) .release_small else .ReleaseSmall;
    const wasm_lexer_mod = b.createModule(.{
        .root_source_file = b.path("packages/lexer/src/lexer.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    const wasm_ast_mod = b.createModule(.{
        .root_source_file = b.path("packages/ast/src/ast.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    wasm_ast_mod.addImport("lexer", wasm_lexer_mod);
    const wasm_diagnostics_mod = b.createModule(.{
        .root_source_file = b.path("packages/diagnostics/src/diagnostics.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    wasm_diagnostics_mod.addImport("ast", wasm_ast_mod);
    const wasm_macros_mod = b.createModule(.{
        .root_source_file = b.path("packages/macros/src/macro_system.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    wasm_macros_mod.addImport("ast", wasm_ast_mod);
    const wasm_parser_mod = b.createModule(.{
        .root_source_file = b.path("packages/parser/src/parser.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    wasm_parser_mod.addImport("lexer", wasm_lexer_mod);
    wasm_parser_mod.addImport("ast", wasm_ast_mod);
    wasm_parser_mod.addImport("diagnostics", wasm_diagnostics_mod);
    wasm_parser_mod.addImport("macros", wasm_macros_mod);
    const wasm_backend_mod = b.createModule(.{
        .root_source_file = b.path("packages/codegen/src/wasm.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    wasm_backend_mod.addImport("ast", wasm_ast_mod);
    const playground_wasm_mod = b.createModule(.{
        .root_source_file = b.path("packages/playground/src/playground_wasm.zig"),
        .target = wasm_target,
        .optimize = wasm_opt,
    });
    playground_wasm_mod.addImport("lexer", wasm_lexer_mod);
    playground_wasm_mod.addImport("ast", wasm_ast_mod);
    playground_wasm_mod.addImport("parser", wasm_parser_mod);
    playground_wasm_mod.addImport("wasm_codegen", wasm_backend_mod);
    const playground_wasm_exe = b.addExecutable(.{
        .name = "home-compiler",
        .root_module = playground_wasm_mod,
    });
    playground_wasm_exe.entry = .disabled;
    playground_wasm_exe.rdynamic = true;
    const install_playground_wasm = b.addInstallArtifact(playground_wasm_exe, .{
        .dest_dir = .{ .override = .{ .custom = "playground" } },
    });
    const playground_wasm_step = b.step("playground-wasm", "Build the wasm32-freestanding Home compiler for the browser playground");
    playground_wasm_step.dependOn(&install_playground_wasm.step);

    // Trust-boundary type validator & real regex engine tests (#789)
    const validation_type_mod = b.createModule(.{
        .root_source_file = b.path("packages/validation/src/type_validator.zig"),
        .target = target,
        .optimize = optimize,
    });
    validation_type_mod.addImport("hir", hir_pkg);
    validation_type_mod.addImport("string_interner", string_interner_pkg);
    validation_type_mod.addImport("ts_lexer", ts_lexer_pkg);
    validation_type_mod.addImport("ts_parser", ts_parser_pkg);
    const validation_type_tests = b.addTest(.{ .root_module = validation_type_mod });
    const run_validation_type_tests = b.addRunArtifact(validation_type_tests);
    dependOnTest(test_step, &run_validation_type_tests.step, test_filter, "validation");

    const validation_rules_mod = b.createModule(.{
        .root_source_file = b.path("packages/validation/src/rules.zig"),
        .target = target,
        .optimize = optimize,
    });
    const validation_rules_tests = b.addTest(.{ .root_module = validation_rules_mod });
    const run_validation_rules_tests = b.addRunArtifact(validation_rules_tests);
    dependOnTest(test_step, &run_validation_rules_tests.step, test_filter, "validation");

    // ════════════════════════════════════════════════════════════════
    // Diagnostic snapshot tests
    // ════════════════════════════════════════════════════════════════
    //
    // Runs the `home` compiler against representative bad programs in
    // `tests/diagnostics/cases/` and compares stderr to checked-in
    // `.expected` snapshots. Any drift in error-message UX fails CI.
    //
    //   zig build test-diagnostics                # verify
    //   zig build test-diagnostics -- --update    # accept new output
    //
    // The harness depends on a freshly-installed `home` binary so it
    // tests what users actually get.
    const diag_harness = b.addExecutable(.{
        .name = "diagnostic-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/diagnostics/harness.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const run_diag_harness = b.addRunArtifact(diag_harness);
    run_diag_harness.step.dependOn(b.getInstallStep());
    run_diag_harness.addArg(b.root.root_dir.path orelse ".");
    run_diag_harness.addFileArg(exe.getEmittedBin());
    run_diag_harness.addPassthruArgs();

    const test_diagnostics_step = b.step(
        "test-diagnostics",
        "Run diagnostic snapshot tests (pass --update to refresh snapshots)",
    );
    test_diagnostics_step.dependOn(&run_diag_harness.step);

    // Fold into the umbrella `test` step so `zig build test` covers
    // diagnostic regressions too.
    dependOnTest(test_step, &run_diag_harness.step, test_filter, "diagnostics");

    // ════════════════════════════════════════════════════════════════
    // Fuzzing (issue #10)
    // ════════════════════════════════════════════════════════════════
    //
    // Mutation-based fuzzer for the lexer (`home parse`) and parser
    // (`home ast`). Runs the compiler in a subprocess per iteration so
    // we can enforce a hard wall-clock timeout — the parser is known
    // to infinite-loop on certain malformed inputs (issue #16) and an
    // in-process fuzzer would wedge itself.
    //
    //   zig build fuzz                        # both targets, 60s budget total
    //   zig build fuzz-lexer                  # lexer only
    //   zig build fuzz-parser                 # parser only
    //   zig build fuzz -- --seconds 30        # custom budget
    //
    // The harness fails (exits non-zero) only on actual crashes
    // (signal / unexpected exit code). Timeouts are saved as findings
    // for issue #16 but do NOT fail the build.
    const fuzz_harness = b.addExecutable(.{
        .name = "fuzz-harness",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz/harness.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // Per-target run helpers. Each gets its own RunArtifact so the
    // step graph stays clean.
    const fuzz_lexer_run = b.addRunArtifact(fuzz_harness);
    fuzz_lexer_run.step.dependOn(b.getInstallStep());
    fuzz_lexer_run.addArg(b.root.root_dir.path orelse ".");
    fuzz_lexer_run.addFileArg(exe.getEmittedBin());
    fuzz_lexer_run.addArg("lex");
    fuzz_lexer_run.addPassthruArgs();

    const fuzz_parser_run = b.addRunArtifact(fuzz_harness);
    fuzz_parser_run.step.dependOn(b.getInstallStep());
    fuzz_parser_run.addArg(b.root.root_dir.path orelse ".");
    fuzz_parser_run.addFileArg(exe.getEmittedBin());
    fuzz_parser_run.addArg("parse");
    fuzz_parser_run.addPassthruArgs();

    const fuzz_all_run = b.addRunArtifact(fuzz_harness);
    fuzz_all_run.step.dependOn(b.getInstallStep());
    fuzz_all_run.addArg(b.root.root_dir.path orelse ".");
    fuzz_all_run.addFileArg(exe.getEmittedBin());
    fuzz_all_run.addArg("all");
    fuzz_all_run.addPassthruArgs();

    const fuzz_lexer_step = b.step(
        "fuzz-lexer",
        "Fuzz the lexer (subprocess-isolated; timeouts logged, crashes fail)",
    );
    fuzz_lexer_step.dependOn(&fuzz_lexer_run.step);

    const fuzz_parser_step = b.step(
        "fuzz-parser",
        "Fuzz the parser (subprocess-isolated; timeouts logged, crashes fail)",
    );
    fuzz_parser_step.dependOn(&fuzz_parser_run.step);

    const fuzz_step = b.step(
        "fuzz",
        "Fuzz lexer + parser (umbrella; pass --seconds N to size the budget)",
    );
    fuzz_step.dependOn(&fuzz_all_run.step);

    // Test zig-test-framework integration (only if framework is available)
    if (zig_test_framework) |tf| {
        const framework_integration_mod = b.createModule(.{
            .root_source_file = b.path("packages/build/test_framework_integration.zig"),
            .target = target,
            .optimize = optimize,
        });
        framework_integration_mod.addImport("zig-test-framework", tf);

        const framework_integration_tests = b.addTest(.{ .root_module = framework_integration_mod });
        const run_framework_integration_tests = b.addRunArtifact(framework_integration_tests);

        const framework_test_step = b.step("test-framework", "Test zig-test-framework integration");
        framework_test_step.dependOn(&run_framework_integration_tests.step);

        // Coverage test runner executable
        const coverage_runner = b.addExecutable(.{
            .name = "coverage-runner",
            .root_module = b.createModule(.{
                .root_source_file = b.path("packages/build/test_with_coverage.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        coverage_runner.root_module.addImport("zig-test-framework", tf);
        b.installArtifact(coverage_runner);

        const run_coverage_runner = b.addRunArtifact(coverage_runner);
        const coverage_step = b.step("coverage", "Run coverage test runner");
        coverage_step.dependOn(&run_coverage_runner.step);
    }

    // Parallel test runner with caching and benchmarking
    // Parallel build demo
    const parallel_build_demo = b.addExecutable(.{
        .name = "parallel-build-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("packages/build/src/parallel_build_demo.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    const install_parallel_build_demo = b.addInstallArtifact(parallel_build_demo, .{});

    const run_parallel_build = b.addRunArtifact(parallel_build_demo);
    run_parallel_build.addPassthruArgs();

    const parallel_build_step = b.step("parallel-build", "Run parallel build demo");
    parallel_build_step.dependOn(&install_parallel_build_demo.step);
    parallel_build_step.dependOn(&run_parallel_build.step);

    // Lexer benchmark suite
    const lexer_bench = b.addExecutable(.{
        .name = "lexer_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/lexer_bench.zig"),
            .target = target,
            .optimize = opt_fast,
        }),
    });

    lexer_bench.root_module.addAnonymousImport("lexer", .{
        .root_source_file = b.path("packages/lexer/src/lexer.zig"),
    });
    lexer_bench.root_module.addAnonymousImport("token", .{
        .root_source_file = b.path("packages/lexer/src/token.zig"),
    });

    const install_lexer_bench = b.addInstallArtifact(lexer_bench, .{});

    const run_lexer_bench = b.addRunArtifact(lexer_bench);

    // Parser benchmark suite - use home module
    const parser_bench = b.addExecutable(.{
        .name = "parser_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/parser_bench.zig"),
            .target = target,
            .optimize = opt_fast,
        }),
    });

    parser_bench.root_module.addImport("home", home_module);
    parser_bench.root_module.link_libc = true;

    const install_parser_bench = b.addInstallArtifact(parser_bench, .{});

    const run_parser_bench = b.addRunArtifact(parser_bench);

    const bench_step = b.step("bench", "Run all benchmarks");
    bench_step.dependOn(&install_lexer_bench.step);
    bench_step.dependOn(&install_parser_bench.step);
    bench_step.dependOn(&run_lexer_bench.step);
    bench_step.dependOn(&run_parser_bench.step);

    // ═══════════════════════════════════════════════════════════════
    // Examples
    // ═══════════════════════════════════════════════════════════════

    // HTTP Router Example
    const http_router_example = b.addExecutable(.{
        .name = "http_router_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/http_router_example.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    http_router_example.root_module.addImport("http_router", http_router_module);
    const install_http_router_example = b.addInstallArtifact(http_router_example, .{});

    const run_http_router_example = b.addRunArtifact(http_router_example);
    const http_router_example_step = b.step("example-router", "Run HTTP router example");
    http_router_example_step.dependOn(&install_http_router_example.step);
    http_router_example_step.dependOn(&run_http_router_example.step);

    // Craft Example
    const craft_example = b.addExecutable(.{
        .name = "craft_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/craft_example.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    craft_example.root_module.addImport("craft", craft_module);
    craft_example.root_module.addImport("http_router", http_router_module);
    const install_craft_example = b.addInstallArtifact(craft_example, .{});

    const run_craft_example = b.addRunArtifact(craft_example);
    const craft_example_step = b.step("example-craft", "Run Craft integration example");
    craft_example_step.dependOn(&install_craft_example.step);
    craft_example_step.dependOn(&run_craft_example.step);

    // Full-Stack Example (HTTP + Craft)
    const fullstack_example = b.addExecutable(.{
        .name = "fullstack_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/full_stack_craft.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    fullstack_example.root_module.addImport("http_router", http_router_module);
    fullstack_example.root_module.addImport("craft", craft_module);
    const install_fullstack_example = b.addInstallArtifact(fullstack_example, .{});

    const run_fullstack_example = b.addRunArtifact(fullstack_example);
    const fullstack_example_step = b.step("example-fullstack", "Run full-stack example (HTTP + Craft)");
    fullstack_example_step.dependOn(&install_fullstack_example.step);
    fullstack_example_step.dependOn(&run_fullstack_example.step);

    // Queue Example
    const queue_example = b.addExecutable(.{
        .name = "queue_example",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/queue_example.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    queue_example.root_module.addImport("queue", queue_pkg);
    queue_example.root_module.link_libc = true;
    const install_queue_example = b.addInstallArtifact(queue_example, .{});

    const run_queue_example = b.addRunArtifact(queue_example);
    const queue_example_step = b.step("example-queue", "Run queue system example");
    queue_example_step.dependOn(&install_queue_example.step);
    queue_example_step.dependOn(&run_queue_example.step);

    // Database Example (uses vendored SQLite via `database_pkg`; skip on Windows and cross-compilation)
    const is_windows = target.result.os.tag == .windows;
    const is_native = target.query.isNative();

    if (!is_windows and is_native) {
        const database_example = b.addExecutable(.{
            .name = "database_example",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/database_example.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        database_example.root_module.addImport("database", database_pkg);
        database_example.root_module.link_libc = true;
        const install_database_example = b.addInstallArtifact(database_example, .{});

        const run_database_example = b.addRunArtifact(database_example);
        const database_example_step = b.step("example-database", "Run database example");
        database_example_step.dependOn(&install_database_example.step);
        database_example_step.dependOn(&run_database_example.step);
    }

    // Generals Engine Example (C&C Generals recreation - macOS only).
    // Opt-in via `-Dgenerals=true` to keep the default build fast.
    const is_macos = target.result.os.tag == .macos;
    const build_generals = b.option(bool, "generals", "Build the C&C Generals engine example (macOS only)") orelse false;

    if (is_macos and build_generals) {
        const generals_example = b.addExecutable(.{
            .name = "generals",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/generals_engine_example.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        // Add graphics packages
        generals_example.root_module.addImport("opengl", opengl_pkg);
        generals_example.root_module.addImport("openal", openal_pkg);
        generals_example.root_module.addImport("input", input_pkg);
        generals_example.root_module.addImport("cocoa", cocoa_pkg);
        generals_example.root_module.addImport("renderer", renderer_pkg);
        generals_example.root_module.addImport("particles", particles_pkg);
        generals_example.root_module.addImport("shaders", shaders_pkg);
        // Add game development packages
        generals_example.root_module.addImport("game", game_pkg);
        generals_example.root_module.addImport("game_loop", game_loop_pkg);
        generals_example.root_module.addImport("game_assets", game_assets_pkg);
        generals_example.root_module.addImport("game_ai", game_ai_pkg);
        generals_example.root_module.addImport("game_ecs", game_ecs_pkg);
        generals_example.root_module.addImport("game_pathfinding", game_pathfinding_pkg);
        generals_example.root_module.addImport("game_network", game_network_pkg);
        generals_example.root_module.addImport("game_replay", game_replay_pkg);
        generals_example.root_module.addImport("game_mods", game_mods_pkg);
        // W3D model loading
        const w3d_loader_pkg = createPackage(b, "packages/game/src/w3d_loader.zig", target, optimize, zig_test_framework);
        generals_example.root_module.addImport("w3d_loader", w3d_loader_pkg);

        // Resolve Xcode SDK so frameworks like Cocoa/OpenGL/OpenAL/AudioToolbox
        // are findable under the Pantry-pinned Zig 0.17 dev toolchain.
        const sdk_path = macosSdkPath(b, target);
        const fw_path = b.fmt("{s}/System/Library/Frameworks", .{sdk_path});
        const lib_path = b.fmt("{s}/usr/lib", .{sdk_path});
        generals_example.root_module.addSystemFrameworkPath(.{ .cwd_relative = fw_path });
        generals_example.root_module.addLibraryPath(.{ .cwd_relative = lib_path });

        // Link macOS frameworks
        generals_example.root_module.linkFramework("Cocoa", .{});
        generals_example.root_module.linkFramework("OpenGL", .{});
        generals_example.root_module.linkFramework("OpenAL", .{});
        generals_example.root_module.linkFramework("AudioToolbox", .{});
        generals_example.root_module.link_libc = true;
        b.installArtifact(generals_example);

        const run_generals_example = b.addRunArtifact(generals_example);
        const generals_example_step = b.step("generals", "Run C&C Generals engine example");
        generals_example_step.dependOn(&run_generals_example.step);
    }

    // Run all examples
    const examples_step = b.step("examples", "Run all examples");
    examples_step.dependOn(&run_http_router_example.step);
    examples_step.dependOn(&run_craft_example.step);
    examples_step.dependOn(&run_fullstack_example.step);
    examples_step.dependOn(&run_queue_example.step);

    // ═══════════════════════════════════════════════════════════════
    // Additional Build Modes
    // ═══════════════════════════════════════════════════════════════

    // Debug build (with debug symbols and runtime safety)
    const debug_exe = b.addExecutable(.{
        .name = "home-debug",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = opt_debug,
            .link_libc = true,
        }),
    });
    debug_exe.stack_size = 32 * 1024 * 1024;
    if (enable_sanitize_thread) debug_exe.root_module.sanitize_thread = true;
    if (enable_sanitize_undefined) debug_exe.root_module.sanitize_c = .full;
    debug_exe.root_module.addImport("lexer", lexer_pkg);
    debug_exe.root_module.addImport("ast", ast_pkg);
    debug_exe.root_module.addImport("parser", parser_pkg);
    debug_exe.root_module.addImport("types", types_pkg);
    debug_exe.root_module.addImport("interpreter", interpreter_pkg);
    debug_exe.root_module.addImport("codegen", codegen_pkg);
    debug_exe.root_module.addImport("compiler", compiler_pkg);
    debug_exe.root_module.addImport("optimizer", optimizer_pkg);
    debug_exe.root_module.addImport("formatter", formatter_pkg);
    debug_exe.root_module.addImport("linter", linter_pkg);
    debug_exe.root_module.addImport("macros", macros_pkg);
    debug_exe.root_module.addImport("traits", traits_pkg);
    debug_exe.root_module.addImport("threading", threading_pkg);
    debug_exe.root_module.addImport("diagnostics", diagnostics_pkg);
    debug_exe.root_module.addImport("comptime", comptime_pkg);
    debug_exe.root_module.addImport("pkg_manager", pkg_manager_pkg);
    debug_exe.root_module.addImport("queue", queue_pkg);
    debug_exe.root_module.addImport("database", database_pkg);
    debug_exe.root_module.addImport("ir_cache", cache_pkg);
    debug_exe.root_module.addImport("collections", collections_pkg);
    debug_exe.root_module.addImport("json", json_pkg);
    debug_exe.root_module.addImport("file", file_pkg);
    debug_exe.root_module.addImport("network", network_pkg);
    debug_exe.root_module.addImport("http", http_pkg);
    debug_exe.root_module.addImport("cloud", cloud_pkg);
    debug_exe.root_module.addImport("home_test", home_test_pkg);
    debug_exe.root_module.linkLibrary(tsc_cli_lib);
    debug_exe.root_module.linkLibrary(ts_aot_lib);
    if (!enable_jsc) {
        if (tool_runner_lib_opt) |tr_lib| {
            debug_exe.root_module.linkLibrary(tr_lib);
            if (tool_use_zig_js) {
                linkZigJs(b, debug_exe.root_module, configured_zig_js_root);
            } else if (target.result.os.tag == .macos) {
                debug_exe.root_module.linkFramework("JavaScriptCore", .{});
            }
            if (target.result.os.tag == .macos) linkMacosSqlite(b, debug_exe.root_module, target);
        }
    }
    debug_exe.root_module.addImport("build_options", build_options_module);
    if (enable_jsc) {
        debug_exe.root_module.addImport("home", home_rt_pkg);
        debug_exe.root_module.addImport("home_rt", home_rt_pkg);
    }

    const install_debug = b.addInstallArtifact(debug_exe, .{});
    const debug_step = b.step("debug", "Build Home compiler in Debug mode (with safety checks)");
    debug_step.dependOn(&install_debug.step);

    if (enable_jsc) {
        const run_bake_production_test = b.addSystemCommand(&.{"bash"});
        run_bake_production_test.addFileArg(b.path("packages/runtime/test/bake-production/run.sh"));
        run_bake_production_test.addArtifactArg(debug_exe);

        const bake_production_test_step = b.step(
            "test-bake-production",
            "Run the Bake production build integration test",
        );
        bake_production_test_step.dependOn(&run_bake_production_test.step);
        dependOnTest(test_step, &run_bake_production_test.step, test_filter, "bake-production");

        const run_bake_development_test = b.addSystemCommand(&.{"python3"});
        run_bake_development_test.addFileArg(b.path("packages/runtime/test/bake-development/run.py"));
        run_bake_development_test.addArtifactArg(debug_exe);

        const bake_development_test_step = b.step(
            "test-bake-development",
            "Run the Bake development server and HMR integration test",
        );
        bake_development_test_step.dependOn(&run_bake_development_test.step);
        // HTML development routes require the optional lol-html C API. Keep
        // the explicit step available so missing native setup fails clearly,
        // but only add it to the aggregate test gate when that library linked.
        if (have_lolhtml) {
            dependOnTest(test_step, &run_bake_development_test.step, test_filter, "bake-development");
        }
    }

    // Release-safe build (optimized but with runtime safety)
    const release_safe_exe = b.addExecutable(.{
        .name = "home-release-safe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = opt_safe,
            .link_libc = true,
        }),
    });
    release_safe_exe.stack_size = 32 * 1024 * 1024;
    release_safe_exe.root_module.addImport("lexer", lexer_pkg);
    release_safe_exe.root_module.addImport("ast", ast_pkg);
    release_safe_exe.root_module.addImport("parser", parser_pkg);
    release_safe_exe.root_module.addImport("types", types_pkg);
    release_safe_exe.root_module.addImport("interpreter", interpreter_pkg);
    release_safe_exe.root_module.addImport("codegen", codegen_pkg);
    release_safe_exe.root_module.addImport("formatter", formatter_pkg);
    release_safe_exe.root_module.addImport("linter", linter_pkg);
    release_safe_exe.root_module.addImport("traits", traits_pkg);
    release_safe_exe.root_module.addImport("threading", threading_pkg);
    release_safe_exe.root_module.addImport("diagnostics", diagnostics_pkg);
    release_safe_exe.root_module.addImport("comptime", comptime_pkg);
    release_safe_exe.root_module.addImport("pkg_manager", pkg_manager_pkg);
    release_safe_exe.root_module.addImport("queue", queue_pkg);
    release_safe_exe.root_module.addImport("database", database_pkg);
    release_safe_exe.root_module.addImport("ir_cache", cache_pkg);
    release_safe_exe.root_module.addImport("collections", collections_pkg);
    release_safe_exe.root_module.addImport("json", json_pkg);
    release_safe_exe.root_module.addImport("file", file_pkg);
    release_safe_exe.root_module.addImport("network", network_pkg);
    release_safe_exe.root_module.addImport("http", http_pkg);
    release_safe_exe.root_module.addImport("build_options", build_options_module);
    if (enable_jsc) {
        release_safe_exe.root_module.addImport("home", home_rt_pkg);
        release_safe_exe.root_module.addImport("home_rt", home_rt_pkg);
    }
    release_safe_exe.root_module.addImport("cloud", cloud_pkg);
    release_safe_exe.root_module.addImport("compiler", compiler_pkg);
    release_safe_exe.root_module.addImport("home_test", home_test_pkg);
    release_safe_exe.root_module.linkLibrary(tsc_cli_lib);
    release_safe_exe.root_module.linkLibrary(ts_aot_lib);
    if (!enable_jsc) {
        if (tool_runner_lib_opt) |tr_lib| {
            release_safe_exe.root_module.linkLibrary(tr_lib);
            if (tool_use_zig_js) {
                linkZigJs(b, release_safe_exe.root_module, configured_zig_js_root);
            } else if (target.result.os.tag == .macos) {
                release_safe_exe.root_module.linkFramework("JavaScriptCore", .{});
            }
            if (target.result.os.tag == .macos) linkMacosSqlite(b, release_safe_exe.root_module, target);
        }
    }
    release_safe_exe.root_module.addImport("macros", macros_pkg);
    release_safe_exe.root_module.addImport("optimizer", optimizer_pkg);

    const install_release_safe = b.addInstallArtifact(release_safe_exe, .{});
    const release_safe_step = b.step("release-safe", "Build Home compiler in ReleaseSafe mode (optimized with safety)");
    release_safe_step.dependOn(&install_release_safe.step);

    // Release-small build (optimize for size)
    const release_small_exe = b.addExecutable(.{
        .name = "home-release-small",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = opt_small,
            .link_libc = true,
        }),
    });
    release_small_exe.stack_size = 32 * 1024 * 1024;
    release_small_exe.root_module.addImport("lexer", lexer_pkg);
    release_small_exe.root_module.addImport("ast", ast_pkg);
    release_small_exe.root_module.addImport("parser", parser_pkg);
    release_small_exe.root_module.addImport("types", types_pkg);
    release_small_exe.root_module.addImport("interpreter", interpreter_pkg);
    release_small_exe.root_module.addImport("codegen", codegen_pkg);
    release_small_exe.root_module.addImport("formatter", formatter_pkg);
    release_small_exe.root_module.addImport("linter", linter_pkg);
    release_small_exe.root_module.addImport("traits", traits_pkg);
    release_small_exe.root_module.addImport("threading", threading_pkg);
    release_small_exe.root_module.addImport("diagnostics", diagnostics_pkg);
    release_small_exe.root_module.addImport("comptime", comptime_pkg);
    release_small_exe.root_module.addImport("pkg_manager", pkg_manager_pkg);
    release_small_exe.root_module.addImport("queue", queue_pkg);
    release_small_exe.root_module.addImport("database", database_pkg);
    release_small_exe.root_module.addImport("ir_cache", cache_pkg);
    release_small_exe.root_module.addImport("collections", collections_pkg);
    release_small_exe.root_module.addImport("json", json_pkg);
    release_small_exe.root_module.addImport("file", file_pkg);
    release_small_exe.root_module.addImport("network", network_pkg);
    release_small_exe.root_module.addImport("http", http_pkg);
    release_small_exe.root_module.addImport("build_options", build_options_module);
    if (enable_jsc) {
        release_small_exe.root_module.addImport("home", home_rt_pkg);
        release_small_exe.root_module.addImport("home_rt", home_rt_pkg);
    }
    release_small_exe.root_module.addImport("cloud", cloud_pkg);
    release_small_exe.root_module.addImport("compiler", compiler_pkg);
    release_small_exe.root_module.addImport("home_test", home_test_pkg);
    release_small_exe.root_module.linkLibrary(tsc_cli_lib);
    release_small_exe.root_module.linkLibrary(ts_aot_lib);
    if (!enable_jsc) {
        if (tool_runner_lib_opt) |tr_lib| {
            release_small_exe.root_module.linkLibrary(tr_lib);
            if (tool_use_zig_js) {
                linkZigJs(b, release_small_exe.root_module, configured_zig_js_root);
            } else if (target.result.os.tag == .macos) {
                release_small_exe.root_module.linkFramework("JavaScriptCore", .{});
            }
            if (target.result.os.tag == .macos) linkMacosSqlite(b, release_small_exe.root_module, target);
        }
    }
    release_small_exe.root_module.addImport("macros", macros_pkg);
    release_small_exe.root_module.addImport("optimizer", optimizer_pkg);

    const install_release_small = b.addInstallArtifact(release_small_exe, .{});
    const release_small_step = b.step("release-small", "Build Home compiler in ReleaseSmall mode (optimized for size)");
    release_small_step.dependOn(&install_release_small.step);

    // Release-fast build (max performance, no safety, LTO).
    // §5.A.4 — PGO + LTO build flag for the Home toolchain itself.
    // PGO requires a profile-collection run; the LTO bit lights up
    // here. To collect a profile: run a corpus through the resulting
    // binary, then re-link with the captured `.profdata`. Documented
    // in CONTRIBUTING.md (Phase 5 follow-up).
    const release_fast_exe = b.addExecutable(.{
        .name = "home-release-fast",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .strip = strip_executables,
            .optimize = opt_fast,
            .link_libc = true,
        }),
    });
    release_fast_exe.stack_size = 32 * 1024 * 1024;
    release_fast_exe.root_module.addImport("lexer", lexer_pkg);
    release_fast_exe.root_module.addImport("ast", ast_pkg);
    release_fast_exe.root_module.addImport("parser", parser_pkg);
    release_fast_exe.root_module.addImport("types", types_pkg);
    release_fast_exe.root_module.addImport("interpreter", interpreter_pkg);
    release_fast_exe.root_module.addImport("codegen", codegen_pkg);
    release_fast_exe.root_module.addImport("formatter", formatter_pkg);
    release_fast_exe.root_module.addImport("linter", linter_pkg);
    release_fast_exe.root_module.addImport("traits", traits_pkg);
    release_fast_exe.root_module.addImport("threading", threading_pkg);
    release_fast_exe.root_module.addImport("diagnostics", diagnostics_pkg);
    release_fast_exe.root_module.addImport("comptime", comptime_pkg);
    release_fast_exe.root_module.addImport("pkg_manager", pkg_manager_pkg);
    release_fast_exe.root_module.addImport("queue", queue_pkg);
    release_fast_exe.root_module.addImport("database", database_pkg);
    release_fast_exe.root_module.addImport("ir_cache", cache_pkg);
    release_fast_exe.root_module.addImport("collections", collections_pkg);
    release_fast_exe.root_module.addImport("json", json_pkg);
    release_fast_exe.root_module.addImport("file", file_pkg);
    release_fast_exe.root_module.addImport("network", network_pkg);
    release_fast_exe.root_module.addImport("http", http_pkg);
    release_fast_exe.root_module.addImport("build_options", build_options_module);
    if (enable_jsc) {
        release_fast_exe.root_module.addImport("home", home_rt_pkg);
        release_fast_exe.root_module.addImport("home_rt", home_rt_pkg);
    }
    release_fast_exe.root_module.addImport("cloud", cloud_pkg);
    release_fast_exe.root_module.addImport("compiler", compiler_pkg);
    release_fast_exe.root_module.addImport("home_test", home_test_pkg);
    release_fast_exe.root_module.linkLibrary(tsc_cli_lib);
    release_fast_exe.root_module.linkLibrary(ts_aot_lib);
    if (!enable_jsc) {
        if (tool_runner_lib_opt) |tr_lib| {
            release_fast_exe.root_module.linkLibrary(tr_lib);
            if (tool_use_zig_js) {
                linkZigJs(b, release_fast_exe.root_module, configured_zig_js_root);
            } else if (target.result.os.tag == .macos) {
                release_fast_exe.root_module.linkFramework("JavaScriptCore", .{});
            }
            if (target.result.os.tag == .macos) linkMacosSqlite(b, release_fast_exe.root_module, target);
        }
    }
    release_fast_exe.root_module.addImport("macros", macros_pkg);
    release_fast_exe.root_module.addImport("optimizer", optimizer_pkg);
    // LTO is enabled by default for ReleaseFast under modern Zig
    // (whole-program optimization across modules). The §11.11
    // Tier 1 ~10–20% speedup baseline kicks in here automatically.
    const install_release_fast = b.addInstallArtifact(release_fast_exe, .{});
    const release_fast_step = b.step("release-fast", "Build Home compiler in ReleaseFast mode with LTO (max perf, no runtime safety)");
    release_fast_step.dependOn(&install_release_fast.step);

    // Requesting emitted docs changes the compile command even when the docs
    // step is not selected. Keep that work off the installed executable so
    // ordinary builds and native test builds do not also generate API docs.
    // The dedicated artifact shares all module imports and generated inputs.
    const docs_exe = b.addExecutable(.{
        .name = "home-docs",
        .root_module = exe.root_module,
    });
    docs_exe.step.dependOn(&exe.step);
    const docs_install = b.addInstallDirectory(.{
        .source_dir = docs_exe.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });

    const docs_step = b.step("docs", "Generate documentation for Home");
    docs_step.dependOn(&docs_install.step);

    // Lightweight compile-check gate for standalone packages so Zig version
    // upgrades catch bitrot immediately (`zig build check-packages`).
    const check_packages_step = b.step("check-packages", "Compile-check standalone packages without executing tests");
    const standalone_roots = [_]struct { name: []const u8, path: []const u8 }{
        .{ .name = "check-platform", .path = "packages/platform/src/platform.zig" },
        .{ .name = "check-i18n", .path = "packages/i18n/src/i18n.zig" },
        .{ .name = "check-events", .path = "packages/events/src/events.zig" },
        .{ .name = "check-config", .path = "packages/config/src/config.zig" },
        .{ .name = "check-http-client", .path = "packages/http-client/src/client.zig" },
        .{ .name = "check-mail", .path = "packages/mail/src/mail.zig" },
        .{ .name = "check-fuzz", .path = "packages/fuzz/src/fuzz.zig" },
        .{ .name = "check-capnproto", .path = "packages/serialization/src/capnproto.zig" },
    };
    for (standalone_roots) |pkg| {
        const mod = b.createModule(.{
            .root_source_file = b.path(pkg.path),
            .target = target,
            .optimize = optimize,
        });
        if (std.mem.eql(u8, pkg.name, "check-events")) {
            mod.addImport("threading", threading_pkg);
        }
        const chk = b.addTest(.{
            .name = pkg.name,
            .root_module = mod,
        });
        check_packages_step.dependOn(&chk.step);
    }
}
