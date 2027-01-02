const std = @import("std");
const builtin = @import("builtin");
const native_os = builtin.os.tag;
const lexer_mod = @import("lexer");
const Lexer = lexer_mod.Lexer;
const Token = lexer_mod.Token;
const Parser = @import("parser").Parser;
const ast = @import("ast");
const Interpreter = @import("interpreter").Interpreter;
const codegen_mod = @import("codegen");
const NativeCodegen = codegen_mod.NativeCodegen;
const Aarch64NativeCodegen = codegen_mod.Aarch64NativeCodegen;
const TypeRegistry = codegen_mod.TypeRegistry;
const HomeKernelCodegen = codegen_mod.HomeKernelCodegen;
const types_mod = @import("types");
const TypeChecker = types_mod.TypeChecker;
const axioms_mod = types_mod.axioms;
const contract_verifier_mod = types_mod.contract_verifier;
const comptime_mod = @import("comptime");
const ComptimeValueStore = comptime_mod.integration.ComptimeValueStore;
const Formatter = @import("formatter").Formatter;
const threading_mod = @import("threading");
comptime {
    _ = threading_mod.c_abi;
    _ = codegen_mod.native_allocator;
}
const DiagnosticReporter = @import("diagnostics").DiagnosticReporter;
const EnhancedReporter = @import("diagnostics").enhanced_reporter.EnhancedReporter;
const BorrowCheckPass = @import("compiler").BorrowCheckPass;
const optimizer_mod = @import("optimizer");
const PassManager = optimizer_mod.PassManager;
const MacroSystem = @import("macros").MacroSystem;
const pkg_manager_mod = @import("pkg_manager");
const PackageManager = pkg_manager_mod.PackageManager;
const AuthManager = pkg_manager_mod.AuthManager;
const ir_cache_mod = @import("ir_cache");
const IncrementalCompiler = ir_cache_mod.IncrementalCompiler;
const build_options = @import("build_options");
const profiler_mod = @import("profiler.zig");
const AllocationProfiler = profiler_mod.AllocationProfiler;
const repl = @import("repl.zig");
const lint_cmd = @import("lint_command.zig");
const dx_cli = @import("dx_cli.zig");
const mcp_server = @import("mcp_server.zig");
const rewrite_engine = @import("rewrite_engine.zig");
const package_cmd = @import("package_command.zig");
const build_cli_options = @import("build_cli_options.zig");
const home_test = @import("home_test");
// `home tsc` / `home lsp` (TS) / `home run --check` are compiled in the isolated
// `libhome-tsc-cli.a` static archive (#855 bounded-memory builds).
const tsc_cli = struct {
    pub const RunCheckCliOverrides = struct {
        check: ?bool = null,
        sound: ?bool = null,
        no_cache: bool = false,
    };

    extern fn home_tsc_run_cli(environ_ptr: *const anyopaque, args_ptr: [*]const [*:0]const u8, args_len: usize) callconv(.c) c_int;
    extern fn home_tsc_run_check_entry(
        io_ptr: *const anyopaque,
        environ_ptr: *const anyopaque,
        path_ptr: [*]const u8,
        path_len: usize,
        check_override: i8,
        sound_override: i8,
        no_cache: u8,
    ) callconv(.c) c_int;
    extern fn home_tsc_lsp_init_caps(out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int;
    extern fn home_tsc_lsp_document_uri_is_home(msg_ptr: [*]const u8, msg_len: usize) callconv(.c) c_int;
    extern fn home_tsc_lsp_create_default() callconv(.c) ?*anyopaque;
    extern fn home_tsc_lsp_create_for_root(root_ptr: [*]const u8, root_len: usize) callconv(.c) ?*anyopaque;
    extern fn home_tsc_lsp_destroy(handle: ?*anyopaque) callconv(.c) void;
    extern fn home_tsc_lsp_handle(
        handle: *anyopaque,
        msg_ptr: [*]const u8,
        msg_len: usize,
        out_ptr: *?[*]u8,
        out_len: *usize,
        err_name_ptr: *?[*:0]const u8,
    ) callconv(.c) c_int;
    extern fn home_tsc_lsp_take_diag(handle: *anyopaque, out_ptr: *?[*]u8, out_len: *usize) callconv(.c) c_int;
    extern fn home_tsc_free_bytes(ptr: ?[*]u8, len: usize) callconv(.c) void;

    pub fn run(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, args: []const [:0]const u8) !void {
        var ptrs = try allocator.alloc([*:0]const u8, args.len);
        defer allocator.free(ptrs);
        for (args, 0..) |a, i| ptrs[i] = a.ptr;
        if (home_tsc_run_cli(@ptrCast(environ), ptrs.ptr, ptrs.len) != 0) {
            std.process.exit(1);
        }
    }

    pub fn runCheckEntry(
        env_ptr: *const std.process.Environ,
        environ: *const std.process.Environ.Map,
        file_path: []const u8,
        cli: RunCheckCliOverrides,
    ) void {
        const check_ov: i8 = if (cli.check) |b| (if (b) 1 else 0) else -1;
        const sound_ov: i8 = if (cli.sound) |b| (if (b) 1 else 0) else -1;
        const rc = home_tsc_run_check_entry(
            @ptrCast(env_ptr),
            @ptrCast(environ),
            file_path.ptr,
            file_path.len,
            check_ov,
            sound_ov,
            if (cli.no_cache) 1 else 0,
        );
        if (rc != 0) std.process.exit(1);
    }

    pub fn initCapabilities(allocator: std.mem.Allocator) ![]u8 {
        var ptr: ?[*]u8 = null;
        var len: usize = 0;
        if (home_tsc_lsp_init_caps(&ptr, &len) != 0 or ptr == null) return error.OutOfMemory;
        defer home_tsc_free_bytes(ptr, len);
        return try allocator.dupe(u8, ptr.?[0..len]);
    }

    pub fn documentUriIsHome(message: []const u8) bool {
        return home_tsc_lsp_document_uri_is_home(message.ptr, message.len) != 0;
    }

    pub const LspHandle = struct {
        raw: *anyopaque,

        pub fn create() !LspHandle {
            const h = home_tsc_lsp_create_default() orelse return error.OutOfMemory;
            return .{ .raw = h };
        }

        pub fn createForRoot(root: ?[]const u8) !LspHandle {
            const h = if (root) |r|
                home_tsc_lsp_create_for_root(r.ptr, r.len)
            else
                home_tsc_lsp_create_default();
            return .{ .raw = h orelse return error.OutOfMemory };
        }

        pub fn destroy(self: LspHandle) void {
            home_tsc_lsp_destroy(self.raw);
        }

        pub fn handle(self: LspHandle, allocator: std.mem.Allocator, message: []const u8, err_out: *?[]const u8) !?[]u8 {
            var ptr: ?[*]u8 = null;
            var len: usize = 0;
            var err_z: ?[*:0]const u8 = null;
            if (home_tsc_lsp_handle(self.raw, message.ptr, message.len, &ptr, &len, &err_z) != 0) {
                err_out.* = if (err_z) |z| std.mem.span(z) else "InternalError";
                return error.LspHandleFailed;
            }
            if (ptr == null or len == 0) return null;
            defer home_tsc_free_bytes(ptr, len);
            return try allocator.dupe(u8, ptr.?[0..len]);
        }

        pub fn takePendingDiagnostic(self: LspHandle, allocator: std.mem.Allocator) !?[]u8 {
            var ptr: ?[*]u8 = null;
            var len: usize = 0;
            if (home_tsc_lsp_take_diag(self.raw, &ptr, &len) == 0 or ptr == null) return null;
            defer home_tsc_free_bytes(ptr, len);
            return try allocator.dupe(u8, ptr.?[0..len]);
        }
    };
};

// Whole-program JS/TS AOT compiler is compiled in the isolated
// `libhome-ts-aot.a` static archive (#855, #1070).
const ts_aot_cli = struct {
    pub const CompileArgs = extern struct {
        entrypoint_ptr: [*]const u8,
        entrypoint_len: usize,
        output_ptr: ?[*]const u8,
        output_len: usize,
        target_ptr: ?[*]const u8,
        target_len: usize,
        trim: u8,
        eval_mode: u8,
        explain: u8,
        opt_level: u8,
        pure_native: u8,
        trim_report: u8,
        lto: u8,
        windows_gui: u8,
        macos_app: u8,
        dump_ir: u8,
        keep_ptrs: [16]?[*]const u8,
        keep_lens: [16]usize,
        keep_count: usize,
    };

    extern fn home_ts_aot_explain_check(io_ptr: *const anyopaque, path_ptr: [*]const u8, path_len: usize, explain_json: u8) callconv(.c) c_int;
    extern fn home_ts_aot_explain_module(src_ptr: [*]const u8, src_len: usize, path_ptr: [*]const u8, path_len: usize) callconv(.c) c_int;
    extern fn home_ts_aot_patch_pe_gui(bytes_ptr: [*]u8, bytes_len: usize) callconv(.c) c_int;
    extern fn home_ts_aot_compile(io_ptr: *const anyopaque, args_ptr: *const CompileArgs) callconv(.c) c_int;

    pub fn explainCheck(env_ptr: *const std.process.Environ, file_path: []const u8, is_json: bool) !void {
        if (home_ts_aot_explain_check(@ptrCast(env_ptr), file_path.ptr, file_path.len, if (is_json) 1 else 0) != 0) {
            return error.AotExplainFailed;
        }
    }

    pub fn explainModule(src: []const u8, file_path: []const u8) void {
        _ = home_ts_aot_explain_module(src.ptr, src.len, file_path.ptr, file_path.len);
    }

    pub fn patchPeSubsystemGui(bytes: []u8) bool {
        return home_ts_aot_patch_pe_gui(bytes.ptr, bytes.len) != 0;
    }

    pub fn compile(env_ptr: *const std.process.Environ, opts: build_cli_options.Options) !void {
        var keep_ptrs: [16]?[*]const u8 = @splat(null);
        var keep_lens: [16]usize = @splat(0);
        const keeps = opts.keepSlice();
        const keep_n = @min(keeps.len, 16);
        for (0..keep_n) |i| {
            keep_ptrs[i] = keeps[i].ptr;
            keep_lens[i] = keeps[i].len;
        }
        const args = CompileArgs{
            .entrypoint_ptr = opts.entrypoint.ptr,
            .entrypoint_len = opts.entrypoint.len,
            .output_ptr = if (opts.output_path) |p| p.ptr else null,
            .output_len = if (opts.output_path) |p| p.len else 0,
            .target_ptr = if (opts.target) |t| t.ptr else null,
            .target_len = if (opts.target) |t| t.len else 0,
            .trim = switch (opts.trim) {
                .auto => 0,
                .aggressive => 1,
                .off => 2,
            },
            .eval_mode = switch (opts.eval_mode) {
                .auto => 0,
                .allow => 1,
                .disabled => 2,
            },
            .explain = switch (opts.explain) {
                .none => 0,
                .text => 1,
                .json => 2,
            },
            .opt_level = switch (opts.opt_level) {
                .O0 => 0,
                .O1 => 1,
                .O2 => 2,
                .O3 => 3,
                .Os => 4,
                .Oz => 5,
            },
            .pure_native = if (opts.pure_native) 1 else 0,
            .trim_report = if (opts.trim_report) 1 else 0,
            .lto = if (opts.lto) 1 else 0,
            .windows_gui = if (opts.windows_gui) 1 else 0,
            .macos_app = if (opts.macos_app) 1 else 0,
            .dump_ir = if (opts.dump_ir) 1 else 0,
            .keep_ptrs = keep_ptrs,
            .keep_lens = keep_lens,
            .keep_count = keep_n,
        };
        if (home_ts_aot_compile(@ptrCast(env_ptr), &args) != 0) {
            std.process.exit(1);
        }
    }
};
const tool_runner = if (build_options.has_tool_runner) struct {
    extern fn home_tool_try_run_embedded_standalone(init_ptr: *const anyopaque) callconv(.c) c_int;
    extern fn home_tool_run_unified_cli(init_ptr: *const anyopaque) callconv(.c) c_int;

    pub fn tryRunEmbeddedStandalone(_: std.mem.Allocator, init: std.process.Init) !bool {
        return home_tool_try_run_embedded_standalone(@ptrCast(&init)) != 0;
    }

    pub fn runUnifiedCli(init: std.process.Init) !void {
        const rc = home_tool_run_unified_cli(@ptrCast(&init));
        if (rc != 0) {
            std.process.exit(@intCast(@min(@max(rc, 1), 255)));
        }
    }
} else struct {};
const home_rt = if (build_options.enable_jsc) @import("home_rt") else @import("home_rt_no_jsc.zig");

const Io = std.Io;
var g_io: Io = undefined;
var g_environ: std.process.Environ = .empty;
var g_environ_map: ?*const std.process.Environ.Map = null;

const c_env = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;
};

/// Sets a variable for this process and its children, replacing any old value.
fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int {
    if (comptime native_os == .windows) return c_env._putenv_s(name, value);
    return c_env.setenv(name, value, overwrite);
}

fn unsetenv(name: [*:0]const u8) c_int {
    // An empty value removes the variable on Windows.
    if (comptime native_os == .windows) return c_env._putenv_s(name, "");
    return c_env.unsetenv(name);
}
extern fn Home__JSGlobalObject__addGc(*home_rt.jsc.JSGlobalObject) void;

/// Get monotonic timestamp in nanoseconds (Zig 0.17 compatible)
fn getMonotonicNs() u64 {
    if (comptime native_os == .windows) {
        const ntdll = std.os.windows.ntdll;
        var counter: i64 = undefined;
        var freq: i64 = undefined;
        _ = ntdll.RtlQueryPerformanceCounter(&counter);
        _ = ntdll.RtlQueryPerformanceFrequency(&freq);
        return @intCast(@divFloor(@as(i128, counter) * std.time.ns_per_s, @as(i128, freq)));
    } else if (comptime native_os == .linux) {
        const linux = std.os.linux;
        var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
        _ = linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    } else {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }
}

const Color = enum {
    Reset,
    Red,
    Green,
    Yellow,
    Blue,
    Magenta,
    Cyan,

    fn code(self: Color) []const u8 {
        return switch (self) {
            .Reset => "\x1b[0m",
            .Red => "\x1b[31m",
            .Green => "\x1b[32m",
            .Yellow => "\x1b[33m",
            .Blue => "\x1b[34m",
            .Magenta => "\x1b[35m",
            .Cyan => "\x1b[36m",
        };
    }
};

const TomlScript = struct {
    name: []const u8,
    command: []const u8,
};

fn parseTomlScripts(allocator: std.mem.Allocator, toml_content: []const u8) !std.ArrayList(TomlScript) {
    var scripts = std.ArrayList(TomlScript).empty;
    errdefer {
        for (scripts.items) |script| {
            allocator.free(script.name);
            allocator.free(script.command);
        }
        scripts.deinit(allocator);
    }

    var in_scripts_section = false;
    var lines = std.mem.splitScalar(u8, toml_content, '\n');

    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");

        // Check for [scripts] section
        if (std.mem.eql(u8, trimmed, "[scripts]")) {
            in_scripts_section = true;
            continue;
        }

        // Check if we've left the scripts section
        if (in_scripts_section and trimmed.len > 0 and trimmed[0] == '[') {
            in_scripts_section = false;
            continue;
        }

        // Parse script entries in the scripts section
        if (in_scripts_section and trimmed.len > 0 and trimmed[0] != '#') {
            if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq_pos| {
                const name = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
                var command = std.mem.trim(u8, trimmed[eq_pos + 1 ..], " \t");

                // Remove quotes if present
                if (command.len >= 2 and command[0] == '"' and command[command.len - 1] == '"') {
                    command = command[1 .. command.len - 1];
                }

                const name_copy = try allocator.dupe(u8, name);
                errdefer allocator.free(name_copy);
                const command_copy = try allocator.dupe(u8, command);
                errdefer allocator.free(command_copy);

                try scripts.append(allocator, .{
                    .name = name_copy,
                    .command = command_copy,
                });
            }
        }
    }

    return scripts;
}

fn writeStdoutFmt(comptime fmt: []const u8, args: anytype) void {
    var stack_buf: [8192]u8 = undefined;
    const msg = std.fmt.bufPrint(&stack_buf, fmt, args) catch |err| switch (err) {
        error.NoSpaceLeft => {
            const alloc_msg = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
            defer std.heap.page_allocator.free(alloc_msg);
            writeStdout(alloc_msg) catch {};
            return;
        },
    };
    writeStdout(msg) catch {};
}

fn printUsage() void {
    writeStdoutFmt(
        \\{s}Home Compiler{s} - The speed of Zig. The safety of Rust. The joy of TypeScript.
        \\
        \\{s}Usage:{s}
        \\  home <command> [arguments]
        \\
        \\{s}Commands:{s}
        \\  init [name]        Initialize a new Home project with complete structure
        \\  parse <file>       Tokenize an Home file and display tokens
        \\  ast <file>         Parse an Home file and display the AST
        \\  check [--kernel] [--emit-axioms[=<path>]] <path>
        \\                     Type check an Home file or directory (--kernel for freestanding intrinsics, --emit-axioms for *.verdict.axioms)
        \\  verify [--only <prefix>] [--kernel] [--format=text|json] [--emit-axioms[=<path>]] <path>
        \\                     Statically verify Home contracts, report open goals (HM91xx), and identify check elisions
        \\  tsc [tsc options]  Type-check and build TypeScript, a drop-in for `tsc`
        \\  explain <code>     Explain a diagnostic code
        \\  lint <file>        Lint and show diagnostics (reuses pickier; --fix, --dry-run, --dead, --reporter=stylish|compact|json)
        \\  lint --fix <file>  Lint and auto-fix issues (overlay-verified for .home)
        \\  map [path]         Map declarations, signatures (--sig), docs (--docs), and call deps (--deps, --json)
        \\  show <sym>...      Inspect symbol signatures, docs (--docs), and callers (--callers, --json)
        \\  guide [topic|list] Print offline Home language, ownership, contracts, effects, and traps guides
        \\  mcp                Start built-in JSON-RPC 2.0 MCP server (home_map, home_show, home_guide, home_lint)
        \\  rewrite [opts] <f> Apply declarative .rename/.replace/.note migration passes (--list, --pass, --apply)
        \\  fmt <file>         Format and auto-fix (alias for lint --fix)
        \\  fix [path]         Lint, auto-fix, and format Home files
        \\  dev [script|file]  Run the best local development workflow
        \\  lsp [--stdio]      Start or inspect the Home language server
        \\  symbols [path]     List public declarations in a file or directory
        \\  docs [path]        Generate Markdown API docs from declarations
        \\  completions <sh>   Print shell completions for bash, zsh, or fish
        \\  doctor             Check local Home development setup
        \\  clean              Remove Home/Zig build caches
        \\  ci [path]          Run doctor, check, and declaration generation
        \\  api-diff <old> <new>
        \\                     Compare two .d.hm declaration files
        \\  size [path]        Show package/build size report
        \\  run <file|script>  Execute an Home, JS, or TS file (or package.json script)
        \\  repl               Start the native JavaScript REPL
        \\  build <file>       Compile a Home, JS, or TS entrypoint to a native binary
        \\  compile <file>     Ahead-of-time compile JS/TS to a standalone native binary (--trim, --explain, --pure-native)
        \\  watch <file>       Watch file for changes and auto-recompile (hot reload)
        \\  test / t [opts]    Run tests (auto-routes to JS runtime when package.json is present)
        \\  profile <file>     Profile memory allocations during compilation
        \\  package [opts]     Create distributable packages (--help for options)
        \\
        \\  add <pkg>          Add a dependency via Pantry
        \\  install            Install dependencies via Pantry
        \\  remove <pkg>       Remove a dependency via Pantry
        \\  update [pkg]       Update dependencies via Pantry
        \\  outdated           Show outdated dependencies via Pantry
        \\  audit              Audit dependencies via Pantry
        \\  x <pkg> [args]     Run a package binary without installing (homex)
        \\  exec <pkg> [args]  Alias for `home x`
        \\  create <template>  Bootstrap a new project from a template
        \\
        \\  {s}Package Management:{s}
        \\  pkg init           Initialize a new Home project with home.toml
        \\  pkg add <name>     Add a dependency (registry package)
        \\  pkg add <url>      Add from GitHub (user/repo) or URL
        \\  pkg remove <name>  Remove a dependency
        \\  pkg update         Update all dependencies to latest versions
        \\  pkg install        Install dependencies from home.toml
        \\  pkg tools          Install project tools with pantry
        \\  pkg search <query> Search packages through pantry
        \\  pkg info <name>    Show package metadata through pantry
        \\  pkg audit          Audit dependencies through pantry
        \\  pkg dedupe         Dedupe dependency installs through pantry
        \\  pkg publish        Publish package through pantry
        \\  pkg size           Show package/build size report
        \\
        \\  {s}Registry Publishing:{s}
        \\  pack               Pack the current package (Bun-compatible)
        \\  publish [tarball]  Publish a package to the registry (Bun-compatible)
        \\  pkg docs           Generate Markdown API docs from .d.hm metadata
        \\  pkg tree           Show dependency tree
        \\  pkg why <name>     Explain why a dependency is present
        \\  pkg outdated       Show dependency update candidates
        \\  pkg declarations   Generate Home API declarations (.d.hm)
        \\  pkg declarations --check
        \\                     Verify generated declarations are current
        \\  pkg run <script>   Run a package script
        \\  pkg scripts        List all available scripts
        \\  pkg login          Login to package registry
        \\  pkg logout         Logout from package registry
        \\  pkg whoami         Show authenticated user
        \\
        \\  help               Display this help message
        \\
        \\{s}Examples:{s}
        \\  home init my-app
        \\  home parse hello.home
        \\  home check hello.home
        \\  home check src/
        \\  home explain T0001
        \\  home api-diff old.d.hm new.d.hm
        \\  home dev
        \\  home completions zsh
        \\  home docs src --out docs/API.md
        \\  home fix src/
        \\  home doctor
        \\  home ci
        \\  home run hello.home
        \\  home build hello.home -o hello
        \\  home build server.ts -o server
        \\  home compile cli.ts --trim --explain -o cli
        \\  home check --aot --explain cli.ts
        \\  home test src/
        \\
        \\  home pkg init
        \\  home pkg add http-router@1.0.0
        \\  home pkg add home-lang/awesome-lib
        \\  home pkg install
        \\  home pkg tools
        \\  home pkg audit
        \\  home pkg publish --dry-run
        \\  home pkg declarations
        \\  home pkg docs
        \\  home pkg run dev
        \\  home pkg tree
        \\
    , .{
        Color.Blue.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Cyan.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
    });
}

fn parseCommand(allocator: std.mem.Allocator, file_path: []const u8) !void {
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    // Use arena allocator for tokens
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    // Print header to stdout
    writeStdoutFmt("{s}Parsing:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });
    writeStdoutFmt("{s}Tokens:{s} {d}\n\n", .{ Color.Blue.code(), Color.Reset.code(), tokens.items.len });

    // Print tokens with color
    for (tokens.items) |token| {
        const color = switch (token.type) {
            .Fn, .Let, .Const, .If, .Else, .Return, .Struct, .Enum, .Match, .For, .While, .Loop, .Import, .Async, .Await, .Comptime => Color.Magenta,
            .String => Color.Green,
            .Integer, .Float => Color.Yellow,
            .Identifier => Color.Cyan,
            .Eof => Color.Blue,
            else => Color.Reset,
        };

        writeStdoutFmt("{s}{s:<16} '{s}' ({d}:{d}){s}\n", .{
            color.code(),
            @tagName(token.type),
            token.lexeme,
            token.line,
            token.column,
            Color.Reset.code(),
        });
    }

    writeStdoutFmt("\n{s}Success:{s} Parsed {d} tokens\n", .{ Color.Green.code(), Color.Reset.code(), tokens.items.len });
}

fn printIndent(indent: usize) void {
    var i: usize = 0;
    while (i < indent) : (i += 1) {
        std.debug.print("  ", .{});
    }
}

fn printExpr(expr: *const ast.Expr, indent: usize) void {
    switch (expr.*) {
        .IntegerLiteral => |lit| {
            std.debug.print("{s}{d}{s}", .{ Color.Yellow.code(), lit.value, Color.Reset.code() });
        },
        .FloatLiteral => |lit| {
            std.debug.print("{s}{d}{s}", .{ Color.Yellow.code(), lit.value, Color.Reset.code() });
        },
        .StringLiteral => |lit| {
            std.debug.print("{s}\"{s}\"{s}", .{ Color.Green.code(), lit.value, Color.Reset.code() });
        },
        .BooleanLiteral => |lit| {
            std.debug.print("{s}{}{s}", .{ Color.Yellow.code(), lit.value, Color.Reset.code() });
        },
        .Identifier => |id| {
            std.debug.print("{s}{s}{s}", .{ Color.Cyan.code(), id.name, Color.Reset.code() });
        },
        .BinaryExpr => |binary| {
            std.debug.print("({s}{s}{s} ", .{ Color.Magenta.code(), @tagName(binary.op), Color.Reset.code() });
            printExpr(binary.left, indent);
            std.debug.print(" ", .{});
            printExpr(binary.right, indent);
            std.debug.print(")", .{});
        },
        .UnaryExpr => |unary| {
            std.debug.print("({s}{s}{s} ", .{ Color.Magenta.code(), @tagName(unary.op), Color.Reset.code() });
            printExpr(unary.operand, indent);
            std.debug.print(")", .{});
        },
        .CallExpr => |call| {
            std.debug.print("(Call ", .{});
            printExpr(call.callee, indent);
            std.debug.print(" [", .{});
            for (call.args, 0..) |arg, i| {
                if (i > 0) std.debug.print(", ", .{});
                printExpr(arg, indent);
            }
            std.debug.print("])", .{});
        },
        .MacroExpr => |macro| {
            std.debug.print("{s}{s}!{s}(", .{ Color.Magenta.code(), macro.name, Color.Reset.code() });
            for (macro.args, 0..) |arg, i| {
                if (i > 0) std.debug.print(", ", .{});
                printExpr(arg, indent);
            }
            std.debug.print(")", .{});
        },
        else => {
            std.debug.print("<unknown-expr>", .{});
        },
    }
}

fn printStmt(stmt: ast.Stmt, indent: usize) void {
    printIndent(indent);
    switch (stmt) {
        .LetDecl => |decl| {
            std.debug.print("{s}let{s} {s}{s}{s}{s}", .{
                Color.Magenta.code(),
                Color.Reset.code(),
                if (decl.is_mutable) "mut " else "",
                Color.Cyan.code(),
                decl.name,
                Color.Reset.code(),
            });
            if (decl.type_name) |type_name| {
                std.debug.print(": {s}", .{type_name});
            }
            if (decl.value) |value| {
                std.debug.print(" = ", .{});
                printExpr(value, indent);
            }
            std.debug.print("\n", .{});
        },
        .FnDecl => |fn_decl| {
            if (fn_decl.is_test) {
                std.debug.print("{s}@test{s} ", .{
                    Color.Yellow.code(),
                    Color.Reset.code(),
                });
            }
            std.debug.print("{s}fn{s} {s}{s}{s}(", .{
                Color.Magenta.code(),
                Color.Reset.code(),
                Color.Cyan.code(),
                fn_decl.name,
                Color.Reset.code(),
            });
            for (fn_decl.params, 0..) |param, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}: {s}", .{ param.name, param.type_name });
            }
            std.debug.print(")", .{});
            if (fn_decl.return_type) |ret_type| {
                std.debug.print(" -> {s}", .{ret_type});
            }
            std.debug.print(" {{\n", .{});
            for (fn_decl.body.statements) |body_stmt| {
                printStmt(body_stmt, indent + 1);
            }
            printIndent(indent);
            std.debug.print("}}\n", .{});
        },
        .ReturnStmt => |ret| {
            std.debug.print("{s}return{s}", .{ Color.Magenta.code(), Color.Reset.code() });
            if (ret.value) |value| {
                std.debug.print(" ", .{});
                printExpr(value, indent);
            }
            std.debug.print("\n", .{});
        },
        .IfStmt => |if_stmt| {
            std.debug.print("{s}if{s} ", .{ Color.Magenta.code(), Color.Reset.code() });
            printExpr(if_stmt.condition, indent);
            std.debug.print(" {{\n", .{});
            for (if_stmt.then_block.statements) |then_stmt| {
                printStmt(then_stmt, indent + 1);
            }
            printIndent(indent);
            std.debug.print("}}", .{});
            if (if_stmt.else_block) |else_block| {
                std.debug.print(" {s}else{s} {{\n", .{ Color.Magenta.code(), Color.Reset.code() });
                for (else_block.statements) |else_stmt| {
                    printStmt(else_stmt, indent + 1);
                }
                printIndent(indent);
                std.debug.print("}}", .{});
            }
            std.debug.print("\n", .{});
        },
        .BlockStmt => |block| {
            std.debug.print("{{\n", .{});
            for (block.statements) |block_stmt| {
                printStmt(block_stmt, indent + 1);
            }
            printIndent(indent);
            std.debug.print("}}\n", .{});
        },
        .ExprStmt => |expr| {
            printExpr(expr, indent);
            std.debug.print("\n", .{});
        },
        else => {
            std.debug.print("<unknown-stmt>\n", .{});
        },
    }
}

fn astCommand(allocator: std.mem.Allocator, file_path: []const u8) !void {
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    // Use arena allocator for AST to reduce allocation overhead
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    // Parse (AST allocated in arena)
    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution based on the file being compiled
    try parser.module_resolver.setSourceRoot(file_path);

    const program = try parser.parse();

    // Print header
    std.debug.print("{s}AST for:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });
    std.debug.print("{s}Statements:{s} {d}\n\n", .{ Color.Blue.code(), Color.Reset.code(), program.statements.len });

    // Print AST
    for (program.statements) |stmt| {
        printStmt(stmt, 0);
    }

    // Surface parse errors with the same shape `home check` does.
    // Previously `ast` printed `Success` even when `parser.errors` was
    // non-empty, which masked real parse failures from the audit and
    // led to ~52 home-os files being misclassified as "type-check
    // failures" when they actually fail at parse. (Issue #36.)
    //
    // The Parser already prints each error inline via `reportError` and
    // emits a `N parse error(s) found` summary at the end of `parse()`.
    // Here we just refuse to claim success and exit non-zero so the
    // audit and downstream tooling sees a parse failure.
    if (parser.errors.items.len > 0) {
        std.debug.print(
            "\n{s}Failure:{s} {d} parse error(s) — AST is partial\n",
            .{ Color.Red.code(), Color.Reset.code(), parser.errors.items.len },
        );
        std.process.exit(1);
    }

    std.debug.print("\n{s}Success:{s} Parsed {d} statements\n", .{ Color.Green.code(), Color.Reset.code(), program.statements.len });
}

fn emitAxiomsManifestWithVerification(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
    custom_path: ?[]const u8,
    verification: ?*const contract_verifier_mod.VerificationReport,
) !void {
    var report = try axioms_mod.collectProgramAxiomsWithVerification(allocator, source_path, program, verification);
    defer report.deinit(allocator);

    const rendered = try report.formatAlloc(allocator);
    defer allocator.free(rendered);

    const summary = report.summary();
    if (custom_path) |p| {
        if (std.mem.eql(u8, p, "-")) {
            try writeStdout(rendered);
            return;
        }
        try Io.Dir.cwd().writeFile(g_io, .{ .sub_path = p, .data = rendered });
        std.debug.print("{s}Axioms:{s} wrote {d} axiom(s) to {s}\n", .{
            Color.Cyan.code(),
            Color.Reset.code(),
            summary.total,
            p,
        });
        return;
    }

    const default_path = try axioms_mod.defaultOutputPath(allocator, source_path);
    defer allocator.free(default_path);
    try Io.Dir.cwd().writeFile(g_io, .{ .sub_path = default_path, .data = rendered });
    std.debug.print("{s}Axioms:{s} wrote {d} axiom(s) to {s}\n", .{
        Color.Cyan.code(),
        Color.Reset.code(),
        summary.total,
        default_path,
    });
}

fn emitAxiomsManifest(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
    custom_path: ?[]const u8,
) !void {
    return emitAxiomsManifestWithVerification(allocator, source_path, program, custom_path, null);
}

fn writeJsonEscapedString(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => if (ch < 0x20) {
                var tmp: [6]u8 = undefined;
                const esc = std.fmt.bufPrint(&tmp, "\\u{x:0>4}", .{ch}) catch unreachable;
                try buf.appendSlice(allocator, esc);
            } else {
                try buf.append(allocator, ch);
            },
        }
    }
    try buf.append(allocator, '"');
}

fn verifyFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    opts: build_cli_options.VerifyOptions,
    json_out: ?*std.ArrayList(u8),
) !bool {
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;
    try parser.module_resolver.setSourceRoot(file_path);

    const program = try parser.parse();
    const had_parse_errors = parser.errors.items.len > 0;

    var comptime_store = ComptimeValueStore.init(allocator);
    defer comptime_store.deinit();

    var type_checker = TypeChecker.initWithSourcePath(allocator, program, file_path);
    type_checker.comptime_store = &comptime_store;
    type_checker.io = g_io;
    type_checker.kernel_mode = opts.kernel_mode;
    defer type_checker.deinit();

    const passed = type_checker.check() catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (type_checker.errors.items.len == 0) return err;
        break :blk false;
    };
    if (!build_cli_options.checkPassed(had_parse_errors, passed)) {
        if (opts.format == .json) {
            var jbuf = std.ArrayList(u8).empty;
            defer jbuf.deinit(allocator);
            try jbuf.appendSlice(allocator, "{\"file\":");
            try writeJsonEscapedString(&jbuf, allocator, file_path);
            try jbuf.appendSlice(allocator, ",\"passed\":false,\"stage\":");
            try writeJsonEscapedString(&jbuf, allocator, if (had_parse_errors) "parse" else "typecheck");
            try jbuf.appendSlice(allocator, ",\"errors\":[");
            var first_err = true;
            for (parser.errors.items) |pe| {
                if (!first_err) try jbuf.append(allocator, ',');
                first_err = false;
                try writeJsonEscapedString(&jbuf, allocator, pe.message);
            }
            for (type_checker.errors.items) |err_info| {
                if (!first_err) try jbuf.append(allocator, ',');
                first_err = false;
                try writeJsonEscapedString(&jbuf, allocator, err_info.message);
            }
            try jbuf.appendSlice(allocator, "]}");
            if (json_out) |out| {
                try out.appendSlice(allocator, jbuf.items);
            } else {
                try jbuf.append(allocator, '\n');
                try writeStdout(jbuf.items);
            }
        } else {
            for (parser.errors.items) |pe| {
                std.debug.print("{s}parse error:{s} {s} ({s}:{d}:{d})\n", .{
                    Color.Red.code(),
                    Color.Reset.code(),
                    pe.message,
                    file_path,
                    pe.line,
                    pe.column,
                });
            }
            for (type_checker.errors.items) |err_info| {
                try printEnhancedError(file_path, source, err_info);
            }
        }
        return false;
    }

    var report = try contract_verifier_mod.verifyProgram(allocator, file_path, program, .{
        .only_prefix = opts.only_prefix,
    });
    defer report.deinit(allocator);

    const matched_any = opts.only_prefix == null or report.functions_checked > 0;
    const rendered = switch (opts.format) {
        .text => try report.formatTextAlloc(allocator),
        .json => try report.formatJsonAlloc(allocator),
    };
    defer allocator.free(rendered);
    if (json_out) |out| {
        try out.appendSlice(allocator, std.mem.trimEnd(u8, rendered, "\r\n"));
    } else {
        try writeStdout(rendered);
    }

    if (!matched_any and json_out == null and opts.format == .text) {
        std.debug.print("{s}Error:{s} '--only {s}' matched 0 functions in '{s}'\n", .{
            Color.Red.code(),
            Color.Reset.code(),
            opts.only_prefix.?,
            file_path,
        });
    }

    if (opts.emit_axioms) {
        try emitAxiomsManifestWithVerification(allocator, file_path, program, opts.axioms_path, &report);
    }

    return report.allDischarged() and (matched_any or json_out != null);
}

fn verifyPathCommand(allocator: std.mem.Allocator, opts: build_cli_options.VerifyOptions) !void {
    const stat = Io.Dir.cwd().statFile(g_io, opts.target, .{}) catch |err| {
        std.debug.print("{s}Error:{s} Cannot read '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), opts.target, err });
        return err;
    };

    if (stat.kind == .file) {
        if (!try verifyFile(allocator, opts.target, opts, null)) {
            std.process.exit(1);
        }
        return;
    }

    if (opts.emit_axioms) {
        if (opts.axioms_path) |p| {
            if (!std.mem.eql(u8, p, "-")) {
                std.debug.print("{s}Error:{s} '--emit-axioms=<file>' requires a single file path (use '--emit-axioms' or '--emit-axioms=-' for directories)\n", .{
                    Color.Red.code(),
                    Color.Reset.code(),
                });
                std.process.exit(1);
            }
        }
    }

    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |file| allocator.free(file);
        files.deinit(allocator);
    }

    try collectHomeSourceFiles(allocator, opts.target, &files);
    if (files.items.len == 0) {
        if (opts.format == .json) {
            try writeStdout("[]\n");
        } else {
            std.debug.print("{s}No Home source files found in {s}.{s}\n", .{ Color.Yellow.code(), opts.target, Color.Reset.code() });
        }
        return;
    }

    var failed: usize = 0;
    if (opts.format == .json) {
        var combined = std.ArrayList(u8).empty;
        defer combined.deinit(allocator);
        try combined.appendSlice(allocator, "[\n");
        for (files.items, 0..) |file, idx| {
            if (idx > 0) try combined.appendSlice(allocator, ",\n");
            if (!try verifyFile(allocator, file, opts, &combined)) {
                failed += 1;
            }
        }
        try combined.appendSlice(allocator, "\n]\n");
        try writeStdout(combined.items);
    } else {
        for (files.items) |file| {
            if (!try verifyFile(allocator, file, opts, null)) {
                failed += 1;
            }
        }
    }
    if (failed > 0) {
        std.process.exit(1);
    }
}

fn checkFile(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    kernel_mode: bool,
    emit_axioms: bool,
    axioms_path: ?[]const u8,
) !bool {
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    // Initialize diagnostic reporter
    var reporter = DiagnosticReporter.init(allocator);
    defer reporter.deinit();
    try reporter.loadSource(source);

    // Use arena allocator for AST
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    // Parse
    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution based on the file being compiled
    try parser.module_resolver.setSourceRoot(file_path);

    const program = try parser.parse();

    // Parse errors are collected into parser.errors while `parse()` returns a
    // partial AST. Keep checking that AST for richer diagnostics, but never
    // report success for source that did not parse completely.
    const had_parse_errors = parser.errors.items.len > 0;

    // Create comptime value store for compile-time evaluation
    var comptime_store = ComptimeValueStore.init(allocator);
    defer comptime_store.deinit();

    // Type check with source path for import resolution
    var type_checker = TypeChecker.initWithSourcePath(allocator, program, file_path);
    type_checker.comptime_store = &comptime_store;
    type_checker.io = g_io;
    type_checker.kernel_mode = kernel_mode;
    defer type_checker.deinit();

    std.debug.print("{s}Checking:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });

    const passed = type_checker.check() catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (type_checker.errors.items.len == 0) return err;
        break :blk false;
    };

    if (!build_cli_options.checkPassed(had_parse_errors, passed)) {
        for (parser.errors.items) |pe| {
            std.debug.print("{s}parse error:{s} {s} ({s}:{d}:{d})\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                pe.message,
                file_path,
                pe.line,
                pe.column,
            });
        }
        // Display rich type errors with enhanced formatting
        for (type_checker.errors.items) |err_info| {
            try printEnhancedError(file_path, source, err_info);
        }
        return false;
    } else {
        if (!kernel_mode) {
            var borrow_reporter = EnhancedReporter.init(allocator, .{});
            defer borrow_reporter.deinit();
            try borrow_reporter.registerSource(file_path, source);
            var borrow_checker = BorrowCheckPass.init(allocator, &borrow_reporter);
            defer borrow_checker.deinit();
            borrow_checker.setSourceFile(file_path);
            if (!try borrow_checker.check(program)) {
                return false;
            }
        }
        std.debug.print("{s}Success:{s} Type checking passed ✓\n", .{ Color.Green.code(), Color.Reset.code() });
        if (emit_axioms) {
            try emitAxiomsManifest(allocator, file_path, program, axioms_path);
        }
        return true;
    }
}

fn checkCommand(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    kernel_mode: bool,
    emit_axioms: bool,
    axioms_path: ?[]const u8,
) !void {
    if (!try checkFile(allocator, file_path, kernel_mode, emit_axioms, axioms_path)) {
        std.process.exit(1);
    }
}

fn checkPathCommand(
    allocator: std.mem.Allocator,
    path: []const u8,
    kernel_mode: bool,
    emit_axioms: bool,
    axioms_path: ?[]const u8,
) !void {
    const stat = Io.Dir.cwd().statFile(g_io, path, .{}) catch |err| {
        std.debug.print("{s}Error:{s} Cannot read '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), path, err });
        return err;
    };

    if (stat.kind == .file) {
        try checkCommand(allocator, path, kernel_mode, emit_axioms, axioms_path);
        return;
    }

    if (emit_axioms) {
        if (axioms_path) |p| {
            if (!std.mem.eql(u8, p, "-")) {
                std.debug.print("{s}Error:{s} '--emit-axioms=<file>' requires a single file path (use '--emit-axioms' or '--emit-axioms=-' for directories)\n", .{
                    Color.Red.code(),
                    Color.Reset.code(),
                });
                std.process.exit(1);
            }
        }
    }

    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |file| allocator.free(file);
        files.deinit(allocator);
    }

    try collectHomeSourceFiles(allocator, path, &files);
    if (files.items.len == 0) {
        std.debug.print("{s}No Home source files found in {s}.{s}\n", .{ Color.Yellow.code(), path, Color.Reset.code() });
        return;
    }

    std.debug.print("{s}Checking {d} Home file(s)...{s}\n\n", .{ Color.Blue.code(), files.items.len, Color.Reset.code() });
    var failed: usize = 0;
    for (files.items) |file| {
        if (!try checkFile(allocator, file, kernel_mode, emit_axioms, axioms_path)) {
            failed += 1;
        }
    }

    if (failed > 0) {
        std.debug.print("\n{s}Error:{s} {d} of {d} file(s) failed checks\n", .{ Color.Red.code(), Color.Reset.code(), failed, files.items.len });
        std.process.exit(1);
    }

    std.debug.print("\n{s}Success:{s} Checked {d} file(s)\n", .{ Color.Green.code(), Color.Reset.code(), files.items.len });
}

const DiagnosticExplanation = struct {
    code: []const u8,
    title: []const u8,
    meaning: []const u8,
    fix: []const u8,
};

const diagnostic_explanations = [_]DiagnosticExplanation{
    .{ .code = "T0001", .title = "Type mismatch", .meaning = "A value does not match the type expected by an annotation, expression, or function signature.", .fix = "Check the expected and found types, then add an explicit conversion or change the value/source type." },
    .{ .code = "T0002", .title = "Cannot infer type", .meaning = "The checker needs more information to choose a concrete type.", .fix = "Add a type annotation or provide a non-empty literal/context that constrains the type." },
    .{ .code = "V0001", .title = "Undefined variable", .meaning = "A name is used before it is declared or imported.", .fix = "Check spelling, move the declaration earlier, or import the symbol." },
    .{ .code = "M0001", .title = "Cannot mutate immutable variable", .meaning = "A value declared immutable is assigned again or mutated.", .fix = "Use `let mut` when mutation is intentional, otherwise create a new value." },
    .{ .code = "F0001", .title = "Argument count mismatch", .meaning = "A function call supplied too few or too many arguments.", .fix = "Update the call or the function signature; prefer named/default parameters when they clarify intent." },
    .{ .code = "R0001", .title = "Missing return", .meaning = "A function promises a value but not every path returns one.", .fix = "Return the expected value from every branch or change the return type." },
    .{ .code = "P0001", .title = "Non-exhaustive match", .meaning = "A match expression does not cover every possible input shape.", .fix = "Add the missing patterns or an explicit wildcard branch." },
    .{ .code = "A0001", .title = "Division by zero", .meaning = "A compile-time constant expression divides by zero.", .fix = "Guard the divisor or change the constant expression." },
    .{ .code = "A0002", .title = "Index out of bounds", .meaning = "A known index is outside a known collection length.", .fix = "Use a valid index, check length first, or use safe indexing with `?[]`." },
    .{ .code = "W0001", .title = "Unreachable code", .meaning = "Code appears after a control-flow terminator like return or panic.", .fix = "Remove the dead code or move it before the terminating statement." },
    .{ .code = "W0002", .title = "Unused variable", .meaning = "A binding is declared but not read.", .fix = "Remove it, use it, or add an explicit lint-disable comment when intentional." },
    .{ .code = "C0001", .title = "Comptime error", .meaning = "Compile-time evaluation failed.", .fix = "Inspect the comptime expression and make sure it is deterministic and valid at compile time." },
    .{ .code = "HM9001", .title = "Explicit 'any' in sound mode", .meaning = "An explicit `any` type annotation bypasses static type safety in `home.sound` mode.", .fix = "Replace `any` with `unknown`, a concrete type, or a generic type parameter." },
    .{ .code = "HM9002", .title = "Readonly-to-mutable aliasing", .meaning = "Assigning a `readonly` array or object to a mutable target would allow mutation through the alias.", .fix = "Keep the target `readonly` or explicitly copy the value before mutating." },
    .{ .code = "HM9003", .title = "Unsound variance in sound mode", .meaning = "Mutable container covariance or method parameter bivariance can violate type soundness at runtime.", .fix = "Use `readonly` for covariant inputs or match parameter types contravariantly." },
    .{ .code = "HM9004", .title = "Unsafe index access in sound mode", .meaning = "Indexing into an array/record may produce `undefined` unless bounds or key presence is checked.", .fix = "Guard the index against `.length`, check for `undefined`, or enable `noUncheckedIndexedAccess`." },
    .{ .code = "HM9005", .title = "Unchecked type assertion ('as T')", .meaning = "A type assertion narrows or downcasts a value without static proof of compatibility.", .fix = "Use a runtime type guard, narrowing check, or safe upcast instead of `as T`." },
    .{ .code = "HM9006", .title = "Non-null assertion ('expr!')", .meaning = "The postfix `!` operator suppresses null/undefined checks without proving the value is non-null.", .fix = "Narrow with an `if (x != null)` check, optional chaining, or nullish coalescing." },
    .{ .code = "HM9007", .title = "TS suppression directive in sound mode", .meaning = "`@ts-ignore` and `@ts-expect-error` silence type errors in `home.sound` mode.", .fix = "Remove the suppression directive and resolve the underlying type error." },
    .{ .code = "HM9008", .title = "Unverified user-defined type predicate", .meaning = "User-defined `x is T` / `asserts x is T` predicates cannot be blindly trusted in sound mode unless provably sound.", .fix = "Use a simple `typeof` guard or inline narrowing checks at the call site." },
    .{ .code = "HM9009", .title = "Machine numeric type mismatch", .meaning = "Distinct machine numeric types (`i8`..`i64`, `u8`..`u64`, `f32`, `f64`) cannot be implicitly mixed in sound mode.", .fix = "Use matching machine numeric types or an explicit checked conversion." },
    .{ .code = "HM9101", .title = "Unproved postcondition ('ensures')", .meaning = "A function's `ensures` contract could not be statically discharged on every return path.", .fix = "Strengthen control-flow guards, add helper invariants, or check the return expression." },
    .{ .code = "HM9102", .title = "Unproved callee precondition ('requires')", .meaning = "A call site did not establish the callee's `requires` precondition.", .fix = "Validate or narrow the arguments before calling the function." },
    .{ .code = "HM9103", .title = "Unproved bounds check", .meaning = "The verifier could not prove `0 <= idx && idx < arr.len` at an array/slice index expression.", .fix = "Add explicit bounds guards or loop invariants establishing the index range." },
    .{ .code = "HM9104", .title = "Unproved non-zero divisor", .meaning = "The verifier could not prove the divisor of `/` or `%` is non-zero.", .fix = "Guard against zero (`if denom == 0`) or add `requires denom != 0`." },
    .{ .code = "HM9105", .title = "Unproved checked arithmetic overflow", .meaning = "A checked arithmetic operator (`+!`, `-!`, `*!`) could overflow its declared machine integer width.", .fix = "Constrain operand ranges with `requires` or runtime checks before the operation." },
};

fn explainCommand(code: []const u8) void {
    for (diagnostic_explanations) |entry| {
        if (std.mem.eql(u8, entry.code, code)) {
            std.debug.print("{s}{s}: {s}{s}\n\n", .{ Color.Blue.code(), entry.code, entry.title, Color.Reset.code() });
            std.debug.print("Meaning: {s}\n", .{entry.meaning});
            std.debug.print("Fix:     {s}\n", .{entry.fix});
            return;
        }
    }

    std.debug.print("{s}Unknown diagnostic code:{s} {s}\n", .{ Color.Yellow.code(), Color.Reset.code(), code });
    std.debug.print("Known codes:", .{});
    for (diagnostic_explanations) |entry| {
        std.debug.print(" {s}", .{entry.code});
    }
    std.debug.print("\n", .{});
    std.process.exit(1);
}

/// Print an enhanced error message with colors, context, and suggestions
fn printEnhancedError(file_path: []const u8, source: []const u8, err_info: TypeChecker.TypeErrorInfo) !void {
    // Error header with red "error:"
    std.debug.print("{s}error{s}: {s}\n", .{
        Color.Red.code(),
        Color.Reset.code(),
        err_info.message,
    });

    // If we have expected/actual types, show them
    if (err_info.expected != null and err_info.actual != null) {
        std.debug.print("  {s}expected:{s} {s}{s}{s}\n", .{
            Color.Cyan.code(),
            Color.Reset.code(),
            Color.Green.code(),
            err_info.expected.?,
            Color.Reset.code(),
        });
        std.debug.print("  {s}   found:{s} {s}{s}{s}\n", .{
            Color.Cyan.code(),
            Color.Reset.code(),
            Color.Red.code(),
            err_info.actual.?,
            Color.Reset.code(),
        });
        std.debug.print("\n", .{});
    }

    // Location: --> file:line:column
    std.debug.print("  {s}-->{s} {s}:{d}:{d}\n", .{
        Color.Blue.code(),
        Color.Reset.code(),
        file_path,
        err_info.loc.line,
        err_info.loc.column,
    });

    // Extract and display source line
    const source_line = getSourceLine(source, err_info.loc.line);
    const num_width = @max(std.fmt.count("{d}", .{err_info.loc.line}), 3);
    if (source_line) |line| {
        // Line gutter (matches `" " + num_width + " |"` on the source line)
        var g: usize = 0;
        while (g < num_width + 2) : (g += 1) std.debug.print(" ", .{});
        std.debug.print("{s}|{s}\n", .{ Color.Blue.code(), Color.Reset.code() });

        // Source line with right-aligned line number
        std.debug.print(" {s}", .{Color.Blue.code()});
        var pad: usize = num_width -| std.fmt.count("{d}", .{err_info.loc.line});
        while (pad > 0) : (pad -= 1) std.debug.print(" ", .{});
        std.debug.print("{d}{s} {s}|{s} {s}\n", .{
            err_info.loc.line,
            Color.Reset.code(),
            Color.Blue.code(),
            Color.Reset.code(),
            line,
        });

        // Caret pointing to error (1-indexed column -> col -| 1 spaces)
        g = 0;
        while (g < num_width + 2) : (g += 1) std.debug.print(" ", .{});
        std.debug.print("{s}|{s} ", .{ Color.Blue.code(), Color.Reset.code() });

        const caret_col = err_info.loc.column -| 1;
        var i: usize = 0;
        while (i < caret_col) : (i += 1) {
            if (i < line.len and line[i] == '\t') {
                std.debug.print("\t", .{});
            } else {
                std.debug.print(" ", .{});
            }
        }
        std.debug.print("{s}^{s}\n", .{ Color.Red.code(), Color.Reset.code() });
    }

    // Suggestion if available
    if (err_info.suggestion) |suggestion| {
        var g: usize = 0;
        while (g < num_width + 2) : (g += 1) std.debug.print(" ", .{});
        std.debug.print("{s}|{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
        g = 0;
        while (g < num_width + 2) : (g += 1) std.debug.print(" ", .{});
        std.debug.print("{s}={s} help:{s} {s}\n", .{
            Color.Cyan.code(),
            Color.Reset.code(),
            Color.Reset.code(),
            suggestion,
        });
    }

    std.debug.print("\n", .{});
}

/// Extract a specific line from source code
fn getSourceLine(source: []const u8, target_line: usize) ?[]const u8 {
    var line: usize = 1;
    var line_start: usize = 0;

    for (source, 0..) |c, i| {
        if (c == '\n') {
            if (line == target_line) {
                return source[line_start..i];
            }
            line += 1;
            line_start = i + 1;
        }
    }

    // Last line (no trailing newline)
    if (line == target_line) {
        return source[line_start..];
    }

    return null;
}

fn getSuggestion(error_message: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, error_message, "Type mismatch")) |_| {
        return "ensure the value type matches the declared type";
    } else if (std.mem.indexOf(u8, error_message, "Undefined variable")) |_| {
        return "check the variable name or declare it before use";
    } else if (std.mem.indexOf(u8, error_message, "Undefined function")) |_| {
        return "check the function name or import the required module";
    } else if (std.mem.indexOf(u8, error_message, "Wrong number of arguments")) |_| {
        return "check the function signature";
    } else if (std.mem.indexOf(u8, error_message, "Use of moved value")) |_| {
        return "the value was moved, consider cloning it or using a reference";
    } else if (std.mem.indexOf(u8, error_message, "Cannot borrow")) |_| {
        return "ensure no conflicting borrows exist";
    }
    return null;
}

fn fmtCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    // fmt is an alias for lint --fix
    // Build new args array with --fix flag (comptime sentinel slice — no heap allocation/leak)
    var new_args = std.ArrayList([:0]const u8).empty;
    defer new_args.deinit(allocator);

    try new_args.append(allocator, "--fix");
    for (args) |arg| {
        try new_args.append(allocator, arg);
    }

    try lint_cmd.lintCommand(allocator, new_args.items, g_io);
}

fn collectHomeSourceFiles(allocator: std.mem.Allocator, path: []const u8, files: *std.ArrayList([]const u8)) !void {
    const stat = Io.Dir.cwd().statFile(g_io, path, .{}) catch |err| {
        std.debug.print("{s}Error:{s} Cannot read '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), path, err });
        return err;
    };

    if (stat.kind == .file) {
        if (std.mem.endsWith(u8, path, ".home") or std.mem.endsWith(u8, path, ".hm")) {
            try files.append(allocator, try allocator.dupe(u8, path));
        }
        return;
    }

    if (stat.kind != .directory) return;

    var dir = try Io.Dir.cwd().openDir(g_io, path, .{ .iterate = true });
    defer dir.close(g_io);

    var iter = dir.iterate();
    while (try iter.next(g_io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git") or
            std.mem.eql(u8, entry.name, ".home") or
            std.mem.eql(u8, entry.name, "zig-cache") or
            std.mem.eql(u8, entry.name, ".zig-cache") or
            std.mem.eql(u8, entry.name, "zig-out") or
            std.mem.eql(u8, entry.name, "node_modules") or
            std.mem.eql(u8, entry.name, "pantry_modules"))
        {
            continue;
        }

        const child = try std.fs.path.join(allocator, &.{ path, entry.name });
        defer allocator.free(child);

        if (entry.kind == .file) {
            if (std.mem.endsWith(u8, child, ".home") or std.mem.endsWith(u8, child, ".hm")) {
                try files.append(allocator, try allocator.dupe(u8, child));
            }
        } else if (entry.kind == .directory) {
            try collectHomeSourceFiles(allocator, child, files);
        }
    }
}

fn fixCommand(allocator: std.mem.Allocator, target: []const u8) !void {
    var files = std.ArrayList([]const u8).empty;
    defer {
        for (files.items) |file| allocator.free(file);
        files.deinit(allocator);
    }

    try collectHomeSourceFiles(allocator, target, &files);
    if (files.items.len == 0) {
        std.debug.print("{s}No Home source files found in {s}.{s}\n", .{ Color.Yellow.code(), target, Color.Reset.code() });
        return;
    }

    std.debug.print("{s}Fixing {d} Home file(s)...{s}\n\n", .{ Color.Blue.code(), files.items.len, Color.Reset.code() });
    for (files.items) |file| {
        const file_arg = try home_rt.dupeZ(allocator, u8, file);
        defer allocator.free(file_arg);
        try fmtCommand(allocator, &.{file_arg});
    }
}

fn runShellCommand(allocator: std.mem.Allocator, command: []const u8) !void {
    var child = try std.process.spawn(g_io, .{
        .argv = &[_][]const u8{ "sh", "-c", command },
    });
    _ = allocator;
    const term = try child.wait(g_io);
    switch (term) {
        .exited => |code| {
            if (code != 0) std.process.exit(code);
        },
        else => std.process.exit(1),
    }
}

fn findScriptCommand(allocator: std.mem.Allocator, script_name: []const u8) !?[]const u8 {
    const toml_content = Io.Dir.cwd().readFileAlloc(g_io, "home.toml", allocator, std.Io.Limit.limited(1024 * 1024)) catch return null;
    defer allocator.free(toml_content);

    var scripts = try parseTomlScripts(allocator, toml_content);
    defer {
        for (scripts.items) |script| {
            allocator.free(script.name);
            allocator.free(script.command);
        }
        scripts.deinit(allocator);
    }

    for (scripts.items) |script| {
        if (std.mem.eql(u8, script.name, script_name)) {
            return try allocator.dupe(u8, script.command);
        }
    }

    return null;
}

fn devCommand(allocator: std.mem.Allocator, target: ?[]const u8) !void {
    if (target) |value| {
        if (std.mem.endsWith(u8, value, ".home") or std.mem.endsWith(u8, value, ".hm")) {
            try watchCommand(allocator, value);
            return;
        }

        if (try findScriptCommand(allocator, value)) |script| {
            defer allocator.free(script);
            std.debug.print("{s}Running dev script:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), value });
            try runShellCommand(allocator, script);
            return;
        }

        std.debug.print("{s}Error:{s} no script or Home file named '{s}'\n", .{ Color.Red.code(), Color.Reset.code(), value });
        std.process.exit(1);
    }

    if (try findScriptCommand(allocator, "dev")) |script| {
        defer allocator.free(script);
        std.debug.print("{s}Running dev script:{s} dev\n\n", .{ Color.Blue.code(), Color.Reset.code() });
        try runShellCommand(allocator, script);
        return;
    }

    Io.Dir.cwd().access(g_io, "src/main.home", .{}) catch {
        Io.Dir.cwd().access(g_io, "src/main.hm", .{}) catch {
            std.debug.print("{s}Error:{s} no dev script or src/main.home found\n", .{ Color.Red.code(), Color.Reset.code() });
            std.debug.print("Create a [scripts] dev entry in home.toml or run `home dev <file>`.\n", .{});
            std.process.exit(1);
        };
        try watchCommand(allocator, "src/main.hm");
        return;
    };

    try watchCommand(allocator, "src/main.home");
}

fn isTscProgramName(program_name: []const u8) bool {
    const stem = if (std.ascii.endsWithIgnoreCase(program_name, ".exe"))
        program_name[0 .. program_name.len - 4]
    else
        program_name;
    return std.mem.eql(u8, stem, "tsc") or std.mem.eql(u8, stem, "home-tsc");
}

test "isTscProgramName" {
    try std.testing.expect(isTscProgramName("tsc"));
    try std.testing.expect(isTscProgramName("home-tsc"));
    try std.testing.expect(isTscProgramName("tsc.exe"));
    try std.testing.expect(!isTscProgramName("home"));
    try std.testing.expect(!isTscProgramName("tsgo"));
}

fn lspCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    var stdio = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--stdio")) stdio = true;
    }

    if (!stdio) {
        std.debug.print(
            \\{s}Home LSP{s}
            \\
            \\Capabilities:
            \\  - text sync
            \\  - completion
            \\  - hover
            \\  - go to definition
            \\  - references
            \\  - formatting
            \\  - code actions
            \\  - rename
            \\  - signature help
            \\
            \\Run with: home lsp --stdio
            \\
        , .{ Color.Blue.code(), Color.Reset.code() });
        return;
    }

    try runLspStdio(allocator);
}

const LspRequest = struct {
    id_json: ?[]u8,
    method: []const u8,
};

fn readLspMessage(allocator: std.mem.Allocator, reader: *std.Io.Reader) !?[]u8 {
    while (true) {
        var content_length: usize = 0;
        var saw_header = false;

        while (true) {
            const line = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.ReadFailed => return null,
                error.StreamTooLong => return error.StreamTooLong,
            } orelse return null;

            const trimmed = std.mem.trimEnd(u8, line, "\r");
            if (trimmed.len == 0) break;
            saw_header = true;

            if (std.ascii.startsWithIgnoreCase(trimmed, "Content-Length:")) {
                const value = std.mem.trim(u8, trimmed["Content-Length:".len..], " \t");
                content_length = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
            }
        }

        // Skip leading blank lines or valid empty frames (`Content-Length: 0`)
        // instead of killing the stdio loop.
        if (!saw_header or content_length == 0) continue;

        // Guard against unbounded `Content-Length` headers causing OOM DoS.
        const max_lsp_content_length: usize = 64 * 1024 * 1024;
        if (content_length > max_lsp_content_length) return error.MessageTooLarge;

        const body = try allocator.alloc(u8, content_length);
        errdefer allocator.free(body);
        reader.readSliceAll(body) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => {
                allocator.free(body);
                return null;
            },
        };
        return body;
    }
}

fn jsonValueToOwnedText(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.json.Stringify.value(value, .{}, &out.writer);
    return try out.toOwnedSlice();
}

const ParsedLspMessage = union(enum) {
    request: LspRequest,
    /// Client-to-server JSON-RPC response (has `id` and `result`/`error`,
    /// no `method`), e.g. reply to `workspace/configuration`. Must be
    /// ignored silently rather than answered with `-32700`.
    response: void,
};

fn parseLspRequest(allocator: std.mem.Allocator, message: []const u8) !ParsedLspMessage {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, message, .{});
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidLspMessage,
    };

    const method_value = obj.get("method") orelse {
        if (obj.get("id") != null and (obj.get("result") != null or obj.get("error") != null)) {
            return .response;
        }
        return error.InvalidLspMessage;
    };
    const method = switch (method_value) {
        .string => |value| value,
        else => return error.InvalidLspMessage,
    };

    var id_json: ?[]u8 = null;
    if (obj.get("id")) |id_value| {
        if (id_value != .null) {
            id_json = try jsonValueToOwnedText(allocator, id_value);
        }
    }
    errdefer if (id_json) |value| allocator.free(value);

    return .{ .request = .{
        .id_json = id_json,
        .method = try allocator.dupe(u8, method),
    } };
}

fn deinitLspRequest(allocator: std.mem.Allocator, request: *LspRequest) void {
    if (request.id_json) |value| allocator.free(value);
    allocator.free(request.method);
}

fn lspResponse(allocator: std.mem.Allocator, id_json: []const u8, result_json: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator,
        \\{{"jsonrpc":"2.0","id":{s},"result":{s}}}
    , .{ id_json, result_json });
}

fn lspErrorResponse(allocator: std.mem.Allocator, id_json: []const u8, code: i32, message: []const u8) ![]u8 {
    return try std.fmt.allocPrint(allocator,
        \\{{"jsonrpc":"2.0","id":{s},"error":{{"code":{d},"message":{f}}}}}
    , .{ id_json, code, std.json.fmt(message, .{}) });
}

fn writeLspMessage(writer: *std.Io.Writer, payload: []const u8) !void {
    try writer.print("Content-Length: {d}\r\n\r\n{s}", .{ payload.len, payload });
    try writer.flush();
}

fn handleLspRequest(allocator: std.mem.Allocator, request: LspRequest) !?[]u8 {
    const id_json = request.id_json orelse {
        return null;
    };

    if (std.mem.eql(u8, request.method, "initialize")) {
        return try lspResponse(allocator, id_json,
            \\{"serverInfo":{"name":"home-lsp","version":"0.1.0"},"capabilities":{"textDocumentSync":1,"completionProvider":{"triggerCharacters":[".",":","@"]},"hoverProvider":true,"definitionProvider":true,"referencesProvider":true,"documentFormattingProvider":true,"documentSymbolProvider":true,"workspaceSymbolProvider":true,"codeActionProvider":true,"renameProvider":{"prepareProvider":true},"signatureHelpProvider":{"triggerCharacters":["(",","]},"semanticTokensProvider":{"legend":{"tokenTypes":["namespace","type","class","enum","interface","struct","typeParameter","parameter","variable","property","function","method","keyword","comment","string","number","operator"],"tokenModifiers":["declaration","definition","readonly","static","deprecated","abstract","async","modification"]},"full":true,"range":true}}}
        );
    }

    if (std.mem.eql(u8, request.method, "shutdown")) {
        return try lspResponse(allocator, id_json, "null");
    }

    if (std.mem.eql(u8, request.method, "textDocument/completion")) {
        return try lspResponse(allocator, id_json,
            \\{"isIncomplete":false,"items":[{"label":"fn","kind":14,"detail":"function declaration","insertText":"fn ${1:name}(${2:args}) ${3:Return} {\\n\\t$0\\n}","insertTextFormat":2},{"label":"struct","kind":14,"detail":"struct declaration","insertText":"struct ${1:Name} {\\n\\t$0\\n}","insertTextFormat":2},{"label":"match","kind":14,"detail":"pattern match","insertText":"match ${1:value} {\\n\\t${2:pattern} => ${3:result},\\n\\t_ => $0,\\n}","insertTextFormat":2},{"label":"Result","kind":7,"detail":"Result<T, E>"},{"label":"Option","kind":7,"detail":"Option<T>"},{"label":"async","kind":14},{"label":"await","kind":14},{"label":"comptime","kind":14},{"label":"export","kind":14},{"label":"trait","kind":14}]}
        );
    }

    if (std.mem.eql(u8, request.method, "textDocument/hover")) {
        return try lspResponse(allocator, id_json,
            \\{"contents":{"kind":"markdown","value":"Home language server\\n\\nUse `home explain <code>` for detailed diagnostics and `home pkg declarations` to emit `.d.hm` API declarations."}}
        );
    }

    if (std.mem.eql(u8, request.method, "textDocument/definition") or
        std.mem.eql(u8, request.method, "textDocument/rename") or
        std.mem.eql(u8, request.method, "textDocument/prepareRename"))
    {
        return try lspResponse(allocator, id_json, "null");
    }

    if (std.mem.eql(u8, request.method, "textDocument/references") or
        std.mem.eql(u8, request.method, "textDocument/documentSymbol") or
        std.mem.eql(u8, request.method, "textDocument/formatting") or
        std.mem.eql(u8, request.method, "textDocument/codeAction") or
        std.mem.eql(u8, request.method, "textDocument/semanticTokens/full") or
        std.mem.eql(u8, request.method, "textDocument/semanticTokens/range") or
        std.mem.eql(u8, request.method, "workspace/symbol"))
    {
        return try lspResponse(allocator, id_json, "[]");
    }

    if (std.mem.eql(u8, request.method, "textDocument/signatureHelp")) {
        return try lspResponse(allocator, id_json,
            \\{"signatures":[{"label":"fn name(args) Return","documentation":"Home function signature","parameters":[{"label":"args"}]}],"activeSignature":0,"activeParameter":0}
        );
    }

    return try lspErrorResponse(allocator, id_json, -32601, "Home LSP method is not implemented yet");
}

fn runLspStdio(allocator: std.mem.Allocator) !void {
    const stdin_file = std.Io.File.stdin();
    var stdin_buffer: [64 * 1024]u8 = undefined;
    var stdin_reader_impl = stdin_file.readerStreaming(g_io, &stdin_buffer);
    const reader = &stdin_reader_impl.interface;

    const stdout_file = std.Io.File.stdout();
    var stdout_buffer: [16 * 1024]u8 = undefined;
    var stdout_writer_impl = stdout_file.writerStreaming(g_io, &stdout_buffer);
    const writer = &stdout_writer_impl.interface;
    defer writer.flush() catch {};

    // Created on the first TypeScript message, so sessions that only
    // touch `.home` files never load a TypeScript project.
    var ts_project: ?tsc_cli.LspHandle = null;
    defer if (ts_project) |project| project.destroy();
    var workspace_root: ?[]u8 = null;
    defer if (workspace_root) |root| allocator.free(root);

    while (true) {
        const message = (readLspMessage(allocator, reader) catch |err| switch (err) {
            error.InvalidContentLength, error.MessageTooLarge, error.StreamTooLong => {
                const response = try lspErrorResponse(allocator, "null", -32700, @errorName(err));
                defer allocator.free(response);
                try writeLspMessage(writer, response);
                break;
            },
            else => return err,
        }) orelse break;
        defer allocator.free(message);

        const parsed_msg = parseLspRequest(allocator, message) catch |err| {
            const response = try lspErrorResponse(allocator, "null", -32700, @errorName(err));
            defer allocator.free(response);
            try writeLspMessage(writer, response);
            continue;
        };
        var request = switch (parsed_msg) {
            .response => continue,
            .request => |req| req,
        };
        defer deinitLspRequest(allocator, &request);

        if (std.mem.eql(u8, request.method, "exit")) {
            break;
        }

        if (try routeLspMessage(allocator, &ts_project, &workspace_root, request, message)) |response| {
            defer allocator.free(response);
            try writeLspMessage(writer, response);
        }
        if (ts_project) |project| {
            while (try project.takePendingDiagnostic(allocator)) |body| {
                defer allocator.free(body);
                try writeLspMessage(writer, body);
            }
        }
    }
}

fn decodeLspFileUri(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    var raw: []const u8 = undefined;
    if (std.mem.startsWith(u8, uri, "file://localhost/")) {
        raw = uri["file://localhost".len..];
    } else if (std.mem.startsWith(u8, uri, "file://")) {
        raw = uri["file://".len..];
    } else {
        return error.InvalidFileUri;
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                const decoded = (hi.? << 4) | lo.?;
                if (decoded == 0) return error.InvalidFileUri;
                try out.append(allocator, decoded);
                i += 3;
                continue;
            }
        }
        if (raw[i] == 0) return error.InvalidFileUri;
        try out.append(allocator, raw[i]);
        i += 1;
    }
    if (out.items.len >= 3 and out.items[0] == '/' and std.ascii.isAlphabetic(out.items[1]) and out.items[2] == ':') {
        std.mem.copyForwards(u8, out.items[0 .. out.items.len - 1], out.items[1..]);
        out.items.len -= 1;
    }
    return out.toOwnedSlice(allocator);
}

fn extractInitializeWorkspaceRoot(allocator: std.mem.Allocator, message: []const u8) ?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, message, .{}) catch return null;
    defer parsed.deinit();
    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };
    const params_val = obj.get("params") orelse return null;
    const params = switch (params_val) {
        .object => |o| o,
        else => return null,
    };
    if (params.get("rootUri")) |v| {
        if (v == .string and v.string.len > 0) {
            return decodeLspFileUri(allocator, v.string) catch null;
        }
    }
    if (params.get("workspaceFolders")) |v| {
        if (v == .array and v.array.items.len > 0) {
            if (v.array.items[0] == .object) {
                if (v.array.items[0].object.get("uri")) |u| {
                    if (u == .string and u.string.len > 0) {
                        return decodeLspFileUri(allocator, u.string) catch null;
                    }
                }
            }
        }
    }
    if (params.get("rootPath")) |v| {
        if (v == .string and v.string.len > 0) {
            return allocator.dupe(u8, v.string) catch null;
        }
    }
    return null;
}

/// One server for both languages: messages about `.home` / `.hm` documents
/// go to Home's handler; TypeScript and JavaScript documents, and requests
/// with no document (such as `workspace/symbol`), go to the TypeScript
/// language service.
fn routeLspMessage(
    allocator: std.mem.Allocator,
    ts_project: *?tsc_cli.LspHandle,
    workspace_root: *?[]u8,
    request: LspRequest,
    message: []const u8,
) !?[]u8 {
    if (std.mem.eql(u8, request.method, "initialize")) {
        if (extractInitializeWorkspaceRoot(allocator, message)) |root| {
            if (workspace_root.*) |old| allocator.free(old);
            workspace_root.* = root;
        }
        const id_json = request.id_json orelse return null;
        // TypeScript's capabilities are a superset of Home's; add Home's
        // extra completion triggers.
        const capabilities = try tsc_cli.initCapabilities(allocator);
        defer allocator.free(capabilities);
        return try lspResponse(allocator, id_json, capabilities);
    }
    if (std.mem.eql(u8, request.method, "shutdown")) {
        return try handleLspRequest(allocator, request);
    }
    if (tsc_cli.documentUriIsHome(message)) {
        return try handleLspRequest(allocator, request);
    }

    const project = ts_project.* orelse blk: {
        const created = try tsc_cli.LspHandle.createForRoot(workspace_root.*);
        ts_project.* = created;
        break :blk created;
    };
    var err_name: ?[]const u8 = null;
    const body = project.handle(allocator, message, &err_name) catch {
        const id_json = request.id_json orelse return null;
        return try lspErrorResponse(allocator, id_json, -32603, err_name orelse "InternalError");
    };
    return body;
}

fn isHomeDocumentUri(uri: []const u8) bool {
    return std.mem.endsWith(u8, uri, ".home") or std.mem.endsWith(u8, uri, ".hm");
}

test "isHomeDocumentUri" {
    try std.testing.expect(isHomeDocumentUri("file:///src/main.home"));
    try std.testing.expect(isHomeDocumentUri("file:///src/main.hm"));
    try std.testing.expect(!isHomeDocumentUri("file:///src/main.ts"));
    try std.testing.expect(!isHomeDocumentUri("file:///src/home.tsx"));
}

test "parseLspRequest ignores client-to-server responses" {
    const parsed = try parseLspRequest(std.testing.allocator, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":[{}]}");
    try std.testing.expect(parsed == .response);
}

test "extractInitializeWorkspaceRoot decodes rootUri and workspaceFolders" {
    const r1 = extractInitializeWorkspaceRoot(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"rootUri\":\"file:///Users/my%20app/proj\"}}",
    ) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(r1);
    try std.testing.expectEqualStrings("/Users/my app/proj", r1);

    const r2 = extractInitializeWorkspaceRoot(
        std.testing.allocator,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"workspaceFolders\":[{\"uri\":\"file:///C:/Users/me/app\"}]}}",
    ) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(r2);
    try std.testing.expectEqualStrings("C:/Users/me/app", r2);
}

fn commandAvailable(command: []const u8, arg: []const u8) bool {
    var child = std.process.spawn(g_io, .{
        .argv = &[_][]const u8{ command, arg },
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;

    const term = child.wait(g_io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn doctorCheck(ok: bool, label: []const u8, detail: []const u8) void {
    if (ok) {
        std.debug.print("{s}✓{s} {s}\n", .{ Color.Green.code(), Color.Reset.code(), label });
    } else {
        std.debug.print("{s}✗{s} {s}: {s}\n", .{ Color.Red.code(), Color.Reset.code(), label, detail });
    }
}

fn fileExists(path: []const u8) bool {
    Io.Dir.cwd().access(g_io, path, .{}) catch return false;
    return true;
}

fn doctorCommand(allocator: std.mem.Allocator) !void {
    std.debug.print("{s}Home Doctor{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    doctorCheck(commandAvailable("zig", "version"), "zig is available", "install with Pantry or add zig to PATH");
    doctorCheck(commandAvailable("bun", "--version"), "bun is available", "install with Pantry or add bun to PATH");
    doctorCheck(commandAvailable("pantry", "--version"), "pantry is available", "install with: curl -fsSL https://pantry.dev | bash");
    doctorCheck(fileExists("bunfig.toml"), "bunfig.toml exists", "required when better-dx provides peer tooling");
    doctorCheck(fileExists("deps.yaml") or fileExists("dependencies.yaml") or fileExists("pantry.yaml"), "Pantry dependency file exists", "run `home pkg init` to create deps.yaml");

    const package_json = Io.Dir.cwd().readFileAlloc(g_io, "package.json", allocator, std.Io.Limit.limited(1024 * 1024)) catch null;
    if (package_json) |content| {
        defer allocator.free(content);
        const has_better_dx = std.mem.indexOf(u8, content, "\"better-dx\"") != null;
        const has_direct_typescript = std.mem.indexOf(u8, content, "\"typescript\"") != null;
        doctorCheck(!has_better_dx or !has_direct_typescript, "better-dx peer dependency hygiene", "remove direct typescript when better-dx is present");
    } else {
        doctorCheck(true, "package.json optional", "no package.json found");
    }

    std.debug.print("\nRun {s}home pkg tools{s} to install project tools through Pantry.\n", .{ Color.Cyan.code(), Color.Reset.code() });
}

fn collectDeclarationLines(allocator: std.mem.Allocator, path: []const u8) !std.ArrayList([]const u8) {
    const content = try Io.Dir.cwd().readFileAlloc(g_io, path, allocator, std.Io.Limit.limited(16 * 1024 * 1024));
    defer allocator.free(content);

    var lines = std.ArrayList([]const u8).empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "export ")) {
            try lines.append(allocator, try allocator.dupe(u8, trimmed));
        }
    }

    return lines;
}

fn containsDeclaration(lines: []const []const u8, needle: []const u8) bool {
    for (lines) |line| {
        if (std.mem.eql(u8, line, needle)) return true;
    }
    return false;
}

fn apiDiffCommand(allocator: std.mem.Allocator, old_path: []const u8, new_path: []const u8) !void {
    var old_lines = try collectDeclarationLines(allocator, old_path);
    defer {
        for (old_lines.items) |line| allocator.free(line);
        old_lines.deinit(allocator);
    }

    var new_lines = try collectDeclarationLines(allocator, new_path);
    defer {
        for (new_lines.items) |line| allocator.free(line);
        new_lines.deinit(allocator);
    }

    var removed: usize = 0;
    var added: usize = 0;

    std.debug.print("{s}API diff:{s} {s} -> {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), old_path, new_path });

    for (old_lines.items) |line| {
        if (!containsDeclaration(new_lines.items, line)) {
            removed += 1;
            std.debug.print("{s}- {s}{s}\n", .{ Color.Red.code(), line, Color.Reset.code() });
        }
    }

    for (new_lines.items) |line| {
        if (!containsDeclaration(old_lines.items, line)) {
            added += 1;
            std.debug.print("{s}+ {s}{s}\n", .{ Color.Green.code(), line, Color.Reset.code() });
        }
    }

    if (removed == 0 and added == 0) {
        std.debug.print("{s}No public API changes found.{s}\n", .{ Color.Green.code(), Color.Reset.code() });
        return;
    }

    std.debug.print("\nSummary: {d} added, {d} removed\n", .{ added, removed });
    if (removed > 0) {
        std.debug.print("{s}Breaking-change candidate:{s} removed declarations need review.\n", .{ Color.Yellow.code(), Color.Reset.code() });
    }
}

fn formatBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes >= 1024 * 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} GB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0)}) catch "unknown";
    }
    if (bytes >= 1024 * 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} MB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)}) catch "unknown";
    }
    if (bytes >= 1024) {
        return std.fmt.bufPrint(buf, "{d:.2} KB", .{@as(f64, @floatFromInt(bytes)) / 1024.0}) catch "unknown";
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "unknown";
}

fn sizeWalk(allocator: std.mem.Allocator, path: []const u8, total: *u64, files: *usize) !void {
    const stat = Io.Dir.cwd().statFile(g_io, path, .{}) catch |err| {
        if (err == error.FileNotFound) return;
        return err;
    };

    if (stat.kind == .file) {
        total.* += stat.size;
        files.* += 1;
        return;
    }

    if (stat.kind != .directory) return;

    var dir = try Io.Dir.cwd().openDir(g_io, path, .{ .iterate = true });
    defer dir.close(g_io);

    var iter = dir.iterate();
    while (try iter.next(g_io)) |entry| {
        if (std.mem.eql(u8, entry.name, ".git") or
            std.mem.eql(u8, entry.name, "node_modules") or
            std.mem.eql(u8, entry.name, "pantry_modules") or
            std.mem.eql(u8, entry.name, ".zig-cache") or
            std.mem.eql(u8, entry.name, "zig-cache"))
        {
            continue;
        }

        const child = try std.fs.path.join(allocator, &.{ path, entry.name });
        defer allocator.free(child);
        try sizeWalk(allocator, child, total, files);
    }
}

fn sizeCommand(allocator: std.mem.Allocator, target: []const u8) !void {
    var total: u64 = 0;
    var files: usize = 0;
    try sizeWalk(allocator, target, &total, &files);

    var buf: [64]u8 = undefined;
    std.debug.print("{s}Size report:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), target });
    std.debug.print("  Files: {d}\n", .{files});
    std.debug.print("  Total: {s}\n", .{formatBytes(&buf, total)});

    const interesting = [_][]const u8{ "zig-out", "dist", ".home", ".home-cache" };
    for (interesting) |path| {
        if (!fileExists(path)) continue;
        var sub_total: u64 = 0;
        var sub_files: usize = 0;
        try sizeWalk(allocator, path, &sub_total, &sub_files);
        var sub_buf: [64]u8 = undefined;
        std.debug.print("  {s:<12} {s:>12} ({d} files)\n", .{ path, formatBytes(&sub_buf, sub_total), sub_files });
    }
}

fn ciCommand(allocator: std.mem.Allocator, target: []const u8) !void {
    std.debug.print("{s}Home CI{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    try doctorCommand(allocator);
    std.debug.print("\n{s}Checking sources{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    try checkPathCommand(allocator, target, false, false, null);

    std.debug.print("\n{s}Generating declarations{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    try pkgDeclarations(allocator, &.{});

    std.debug.print("\n{s}✓ CI checks completed{s}\n", .{ Color.Green.code(), Color.Reset.code() });
}

fn writeStdout(bytes: []const u8) !void {
    const stdout_file = std.Io.File.stdout();
    stdout_file.writeStreamingAll(g_io, bytes) catch |err| switch (err) {
        error.BrokenPipe => return,
        else => return err,
    };
}

fn completionShellName(shell_path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, shell_path, "/");
    return std.fs.path.basename(trimmed);
}

test "completions infer the shell executable from SHELL" {
    try std.testing.expectEqualStrings("bash", completionShellName("/bin/bash"));
    try std.testing.expectEqualStrings("zsh", completionShellName("/usr/local/bin/zsh/"));
    try std.testing.expectEqualStrings("fish", completionShellName("fish"));
}

fn cleanCommand() !void {
    const paths = [_][]const u8{
        ".home-cache",
        ".zig-cache",
        "zig-cache",
        "zig-out",
        ".test-cache",
    };

    var removed: usize = 0;
    for (paths) |path| {
        if (!fileExists(path)) continue;
        Io.Dir.cwd().deleteTree(g_io, path) catch |err| {
            std.debug.print("{s}Warning:{s} could not remove {s}: {}\n", .{ Color.Yellow.code(), Color.Reset.code(), path, err });
            continue;
        };
        removed += 1;
        std.debug.print("{s}✓{s} Removed {s}\n", .{ Color.Green.code(), Color.Reset.code(), path });
    }

    if (removed == 0) {
        std.debug.print("{s}Nothing to clean.{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
    }
}

fn completionsCommand(shell_name: []const u8) !void {
    const cli_commands = "init parse ast check verify tsc explain lint fmt fix map show guide cache mcp rewrite dev lsp symbols docs completions doctor clean ci api-diff size run repl build compile watch test t profile package add install remove update outdated audit x exec create pkg publish pack help";
    const pkg_commands = "init add remove update install tools toolchain search info audit dedupe link unlink publish pack version doctor clean size tree why outdated declarations types d.hm api-diff docs run scripts login logout whoami";

    if (std.mem.eql(u8, shell_name, "bash")) {
        try writeStdout(
            \\_home_complete() {
            \\  local cur prev commands pkg_commands
            \\  COMPREPLY=()
            \\  cur="${COMP_WORDS[COMP_CWORD]}"
            \\  prev="${COMP_WORDS[COMP_CWORD-1]}"
            \\  commands="
        ++ cli_commands ++
            \\"
            \\  pkg_commands="
        ++ pkg_commands ++
            \\"
            \\  if [[ "${COMP_WORDS[1]}" == "pkg" && ${COMP_CWORD} -eq 2 ]]; then
            \\    COMPREPLY=($(compgen -W "$pkg_commands" -- "$cur"))
            \\    return 0
            \\  fi
            \\  if [[ ${COMP_CWORD} -eq 1 ]]; then
            \\    COMPREPLY=($(compgen -W "$commands" -- "$cur"))
            \\  fi
            \\}
            \\complete -F _home_complete home
            \\
        );
        return;
    }

    if (std.mem.eql(u8, shell_name, "zsh")) {
        try writeStdout(
            \\#compdef home
            \\_home() {
            \\  local -a commands pkg_commands
            \\  commands=(
        ++ cli_commands ++
            \\)
            \\  pkg_commands=(
        ++ pkg_commands ++
            \\)
            \\  if [[ $words[2] == pkg ]]; then
            \\    _describe 'pkg command' pkg_commands
            \\  else
            \\    _describe 'command' commands
            \\  fi
            \\}
            \\_home "$@"
            \\
        );
        return;
    }

    if (std.mem.eql(u8, shell_name, "fish")) {
        try writeStdout(
            \\complete -c home -f -n '__fish_use_subcommand' -a '
        ++ cli_commands ++
            \\'
            \\complete -c home -f -n '__fish_seen_subcommand_from pkg' -a '
        ++ pkg_commands ++
            \\'
            \\
        );
        return;
    }

    std.debug.print("{s}Error:{s} unknown shell '{s}' (expected bash, zsh, or fish)\n", .{ Color.Red.code(), Color.Reset.code(), shell_name });
    std.process.exit(1);
}

fn symbolsCommand(allocator: std.mem.Allocator, target: []const u8) !void {
    var output = std.ArrayList(u8).empty;
    defer output.deinit(allocator);

    const stat = Io.Dir.cwd().statFile(g_io, target, .{}) catch |err| {
        std.debug.print("{s}Error:{s} failed to inspect '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), target, err });
        return err;
    };

    const count = if (stat.kind == .file) blk: {
        const source = try Io.Dir.cwd().readFileAlloc(g_io, target, allocator, std.Io.Limit.limited(4 * 1024 * 1024));
        defer allocator.free(source);
        break :blk try emitDeclarationsFromSource(allocator, target, source, &output);
    } else if (stat.kind == .directory)
        try collectDeclarationsFromDir(allocator, target, &output)
    else
        0;

    writeStdoutFmt("{s}Symbols:{s} {s} ({d})\n", .{ Color.Blue.code(), Color.Reset.code(), target, count });
    var lines = std.mem.splitScalar(u8, output.items, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "export ")) {
            writeStdoutFmt("  {s}\n", .{line["export ".len..]});
        }
    }
}

fn docsCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    var src_dir: []const u8 = "src";
    var out_path: []const u8 = "docs/API.md";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if ((std.mem.eql(u8, args[i], "--out") or std.mem.eql(u8, args[i], "-o")) and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if ((std.mem.eql(u8, args[i], "--src") or std.mem.eql(u8, args[i], "-s")) and i + 1 < args.len) {
            i += 1;
            src_dir = args[i];
        } else if (!std.mem.startsWith(u8, args[i], "-")) {
            src_dir = args[i];
        }
    }

    const package_name = try detectPackageName(allocator);
    defer allocator.free(package_name);

    const rendered = try renderPackageDeclarations(allocator, package_name, src_dir);
    defer rendered.deinit(allocator);

    var markdown = std.ArrayList(u8).empty;
    defer markdown.deinit(allocator);

    try appendFmt(&markdown, allocator,
        \\# {s} API
        \\
        \\Generated from Home `.d.hm` declaration metadata.
        \\
    , .{package_name});

    var lines = std.mem.splitScalar(u8, rendered.content, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "// ")) {
            try appendFmt(&markdown, allocator, "\n## {s}\n\n", .{line[3..]});
        } else if (std.mem.startsWith(u8, line, "export ")) {
            try appendFmt(&markdown, allocator, "- `{s}`\n", .{line["export ".len..]});
        }
    }

    if (std.fs.path.dirname(out_path)) |parent| {
        try Io.Dir.cwd().createDirPath(g_io, parent);
    }

    const file = try Io.Dir.cwd().createFile(g_io, out_path, .{});
    defer file.close(g_io);
    try file.writeStreamingAll(g_io, markdown.items);

    std.debug.print("{s}✓{s} Wrote {s} ({d} declarations)\n", .{ Color.Green.code(), Color.Reset.code(), out_path, rendered.count });
}

// ---- Phase 12 runtime delegation shim ---------------------------------
// Until packages/runtime/ is fully populated with copied Bun source (see
// docs/TS_PARITY_PLAN.md §12), the home CLI exposes the Bun-compatible
// command surface (`home run app.ts`, `home test`, `home add`, `home x`,
// …) by spawning the system `bun` or the Pantry CLI. Every delegation
// site carries a TODO(phase-12-N) marker so progressive replacement is
// mechanical as native implementations land.
//
// Resolution order: pantry-managed binaries first, then standard system
// locations. PATH lookup is intentionally skipped to avoid pulling in
// versions the user didn't install through Home/Pantry.

fn spawnInteractive(argv: []const []const u8) !void {
    var child = try std.process.spawn(g_io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(g_io);
    switch (term) {
        .exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(1),
    }
}

fn findBunBinary() ![]const u8 {
    const candidates = [_][]const u8{
        "/usr/local/bin/bun",
        "/opt/homebrew/bin/bun",
    };
    for (candidates) |c| {
        Io.Dir.cwd().access(g_io, c, .{}) catch continue;
        return c;
    }
    return error.BunNotFound;
}

fn findPantryBinary(allocator: std.mem.Allocator) ![]u8 {
    if (std.c.getenv("HOME")) |home_z| {
        const home_dir = std.mem.sliceTo(home_z, 0);
        if (home_dir.len > 0) {
            const user_pantry = try std.fs.path.join(allocator, &.{ home_dir, ".local", "share", "pantry", "global", "bin", "pantry" });
            if (Io.Dir.cwd().access(g_io, user_pantry, .{})) |_| {
                return user_pantry;
            } else |_| {
                allocator.free(user_pantry);
            }
        }
    }
    const candidates = [_][]const u8{
        "/usr/local/bin/pantry",
        "/opt/homebrew/bin/pantry",
    };
    for (candidates) |c| {
        Io.Dir.cwd().access(g_io, c, .{}) catch continue;
        return allocator.dupe(u8, c);
    }
    return error.PantryNotFound;
}

fn fileExtIsRuntimeLike(path: []const u8) bool {
    const exts = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".mts", ".cts", ".html" };
    for (exts) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}

fn fileExtIsShellLike(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".sh");
}

fn looksLikePackageScriptName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (c == '/' or c == '\\') return false;
    }
    return true;
}

fn runJsLikeFile(allocator: std.mem.Allocator, file_path: []const u8, extra_args: []const [:0]const u8) !void {
    // HTML has no legacy compiler or delegated execution path: it is a native
    // runtime entry point in Bun and must always boot Home's full VM. JS/TS
    // continues to use the explicit native-runtime gate while parity work is in
    // progress.
    const is_html_entrypoint = std.mem.endsWith(u8, file_path, ".html");
    if (build_options.enable_jsc and (is_html_entrypoint or envFlagSet("HOME_NATIVE_VM"))) {
        runFileViaVM(allocator, file_path, extra_args) catch |err| {
            std.debug.print("{s}error:{s} native VM run failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
            std.process.exit(1);
        };
        return;
    }

    // Opt-in native path (Phase 2): `HOME_NATIVE_RUN=1 home run file.js` runs
    // through Home's OWN JSC runtime for plain `.js`/`.cjs` (script-mode; ESM
    // `.mjs` and TS still delegate). Gated so the default path is unchanged and
    // the bun-corpus spawn tests (which use `home run`) keep passing.
    // Native (CommonJS + TypeScript): plain .js/.cjs run as-is; .ts/.cts/.tsx
    // are type-stripped via the transpiler bridge. ESM (.mjs / import-export)
    // still delegates — it needs the bundler link stage / JSC module loader.
    // Best-effort native run: CommonJS + TypeScript run through Home's own JSC
    // realm; ESM (and anything the transpiler can't lower yet) returns false so
    // we transparently fall back to bun delegation below — so the flag is always
    // safe to set. ESM native execution awaits the VirtualMachine/link stage.
    if (build_options.enable_jsc and envFlagSet("HOME_NATIVE_RUN") and
        (std.mem.endsWith(u8, file_path, ".js") or std.mem.endsWith(u8, file_path, ".cjs") or
            std.mem.endsWith(u8, file_path, ".ts") or std.mem.endsWith(u8, file_path, ".cts") or
            std.mem.endsWith(u8, file_path, ".tsx")))
    {
        if (try runFileNative(allocator, file_path, extra_args)) return;
        // else: unsupported (ESM) — fall through to bun delegation.
    }

    // TODO(phase-12-2): Replace this delegation with the native Home runtime
    // once `packages/runtime/src/jsc/` is populated.
    const bun_path = findBunBinary() catch {
        // No system `bun` (the Phase-12 delegation crutch is unavailable).
        // Fall back to Home's OWN VirtualMachine, which now runs ESM + CJS +
        // TS via JSC's native module loader (same path as `HOME_NATIVE_VM=1`
        // and `home -e`). This is the native-first direction; the bun
        // delegation above remains only for environments that still have a
        // `bun` on PATH, so this fallback is a strict improvement (it never
        // changes behavior when bun is present).
        if (build_options.enable_jsc) {
            runFileViaVM(allocator, file_path, extra_args) catch |err| {
                std.debug.print("{s}error:{s} native VM run failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
                std.process.exit(1);
            };
            return;
        }
        std.debug.print("{s}Error:{s} `home run {s}`: no native JS/TS runtime yet (Phase 12 in progress) and the system `bun` binary was not found in pantry/global paths.\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.process.exit(1);
    };

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, bun_path);
    try argv.append(allocator, "run");
    try argv.append(allocator, file_path);
    for (extra_args) |a| try argv.append(allocator, a);

    try spawnInteractive(argv.items);
}

fn execBunCommand(allocator: std.mem.Allocator, bun_subcommand: []const u8, extra_args: []const [:0]const u8) !void {
    // TODO(phase-12-8/12-10): Replace with copied-from-Bun command surface.
    const bun_path = findBunBinary() catch {
        std.debug.print("{s}Error:{s} `home {s}` needs the system `bun` binary while Phase 12 is in progress.\n", .{ Color.Red.code(), Color.Reset.code(), bun_subcommand });
        std.process.exit(1);
    };

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, bun_path);
    try argv.append(allocator, bun_subcommand);
    for (extra_args) |a| try argv.append(allocator, a);

    try spawnInteractive(argv.items);
}

fn execPantryCommand(allocator: std.mem.Allocator, pantry_subcommand: []const u8, extra_args: []const [:0]const u8) !void {
    const pantry_path = findPantryBinary(allocator) catch {
        std.debug.print("{s}Error:{s} `home {s}` requires the Pantry CLI.\n", .{ Color.Red.code(), Color.Reset.code(), pantry_subcommand });
        std.process.exit(1);
    };
    defer allocator.free(pantry_path);

    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, pantry_path);
    try argv.append(allocator, pantry_subcommand);
    for (extra_args) |a| try argv.append(allocator, a);

    try spawnInteractive(argv.items);
}

/// `home pack` / `home pm pack` for builds without the native JSC runtime.
fn packCommand(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, args: []const [:0]const u8) !void {
    const pack = pkg_manager_mod.pack;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    const stdout = Io.File.stdout();
    var out = stdout.writer(g_io, &out_buffer);
    var err = Io.File.stderr().writer(g_io, &err_buffer);

    const flags = try arena.alloc([]const u8, args.len);
    for (args, flags) |arg, *flag| flag.* = arg;
    var options = pack.parseArgs(".", flags, &err.interface) catch |e| switch (e) {
        error.InvalidArgument => {
            try err.interface.flush();
            std.process.exit(1);
        },
        else => return e,
    };
    if (options.help) {
        try out.interface.writeAll(pack.usage);
        return out.interface.flush();
    }
    options.color = environ.get("NO_COLOR") == null and (stdout.supportsAnsiEscapeCodes(g_io) catch false);

    var packer: pack.Packer = .{
        .arena = arena,
        .io = g_io,
        .environ = environ,
        .options = options,
        .out = &out.interface,
        .err = &err.interface,
    };
    packer.run() catch |e| switch (e) {
        error.Reported => std.process.exit(packer.exit_code),
        else => return e,
    };
}

fn failJavaScriptCoreDisabled(command: []const u8) noreturn {
    std.debug.print("{s}Error:{s} `home {s}` requires a JSC-enabled build (build with -Denable_jsc=true)\n", .{
        Color.Red.code(),
        Color.Reset.code(),
        command,
    });
    std.process.exit(1);
}

/// Install the full native realm surface (console/process/web/crypto/timers/
/// misc/url/webcore/fetch/Bun/require) into `ctx`'s global. Shared by
/// `home eval` and the native `home run` path. `argv` becomes `process.argv`.
fn installRealmGlobals(allocator: std.mem.Allocator, ctx: anytype, global: anytype, argv: []const []const u8) void {
    home_rt.jsc.console_global.install(allocator, ctx, global);
    home_rt.jsc.process_global.install(allocator, ctx, global, argv);
    home_rt.jsc.web_globals.install(allocator, ctx, global);
    home_rt.jsc.crypto_global.install(allocator, ctx, global);
    home_rt.jsc.timers_global.install(allocator, ctx, global);
    home_rt.jsc.misc_globals.install(allocator, ctx, global);
    home_rt.jsc.url_global.install(allocator, ctx, global);
    home_rt.jsc.webcore_globals.install(allocator, ctx, global);
    home_rt.jsc.fetch_global.install(allocator, ctx, global);
    home_rt.jsc.bun_global.install(allocator, ctx, global);
    home_rt.jsc.password_global.install(allocator, ctx, global);
    home_rt.jsc.peek_global.install(allocator, ctx, global);
    home_rt.jsc.node_modules.install(allocator, ctx, global);
    home_rt.jsc.spawn_global.install(allocator, ctx, global);
    home_rt.jsc.dollar_global.install(allocator, ctx, global);
    home_rt.jsc.semver_global.install(allocator, ctx, global);
    home_rt.jsc.cookie_global.install(allocator, ctx, global);
    home_rt.jsc.toml_global.install(allocator, ctx, global);
    home_rt.jsc.serve_global.install(allocator, ctx, global);
    home_rt.jsc.socket_global.install(allocator, ctx, global);
}

/// Complete a native JSC run through Node-compatible natural process exit.
/// Listener failures are fatal, while a listener-assigned `process.exitCode`
/// becomes the host process status. Explicit `process.exit()` remains noreturn
/// and therefore never reaches this path.
fn finishNaturalProcess(allocator: std.mem.Allocator, ctx: anytype) void {
    var result = home_rt.jsc.process_global.emitNaturalExit(allocator, ctx) catch |err| {
        std.debug.print("{s}error:{s} failed to emit process exit: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
        std.process.exit(1);
    };
    defer result.deinit(allocator);

    if (result.exception_message) |message| {
        std.debug.print("{s}error:{s} process exit listener threw: {s}\n", .{ Color.Red.code(), Color.Reset.code(), message });
        std.process.exit(1);
    }
    if (result.exit_code != 0) std.process.exit(result.exit_code);
}

/// True when env var `name` is set to a non-empty value.
fn envFlagSet(name: [*:0]const u8) bool {
    const value = std.c.getenv(name) orelse return false;
    return value[0] != 0;
}

/// Holds the booted VM + entry path across the JSC API-lock callback boundary.
/// Faithful port of `Run.start` (bun.js.zig): the entrypoint load AND the whole
/// event-loop drain MUST run inside `holdAPILock` — JSC operations are undefined
/// behavior outside the API lock, which was the root cause of the earlier
/// non-deterministic rc=0/133 flips and lost stdout in the native VM path.
const VmRunState = struct {
    vm: *home_rt.jsc.VirtualMachine,
    entry_path: []const u8,
    print_result: bool = false,
    expose_gc: bool = false,
    cpu_profiler: bool = false,
    owned_preload_path: ?[]const u8 = null,

    var instance: VmRunState = undefined;

    /// Runs under the API lock (invoked via OpaqueWrap from holdAPILock). Mirrors
    /// `Run.start` (bun.js.zig:310-560): load the entry point as a module, report a
    /// rejected top-level promise, keep watched entries available for recovery, or
    /// drain the event loop until no async work remains. globalExit is noreturn.
    /// After a run that left an unhandled error (an uncaught throw, an unhandled
    /// rejection, or a `reportError`), Bun prints a `\nBun v<version> (<os>
    /// <arch>)` footer to stderr. The bun.js.zig `Run.start` does this via
    /// `any_unhandled`; the native runner mirrors it so the trailing two lines
    /// (blank + version) are present — Bun's tests strip exactly those two lines,
    /// so omitting them shifts real content into the stripped window.
    fn printUnhandledFooterIfNeeded(vm: *home_rt.jsc.VirtualMachine) void {
        if (vm.unhandled_error_counter == 0) return;
        vm.exit_handler.exit_code = 1;
        home_rt.jsc.SavedSourceMap.MissingSourceMapNoteInfo.print();
        home_rt.Output.prettyErrorln("<r>\n<d>{s}<r>", .{home_rt.Global.unhandled_error_bun_version_string});
        home_rt.Output.flush();
    }

    fn cleanupOwnedPreload(this: *VmRunState) void {
        if (this.owned_preload_path) |path| {
            Io.Dir.cwd().deleteFile(g_io, path) catch {};
            this.owned_preload_path = null;
        }
    }

    fn cleanupOwnedPreloadAtExit() callconv(.c) void {
        // Explicit process.exit() during entry evaluation never returns from
        // loadEntryPoint, so its generated preload needs a process-exit hook.
        instance.cleanupOwnedPreload();
    }

    /// Use JSC's actual module completion value, including statements, imports,
    /// and TypeScript. A console.log(expression) wrapper cannot preserve it.
    fn printEntryPointResult(vm: *home_rt.jsc.VirtualMachine) void {
        const result = vm.entry_point_result.value.get() orelse .js_undefined;
        const to_print = completion: {
            if (result.asAnyPromise()) |promise| {
                if (promise.status() != .pending) break :completion promise.result(vm.jsc_vm);
                // Match Run.start: a pending result does not itself keep the
                // event loop alive, but a later settlement is printed if work
                // scheduled by promise reactions makes progress.
                result.then2(vm.global, .js_undefined, home_rt.bun_js.Bun__onResolveEntryPointResult, home_rt.bun_js.Bun__onRejectEntryPointResult) catch {};
                vm.tick();
                vm.eventLoop().autoTickActive();
                while (vm.isEventLoopAlive()) {
                    vm.tick();
                    vm.eventLoop().autoTickActive();
                }
            }
            break :completion result;
        };
        to_print.print(vm.global, .Log, .Log);
    }

    fn start(this: *VmRunState) void {
        const vm = this.vm;

        if (this.cpu_profiler) {
            home_rt.jsc.CPUProfiler.setSamplingInterval(vm.jsc_vm, vm.cpu_profiler_config.?.interval);
            home_rt.jsc.CPUProfiler.startCPUProfiler(vm.jsc_vm);
            home_rt.analytics.Features.cpu_profile += 1;
        }
        if (this.expose_gc) Home__JSGlobalObject__addGc(vm.global);

        switch (vm.hot_reload) {
            .hot => home_rt.jsc.hot_reloader.HotReloader.enableHotModuleReloading(vm, this.entry_path),
            .watch => home_rt.jsc.hot_reloader.WatchReloader.enableHotModuleReloading(vm, this.entry_path),
            else => {},
        }

        if (vm.loadEntryPoint(this.entry_path)) |promise| {
            // Preloads have finished loading. Remove only our generated file,
            // including rejected-entry paths which exit without running defers.
            this.cleanupOwnedPreload();
            if (promise.status() == .rejected) {
                const handled = vm.uncaughtException(vm.global, promise.result(vm.global.vm()), true);
                promise.setHandled();
                vm.pending_internal_promise_reported_at = vm.hot_reload_counter;
                // A watched entry must remain alive after its initial
                // evaluation rejects so editing the file can recover it.
                // Match Run.start: register the main file before sleeping on
                // the watcher, regardless of whether user code handled the
                // rejection.
                if (vm.hot_reload != .none or handled) {
                    vm.addMainToWatcherIfNeeded();
                    vm.eventLoop().tick();
                    vm.eventLoop().tickPossiblyForever();
                } else {
                    vm.exit_handler.exit_code = 1;
                    home_rt.Output.flush();
                    printUnhandledFooterIfNeeded(vm);
                    vm.onExit();
                    vm.globalExit();
                }
            }
            _ = promise.result(vm.global.vm());
        } else |err| {
            this.cleanupOwnedPreload();
            if (vm.log.msgs.items.len > 0) {
                vm.log.print(home_rt.Output.errorWriterBuffered()) catch {};
                vm.log.msgs.items.len = 0;
            } else {
                home_rt.Output.prettyErrorln("Error occurred loading entry point: {s}", .{@errorName(err)});
            }
            vm.exit_handler.exit_code = 1;
            home_rt.Output.flush();
            vm.onExit();
            vm.globalExit();
        }

        if (vm.isWatcherEnabled()) {
            vm.reportExceptionInHotReloadedModuleIfNeeded();
            while (true) {
                while (vm.isEventLoopAlive()) {
                    vm.tick();
                    vm.reportExceptionInHotReloadedModuleIfNeeded();
                    vm.eventLoop().autoTickActive();
                }
                vm.onBeforeExit();
                vm.reportExceptionInHotReloadedModuleIfNeeded();
                vm.eventLoop().tickPossiblyForever();
            }
        }

        // Drain async work (timers, pending microtasks, TLA) to completion.
        while (vm.isEventLoopAlive()) {
            vm.tick();
            vm.eventLoop().autoTickActive();
        }
        if (this.print_result) printEntryPointResult(vm);
        vm.onBeforeExit();

        // Resolver/transpiler diagnostics can be nonfatal (for example a
        // missing tsconfig extends at debug log level). Run.start flushes them
        // after evaluation even when the entrypoint completed successfully.
        if (vm.log.msgs.items.len > 0) {
            home_rt.Output.flush();
            vm.log.print(home_rt.Output.errorWriterBuffered()) catch {};
            home_rt.Output.flush();
        }

        vm.global.handleRejectedPromises();
        // Flush buffered stdout/stderr (console.log) before the noreturn exit.
        home_rt.Output.flush();
        printUnhandledFooterIfNeeded(vm);
        vm.onExit();
        vm.globalExit();
    }
};

/// Run a file through Home's full VirtualMachine, which uses JSC's native
/// module loader (so ESM `import`/`export` work). Faithful port of `Run.boot`
/// (bun.js.zig:158-303): create the AST node stores, build a Mimalloc arena for
/// the VM allocator, init the VM, configure the transpiler/resolver, load env +
/// the source-code printer, mark the main-thread VM, then hand control to JSC via
/// `holdAPILock` so the entrypoint load + event loop run under the API lock.
///
/// The earlier minimal init was undefined behavior: it skipped the AST stores,
/// `loadExtraEnvAndSourceCodePrinter`, the main-thread-VM flag, and — critically —
/// ran loadEntryPoint OUTSIDE the API lock. Doing all of Run.boot's setup makes it
/// deterministic. Gated behind HOME_NATIVE_VM=1 while validated end-to-end.
/// Handle Bun-style inline-eval CLI invocations through the full VM:
/// `home [runtime-flags] (--print|-p) <expr>` and `home [runtime-flags]
/// (-e|--eval) <code>`. Returns true if it handled the args (in which case the
/// VM globalExits, so this never actually returns true), false otherwise.
/// `--expose-gc` exposes `globalThis.gc` (aliased to `Bun.gc`). The code runs
/// through `runFileViaVM` (real Bun globals) via a temp module, matching
/// `bun --print` / `bun -e`.
fn tryEvalFlagRun(allocator: std.mem.Allocator, args: []const [:0]const u8) !bool {
    if (comptime !build_options.enable_jsc) return false;
    var code: ?[]const u8 = null;
    var print_mode = false;
    var experimental_stream_iter = false;
    var extra: std.ArrayListUnmanaged([:0]const u8) = .empty;
    defer extra.deinit(allocator);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (code == null and std.mem.eql(u8, a, "--")) return false;
        if (std.mem.eql(u8, a, "--print") or std.mem.eql(u8, a, "-p")) {
            print_mode = true;
            if (code == null and i + 1 < args.len) {
                code = args[i + 1];
                i += 1;
            }
        } else if (code != null) {
            try extra.append(allocator, a);
        } else if (std.mem.eql(u8, a, "-e") or std.mem.eql(u8, a, "--eval")) {
            if (i + 1 < args.len) {
                code = args[i + 1];
                i += 1;
            }
        } else if (std.mem.eql(u8, a, "--expose-gc") or std.mem.eql(u8, a, "--expose_gc")) {
            // Parsed again by nativeRuntimeContext and installed on the VM.
        } else if (std.mem.eql(u8, a, "--experimental-stream-iter")) {
            // Only a leading runtime flag enables the feature. Once `-e` has
            // consumed its source, later flags are script arguments in Node.
            if (code == null) experimental_stream_iter = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            // Do not mistake an option value (for example the `module` in
            // `--input-type module --eval ...`) for a script entrypoint.
            if (code == null and runtimeFlagConsumesNext(a)) {
                if (i + 1 >= args.len) return false;
                i += 1;
            }
        } else if (code == null) {
            // A bare positional before any eval flag isn't ours (let the file
            // path / command handlers deal with it).
            return false;
        }
    }
    if (code == null) return false;
    if (experimental_stream_iter) {
        home_rt.jsc.ModuleLoader.HardcodedModule.setStreamIterEnabled(true);
    }

    // Preserve the raw module source for native completion-value evaluation.
    var src: std.ArrayListUnmanaged(u8) = .empty;
    defer src.deinit(allocator);
    try src.appendSlice(allocator, code.?);

    // Bun evaluates inline code as a virtual `<cwd>/[eval]` TypeScript module.
    // Keeping that synthetic path is important: relative imports in `-e`
    // resolve from the caller's cwd, not from an implementation temp directory.
    runFileViaVMOpts(allocator, "[eval]", inlineEvalArguments(extra.items), true, src.items, print_mode, null) catch |err| {
        std.debug.print("{s}error:{s} eval failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
        std.process.exit(1);
    };
    return true;
}

/// Run `home -e <code>` (no `--print`) through the FULL VirtualMachine — the
/// same faithful path as a `.ts`/`.js` file run — instead of the reduced
/// `evalCommand` shim engine. `bun -e` treats inline source as TypeScript by
/// default, so the code is exposed through the VM's virtual `[eval]` module and
/// the real transpiler strips the types. This gives inline eval the complete Bun runtime (real
/// globals) and, crucially, the faithful uncaught-error printer (source preview
/// + stack + version footer, lone-surrogate-safe) rather than the shim's bare
/// `error: <message>` line. `extra_args` become `process.argv[2..]`.
/// globalExits on success (noreturn via runFileViaVM), so it never returns true.
fn runInlineEvalViaVM(allocator: std.mem.Allocator, code: []const u8, extra_args: []const [:0]const u8) !void {
    return runInlineEvalModeViaVM(allocator, code, extra_args, false);
}

fn inlineEvalArguments(args: []const [:0]const u8) []const [:0]const u8 {
    // A leading end-of-options separator is CLI syntax, not a script arg.
    // Later separators are ordinary user data and must remain untouched.
    return if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args[1..] else args;
}

fn runInlineEvalModeViaVM(allocator: std.mem.Allocator, code: []const u8, extra_args: []const [:0]const u8, print_result: bool) !void {
    if (comptime !build_options.enable_jsc) return error.JscDisabled;
    // Keep the caller's exact text: process._eval exposes this source verbatim.
    try runFileViaVMOpts(allocator, "[eval]", inlineEvalArguments(extra_args), true, code, print_result, null);
}

/// Package lookup may fall through to a module. Reuse its parsed context:
/// parsing twice would apply a relative --cwd twice and lose loaded bunfig data.
const NativeRuntimeContext = if (build_options.enable_jsc) home_rt.cli.Command.Context else void;
const NativeCommandTag = if (build_options.enable_jsc) home_rt.cli.Command.Tag else enum {
    AutoCommand,
    RunCommand,
};
var g_native_runtime_context: ?NativeRuntimeContext = null;

fn nativeRuntimeContext(inline_eval: bool) !NativeRuntimeContext {
    if (g_native_runtime_context) |ctx| return ctx;
    const allocator = home_rt.default_allocator;
    home_rt.ast.Expr.Data.Store.create();
    home_rt.ast.Stmt.Data.Store.create();
    const log = try allocator.create(home_rt.logger.Log);
    log.* = home_rt.logger.Log.init(allocator);

    const raw = home_rt.argv;
    var parser_args: std.ArrayListUnmanaged([:0]const u8) = .empty;
    if (inline_eval) {
        // The eval dispatcher already owns source and trailing script args.
        // Only parse the leading runtime options, never flags in user argv.
        try parser_args.append(allocator, raw[0]);
        var i: usize = 1;
        while (i < raw.len) : (i += 1) {
            const arg = raw[i];
            if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--eval") or
                std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print") or
                arg.len == 0 or arg[0] != '-') break;
            try parser_args.append(allocator, arg);
            if (runtimeFlagConsumesNext(arg) and i + 1 < raw.len) {
                i += 1;
                try parser_args.append(allocator, raw[i]);
            }
        }
        // Use a recognized module extension so bunfig loads before CLI
        // overrides are applied. This is parser input, not the VM entry path.
        try parser_args.append(allocator, "[eval].ts");
    } else if (leadingRuntimeRunIndex(raw)) |run_index| {
        try parser_args.appendSlice(allocator, &.{ raw[0], "run" });
        try parser_args.appendSlice(allocator, raw[1..run_index]);
        try parser_args.appendSlice(allocator, raw[run_index + 1 ..]);
    } else {
        try parser_args.appendSlice(allocator, raw);
    }
    home_rt.clap.args.setProcessArgs(parser_args.items);
    const is_run = !inline_eval and parser_args.items.len > 1 and std.mem.eql(u8, parser_args.items[1], "run");
    const ctx = if (is_run)
        try home_rt.cli.Command.createContextData(allocator, log, .RunCommand)
    else
        try home_rt.cli.Command.createContextData(allocator, log, .AutoCommand);
    if (!ctx.debug.loaded_bunfig) {
        try home_rt.cli.Arguments.loadConfigPath(allocator, true, "bunfig.toml", ctx, .RunCommand);
    }
    g_native_runtime_context = ctx;
    return ctx;
}

fn runFileViaVM(allocator: std.mem.Allocator, file_path: []const u8, extra_args: []const [:0]const u8) !void {
    return runFileViaVMOpts(allocator, file_path, extra_args, false, null, false, null);
}

fn escapeForJsString(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var needs_escape = false;
    for (input) |char| {
        if (char == '\\' or char == '"' or char == '\n' or char == '\r' or char == '\t') {
            needs_escape = true;
            break;
        }
    }
    if (!needs_escape) return allocator.dupe(u8, input);

    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);
    try result.ensureTotalCapacity(allocator, input.len + 16);
    for (input) |char| switch (char) {
        '\\' => try result.appendSlice(allocator, "\\\\"),
        '"' => try result.appendSlice(allocator, "\\\""),
        '\n' => try result.appendSlice(allocator, "\\n"),
        '\r' => try result.appendSlice(allocator, "\\r"),
        '\t' => try result.appendSlice(allocator, "\\t"),
        else => try result.append(allocator, char),
    };
    return result.toOwnedSlice(allocator);
}

const NativeStandaloneModuleGraph = if (build_options.enable_jsc) home_rt.StandaloneModuleGraph else void;

fn runStandaloneViaVM(graph: *NativeStandaloneModuleGraph, extra_args: []const [:0]const u8) !void {
    return runFileViaVMOpts(home_rt.default_allocator, graph.entryPoint().name, extra_args, false, null, false, graph);
}

fn standaloneRuntimeContext(graph: *const NativeStandaloneModuleGraph) !NativeRuntimeContext {
    const allocator = home_rt.default_allocator;
    var parser_args = std.array_list.Managed([:0]const u8).init(allocator);
    try parser_args.append(home_rt.argv[0]);

    if (home_rt.env_var.BUN_OPTIONS.get()) |options| {
        const before = parser_args.items.len;
        try home_rt.appendOptionsEnv(options, [:0]const u8, &parser_args);
        home_rt.bun_options_argc = parser_args.items.len - before;
    }
    if (graph.compile_exec_argv.len > 0) {
        try home_rt.appendOptionsEnv(graph.compile_exec_argv, [:0]const u8, &parser_args);
    }

    if (parser_args.items.len == 1) {
        return home_rt.cli.Cli.initStandaloneContext(allocator);
    }

    home_rt.clap.args.setProcessArgs(parser_args.items);
    return try home_rt.cli.Cli.initContext(allocator, .AutoCommand);
}

fn runFileViaVMOpts(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    extra_args: []const [:0]const u8,
    inject_node_globals: bool,
    eval_source_text: ?[]const u8,
    print_result: bool,
    standalone_graph: ?*NativeStandaloneModuleGraph,
) !void {
    if (comptime !build_options.enable_jsc) return error.JscDisabled;

    // Parse before resolving the entry: --cwd changes both module resolution
    // and config discovery. Keep Command.get() pointing at this real context.
    const ctx = if (standalone_graph) |graph|
        try standaloneRuntimeContext(graph)
    else
        try nativeRuntimeContext(std.mem.eql(u8, file_path, "[eval]"));

    if (standalone_graph) |graph| {
        if (!ctx.debug.loaded_bunfig and !graph.flags.disable_autoload_bunfig) {
            try home_rt.cli.Arguments.loadConfigPath(ctx.allocator, true, "bunfig.toml", ctx, .RunCommand);
        }
    }

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const p = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CwdUnavailable;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(p)));
    const abs_path: []const u8 = if (std.fs.path.isAbsolute(file_path))
        file_path
    else
        std.fs.path.join(allocator, &.{ cwd, file_path }) catch file_path;
    var vm_entry_path = abs_path;
    var synthetic_eval_entry = eval_source_text != null;

    // Faithful to Run.boot: JSC (WTF + Options + heap size-class tables) must be
    // initialized exactly once before any VM is created. Skipping this makes
    // JSC::VM::tryCreate crash in MarkedSpace::sizeClasses().
    home_rt.jsc.initialize(print_result);

    // Faithful to Run.boot: the AST node stores must exist before the module
    // loader transpiles anything (the parser allocates Expr/Stmt data from them).
    home_rt.ast.Expr.Data.Store.create();
    home_rt.ast.Stmt.Data.Store.create();

    // The VM owns its memory through a Mimalloc arena (Run.boot: `Arena.init()`).
    // This frame never returns before globalExit, so a local arena stays valid.
    var arena = home_rt.MimallocArena.init();

    var args = ctx.args;
    args.disable_hmr = ctx.debug.hot_reload == .none;
    args.target = home_rt.schema.api.Target.bun;
    // Preserve Home's existing repeated/comma-separated condition support.
    var conditions: std.ArrayListUnmanaged([]const u8) = .empty;
    for (args.conditions) |value| {
        var it = std.mem.splitScalar(u8, value, ',');
        while (it.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len > 0) try conditions.append(allocator, trimmed);
        }
    }
    args.conditions = conditions.items;

    // Build the preload list and WRITE any temp preload file to disk BEFORE the
    // VM (and its resolver) is initialized. `bun -e`/`--eval` exposes the node
    // builtin modules as globals (Node-REPL style) via a PRELOAD module — it
    // runs in the entry's realm before the entry, so user error line/column
    // numbers are unaffected; file runs do NOT inject these. The temp MUST be on
    // disk before init: VM init enumerates and caches the cwd's directory
    // listing, and if the node-globals temp is written afterward while the cwd
    // is itself the temp's directory (e.g. `home -e` run from /tmp, which is
    // /private/tmp), the freshly-written file is absent from that cached listing
    // and the resolver reports "Cannot find module". The `vm.preload` assignment
    // (which needs `vm`) stays after init.
    var preload_list: std.ArrayListUnmanaged([]const u8) = .empty;
    var owned_preload_path: ?[]const u8 = null;
    errdefer if (owned_preload_path) |path| Io.Dir.cwd().deleteFile(g_io, path) catch {};
    if (inject_node_globals) {
        const boot =
            \\const N=["assert","async_hooks","buffer","child_process","cluster","console","constants","crypto","dgram","diagnostics_channel","dns","domain","events","fs","http","http2","https","inspector","net","os","path","perf_hooks","process","punycode","querystring","readline","stream","string_decoder","sys","timers","tls","trace_events","tty","url","util","v8","vm","wasi","worker_threads","zlib"];
            \\for(const n of N){try{if(typeof globalThis[n]==="undefined")globalThis[n]=require("node:"+n);}catch{}}
        ;
        const tmp_base: []const u8 = if (g_environ_map) |em|
            em.get("TMPDIR") orelse em.get("TEMP") orelse em.get("TMP") orelse "/tmp"
        else
            "/tmp";
        const trimmed_tmp = std.mem.trimEnd(u8, tmp_base, "/\\");
        var rand_bytes: [16]u8 = undefined;
        g_io.random(&rand_bytes);
        const hex_token = std.fmt.bytesToHex(rand_bytes, .lower);
        const pre_path = try std.fmt.allocPrint(allocator, "{s}/home-eval-globals-{s}.js", .{
            if (trimmed_tmp.len > 0) trimmed_tmp else "/tmp",
            hex_token,
        });
        errdefer allocator.free(pre_path);
        const pre_file = try Io.Dir.cwd().createFile(g_io, pre_path, .{
            .exclusive = true,
            .permissions = if (comptime native_os == .windows) .default_file else .fromMode(0o600),
        });
        owned_preload_path = pre_path;
        {
            defer pre_file.close(g_io);
            try pre_file.writeStreamingAll(g_io, boot);
        }
        try preload_list.append(allocator, pre_path);
    }
    // User `--require`/`-r`/`--preload` modules (run before the entry).
    try preload_list.appendSlice(allocator, ctx.preloads);

    const vm = if (standalone_graph) |graph|
        try home_rt.jsc.VirtualMachine.initWithModuleGraph(.{
            .allocator = arena.allocator(),
            .args = args,
            .log = ctx.log,
            .graph = graph,
            .is_main_thread = true,
            .store_fd = ctx.debug.hot_reload != .none,
            .smol = ctx.runtime_options.smol,
            .debugger = ctx.runtime_options.debugger,
            .dns_result_order = home_rt.api.dns.Resolver.Order.fromStringOrDie(ctx.runtime_options.dns_result_order),
        })
    else
        try home_rt.jsc.VirtualMachine.init(.{
            .allocator = arena.allocator(),
            .args = args,
            .log = ctx.log,
            .is_main_thread = true,
            .store_fd = ctx.debug.hot_reload != .none,
            .eval = print_result,
            .smol = ctx.runtime_options.smol,
            .debugger = ctx.runtime_options.debugger,
            .dns_result_order = home_rt.api.dns.Resolver.Order.fromStringOrDie(ctx.runtime_options.dns_result_order),
        });

    var b = &vm.transpiler;
    vm.arena = &arena;
    vm.allocator = arena.allocator();

    // The module loader recognizes `<cwd>/[eval]` and reads its contents from
    // `eval_source` instead of disk. Besides matching Bun's implementation,
    // this makes `import "./relative.js"` inside `-e` resolve against cwd.
    if (eval_source_text) |source_text| {
        const eval_source = try allocator.create(home_rt.logger.Source);
        eval_source.* = home_rt.logger.Source.initPathString(abs_path, source_text);
        vm.module_loader.eval_source = eval_source;
        if (print_result) b.options.dead_code_elimination = false;
    } else if (ctx.runtime_options.cron_title.len > 0 and ctx.runtime_options.cron_period.len > 0) {
        // Match Bun's Run.boot cron execution mode. The registered OS job
        // launches `run --cron-title=... --cron-period=... <module>`; execute a
        // synthetic eval module that imports that entry and awaits its
        // default.scheduled handler before the process exits.
        const escaped_path = try escapeForJsString(allocator, abs_path);
        const escaped_period = try escapeForJsString(allocator, ctx.runtime_options.cron_period);
        const cron_script = try std.fmt.allocPrint(allocator,
            \\const mod = await import("{s}");
            \\const scheduled = (mod.default || mod).scheduled;
            \\if (typeof scheduled !== "function") throw new Error("Module does not export default.scheduled()");
            \\const controller = {{ cron: "{s}", type: "scheduled", scheduledTime: Date.now() }};
            \\await scheduled(controller);
        , .{ escaped_path, escaped_period });
        const eval_path = try std.fs.path.join(allocator, &.{ cwd, "[eval]" });
        const eval_source = try allocator.create(home_rt.logger.Source);
        eval_source.* = home_rt.logger.Source.initPathString(eval_path, cron_script);
        vm.module_loader.eval_source = eval_source;
        vm_entry_path = eval_path;
        synthetic_eval_entry = true;
    }

    // `process.argv` is built as [execPath, scriptPath, ...vm.argv]; vm.argv holds
    // the user's script arguments. Without this, `home file.js a b c` (and the
    // Bun.spawn(cmd:[bunExe(),script,arg]) shape Bun's tests use) would see an
    // argv missing every trailing arg — e.g. `process.argv.at(-1)` returns the
    // script path, so `Bun.sleep(parseFloat(arg))` becomes `sleep(NaN)`. Copy
    // the [:0]const u8 args into the []const u8 slice vm.argv expects.
    if (extra_args.len > 0) {
        const argv_slice = try allocator.alloc([]const u8, extra_args.len);
        for (extra_args, argv_slice) |src, *dst| dst.* = src;
        vm.argv = argv_slice;
    }

    // Preloads were built and written to disk above (before VM init).
    // loadEntryPoint runs them when `vm.preload` is non-empty.
    if (preload_list.items.len > 0) vm.preload = try preload_list.toOwnedSlice(allocator);

    // The native entry uses the same parsed resolver/transpiler settings as Run.boot.
    b.options.install = ctx.install;
    b.resolver.opts.install = ctx.install;
    b.resolver.opts.global_cache = ctx.debug.global_cache;
    b.resolver.opts.prefer_offline_install = (ctx.debug.offline_mode_setting orelse .online) == .offline;
    b.resolver.opts.prefer_latest_install = (ctx.debug.offline_mode_setting orelse .online) == .latest;
    b.options.global_cache = b.resolver.opts.global_cache;
    b.options.prefer_offline_install = b.resolver.opts.prefer_offline_install;
    b.options.prefer_latest_install = b.resolver.opts.prefer_latest_install;
    b.resolver.env_loader = b.env;
    b.options.minify_identifiers = ctx.bundler_options.minify_identifiers;
    b.options.minify_whitespace = ctx.bundler_options.minify_whitespace;
    b.options.ignore_dce_annotations = ctx.bundler_options.ignore_dce_annotations;
    b.resolver.opts.minify_identifiers = ctx.bundler_options.minify_identifiers;
    b.resolver.opts.minify_whitespace = ctx.bundler_options.minify_whitespace;
    if (standalone_graph) |graph| {
        b.options.env.disable_default_env_files = graph.flags.disable_default_env_files;
        b.options.env.behavior = if (graph.flags.disable_default_env_files) .disable else .load_all_without_inlining;
        b.resolver.opts.load_tsconfig_json = !graph.flags.disable_autoload_tsconfig;
        b.resolver.opts.load_package_json = !graph.flags.disable_autoload_package_json;
    } else {
        b.options.env.behavior = .load_all_without_inlining;
    }
    switch (ctx.debug.macros) {
        .disable => b.options.no_macros = true,
        .map => |macros| b.options.macro_remap = macros,
        .unspecified => {},
    }

    b.configureDefines() catch return error.ConfigureDefinesFailed;

    home_rt.http.AsyncHTTP.loadEnv(vm.allocator, vm.log, b.env);
    home_rt.http.AsyncHTTP.preconnectFromCli(ctx.runtime_options.preconnect);
    vm.loadExtraEnvAndSourceCodePrinter();
    vm.is_main_thread = true;
    vm.hot_reload = ctx.debug.hot_reload;
    home_rt.jsc.VirtualMachine.is_main_thread_vm = true;

    if (vm.transpiler.env.get("TZ")) |tz| {
        if (tz.len > 0) _ = vm.global.setTimeZone(&home_rt.jsc.ZigString.init(tz));
    }

    // HTML entry points do not evaluate as ordinary JavaScript modules. Bun's
    // Run.boot routes them through the internal HTML bootstrap, which imports
    // the bundle and starts Bun.serve(). The Home-owned VM runner must set the
    // same discriminator or `home index.html` resolves the file and then exits
    // successfully without ever starting the development server.
    vm.main_is_html_entrypoint = b.options.loader(std.fs.path.extension(abs_path)) == .html;
    // Synthetic eval entries are omitted from process.argv, matching
    // `bun -e` (argv = [exe, ...userArgs], no script path).
    vm.main_is_eval_entry = synthetic_eval_entry;

    if (ctx.runtime_options.cpu_prof.enabled) {
        const options = ctx.runtime_options.cpu_prof;
        vm.cpu_profiler_config = .{ .name = options.name, .dir = options.dir, .md_format = options.md_format, .json_format = options.json_format, .interval = options.interval };
    }
    if (ctx.runtime_options.heap_prof.enabled) {
        const options = ctx.runtime_options.heap_prof;
        vm.heap_profiler_config = .{ .name = options.name, .dir = options.dir, .text_format = options.text_format };
        home_rt.analytics.Features.heap_snapshot += 1;
    }

    // Hand control to JSC under the API lock; start() loads + runs the entry.
    VmRunState.instance = .{
        .vm = vm,
        .entry_path = vm_entry_path,
        .print_result = print_result,
        .expose_gc = ctx.runtime_options.expose_gc,
        .cpu_profiler = ctx.runtime_options.cpu_prof.enabled,
        .owned_preload_path = owned_preload_path,
    };
    if (owned_preload_path != null) home_rt.Global.addExitCallback(VmRunState.cleanupOwnedPreloadAtExit);
    const callback = home_rt.jsc.OpaqueWrap(VmRunState, VmRunState.start);
    vm.global.vm().holdAPILock(&VmRunState.instance, callback);
}

const bun_resolver_fixture_modules = "packages/home_test/fixtures/bun-resolver-node-modules";

fn argsTargetBunResolverTest(args: []const [:0]const u8) bool {
    const suffix = "packages/runtime/test/test/js/bun/resolve/resolve.test.ts";
    for (args) |arg| {
        if (std.mem.endsWith(u8, arg, suffix)) return true;
    }
    return false;
}

/// Run `home test` through Home's native option parser, test runner, and VM.
/// The dispatcher has normalized `args`; the shared parser handles test,
/// runtime, transpiler, and bunfig configuration before executing user code.
/// TestCommand exits after reporting results. Gated behind HOME_NATIVE_VM=1.
fn runTestsViaVM(allocator_unused: std.mem.Allocator, args: []const [:0]const u8) !void {
    if (comptime !build_options.enable_jsc) return error.JscDisabled;
    _ = allocator_unused;
    // `home test` IS a test context, so allow `bun:internal-for-testing` (Bun's
    // `bun test` enables it for the same reason). In debug builds
    // `Environment.isDebug` already bypasses the gate, but release builds return
    // null without this — which broke the test harness's
    // `String.prototype.isUTF16/isLatin1` (→ toBeUTF16String etc., ENOENT on
    // `bun:internal-for-testing`) across many tests. Set the real ModuleLoader
    // flag directly (the env-var route isn't honored from `home test`).
    home_rt.allowInternalForTestingAPIs();
    // Bun stamps `bun.start_time` at process entry (its own main.zig); the test
    // runner's "Ran N tests across M files. [Xms]" summary measures elapsed from
    // it. The Home binary has a different entry point, so that var is still 0
    // here — printStartEnd would then report the whole monotonic clock (~days).
    // Stamp it now so the summary reports the actual test-run duration. Use the
    // exact same clock source the runner's summary reads for `end`
    // (getRoughTickCount(.force_real_time), a monotonic tick) — nanoTimestamp()
    // here is CLOCK.REALTIME (epoch) and would make end-start wildly negative.
    home_rt.start_time = home_rt.getRoughTickCount(.force_real_time).ns();
    // Bun's test runner runs on `default_allocator` (mimalloc). Home's main
    // uses a leak-checking DebugAllocator, but the JSC string machinery
    // (ZigString.Slice.intoOwnedSlice) has a fast no-copy path gated on the
    // allocator being `default_allocator`; with any other allocator it takes
    // the slow copy+deinit path, which double-frees JSC-borrowed bytes. Match
    // Bun and run the VM test runner on default_allocator.
    const allocator = home_rt.default_allocator;

    // Bun's resolver corpus assumes the dependency set from Bun's monorepo.
    // Keep the upstream corpus mirror pristine while exposing the three tiny
    // packages its fixtures actually exercise. Scope NODE_PATH to this exact
    // test so ordinary Home programs retain their normal resolution boundary.
    var previous_node_path: ?[:0]u8 = null;
    var configured_node_path = false;
    defer if (previous_node_path) |value| allocator.free(value);
    if (argsTargetBunResolverTest(args)) {
        const process_cwd = try home_rt.getcwdAlloc(allocator);
        defer allocator.free(process_cwd);
        const fixture_path = try std.fs.path.resolve(allocator, &.{ process_cwd, bun_resolver_fixture_modules });
        defer allocator.free(fixture_path);

        if (std.c.getenv("NODE_PATH")) |raw| {
            previous_node_path = try home_rt.dupeZ(allocator, u8, std.mem.span(raw));
        }

        const node_path = if (previous_node_path) |value|
            try std.mem.concat(allocator, u8, &.{ fixture_path, &[_]u8{std.fs.path.delimiter}, value })
        else
            try allocator.dupe(u8, fixture_path);
        defer allocator.free(node_path);

        const node_path_z = try home_rt.dupeZ(allocator, u8, node_path);
        defer allocator.free(node_path_z);
        if (setenv("NODE_PATH", node_path_z.ptr, 1) != 0) return error.SetEnvironmentFailed;
        configured_node_path = true;
    }
    defer if (configured_node_path) {
        if (previous_node_path) |value| {
            _ = setenv("NODE_PATH", value.ptr, 1);
        } else {
            _ = unsetenv("NODE_PATH");
        }
    };

    // Preserve Bun's project layout: the mirrored root contains bunfig.toml,
    // test/, and a source link to Home's actual runtime implementation. Moving
    // up to packages/runtime changes process.cwd() and breaks unchanged
    // snapshots and repository-relative fixture paths.
    var effective_args: []const [:0]const u8 = args;
    var rewritten_args: ?[][:0]const u8 = null;
    var rewritten_values: std.ArrayListUnmanaged([:0]u8) = .empty;
    defer {
        for (rewritten_values.items) |value| allocator.free(value);
        rewritten_values.deinit(allocator);
        if (rewritten_args) |values| allocator.free(values);
    }
    var original_cwd: ?[:0]u8 = null;
    var previous_pwd: ?[:0]u8 = null;
    var configured_pwd = false;
    defer {
        if (original_cwd) |cwd| {
            std.Io.Threaded.chdir(cwd) catch unreachable;
            allocator.free(cwd);
        }
        if (configured_pwd) {
            if (previous_pwd) |value| {
                _ = setenv("PWD", value.ptr, 1);
                allocator.free(value);
            } else {
                _ = unsetenv("PWD");
            }
        }
    }

    // A native invocation owns its working directory, including children
    // spawned by corpus tests. The coordinator already selects the corpus
    // context before launching its native child.
    if (!envFlagSet("HOME_NATIVE_VM") and !(try nativeCorpusContext(args)).explicit and !(try nativeCorpusUsesMixedRoots(allocator, args))) if (argTargetsBunCorpus(args)) |target| {
        const corpus_path = switch (target) {
            .root => |path| path,
            .directory => |directory| directory.corpus_path,
            .file => |file| file.corpus_path,
        };
        const cwd = try home_rt.getcwdAlloc(allocator);
        original_cwd = cwd;
        const corpus_root = try std.fs.path.resolve(allocator, &.{ cwd, corpus_path });
        defer allocator.free(corpus_root);

        const mirror_root = std.fs.path.dirname(corpus_root) orelse return error.InvalidCorpusRoot;
        var has_explicit_config = false;
        for (args) |arg| {
            if (std.mem.eql(u8, arg, "--config") or std.mem.startsWith(u8, arg, "--config=") or
                std.mem.eql(u8, arg, "-c") or std.mem.startsWith(u8, arg, "-c=")) has_explicit_config = true;
        }
        const config_arg_count: usize = if (has_explicit_config) 0 else 2;
        const normalized = try allocator.alloc([:0]const u8, args.len + config_arg_count);
        rewritten_args = normalized;
        if (!has_explicit_config) {
            const config_path = try home_rt.dupeZ(allocator, u8, "./bunfig.toml");
            try rewritten_values.append(allocator, config_path);
            normalized[0] = "--config";
            normalized[1] = config_path;
        }
        const corpus_positions = try allocator.alloc(bool, args.len);
        defer allocator.free(corpus_positions);
        @memset(corpus_positions, false);
        var corpus_arg_iterator = NativeCorpusArgIterator{ .args = args };
        var corpus_arg_parser = home_rt.clap.StreamingClap(home_rt.clap.Help, NativeCorpusArgIterator){ .params = &home_rt.cli.Arguments.test_params, .iter = &corpus_arg_iterator };
        while (try corpus_arg_parser.next()) |parsed| {
            if (parsed.param.names.long != null or parsed.param.names.short != null) continue;
            const value = parsed.value orelse continue;
            for (args, 0..) |candidate, position| if (candidate.ptr == value.ptr) {
                corpus_positions[position] = true;
            };
        }
        for (args, 0..) |arg, index| {
            const rewritten = if (if (corpus_positions[index]) resolveBunCorpusTarget(arg) else null) |arg_target|
                try bunCorpusTestArgument(allocator, arg_target)
            else {
                normalized[index + config_arg_count] = arg;
                continue;
            };
            try rewritten_values.append(allocator, rewritten);
            normalized[index + config_arg_count] = rewritten;
        }
        effective_args = normalized;
        if (std.c.getenv("PWD")) |raw| {
            previous_pwd = try home_rt.dupeZ(allocator, u8, std.mem.span(raw));
        }
        configured_pwd = true;
        try std.Io.Threaded.chdir(mirror_root);
        const mirror_root_z = try home_rt.dupeZ(allocator, u8, mirror_root);
        defer allocator.free(mirror_root_z);
        if (setenv("PWD", mirror_root_z.ptr, 1) != 0) return error.SetEnvironmentFailed;
    };

    const log = try allocator.create(home_rt.logger.Log);
    log.* = home_rt.logger.Log.init(allocator);

    // Parse the same test/runtime/configuration options as the native CLI.
    // Keep parser argv separate from process.argv: Home's dispatcher has
    // already normalized the test command's arguments, but user code must
    // still observe the original executable and argument list.
    const parser_argv = try allocator.alloc([:0]const u8, effective_args.len + 2);
    parser_argv[0] = home_rt.argv[0];
    parser_argv[1] = "test";
    @memcpy(parser_argv[2..], effective_args);
    home_rt.clap.args.setProcessArgs(parser_argv);
    const ctx = try home_rt.cli.Command.createContextData(allocator, log, .TestCommand);
    ctx.start_time = home_rt.start_time;

    try home_rt.cli.TestCommand.exec(ctx);
}

/// Execute a JS/TS file through Home's OWN native JSC runtime (not bun
/// delegation). Returns `true` if it ran natively, `false` if the entry isn't
/// supported yet (ESM / un-lowerable) so the caller can delegate to bun. A
/// genuine runtime error in the script still exits non-zero.
fn runFileNative(allocator: std.mem.Allocator, file_path: []const u8, extra_args: []const [:0]const u8) !bool {
    if (comptime !build_options.enable_jsc) {
        return false;
    } else {
        // Capability pre-check: if the entry can't be transpiled to CommonJS
        // (e.g. it's ESM), bail to the caller so it delegates to bun rather
        // than failing. (.json never reaches here.)
        {
            const probe = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch return false;
            defer allocator.free(probe);
            const out = home_rt.jsc.transpiler_bridge.transpileToCjs(allocator, probe, file_path) catch return false;
            allocator.free(out);
        }
        // Resolve the entry to an absolute path so the CommonJS loader treats
        // it as a path (not a bare specifier) and binds the module's require()
        // to its own directory (so the entry's relative require()s resolve).
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        var abs_owned = false;
        const abs_path: []const u8 = if (std.fs.path.isAbsolute(file_path))
            file_path
        else blk: {
            const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse {
                std.debug.print("{s}error:{s} cannot resolve cwd\n", .{ Color.Red.code(), Color.Reset.code() });
                std.process.exit(1);
            };
            const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
            const joined = std.fs.path.join(allocator, &.{ cwd, file_path }) catch break :blk file_path;
            abs_owned = true;
            break :blk joined;
        };
        defer if (abs_owned) allocator.free(abs_path);

        // process.argv = [exe, file, ...extra_args]
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        argv.append(allocator, "home") catch {};
        argv.append(allocator, abs_path) catch {};
        for (extra_args) |a| argv.append(allocator, a) catch {};

        var engine = home_rt.jsc.engine.Engine.init(allocator) catch |err| {
            std.debug.print("{s}error:{s} failed to start JavaScriptCore: {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
            std.process.exit(1);
        };
        defer engine.deinit();
        const ctx = engine.currentContext();
        const global = engine.currentGlobalObject();
        installRealmGlobals(allocator, ctx, global, argv.items);

        // Run the entry through the CommonJS loader (transpiles TS, binds a
        // dir-scoped require, caches). Safely JSON-encode the path and escape
        // JS line/paragraph separators (U+2028 / U+2029) with no unescaped fallback.
        const json_path = try std.json.Stringify.valueAlloc(allocator, abs_path, .{});
        defer allocator.free(json_path);
        const safe_ls = try std.mem.replaceOwned(u8, allocator, json_path, "\xe2\x80\xa8", "\\u2028");
        defer allocator.free(safe_ls);
        const safe_js_str = try std.mem.replaceOwned(u8, allocator, safe_ls, "\xe2\x80\xa9", "\\u2029");
        defer allocator.free(safe_js_str);
        const bootstrap = try std.fmt.allocPrint(allocator, "require({s});", .{safe_js_str});
        defer allocator.free(bootstrap);

        const evaluation = try home_rt.jsc.evaluate.evaluateUtf8Detailed(allocator, ctx, bootstrap, abs_path, 1);
        defer evaluation.deinit(allocator);
        if (evaluation.exception != null) {
            const message = evaluation.exception_message orelse "uncaught exception";
            std.debug.print("{s}error:{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), message });
            std.process.exit(1);
        }
        home_rt.jsc.timers_global.drain(ctx);
        // If the script called Bun.serve(), stay alive and serve requests
        // (blocks until the process is killed); no-op otherwise.
        home_rt.jsc.serve_global.runLoop(allocator, ctx);
        home_rt.jsc.socket_global.runLoop(allocator, ctx);
        finishNaturalProcess(allocator, ctx);
        return true;
    }
}

/// `home eval <code> [--print|-p]` — execute a JavaScript source string
/// through Home's OWN JavaScriptCore runtime (`home_rt.jsc`), NOT by
/// delegating to the system `bun` binary like `home run` currently does.
/// This is the Phase-1 JS-callable bridge surface.
///
/// Faithful to `bun eval` / `bun -e`: the result is not auto-printed. Pass
/// `--print`/`-p` (mirroring `bun --print`) to render the last value. A thrown
/// exception is reported to stderr and produces a non-zero exit code.
fn evalCommand(allocator: std.mem.Allocator, code: []const u8, print_result: bool, extra_args: []const []const u8) !void {
    if (comptime !build_options.enable_jsc) {
        std.debug.print("{s}error:{s} 'eval' requires a JSC-enabled build (build with -Denable_jsc=true)\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    } else {
        var engine = home_rt.jsc.engine.Engine.init(allocator) catch |err| {
            std.debug.print("{s}error:{s} failed to start JavaScriptCore: {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
            std.process.exit(1);
        };
        defer engine.deinit();

        const ctx = engine.currentContext();
        const global = engine.currentGlobalObject();
        // process.argv = [exe, ...extra_args] (bun -e parity: no script path).
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(allocator);
        argv.append(allocator, "home") catch {};
        for (extra_args) |a| argv.append(allocator, a) catch {};
        installRealmGlobals(allocator, ctx, global, argv.items);

        // `bun -e` treats inline source as TypeScript by default — strip types
        // through the real Bun parser so `home -e "const x: number = 1"` runs.
        // Fall back to the raw source on a parse error (preserves prior plain-JS
        // behavior for anything the transform can't handle).
        var eval_code: []const u8 = code;
        var stripped_owned: ?[]u8 = null;
        defer if (stripped_owned) |s| allocator.free(s);
        if (home_rt.transpileTypeScriptForEval(allocator, code, .ts)) |stripped| {
            stripped_owned = stripped;
            eval_code = stripped;
        } else |_| {}

        const evaluation = try home_rt.jsc.evaluate.evaluateUtf8Detailed(allocator, ctx, eval_code, "home:eval", 1);
        defer evaluation.deinit(allocator);

        if (evaluation.exception != null) {
            const message = evaluation.exception_message orelse "uncaught exception";
            std.debug.print("{s}error:{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), message });
            std.process.exit(1);
        }

        if (print_result) {
            if (evaluation.value) |value| {
                const text = home_rt.jsc.evaluate.valueToUtf8(allocator, ctx, value) catch return;
                defer allocator.free(text);
                const stdout_file = std.Io.File.stdout();
                try stdout_file.writeStreamingAll(g_io, text);
                try stdout_file.writeStreamingAll(g_io, "\n");
            }
        }

        // Pump timers/async (setTimeout etc.) until the loop is empty, like a
        // real runtime continues after the synchronous script returns.
        home_rt.jsc.timers_global.drain(ctx);
        // If the eval'd code called Bun.serve(), stay alive serving requests.
        home_rt.jsc.serve_global.runLoop(allocator, ctx);
        home_rt.jsc.socket_global.runLoop(allocator, ctx);
        finishNaturalProcess(allocator, ctx);
    }
}

fn runShellFile(file_path: []const u8, extra_args: []const [:0]const u8) !void {
    if (comptime !build_options.enable_jsc) return error.JavaScriptCoreDisabled;
    const runtime_allocator = home_rt.default_allocator;

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CwdUnavailable;
    const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
    const abs_path = if (std.fs.path.isAbsolute(file_path))
        try runtime_allocator.dupe(u8, file_path)
    else
        try std.fs.path.join(runtime_allocator, &.{ cwd, file_path });

    const log = try runtime_allocator.create(home_rt.logger.Log);
    log.* = home_rt.logger.Log.init(runtime_allocator);
    const ctx = home_rt.cli.Command.initDefaultContext(runtime_allocator, log);
    ctx.args.absolute_working_dir = home_rt.dupeZ(runtime_allocator, u8, cwd) catch null;

    const positionals = try runtime_allocator.alloc([]const u8, 2);
    positionals[0] = "run";
    positionals[1] = abs_path;
    ctx.positionals = positionals;

    if (extra_args.len > 0) {
        const passthrough = try runtime_allocator.alloc([]const u8, extra_args.len);
        for (extra_args, passthrough) |src, *dst| dst.* = src;
        ctx.passthrough = passthrough;
    }

    var bundle = try home_rt.Transpiler.init(
        runtime_allocator,
        log,
        try home_rt.jsc.config.configureTransformOptionsForBunVM(runtime_allocator, ctx.args),
        null,
    );
    try bundle.runEnvLoader(bundle.options.env.disable_default_env_files);

    const mini = home_rt.jsc.MiniEventLoop.initGlobal(bundle.env, cwd);
    mini.top_level_dir = cwd;
    const exit_code = try home_rt.shell.Interpreter.initAndRunFromFile(ctx, mini, abs_path);
    home_rt.Output.flush();
    home_rt.Global.exit(@truncate(exit_code));
}

/// Execute source piped to `home run -` through the same full VM used by
/// inline TypeScript. Bun exposes stdin as a virtual `[stdin]` module resolved
/// from the current working directory, while `process.argv` retains `-` as the
/// script name. Keep the upstream approximately-1-GiB input ceiling so an
/// unbounded pipe cannot exhaust the process allocator.
fn runStdinCommand(allocator: std.mem.Allocator, extra_args: []const [:0]const u8) !void {
    const stdin_file = std.Io.File.stdin();
    var stdin_buffer: [64 * 1024]u8 = undefined;
    var stdin_reader = stdin_file.readerStreaming(g_io, &stdin_buffer);
    const source = stdin_reader.interface.allocRemaining(
        allocator,
        std.Io.Limit.limited(1024 * 1024 * 1024),
    ) catch |err| {
        std.debug.print("{s}error:{s} failed to read stdin: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
        return err;
    };
    defer allocator.free(source);

    var argv: std.ArrayListUnmanaged([:0]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "-");
    try argv.appendSlice(allocator, extra_args);

    try runFileViaVMOpts(allocator, "[stdin]", argv.items, true, source, false, null);
}

fn nativePackageCommandContext(args: []const [:0]const u8, comptime tag: NativeCommandTag) !NativeRuntimeContext {
    const allocator = home_rt.default_allocator;
    home_rt.ast.Expr.Data.Store.create();
    home_rt.ast.Stmt.Data.Store.create();
    home_rt.clap.args.setProcessArgs(args);
    return home_rt.cli.Cli.initContext(allocator, tag);
}

fn buildForcesHomeCompiler(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--kernel") or
            std.mem.eql(u8, arg, "--aot") or
            std.mem.eql(u8, arg, "--pure-native")) return true;
        if (!build_options.enable_jsc and isHomeSourceFile(arg)) return true;
    }
    return false;
}

fn runNativeBuildCommand(args: []const [:0]const u8) !bool {
    if (comptime !build_options.enable_jsc) return error.JavaScriptCoreDisabled;
    const ctx = try nativePackageCommandContext(args, .BuildCommand);
    for (ctx.args.entry_points) |entry_point| {
        if (isHomeSourceFile(entry_point)) return false;
    }
    home_rt.cli.BuildCommand.exec(ctx, null) catch |err| {
        if (ctx.log.hasErrors()) {
            ctx.log.print(home_rt.Output.errorWriter()) catch {};
            home_rt.Output.flush();
        }
        return err;
    };
    return true;
}

fn runNativeInstallCommand(args: []const [:0]const u8, force_add: bool) !void {
    var add = force_add;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--global")) add = true;
    }
    if (add) {
        const ctx = try nativePackageCommandContext(args, .AddCommand);
        try home_rt.cli.AddCommand.exec(ctx);
    } else {
        const ctx = try nativePackageCommandContext(args, .InstallCommand);
        try home_rt.cli.InstallCommand.exec(ctx);
    }
}

fn tryNativeDependencyCommand(args: []const [:0]const u8) !bool {
    if (comptime !build_options.enable_jsc) return false;
    if (!envFlagSet("HOME_NATIVE_VM")) return false;

    // Use the runtime's command classifier so package-manager flags may
    // precede the command. Preserve argv for the command's own flag parser.
    switch (home_rt.cli.Command.which()) {
        .InstallCommand => try runNativeInstallCommand(args, false),
        .AddCommand => try runNativeInstallCommand(args, true),
        .RemoveCommand => {
            const ctx = try nativePackageCommandContext(args, .RemoveCommand);
            try home_rt.cli.RemoveCommand.exec(ctx);
        },
        .UpdateCommand => {
            const ctx = try nativePackageCommandContext(args, .UpdateCommand);
            try home_rt.cli.UpdateCommand.exec(ctx);
        },
        .OutdatedCommand => {
            const ctx = try nativePackageCommandContext(args, .OutdatedCommand);
            try home_rt.cli.OutdatedCommand.exec(ctx);
        },
        .LinkCommand => {
            const ctx = try nativePackageCommandContext(args, .LinkCommand);
            try home_rt.cli.LinkCommand.exec(ctx);
        },
        .UnlinkCommand => {
            const ctx = try nativePackageCommandContext(args, .UnlinkCommand);
            try home_rt.cli.UnlinkCommand.exec(ctx);
        },
        .PatchCommand => {
            const ctx = try nativePackageCommandContext(args, .PatchCommand);
            try home_rt.cli.PatchCommand.exec(ctx);
        },
        .PatchCommitCommand => {
            const ctx = try nativePackageCommandContext(args, .PatchCommitCommand);
            try home_rt.cli.PatchCommitCommand.exec(ctx);
        },
        .AuditCommand => {
            const ctx = try nativePackageCommandContext(args, .AuditCommand);
            try home_rt.cli.AuditCommand.exec(ctx);
        },
        else => return false,
    }
    home_rt.Output.flush();
    return true;
}

fn tryNativePackageRun(args: []const [:0]const u8, target: []const u8, comptime tag: NativeCommandTag) !bool {
    if (comptime !build_options.enable_jsc) return false;
    if (!envFlagSet("HOME_NATIVE_VM")) return false;
    if (target.len > 0 and isHomeSourceFile(target)) return false;
    const allocator = home_rt.default_allocator;
    const ctx = try nativePackageCommandContext(args, tag);
    g_native_runtime_context = ctx;
    if (tag == .AutoCommand and target.len == 0 and ctx.filters.len == 0 and !ctx.workspaces) {
        home_rt.cli.Command.Tag.printHelp(.AutoCommand, false);
        home_rt.Output.flush();
        return true;
    }
    if (std.mem.eql(u8, target, "-")) {
        if (!ctx.debug.loaded_bunfig) {
            try home_rt.cli.Arguments.loadConfigPath(allocator, true, "bunfig.toml", ctx, .RunCommand);
        }
        return false;
    }
    const handled = home_rt.cli.RunCommand.execPackageOrBinary(ctx, target, tag == .AutoCommand) catch |err| switch (err) {
        // These are expected CLI validation failures, not internal faults.
        // Report them without walking the native compiler's debug metadata.
        error.UnsafeNodeShimDirectory, error.UnsafeNodeShimTarget => {
            home_rt.Output.prettyErrorln("<r><red>error<r>: {s}", .{@errorName(err)});
            home_rt.Global.exit(1);
        },
        else => return err,
    };
    if (handled) home_rt.Global.exit(0);
    return false;
}

fn isRunCheckFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--check") or
        std.mem.eql(u8, arg, "--no-check") or
        std.mem.eql(u8, arg, "--sound") or
        std.mem.eql(u8, arg, "--home-sound") or
        std.mem.eql(u8, arg, "--no-sound") or
        std.mem.eql(u8, arg, "--no-home-sound") or
        std.mem.eql(u8, arg, "--no-check-cache") or
        std.mem.eql(u8, arg, "--explain-aot") or
        std.mem.eql(u8, arg, "--no-cache");
}

fn parseRunCheckFlag(arg: []const u8, cli: *tsc_cli.RunCheckCliOverrides) bool {
    if (std.mem.eql(u8, arg, "--check")) {
        cli.check = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-check")) {
        cli.check = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--sound") or std.mem.eql(u8, arg, "--home-sound")) {
        cli.sound = true;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-sound") or std.mem.eql(u8, arg, "--no-home-sound")) {
        cli.sound = false;
        return true;
    }
    if (std.mem.eql(u8, arg, "--no-check-cache") or std.mem.eql(u8, arg, "--no-cache")) {
        cli.no_cache = true;
        return true;
    }
    return false;
}

fn maybeTypeCheckRunEntry(
    _: std.mem.Allocator,
    file_path: []const u8,
    cli: tsc_cli.RunCheckCliOverrides,
    environ: *const std.process.Environ.Map,
) !void {
    tsc_cli.runCheckEntry(&g_environ, environ, file_path, cli);
}

fn runCliCommand(allocator: std.mem.Allocator, args: []const [:0]const u8, environ: *const std.process.Environ.Map) !void {
    if (args.len < 3) {
        if (try tryNativePackageRun(args, "", .RunCommand)) return;
        // No file provided, start REPL
        try repl.start(allocator);
        return;
    }

    // Runtime flags may appear between `run` and the script, e.g.
    // `bun run --bun file.js` or `bun run --require ./pre file.js`. Skip
    // them to find the actual target (a file path or package.json script
    // name — the first non-flag token). The flags stay in the process's
    // real argv, so `process.execArgv` is still populated correctly by the
    // VM; we only need to locate the entrypoint here. Previously the target
    // was hard-coded to `args[2]`, so `run --bun x` treated `--bun` as the
    // module and failed with "Module not found '--bun'".
    var experimental_stream_iter = false;
    var explain_aot = false;
    var check_cli: tsc_cli.RunCheckCliOverrides = .{};
    var ri: usize = 2;
    while (ri < args.len) : (ri += 1) {
        const a = args[ri];
        if (std.mem.eql(u8, a, "--experimental-stream-iter")) {
            experimental_stream_iter = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--explain-aot")) {
            explain_aot = true;
            continue;
        }
        if (parseRunCheckFlag(a, &check_cli)) continue;
        // A lone `-` is Bun's stdin entrypoint, not a runtime flag.
        if (std.mem.eql(u8, a, "-")) break;
        // Any other leading `--flag`/`-x` is a runtime flag (e.g. --bun,
        // --smol, --env-file=...); skip it. The first non-flag token is the
        // entrypoint.
        if (std.mem.eql(u8, a, "--")) {
            ri += 1;
            break;
        }
        if (runtimeFlagConsumesNext(a)) {
            if (ri + 1 < args.len) ri += 1;
            continue;
        }
        if (a.len > 0 and a[0] == '-') continue;
        break;
    }

    if (ri >= args.len) {
        if (try tryNativePackageRun(args, "", .RunCommand)) return;
        // Every token after `run` was a flag — no entrypoint. Fall back to
        // the REPL, matching the bare `run` behavior above.
        try repl.start(allocator);
        return;
    }

    try maybeTypeCheckRunEntry(allocator, args[ri], check_cli, environ);
    if (explain_aot) {
        if (Io.Dir.cwd().readFileAlloc(g_io, args[ri], allocator, std.Io.Limit.limited(4 * 1024 * 1024))) |src| {
            defer allocator.free(src);
            ts_aot_cli.explainModule(src, args[ri]);
        } else |_| {}
    }
    if (comptime build_options.enable_jsc) {
        if (experimental_stream_iter) {
            home_rt.jsc.ModuleLoader.HardcodedModule.setStreamIterEnabled(true);
        }
    }
    if (try tryNativePackageRun(args, args[ri], .RunCommand)) return;
    try runCommand(allocator, args[ri], args[ri + 1 ..]);
    return;
}

fn runCommand(allocator: std.mem.Allocator, file_path: []const u8, extra_args: []const [:0]const u8) !void {
    if (std.mem.eql(u8, file_path, "-")) {
        return runStdinCommand(allocator, extra_args);
    }

    if (fileExtIsShellLike(file_path)) {
        return runShellFile(file_path, extra_args);
    }

    // Route JS/TS and HTML entry points through the runtime execution path.
    if (fileExtIsRuntimeLike(file_path) or
        (build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM") and !isHomeSourceFile(file_path)))
    {
        return runJsLikeFile(allocator, file_path, extra_args);
    }

    // Bun-style `home run <script>` for package.json scripts: if the
    // arg doesn't resolve to a local file but looks like a bare name,
    // try the JS runtime path so script lookup happens there.
    Io.Dir.cwd().access(g_io, file_path, .{}) catch |access_err| {
        if (access_err == error.FileNotFound and looksLikePackageScriptName(file_path)) {
            return runJsLikeFile(allocator, file_path, extra_args);
        }
        std.debug.print("{s}Error:{s} Failed to access '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, access_err });
        return access_err;
    };

    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    // Use arena allocator for AST
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    // Parse
    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution based on the file being compiled
    try parser.module_resolver.setSourceRoot(file_path);

    const program = try parser.parse();
    if (parser.errors.items.len > 0) {
        for (parser.errors.items) |perr| {
            std.debug.print("{s}Parse Error:{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), perr.message });
        }
        return error.ParseError;
    }

    // Interpret
    const interpreter = try Interpreter.init(allocator, program);
    defer interpreter.deinit();

    std.debug.print("{s}Running:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });

    interpreter.interpret() catch |err| {
        if (err == error.Return) {
            // Normal return from main, not an error
            std.debug.print("\n{s}Success:{s} Program completed\n", .{ Color.Green.code(), Color.Reset.code() });
            return;
        }
        std.debug.print("\n{s}Error:{s} Runtime error: {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return err;
    };

    std.debug.print("\n{s}Success:{s} Program completed\n", .{ Color.Green.code(), Color.Reset.code() });
}

const BuildCliOptions = build_cli_options.Options;
const BuildCliParseError = build_cli_options.ParseError;

fn parseBuildCliOptions(args: []const [:0]const u8) build_cli_options.ParseResult {
    return build_cli_options.parse(args);
}
fn failBuildCliParse(parse_error: BuildCliParseError) noreturn {
    switch (parse_error.kind) {
        .missing_entrypoint => std.debug.print("error: 'build' requires an entrypoint\n", .{}),
        .missing_value => std.debug.print("error: option '{s}' requires a value\n", .{parse_error.argument.?}),
        .empty_value => std.debug.print("error: option '{s}' cannot be empty\n", .{parse_error.argument.?}),
        .unknown_option => std.debug.print("error: unknown build option '{s}'\n", .{parse_error.argument.?}),
        .duplicate_entrypoint => std.debug.print("error: build accepts one entrypoint; unexpected '{s}'\n", .{parse_error.argument.?}),
        .unsupported_format => std.debug.print(
            "error: unsupported build format '{s}' (expected esm, cjs, or iife)\n",
            .{parse_error.argument.?},
        ),
        .unsupported_kernel_target => std.debug.print(
            "error: --kernel --target '{s}' names no architecture this backend can lower for\n" ++
                "  supported: x86_64-freestanding, aarch64-freestanding\n",
            .{parse_error.argument.?},
        ),
        .unsupported_target => std.debug.print(
            "error: unsupported build target '{s}' (expected browser, bun, node, or a native triple such as x86_64-linux, aarch64-linux, x86_64-macos, aarch64-macos)\n",
            .{parse_error.argument.?},
        ),
        .unsupported_sourcemap => std.debug.print(
            "error: unsupported sourcemap mode '{s}' (expected external, inline, linked, or none)\n",
            .{parse_error.argument.?},
        ),
        .unsupported_emit => std.debug.print(
            "error: unsupported emit mode '{s}' (expected exe, obj, or asm)\n",
            .{parse_error.argument.?},
        ),
        .output_path_conflicts_with_outdir => std.debug.print(
            "error: '--outfile' and '--outdir' cannot be used together\n",
            .{},
        ),
        .bytecode_requires_compile => std.debug.print("error: '--bytecode' requires '--compile'\n", .{}),
        .trim_requires_compile => std.debug.print("error: '--trim' requires '--compile' (or 'home compile')\n", .{}),
        .aot_conflicts_with_no_aot => std.debug.print("error: '--aot' and '--no-aot' cannot be used together\n", .{}),
        .kernel_conflicts_with_aot => std.debug.print("error: '--kernel' cannot be combined with '{s}'\n", .{parse_error.argument.?}),
        .pure_native_conflicts_with_eval => std.debug.print("error: '--pure-native' cannot be combined with '--eval=allow'\n", .{}),
        .unsupported_trim => std.debug.print("error: unsupported trim mode '{s}' (expected auto, aggressive, or off)\n", .{parse_error.argument.?}),
        .unsupported_explain => std.debug.print("error: unsupported explain mode '{s}' (expected text, json, or none)\n", .{parse_error.argument.?}),
        .unsupported_eval => std.debug.print("error: unsupported eval mode '{s}' (expected auto, allow, or disabled)\n", .{parse_error.argument.?}),
        .unsupported_opt_level => std.debug.print("error: unsupported optimization level '{s}' (expected -O0, -O1, -O2, -O3, -Os, or -Oz)\n", .{parse_error.argument.?}),
        .too_many_keep_features => std.debug.print("error: too many '--keep' features specified (max {d})\n", .{build_cli_options.max_keep_features}),
    }
    std.process.exit(1);
}

fn printCompileUsage() void {
    std.debug.print(
        \\Usage:
        \\  home compile <entry.ts|js> [options]
        \\  home build --compile --aot <entry.ts|js> [options]
        \\
        \\Options:
        \\  -o, --outfile <path>          Output executable path
        \\  --target <triple>             Target triple (aarch64-macos, x86_64-linux-gnu, x86_64-windows-msvc, ...)
        \\  --trim[=auto|aggressive|off]  Strip unused runtime/Node/Bun APIs (default: auto)
        \\  --trim-report                 Print stripped subsystems and bytes saved
        \\  --keep <feature>              Keep a specific runtime feature when trimming
        \\  --explain[=text|json]         Print impact-ranked AOT deoptimization report
        \\  --no-eval                     Fail closed if eval / new Function is reachable
        \\  --eval=auto|allow             Auto-strip parser/VM when eval is unused (default: auto)
        \\  --pure-native, --no-runtime   Compile sound-TS subset with zero JS runtime (libc only)
        \\  -O0|-O1|-O2|-O3|-Os|-Oz       SSA optimization level (default: -O2)
        \\  --lto / --no-lto              Enable/disable link-time dead stripping (default: on)
        \\  --windows-gui                 Patch Windows PE output to GUI subsystem
        \\  --macos-app                   Emit signed macOS .app bundle executable
        \\  --dump-ir                     Dump lowered & optimized SSA AOT IR
        \\  --allow-type-errors           Continue lowering despite TypeScript type diagnostics
        \\
    , .{});
}

fn runAotExplainCheck(
    _: std.mem.Allocator,
    file_path: []const u8,
    explain_mode: build_cli_options.ExplainMode,
) !void {
    try ts_aot_cli.explainCheck(&g_environ, file_path, explain_mode == .json);
}

fn runCompileCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            printCompileUsage();
            return;
        }
    }
    const opts = switch (build_cli_options.parseCompile(args)) {
        .ok => |v| v,
        .err => |parse_error| failBuildCliParse(parse_error),
    };

    if (!opts.pure_native and isHomeSourceFile(opts.entrypoint)) {
        try buildCommand(allocator, opts);
        return;
    }

    try ts_aot_cli.compile(&g_environ, opts);
}

fn patchGuiCommand(allocator: std.mem.Allocator, exe_path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(g_io, exe_path, allocator, std.Io.Limit.limited(256 * 1024 * 1024));
    defer allocator.free(bytes);
    if (!ts_aot_cli.patchPeSubsystemGui(bytes)) {
        std.debug.print("error: '{s}' is not a valid Windows PE32/PE32+ executable\n", .{exe_path});
        std.process.exit(1);
    }
    try Io.Dir.cwd().writeFile(g_io, .{ .sub_path = exe_path, .data = bytes });
    std.debug.print("Patched Windows PE GUI subsystem: {s}\n", .{exe_path});
}

fn restoreCachedExecutable(
    allocator: std.mem.Allocator,
    compiler: *IncrementalCompiler,
    file_path: []const u8,
    source: []const u8,
    out_path: []const u8,
) !bool {
    if (!try compiler.canUseCached(file_path, source)) return false;
    const artifact = (try compiler.getCachedObject(file_path)) orelse return false;
    defer allocator.free(artifact);

    try Io.Dir.cwd().writeFile(g_io, .{ .sub_path = out_path, .data = artifact });
    if (comptime native_os != .windows) {
        try Io.Dir.cwd().setFilePermissions(g_io, out_path, std.Io.File.Permissions.fromMode(0o755), .{});
    }
    return true;
}

fn cacheBuiltExecutable(
    allocator: std.mem.Allocator,
    compiler: *IncrementalCompiler,
    file_path: []const u8,
    source: []const u8,
    out_path: []const u8,
) !void {
    const artifact = try Io.Dir.cwd().readFileAlloc(g_io, out_path, allocator, std.Io.Limit.unlimited);
    defer allocator.free(artifact);
    try compiler.storeCompilation(file_path, source, artifact, &.{});
}

fn buildCommand(allocator: std.mem.Allocator, options: BuildCliOptions) !void {
    const file_path = options.entrypoint;
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return error.BuildInputReadFailed;
    };
    defer allocator.free(source);

    if (options.kernel_mode) {
        std.debug.print("{s}Building kernel:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });
    } else {
        std.debug.print("{s}Building:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });
    }

    // Initialize incremental compilation cache (skip for kernel mode or when
    // emitting a fresh verification axiom manifest per RFC 0002 §4.2).
    var inc_compiler: ?IncrementalCompiler = null;

    if (build_options.enable_ir_cache and !options.kernel_mode and !options.emit_axioms) {
        inc_compiler = try IncrementalCompiler.init(allocator, ".home-cache", true, g_io);
        std.debug.print("{s}Incremental compilation:{s} enabled\n", .{ Color.Cyan.code(), Color.Reset.code() });
    }

    defer if (inc_compiler) |*ic| ic.deinit();

    // Use arena allocator for AST
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    // Parse
    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution based on the file being compiled
    try parser.module_resolver.setSourceRoot(file_path);
    // Give the resolver the Io context. Parser.init has to construct it with
    // null — it has no access to g_io — but the kernel backend reads imported
    // modules through this resolver to pick up their type declarations, and
    // without an Io it cannot open a file at all.
    parser.module_resolver.io = g_io;

    const program = try parser.parse();

    // A parse error is fatal here.
    //
    // This used to print a yellow warning and carry on to code generation,
    // which exited 0. A file whose syntax the parser could not read then
    // "compiled": the ratchet that counts compiling files counted it, the
    // build linked whatever partial AST survived, and the only trace was a
    // line of stderr among thousands. The kernel path does no type checking,
    // so there is no richer diagnostic to be had by continuing — there is
    // only a wrong answer arriving with an exit status of zero.
    if (parser.errors.items.len > 0) {
        std.debug.print("{s}Parse Errors:{s} {d} error(s) in {s} — refusing to generate code\n", .{
            Color.Red.code(),
            Color.Reset.code(),
            parser.errors.items.len,
            file_path,
        });
        return error.ParseFailed;
    }

    // Create comptime value store for compile-time evaluation
    var comptime_store = ComptimeValueStore.init(allocator);
    defer comptime_store.deinit();

    // Initialize enhanced diagnostics reporter
    var enhanced_reporter = EnhancedReporter.init(allocator, .{
        .use_color = true,
        .show_suggestions = true,
        .show_context = true,
        .context_lines = 2,
    });
    defer enhanced_reporter.deinit();

    // Register source file for better error reporting
    try enhanced_reporter.registerSource(file_path, source);

    // Type checking is a correctness gate for every Home build, including
    // kernels. It also evaluates comptime expressions into `comptime_store`
    // for native codegen. The opt-out is explicit so ordinary builds cannot
    // silently generate an executable from an invalid program.
    std.debug.print("{s}Type checking...{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });

    var type_checker = TypeChecker.initWithSourcePath(allocator, program, file_path);
    type_checker.comptime_store = &comptime_store;
    type_checker.io = g_io;
    type_checker.kernel_mode = options.kernel_mode;
    defer type_checker.deinit();

    const type_check_passed = type_checker.check() catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        if (type_checker.errors.items.len == 0) return err;
        break :blk false;
    };
    const type_check_outcome = build_cli_options.typeCheckOutcome(options, type_check_passed);
    if (type_check_outcome != .passed) {
        const continuing = type_check_outcome == .continue_by_request;
        const color = if (continuing) Color.Yellow else Color.Red;
        const label = if (continuing) "Type Warnings (continuing by request)" else "Type Errors";
        const diagnostic_label = if (continuing) "Warning" else "Error";
        std.debug.print("{s}{s}:{s}\n", .{ color.code(), label, Color.Reset.code() });
        const max_errors_to_show: usize = 5;
        for (type_checker.errors.items[0..@min(max_errors_to_show, type_checker.errors.items.len)]) |err_info| {
            std.debug.print("  {s}{s}:{s} {s} (line {d}, col {d})\n", .{
                color.code(),
                diagnostic_label,
                Color.Reset.code(),
                err_info.message,
                err_info.loc.line,
                err_info.loc.column,
            });
        }
        if (type_checker.errors.items.len > max_errors_to_show) {
            std.debug.print("  ... and {d} more errors\n", .{type_checker.errors.items.len - max_errors_to_show});
        }
        if (type_check_outcome == .fail) return error.TypeCheckFailed;
    } else {
        std.debug.print("{s}Type check passed ✓{s}\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    var verify_report = try contract_verifier_mod.verifyProgram(allocator, file_path, program, .{});
    defer verify_report.deinit(allocator);

    if (options.emit_axioms) {
        try emitAxiomsManifestWithVerification(allocator, file_path, program, options.axioms_path, &verify_report);
    }

    if (!options.kernel_mode) {

        // Borrow checking pass
        std.debug.print("{s}Borrow checking...{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });

        var borrow_checker = BorrowCheckPass.init(allocator, &enhanced_reporter);
        defer borrow_checker.deinit();
        borrow_checker.setSourceFile(file_path);
        const borrow_check_passed = try borrow_checker.check(program);

        if (borrow_check_passed) {
            std.debug.print("{s}Borrow check passed ✓{s}\n", .{ Color.Green.code(), Color.Reset.code() });
        } else {
            std.debug.print("{s}Borrow check failed!{s}\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }

        // Optimization pass
        std.debug.print("{s}Running optimizations...{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });

        const pm_level: PassManager.OptimizationLevel = switch (options.opt_level) {
            .O0 => .O0,
            .O1 => .O1,
            .O2 => .O2,
            .O3 => .O3,
            .Os, .Oz => .Os,
        };
        var pass_manager = PassManager.init(allocator, pm_level);
        defer pass_manager.deinit();

        try pass_manager.configureForLevel();
        try pass_manager.runOnProgram(program);

        std.debug.print("{s}Optimization complete ✓{s}\n", .{ Color.Green.code(), Color.Reset.code() });
        // Optionally print optimization statistics
        // pass_manager.printStats();
    }

    if (options.kernel_mode) {
        // Kernel mode: generate assembly
        var out_path_owned: ?[]const u8 = null;
        defer if (out_path_owned) |p| allocator.free(p);

        const default_ext: []const u8 = if (options.emit == .obj) ".o" else ".s";
        const out_path = if (options.output_path) |p|
            p
        else if (std.mem.endsWith(u8, file_path, ".home")) blk: {
            out_path_owned = try std.fmt.allocPrint(allocator, "{s}{s}", .{ file_path[0 .. file_path.len - 5], default_ext });
            break :blk out_path_owned.?;
        } else if (options.emit == .obj) "kernel.o" else "kernel.s";

        std.debug.print("{s}Generating kernel assembly...{s}\n", .{ Color.Green.code(), Color.Reset.code() });

        // `--target` selects the architecture to lower for. Without it the
        // host's architecture is used, which keeps every existing invocation
        // behaving as it did. An unrecognised triple is refused rather than
        // silently producing code for the wrong machine.
        const kernel_arch: codegen_mod.KernelArch = if (options.target) |t|
            codegen_mod.KernelArch.parseTriple(t) orelse {
                std.debug.print(
                    "{s}Error:{s} --target '{s}' names no architecture this backend can lower for.\n" ++
                        "  Supported: x86_64-freestanding, aarch64-freestanding\n",
                    .{ Color.Red.code(), Color.Reset.code(), t },
                );
                return error.UnsupportedTarget;
            }
        else
            // A freestanding kernel is always a cross-compile: the host's
            // architecture says nothing about the machine the image will run
            // on. x86-64 is the established default of this path, so every
            // existing invocation keeps producing what it produced before,
            // and reaching another architecture is an explicit `--target`.
            codegen_mod.KernelArch.x86_64;

        var codegen = HomeKernelCodegen.init(
            allocator,
            &parser.symbol_table,
            &parser.module_resolver,
        );
        defer codegen.deinit();
        codegen.arch = kernel_arch;
        // The backend derives each module's symbol prefix from its path, so
        // that two modules exporting the same name do not collide at link
        // time.
        codegen.source_file = file_path;

        const asm_code = try codegen.generate(program);

        if (options.emit == .obj) {
            var rand_bytes: [8]u8 = undefined;
            g_io.random(&rand_bytes);
            const suffix = std.fmt.bytesToHex(rand_bytes, .lower);
            // `zig cc` has no `--`, so a name that starts with `-` is kept apart
            // from the options by its folder.
            const folder = if (std.fs.path.isAbsolute(out_path)) "" else "./";
            const tmp_asm = try std.fmt.allocPrint(allocator, "{s}{s}.{s}.tmp.s", .{ folder, out_path, suffix });
            defer allocator.free(tmp_asm);
            defer Io.Dir.cwd().deleteFile(g_io, tmp_asm) catch {};
            {
                const tmp_file = try Io.Dir.cwd().createFile(g_io, tmp_asm, .{ .exclusive = true });
                defer tmp_file.close(g_io);
                try tmp_file.writeStreamingAll(g_io, asm_code);
            }
            const zig_target = switch (kernel_arch) {
                .x86_64 => "x86_64-freestanding",
                .aarch64 => "aarch64-freestanding",
            };
            const asm_res = try std.process.run(allocator, g_io, .{
                .argv = &.{ "zig", "cc", "-c", "-x", "assembler", "-target", zig_target, "-o", out_path, tmp_asm },
            });
            defer allocator.free(asm_res.stdout);
            defer allocator.free(asm_res.stderr);
            if (asm_res.term != .exited or asm_res.term.exited != 0) {
                std.debug.print("{s}Error:{s} kernel assembler failed for {s}:\n{s}\n", .{
                    Color.Red.code(), Color.Reset.code(), zig_target, asm_res.stderr,
                });
                return error.AssemblerFailed;
            }
            std.debug.print("\n{s}Success:{s} Generated freestanding kernel object: {s} ({s})\n", .{
                Color.Green.code(), Color.Reset.code(), out_path, zig_target,
            });
        } else {
            // Write assembly to file
            try Io.Dir.cwd().writeFile(g_io, .{
                .sub_path = out_path,
                .data = asm_code,
            });

            std.debug.print("\n{s}Success:{s} Generated kernel assembly: {s}\n", .{ Color.Green.code(), Color.Reset.code(), out_path });
            const obj_stem = if (std.mem.endsWith(u8, out_path, ".s") or std.mem.endsWith(u8, out_path, ".S"))
                out_path[0 .. out_path.len - 2]
            else
                out_path;
            std.debug.print("{s}Info:{s} Assemble with: zig cc -c -x assembler -target {s}-freestanding {s} -o {s}.o\n", .{
                Color.Blue.code(), Color.Reset.code(), kernel_arch.triplePrefix(), out_path, obj_stem,
            });
        }
    } else {
        if (options.emit == .@"asm") {
            std.debug.print("{s}Error:{s} '--emit=asm' is only supported in '--kernel' mode\n", .{
                Color.Red.code(),
                Color.Reset.code(),
            });
            return error.UnsupportedEmit;
        }

        // Normal mode: generate executable or relocatable object (--emit=obj)
        var owned_default_out: ?[]u8 = null;
        defer if (owned_default_out) |p| allocator.free(p);
        const out_path: []const u8 = options.output_path orelse blk: {
            const stem: []const u8 = if (std.mem.endsWith(u8, file_path, ".home"))
                file_path[0 .. file_path.len - 5]
            else if (std.mem.endsWith(u8, file_path, ".hm"))
                file_path[0 .. file_path.len - 3]
            else blk2: {
                std.debug.print("{s}Warning:{s} input file '{s}' does not have a .home or .hm extension\n", .{
                    Color.Yellow.code(), Color.Reset.code(), file_path,
                });
                break :blk2 if (options.emit == .obj) @as([]const u8, "a") else @as([]const u8, "a.out");
            };
            if (options.outdir) |outdir| {
                const base = std.fs.path.basename(stem);
                const filename = if (options.emit == .obj)
                    try std.fmt.allocPrint(allocator, "{s}.o", .{base})
                else
                    try allocator.dupe(u8, base);
                defer allocator.free(filename);
                owned_default_out = try std.fs.path.join(allocator, &.{ outdir, filename });
                break :blk owned_default_out.?;
            }
            if (options.emit == .obj) {
                owned_default_out = try std.fmt.allocPrint(allocator, "{s}.o", .{stem});
                break :blk owned_default_out.?;
            }
            break :blk stem;
        };

        if (std.fs.path.dirname(out_path)) |parent_dir| {
            Io.Dir.cwd().createDirPath(g_io, parent_dir) catch |err| {
                std.debug.print("{s}Error:{s} Failed to create output directory '{s}': {}\n", .{
                    Color.Red.code(), Color.Reset.code(), parent_dir, err,
                });
                return error.BuildOutputDirectoryFailed;
            };
        }

        // Resolve explicit cross-compilation target triple (issue #795),
        // falling back to the compiler's host target when `--target` is omitted.
        const native_target: codegen_mod.NativeTarget = if (options.target) |t|
            codegen_mod.NativeTarget.parse(t) orelse {
                std.debug.print("{s}Error:{s} --target '{s}' is not a supported native target triple\n  supported: x86_64-linux, aarch64-linux, x86_64-macos, aarch64-macos\n", .{
                    Color.Red.code(), Color.Reset.code(), t,
                });
                return error.UnsupportedTarget;
            }
        else
            codegen_mod.NativeTarget.host();

        if (options.emit == .exe and options.target == null) {
            if (inc_compiler) |*ic| {
                if (try restoreCachedExecutable(allocator, ic, file_path, source, out_path)) {
                    std.debug.print("{s}Cache Hit:{s} Restored byte-identical executable {s}\n", .{
                        Color.Green.code(),
                        Color.Reset.code(),
                        out_path,
                    });
                    return;
                }
                std.debug.print("{s}Cache Miss:{s} Recompiling module\n", .{ Color.Yellow.code(), Color.Reset.code() });
            }
        }

        // Dispatch backend from the resolved target architecture (not host builtin.target).
        if (native_target.arch == .aarch64) {
            std.debug.print("{s}Generating native arm64 ({s}) code...{s}\n", .{ Color.Green.code(), native_target.os.toString(), Color.Reset.code() });

            var codegen = Aarch64NativeCodegen.init(allocator, program);
            defer codegen.deinit();
            codegen.io = g_io;
            codegen.target = native_target;
            codegen.comptime_store = &comptime_store;
            try codegen.setSourceRoot(file_path);

            const write_res = if (options.emit == .obj)
                codegen.writeObject(out_path)
            else
                codegen.writeExecutable(out_path);
            write_res catch |err| {
                if (codegen.io) |cio| {
                    Io.Dir.cwd().deleteFile(cio, out_path) catch {};
                }
                return err;
            };

            if (options.emit == .obj) {
                std.debug.print("\n{s}Success:{s} Built relocatable object {s}\n", .{ Color.Green.code(), Color.Reset.code(), out_path });
                return;
            }

            // Apple Silicon refuses to execute unsigned arm64 Mach-O binaries.
            // Ad-hoc sign only when targeting macOS on a macOS host.
            if (builtin.os.tag == .macos and native_target.os == .macos) {
                adhocCodesign(allocator, out_path) catch |err| {
                    std.debug.print("{s}Warning:{s} codesign failed ({}); binary may not run\n", .{ Color.Yellow.code(), Color.Reset.code(), err });
                };
            }

            if (options.target == null) {
                if (inc_compiler) |*ic| {
                    if (cacheBuiltExecutable(allocator, ic, file_path, source, out_path)) |_| {
                        std.debug.print("{s}Cache updated:{s} Stored compiled executable\n", .{ Color.Cyan.code(), Color.Reset.code() });
                    } else |cache_err| {
                        std.debug.print("{s}Warning:{s} Failed to update incremental cache: {}\n", .{ Color.Yellow.code(), Color.Reset.code(), cache_err });
                    }
                }
            }

            std.debug.print("\n{s}Success:{s} Built native executable {s} ({s}-{s})\n", .{ Color.Green.code(), Color.Reset.code(), out_path, native_target.arch.toString(), native_target.os.toString() });
            std.debug.print("{s}Info:{s} Run with: ./{s}\n", .{ Color.Blue.code(), Color.Reset.code(), out_path });

            // Skip the x64 path below.
            return;
        }

        std.debug.print("{s}Generating native x86-64 ({s}) code...{s}\n", .{ Color.Green.code(), native_target.os.toString(), Color.Reset.code() });

        // Create global type registry for cross-module type resolution
        var type_registry = TypeRegistry.init(allocator);
        defer type_registry.deinit();

        var codegen = NativeCodegen.init(allocator, program, &comptime_store, &type_registry);
        defer codegen.deinit();
        codegen.target = native_target;
        codegen.verified_checks = &verify_report.checks;

        // Propagate I/O so the back end's MachOWriter / ElfWriter can open
        // the output file. Without this they default to no-io and return
        // FileSystemAccessDenied.
        codegen.io = g_io;

        // The root module intentionally keeps bare symbols. Imported modules
        // temporarily install their canonical prefix while they are emitted,
        // preventing same-named functions and methods from colliding.
        codegen.module_prefix = null;

        // Set source root for import resolution
        try codegen.setSourceRoot(file_path);

        const x64_write_res = if (options.emit == .obj)
            codegen.writeObject(out_path)
        else
            codegen.writeExecutable(out_path);
        x64_write_res catch |err| {
            // Remove partial binary so a failed build doesn't leave a
            // corrupt executable on disk that could be accidentally run.
            if (codegen.io) |cio| {
                Io.Dir.cwd().deleteFile(cio, out_path) catch {};
            }
            return err;
        };

        if (options.emit == .obj) {
            std.debug.print("\n{s}Success:{s} Built relocatable object {s}\n", .{ Color.Green.code(), Color.Reset.code(), out_path });
            return;
        }

        std.debug.print("\n{s}Success:{s} Built native executable {s}\n", .{ Color.Green.code(), Color.Reset.code(), out_path });
        std.debug.print("{s}Info:{s} Run with: ./{s}\n", .{ Color.Blue.code(), Color.Reset.code(), out_path });

        // Register module with incremental compiler for future builds (host target only;
        // never overwrite the host cache with a cross-compiled executable).
        if (options.target == null) {
            if (inc_compiler) |*ic| {
                if (cacheBuiltExecutable(allocator, ic, file_path, source, out_path)) |_| {
                    std.debug.print("{s}Cache updated:{s} Stored compiled executable\n", .{ Color.Cyan.code(), Color.Reset.code() });
                } else |cache_err| {
                    std.debug.print("{s}Warning:{s} Failed to update incremental cache: {}\n", .{ Color.Yellow.code(), Color.Reset.code(), cache_err });
                }
            }
        }
    }
}

fn profileCommand(allocator: std.mem.Allocator, file_path: []const u8) !void {
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), file_path, err });
        return err;
    };
    defer allocator.free(source);

    std.debug.print("{s}Profiling:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });

    // Initialize profiler
    var prof = AllocationProfiler.init(allocator);
    defer prof.deinit();

    // Use arena allocator and track its usage
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    const start_lex = getMonotonicNs();
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();
    const end_lex = getMonotonicNs();
    const lex_time = (end_lex - start_lex) / std.time.ns_per_ms;

    try prof.trackAllocation(tokens.items.len * @sizeOf(Token));

    // Parse
    const start_parse = getMonotonicNs();
    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution based on the file being compiled
    try parser.module_resolver.setSourceRoot(file_path);

    const program = try parser.parse();
    const end_parse = getMonotonicNs();
    const parse_time = (end_parse - start_parse) / std.time.ns_per_ms;

    // Estimate AST size
    const ast_size = program.statements.len * 1000; // Rough estimate
    try prof.trackAllocation(ast_size);

    // Print timing
    std.debug.print("{s}Timing:{s}\n", .{ Color.Green.code(), Color.Reset.code() });
    std.debug.print("  Lexing:  {d}ms\n", .{lex_time});
    std.debug.print("  Parsing: {d}ms\n", .{parse_time});
    std.debug.print("  Total:   {d}ms\n\n", .{lex_time + parse_time});

    // Print memory report
    prof.report();

    // Get and print hotspots
    const hotspots = try prof.getHotspots(allocator);
    defer allocator.free(hotspots);

    std.debug.print("{s}Top Allocation Hotspots:{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
    const hotspot_rule: [60]u8 = @splat('-');
    std.debug.print("{s}\n", .{&hotspot_rule});
    const max_hotspots = @min(10, hotspots.len);
    for (hotspots[0..max_hotspots], 0..) |hotspot, i| {
        std.debug.print("{d}. Size: {d} bytes × {d} allocations = {d} KB total\n", .{
            i + 1,
            hotspot.size,
            hotspot.count,
            hotspot.total_bytes / 1024,
        });
    }
    std.debug.print("\n", .{});
}

fn printTestUsage() void {
    std.debug.print(
        \\{s}Home Test Runner{s}
        \\
        \\{s}Usage:{s}
        \\  home test [options] [path]
        \\  home t [options] [path]         (shorthand)
        \\
        \\{s}Options:{s}
        \\  -v, --verbose           Show detailed test output
        \\  -b, --bail              Stop on first test failure
        \\  --timeout <ms>          Set test timeout in milliseconds (default: 5000)
        \\  -p, --package <name>    Run tests only for a specific package
        \\  --zig                   Run only Zig unit tests
        \\  --home                  Run only Home integration tests
        \\  --bun-corpus-native-subset <name>
        \\                          Run an explicit native Bun-corpus bootstrap subset
        \\  --bun-corpus-ci          Run the pinned selection/setup/service/vendor coordinator
        \\  --bun-corpus-remap       Hold the original crash-remap service until stdin EOF
        \\  --bun-corpus-checkout-vendor <name>  Check out and verify a vendor before primary setup
        \\  --bun-corpus-install-vendor <name> <revision>  Install/build that verified checkout
        \\  --bun-corpus-prepare-vendor <name>  Clone, install, and build a pinned vendor
        \\  --bun-corpus-setup       Run the original root/test installs with durable outcomes
        \\  --bun-corpus-platform    Detect the native host and check expected CI platform
        \\  --bun-corpus-prepared-vendor <name> [path filters...]
        \\                          Execute a pinned vendor after its install/build setup
        \\  -h, --help              Show this help message
        \\
        \\{s}Examples:{s}
        \\  home test                       Run all tests (monorepo-aware)
        \\  home test tests/                Run tests in specific directory
        \\  home test src/math.test.home    Run specific test file
        \\  home test -p lexer              Run tests for lexer package only
        \\  home test --zig                 Run only Zig unit tests
        \\  home test --home -v             Run Home tests with verbose output
        \\  home test --bail                Stop on first failure
        \\
        \\{s}Monorepo Support:{s}
        \\  Automatically discovers tests in:
        \\    - tests/                       Integration tests (*.test.home)
        \\    - packages/*/tests/            Package unit tests
        \\    - src/                         Inline tests
        \\
        \\{s}Test File Patterns:{s}
        \\  *.test.home                     Home integration test files
        \\  *.test.hm                       Home test files (short ext)
        \\  *_test.zig                      Zig unit test files
        \\
        \\{s}Bun Corpus Native Execution:{s}
        \\  home test packages/runtime/test/test
        \\                                  Run the full native corpus gate; fails until 100% native parity
        \\  home test packages/runtime/test/test --bun-corpus-native-subset=minimal-js
        \\                                  Run a small native smoke subset of original tests
        \\
    , .{
        Color.Blue.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
        Color.Green.code(),
        Color.Reset.code(),
    });
}

/// Watch command for hot reloading
fn watchCommand(allocator: std.mem.Allocator, file_path: []const u8) !void {
    std.debug.print("{s}Watching:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), file_path });
    std.debug.print("{s}Press Ctrl+C to stop{s}\n\n", .{ Color.Yellow.code(), Color.Reset.code() });

    // Initial run
    std.debug.print("{s}[Initial Run]{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
    runAndReportError(allocator, file_path);

    // Get initial modification time
    var last_mtime: std.Io.Timestamp = blk: {
        const stat = Io.Dir.cwd().statFile(g_io, file_path, .{}) catch |err| {
            std.debug.print("{s}Error:{s} Cannot watch file: {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
            return err;
        };
        break :blk stat.mtime;
    };

    // Polling loop
    var iteration: u32 = 0;
    while (true) {
        // Sleep for 500ms
        if (comptime native_os == .windows) {
            // 500ms in 100-nanosecond intervals, negative for relative time
            var delay: i64 = -5_000_000;
            _ = std.os.windows.ntdll.NtDelayExecution(.FALSE, &delay);
        } else if (comptime native_os == .linux) {
            const linux = std.os.linux;
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 500_000_000 }, null);
        } else {
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 500_000_000 }, null);
        }

        const stat = Io.Dir.cwd().statFile(g_io, file_path, .{}) catch continue;

        // Compare timestamps
        const mtime_changed = stat.mtime.nanoseconds != last_mtime.nanoseconds;
        if (mtime_changed) {
            last_mtime = stat.mtime;
            iteration += 1;

            std.debug.print("\n{s}[Hot Reload #{d}]{s} File changed, recompiling...\n", .{
                Color.Magenta.code(),
                iteration,
                Color.Reset.code(),
            });

            runAndReportError(allocator, file_path);
        }
    }
}

fn runAndReportError(allocator: std.mem.Allocator, file_path: []const u8) void {
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}Error:{s} Failed to read file: {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };
    defer allocator.free(source);

    // Use arena allocator for AST
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = lexer.tokenize() catch |err| {
        std.debug.print("{s}Lexer Error:{s} {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };

    // Parse
    var parser = Parser.init(arena_allocator, tokens.items) catch |err| {
        std.debug.print("{s}Parser Error:{s} {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };
    parser.source_text = source;
    parser.source_file = file_path;
    parser.module_resolver.setSourceRoot(file_path) catch {};
    const program = parser.parse() catch |err| {
        std.debug.print("{s}Parse Error:{s} {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };
    if (parser.errors.items.len > 0) {
        for (parser.errors.items) |perr| {
            std.debug.print("{s}Parse Error:{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), perr.message });
        }
        return;
    }

    // Interpret
    const interpreter = Interpreter.init(allocator, program) catch |err| {
        std.debug.print("{s}Interpreter init error:{s} {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };
    defer interpreter.deinit();

    interpreter.interpret() catch |err| {
        if (err == error.Return) {
            std.debug.print("{s}OK{s}\n", .{ Color.Green.code(), Color.Reset.code() });
            return;
        }
        std.debug.print("{s}Runtime Error:{s} {}\n", .{ Color.Red.code(), Color.Reset.code(), err });
        return;
    };

    std.debug.print("{s}OK{s}\n", .{ Color.Green.code(), Color.Reset.code() });
}

fn testDiscoverCommand(allocator: std.mem.Allocator, search_path: []const u8) !void {
    std.debug.print("{s}Discovering tests in:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), search_path });

    // Walk the directory and find test files
    var test_files = std.ArrayList([]const u8).empty;
    defer {
        for (test_files.items) |file| {
            allocator.free(file);
        }
        test_files.deinit(allocator);
    }

    try discoverTestFiles(allocator, search_path, &test_files);

    if (test_files.items.len == 0) {
        std.debug.print("{s}No test files found matching patterns:{s} *.test.home, *.test.hm\n", .{
            Color.Yellow.code(),
            Color.Reset.code(),
        });
        return;
    }

    std.debug.print("{s}Found {d} test file(s):{s}\n\n", .{
        Color.Green.code(),
        test_files.items.len,
        Color.Reset.code(),
    });

    for (test_files.items, 0..) |file, i| {
        std.debug.print("  {d}. {s}{s}{s}\n", .{
            i + 1,
            Color.Cyan.code(),
            file,
            Color.Reset.code(),
        });
    }
    std.debug.print("\n", .{});
}

fn discoverTestFiles(allocator: std.mem.Allocator, dir_path: []const u8, test_files: *std.ArrayList([]const u8)) !void {
    var dir = Io.Dir.cwd().openDir(g_io, dir_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("{s}Error:{s} Directory not found: {s}\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                dir_path,
            });
        }
        return err;
    };
    defer dir.close(g_io);

    var iter = dir.iterate();

    while (try iter.next(g_io)) |entry| {
        switch (entry.kind) {
            .file => {
                if (isTestFile(entry.name)) {
                    const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
                    errdefer allocator.free(full_path);
                    try test_files.append(allocator, full_path);
                }
            },
            .directory => {
                // Skip common non-test directories
                if (shouldSkipDirectory(entry.name)) {
                    continue;
                }

                const subdir_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
                defer allocator.free(subdir_path);

                try discoverTestFiles(allocator, subdir_path, test_files);
            },
            else => {},
        }
    }
}

/// Discovers all test locations in a monorepo structure
/// Returns paths to: tests/, packages/*/tests/, and any .test.home files
fn discoverMonorepoTests(allocator: std.mem.Allocator, test_files: *std.ArrayList([]const u8), zig_test_dirs: *std.ArrayList([]const u8)) !void {
    // 1. Check for tests/ directory (Home integration tests)
    if (Io.Dir.cwd().statFile(g_io, "tests", .{})) |stat| {
        if (stat.kind == .directory) {
            discoverTestFiles(allocator, "tests", test_files) catch {};
        }
    } else |_| {}

    // 2. Check for packages/ directory (monorepo packages)
    var packages_dir = Io.Dir.cwd().openDir(g_io, "packages", .{ .iterate = true }) catch {
        return; // No packages directory
    };
    defer packages_dir.close(g_io);

    var pkg_iter = packages_dir.iterate();
    while (try pkg_iter.next(g_io)) |pkg_entry| {
        if (pkg_entry.kind == .directory) {
            // Check for tests/ subdirectory in each package
            const pkg_tests_path = try std.fs.path.join(allocator, &.{ "packages", pkg_entry.name, "tests" });
            defer allocator.free(pkg_tests_path);

            if (Io.Dir.cwd().statFile(g_io, pkg_tests_path, .{})) |stat| {
                if (stat.kind == .directory) {
                    // Check if it has Zig tests or Home tests
                    var tests_dir = Io.Dir.cwd().openDir(g_io, pkg_tests_path, .{ .iterate = true }) catch continue;
                    defer tests_dir.close(g_io);

                    var has_zig_tests = false;
                    var has_home_tests = false;

                    var test_iter = tests_dir.iterate();
                    while (try test_iter.next(g_io)) |test_entry| {
                        if (test_entry.kind == .file) {
                            if (std.mem.endsWith(u8, test_entry.name, "_test.zig") or
                                std.mem.endsWith(u8, test_entry.name, "_tests.zig"))
                            {
                                has_zig_tests = true;
                            }
                            if (isTestFile(test_entry.name)) {
                                has_home_tests = true;
                            }
                        }
                    }

                    if (has_zig_tests) {
                        const path_copy = try allocator.dupe(u8, pkg_tests_path);
                        errdefer allocator.free(path_copy);
                        try zig_test_dirs.append(allocator, path_copy);
                    }

                    if (has_home_tests) {
                        discoverTestFiles(allocator, pkg_tests_path, test_files) catch {};
                    }
                }
            } else |_| {}
        }
    }

    // 3. Also check src/ directory for inline tests
    if (Io.Dir.cwd().statFile(g_io, "src", .{})) |stat| {
        if (stat.kind == .directory) {
            discoverTestFiles(allocator, "src", test_files) catch {};
        }
    } else |_| {}
}

fn isTestFile(filename: []const u8) bool {
    return std.mem.endsWith(u8, filename, ".test.home") or
        std.mem.endsWith(u8, filename, ".test.hm");
}

fn shouldSkipDirectory(dirname: []const u8) bool {
    const skip_dirs = [_][]const u8{
        "node_modules", ".git",  ".zig-cache", "zig-out", ".home",
        "target",       "build", "dist",       ".vscode", ".idea",
        "pending",
    };

    for (skip_dirs) |skip_dir| {
        if (std.mem.eql(u8, dirname, skip_dir)) {
            return true;
        }
    }
    return false;
}

/// Runs tests across the entire monorepo
fn runMonorepoTests(allocator: std.mem.Allocator, options: TestOptions) !void {
    const start_time = getMonotonicNs();

    std.debug.print("\n{s}Home Monorepo Test Suite{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });

    // Discover all tests
    var home_test_files = std.ArrayList([]const u8).empty;
    defer {
        for (home_test_files.items) |file| {
            allocator.free(file);
        }
        home_test_files.deinit(allocator);
    }

    var zig_test_dirs = std.ArrayList([]const u8).empty;
    defer {
        for (zig_test_dirs.items) |dir| {
            allocator.free(dir);
        }
        zig_test_dirs.deinit(allocator);
    }

    try discoverMonorepoTests(allocator, &home_test_files, &zig_test_dirs);

    // Filter by package if specified
    if (options.package) |pkg_name| {
        std.debug.print("{s}Filtering:{s} package '{s}'\n\n", .{
            Color.Cyan.code(),
            Color.Reset.code(),
            pkg_name,
        });

        // Filter home tests in-place (zero allocation, no double-free on OOM)
        var home_write: usize = 0;
        for (home_test_files.items) |file| {
            if (std.mem.indexOf(u8, file, pkg_name) != null) {
                home_test_files.items[home_write] = file;
                home_write += 1;
            } else {
                allocator.free(file);
            }
        }
        home_test_files.items.len = home_write;

        // Filter zig test dirs in-place (zero allocation, no double-free on OOM)
        var zig_write: usize = 0;
        for (zig_test_dirs.items) |dir| {
            if (std.mem.indexOf(u8, dir, pkg_name) != null) {
                zig_test_dirs.items[zig_write] = dir;
                zig_write += 1;
            } else {
                allocator.free(dir);
            }
        }
        zig_test_dirs.items.len = zig_write;
    }

    // Track results
    var total_home_tests: usize = 0;
    var passed_home_files: usize = 0;
    var failed_home_files: usize = 0;
    var zig_packages_passed: usize = 0;
    var zig_packages_failed: usize = 0;

    // Run Home integration tests (unless --zig only)
    if (!options.zig_only and home_test_files.items.len > 0) {
        std.debug.print("{s}Home Integration Tests{s}\n", .{ Color.Magenta.code(), Color.Reset.code() });
        std.debug.print("Found {d} test file(s)\n\n", .{home_test_files.items.len});

        for (home_test_files.items) |file_path| {
            const result = runTestFile(allocator, file_path, options.verbose, options.timeout_ms);
            if (result) |test_count| {
                passed_home_files += 1;
                total_home_tests += test_count;
            } else |_| {
                failed_home_files += 1;
                if (options.bail) {
                    std.debug.print("\n{s}Bailed!{s} Stopping after first failure\n", .{
                        Color.Yellow.code(),
                        Color.Reset.code(),
                    });
                    break;
                }
            }
        }
        std.debug.print("\n", .{});
    }

    // Run Zig unit tests (unless --home only or already bailed on a Home failure)
    if (!options.home_only and zig_test_dirs.items.len > 0 and !(options.bail and failed_home_files > 0)) {
        std.debug.print("{s}Zig Unit Tests{s}\n", .{ Color.Magenta.code(), Color.Reset.code() });
        std.debug.print("Found {d} package(s) with tests\n\n", .{zig_test_dirs.items.len});

        for (zig_test_dirs.items) |test_dir| {
            const result = runZigTests(allocator, test_dir, options.verbose);
            if (result) {
                zig_packages_passed += 1;
            } else |_| {
                zig_packages_failed += 1;
                if (options.bail) {
                    std.debug.print("\n{s}Bailed!{s} Stopping after first failure\n", .{
                        Color.Yellow.code(),
                        Color.Reset.code(),
                    });
                    break;
                }
            }
        }
        std.debug.print("\n", .{});
    }

    // Print summary
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("{s}Test Summary{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    const total_failed = failed_home_files + zig_packages_failed;
    if (total_failed == 0) {
        std.debug.print("{s}✓ All tests passed!{s}\n\n", .{ Color.Green.code(), Color.Reset.code() });
    } else {
        std.debug.print("{s}✗ Some tests failed{s}\n\n", .{ Color.Red.code(), Color.Reset.code() });
    }

    if (!options.zig_only) {
        std.debug.print("  {s}Home Tests:{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("    Files:  {s}{d} passed{s}", .{ Color.Green.code(), passed_home_files, Color.Reset.code() });
        if (failed_home_files > 0) {
            std.debug.print(", {s}{d} failed{s}", .{ Color.Red.code(), failed_home_files, Color.Reset.code() });
        }
        std.debug.print("\n    Tests:  {d} total\n", .{total_home_tests});
    }

    if (!options.home_only and zig_test_dirs.items.len > 0) {
        std.debug.print("  {s}Zig Tests:{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("    Packages:  {s}{d} passed{s}", .{ Color.Green.code(), zig_packages_passed, Color.Reset.code() });
        if (zig_packages_failed > 0) {
            std.debug.print(", {s}{d} failed{s}", .{ Color.Red.code(), zig_packages_failed, Color.Reset.code() });
        }
        std.debug.print("\n", .{});
    }

    // Print elapsed time
    {
        const elapsed_ns = getMonotonicNs() - start_time;
        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
        std.debug.print("\n  Time:   {d:.2}s\n", .{elapsed_s});
    }
    std.debug.print("\n", .{});

    if (total_failed > 0) {
        std.process.exit(1);
    }
}

/// Runs Zig unit tests for a package
fn runZigTests(allocator: std.mem.Allocator, test_dir: []const u8, verbose: bool) !void {
    const pantry_zig_rel = if (comptime native_os == .windows) "pantry/.bin/zig.exe" else "pantry/.bin/zig";
    const pantry_zig = Io.Dir.cwd().realPathFileAlloc(g_io, pantry_zig_rel, allocator) catch |err| {
        std.debug.print("Pantry Zig not found at ./{s}; run `pantry install` first ({})\n", .{
            pantry_zig_rel,
            err,
        });
        return err;
    };
    defer allocator.free(pantry_zig);

    // Extract package name from path (packages/<name>/tests)
    var path_parts = std.mem.splitScalar(u8, test_dir, '/');
    var pkg_name: []const u8 = "unknown";
    while (path_parts.next()) |part| {
        if (std.mem.eql(u8, part, "packages")) {
            if (path_parts.next()) |name| {
                pkg_name = name;
                break;
            }
        }
    }

    // Try to run zig build test for the package
    const build_file_path = try std.fs.path.join(allocator, &.{ "packages", pkg_name, "build.zig" });
    defer allocator.free(build_file_path);

    // Check if package has its own build.zig
    if (Io.Dir.cwd().statFile(g_io, build_file_path, .{})) |_| {
        // Run zig build test from package directory
        const pkg_dir = try std.fs.path.join(allocator, &.{ "packages", pkg_name });
        defer allocator.free(pkg_dir);

        var child = std.process.spawn(g_io, .{
            .argv = &.{ pantry_zig, "build", "test" },
            .cwd = .{ .path = pkg_dir },
            .stdout = if (!verbose) .ignore else .inherit,
            .stderr = if (!verbose) .ignore else .inherit,
        }) catch |err| {
            std.debug.print("{s}FAIL{s} {s} (spawn failed: {})\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                pkg_name,
                err,
            });
            return err;
        };

        const term = child.wait(g_io) catch |err| {
            std.debug.print("{s}FAIL{s} {s} (zig build test failed: {})\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                pkg_name,
                err,
            });
            return err;
        };

        const build_passed = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (build_passed) {
            std.debug.print("{s}PASS{s} {s}\n", .{
                Color.Green.code(),
                Color.Reset.code(),
                pkg_name,
            });
        } else {
            std.debug.print("{s}FAIL{s} {s}\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                pkg_name,
            });
            return error.TestFailed;
        }
    } else |_| {
        // No build.zig, try running zig test directly on test files
        var tests_dir = Io.Dir.cwd().openDir(g_io, test_dir, .{ .iterate = true }) catch {
            std.debug.print("{s}SKIP{s} {s} (no tests directory)\n", .{
                Color.Yellow.code(),
                Color.Reset.code(),
                pkg_name,
            });
            return;
        };
        defer tests_dir.close(g_io);

        var any_failed = false;
        var iter = tests_dir.iterate();
        while (try iter.next(g_io)) |entry| {
            if (entry.kind == .file and
                (std.mem.endsWith(u8, entry.name, "_test.zig") or
                    std.mem.endsWith(u8, entry.name, "_tests.zig")))
            {
                const test_file = try std.fs.path.join(allocator, &.{ test_dir, entry.name });
                defer allocator.free(test_file);

                var child = std.process.spawn(g_io, .{
                    .argv = &.{ pantry_zig, "test", test_file },
                    .stdout = if (!verbose) .ignore else .inherit,
                    .stderr = if (!verbose) .ignore else .inherit,
                }) catch {
                    any_failed = true;
                    continue;
                };

                const term = child.wait(g_io) catch {
                    any_failed = true;
                    continue;
                };

                const test_passed = switch (term) {
                    .exited => |code| code == 0,
                    else => false,
                };
                if (!test_passed) {
                    any_failed = true;
                }
            }
        }

        if (any_failed) {
            std.debug.print("{s}FAIL{s} {s}\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                pkg_name,
            });
            return error.TestFailed;
        } else {
            std.debug.print("{s}PASS{s} {s}\n", .{
                Color.Green.code(),
                Color.Reset.code(),
                pkg_name,
            });
        }
    }
}

fn runTestSuite(allocator: std.mem.Allocator, dir_path: []const u8, options: TestOptions) !void {
    const start_time = getMonotonicNs();

    std.debug.print("\n{s}Home Test Suite{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    std.debug.print("{s}━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });

    // Discover test files
    var test_files = std.ArrayList([]const u8).empty;
    defer {
        for (test_files.items) |file| {
            allocator.free(file);
        }
        test_files.deinit(allocator);
    }

    discoverTestFiles(allocator, dir_path, &test_files) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("{s}Error:{s} Tests directory not found: {s}\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                dir_path,
            });
            std.debug.print("Create a 'tests/' directory with .test.home files to run tests.\n", .{});
            return;
        }
        return err;
    };

    if (test_files.items.len == 0) {
        std.debug.print("{s}No test files found{s} in {s}\n", .{
            Color.Yellow.code(),
            Color.Reset.code(),
            dir_path,
        });
        std.debug.print("Test files should match: *.test.home or *.test.hm\n", .{});
        return;
    }

    std.debug.print("Found {s}{d}{s} test file(s)\n\n", .{
        Color.Cyan.code(),
        test_files.items.len,
        Color.Reset.code(),
    });

    var passed_files: usize = 0;
    var failed_files: usize = 0;
    var total_tests: usize = 0;
    var failed_file_list = std.ArrayList([]const u8).empty;
    defer failed_file_list.deinit(allocator);
    var bailed = false;

    for (test_files.items) |file_path| {
        // Run each test file
        const result = runTestFile(allocator, file_path, options.verbose, options.timeout_ms);
        if (result) |test_count| {
            passed_files += 1;
            total_tests += test_count;
        } else |_| {
            failed_files += 1;
            try failed_file_list.append(allocator, file_path);

            // If bail mode is enabled, stop on first failure
            if (options.bail) {
                std.debug.print("\n{s}Bailed!{s} Stopping after first failure (--bail)\n", .{
                    Color.Yellow.code(),
                    Color.Reset.code(),
                });
                bailed = true;
                break;
            }
        }
    }

    // Print summary
    std.debug.print("\n{s}━━━━━━━━━━━━━━━━{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("{s}Test Summary{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    if (failed_files == 0) {
        std.debug.print("{s}✓ All tests passed!{s}\n", .{ Color.Green.code(), Color.Reset.code() });
    } else {
        std.debug.print("{s}✗ Some tests failed{s}\n", .{ Color.Red.code(), Color.Reset.code() });
    }

    std.debug.print("\n  Files:  {s}{d} passed{s}", .{ Color.Green.code(), passed_files, Color.Reset.code() });
    if (failed_files > 0) {
        std.debug.print(", {s}{d} failed{s}", .{ Color.Red.code(), failed_files, Color.Reset.code() });
    }
    if (bailed) {
        const skipped = test_files.items.len - passed_files - failed_files;
        std.debug.print(", {s}{d} skipped{s}", .{ Color.Yellow.code(), skipped, Color.Reset.code() });
    }
    std.debug.print(" ({d} total)\n", .{test_files.items.len});
    std.debug.print("  Tests:  {d} total\n", .{total_tests});

    // Print elapsed time
    {
        const elapsed_ns = getMonotonicNs() - start_time;
        const elapsed_s = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
        std.debug.print("  Time:   {d:.2}s\n", .{elapsed_s});
    }
    std.debug.print("\n", .{});

    if (failed_file_list.items.len > 0) {
        std.debug.print("{s}Failed files:{s}\n", .{ Color.Red.code(), Color.Reset.code() });
        for (failed_file_list.items) |file| {
            std.debug.print("  - {s}\n", .{file});
        }
        std.debug.print("\n", .{});
        std.process.exit(1);
    }
}

fn runTestFile(allocator: std.mem.Allocator, file_path: []const u8, verbose: bool, timeout_ms: u32) !usize {
    const test_start_ns = getMonotonicNs();
    // Read the file
    const source = Io.Dir.cwd().readFileAlloc(g_io, file_path, allocator, std.Io.Limit.unlimited) catch |err| {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.debug.print("  Error: Failed to read file: {}\n", .{err});
        return err;
    };
    defer allocator.free(source);

    // Use arena allocator for AST
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Tokenize
    var lexer = Lexer.init(arena_allocator, source);
    const tokens = lexer.tokenize() catch |err| {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.debug.print("  Error: Lexer error: {}\n", .{err});
        return err;
    };

    // Parse
    var parser = Parser.init(arena_allocator, tokens.items) catch |err| {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.debug.print("  Error: Parser init error: {}\n", .{err});
        return err;
    };
    parser.source_text = source;
    parser.source_file = file_path;

    // Set source root for module resolution
    try parser.module_resolver.setSourceRoot(file_path);

    const program = parser.parse() catch |err| {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.debug.print("  Error: Parse error: {}\n", .{err});
        return err;
    };

    // Check for parse errors
    if (parser.errors.items.len > 0) {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        for (parser.errors.items) |err_item| {
            std.debug.print("  {s}:{d}:{d}: {s}\n", .{
                file_path,
                err_item.line,
                err_item.column,
                err_item.message,
            });
        }
        return error.ParseError;
    }

    // Count test statements (it blocks)
    var test_count: usize = 0;
    for (program.statements) |stmt| {
        switch (stmt) {
            .ItTestDecl => test_count += 1,
            else => {},
        }
    }

    // Interpret
    const interpreter = Interpreter.init(allocator, program) catch |err| {
        std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
        std.debug.print("  Error: Interpreter init error: {}\n", .{err});
        return err;
    };
    defer interpreter.deinit();

    // Set verbose mode for test output
    interpreter.setVerboseTests(verbose);

    interpreter.interpret() catch |err| {
        if (err != error.Return) {
            std.debug.print("{s}FAIL{s} {s}\n", .{ Color.Red.code(), Color.Reset.code(), file_path });
            return err;
        }
    };

    const elapsed_ms = (getMonotonicNs() -| test_start_ns) / 1_000_000;
    if (timeout_ms > 0 and elapsed_ms > timeout_ms) {
        std.debug.print("{s}FAIL{s} {s}\n  Error: Test timed out after {d}ms (limit: {d}ms)\n", .{
            Color.Red.code(), Color.Reset.code(), file_path, elapsed_ms, timeout_ms,
        });
        return error.TestTimeout;
    }

    std.debug.print("{s}PASS{s} {s} ({d} tests)\n", .{
        Color.Green.code(),
        Color.Reset.code(),
        file_path,
        test_count,
    });

    return test_count;
}

/// Test options struct
const TestOptions = struct {
    verbose: bool = false,
    bail: bool = false,
    timeout_ms: u32 = 5000,
    zig_only: bool = false,
    home_only: bool = false,
    package: ?[]const u8 = null,
};

fn isJsLikeTestProject(args: []const [:0]const u8) bool {
    // Heuristic: presence of `package.json` in the cwd routes `home test`
    // through the JS runtime so existing Bun test suites keep working.
    // Home-native projects without package.json keep the Zig-backed runner.
    if (Io.Dir.cwd().access(g_io, "package.json", .{})) |_| {
        return true;
    } else |_| {}
    // Also route when an explicit JS/TS test file is named, even without a
    // package.json — e.g. a spawned `home test foo.test.js` in a temp dir
    // (Bun's own test fixtures do exactly this). `.js`/`.ts` belong to the
    // bun:test runner, not the Home-language (`.home`/`.hm`) runner, which
    // would otherwise try to parse the JS as Home source (EP0001 errors).
    for (args) |a| {
        if (a.len == 0 or a[0] == '-') continue;
        if (isJsLikeCorpusFile(a)) return true;
    }
    return false;
}

fn argsForceHomeTestRunner(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--home") or std.mem.eql(u8, arg, "--zig")) return true;
    }
    return false;
}

const bun_corpus_marker = "packages/runtime/test/test";
const bun_corpus_marker_child = "packages/runtime/test/test/";
const bun_corpus_marker_embedded_child = "/packages/runtime/test/test/";

const BunCorpusTarget = union(enum) {
    root: []const u8,
    directory: struct {
        corpus_path: []const u8,
        relative_path: []const u8,
    },
    file: struct {
        corpus_path: []const u8,
        relative_path: []const u8,
    },
};

fn bunCorpusTestArgument(allocator: std.mem.Allocator, target: BunCorpusTarget) ![:0]u8 {
    const corpus_path, const relative_path = switch (target) {
        .root => |path| .{ path, null },
        .directory => |directory| .{ directory.corpus_path, directory.relative_path },
        .file => |file| .{ file.corpus_path, file.relative_path },
    };
    const test_root = std.fs.path.basename(corpus_path);
    return if (relative_path) |relative|
        std.fmt.allocPrintSentinel(allocator, "./{s}/{s}", .{ test_root, relative }, 0)
    else
        std.fmt.allocPrintSentinel(allocator, "./{s}", .{test_root}, 0);
}

fn isJsLikeCorpusFile(path: []const u8) bool {
    return home_test.corpus.isJavaScriptFile(path);
}

fn resolveBunCorpusTarget(path: []const u8) ?BunCorpusTarget {
    const without_dot = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
    var end = without_dot.len;
    while (end > 0 and without_dot[end - 1] == '/') end -= 1;
    const normalized = without_dot[0..end];
    if (normalized.len == 0) return null;

    const root_match = std.mem.eql(u8, normalized, bun_corpus_marker) or
        std.mem.endsWith(u8, normalized, "/" ++ bun_corpus_marker);
    if (root_match) return .{ .root = normalized };

    if (std.mem.startsWith(u8, normalized, bun_corpus_marker_child)) {
        const relative = normalized[bun_corpus_marker_child.len..];
        if (relative.len != 0) {
            if (isJsLikeCorpusFile(relative)) {
                return .{ .file = .{
                    .corpus_path = bun_corpus_marker,
                    .relative_path = relative,
                } };
            }
            return .{ .directory = .{
                .corpus_path = bun_corpus_marker,
                .relative_path = relative,
            } };
        }
    }

    if (std.mem.indexOf(u8, normalized, bun_corpus_marker_embedded_child)) |index| {
        const marker_start = index + 1;
        const corpus_end = marker_start + bun_corpus_marker.len;
        const relative = normalized[corpus_end + 1 ..];
        if (relative.len != 0) {
            if (isJsLikeCorpusFile(relative)) {
                return .{ .file = .{
                    .corpus_path = normalized[0..corpus_end],
                    .relative_path = relative,
                } };
            }
            return .{ .directory = .{
                .corpus_path = normalized[0..corpus_end],
                .relative_path = relative,
            } };
        }
    }

    return null;
}

fn isBunCorpusSubsetFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--bun-corpus-native-subset") or
        std.mem.eql(u8, arg, "--bun-corpus-subset");
}

fn isNativeTestNameFilterFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--test-name-pattern") or std.mem.eql(u8, arg, "--grep");
}

const NativeCorpusArgIterator = struct {
    args: []const [:0]const u8,
    index: usize = 0,
    pub fn next(this: *NativeCorpusArgIterator) ?[]const u8 {
        if (this.index == this.args.len) return null;
        defer this.index += 1;
        return this.args[this.index];
    }
};

const NativeCorpusContext = struct {
    explicit: bool = false,
    cwd: ?[]const u8 = null,
};

fn nativeCorpusContext(args: []const [:0]const u8) !NativeCorpusContext {
    if (comptime !build_options.enable_jsc) return .{};
    var iterator = NativeCorpusArgIterator{ .args = args };
    var parser = home_rt.clap.StreamingClap(home_rt.clap.Help, NativeCorpusArgIterator){ .params = &home_rt.cli.Arguments.test_params, .iter = &iterator };
    var context = NativeCorpusContext{};
    while (try parser.next()) |arg| {
        if (arg.param.names.long) |name| {
            if (std.mem.eql(u8, name, "cwd")) {
                context.explicit = true;
                context.cwd = arg.value;
            }
            if (std.mem.eql(u8, name, "config")) context.explicit = true;
        }
    }
    return context;
}

fn nativeCorpusSuiteRequested(args: []const [:0]const u8) !bool {
    if (comptime !build_options.enable_jsc) return false;
    var iterator = NativeCorpusArgIterator{ .args = args };
    var parser = home_rt.clap.StreamingClap(home_rt.clap.Help, NativeCorpusArgIterator){
        .params = &home_rt.cli.Arguments.test_params,
        .iter = &iterator,
    };
    var suite = false;
    var corpus_target = false;
    while (try parser.next()) |arg| {
        if (arg.param.names.long) |name| {
            for ([_][]const u8{ "shard", "bail", "concurrent", "max-concurrency", "randomize", "seed", "coverage", "coverage-reporter", "coverage-dir", "path-ignore-patterns", "isolate", "parallel", "parallel-delay", "changed", "reporter", "reporter-outfile", "dots", "only-failures", "only", "todo", "pass-with-no-tests", "config", "cwd" }) |flag| {
                if (std.mem.eql(u8, name, flag)) suite = true;
            }
        } else if (arg.param.names.short == null) {
            if (arg.value) |value| if (resolveBunCorpusTarget(value) != null) {
                corpus_target = true;
            };
        }
    }
    return suite and corpus_target;
}

fn nativeCorpusUsesMixedRoots(allocator: std.mem.Allocator, args: []const [:0]const u8) !bool {
    const cwd = try Io.Dir.cwd().realPathFileAlloc(g_io, ".", allocator);
    defer allocator.free(cwd);
    var roots = home_test.corpus_suite_plan.RootSet.init(allocator);
    defer roots.deinit();
    var iterator = NativeCorpusArgIterator{ .args = args };
    var parser = home_rt.clap.StreamingClap(home_rt.clap.Help, NativeCorpusArgIterator){ .params = &home_rt.cli.Arguments.test_params, .iter = &iterator };
    while (try parser.next()) |arg| {
        if (arg.param.names.long != null or arg.param.names.short != null) continue;
        const value = arg.value orelse continue;
        const target = resolveBunCorpusTarget(value) orelse continue;
        const path = switch (target) {
            .root => |root| root,
            .directory => |directory| directory.corpus_path,
            .file => |file| file.corpus_path,
        };
        const absolute = try std.fs.path.resolve(allocator, &.{ cwd, path });
        defer allocator.free(absolute);
        _ = try roots.retain(try Io.Dir.cwd().realPathFileAlloc(g_io, absolute, allocator));
    }
    return roots.items().len > 1;
}

fn runBunCorpusNativeSuite(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    if (comptime !build_options.enable_jsc) return error.JscDisabled;
    const context = try nativeCorpusContext(args);
    const caller_cwd = try Io.Dir.cwd().realPathFileAlloc(g_io, ".", allocator);
    defer allocator.free(caller_cwd);
    const requested_base = if (context.cwd) |path| try std.fs.path.resolve(allocator, &.{ caller_cwd, path }) else try allocator.dupe(u8, caller_cwd);
    defer allocator.free(requested_base);
    const source_base = try Io.Dir.cwd().realPathFileAlloc(g_io, requested_base, allocator);
    defer allocator.free(source_base);
    var iterator = NativeCorpusArgIterator{ .args = args };
    var parser = home_rt.clap.StreamingClap(home_rt.clap.Help, NativeCorpusArgIterator){ .params = &home_rt.cli.Arguments.test_params, .iter = &iterator };
    var roots = home_test.corpus_suite_plan.RootSet.init(allocator);
    defer roots.deinit();
    var sources: std.ArrayList([]const u8) = .empty;
    defer {
        for (sources.items) |source| allocator.free(source);
        sources.deinit(allocator);
    }
    while (try parser.next()) |arg| {
        if (arg.param.names.long != null or arg.param.names.short != null) continue;
        const value = arg.value orelse continue;
        const target = resolveBunCorpusTarget(value) orelse return error.MixedNativeCorpusSuiteTargets;
        const corpus_path, const relative = switch (target) {
            .root => |path| .{ path, @as(?[]const u8, null) },
            .file => |file| .{ file.corpus_path, @as(?[]const u8, file.relative_path) },
            .directory => |dir| .{ dir.corpus_path, @as(?[]const u8, dir.relative_path) },
        };
        const resolved_root = try std.fs.path.resolve(allocator, &.{ source_base, corpus_path });
        defer allocator.free(resolved_root);
        const canonical_root = try Io.Dir.cwd().realPathFileAlloc(g_io, resolved_root, allocator);
        const target_root = try roots.retain(canonical_root);
        if (target == .file) {
            try sources.append(allocator, try std.fs.path.join(allocator, &.{ target_root, relative.? }));
        } else {
            const files = if (relative) |dir| try home_test.corpus.collectTrackedDirectoryTestFiles(g_io, allocator, target_root, dir) else try home_test.corpus.collectTrackedTestFiles(g_io, allocator, target_root);
            defer home_test.corpus.freeTestFiles(allocator, files);
            for (files) |file| try sources.append(allocator, try std.fs.path.join(allocator, &.{ target_root, relative orelse "", file }));
        }
    }
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "test");
    // Preserve option spelling/order. Native parsing owns their semantics.
    for (args) |arg| try argv.append(allocator, arg);
    const plan = try roots.plan(caller_cwd, source_base, context.explicit);
    var result = try home_test.corpus_runner.runNativeSuite(g_io, allocator, plan.evidence_root, sources.items, argv.items, plan.context);
    defer result.deinit(allocator);
    if (result.stdout.len > 0) try Io.File.stdout().writeStreamingAll(g_io, result.stdout);
    if (result.stderr.len > 0) try Io.File.stderr().writeStreamingAll(g_io, result.stderr);
    if (result.timed_out or !result.term.success() or !result.output_complete) std.process.exit(1);
}

fn isNativeCorpusTestValueFlag(arg: []const u8) bool {
    return isNativeTestNameFilterFlag(arg) or std.mem.eql(u8, arg, "--retry") or
        std.mem.eql(u8, arg, "--rerun-each") or std.mem.eql(u8, arg, "--timeout");
}

fn collectNativeCorpusTestFlags(allocator: std.mem.Allocator, args: []const [:0]const u8) ![][]const u8 {
    var flags: std.ArrayList([]const u8) = .empty;
    errdefer flags.deinit(allocator);
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--")) break;
        if (isNativeCorpusTestValueFlag(arg)) {
            if (index + 1 == args.len) return error.MissingNativeTestOptionValue;
            try flags.append(allocator, arg);
            index += 1;
            try flags.append(allocator, args[index]);
        } else if (std.mem.startsWith(u8, arg, "--test-name-pattern=") or
            std.mem.startsWith(u8, arg, "--grep=") or
            std.mem.startsWith(u8, arg, "--retry=") or
            std.mem.startsWith(u8, arg, "--rerun-each=") or
            std.mem.startsWith(u8, arg, "--timeout=") or
            (arg.len > 2 and std.mem.startsWith(u8, arg, "-t")))
        {
            try flags.append(allocator, arg);
        }
    }
    return flags.toOwnedSlice(allocator);
}

const BunCorpusArguments = struct {
    args: []const [:0]const u8,
    index: usize = 0,
    options_ended: bool = false,

    fn next(this: *BunCorpusArguments) ?[]const u8 {
        while (this.index < this.args.len) {
            const arg = this.args[this.index];
            this.index += 1;
            if (!this.options_ended and std.mem.eql(u8, arg, "--")) {
                this.options_ended = true;
                continue;
            }
            if (!this.options_ended and (isBunCorpusSubsetFlag(arg) or isNativeCorpusTestValueFlag(arg))) {
                this.index += 1;
                continue;
            }
            if (arg.len == 0 or (!this.options_ended and arg[0] == '-')) continue;
            return arg;
        }
        return null;
    }
};

fn argTargetsBunCorpus(args: []const [:0]const u8) ?BunCorpusTarget {
    var iterator = BunCorpusArguments{ .args = args };
    while (iterator.next()) |arg| {
        if (resolveBunCorpusTarget(arg)) |target| return target;
    }
    return null;
}

fn bunCorpusFileTargetCount(args: []const [:0]const u8) usize {
    var count: usize = 0;
    var iterator = BunCorpusArguments{ .args = args };
    while (iterator.next()) |arg| {
        const target = resolveBunCorpusTarget(arg) orelse continue;
        switch (target) {
            .file => count += 1,
            else => {},
        }
    }
    return count;
}

const BunCorpusSubsetArg = union(enum) {
    none,
    ok: home_test.corpus_runner.Subset,
    missing_value: []const u8,
    unknown_value: []const u8,
};

fn argBunCorpusSubset(args: []const [:0]const u8) BunCorpusSubsetArg {
    for (args, 0..) |arg, i| {
        if (isBunCorpusSubsetFlag(arg)) {
            if (i + 1 >= args.len or args[i + 1].len == 0 or args[i + 1][0] == '-') {
                return .{ .missing_value = arg };
            }
            const value = args[i + 1];
            if (home_test.corpus_runner.parseSubsetFlagValue(value)) |subset| {
                return .{ .ok = subset };
            }
            return .{ .unknown_value = value };
        }
        const prefixes = [_][]const u8{
            "--bun-corpus-native-subset=",
            "--bun-corpus-subset=",
        };
        for (prefixes) |prefix| {
            if (std.mem.startsWith(u8, arg, prefix)) {
                const value = arg[prefix.len..];
                if (value.len == 0) return .{ .missing_value = arg };
                if (home_test.corpus_runner.parseSubsetFlagValue(value)) |subset| {
                    return .{ .ok = subset };
                }
                return .{ .unknown_value = value };
            }
        }
    }
    return .none;
}

fn failBunCorpusSubsetArg(reason: []const u8, value: []const u8) noreturn {
    std.debug.print("\n{s}Bun Corpus Native Subset: INVALID{s}\n", .{ Color.Red.code(), Color.Reset.code() });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("reason: {s}\n", .{reason});
    if (value.len != 0) std.debug.print("value: {s}\n", .{value});
    std.debug.print("supported subsets: minimal-js, bundler-core-itbundled, bundler-transpiler-bootstrap\n\n", .{});
    std.process.exit(1);
}

test "bun corpus target parser skips subset flag values" {
    const args = [_][:0]const u8{ "--bun-corpus-native-subset", "packages/runtime/test/test" };
    try std.testing.expect(argTargetsBunCorpus(&args) == null);
}

test "explicit Home test-runner flags override native VM dispatch" {
    const ordinary = [_][:0]const u8{"packages/runtime/test/test/example.test.js"};
    const home = [_][:0]const u8{ "packages/runtime/test/test/example.test.js", "--home" };
    const zig = [_][:0]const u8{ "--zig", "packages/runtime/test/test/example.test.js" };
    try std.testing.expect(!argsForceHomeTestRunner(&ordinary));
    try std.testing.expect(argsForceHomeTestRunner(&home));
    try std.testing.expect(argsForceHomeTestRunner(&zig));
}

test "Bun resolver fixture dependencies are scoped to the exact upstream test" {
    const relative = [_][:0]const u8{"packages/runtime/test/test/js/bun/resolve/resolve.test.ts"};
    const absolute = [_][:0]const u8{"/tmp/home/packages/runtime/test/test/js/bun/resolve/resolve.test.ts"};
    const unrelated = [_][:0]const u8{"packages/runtime/test/test/js/bun/resolve/resolve-test.js"};
    try std.testing.expect(argsTargetBunResolverTest(&relative));
    try std.testing.expect(argsTargetBunResolverTest(&absolute));
    try std.testing.expect(!argsTargetBunResolverTest(&unrelated));
}

test "bun corpus target parser resolves roots, directories, and descendant files" {
    const relative_root = [_][:0]const u8{"packages/runtime/test/test"};
    switch (argTargetsBunCorpus(&relative_root).?) {
        .root => |path| try std.testing.expectEqualStrings("packages/runtime/test/test", path),
        else => return error.ExpectedBunCorpusRoot,
    }

    const absolute_root = [_][:0]const u8{"/tmp/home/packages/runtime/test/test/"};
    switch (argTargetsBunCorpus(&absolute_root).?) {
        .root => |path| try std.testing.expectEqualStrings("/tmp/home/packages/runtime/test/test", path),
        else => return error.ExpectedBunCorpusRoot,
    }

    const relative_file = [_][:0]const u8{"packages/runtime/test/test/js/node/path/join.test.js"};
    switch (argTargetsBunCorpus(&relative_file).?) {
        .file => |target| {
            try std.testing.expectEqualStrings("packages/runtime/test/test", target.corpus_path);
            try std.testing.expectEqualStrings("js/node/path/join.test.js", target.relative_path);
        },
        else => return error.ExpectedBunCorpusFile,
    }

    const absolute_file = [_][:0]const u8{"/tmp/home/packages/runtime/test/test/bake/fixtures/deinitialization/test.ts"};
    switch (argTargetsBunCorpus(&absolute_file).?) {
        .file => |target| {
            try std.testing.expectEqualStrings("/tmp/home/packages/runtime/test/test", target.corpus_path);
            try std.testing.expectEqualStrings("bake/fixtures/deinitialization/test.ts", target.relative_path);
        },
        else => return error.ExpectedBunCorpusFile,
    }

    const relative_directory = [_][:0]const u8{"packages/runtime/test/test/cli/install/"};
    switch (argTargetsBunCorpus(&relative_directory).?) {
        .directory => |target| {
            try std.testing.expectEqualStrings("packages/runtime/test/test", target.corpus_path);
            try std.testing.expectEqualStrings("cli/install", target.relative_path);
        },
        else => return error.ExpectedBunCorpusDirectory,
    }

    const absolute_directory = [_][:0]const u8{"/tmp/home/packages/runtime/test/test/js/bun/json5"};
    switch (argTargetsBunCorpus(&absolute_directory).?) {
        .directory => |target| {
            try std.testing.expectEqualStrings("/tmp/home/packages/runtime/test/test", target.corpus_path);
            try std.testing.expectEqualStrings("js/bun/json5", target.relative_path);
        },
        else => return error.ExpectedBunCorpusDirectory,
    }

    const non_corpus = [_][:0]const u8{"packages/runtime/test/test-old/foo.test.js"};
    try std.testing.expect(argTargetsBunCorpus(&non_corpus) == null);
}

test "bun corpus CLI accepts every upstream JavaScript extension" {
    inline for (.{ ".js", ".jsx", ".ts", ".tsx", ".mjs", ".mjsx", ".mts", ".mtsx", ".cjs", ".cjsx", ".cts", ".ctsx" }) |ext| {
        const path = "packages/runtime/test/test/extension.test" ++ ext;
        switch (resolveBunCorpusTarget(path).?) {
            .file => |file| try std.testing.expectEqualStrings("extension.test" ++ ext, file.relative_path),
            else => return error.ExpectedBunCorpusFile,
        }
    }
    try std.testing.expect(!isJsLikeCorpusFile("snapshot.test.ts.snap"));
}

test "bun corpus VM arguments preserve explicit path semantics" {
    const allocator = std.testing.allocator;

    const root = try bunCorpusTestArgument(allocator, .{ .root = "packages/runtime/test/test" });
    defer allocator.free(root);
    try std.testing.expectEqualStrings("./test", root);

    const directory = try bunCorpusTestArgument(allocator, .{ .directory = .{
        .corpus_path = "packages/runtime/test/test",
        .relative_path = "js/node/http",
    } });
    defer allocator.free(directory);
    try std.testing.expectEqualStrings("./test/js/node/http", directory);

    const file = try bunCorpusTestArgument(allocator, .{ .file = .{
        .corpus_path = "packages/runtime/test/test",
        .relative_path = "js/node/http/node-http-connect.node.mts",
    } });
    defer allocator.free(file);
    try std.testing.expectEqualStrings("./test/js/node/http/node-http-connect.node.mts", file);
}

test "bun corpus subset parser reports missing and unknown values" {
    const missing = [_][:0]const u8{"--bun-corpus-native-subset"};
    switch (argBunCorpusSubset(&missing)) {
        .missing_value => |flag| try std.testing.expectEqualStrings("--bun-corpus-native-subset", flag),
        else => return error.ExpectedMissingSubsetValue,
    }

    const unknown = [_][:0]const u8{"--bun-corpus-native-subset=all"};
    switch (argBunCorpusSubset(&unknown)) {
        .unknown_value => |value| try std.testing.expectEqualStrings("all", value),
        else => return error.ExpectedUnknownSubsetValue,
    }
}

test "bun corpus subset parser accepts minimal js" {
    const args = [_][:0]const u8{ "packages/runtime/test/test", "--bun-corpus-native-subset=minimal-js" };
    switch (argBunCorpusSubset(&args)) {
        .ok => |subset| try std.testing.expectEqual(home_test.corpus_runner.Subset.minimal_js, subset),
        else => return error.ExpectedSubset,
    }
}

test "bun corpus subset parser accepts bundler core itBundled" {
    const args = [_][:0]const u8{ "packages/runtime/test/test", "--bun-corpus-native-subset=bundler-core-itbundled" };
    switch (argBunCorpusSubset(&args)) {
        .ok => |subset| try std.testing.expectEqual(home_test.corpus_runner.Subset.bundler_core_itbundled, subset),
        else => return error.ExpectedSubset,
    }
}

test "bun corpus subset parser accepts bundler transpiler bootstrap" {
    const args = [_][:0]const u8{ "packages/runtime/test/test", "--bun-corpus-native-subset=bundler-transpiler-bootstrap" };
    switch (argBunCorpusSubset(&args)) {
        .ok => |subset| try std.testing.expectEqual(home_test.corpus_runner.Subset.bundler_transpiler_bootstrap, subset),
        else => return error.ExpectedSubset,
    }
}

fn emitNativeCorpusExecution(execution: home_test.corpus_runner.FileExecution) !void {
    std.debug.print("\n[home-bun-corpus] {s}: mode={s}, status={any}, timed_out={}, timeout_ms={d}, output_complete={}\n", .{
        execution.relative_path,
        @tagName(execution.mode),
        execution.term,
        execution.timed_out,
        execution.timeout_ms,
        execution.output_complete,
    });
    try std.Io.File.stdout().writeStreamingAll(g_io, execution.stdout);
    try std.Io.File.stderr().writeStreamingAll(g_io, execution.stderr);
}

fn printCorpusProcessCounts(passed: usize, failed: usize, skipped: usize, empty: usize) void {
    std.debug.print("process checks passed (no registered tests): {d}\n", .{passed});
    std.debug.print("file processes failed: {d}\n", .{failed});
    std.debug.print("files skipped by upstream: {d}\n", .{skipped});
    std.debug.print("comment-only files: {d}\n", .{empty});
}

fn runBunCorpusNativeSubset(allocator: std.mem.Allocator, corpus_path: []const u8, subset: home_test.corpus_runner.Subset, test_runner_flags: []const []const u8) !void {
    var summary = try home_test.corpus_runner.runSubsetWithOptions(g_io, allocator, corpus_path, subset, .{ .on_file = emitNativeCorpusExecution, .persist_results = true, .test_runner_flags = test_runner_flags });

    if (summary.blocked) {
        std.debug.print("\n{s}Bun Corpus Native Subset: BLOCKED{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("path: {s}\n", .{corpus_path});
        std.debug.print("subset: {s}\n", .{subset.label()});
        std.debug.print("files selected: {d}\n", .{summary.files});
        std.debug.print("runner package: packages/home_test\n", .{});
        std.debug.print("reason: {s}\n\n", .{summary.reason});
        std.debug.print("Build `home` with `./pantry/.bin/zig build -Denable_jsc=true` to execute this native subset.\n", .{});
        std.debug.print("This bootstrap subset is not the full Bun corpus acceptance gate.\n\n", .{});
        std.process.exit(1);
    }

    const tests_observed = summary.passed + summary.failed + summary.unsupported + summary.todo + summary.skipped;
    const no_tests = tests_observed == 0 and summary.allowed_empty_files == 0 and summary.process_checks_passed == 0 and summary.skipped_files == 0;
    const failed = summary.failed != 0 or summary.failed_files != 0 or summary.unsupported != 0 or summary.files == 0 or no_tests;
    std.debug.print("\n{s}Bun Corpus Native Subset: {s}{s}\n", .{
        if (!failed) Color.Green.code() else Color.Red.code(),
        if (!failed) "PASS" else "FAIL",
        Color.Reset.code(),
    });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("path: {s}\n", .{corpus_path});
    std.debug.print("subset: {s}\n", .{subset.label()});
    std.debug.print("files executed: {d}\n", .{summary.files});
    printCorpusProcessCounts(summary.process_checks_passed, summary.failed_files, summary.skipped_files, summary.allowed_empty_files);
    std.debug.print("tests passed: {d}\n", .{summary.passed});
    std.debug.print("tests failed: {d}\n", .{summary.failed});
    std.debug.print("tests skipped: {d}\n", .{summary.skipped});
    std.debug.print("tests todo: {d}\n\n", .{summary.todo});
    if (summary.first_failure_file.len != 0) {
        std.debug.print("first failure: {s}\n", .{summary.first_failure_file});
        std.debug.print("message: {s}\n\n", .{summary.first_failure_message});
    }
    if (no_tests) {
        std.debug.print("reason: no-tests-observed\n\n", .{});
    }

    if (failed) {
        summary.deinit(allocator);
        std.process.exit(1);
    }
    summary.deinit(allocator);
}

fn runBunCorpusNativeGate(allocator: std.mem.Allocator, corpus_path: []const u8, test_runner_flags: []const []const u8) !void {
    const counts = home_test.corpus.countPath(g_io, corpus_path) catch |err| switch (err) {
        error.FileNotFound => home_test.corpus.Counts{},
        else => return err,
    };

    const sha_path = try std.fs.path.join(allocator, &.{ corpus_path, "UPSTREAM_SHA.txt" });
    defer allocator.free(sha_path);
    const sha = Io.Dir.cwd().readFileAlloc(g_io, sha_path, allocator, std.Io.Limit.limited(256)) catch "unknown";
    defer if (!std.mem.eql(u8, sha, "unknown")) allocator.free(sha);

    var summary = try home_test.corpus_runner.runGateWithOptions(g_io, allocator, corpus_path, .{ .on_file = emitNativeCorpusExecution, .persist_results = true, .test_runner_flags = test_runner_flags });
    defer summary.deinit(allocator);

    if (summary.blocked) {
        std.debug.print("\n{s}Bun Corpus Native Gate: BLOCKED{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("path: {s}\n", .{corpus_path});
        std.debug.print("upstream: {s}\n", .{std.mem.trim(u8, sha, " \t\r\n")});
        std.debug.print("corpus files discovered: {d}\n", .{counts.files});
        std.debug.print("test files discovered: {d}\n", .{counts.tests});
        std.debug.print("runner package: packages/home_test\n", .{});
        std.debug.print("reason: {s}\n\n", .{summary.reason});
        std.debug.print("Build `home` with `./pantry/.bin/zig build -Denable_jsc=true` to execute the native Bun corpus gate.\n\n", .{});
        std.process.exit(1);
    }

    const tests_observed = summary.passed + summary.failed + summary.unsupported + summary.todo + summary.skipped;
    const no_tests = tests_observed == 0 and summary.allowed_empty_files == 0 and summary.process_checks_passed == 0 and summary.skipped_files == 0;
    const failed = summary.failed != 0 or summary.failed_files != 0 or summary.unsupported != 0 or summary.files == 0 or no_tests;
    std.debug.print("\n{s}Bun Corpus Native Gate: {s}{s}\n", .{
        if (!failed) Color.Green.code() else Color.Red.code(),
        if (!failed) "PASS" else "FAIL",
        Color.Reset.code(),
    });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("path: {s}\n", .{corpus_path});
    std.debug.print("upstream: {s}\n", .{std.mem.trim(u8, sha, " \t\r\n")});
    std.debug.print("corpus files discovered: {d}\n", .{counts.files});
    std.debug.print("test files discovered: {d}\n", .{counts.tests});
    std.debug.print("runner package: packages/home_test\n", .{});
    std.debug.print("files executed: {d}\n", .{summary.files});
    printCorpusProcessCounts(summary.process_checks_passed, summary.failed_files, summary.skipped_files, summary.allowed_empty_files);
    std.debug.print("tests passed: {d}\n", .{summary.passed});
    std.debug.print("tests failed: {d}\n", .{summary.failed});
    std.debug.print("tests unsupported: {d}\n", .{summary.unsupported});
    std.debug.print("tests skipped: {d}\n", .{summary.skipped});
    std.debug.print("tests todo: {d}\n\n", .{summary.todo});
    if (summary.first_failure_file.len != 0) {
        std.debug.print("first failure: {s}\n", .{summary.first_failure_file});
        std.debug.print("message: {s}\n\n", .{summary.first_failure_message});
    }
    if (no_tests) {
        std.debug.print("reason: no-tests-observed\n\n", .{});
    }

    if (failed) std.process.exit(1);
}

fn runBunCorpusNativeFile(allocator: std.mem.Allocator, corpus_path: []const u8, relative_path: []const u8, test_runner_flags: []const []const u8) !void {
    var summary = try home_test.corpus_runner.runFileWithOptions(g_io, allocator, corpus_path, relative_path, .{ .on_file = emitNativeCorpusExecution, .persist_results = true, .test_runner_flags = test_runner_flags });
    defer summary.deinit(allocator);

    if (summary.blocked) {
        std.debug.print("\n{s}Bun Corpus Native File: BLOCKED{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("path: {s}\n", .{corpus_path});
        std.debug.print("file: {s}\n", .{relative_path});
        std.debug.print("runner package: packages/home_test\n", .{});
        std.debug.print("reason: {s}\n\n", .{summary.reason});
        std.debug.print("Build `home` with `./pantry/.bin/zig build -Denable_jsc=true` to execute native Bun corpus files.\n\n", .{});
        std.process.exit(1);
    }

    const tests_observed = summary.passed + summary.failed + summary.unsupported + summary.todo + summary.skipped;
    const no_tests = tests_observed == 0 and summary.allowed_empty_files == 0 and summary.process_checks_passed == 0 and summary.skipped_files == 0;
    const failed = summary.failed != 0 or summary.failed_files != 0 or summary.unsupported != 0 or summary.files == 0 or no_tests;
    std.debug.print("\n{s}Bun Corpus Native File: {s}{s}\n", .{
        if (!failed) Color.Green.code() else Color.Red.code(),
        if (!failed) "PASS" else "FAIL",
        Color.Reset.code(),
    });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("path: {s}\n", .{corpus_path});
    std.debug.print("file: {s}\n", .{relative_path});
    std.debug.print("runner package: packages/home_test\n", .{});
    std.debug.print("files executed: {d}\n", .{summary.files});
    printCorpusProcessCounts(summary.process_checks_passed, summary.failed_files, summary.skipped_files, summary.allowed_empty_files);
    std.debug.print("tests passed: {d}\n", .{summary.passed});
    std.debug.print("tests failed: {d}\n", .{summary.failed});
    std.debug.print("tests unsupported: {d}\n", .{summary.unsupported});
    std.debug.print("tests skipped: {d}\n", .{summary.skipped});
    std.debug.print("tests todo: {d}\n\n", .{summary.todo});
    std.debug.print("{d} pass\n", .{summary.passed});
    std.debug.print("{d} fail\n", .{summary.failed + summary.unsupported});
    if (summary.skipped != 0) std.debug.print("{d} skip\n", .{summary.skipped});
    if (summary.todo != 0) std.debug.print("{d} todo\n", .{summary.todo});
    std.debug.print("\n", .{});
    if (summary.first_failure_file.len != 0) {
        std.debug.print("first failure: {s}\n", .{summary.first_failure_file});
        std.debug.print("message: {s}\n\n", .{summary.first_failure_message});
    }
    if (no_tests) {
        std.debug.print("reason: no-tests-observed\n\n", .{});
    }

    if (failed) std.process.exit(1);
}

fn runBunCorpusNativeFiles(allocator: std.mem.Allocator, args: []const [:0]const u8, test_runner_flags: []const []const u8) !void {
    var targets: std.ArrayList(home_test.corpus_runner.FileTarget) = .empty;
    defer targets.deinit(allocator);
    var iterator = BunCorpusArguments{ .args = args };
    while (iterator.next()) |arg| {
        const target = resolveBunCorpusTarget(arg) orelse continue;
        switch (target) {
            .file => |file| try targets.append(allocator, .{ .corpus_path = file.corpus_path, .relative_path = file.relative_path }),
            else => {},
        }
    }
    var summary = try home_test.corpus_runner.runFilesWithOptions(g_io, allocator, targets.items, .{ .on_file = emitNativeCorpusExecution, .persist_results = true, .test_runner_flags = test_runner_flags });
    defer summary.deinit(allocator);
    const files = summary.files;
    const passed = summary.passed;
    const failed_tests = summary.failed;
    const unsupported = summary.unsupported;
    const todo = summary.todo;
    const skipped = summary.skipped;
    const allowed_empty = summary.allowed_empty_files;
    const process_checks_passed = summary.process_checks_passed;
    const failed_files = summary.failed_files;
    const skipped_files = summary.skipped_files;
    const blocked = summary.blocked;
    const first_failure_file: ?[]const u8 = if (summary.first_failure_file.len != 0) summary.first_failure_file else null;
    const first_failure_message: ?[]const u8 = if (summary.first_failure_message.len != 0) summary.first_failure_message else null;

    const tests_observed = passed + failed_tests + unsupported + todo + skipped;
    const no_tests = tests_observed == 0 and allowed_empty == 0 and process_checks_passed == 0 and skipped_files == 0;
    const failed = blocked or failed_tests != 0 or failed_files != 0 or unsupported != 0 or files == 0 or no_tests;
    std.debug.print("\n{s}Bun Corpus Native Files: {s}{s}\n", .{
        if (!failed) Color.Green.code() else Color.Red.code(),
        if (!failed) "PASS" else "FAIL",
        Color.Reset.code(),
    });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("runner package: packages/home_test\n", .{});
    std.debug.print("files executed: {d}\n", .{files});
    printCorpusProcessCounts(process_checks_passed, failed_files, skipped_files, allowed_empty);
    std.debug.print("tests passed: {d}\n", .{passed});
    std.debug.print("tests failed: {d}\n", .{failed_tests});
    std.debug.print("tests unsupported: {d}\n", .{unsupported});
    std.debug.print("tests skipped: {d}\n", .{skipped});
    std.debug.print("tests todo: {d}\n\n", .{todo});
    std.debug.print("{d} pass\n", .{passed});
    std.debug.print("{d} fail\n", .{failed_tests + unsupported});
    if (skipped != 0) std.debug.print("{d} skip\n", .{skipped});
    if (todo != 0) std.debug.print("{d} todo\n", .{todo});
    std.debug.print("\n", .{});
    if (first_failure_file) |failure_file| {
        std.debug.print("first failure: {s}\n", .{failure_file});
        std.debug.print("message: {s}\n\n", .{first_failure_message orelse "unknown failure"});
    }
    if (no_tests) std.debug.print("reason: no-tests-observed\n\n", .{});
    if (failed) std.process.exit(1);
}

fn runBunCorpusNativeDirectory(allocator: std.mem.Allocator, corpus_path: []const u8, relative_path: []const u8, test_runner_flags: []const []const u8) !void {
    const directory_path = try std.fs.path.join(allocator, &.{ corpus_path, relative_path });
    defer allocator.free(directory_path);
    const counts = home_test.corpus.countPath(g_io, directory_path) catch |err| switch (err) {
        error.FileNotFound => home_test.corpus.Counts{},
        else => return err,
    };

    var summary = try home_test.corpus_runner.runDirectoryWithOptions(g_io, allocator, corpus_path, relative_path, .{ .on_file = emitNativeCorpusExecution, .persist_results = true, .test_runner_flags = test_runner_flags });
    defer summary.deinit(allocator);

    if (summary.blocked) {
        std.debug.print("\n{s}Bun Corpus Native Directory: BLOCKED{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("path: {s}\n", .{corpus_path});
        std.debug.print("directory: {s}\n", .{relative_path});
        std.debug.print("test files discovered: {d}\n", .{counts.tests});
        std.debug.print("runner package: packages/home_test\n", .{});
        std.debug.print("reason: {s}\n\n", .{summary.reason});
        std.debug.print("Build `home` with `./pantry/.bin/zig build -Denable_jsc=true` to execute native Bun corpus directories.\n\n", .{});
        std.process.exit(1);
    }

    const tests_observed = summary.passed + summary.failed + summary.unsupported + summary.todo + summary.skipped;
    const no_tests = tests_observed == 0 and summary.allowed_empty_files == 0 and summary.process_checks_passed == 0 and summary.skipped_files == 0;
    const failed = summary.failed != 0 or summary.failed_files != 0 or summary.unsupported != 0 or summary.files == 0 or no_tests;
    std.debug.print("\n{s}Bun Corpus Native Directory: {s}{s}\n", .{
        if (!failed) Color.Green.code() else Color.Red.code(),
        if (!failed) "PASS" else "FAIL",
        Color.Reset.code(),
    });
    std.debug.print("{s}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });
    std.debug.print("path: {s}\n", .{corpus_path});
    std.debug.print("directory: {s}\n", .{relative_path});
    std.debug.print("test files discovered: {d}\n", .{counts.tests});
    std.debug.print("runner package: packages/home_test\n", .{});
    std.debug.print("files executed: {d}\n", .{summary.files});
    printCorpusProcessCounts(summary.process_checks_passed, summary.failed_files, summary.skipped_files, summary.allowed_empty_files);
    std.debug.print("tests passed: {d}\n", .{summary.passed});
    std.debug.print("tests failed: {d}\n", .{summary.failed});
    std.debug.print("tests unsupported: {d}\n", .{summary.unsupported});
    std.debug.print("tests skipped: {d}\n", .{summary.skipped});
    std.debug.print("tests todo: {d}\n\n", .{summary.todo});
    if (summary.first_failure_file.len != 0) {
        std.debug.print("first failure: {s}\n", .{summary.first_failure_file});
        std.debug.print("message: {s}\n\n", .{summary.first_failure_message});
    }
    if (no_tests) {
        std.debug.print("reason: no-tests-observed\n\n", .{});
    }

    if (failed) std.process.exit(1);
}

fn runBunCorpusRemap(allocator: std.mem.Allocator) !void {
    const pin_path = try std.fs.path.join(allocator, &.{ home_test.corpus.default_root, "UPSTREAM_SHA.txt" });
    defer allocator.free(pin_path);
    const pin = try Io.Dir.cwd().readFileAlloc(g_io, pin_path, allocator, .limited(128));
    defer allocator.free(pin);
    var remap = try home_test.corpus_remap.Remap.start(allocator, g_io, std.fs.path.dirname(home_test.corpus.default_root).?, std.mem.trim(u8, pin, " \t\r\n"), null);
    defer remap.deinit();
    if (remap.port()) |port| {
        const line = try std.fmt.allocPrint(allocator, "{d}\n", .{port});
        defer allocator.free(line);
        try Io.File.stdout().writeStreamingAll(g_io, line);
        // The parent owns this explicit service through stdin. Continue watching
        // child completion so an unexpected service exit cannot hang the CLI.
        var buffers: Io.File.MultiReader.Buffer(1) = undefined;
        var reader: Io.File.MultiReader = undefined;
        reader.init(allocator, g_io, buffers.toStreams(), &.{Io.File.stdin()});
        defer reader.deinit();
        defer reader.batch.cancel(g_io);
        while (!remap.service.finished_event.isSet()) {
            reader.fill(64, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Timeout => continue,
                else => return err,
            };
            reader.reader(0).tossBuffered();
        }
    }
    if (!try remap.finish()) return error.CorpusRemapFailed;
}

fn prepareBunCorpusVendor(allocator: std.mem.Allocator, name: []const u8, options: home_test.corpus_vendor_prepare.Options) !void {
    const manifest_path = try std.fs.path.join(allocator, &.{ home_test.corpus.default_root, "vendor.json" });
    defer allocator.free(manifest_path);
    const source = try Io.Dir.cwd().readFileAlloc(g_io, manifest_path, allocator, .limited(1024 * 1024));
    defer allocator.free(source);
    const parsed = try std.json.parseFromSlice([]home_test.corpus_vendor.Vendor, allocator, source, .{});
    defer parsed.deinit();
    for (parsed.value) |vendor| {
        if (!std.mem.eql(u8, vendor.package, name)) continue;
        var summary = try home_test.corpus_vendor_prepare.prepareWithOptions(allocator, g_io, std.fs.path.dirname(home_test.corpus.default_root).?, vendor, options);
        defer summary.deinit();
        std.debug.print("Vendor {s}: {d} preparation steps completed, {d} failed; zero corpus case credit\n", .{ name, summary.completed, summary.failed });
        if (!summary.successful()) return error.CorpusVendorPreparationFailed;
        return;
    }
    return error.UnknownCorpusVendor;
}

fn runBunCorpusSetup(allocator: std.mem.Allocator) !void {
    const project_root = std.fs.path.dirname(home_test.corpus.default_root).?;
    var summary = try home_test.corpus_setup.runRootInstalls(allocator, g_io, project_root, .{});
    defer summary.deinit();
    std.debug.print("[home-bun-setup] results: {s}\n{s}: {d} setup steps succeeded, {d} failed; zero corpus case credit\n", .{ summary.journal.directory, if (summary.successful()) "Setup succeeded" else "Setup failed", summary.succeeded, summary.failed });
    if (!summary.successful()) return error.CorpusSetupFailed;
}

fn runBunCorpusCoordinator(allocator: std.mem.Allocator) !void {
    if (!build_options.enable_jsc) return error.NativeRuntimeRequired;
    var environment = try home_test.adapters.jsc_bootstrap.inheritedEnvironmentMap(allocator);
    defer environment.deinit();
    const executable = try home_test.adapters.jsc_bootstrap.preferredHomeExecutablePathAlloc(allocator);
    defer allocator.free(executable);
    const project_root = std.fs.path.dirname(home_test.corpus.default_root).?;
    var plan = try home_test.corpus_coordinator.prepare(allocator, g_io, project_root, executable, &environment, .{
        .expected_platform = home_test.corpus_platform.Expected.fromEnvironment(&environment),
        .include_vendors = home_test.corpus_platform.isCI(&environment),
    });
    defer plan.deinit();
    var summary = try home_test.corpus_coordinator.run(allocator, g_io, &plan, .{ .on_file = emitNativeCorpusExecution });
    defer summary.deinit();
    std.debug.print("\nBun corpus coordinator: {s}\nresults: {s}\nprimary: {d} files, {d} passes, {d} failures\nvendors: {d} files, {d} passes, {d} failures\n", .{
        if (summary.successful()) "PASS" else "FAIL",
        summary.journal.directory,
        summary.primary_files,
        summary.primary_passed,
        summary.primary_failed,
        summary.vendor_files,
        summary.vendor_passed,
        summary.vendor_failed,
    });
    if (!summary.successful()) return error.CorpusCoordinatorFailed;
}

fn printBunCorpusPlatform(allocator: std.mem.Allocator) !void {
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    inline for (.{ "EXPECTED_PLATFORM_OS", "EXPECTED_PLATFORM_ARCH", "EXPECTED_PLATFORM_ABI", "EXPECTED_PLATFORM_DISTRO", "EXPECTED_PLATFORM_RELEASE", "CI", "BUILDKITE", "GITHUB_ACTIONS" }) |key| {
        if (std.c.getenv(key)) |value| try env.put(key, std.mem.span(value));
    }
    var detected = try home_test.corpus_platform.detect(allocator, g_io);
    defer detected.deinit();
    const expected = home_test.corpus_platform.Expected.fromEnvironment(&env);
    const checked = home_test.corpus_platform.check(detected.host, expected);
    const output = try std.json.Stringify.valueAlloc(allocator, .{ .kind = "native-platform-check", .host = detected.host, .is_ci = home_test.corpus_platform.isCI(&env), .expected = expected, .mismatches = checked.items(), .successful = checked.len == 0 }, .{});
    defer allocator.free(output);
    try Io.File.stdout().writeStreamingAll(g_io, output);
    try Io.File.stdout().writeStreamingAll(g_io, "\n");
    if (checked.len != 0) return error.CorpusPlatformMismatch;
}

fn runPreparedBunVendor(allocator: std.mem.Allocator, name: []const u8, filters: []const [:0]const u8) !void {
    if (!build_options.enable_jsc) return error.NativeRuntimeRequired;
    const project_root = std.fs.path.dirname(home_test.corpus.default_root).?;
    const manifest_path = try std.fs.path.join(allocator, &.{ home_test.corpus.default_root, "vendor.json" });
    defer allocator.free(manifest_path);
    const source = try Io.Dir.cwd().readFileAlloc(g_io, manifest_path, allocator, .limited(1024 * 1024));
    defer allocator.free(source);
    const parsed = try std.json.parseFromSlice([]home_test.corpus_vendor.Vendor, allocator, source, .{});
    defer parsed.deinit();
    for (parsed.value) |vendor| {
        if (!std.mem.eql(u8, vendor.package, name)) continue;
        const revision = try home_test.corpus_vendor.preparedRevision(allocator, g_io, project_root, vendor);
        defer allocator.free(revision);
        const selected_filters = try allocator.alloc([]const u8, filters.len);
        defer allocator.free(selected_filters);
        for (filters, selected_filters) |filter, *value| {
            if (std.mem.startsWith(u8, filter, "-")) return error.UnsupportedVendorExecutionOption;
            value.* = filter;
        }
        var summary = try home_test.corpus_runner.runPreparedVendorWithOptions(g_io, allocator, project_root, vendor, .{
            .run = .{ .on_file = emitNativeCorpusExecution, .persist_results = true },
            .filters = selected_filters,
            .checkout_revision = revision,
        });
        defer summary.deinit(allocator);
        std.debug.print("\nPrepared vendor {s} @ {s}: {d} files, {d} passing cases, {d} failing cases, {d} skips, {d} TODOs, {d} failed files\n", .{
            name, revision, summary.files, summary.passed, summary.failed, summary.skipped, summary.todo, summary.failed_files,
        });
        if (summary.first_failure_file.len > 0) std.debug.print("first failure: {s}\n{s}\n", .{ summary.first_failure_file, summary.first_failure_message });
        if (summary.blocked or summary.files == 0 or summary.failed_files != 0 or summary.failed != 0 or summary.unsupported != 0) return error.VendorExecutionFailed;
        return;
    }
    return error.UnknownCorpusVendor;
}

fn testCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    for (args) |arg| if (std.mem.eql(u8, arg, "--bun-corpus-ci")) {
        if (args.len != 1) return error.UnexpectedCorpusCoordinatorArguments;
        return runBunCorpusCoordinator(allocator);
    };
    for (args, 0..) |arg, index| {
        if (std.mem.eql(u8, arg, "--bun-corpus-checkout-vendor")) {
            if (index != 0 or args.len != 2) return error.ExpectedVendorCheckoutName;
            return prepareBunCorpusVendor(allocator, args[1], .{ .phase = .checkout });
        }
        if (std.mem.eql(u8, arg, "--bun-corpus-install-vendor")) {
            if (index != 0 or args.len != 3) return error.ExpectedVendorNameAndRevision;
            return prepareBunCorpusVendor(allocator, args[1], .{ .phase = .install_build, .expected_revision = args[2] });
        }
    }
    for (args) |arg| if (std.mem.eql(u8, arg, "--bun-corpus-remap")) {
        if (args.len != 1) return error.UnexpectedRemapArguments;
        return runBunCorpusRemap(allocator);
    };
    for (args, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--bun-corpus-prepare-vendor")) continue;
        if (index != 0 or args.len != 2) return error.ExpectedVendorPreparationName;
        return prepareBunCorpusVendor(allocator, args[1], .{});
    }
    for (args) |arg| if (std.mem.eql(u8, arg, "--bun-corpus-setup")) {
        if (args.len != 1) return error.UnexpectedSetupArguments;
        return runBunCorpusSetup(allocator);
    };
    for (args) |arg| if (std.mem.eql(u8, arg, "--bun-corpus-platform")) {
        if (args.len != 1) return error.UnexpectedPlatformCheckArguments;
        return printBunCorpusPlatform(allocator);
    };
    for (args, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--bun-corpus-prepared-vendor")) continue;
        if (index != 0 or args.len < 2) return error.ExpectedPreparedVendorName;
        return runPreparedBunVendor(allocator, args[1], args[2..]);
    }
    // An explicit native-VM request applies to corpus paths too. This check
    // must precede the corpus adapter: Bun tests often spawn `bun test` with a
    // non-`.test` fixture path, and the child must retain test-runner mode
    // instead of being reclassified as a plain script by filename.
    if (build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM") and !argsForceHomeTestRunner(args)) {
        runTestsViaVM(allocator, args) catch |err| {
            std.debug.print("{s}error:{s} native test run failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
            std.process.exit(1);
        };
        return;
    }
    if (try nativeCorpusSuiteRequested(args)) return runBunCorpusNativeSuite(allocator, args);
    const test_runner_flags = try collectNativeCorpusTestFlags(allocator, args);
    defer allocator.free(test_runner_flags);
    const bun_corpus_subset_arg = argBunCorpusSubset(args);
    switch (bun_corpus_subset_arg) {
        .none => if (bunCorpusFileTargetCount(args) > 1) return runBunCorpusNativeFiles(allocator, args, test_runner_flags),
        else => {},
    }
    if (argTargetsBunCorpus(args)) |target| {
        switch (target) {
            .root => |corpus_path| switch (bun_corpus_subset_arg) {
                .none => return runBunCorpusNativeGate(allocator, corpus_path, test_runner_flags),
                .ok => |subset| return runBunCorpusNativeSubset(allocator, corpus_path, subset, test_runner_flags),
                .missing_value => |flag| failBunCorpusSubsetArg("missing-subset-value", flag),
                .unknown_value => |value| failBunCorpusSubsetArg("unknown-subset", value),
            },
            .directory => |directory| switch (bun_corpus_subset_arg) {
                .none => return runBunCorpusNativeDirectory(allocator, directory.corpus_path, directory.relative_path, test_runner_flags),
                .ok => failBunCorpusSubsetArg("subset-requires-bun-corpus-root", directory.relative_path),
                .missing_value => |flag| failBunCorpusSubsetArg("missing-subset-value", flag),
                .unknown_value => |value| failBunCorpusSubsetArg("unknown-subset", value),
            },
            .file => |file| switch (bun_corpus_subset_arg) {
                .none => return runBunCorpusNativeFile(allocator, file.corpus_path, file.relative_path, test_runner_flags),
                .ok => failBunCorpusSubsetArg("subset-requires-bun-corpus-root", file.relative_path),
                .missing_value => |flag| failBunCorpusSubsetArg("missing-subset-value", flag),
                .unknown_value => |value| failBunCorpusSubsetArg("unknown-subset", value),
            },
        }
    } else switch (bun_corpus_subset_arg) {
        .none => {},
        .ok => |subset| failBunCorpusSubsetArg("subset-requires-bun-corpus-path", subset.label()),
        .missing_value => |flag| failBunCorpusSubsetArg("missing-subset-value", flag),
        .unknown_value => |value| failBunCorpusSubsetArg("unknown-subset", value),
    }

    // Phase 12 routing: an explicit native-VM request or a JS/TS project uses
    // the bun-compatible runtime path. The environment flag must also cover a
    // pathless `home test --isolate` launched inside a temporary fixture that
    // has test files but no package.json. `--home` or `--zig` overrides force
    // the native Home/Zig runner.
    if ((build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM")) or isJsLikeTestProject(args)) {
        if (!argsForceHomeTestRunner(args)) {
            // Native bun:test runner: run through Home's own TestCommand.exec
            // (Jest runner + full VM + module loader: describe/test/expect/
            // lifecycle/snapshots all work). This is the default whenever JSC is
            // linked — it removes the dependency on a system `bun` and is the
            // native-first direction. `HOME_NATIVE_VM` is still honored for
            // back-compat but no longer required. Falls back to bun delegation
            // only when JSC is unavailable (non-enable_jsc builds).
            if (build_options.enable_jsc) {
                runTestsViaVM(allocator, args) catch |err| {
                    std.debug.print("{s}error:{s} native test run failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
                    std.process.exit(1);
                };
                return;
            }
            return execBunCommand(allocator, "test", args);
        }
    }

    // Parse arguments
    var options = TestOptions{};
    var path_arg: ?[]const u8 = null;
    var i: usize = 0;
    var show_help = false;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len == 0) {
            std.debug.print("{s}Error:{s} Empty test argument\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "-b") or std.mem.eql(u8, arg, "--bail")) {
            options.bail = true;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            if (i + 1 >= args.len) {
                std.debug.print("{s}Error:{s} '--timeout' requires a millisecond value\n", .{ Color.Red.code(), Color.Reset.code() });
                std.process.exit(1);
            }
            i += 1;
            options.timeout_ms = std.fmt.parseInt(u32, args[i], 10) catch {
                std.debug.print("{s}Error:{s} Invalid --timeout value '{s}'\n", .{ Color.Red.code(), Color.Reset.code(), args[i] });
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--zig")) {
            options.zig_only = true;
        } else if (std.mem.eql(u8, arg, "--home")) {
            options.home_only = true;
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--package")) {
            if (i + 1 >= args.len) {
                std.debug.print("{s}Error:{s} '{s}' requires a package name\n", .{ Color.Red.code(), Color.Reset.code(), arg });
                std.process.exit(1);
            }
            i += 1;
            options.package = args[i];
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            show_help = true;
        } else if (arg[0] == '-') {
            std.debug.print("{s}Error:{s} Unknown test option '{s}'\n", .{ Color.Red.code(), Color.Reset.code(), arg });
            std.process.exit(1);
        } else {
            path_arg = arg;
        }
    }

    if (show_help) {
        printTestUsage();
        return;
    }

    // If no args, auto-discover and run tests across the monorepo
    if (path_arg == null) {
        try runMonorepoTests(allocator, options);
        return;
    }

    const file_path = path_arg.?;

    // Check if the path is a directory
    const stat = Io.Dir.cwd().statFile(g_io, file_path, .{}) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("{s}Error:{s} Path not found: {s}\n", .{
                Color.Red.code(),
                Color.Reset.code(),
                file_path,
            });
            std.process.exit(1);
        }
        return err;
    };

    // If it's a directory, run all test files in it
    if (stat.kind == .directory) {
        try runTestSuite(allocator, file_path, options);
        return;
    }

    // For single files, use runTestFile which properly handles it() blocks
    std.debug.print("\n{s}Home Test Suite{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    std.debug.print("{s}━━━━━━━━━━━━━━━━{s}\n\n", .{ Color.Cyan.code(), Color.Reset.code() });

    const result = runTestFile(allocator, file_path, options.verbose, options.timeout_ms);
    if (result) |test_count| {
        std.debug.print("\n{s}━━━━━━━━━━━━━━━━{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("{s}✓ All tests passed!{s} ({d} tests)\n\n", .{ Color.Green.code(), Color.Reset.code(), test_count });
    } else |_| {
        std.debug.print("\n{s}━━━━━━━━━━━━━━━━{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("{s}✗ Tests failed{s}\n\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    }
}

/// Test options struct
pub fn main(init: std.process.Init) !void {
    g_io = init.io;
    g_environ = init.minimal.environ;
    g_environ_map = init.environ_map;
    // WebKit must run on process thread 0 with a CoreFoundation-owned event
    // loop. The parent therefore launches this same executable with the IPC fd
    // in the environment. Honor that private entry before output, allocators,
    // standalone payload detection, or any JSC runtime initialization.
    if (comptime build_options.enable_jsc and native_os == .macos) {
        if (home_rt.env_var.BUN_INTERNAL_WEBVIEW_HOST.get()) |fd_str| {
            const fd = std.fmt.parseInt(u31, fd_str, 10) catch {
                std.debug.panic("Invalid BUN_INTERNAL_WEBVIEW_HOST fd: {s}", .{fd_str});
            };
            const host_main = @extern(
                *const fn (i32) callconv(.c) noreturn,
                .{ .name = "Bun__WebView__hostMain" },
            );
            host_main(fd);
        }
    }
    // Native POSIX signal safety & crash-handler reporting (#429), active even in native zig-js builds.
    if (comptime builtin.os.tag != .windows) {
        var ign_action: std.posix.Sigaction = .{
            .handler = .{ .handler = std.posix.SIG.IGN },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.PIPE, &ign_action, null);
        std.posix.sigaction(std.posix.SIG.XFSZ, &ign_action, null);

        if (std.c.getenv("HOME_DISABLE_CRASH_HANDLER") == null) {
            const crashHandler = struct {
                fn handle(sig: std.posix.SIG) callconv(.c) void {
                    const sig_num: i32 = @intCast(@backingInt(sig));
                    const msg: []const u8 = switch (sig) {
                        .SEGV => "\n============================================================\nHome crashed with signal SIGSEGV (segmentation fault)\n============================================================\n",
                        .BUS => "\n============================================================\nHome crashed with signal SIGBUS (bus error)\n============================================================\n",
                        .ILL => "\n============================================================\nHome crashed with signal SIGILL (illegal instruction)\n============================================================\n",
                        .ABRT => "\n============================================================\nHome crashed with signal SIGABRT (aborted)\n============================================================\n",
                        else => "\n============================================================\nHome crashed with fatal signal\n============================================================\n",
                    };
                    _ = std.c.write(2, msg.ptr, msg.len);
                    std.c._exit(128 + sig_num);
                }
            }.handle;
            var crash_action: std.posix.Sigaction = .{
                .handler = .{ .handler = crashHandler },
                .mask = std.posix.sigemptyset(),
                .flags = std.posix.SA.RESETHAND,
            };
            std.posix.sigaction(std.posix.SIG.SEGV, &crash_action, null);
            std.posix.sigaction(std.posix.SIG.BUS, &crash_action, null);
            std.posix.sigaction(std.posix.SIG.ILL, &crash_action, null);
            std.posix.sigaction(std.posix.SIG.ABRT, &crash_action, null);
        }
    }
    if (comptime build_options.enable_jsc) {
        // The Home CLI does not enter through bun.js.Run, whose shutdown path
        // normally retains the public N-API/libuv/V8 symbols for dlopen().
        // Reference the same complete export list from our real entrypoint so
        // ReleaseFast LTO cannot discard functions used only by native addons.
        home_rt.api.napi.fixDeadCodeElimination();
    }
    home_rt.Output.configure();
    // Capture this (main/JS) thread's stack bounds so bun.StackCheck guards can
    // actually measure remaining stack; without this every isSafeToRecurse()
    // is a no-op and deep-nested input overflows the native stack instead of
    // throwing (mirrors Bun's src/main.zig).
    home_rt.StackCheck.configureThread();
    // Use DebugAllocator only in Debug builds or when `-Dtrack-memory=true`;
    // Release binaries use `smp_allocator` to avoid per-allocation debug bookkeeping overhead.
    const use_debug_alloc = comptime (std.ascii.eqlIgnoreCase(@tagName(builtin.mode), "debug") or build_options.memory_tracking);
    var debug_allocator = if (use_debug_alloc)
        std.heap.DebugAllocator(.{
            .enable_memory_limit = build_options.memory_tracking,
            .verbose_log = build_options.memory_tracking,
        }).init
    else
        {};
    defer {
        if (use_debug_alloc) {
            const leaked = debug_allocator.deinit();
            if (leaked == .leak and build_options.memory_tracking) {
                std.debug.print("\n{s}Warning:{s} Memory leaks detected!\n", .{ Color.Yellow.code(), Color.Reset.code() });
            }
        }
    }
    const allocator = if (use_debug_alloc)
        debug_allocator.allocator()
    else
        std.heap.smp_allocator;

    var args_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer args_arena.deinit();
    const args = try init.minimal.args.toSlice(args_arena.allocator());

    // Populate the runtime's process argv (empty by default). The native VM's
    // node:process reads `bun.argv[0]` (createArgv0) and would panic on an empty
    // slice; the eval/CJS realm paths pass argv explicitly and are unaffected.
    if (home_rt.argv.len == 0 and args.len > 0) home_rt.argv = @constCast(args);

    // `Bun.build({ compile: ... })` embeds its module graph in this executable.
    // Detect that payload before Home's own command dispatcher can interpret
    // the compiled program's arguments or fall through to the compiler REPL.
    // The native VM path owns graph decoding, module loading, and process exit
    // from this point, matching Bun's standalone runtime lifecycle.
    if (comptime build_options.has_tool_runner) {
        if (try tool_runner.tryRunEmbeddedStandalone(allocator, init)) return;
    }

    if (build_options.enable_jsc and !home_rt.feature_flag.BUN_BE_BUN.get()) {
        if (try home_rt.StandaloneModuleGraph.fromExecutable(home_rt.default_allocator)) |graph| {
            try runStandaloneViaVM(graph, args[1..]);
            return;
        }
    }

    // `--experimental-http{2,3}-fetch` enable h2/h3 in fetch() TLS ALPN. Home's
    // command dispatch doesn't thread these runtime flags into the JS realm (the
    // vendored bun.js.zig/Arguments set-sites are dead in this exe), so bridge
    // them here — the earliest point with argv — into the equivalent
    // BUN_FEATURE_FLAG env var the ALPN gate (http.canOfferH2) reads live via
    // getenv. Setting the env var (vs a module global) is robust to the runtime's
    // split http.zig module instances and matches the flag's documented meaning
    // ("Same as BUN_FEATURE_FLAG_EXPERIMENTAL_HTTP2_CLIENT=1").
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--experimental-http2-fetch")) {
            _ = setenv("BUN_FEATURE_FLAG_EXPERIMENTAL_HTTP2_CLIENT", "1", 1);
        } else if (std.mem.eql(u8, arg, "--experimental-http3-fetch")) {
            _ = setenv("BUN_FEATURE_FLAG_EXPERIMENTAL_HTTP3_CLIENT", "1", 1);
        }
    }

    // Check if called as 'homecheck' - automatically run test mode
    const program_name = if (args.len > 0) std.fs.path.basename(args[0]) else "home";
    // Invoked through a `tsc` / `home-tsc` symlink: behave exactly like tsc,
    // so `ln -s "$(command -v home)" tsc` is a drop-in replacement.
    if (isTscProgramName(program_name)) {
        try tsc_cli.run(allocator, init.environ_map, args[1..]);
        return;
    }
    if (comptime build_options.has_tool_runner) {
        if (std.mem.eql(u8, program_name, "bunx") or std.mem.eql(u8, program_name, "bunx.exe") or
            std.mem.eql(u8, program_name, "homex") or std.mem.eql(u8, program_name, "homex.exe"))
        {
            try tool_runner.runUnifiedCli(init);
            return;
        }
        if (std.mem.eql(u8, program_name, "node") or std.mem.eql(u8, program_name, "node.exe")) {
            if (args.len >= 2 and (std.mem.eql(u8, args[1], "-v") or std.mem.eql(u8, args[1], "--version"))) {
                const stdout_file = std.Io.File.stdout();
                stdout_file.writeStreamingAll(g_io, "v" ++ build_options.reported_nodejs_version ++ "\n") catch {};
                return;
            }
            if (args.len >= 2) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
    }
    if (build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM") and
        (home_rt.cli.Command.isBunX(program_name) or std.mem.eql(u8, program_name, "homex") or std.mem.eql(u8, program_name, "homex.exe")))
    {
        // A copied bunx executable also launches itself for installation.
        // Let that internal add invocation reach the native package manager.
        const internal_add = args.len > 1 and std.mem.eql(u8, args[1], "add") and
            home_rt.feature_flag.BUN_INTERNAL_BUNX_INSTALL.get();
        if (!internal_add) {
            const ctx = try nativePackageCommandContext(args, .BunxCommand);
            try home_rt.cli.BunxCommand.exec(ctx, @constCast(args));
            return;
        }
    }
    if (std.mem.eql(u8, program_name, "homecheck")) {
        if (args.len <= 1) {
            printTestUsage();
            return;
        }

        // Handle test subcommands
        const subcmd = args[1];

        if (std.mem.eql(u8, subcmd, "--help") or std.mem.eql(u8, subcmd, "-h")) {
            printTestUsage();
            return;
        }

        if (std.mem.eql(u8, subcmd, "--discover") or std.mem.eql(u8, subcmd, "-d")) {
            const search_path = if (args.len > 2) args[2] else ".";
            try testDiscoverCommand(allocator, search_path);
            return;
        }

        // Otherwise treat as file path
        try testCommand(allocator, args[1..]);
        return;
    }

    // If no arguments provided, start REPL
    if (args.len < 2) {
        try repl.start(allocator);
        return;
    }

    const command = args[1];

    // Internal capability query for the runtime regression harness. A failed
    // JavaScript probe is not evidence that this binary was built without JSC:
    // it may be a real runtime failure, and must not become a passing skip.
    if (std.mem.eql(u8, command, "--home-internal-native-vm-capability")) {
        const stdout_file = std.Io.File.stdout();
        stdout_file.writeStreamingAll(g_io, if (build_options.enable_jsc) "enabled\n" else "disabled\n") catch {};
        return;
    }

    if (std.mem.eql(u8, command, "tsc")) {
        try tsc_cli.run(allocator, init.environ_map, args[2..]);
        return;
    }

    // `bun --version`/`-v` prints the version (e.g. "1.3.14") to stdout and exits;
    // `--revision` prints the version+sha. Tests and tooling spawn
    // `bunExe() --version`, so accept it at the top level (it previously errored
    // "Unknown command").
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        printUsage();
        return;
    }
    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-v")) {
        const stdout_file = std.Io.File.stdout();
        stdout_file.writeStreamingAll(g_io, home_rt.Global.package_json_version ++ "\n") catch {};
        return;
    }
    if (std.mem.eql(u8, command, "--revision")) {
        const stdout_file = std.Io.File.stdout();
        stdout_file.writeStreamingAll(g_io, home_rt.Global.package_json_version_with_revision ++ "\n") catch {};
        return;
    }

    // Unified single-binary JS/TS runtime dispatch (Epic #1070 Phase 7):
    // routes JS/TS `run`, `eval`/`-e`/`-p`, `--conditions`, Node/Bun child flags,
    // JS/TS `test`, legacy `build --compile`, and direct `home <script.js|ts>`
    // execution straight into the embedded `zig-js` runtime (`tool_runner`),
    // completely replacing the retired `home-tool` and `home-app` binaries.
    if (comptime build_options.has_tool_runner) {
        const is_js_ts_file = std.mem.endsWith(u8, command, ".js") or
            std.mem.endsWith(u8, command, ".jsx") or
            std.mem.endsWith(u8, command, ".mjs") or
            std.mem.endsWith(u8, command, ".cjs") or
            std.mem.endsWith(u8, command, ".ts") or
            std.mem.endsWith(u8, command, ".tsx") or
            std.mem.endsWith(u8, command, ".mts") or
            std.mem.endsWith(u8, command, ".cts");
        const is_runtime_flag = std.mem.eql(u8, command, "eval") or
            std.mem.eql(u8, command, "-e") or
            std.mem.eql(u8, command, "--eval") or
            std.mem.eql(u8, command, "-p") or
            std.mem.eql(u8, command, "--print") or
            std.mem.eql(u8, command, "--conditions") or
            std.mem.startsWith(u8, command, "--conditions=") or
            std.mem.eql(u8, command, "--tsconfig-override") or
            std.mem.startsWith(u8, command, "--tsconfig-override=") or
            std.mem.eql(u8, command, "--env-file") or
            std.mem.startsWith(u8, command, "--env-file=") or
            std.mem.eql(u8, command, "--no-env-file") or
            std.mem.eql(u8, command, "--bun") or
            std.mem.eql(u8, command, "-b") or
            std.mem.eql(u8, command, "--silent") or
            std.mem.eql(u8, command, "--if-present") or
            std.mem.eql(u8, command, "--cwd") or
            std.mem.startsWith(u8, command, "--cwd=") or
            std.mem.eql(u8, command, "x") or
            std.mem.eql(u8, command, "exec") or
            std.mem.eql(u8, command, "--smol") or
            std.mem.eql(u8, command, "--no-warnings") or
            std.mem.startsWith(u8, command, "--no-warnings=") or
            std.mem.eql(u8, command, "--expose-gc") or
            std.mem.eql(u8, command, "--expose_gc") or
            std.mem.eql(u8, command, "--expose-internals") or
            std.mem.eql(u8, command, "--no-deprecation") or
            std.mem.eql(u8, command, "--throw-deprecation") or
            std.mem.eql(u8, command, "--pending-deprecation") or
            std.mem.eql(u8, command, "--trace-warnings") or
            std.mem.eql(u8, command, "--trace-deprecation") or
            std.mem.eql(u8, command, "--zero-fill-buffers") or
            std.mem.eql(u8, command, "--enable-source-maps") or
            std.mem.eql(u8, command, "--preserve-symlinks") or
            std.mem.eql(u8, command, "--preserve-symlinks-main") or
            std.mem.eql(u8, command, "--use-system-ca") or
            std.mem.eql(u8, command, "--no-use-system-ca") or
            std.mem.eql(u8, command, "--use-openssl-ca") or
            std.mem.eql(u8, command, "--no-use-openssl-ca") or
            std.mem.eql(u8, command, "--use-bundled-ca") or
            std.mem.eql(u8, command, "--no-use-bundled-ca") or
            std.mem.eql(u8, command, "--use-env-proxy") or
            std.mem.eql(u8, command, "--js-source-phase-imports") or
            std.mem.eql(u8, command, "--enable-sharedarraybuffer-per-context") or
            std.mem.startsWith(u8, command, "--title=") or
            std.mem.eql(u8, command, "--permission") or
            std.mem.eql(u8, command, "--no-addons") or
            std.mem.eql(u8, command, "--disallow-code-generation-from-strings") or
            std.mem.eql(u8, command, "--frozen-intrinsics") or
            std.mem.eql(u8, command, "--abort-on-uncaught-exception") or
            std.mem.eql(u8, command, "--no-global-search-paths") or
            std.mem.eql(u8, command, "--no-node-snapshot") or
            std.mem.eql(u8, command, "--predictable-gc-schedule") or
            std.mem.eql(u8, command, "--debug-arraybuffer-allocations") or
            std.mem.eql(u8, command, "--test") or
            std.mem.eql(u8, command, "--test-only") or
            std.mem.startsWith(u8, command, "--test-name-pattern") or
            std.mem.startsWith(u8, command, "--test-reporter") or
            std.mem.eql(u8, command, "--test-force-exit") or
            std.mem.startsWith(u8, command, "--experimental-") or
            std.mem.startsWith(u8, command, "--no-experimental-") or
            std.mem.startsWith(u8, command, "--harmony-") or
            std.mem.startsWith(u8, command, "--max-old-space-size") or
            std.mem.startsWith(u8, command, "--stack-size") or
            std.mem.startsWith(u8, command, "--max-http-header-size") or
            std.mem.startsWith(u8, command, "--dns-result-order") or
            std.mem.startsWith(u8, command, "--unhandled-rejections") or
            std.mem.startsWith(u8, command, "--tls-min-v1.") or
            std.mem.startsWith(u8, command, "--tls-max-v1.") or
            std.mem.startsWith(u8, command, "--tls-cipher-list") or
            std.mem.startsWith(u8, command, "--tls-keylog") or
            std.mem.startsWith(u8, command, "--allow-") or
            std.mem.startsWith(u8, command, "--disable-proto") or
            std.mem.startsWith(u8, command, "--input-type") or
            std.mem.startsWith(u8, command, "--v8-pool-size") or
            std.mem.eql(u8, command, "--no-network-family-autoselection") or
            std.mem.eql(u8, command, "--network-family-autoselection") or
            std.mem.startsWith(u8, command, "--network-family-autoselection-attempt-timeout") or
            std.mem.eql(u8, command, "--filter") or
            std.mem.eql(u8, command, "-F") or
            std.mem.startsWith(u8, command, "--filter=") or
            std.mem.eql(u8, command, "--workspaces") or
            std.mem.eql(u8, command, "-c") or
            std.mem.eql(u8, command, "--config") or
            std.mem.startsWith(u8, command, "--config=") or
            std.mem.eql(u8, command, "--no-config") or
            std.mem.eql(u8, command, "--preload") or
            std.mem.startsWith(u8, command, "--preload=") or
            std.mem.eql(u8, command, "-r") or
            std.mem.startsWith(u8, command, "-r=") or
            std.mem.eql(u8, command, "--require") or
            std.mem.startsWith(u8, command, "--require=");

        if (is_js_ts_file or is_runtime_flag) {
            try tool_runner.runUnifiedCli(init);
            return;
        }
        if ((std.mem.eql(u8, command, "run") or std.mem.eql(u8, command, "run-profile")) and args.len >= 3) {
            var target_is_home = false;
            var wants_cli_run_path = false;
            for (args[2..]) |a| {
                if (isHomeSourceFile(a)) {
                    target_is_home = true;
                    break;
                }
                if (isRunCheckFlag(a)) {
                    wants_cli_run_path = true;
                }
            }
            if (!target_is_home and !wants_cli_run_path) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
        if (std.mem.eql(u8, command, "test") or std.mem.eql(u8, command, "t")) {
            if (args.len >= 3) {
                if (!isHomeSourceFile(args[2]) and !argsForceHomeTestRunner(args[2..]) and !std.mem.startsWith(u8, args[2], "--bun-corpus") and !std.mem.eql(u8, args[2], "--help") and !std.mem.eql(u8, args[2], "-h")) {
                    try tool_runner.runUnifiedCli(init);
                    return;
                }
            } else if (isJsLikeTestProject(args[2..]) and !argsForceHomeTestRunner(args[2..])) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
        if (std.mem.eql(u8, command, "build")) {
            var wants_compile = false;
            var wants_bytecode = false;
            var has_home = false;
            var has_js_ts = false;
            var wants_aot = false;
            var wants_help = false;
            for (args[2..]) |a| {
                if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) wants_help = true;
                if (std.mem.eql(u8, a, "--compile")) wants_compile = true;
                if (std.mem.eql(u8, a, "--bytecode")) wants_bytecode = true;
                if (std.mem.eql(u8, a, "--aot") or std.mem.eql(u8, a, "--pure-native")) wants_aot = true;
                if (isHomeSourceFile(a)) has_home = true;
                if (std.mem.endsWith(u8, a, ".js") or std.mem.endsWith(u8, a, ".jsx") or
                    std.mem.endsWith(u8, a, ".ts") or std.mem.endsWith(u8, a, ".tsx") or
                    std.mem.endsWith(u8, a, ".mjs") or std.mem.endsWith(u8, a, ".cjs") or
                    std.mem.endsWith(u8, a, ".mts") or std.mem.endsWith(u8, a, ".cts"))
                {
                    has_js_ts = true;
                }
            }
            if ((wants_compile or wants_bytecode or has_js_ts) and !has_home and !wants_aot and !wants_help) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
        if (std.mem.eql(u8, command, "audit")) {
            var has_js_audit_flag = false;
            for (args[2..]) |a| {
                if (std.mem.eql(u8, a, "--prod") or std.mem.eql(u8, a, "--production") or
                    std.mem.eql(u8, a, "--json") or std.mem.startsWith(u8, a, "--audit-level") or
                    std.mem.startsWith(u8, a, "--ignore") or std.mem.startsWith(u8, a, "--registry"))
                {
                    has_js_audit_flag = true;
                    break;
                }
            }
            const has_pkg_json = blk: {
                Io.Dir.cwd().access(g_io, "package.json", .{}) catch break :blk false;
                break :blk true;
            };
            if (has_js_audit_flag or has_pkg_json) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
    }

    // Faithful to `bun --eval <code>` / `bun -e <code>`: a top-level flag (not a
    // subcommand) that evaluates an inline source string. Many bun-corpus tests
    // re-spawn the runtime as `bunExe() --eval "..."`, so this must be accepted
    // at the top level the same way `home eval <code>` is. The result is not
    // auto-printed (matching bun); `--print`/`-p` opts into printing.
    if (std.mem.eql(u8, command, "--eval") or std.mem.eql(u8, command, "-e")) {
        var code: ?[]const u8 = null;
        var print_result = false;
        // Positional args AFTER the code become process.argv[1..], matching
        // `bun -e '<code>' a b` → process.argv = [exe, a, b]. Tests spawn
        // `bunExe() -e '...process.argv[1]...' <path>`, so dropping them left
        // process.argv missing the path (read as undefined).
        var extra: std.ArrayListUnmanaged([:0]const u8) = .empty;
        defer extra.deinit(allocator);
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--print") or std.mem.eql(u8, args[i], "-p")) {
                print_result = true;
            } else if (code == null) {
                code = args[i];
            } else {
                try extra.append(allocator, args[i]);
            }
        }
        if (code == null) {
            std.debug.print("{s}error:{s} '--eval' requires a code argument\n\n", .{ Color.Red.code(), Color.Reset.code() });
            std.debug.print("usage: home --eval <code> [--print|-p]\n", .{});
            std.process.exit(1);
        }
        // Both modes use the complete native VM. Print mode additionally
        // retains and formats the module's real completion value.
        if (build_options.enable_jsc) {
            runInlineEvalModeViaVM(allocator, code.?, extra.items, print_result) catch |err| {
                std.debug.print("{s}error:{s} eval failed: {s}\n", .{ Color.Red.code(), Color.Reset.code(), @errorName(err) });
                std.process.exit(1);
            };
            return;
        }
        var extra8: std.ArrayListUnmanaged([]const u8) = .empty;
        defer extra8.deinit(allocator);
        for (extra.items) |a| try extra8.append(allocator, a);
        try evalCommand(allocator, code.?, print_result, extra8.items);
        return;
    }

    // `bun --print <code>` / `bun -p <code>`: evaluate and auto-print the result.
    if (std.mem.eql(u8, command, "--print") or std.mem.eql(u8, command, "-p")) {
        if (args.len < 3) {
            std.debug.print("{s}error:{s} '--print' requires a code argument\n\n", .{ Color.Red.code(), Color.Reset.code() });
            std.debug.print("usage: home --print <code>\n", .{});
            std.process.exit(1);
        }
        if (build_options.enable_jsc) {
            try runInlineEvalModeViaVM(allocator, args[2], args[3..], true);
        } else {
            var extra8: std.ArrayListUnmanaged([]const u8) = .empty;
            defer extra8.deinit(allocator);
            for (args[3..]) |a| try extra8.append(allocator, a);
            try evalCommand(allocator, args[2], true, extra8.items);
        }
        return;
    }

    if (std.mem.eql(u8, command, "help")) {
        printUsage();
        return;
    }

    if (isNativeReplCommand(command)) {
        if (comptime build_options.enable_jsc) {
            const ctx = try nativePackageCommandContext(args, .RunCommand);
            try home_rt.cli.ReplCommand.exec(ctx);
            return;
        }
        try repl.start(allocator);
        return;
    }

    if (std.mem.eql(u8, command, "init")) {
        const project_name = if (args.len >= 3) args[2] else null;
        try initCommand(allocator, project_name);
        return;
    }

    if (std.mem.eql(u8, command, "parse")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'parse' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try parseCommand(allocator, args[2]);
        return;
    }

    if (std.mem.eql(u8, command, "ast")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'ast' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try astCommand(allocator, args[2]);
        return;
    }

    if (std.mem.eql(u8, command, "check")) {
        const check_opts = switch (build_cli_options.parseCheck(args[2..])) {
            .ok => |opts| opts,
            .err => |parse_err| {
                switch (parse_err.kind) {
                    .missing_path => {
                        std.debug.print("{s}Error:{s} 'check' command requires a path\n\n", .{ Color.Red.code(), Color.Reset.code() });
                        printUsage();
                    },
                    .duplicate_path => std.debug.print("{s}Error:{s} 'check' command accepts a single path, got extra argument '{s}'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .unknown_option => std.debug.print("{s}Error:{s} Unknown option for 'check': '{s}'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .unsupported_explain => std.debug.print("{s}Error:{s} Unsupported --explain value for 'check': '{s}' (expected text or json)\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .explain_requires_aot => std.debug.print("{s}Error:{s} '--explain' in 'check' requires '--aot'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .kernel_conflicts_with_aot => std.debug.print("{s}Error:{s} '--kernel' cannot be combined with '--aot' in 'check'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .empty_axioms_path => std.debug.print("{s}Error:{s} '--emit-axioms=' requires a non-empty output path\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .emit_axioms_conflicts_with_aot => std.debug.print("{s}Error:{s} '--emit-axioms' cannot be combined with '--aot' in 'check'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                }
                std.process.exit(1);
            },
        };

        if (check_opts.aot) {
            try runAotExplainCheck(allocator, check_opts.target, check_opts.explain);
            return;
        }

        try checkPathCommand(
            allocator,
            check_opts.target,
            check_opts.kernel_mode,
            check_opts.emit_axioms,
            check_opts.axioms_path,
        );
        return;
    }

    if (std.mem.eql(u8, command, "verify")) {
        const verify_opts = switch (build_cli_options.parseVerify(args[2..])) {
            .ok => |opts| opts,
            .err => |parse_err| {
                switch (parse_err.kind) {
                    .missing_path => {
                        std.debug.print("{s}Error:{s} 'verify' command requires a path\n\n", .{ Color.Red.code(), Color.Reset.code() });
                        printUsage();
                    },
                    .duplicate_path => std.debug.print("{s}Error:{s} 'verify' command accepts a single path, got extra argument '{s}'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .unknown_option => std.debug.print("{s}Error:{s} Unknown option for 'verify': '{s}'\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .missing_only_value => std.debug.print("{s}Error:{s} '--only' requires a function name prefix\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .empty_only_value => std.debug.print("{s}Error:{s} '--only=' requires a non-empty prefix\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .missing_format_value => std.debug.print("{s}Error:{s} '--format' requires a value (text or json)\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                    .unsupported_format => std.debug.print("{s}Error:{s} Unsupported --format value for 'verify': '{s}' (expected text or json)\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                        parse_err.argument orelse "",
                    }),
                    .empty_axioms_path => std.debug.print("{s}Error:{s} '--emit-axioms=' requires a non-empty output path\n", .{
                        Color.Red.code(),
                        Color.Reset.code(),
                    }),
                }
                std.process.exit(1);
            },
        };

        try verifyPathCommand(allocator, verify_opts);
        return;
    }

    if (std.mem.eql(u8, command, "explain")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'explain' command requires a diagnostic code\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        explainCommand(args[2]);
        return;
    }

    if (std.mem.eql(u8, command, "lint")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'lint' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try lint_cmd.lintCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "fmt")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'fmt' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try fmtCommand(allocator, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "fix")) {
        const target = if (args.len >= 3) args[2] else "src";
        try fixCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, command, "dev")) {
        if (comptime build_options.has_tool_runner) {
            const target_is_home = args.len >= 3 and isHomeSourceFile(args[2]);
            if (!target_is_home and cwdHasPackageScript(allocator, "dev")) {
                try tool_runner.runUnifiedCli(init);
                return;
            }
        }
        if (try tryNativePackageRun(args, command, .AutoCommand)) return;
        const target = if (args.len >= 3) args[2] else null;
        try devCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, command, "lsp")) {
        try lspCommand(allocator, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "symbols")) {
        const target = if (args.len >= 3) args[2] else "src";
        try symbolsCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, command, "map")) {
        try dx_cli.mapCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "show")) {
        try dx_cli.showCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "guide")) {
        try dx_cli.guideCommand(args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "cache")) {
        try dx_cli.cacheCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "mcp")) {
        try mcp_server.mcpCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "rewrite")) {
        try rewrite_engine.rewriteCommand(allocator, args[2..], g_io);
        return;
    }

    if (std.mem.eql(u8, command, "docs")) {
        try docsCommand(allocator, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "completions")) {
        const shell_name = if (args.len >= 3)
            args[2]
        else blk: {
            const shell_path = init.environ_map.get("SHELL") orelse {
                std.debug.print("{s}Error:{s} 'completions' requires bash, zsh, or fish when SHELL is unset\n\n", .{ Color.Red.code(), Color.Reset.code() });
                printUsage();
                std.process.exit(1);
            };
            break :blk completionShellName(shell_path);
        };

        try completionsCommand(shell_name);
        return;
    }

    if (std.mem.eql(u8, command, "doctor")) {
        try doctorCommand(allocator);
        return;
    }

    if (std.mem.eql(u8, command, "clean")) {
        try cleanCommand();
        return;
    }

    if (std.mem.eql(u8, command, "ci")) {
        const target = if (args.len >= 3) args[2] else "src";
        try ciCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, command, "api-diff")) {
        if (args.len < 4) {
            std.debug.print("{s}Error:{s} 'api-diff' requires <old.d.hm> <new.d.hm>\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try apiDiffCommand(allocator, args[2], args[3]);
        return;
    }

    if (std.mem.eql(u8, command, "size")) {
        const target = if (args.len >= 3) args[2] else ".";
        try sizeCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, command, "eval")) {
        // Collect the code argument plus an optional --print/-p flag and trailing positional args.
        var code: ?[]const u8 = null;
        var print_result = false;
        var extra: std.ArrayListUnmanaged([:0]const u8) = .empty;
        defer extra.deinit(allocator);
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--print") or std.mem.eql(u8, args[i], "-p")) {
                print_result = true;
            } else if (code == null) {
                code = args[i];
            } else {
                try extra.append(allocator, args[i]);
            }
        }
        if (code == null) {
            std.debug.print("{s}error:{s} 'eval' requires a code argument\n\n", .{ Color.Red.code(), Color.Reset.code() });
            std.debug.print("usage: home eval <code> [--print|-p]\n", .{});
            std.process.exit(1);
        }
        if (build_options.enable_jsc) {
            try runInlineEvalModeViaVM(allocator, code.?, extra.items, print_result);
        } else {
            var extra8: std.ArrayListUnmanaged([]const u8) = .empty;
            defer extra8.deinit(allocator);
            for (extra.items) |a| try extra8.append(allocator, a);
            try evalCommand(allocator, code.?, print_result, extra8.items);
        }
        return;
    }

    if (std.mem.eql(u8, command, "run")) return runCliCommand(allocator, args, init.environ_map);

    if (std.mem.eql(u8, command, "patch-gui")) {
        if (args.len < 3) {
            std.debug.print("error: 'patch-gui' requires a PE executable path\n", .{});
            std.process.exit(1);
        }
        try patchGuiCommand(allocator, args[2]);
        return;
    }

    if (std.mem.eql(u8, command, "compile")) {
        try runCompileCommand(allocator, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "build")) {
        for (args[2..]) |a| {
            if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
                printCompileUsage();
                return;
            }
        }
        if (!buildForcesHomeCompiler(args[2..])) {
            const ran_native = runNativeBuildCommand(args) catch |err| {
                std.debug.print("error: native build failed: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (ran_native) return;
        }

        const build_options_cli = switch (parseBuildCliOptions(args[2..])) {
            .ok => |options| options,
            .err => |parse_error| failBuildCliParse(parse_error),
        };
        if ((build_options_cli.aot or build_options_cli.pure_native) and
            !build_options_cli.kernel_mode and
            (!isHomeSourceFile(build_options_cli.entrypoint) or build_options_cli.pure_native))
        {
            ts_aot_cli.compile(&g_environ, build_options_cli) catch |err| {
                std.debug.print("error: AOT build failed: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            return;
        }
        buildCommand(allocator, build_options_cli) catch |err| {
            const diagnostic_already_reported =
                err == error.BuildInputReadFailed or
                err == error.BuildOutputDirectoryFailed or
                err == error.JavaScriptCoreDisabled or
                err == error.UnsupportedKernelEntrypoint or
                err == error.CodesignFailed;
            if (!diagnostic_already_reported) {
                std.debug.print("error: build failed: {s}\n", .{@errorName(err)});
            }
            std.process.exit(1);
        };
        return;
    }

    if (std.mem.eql(u8, command, "watch")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'watch' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try watchCommand(allocator, args[2]);
        return;
    }

    if (std.mem.eql(u8, command, "test") or std.mem.eql(u8, command, "t")) {
        // Handle test subcommands
        if (args.len < 3) {
            // No arguments - auto-run test suite in tests/ directory
            try testCommand(allocator, &.{});
            return;
        }

        // Check for subcommands
        const subcmd = args[2];

        if (std.mem.eql(u8, subcmd, "--help") or std.mem.eql(u8, subcmd, "-h")) {
            printTestUsage();
            return;
        }

        if (std.mem.eql(u8, subcmd, "--discover") or std.mem.eql(u8, subcmd, "-d")) {
            const search_path = if (args.len > 3) args[3] else ".";
            try testDiscoverCommand(allocator, search_path);
            return;
        }

        // Otherwise treat as file path or directory
        try testCommand(allocator, args[2..]);
        return;
    }

    if (std.mem.eql(u8, command, "profile")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'profile' command requires a file path\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try profileCommand(allocator, args[2]);
        return;
    }

    // ---- Bun-compatible CLI surface (Phase 12 in progress) ----
    // Strict native add/install use the owned package manager. The pragmatic
    // command surface still routes to Pantry (Home's package manager).
    if (try tryNativeDependencyCommand(args)) return;
    if (std.mem.eql(u8, command, "i")) {
        var has_pkg_arg = false;
        for (args[2..]) |a| {
            if (a.len > 0 and a[0] != '-') {
                has_pkg_arg = true;
                break;
            }
        }
        try execPantryCommand(allocator, if (has_pkg_arg) "add" else "install", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "add")) {
        try execPantryCommand(allocator, "add", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "install")) {
        try execPantryCommand(allocator, "install", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "remove") or std.mem.eql(u8, command, "rm") or std.mem.eql(u8, command, "uninstall")) {
        try execPantryCommand(allocator, "remove", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "update")) {
        try execPantryCommand(allocator, "update", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "upgrade")) {
        if (comptime build_options.enable_jsc) {
            for (args[2..]) |arg| {
                if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                    home_rt.cli.Command.Tag.printHelp(.UpgradeCommand, true);
                    home_rt.Output.flush();
                    return;
                }
            }
            const runtime_allocator = home_rt.default_allocator;
            const ctx = try home_rt.cli.Cli.initContext(runtime_allocator, .UpgradeCommand);
            try home_rt.cli.UpgradeCommand.exec(ctx);
        } else {
            failJavaScriptCoreDisabled(command);
        }
        return;
    }
    if (std.mem.eql(u8, command, "outdated")) {
        try execPantryCommand(allocator, "outdated", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "audit")) {
        try execPantryCommand(allocator, "audit", args[2..]);
        return;
    }
    if (std.mem.eql(u8, command, "why")) {
        if (comptime build_options.enable_jsc) {
            const runtime_allocator = home_rt.default_allocator;
            const log = try runtime_allocator.create(home_rt.logger.Log);
            log.* = home_rt.logger.Log.init(runtime_allocator);
            const ctx = home_rt.cli.Command.initDefaultContext(runtime_allocator, log);
            try home_rt.cli.WhyCommand.execStandalone(ctx, args[2..]);
        } else {
            try execPantryCommand(allocator, "why", args[2..]);
        }
        return;
    }
    if (std.mem.eql(u8, command, "publish") or std.mem.eql(u8, command, "pack")) {
        if (comptime build_options.enable_jsc) {
            const runtime_allocator = home_rt.default_allocator;
            const log = try runtime_allocator.create(home_rt.logger.Log);
            log.* = home_rt.logger.Log.init(runtime_allocator);
            const ctx = home_rt.cli.Command.initDefaultContext(runtime_allocator, log);
            if (std.mem.eql(u8, command, "publish")) {
                try home_rt.cli.PublishCommand.execStandalone(ctx, args[2..]);
            } else {
                try home_rt.cli.PackCommand.execStandalone(ctx, args[2..]);
            }
            home_rt.Output.flush();
        } else {
            if (std.mem.eql(u8, command, "publish")) {
                try execPantryCommand(allocator, "publish", args[2..]);
            } else {
                try packCommand(allocator, init.environ_map, args[2..]);
            }
        }
        return;
    }
    if (std.mem.eql(u8, command, "info")) {
        if (comptime build_options.enable_jsc) {
            const runtime_allocator = home_rt.default_allocator;
            const log = try runtime_allocator.create(home_rt.logger.Log);
            log.* = home_rt.logger.Log.init(runtime_allocator);
            try home_rt.cli.Command.execInfo(runtime_allocator, log);
        } else {
            try execPantryCommand(allocator, "info", args[2..]);
        }
        return;
    }
    if (std.mem.eql(u8, command, "list") or std.mem.eql(u8, command, "whoami")) {
        if (comptime build_options.enable_jsc) {
            const runtime_allocator = home_rt.default_allocator;
            const log = try runtime_allocator.create(home_rt.logger.Log);
            log.* = home_rt.logger.Log.init(runtime_allocator);
            const ctx = home_rt.cli.Command.initDefaultContext(runtime_allocator, log);
            try home_rt.cli.PackageManagerCommand.execUtilities(ctx);
        } else {
            if (std.mem.eql(u8, command, "list")) {
                try execPantryCommand(allocator, "list", args[2..]);
            } else {
                failJavaScriptCoreDisabled(command);
            }
        }
        return;
    }
    // Bun-compatible package-manager utilities routed to their native runtime
    // ports. Commands with standalone ports stay above this shared dispatcher.
    if (std.mem.eql(u8, command, "pm")) {
        if (comptime !build_options.enable_jsc) {
            if (args.len > 2 and std.mem.eql(u8, args[2], "pack")) {
                return packCommand(allocator, init.environ_map, args[3..]);
            }
            failJavaScriptCoreDisabled("pm");
        }
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} unsupported 'pm' subcommand\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        const runtime_allocator = home_rt.default_allocator;
        const log = try runtime_allocator.create(home_rt.logger.Log);
        log.* = home_rt.logger.Log.init(runtime_allocator);
        const ctx = home_rt.cli.Command.initDefaultContext(runtime_allocator, log);

        if (std.mem.eql(u8, args[2], "scan")) {
            try home_rt.cli.ScanCommand.execStandalone(ctx, args[3..]);
            return;
        }
        if (std.mem.eql(u8, args[2], "version")) {
            try home_rt.cli.PmVersionCommand.execStandalone(ctx, args[3..]);
            return;
        }
        if (std.mem.eql(u8, args[2], "why")) {
            try home_rt.cli.WhyCommand.execStandalone(ctx, args[3..]);
            return;
        }
        if (std.mem.eql(u8, args[2], "pack") or
            std.mem.eql(u8, args[2], "trust") or
            std.mem.eql(u8, args[2], "untrusted") or
            std.mem.eql(u8, args[2], "default-trusted"))
        {
            try home_rt.cli.PackageManagerCommand.exec(ctx);
            return;
        }
        if (std.mem.eql(u8, args[2], "ls") or
            std.mem.eql(u8, args[2], "list") or
            std.mem.eql(u8, args[2], "cache") or
            std.mem.eql(u8, args[2], "bin") or
            std.mem.eql(u8, args[2], "view") or
            std.mem.eql(u8, args[2], "migrate") or
            std.mem.eql(u8, args[2], "hash") or
            std.mem.eql(u8, args[2], "whoami"))
        {
            try home_rt.cli.PackageManagerCommand.execUtilities(ctx);
            return;
        }
        if (!std.mem.eql(u8, args[2], "pkg")) {
            std.debug.print("{s}Error:{s} unsupported 'pm' subcommand\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        var positionals: std.ArrayListUnmanaged([]const u8) = .empty;
        defer positionals.deinit(runtime_allocator);
        try positionals.append(runtime_allocator, "pkg");
        for (args[3..]) |arg| try positionals.append(runtime_allocator, arg);

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_ptr = std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.CurrentWorkingDirectoryUnavailable;
        const cwd = std.mem.span(@as([*:0]u8, @ptrCast(cwd_ptr)));
        try home_rt.cli.PmPkgCommand.execStandalone(ctx, positionals.items, cwd);
        return;
    }
    // `home x` / `home exec` — bunx-equivalent.
    if (std.mem.eql(u8, command, "x") or std.mem.eql(u8, command, "exec")) {
        if (build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM")) {
            const ctx = try nativePackageCommandContext(args, .BunxCommand);
            try home_rt.cli.BunxCommand.exec(ctx, @constCast(args[1..]));
            return;
        }
        // TODO(phase-12-10): replace with native homex (copied from Bun's src/cli/).
        try execBunCommand(allocator, "x", args[2..]);
        return;
    }
    // Use the native create command for npm, local and downloaded templates.
    if (std.mem.eql(u8, command, "create") or std.mem.eql(u8, command, "c")) {
        if (comptime !build_options.enable_jsc) failJavaScriptCoreDisabled("create");
        home_rt.ast.Expr.Data.Store.create();
        home_rt.ast.Stmt.Data.Store.create();
        home_rt.clap.args.setProcessArgs(args);
        const runtime_allocator = home_rt.default_allocator;
        const log = try runtime_allocator.create(home_rt.logger.Log);
        log.* = home_rt.logger.Log.init(runtime_allocator);
        try home_rt.cli.Command.execCreate(runtime_allocator, log);
        return;
    }

    if (std.mem.eql(u8, command, "package")) {
        try package_cmd.packageCommand(allocator, args[2..], g_io);
        return;
    }

    if (build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM")) {
        if (leadingRuntimeCommandIndex(args, &.{ "x", "exec" }) != null) {
            const ctx = try nativePackageCommandContext(args, .BunxCommand);
            try home_rt.cli.BunxCommand.exec(ctx, @constCast(args[1..]));
            return;
        }
        if (leadingRuntimeRunIndex(args)) |run_index| {
            var forwarded: std.ArrayListUnmanaged([:0]const u8) = .empty;
            defer forwarded.deinit(allocator);
            try forwarded.appendSlice(allocator, &.{ args[0], "run" });
            try forwarded.appendSlice(allocator, args[1..run_index]);
            try forwarded.appendSlice(allocator, args[run_index + 1 ..]);
            return runCliCommand(allocator, forwarded.items, init.environ_map);
        }
    }

    // Runtime flags may precede the test command. Node's common harness uses
    // this form when it re-execs a fixture with its declared runtime flags.
    if (build_options.enable_jsc) {
        if (leadingRuntimeTestIndex(args)) |test_index| {
            var forwarded: std.ArrayListUnmanaged([:0]const u8) = .empty;
            defer forwarded.deinit(allocator);
            try forwarded.appendSlice(allocator, args[1..test_index]);
            try forwarded.appendSlice(allocator, args[test_index + 1 ..]);
            try testCommand(allocator, forwarded.items);
            return;
        }
    }

    if (std.mem.eql(u8, command, "pkg")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'pkg' command requires a subcommand\n\n", .{ Color.Red.code(), Color.Reset.code() });
            printUsage();
            std.process.exit(1);
        }

        try pkgCommand(allocator, args[2..]);
        return;
    }

    // `home [runtime-flags] (--print|-p) <expr>` / `(-e|--eval) <code>` —
    // Bun-style inline eval through the full VM (real globals). Handled before
    // the file-based implicit run since these take an expression, not a file.
    if (build_options.enable_jsc) {
        if (try tryEvalFlagRun(allocator, args)) return;
    }

    // Implicit run: `home [runtime-flags] <file.js|.ts|…> [script-args]`
    // (Bun's default — `bun --expose-gc x.js` runs x.js). Only engages when a
    // runnable JS/TS file is present, so bare flags like `--help` are
    // unaffected. Leading runtime flags (e.g. --expose-gc) are accepted and
    // skipped here; the native run path doesn't need them to execute.
    {
        const native_vm = build_options.enable_jsc and envFlagSet("HOME_NATIVE_VM");
        var has_file = native_vm;
        for (args[1..]) |a| {
            if (looksLikeRunnableFile(a)) {
                has_file = true;
                break;
            }
        }
        if (has_file and (native_vm or std.mem.startsWith(u8, command, "-") or looksLikeRunnableFile(command))) {
            var experimental_stream_iter = false;
            var check_cli: tsc_cli.RunCheckCliOverrides = .{};
            var positional_only = false;
            var i: usize = 1;
            while (i < args.len) : (i += 1) {
                const a = args[i];
                if (!positional_only and std.mem.eql(u8, a, "--")) {
                    positional_only = true;
                    continue;
                }
                if (!positional_only and std.mem.eql(u8, a, "--experimental-stream-iter")) {
                    experimental_stream_iter = true;
                    continue;
                }
                if (!positional_only and parseRunCheckFlag(a, &check_cli)) continue;
                if (!positional_only and runtimeFlagConsumesNext(a)) {
                    if (i + 1 < args.len) i += 1;
                    continue;
                }
                if (!positional_only and a.len > 0 and a[0] == '-') continue;
                if (looksLikeRunnableFile(a) or native_vm) {
                    try maybeTypeCheckRunEntry(allocator, a, check_cli, init.environ_map);
                    if (comptime build_options.enable_jsc) {
                        if (experimental_stream_iter) {
                            home_rt.jsc.ModuleLoader.HardcodedModule.setStreamIterEnabled(true);
                        }
                    }
                    if (try tryNativePackageRun(args, a, .AutoCommand)) return;
                    try runCommand(allocator, a, args[i + 1 ..]);
                    return;
                }
            }
            if (native_vm and try tryNativePackageRun(args, "", .AutoCommand)) return;
        }
    }

    if (comptime build_options.has_tool_runner) {
        if (command.len > 0 and command[0] != '-') {
            try tool_runner.runUnifiedCli(init);
            return;
        }
    }

    std.debug.print("{s}Error:{s} Unknown command '{s}'\n\n", .{ Color.Red.code(), Color.Reset.code(), command });
    printUsage();
    std.process.exit(1);
}

fn cwdHasPackageScript(allocator: std.mem.Allocator, script_name: []const u8) bool {
    const initial_cwd = std.process.currentPathAlloc(g_io, allocator) catch return false;
    defer allocator.free(initial_cwd);
    var dir_owned: []u8 = allocator.dupe(u8, initial_cwd) catch return false;
    defer allocator.free(dir_owned);
    while (true) {
        const pkg_path = std.fs.path.join(allocator, &.{ dir_owned, "package.json" }) catch return false;
        defer allocator.free(pkg_path);
        if (std.Io.Dir.cwd().readFileAlloc(g_io, pkg_path, allocator, std.Io.Limit.limited(4 * 1024 * 1024))) |raw| {
            defer allocator.free(raw);
            var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch null;
            if (parsed) |*p| {
                defer p.deinit();
                if (p.value == .object) {
                    if (p.value.object.get("scripts")) |scripts| {
                        if (scripts == .object) {
                            if (scripts.object.get(script_name)) |entry| {
                                if (entry == .string) return true;
                            }
                        }
                    }
                }
            }
        } else |_| {}
        const parent = std.fs.path.dirname(dir_owned) orelse break;
        if (std.mem.eql(u8, parent, dir_owned)) break;
        const next_dir = allocator.dupe(u8, parent) catch break;
        allocator.free(dir_owned);
        dir_owned = next_dir;
    }
    return false;
}

/// True if `s` names a runtime entry point by extension (used to recognize an
/// implicit `home <file>` invocation).
fn looksLikeRunnableFile(s: []const u8) bool {
    return fileExtIsRuntimeLike(s);
}

fn isNativeReplCommand(command: []const u8) bool {
    return std.mem.eql(u8, command, "repl");
}

test "implicit runtime entrypoint extensions include HTML" {
    try std.testing.expect(looksLikeRunnableFile("index.html"));
    try std.testing.expect(fileExtIsRuntimeLike("index.html"));
    try std.testing.expect(looksLikeRunnableFile("app.tsx"));
    try std.testing.expect(fileExtIsRuntimeLike("app.tsx"));
    try std.testing.expect(!looksLikeRunnableFile("README.md"));
    try std.testing.expect(!fileExtIsRuntimeLike("README.md"));
}

test "explicit repl command selects the native JavaScript REPL" {
    try std.testing.expect(isNativeReplCommand("repl"));
    try std.testing.expect(!isNativeReplCommand("replay"));
}

/// Match clap's separate-token consumption: optional values use only an
/// attached long-option value, while required/repeated values consume next.
fn runtimeFlagConsumesNext(flag: []const u8) bool {
    if (comptime !build_options.enable_jsc) return false;
    inline for (home_rt.cli.Arguments.auto_params) |param| {
        if (comptime param.takes_value == .one or param.takes_value == .many) {
            if (comptime param.names.long) |name| {
                if (std.mem.eql(u8, flag, "--" ++ name)) return true;
            }
            if (comptime param.names.short) |name| {
                if (std.mem.eql(u8, flag, &[_]u8{ '-', name })) return true;
            }
        }
    }
    return false;
}

fn leadingRuntimeCommandIndex(args: []const [:0]const u8, names: []const []const u8) ?usize {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) return null;
        if (std.mem.eql(u8, arg, "--eval") or std.mem.eql(u8, arg, "-e") or
            std.mem.eql(u8, arg, "--print") or std.mem.eql(u8, arg, "-p") or
            std.mem.startsWith(u8, arg, "--eval=") or std.mem.startsWith(u8, arg, "--print=")) return null;
        if (arg.len > 0 and arg[0] == '-') {
            if (runtimeFlagConsumesNext(arg)) {
                if (i + 1 >= args.len) return null;
                i += 1;
            }
            continue;
        }
        if (i > 1) {
            for (names) |name| if (std.mem.eql(u8, arg, name)) return i;
        }
        return null;
    }
    return null;
}

fn leadingRuntimeRunIndex(args: []const [:0]const u8) ?usize {
    return leadingRuntimeCommandIndex(args, &.{"run"});
}

fn leadingRuntimeTestIndex(args: []const [:0]const u8) ?usize {
    return leadingRuntimeCommandIndex(args, &.{ "test", "t" });
}

test "runtime flags preserve command dispatch boundaries" {
    try std.testing.expect(runtimeFlagConsumesNext("--input-type"));
    try std.testing.expect(runtimeFlagConsumesNext("--env-file"));
    try std.testing.expect(!runtimeFlagConsumesNext("--config"));
    try std.testing.expect(!runtimeFlagConsumesNext("-c"));
    try std.testing.expect(!runtimeFlagConsumesNext("--inspect"));
    try std.testing.expectEqual(@as(?usize, 2), leadingRuntimeRunIndex(&.{ "home", "--config", "run", "fixture.js" }));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeRunIndex(&.{ "home", "--config", "fixture.js", "run" }));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeTestIndex(&.{ "home", "--input-type", "module", "--eval", "test" }));
    try std.testing.expectEqual(@as(?usize, 2), leadingRuntimeTestIndex(&.{ "home", "--no-warnings", "test", "fixture.js" }));
    try std.testing.expectEqual(@as(?usize, 3), leadingRuntimeTestIndex(&.{ "home", "--require", "preload.js", "test", "fixture.js" }));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeTestIndex(&.{ "home", "--eval", "test", "fixture.js" }));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeTestIndex(&.{ "home", "fixture.js", "test" }));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeTestIndex(&.{ "home", "--", "test", "fixture.js" }));
    const bunx_commands = &[_][]const u8{ "x", "exec" };
    try std.testing.expectEqual(@as(?usize, 2), leadingRuntimeCommandIndex(&.{ "home", "--bun", "x", "fixture" }, bunx_commands));
    try std.testing.expectEqual(@as(?usize, 3), leadingRuntimeCommandIndex(&.{ "home", "--cwd", "x", "exec", "fixture" }, bunx_commands));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeCommandIndex(&.{ "home", "--eval", "x" }, bunx_commands));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeCommandIndex(&.{ "home", "--bun", "--eval", "console.log(1)", "x" }, bunx_commands));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeCommandIndex(&.{ "home", "fixture.js", "x" }, bunx_commands));
    try std.testing.expectEqual(@as(?usize, null), leadingRuntimeCommandIndex(&.{ "home", "--", "x" }, bunx_commands));
}

fn pkgCommand(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    const subcmd = args[0];

    if (std.mem.eql(u8, subcmd, "init")) {
        try pkgInit(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "login")) {
        try pkgLogin(allocator, args[1..]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "logout")) {
        try pkgLogout(allocator, args[1..]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "whoami")) {
        try pkgWhoami(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "add")) {
        if (args.len < 2) {
            std.debug.print("{s}Error:{s} 'pkg add' requires a package specifier\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        try pkgAdd(allocator, args[1]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "remove")) {
        if (args.len < 2) {
            std.debug.print("{s}Error:{s} 'pkg remove' requires a package name\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        try pkgRemove(allocator, args[1]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "update")) {
        try pkgUpdate(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "install")) {
        try pkgInstall(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "tools") or std.mem.eql(u8, subcmd, "toolchain")) {
        try pkgTools(allocator, args[1..]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "search") or
        std.mem.eql(u8, subcmd, "info") or
        std.mem.eql(u8, subcmd, "audit") or
        std.mem.eql(u8, subcmd, "dedupe") or
        std.mem.eql(u8, subcmd, "link") or
        std.mem.eql(u8, subcmd, "unlink") or
        std.mem.eql(u8, subcmd, "publish") or
        std.mem.eql(u8, subcmd, "pack") or
        std.mem.eql(u8, subcmd, "version") or
        std.mem.eql(u8, subcmd, "doctor") or
        std.mem.eql(u8, subcmd, "clean"))
    {
        if (!try runPantryPassthrough(allocator, subcmd, args[1..])) {
            std.debug.print("{s}Error:{s} pantry is required for `home pkg {s}`.\n", .{ Color.Red.code(), Color.Reset.code(), subcmd });
            std.debug.print("Install it with: curl -fsSL https://pantry.dev | bash\n", .{});
            std.process.exit(1);
        }
        return;
    }

    // New Bun-inspired commands
    if (std.mem.eql(u8, subcmd, "tree")) {
        try pkgTree(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "why")) {
        if (args.len < 2) {
            std.debug.print("{s}Error:{s} 'pkg why' requires a package name\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        try pkgWhy(allocator, args[1]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "outdated")) {
        try pkgOutdated(allocator);
        return;
    }

    if (std.mem.eql(u8, subcmd, "size")) {
        const target = if (args.len >= 2) args[1] else ".";
        try sizeCommand(allocator, target);
        return;
    }

    if (std.mem.eql(u8, subcmd, "declarations") or std.mem.eql(u8, subcmd, "types") or std.mem.eql(u8, subcmd, "d.hm")) {
        try pkgDeclarations(allocator, args[1..]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "docs")) {
        try docsCommand(allocator, args[1..]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "api-diff")) {
        if (args.len < 3) {
            std.debug.print("{s}Error:{s} 'pkg api-diff' requires <old.d.hm> <new.d.hm>\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        try apiDiffCommand(allocator, args[1], args[2]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "run")) {
        if (args.len < 2) {
            std.debug.print("{s}Error:{s} 'pkg run' requires a script name\n", .{ Color.Red.code(), Color.Reset.code() });
            std.process.exit(1);
        }
        try pkgRun(allocator, args[1]);
        return;
    }

    if (std.mem.eql(u8, subcmd, "scripts")) {
        try pkgScripts(allocator);
        return;
    }

    std.debug.print("{s}Error:{s} Unknown pkg subcommand '{s}'\n", .{ Color.Red.code(), Color.Reset.code(), subcmd });
    std.process.exit(1);
}

fn validateInitProjectName(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.InvalidProjectName;
    }
    for (name) |c| {
        if (c == '/' or c == '\\' or c == 0 or c < 0x20 or c == 0x7f) {
            return error.InvalidProjectName;
        }
    }
}

fn initCommand(allocator: std.mem.Allocator, project_name: ?[]const u8) !void {
    const name = project_name orelse "my-home-app";
    validateInitProjectName(name) catch {
        std.debug.print("{s}Error:{s} Invalid project name '{s}' (must be a single directory name without separators or control characters)\n", .{
            Color.Red.code(), Color.Reset.code(), name,
        });
        return error.InvalidProjectName;
    };

    std.debug.print("{s}Initializing Home project:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), name });

    // Create project directory if name was provided
    if (project_name != null) {
        Io.Dir.cwd().createDir(g_io, name, .default_dir) catch |err| {
            if (err != error.PathAlreadyExists) {
                std.debug.print("{s}Error:{s} Failed to create directory '{s}': {}\n", .{ Color.Red.code(), Color.Reset.code(), name, err });
                return err;
            }
            std.debug.print("{s}Warning:{s} Directory '{s}' already exists, initializing in place\n", .{ Color.Yellow.code(), Color.Reset.code(), name });
        };

        if (comptime native_os == .windows) {
            const windows = std.os.windows;
            var wide_buf: [256]u16 = undefined;
            const wide_len = std.unicode.utf8ToUtf16Le(&wide_buf, name) catch return error.BadPathName;
            const wide_path = windows.UNICODE_STRING{
                .Length = @intCast(wide_len * 2),
                .MaximumLength = @intCast(wide_len * 2),
                .Buffer = &wide_buf,
            };
            const status = windows.ntdll.RtlSetCurrentDirectory_U(&wide_path);
            if (status != .SUCCESS) return error.FileNotFound;
        } else {
            try std.Io.Threaded.chdir(name);
        }
    }

    // Create directories
    const dirs = [_][]const u8{ "src", "tests", ".home", ".home/declarations" };
    for (dirs) |dir| {
        Io.Dir.cwd().createDir(g_io, dir, .default_dir) catch |err| {
            if (err != error.PathAlreadyExists) {
                std.debug.print("{s}Error:{s} Failed to create {s}/: {}\n", .{ Color.Red.code(), Color.Reset.code(), dir, err });
                return err;
            }
        };
    }

    // Create package.jsonc
    const package_jsonc =
        \\{{
        \\  // Home project configuration (JSONC - JSON with Comments)
        \\  "name": {s},
        \\  "version": "0.1.0",
        \\  "description": "A new Home project",
        \\
        \\  // Dependencies
        \\  "dependencies": {{
        \\    // Add your dependencies here
        \\    // "http": "^2.0.0"
        \\  }},
        \\
        \\  // Development dependencies
        \\  "devDependencies": {{
        \\    // "test-framework": "^1.0.0"
        \\  }},
        \\
        \\  // Scripts
        \\  "scripts": {{
        \\    "dev": "home run src/main.home",
        \\    "build": "home build src/main.home -o dist/app",
        \\    "test": "home test tests/",
        \\    "format": "home fmt src/"
        \\  }}
        \\}}
        \\
    ;

    const escaped_name = try std.json.Stringify.valueAlloc(allocator, name, .{});
    defer allocator.free(escaped_name);
    const package_content = try std.fmt.allocPrint(allocator, package_jsonc, .{escaped_name});
    defer allocator.free(package_content);

    {
        const file = try Io.Dir.cwd().createFile(g_io, "package.jsonc", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, package_content);
        std.debug.print("{s}✓{s} Created package.jsonc\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    const deps_yaml =
        \\# Project toolchain managed by pantry.
        \\# Run: home pkg tools
        \\dependencies:
        \\  - ziglang.org@0.17.0-dev.2163+89ff10d56
        \\  - bun
        \\
    ;

    {
        const file = try Io.Dir.cwd().createFile(g_io, "deps.yaml", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, deps_yaml);
        std.debug.print("{s}✓{s} Created deps.yaml\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    // Create src/main.home
    const main_home =
        \\// Welcome to Home!
        \\// This is your main entry point.
        \\
        \\fn main() {
        \\  let message = "Hello from Home!"
        \\  print(message)
        \\}
        \\
        \\// Run with: home run src/main.home
        \\
    ;

    {
        const file = try Io.Dir.cwd().createFile(g_io, "src/main.home", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, main_home);
        std.debug.print("{s}✓{s} Created src/main.home\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    // Create tests/example.home with @test annotations
    const test_file =
        \\// Example test file using @test annotations
        \\
        \\fn add(a: i32, b: i32) -> i32 {
        \\  return a + b
        \\}
        \\
        \\@test
        \\fn test_addition() {
        \\  let result = add(2, 3)
        \\  if (result != 5) {
        \\    panic("Expected 2 + 3 to equal 5")
        \\  }
        \\}
        \\
        \\@test
        \\fn test_zero() {
        \\  let result = add(0, 0)
        \\  if (result != 0) {
        \\    panic("Expected 0 + 0 to equal 0")
        \\  }
        \\}
        \\
        \\// Run tests with: home test tests/
        \\
    ;

    {
        const file = try Io.Dir.cwd().createFile(g_io, "tests/example.home", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, test_file);
        std.debug.print("{s}✓{s} Created tests/example.home\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    // Create README.md
    const readme =
        \\# {s}
        \\
        \\A new project built with [Home](https://github.com/home-lang/home).
        \\
        \\## Getting Started
        \\
        \\```bash
        \\# Run the project
        \\home run src/main.home
        \\
        \\# Run tests
        \\home test tests/
        \\
        \\# Build for production
        \\home build src/main.home -o dist/app
        \\```
        \\
        \\## Project Structure
        \\
        \\```
        \\{s}/
        \\├── src/
        \\│   └── main.home       # Main entry point
        \\├── tests/
        \\│   └── example.home    # Example tests
        \\├── deps.yaml           # Pantry-managed project toolchain
        \\├── package.jsonc       # Project configuration
        \\└── README.md           # This file
        \\```
        \\
        \\## Scripts
        \\
        \\- `home run src/main.home` - Run the development server
        \\- `home build src/main.home -o dist/app` - Build for production
        \\- `home test tests/` - Run all tests
        \\- `home fmt src/` - Format source code
        \\
        \\## Learn More
        \\
        \\- [Home Documentation](https://home-lang.dev/docs)
        \\- [Home Examples](https://github.com/home-lang/home/tree/main/examples)
        \\
    ;

    const readme_content = try std.fmt.allocPrint(allocator, readme, .{ name, name });
    defer allocator.free(readme_content);

    {
        const file = try Io.Dir.cwd().createFile(g_io, "README.md", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, readme_content);
        std.debug.print("{s}✓{s} Created README.md\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    // Create .gitignore
    const gitignore =
        \\# Zig build artifacts
        \\zig-cache/
        \\zig-out/
        \\.zig-cache/
        \\
        \\# Home build artifacts
        \\.home/
        \\dist/
        \\
        \\# Dependencies
        \\node_modules/
        \\
        \\# OS files
        \\.DS_Store
        \\Thumbs.db
        \\
        \\# Editor files
        \\.vscode/
        \\.idea/
        \\*.swp
        \\*.swo
        \\*~
        \\
    ;

    {
        const file = try Io.Dir.cwd().createFile(g_io, ".gitignore", .{});
        defer file.close(g_io);
        try file.writeStreamingAll(g_io, gitignore);
        std.debug.print("{s}✓{s} Created .gitignore\n", .{ Color.Green.code(), Color.Reset.code() });
    }

    std.debug.print("\n{s}Project initialized successfully!{s}\n\n", .{ Color.Green.code(), Color.Reset.code() });
    std.debug.print("Next steps:\n", .{});
    if (project_name != null) {
        std.debug.print("  cd {s}\n", .{name});
    }
    std.debug.print("  home run src/main.home\n", .{});
    std.debug.print("  home test tests/\n\n", .{});
}

fn pkgInit(allocator: std.mem.Allocator) !void {
    _ = allocator;
    std.debug.print("{s}Initializing new Home project...{s}\n", .{ Color.Blue.code(), Color.Reset.code() });

    // Create home.toml with default content
    const content =
        \\[package]
        \\name = "my-home-project"
        \\version = "0.1.0"
        \\authors = []
        \\declarations = ".home/declarations/my-home-project.d.hm"
        \\
        \\[toolchain]
        \\manager = "pantry"
        \\file = "deps.yaml"
        \\
        \\[dependencies]
        \\# Add your dependencies here
        \\# Example:
        \\# http-router = "1.0.0"
        \\# awesome-lib = { git = "https://github.com/home-lang/awesome-lib" }
        \\# custom-lib = { url = "https://example.com/lib.tar.gz" }
        \\
        \\[scripts]
        \\# Bun-style package scripts
        \\dev = "home run src/main.home --watch"
        \\build = "home build src/main.home -o dist/app"
        \\test = "home test tests/"
        \\bench = "home bench bench/"
        \\format = "home fmt src/"
        \\
    ;

    const file = try Io.Dir.cwd().createFile(g_io, "home.toml", .{});
    defer file.close(g_io);
    try file.writeStreamingAll(g_io, content);

    std.debug.print("{s}✓{s} Created home.toml\n", .{ Color.Green.code(), Color.Reset.code() });

    const deps_yaml =
        \\# Project toolchain managed by pantry.
        \\# Run: home pkg tools
        \\dependencies:
        \\  - ziglang.org@0.17.0-dev.2163+89ff10d56
        \\  - bun
        \\
    ;

    Io.Dir.cwd().access(g_io, "deps.yaml", .{}) catch {
        const deps_file = try Io.Dir.cwd().createFile(g_io, "deps.yaml", .{});
        defer deps_file.close(g_io);
        try deps_file.writeStreamingAll(g_io, deps_yaml);
        std.debug.print("{s}✓{s} Created deps.yaml\n", .{ Color.Green.code(), Color.Reset.code() });
    };

    std.debug.print("Edit home.toml to configure your project\n", .{});
}

fn pkgAdd(allocator: std.mem.Allocator, spec: []const u8) !void {
    std.debug.print("{s}Adding package:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), spec });

    var pm = PackageManager.init(allocator, g_io) catch {
        std.debug.print("{s}Error:{s} No home.toml found. Run 'home pkg init' first.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    };
    defer pm.deinit();

    // Parse spec to determine type
    // Format: name@version, user/repo, or https://...
    if (std.mem.indexOf(u8, spec, "://") != null) {
        // Full URL
        const name = extractNameFromUrl(spec);
        try pm.addUrlDependency(name, spec);
        std.debug.print("{s}✓{s} Added {s} from URL\n", .{ Color.Green.code(), Color.Reset.code(), name });
    } else if (std.mem.indexOf(u8, spec, "/") != null and std.mem.indexOf(u8, spec, "@") == null) {
        // GitHub shortcut: user/repo
        const name = extractRepoName(spec);
        try pm.addGitDependency(name, spec, null);
        std.debug.print("{s}✓{s} Added {s} from GitHub\n", .{ Color.Green.code(), Color.Reset.code(), name });
    } else {
        // Registry package: name or name@version
        var name: []const u8 = spec;
        var version: []const u8 = "latest";

        if (std.mem.indexOf(u8, spec, "@")) |at_idx| {
            name = spec[0..at_idx];
            version = spec[at_idx + 1 ..];
        }

        try pm.addDependency(name, version);
        std.debug.print("{s}✓{s} Added {s}@{s} from registry\n", .{ Color.Green.code(), Color.Reset.code(), name, version });
    }
}

fn pkgRemove(allocator: std.mem.Allocator, name: []const u8) !void {
    std.debug.print("{s}Removing package:{s} {s}\n", .{ Color.Blue.code(), Color.Reset.code(), name });

    var pm = PackageManager.init(allocator, g_io) catch {
        std.debug.print("{s}Error:{s} No home.toml found.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    };
    defer pm.deinit();

    try pm.removeDependency(name);
    std.debug.print("{s}✓{s} Removed {s}\n", .{ Color.Green.code(), Color.Reset.code(), name });
}

fn pkgUpdate(allocator: std.mem.Allocator) !void {
    std.debug.print("{s}Updating dependencies...{s}\n", .{ Color.Blue.code(), Color.Reset.code() });

    var pm = PackageManager.init(allocator, g_io) catch {
        std.debug.print("{s}Error:{s} No home.toml found.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    };
    defer pm.deinit();

    try pm.update();
    std.debug.print("{s}✓{s} Dependencies updated\n", .{ Color.Green.code(), Color.Reset.code() });
}

fn pkgInstall(allocator: std.mem.Allocator) !void {
    std.debug.print("{s}Installing dependencies...{s}\n", .{ Color.Blue.code(), Color.Reset.code() });

    var pm = PackageManager.init(allocator, g_io) catch {
        std.debug.print("{s}Error:{s} No home.toml found. Run 'home pkg init' first.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    };
    defer pm.deinit();

    try pm.resolve();
    std.debug.print("{s}✓{s} All dependencies installed\n", .{ Color.Green.code(), Color.Reset.code() });
}

fn runPantryPassthrough(allocator: std.mem.Allocator, subcmd: []const u8, args: []const [:0]const u8) !bool {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);

    try argv.append(allocator, "pantry");
    try argv.append(allocator, subcmd);
    for (args) |arg| {
        try argv.append(allocator, arg);
    }

    var child = std.process.spawn(g_io, .{ .argv = argv.items }) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };

    const term = try child.wait(g_io);
    switch (term) {
        .exited => |code| {
            if (code != 0) std.process.exit(code);
        },
        else => std.process.exit(1),
    }

    return true;
}

fn pkgTools(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    const has_deps_file = blk: {
        Io.Dir.cwd().access(g_io, "deps.yaml", .{}) catch {
            Io.Dir.cwd().access(g_io, "dependencies.yaml", .{}) catch {
                Io.Dir.cwd().access(g_io, "pantry.yaml", .{}) catch {
                    break :blk false;
                };
            };
        };
        break :blk true;
    };

    if (!has_deps_file) {
        std.debug.print("{s}Error:{s} No Pantry dependency file found.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.debug.print("Create deps.yaml or run {s}home pkg init{s}.\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.process.exit(1);
    }

    std.debug.print("{s}Installing project tools with pantry...{s}\n", .{ Color.Blue.code(), Color.Reset.code() });
    if (!try runPantryPassthrough(allocator, "install", args)) {
        std.debug.print("{s}Error:{s} pantry is not installed or not on PATH.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.debug.print("Install it with: curl -fsSL https://pantry.dev | bash\n", .{});
        std.process.exit(1);
    }
}

const DependencyLine = struct {
    name: []const u8,
    spec: []const u8,
    source_file: []const u8,

    fn deinit(self: DependencyLine, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.spec);
        allocator.free(self.source_file);
    }
};

fn appendFmt(list: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(allocator, fmt, args);
    defer allocator.free(text);
    try list.appendSlice(allocator, text);
}

fn stripInlineComment(line: []const u8) []const u8 {
    var in_string = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '"') in_string = !in_string;
        if (!in_string and c == '#') return line[0..i];
        if (!in_string and c == '/' and i + 1 < line.len and line[i + 1] == '/') return line[0..i];
    }
    return line;
}

fn trimQuotes(value: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, value, " \t\r\n,");
    if (trimmed.len >= 2 and trimmed[0] == '"' and trimmed[trimmed.len - 1] == '"') {
        trimmed = trimmed[1 .. trimmed.len - 1];
    }
    return trimmed;
}

fn parseTomlDependencies(allocator: std.mem.Allocator, file_name: []const u8, content: []const u8, deps: *std.ArrayList(DependencyLine)) !void {
    var in_dependencies = false;
    var lines = std.mem.splitScalar(u8, content, '\n');

    while (lines.next()) |line| {
        const no_comment = stripInlineComment(line);
        const trimmed = std.mem.trim(u8, no_comment, " \t\r");
        if (trimmed.len == 0) continue;

        if (trimmed[0] == '[') {
            in_dependencies = std.mem.eql(u8, trimmed, "[dependencies]");
            continue;
        }

        if (!in_dependencies) continue;
        const eq_pos = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq_pos], " \t");
        const spec = trimQuotes(trimmed[eq_pos + 1 ..]);
        if (name.len == 0 or spec.len == 0) continue;

        const name_copy = try allocator.dupe(u8, name);
        errdefer allocator.free(name_copy);
        const spec_copy = try allocator.dupe(u8, spec);
        errdefer allocator.free(spec_copy);
        const src_copy = try allocator.dupe(u8, file_name);
        errdefer allocator.free(src_copy);

        try deps.append(allocator, .{
            .name = name_copy,
            .spec = spec_copy,
            .source_file = src_copy,
        });
    }
}

fn parseJsonDependencies(allocator: std.mem.Allocator, file_name: []const u8, content: []const u8, deps: *std.ArrayList(DependencyLine)) !void {
    var in_dependencies = false;
    var brace_depth: usize = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');

    while (lines.next()) |line| {
        const no_comment = stripInlineComment(line);
        const trimmed = std.mem.trim(u8, no_comment, " \t\r");
        if (trimmed.len == 0) continue;

        if (!in_dependencies and std.mem.indexOf(u8, trimmed, "\"dependencies\"") != null and std.mem.indexOfScalar(u8, trimmed, '{') != null) {
            in_dependencies = true;
            brace_depth = 1;
            continue;
        }

        if (!in_dependencies) continue;

        for (trimmed) |c| {
            if (c == '{') brace_depth += 1;
            if (c == '}' and brace_depth > 0) brace_depth -= 1;
        }
        if (brace_depth == 0) {
            in_dependencies = false;
            continue;
        }

        const colon_pos = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
        const raw_name = trimQuotes(trimmed[0..colon_pos]);
        const raw_spec = trimQuotes(trimmed[colon_pos + 1 ..]);
        if (raw_name.len == 0 or raw_spec.len == 0 or raw_spec[0] == '{') continue;

        const name_copy = try allocator.dupe(u8, raw_name);
        errdefer allocator.free(name_copy);
        const spec_copy = try allocator.dupe(u8, raw_spec);
        errdefer allocator.free(spec_copy);
        const src_copy = try allocator.dupe(u8, file_name);
        errdefer allocator.free(src_copy);

        try deps.append(allocator, .{
            .name = name_copy,
            .spec = spec_copy,
            .source_file = src_copy,
        });
    }
}

fn collectProjectDependencies(allocator: std.mem.Allocator) !std.ArrayList(DependencyLine) {
    var deps = std.ArrayList(DependencyLine).empty;
    errdefer {
        for (deps.items) |dep| dep.deinit(allocator);
        deps.deinit(allocator);
    }

    const files = [_][]const u8{
        "home.toml",
        "couch.toml",
        "couch.jsonc",
        "couch.json",
        "home.json",
        "package.jsonc",
        "package.json",
    };

    for (files) |file_name| {
        const content = Io.Dir.cwd().readFileAlloc(g_io, file_name, allocator, std.Io.Limit.limited(1024 * 1024)) catch continue;
        defer allocator.free(content);

        if (std.mem.endsWith(u8, file_name, ".toml")) {
            try parseTomlDependencies(allocator, file_name, content, &deps);
        } else {
            try parseJsonDependencies(allocator, file_name, content, &deps);
        }
    }

    return deps;
}

fn pkgWhy(allocator: std.mem.Allocator, name: []const u8) !void {
    const name_z = try home_rt.dupeZ(allocator, u8, name);
    defer allocator.free(name_z);
    if (try runPantryPassthrough(allocator, "why", &.{name_z})) return;

    var deps = try collectProjectDependencies(allocator);
    defer {
        for (deps.items) |dep| dep.deinit(allocator);
        deps.deinit(allocator);
    }

    for (deps.items) |dep| {
        if (std.mem.eql(u8, dep.name, name)) {
            std.debug.print("{s}{s}{s} is a direct dependency.\n", .{ Color.Green.code(), name, Color.Reset.code() });
            std.debug.print("  required: {s}\n", .{dep.spec});
            std.debug.print("  listed in: {s}\n", .{dep.source_file});
            return;
        }
    }

    std.debug.print("{s}{s}{s} is not listed as a direct dependency.\n", .{ Color.Yellow.code(), name, Color.Reset.code() });
    std.debug.print("Transitive tracing will use lockfile edges once the Pantry-backed resolver writes them.\n", .{});
}

fn specLooksPinned(spec: []const u8) bool {
    if (spec.len == 0) return false;
    if (std.mem.indexOf(u8, spec, "git") != null) return true;
    if (std.mem.indexOf(u8, spec, "url") != null) return true;
    if (std.mem.startsWith(u8, spec, "workspace:")) return true;
    if (std.mem.startsWith(u8, spec, "path:")) return true;
    if (std.mem.startsWith(u8, spec, "file:")) return true;
    if (spec[0] == '^' or spec[0] == '~' or spec[0] == '>' or spec[0] == '<') return false;
    var dots: usize = 0;
    for (spec) |c| {
        if (c == '.') dots += 1;
        if (!(std.ascii.isDigit(c) or c == '.' or c == '-' or c == '+')) return false;
    }
    return dots >= 2;
}

fn pkgOutdated(allocator: std.mem.Allocator) !void {
    if (try runPantryPassthrough(allocator, "outdated", &.{})) return;

    var deps = try collectProjectDependencies(allocator);
    defer {
        for (deps.items) |dep| dep.deinit(allocator);
        deps.deinit(allocator);
    }

    if (deps.items.len == 0) {
        std.debug.print("{s}No dependencies found.{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        return;
    }

    std.debug.print("{s}Dependency update candidates{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });
    std.debug.print("{s:<28} {s:<18} {s:<12} {s}\n", .{ "Package", "Current", "Status", "File" });
    std.debug.print("{s:<28} {s:<18} {s:<12} {s}\n", .{ "-------", "-------", "------", "----" });

    for (deps.items) |dep| {
        const status = if (specLooksPinned(dep.spec)) "pinned" else "range";
        std.debug.print("{s:<28} {s:<18} {s:<12} {s}\n", .{ dep.name, dep.spec, status, dep.source_file });
    }

    std.debug.print("\nRegistry-backed latest-version checks are the next resolver step; this command now gives the stable local view.\n", .{});
}

fn detectPackageName(allocator: std.mem.Allocator) ![]const u8 {
    const files = [_][]const u8{ "home.toml", "couch.toml", "package.jsonc", "package.json" };
    for (files) |file_name| {
        const content = Io.Dir.cwd().readFileAlloc(g_io, file_name, allocator, std.Io.Limit.limited(1024 * 1024)) catch continue;
        defer allocator.free(content);

        var in_package = std.mem.endsWith(u8, file_name, ".json") or std.mem.endsWith(u8, file_name, ".jsonc");
        var lines = std.mem.splitScalar(u8, content, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, stripInlineComment(line), " \t\r,");
            if (trimmed.len == 0) continue;
            if (trimmed[0] == '[') {
                in_package = std.mem.eql(u8, trimmed, "[package]");
                continue;
            }
            if (!in_package) continue;

            if (std.mem.startsWith(u8, trimmed, "name")) {
                const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
                return try allocator.dupe(u8, trimQuotes(trimmed[eq + 1 ..]));
            }
            if (std.mem.startsWith(u8, trimmed, "\"name\"")) {
                const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse continue;
                return try allocator.dupe(u8, trimQuotes(trimmed[colon + 1 ..]));
            }
        }
    }

    return try allocator.dupe(u8, "home-package");
}

fn isHomeSourceFile(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".home") or std.mem.endsWith(u8, path, ".hm");
}

fn startsDeclaration(trimmed: []const u8) bool {
    const public = if (std.mem.startsWith(u8, trimmed, "pub ")) trimmed[4..] else trimmed;
    return std.mem.startsWith(u8, public, "fn ") or
        std.mem.startsWith(u8, public, "struct ") or
        std.mem.startsWith(u8, public, "enum ") or
        std.mem.startsWith(u8, public, "trait ") or
        std.mem.startsWith(u8, public, "type ") or
        std.mem.startsWith(u8, public, "const ");
}

fn normalizeDeclarationLine(line: []const u8) []const u8 {
    var text = std.mem.trim(u8, stripInlineComment(line), " \t\r");
    if (std.mem.startsWith(u8, text, "pub ")) text = text[4..];

    if (std.mem.indexOfScalar(u8, text, '{')) |brace| {
        text = std.mem.trim(u8, text[0..brace], " \t\r");
    } else if (std.mem.indexOfScalar(u8, text, '=')) |eq| {
        if (std.mem.startsWith(u8, text, "const ") or std.mem.startsWith(u8, text, "type ")) {
            text = std.mem.trim(u8, text[0..eq], " \t\r");
        }
    }

    return text;
}

fn emitDeclarationsFromSource(allocator: std.mem.Allocator, source_path: []const u8, source: []const u8, output: *std.ArrayList(u8)) !usize {
    var count: usize = 0;
    var wrote_source_header = false;
    var lines = std.mem.splitScalar(u8, source, '\n');

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') continue;

        const decl = normalizeDeclarationLine(line);
        if (!startsDeclaration(decl)) continue;

        if (!wrote_source_header) {
            try appendFmt(output, allocator, "\n// {s}\n", .{source_path});
            wrote_source_header = true;
        }

        try appendFmt(output, allocator, "export {s}\n", .{decl});
        count += 1;
    }

    return count;
}

fn collectDeclarationsFromDir(allocator: std.mem.Allocator, dir_path: []const u8, output: *std.ArrayList(u8)) !usize {
    var count: usize = 0;
    var dir = Io.Dir.cwd().openDir(g_io, dir_path, .{ .iterate = true }) catch |err| {
        if (err == error.FileNotFound) return 0;
        return err;
    };
    defer dir.close(g_io);

    var iter = dir.iterate();
    while (try iter.next(g_io)) |entry| {
        if (entry.kind == .file) {
            if (!isHomeSourceFile(entry.name)) continue;
            const path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            defer allocator.free(path);
            const source = try Io.Dir.cwd().readFileAlloc(g_io, path, allocator, std.Io.Limit.limited(4 * 1024 * 1024));
            defer allocator.free(source);
            count += try emitDeclarationsFromSource(allocator, path, source, output);
        } else if (entry.kind == .directory) {
            if (std.mem.eql(u8, entry.name, ".home") or std.mem.eql(u8, entry.name, ".git") or std.mem.eql(u8, entry.name, "zig-cache") or std.mem.eql(u8, entry.name, "zig-out")) {
                continue;
            }
            const subdir = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
            defer allocator.free(subdir);
            count += try collectDeclarationsFromDir(allocator, subdir, output);
        }
    }

    return count;
}

const DeclarationRender = struct {
    content: []u8,
    count: usize,

    fn deinit(self: DeclarationRender, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

fn validateDeclPackageName(name: []const u8) !void {
    if (name.len == 0) return error.InvalidPackageName;
    for (name) |c| {
        if (c == '\\' or c == 0 or c < 0x20 or c == 0x7f) return error.InvalidPackageName;
    }
    var slash_count: usize = 0;
    var seg_it = std.mem.splitScalar(u8, name, '/');
    var seg_idx: usize = 0;
    while (seg_it.next()) |seg| : (seg_idx += 1) {
        if (seg_idx > 0) slash_count += 1;
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
            return error.InvalidPackageName;
        }
        if (seg_idx == 0 and slash_count == 0 and std.mem.indexOfScalar(u8, name, '/') != null) {
            if (seg[0] != '@' or seg.len < 2) return error.InvalidPackageName;
        }
    }
    if (slash_count > 1) return error.InvalidPackageName;
}

fn renderPackageDeclarations(allocator: std.mem.Allocator, package_name: []const u8, src_dir: []const u8) !DeclarationRender {
    var output = std.ArrayList(u8).empty;
    errdefer output.deinit(allocator);

    const escaped_pkg = try std.json.Stringify.valueAlloc(allocator, package_name, .{});
    defer allocator.free(escaped_pkg);

    try appendFmt(&output, allocator,
        \\// Generated by `home pkg declarations`.
        \\// This is Home API metadata, not a TypeScript .d.ts file.
        \\
        \\declare package {s}
        \\
    , .{escaped_pkg});

    const count = try collectDeclarationsFromDir(allocator, src_dir, &output);
    return .{
        .content = try output.toOwnedSlice(allocator),
        .count = count,
    };
}

fn pkgDeclarations(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    var src_dir: []const u8 = "src";
    var out_path: ?[]const u8 = null;
    var check_only = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if ((std.mem.eql(u8, args[i], "--src") or std.mem.eql(u8, args[i], "-s")) and i + 1 < args.len) {
            i += 1;
            src_dir = args[i];
        } else if ((std.mem.eql(u8, args[i], "--out") or std.mem.eql(u8, args[i], "-o")) and i + 1 < args.len) {
            i += 1;
            out_path = args[i];
        } else if (std.mem.eql(u8, args[i], "--check")) {
            check_only = true;
        }
    }

    const package_name = try detectPackageName(allocator);
    defer allocator.free(package_name);
    validateDeclPackageName(package_name) catch {
        std.debug.print("{s}Error:{s} Invalid package name '{s}' for declarations output\n", .{
            Color.Red.code(), Color.Reset.code(), package_name,
        });
        return error.InvalidPackageName;
    };

    const generated_path = if (out_path) |path|
        try allocator.dupe(u8, path)
    else
        try std.fmt.allocPrint(allocator, ".home/declarations/{s}.d.hm", .{package_name});
    defer allocator.free(generated_path);

    if (std.fs.path.dirname(generated_path)) |parent_dir| {
        try Io.Dir.cwd().createDirPath(g_io, parent_dir);
    }

    const rendered = try renderPackageDeclarations(allocator, package_name, src_dir);
    defer rendered.deinit(allocator);

    if (check_only) {
        const current = Io.Dir.cwd().readFileAlloc(g_io, generated_path, allocator, std.Io.Limit.limited(16 * 1024 * 1024)) catch |err| {
            std.debug.print("{s}Error:{s} declaration file is missing or unreadable: {s} ({})\n", .{ Color.Red.code(), Color.Reset.code(), generated_path, err });
            std.process.exit(1);
        };
        defer allocator.free(current);

        if (!std.mem.eql(u8, current, rendered.content)) {
            std.debug.print("{s}Error:{s} declarations are out of date: {s}\n", .{ Color.Red.code(), Color.Reset.code(), generated_path });
            std.debug.print("Run `home pkg declarations` to refresh them.\n", .{});
            std.process.exit(1);
        }

        std.debug.print("{s}✓{s} Declarations are current ({d} declarations)\n", .{ Color.Green.code(), Color.Reset.code(), rendered.count });
        return;
    }

    const file = try Io.Dir.cwd().createFile(g_io, generated_path, .{});
    defer file.close(g_io);
    try file.writeStreamingAll(g_io, rendered.content);

    std.debug.print("{s}✓{s} Wrote {s} ({d} declarations)\n", .{ Color.Green.code(), Color.Reset.code(), generated_path, rendered.count });
}

fn extractNameFromUrl(url: []const u8) []const u8 {
    // Extract name from URL: https://example.com/package.tar.gz -> package
    var name = url;

    // Remove protocol
    if (std.mem.indexOf(u8, url, "://")) |idx| {
        name = url[idx + 3 ..];
    }

    // Get last path segment
    if (std.mem.lastIndexOf(u8, name, "/")) |idx| {
        name = name[idx + 1 ..];
    }

    // Remove file extension
    if (std.mem.lastIndexOf(u8, name, ".")) |idx| {
        name = name[0..idx];
    }

    return name;
}

fn extractRepoName(repo: []const u8) []const u8 {
    // Extract repo name from user/repo -> repo
    if (std.mem.lastIndexOf(u8, repo, "/")) |idx| {
        var name = repo[idx + 1 ..];

        // Remove .git suffix if present
        if (std.mem.endsWith(u8, name, ".git")) {
            name = name[0 .. name.len - 4];
        }

        return name;
    }

    return repo;
}

fn pkgTree(allocator: std.mem.Allocator) !void {
    if (try runPantryPassthrough(allocator, "tree", &.{})) return;

    std.debug.print("{s}Dependency Tree:{s}\n", .{ Color.Blue.code(), Color.Reset.code() });

    // Check for home.lock
    const lock_exists = blk: {
        Io.Dir.cwd().access(g_io, "home.lock", .{}) catch {
            break :blk false;
        };
        break :blk true;
    };

    if (!lock_exists) {
        std.debug.print("{s}Error:{s} No home.lock found. Run 'home pkg install' first.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    }

    // Simple tree display (full implementation would parse home.lock)
    std.debug.print("\n📦 my-home-project@0.1.0\n", .{});
    std.debug.print("└── (Use 'home pkg install' to generate dependency tree)\n\n", .{});

    std.debug.print("{s}Tip:{s} Full tree visualization coming soon!\n", .{ Color.Cyan.code(), Color.Reset.code() });
}

fn pkgRun(allocator: std.mem.Allocator, script_name: []const u8) !void {
    std.debug.print("{s}Running script:{s} {s}\n\n", .{ Color.Blue.code(), Color.Reset.code(), script_name });

    // Check for home.toml
    const toml_exists = blk: {
        Io.Dir.cwd().access(g_io, "home.toml", .{}) catch {
            break :blk false;
        };
        break :blk true;
    };

    if (!toml_exists) {
        std.debug.print("{s}Error:{s} No home.toml found.\n", .{ Color.Red.code(), Color.Reset.code() });
        std.process.exit(1);
    }

    // Parse home.toml and look for [scripts] section
    const toml_content = try Io.Dir.cwd().readFileAlloc(g_io, "home.toml", allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(toml_content);

    var scripts = try parseTomlScripts(allocator, toml_content);
    defer {
        for (scripts.items) |script| {
            allocator.free(script.name);
            allocator.free(script.command);
        }
        scripts.deinit(allocator);
    }

    // Look for the requested script
    for (scripts.items) |script| {
        if (std.mem.eql(u8, script.name, script_name)) {
            std.debug.print("🚀 {s}\n", .{script.command});
            // Execute the command
            var child = try std.process.spawn(g_io, .{ .argv = &[_][]const u8{ "sh", "-c", script.command } });
            const term = try child.wait(g_io);
            switch (term) {
                .exited => |code| {
                    if (code != 0) {
                        std.process.exit(code);
                    }
                },
                else => std.process.exit(1),
            }
            return;
        }
    }

    // Script not found
    std.debug.print("{s}Error:{s} Script '{s}' not found in home.toml\n", .{ Color.Red.code(), Color.Reset.code(), script_name });
    std.debug.print("\nDefine it in home.toml:\n", .{});
    std.debug.print("[scripts]\n{s} = \"your command here\"\n", .{script_name});
    std.process.exit(1);
}

fn pkgScripts(allocator: std.mem.Allocator) !void {
    std.debug.print("{s}Available scripts:{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    // Check for home.toml
    const toml_exists = blk: {
        Io.Dir.cwd().access(g_io, "home.toml", .{}) catch {
            break :blk false;
        };
        break :blk true;
    };

    if (!toml_exists) {
        std.debug.print("{s}No home.toml found.{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("\n{s}Tip:{s} Create a home.toml file with a [scripts] section\n", .{ Color.Cyan.code(), Color.Reset.code() });
        return;
    }

    // Parse home.toml for actual scripts
    const toml_content = try Io.Dir.cwd().readFileAlloc(g_io, "home.toml", allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(toml_content);

    var scripts = try parseTomlScripts(allocator, toml_content);
    defer {
        for (scripts.items) |script| {
            allocator.free(script.name);
            allocator.free(script.command);
        }
        scripts.deinit(allocator);
    }

    if (scripts.items.len == 0) {
        std.debug.print("{s}No scripts found in home.toml{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("\n{s}Tip:{s} Add scripts to home.toml:\n", .{ Color.Cyan.code(), Color.Reset.code() });
        std.debug.print("[scripts]\ndev = \"home run src/main.home --watch\"\n", .{});
    } else {
        for (scripts.items) |script| {
            std.debug.print("  {s}{s}{s}      {s}\n", .{ Color.Green.code(), script.name, Color.Reset.code(), script.command });
        }
    }
}

/// Login to package registry
fn pkgLogin(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    std.debug.print("{s}Login to Home Package Registry{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    // Parse optional arguments
    var registry: ?[]const u8 = null;
    var username: ?[]const u8 = null;
    var token: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--registry") and i + 1 < args.len) {
            registry = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--username") and i + 1 < args.len) {
            username = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--token") and i + 1 < args.len) {
            token = args[i + 1];
            i += 1;
        }
    }

    // Check for token in environment variable (cross-platform via g_environ_map)
    if (token == null) {
        if (g_environ_map) |em| {
            if (em.get("HOME_TOKEN")) |env_token| {
                token = env_token;
                std.debug.print("{s}Using token from HOME_TOKEN environment variable{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
            } else if (em.get("ION_TOKEN")) |env_token| {
                token = env_token;
                std.debug.print("{s}Using token from ION_TOKEN environment variable{s}\n", .{ Color.Cyan.code(), Color.Reset.code() });
            }
        }
    }

    var pm = PackageManager.init(allocator, g_io) catch {
        // If no project, still allow login (global auth)
        var auth_manager = try allocator.create(AuthManager);
        defer allocator.destroy(auth_manager);

        auth_manager.* = try AuthManager.init(allocator, PackageManager.DEFAULT_REGISTRY);
        defer auth_manager.deinit();

        try auth_manager.login(registry, username, token);
        return;
    };
    defer pm.deinit();

    try pm.login(registry, username, token);
}

/// Logout from package registry
fn pkgLogout(allocator: std.mem.Allocator, args: []const [:0]const u8) !void {
    std.debug.print("{s}Logout from Home Package Registry{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    var registry: ?[]const u8 = null;

    if (args.len > 0 and std.mem.eql(u8, args[0], "--registry") and args.len > 1) {
        registry = args[1];
    }

    var pm = PackageManager.init(allocator, g_io) catch {
        // If no project, still allow logout (global auth)
        var auth_manager = try allocator.create(AuthManager);
        defer allocator.destroy(auth_manager);

        auth_manager.* = try AuthManager.init(allocator, PackageManager.DEFAULT_REGISTRY);
        defer auth_manager.deinit();

        try auth_manager.logout(registry);
        return;
    };
    defer pm.deinit();

    try pm.logout(registry);
}

/// Show authenticated user
fn pkgWhoami(allocator: std.mem.Allocator) !void {
    var pm = PackageManager.init(allocator, g_io) catch {
        // If no project, check global auth
        var auth_manager = try allocator.create(AuthManager);
        defer allocator.destroy(auth_manager);

        auth_manager.* = try AuthManager.init(allocator, PackageManager.DEFAULT_REGISTRY);
        defer auth_manager.deinit();

        const registries = try auth_manager.listAuthenticated();
        defer {
            for (registries) |reg| {
                allocator.free(reg);
            }
            allocator.free(registries);
        }

        if (registries.len == 0) {
            std.debug.print("{s}Not logged in to any registry{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
            std.debug.print("\nRun {s}home pkg login{s} to authenticate\n", .{ Color.Cyan.code(), Color.Reset.code() });
            return;
        }

        std.debug.print("{s}Authenticated Registries:{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });
        for (registries) |reg| {
            if (auth_manager.getToken(reg)) |token| {
                const username_str = if (token.username) |u| u else "<token auth>";
                std.debug.print("  {s}●{s} {s}\n", .{ Color.Green.code(), Color.Reset.code(), reg });
                std.debug.print("    User: {s}\n", .{username_str});

                if (token.isExpired()) {
                    std.debug.print("    {s}Status: EXPIRED{s}\n", .{ Color.Red.code(), Color.Reset.code() });
                } else {
                    std.debug.print("    {s}Status: Active{s}\n", .{ Color.Green.code(), Color.Reset.code() });
                }
            }
        }

        return;
    };
    defer pm.deinit();

    // With project context
    const default_auth = pm.isAuthenticated(null);

    if (!default_auth) {
        std.debug.print("{s}Not logged in to default registry{s}\n", .{ Color.Yellow.code(), Color.Reset.code() });
        std.debug.print("Registry: {s}\n", .{pm.registry_url});
        std.debug.print("\nRun {s}home pkg login{s} to authenticate\n", .{ Color.Cyan.code(), Color.Reset.code() });
        return;
    }

    const registries = try pm.listAuthenticatedRegistries();
    defer {
        for (registries) |reg| {
            allocator.free(reg);
        }
        allocator.free(registries);
    }

    std.debug.print("{s}Authenticated as:{s}\n\n", .{ Color.Blue.code(), Color.Reset.code() });

    for (registries) |reg| {
        if (pm.getAuthToken(reg)) |token| {
            const username_str = if (token.username) |u| u else "<token auth>";
            const is_default = std.mem.eql(u8, reg, pm.registry_url);

            if (is_default) {
                std.debug.print("  {s}●{s} {s} {s}(default){s}\n", .{ Color.Green.code(), Color.Reset.code(), reg, Color.Cyan.code(), Color.Reset.code() });
            } else {
                std.debug.print("  {s}●{s} {s}\n", .{ Color.Green.code(), Color.Reset.code(), reg });
            }

            std.debug.print("    User: {s}\n", .{username_str});

            if (token.isExpired()) {
                std.debug.print("    {s}Status: EXPIRED - please login again{s}\n", .{ Color.Red.code(), Color.Reset.code() });
            } else {
                std.debug.print("    {s}Status: Active{s}\n", .{ Color.Green.code(), Color.Reset.code() });
            }
        }
    }
}

/// Apply an ad-hoc code signature to a freshly-built macOS arm64 binary.
/// Apple Silicon's kernel refuses to execute unsigned arm64 binaries; an
/// ad-hoc signature (no developer cert) is enough to satisfy that check.
fn adhocCodesign(_: std.mem.Allocator, path: []const u8) !void {
    if (builtin.os.tag != .macos) return;

    var child = try std.process.spawn(g_io, .{
        .argv = &.{ "codesign", "--sign", "-", "--force", "--", path },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(g_io);
    switch (term) {
        .exited => |code| if (code != 0) return error.CodesignFailed,
        else => return error.CodesignFailed,
    }
}
