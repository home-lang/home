const std = @import("std");
const codegen = @import("codegen");

pub const EmitMode = enum {
    exe,
    obj,
    @"asm",
};

pub const TrimMode = enum {
    auto,
    aggressive,
    off,
};

pub const ExplainMode = enum {
    none,
    text,
    json,
};

pub const EvalMode = enum {
    auto,
    allow,
    disabled,
};

pub const OptLevel = enum {
    O0,
    O1,
    O2,
    O3,
    Os,
    Oz,
};

pub const max_keep_features: usize = 16;

pub const Options = struct {
    entrypoint: []const u8,
    output_path: ?[]const u8 = null,
    outdir: ?[]const u8 = null,
    target: ?[]const u8 = null,
    format: []const u8 = "esm",
    sourcemap: ?[]const u8 = null,
    emit: EmitMode = .exe,
    kernel_mode: bool = false,
    compile: bool = false,
    bytecode: bool = false,
    allow_type_errors: bool = false,
    aot: bool = false,
    no_aot: bool = false,
    pure_native: bool = false,
    trim: TrimMode = .off,
    trim_explicit: bool = false,
    trim_report: bool = false,
    keep_features: [max_keep_features][]const u8 = @splat(""),
    keep_count: usize = 0,
    explain: ExplainMode = .none,
    eval_mode: EvalMode = .auto,
    eval_explicit: bool = false,
    opt_level: OptLevel = .O2,
    lto: bool = true,
    windows_gui: bool = false,
    macos_app: bool = false,
    dump_ir: bool = false,
    emit_axioms: bool = false,
    axioms_path: ?[]const u8 = null,

    pub fn keepSlice(self: *const Options) []const []const u8 {
        return self.keep_features[0..self.keep_count];
    }
};

pub const ErrorKind = enum {
    missing_entrypoint,
    missing_value,
    empty_value,
    unknown_option,
    duplicate_entrypoint,
    unsupported_format,
    unsupported_target,
    unsupported_kernel_target,
    unsupported_sourcemap,
    unsupported_emit,
    unsupported_trim,
    unsupported_explain,
    unsupported_eval,
    unsupported_opt_level,
    output_path_conflicts_with_outdir,
    bytecode_requires_compile,
    trim_requires_compile,
    aot_conflicts_with_no_aot,
    pure_native_conflicts_with_eval,
    too_many_keep_features,
};

pub const ParseError = struct {
    kind: ErrorKind,
    argument: ?[]const u8 = null,
};

pub const ParseResult = union(enum) {
    ok: Options,
    err: ParseError,
};

pub const TypeCheckOutcome = enum {
    passed,
    fail,
    continue_by_request,
};

pub const CheckOptions = struct {
    target: []const u8,
    kernel_mode: bool = false,
    aot: bool = false,
    explain: ExplainMode = .text,
    emit_axioms: bool = false,
    axioms_path: ?[]const u8 = null,
};

pub const CheckErrorKind = enum {
    missing_path,
    duplicate_path,
    unknown_option,
    unsupported_explain,
    explain_requires_aot,
    kernel_conflicts_with_aot,
    empty_axioms_path,
    emit_axioms_conflicts_with_aot,
};

pub const CheckParseError = struct {
    kind: CheckErrorKind,
    argument: ?[]const u8 = null,
};

pub const CheckParseResult = union(enum) {
    ok: CheckOptions,
    err: CheckParseError,
};

pub fn parseCheck(args: []const [:0]const u8) CheckParseResult {
    var target: ?[]const u8 = null;
    var kernel_mode = false;
    var aot = false;
    var explain: ExplainMode = .text;
    var explain_explicit = false;
    var emit_axioms = false;
    var axioms_path: ?[]const u8 = null;
    var positional_only = false;

    for (args) |raw| {
        const arg: []const u8 = raw;
        if (!positional_only and std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        if (!positional_only and std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            if (std.mem.eql(u8, arg, "--kernel")) {
                kernel_mode = true;
            } else if (std.mem.eql(u8, arg, "--aot")) {
                aot = true;
            } else if (std.mem.eql(u8, arg, "--emit-axioms")) {
                emit_axioms = true;
            } else if (std.mem.startsWith(u8, arg, "--emit-axioms=")) {
                const value = arg["--emit-axioms=".len..];
                if (value.len == 0) {
                    return .{ .err = .{ .kind = .empty_axioms_path, .argument = arg } };
                }
                emit_axioms = true;
                axioms_path = value;
            } else if (std.mem.eql(u8, arg, "--explain") or
                std.mem.eql(u8, arg, "--explain-aot") or
                std.mem.eql(u8, arg, "--explain=text"))
            {
                explain = .text;
                explain_explicit = true;
            } else if (std.mem.eql(u8, arg, "--explain=json")) {
                explain = .json;
                explain_explicit = true;
            } else if (std.mem.startsWith(u8, arg, "--explain=")) {
                return .{ .err = .{ .kind = .unsupported_explain, .argument = arg } };
            } else {
                return .{ .err = .{ .kind = .unknown_option, .argument = arg } };
            }
            continue;
        }

        if (target != null) {
            return .{ .err = .{ .kind = .duplicate_path, .argument = arg } };
        }
        target = arg;
    }

    const path = target orelse return .{ .err = .{ .kind = .missing_path } };
    if (kernel_mode and aot) {
        return .{ .err = .{ .kind = .kernel_conflicts_with_aot } };
    }
    if (emit_axioms and aot) {
        return .{ .err = .{ .kind = .emit_axioms_conflicts_with_aot } };
    }
    if (explain_explicit and !aot) {
        return .{ .err = .{ .kind = .explain_requires_aot } };
    }

    return .{ .ok = .{
        .target = path,
        .kernel_mode = kernel_mode,
        .aot = aot,
        .explain = explain,
        .emit_axioms = emit_axioms,
        .axioms_path = axioms_path,
    } };
}

pub const VerifyFormat = enum {
    text,
    json,
};

pub const VerifyOptions = struct {
    target: []const u8,
    kernel_mode: bool = false,
    only_prefix: ?[]const u8 = null,
    format: VerifyFormat = .text,
    emit_axioms: bool = false,
    axioms_path: ?[]const u8 = null,
    recheck: bool = false,
    emit_cert: bool = false,
    cert_path: ?[]const u8 = null,
};

pub const VerifyErrorKind = enum {
    missing_path,
    duplicate_path,
    unknown_option,
    missing_only_value,
    empty_only_value,
    missing_format_value,
    unsupported_format,
    empty_axioms_path,
    empty_cert_path,
};

pub const VerifyParseError = struct {
    kind: VerifyErrorKind,
    argument: ?[]const u8 = null,
};

pub const VerifyParseResult = union(enum) {
    ok: VerifyOptions,
    err: VerifyParseError,
};

pub fn parseVerify(args: []const [:0]const u8) VerifyParseResult {
    var target: ?[]const u8 = null;
    var kernel_mode = false;
    var only_prefix: ?[]const u8 = null;
    var format: VerifyFormat = .text;
    var emit_axioms = false;
    var axioms_path: ?[]const u8 = null;
    var recheck = false;
    var emit_cert = false;
    var cert_path: ?[]const u8 = null;
    var positional_only = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!positional_only and std.mem.eql(u8, arg, "--")) {
            positional_only = true;
            continue;
        }
        if (!positional_only and std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            if (std.mem.eql(u8, arg, "--kernel")) {
                kernel_mode = true;
            } else if (std.mem.eql(u8, arg, "--only")) {
                if (i + 1 >= args.len) {
                    return .{ .err = .{ .kind = .missing_only_value, .argument = arg } };
                }
                i += 1;
                if (args[i].len == 0) {
                    return .{ .err = .{ .kind = .empty_only_value, .argument = arg } };
                }
                only_prefix = args[i];
            } else if (std.mem.startsWith(u8, arg, "--only=")) {
                const value = arg["--only=".len..];
                if (value.len == 0) {
                    return .{ .err = .{ .kind = .empty_only_value, .argument = arg } };
                }
                only_prefix = value;
            } else if (std.mem.eql(u8, arg, "--json") or std.mem.eql(u8, arg, "--format=json")) {
                format = .json;
            } else if (std.mem.eql(u8, arg, "--format=text")) {
                format = .text;
            } else if (std.mem.eql(u8, arg, "--format")) {
                if (i + 1 >= args.len) {
                    return .{ .err = .{ .kind = .missing_format_value, .argument = arg } };
                }
                i += 1;
                if (std.mem.eql(u8, args[i], "text")) {
                    format = .text;
                } else if (std.mem.eql(u8, args[i], "json")) {
                    format = .json;
                } else {
                    return .{ .err = .{ .kind = .unsupported_format, .argument = args[i] } };
                }
            } else if (std.mem.startsWith(u8, arg, "--format=")) {
                return .{ .err = .{ .kind = .unsupported_format, .argument = arg["--format=".len..] } };
            } else if (std.mem.eql(u8, arg, "--emit-axioms")) {
                emit_axioms = true;
            } else if (std.mem.startsWith(u8, arg, "--emit-axioms=")) {
                const value = arg["--emit-axioms=".len..];
                if (value.len == 0) {
                    return .{ .err = .{ .kind = .empty_axioms_path, .argument = arg } };
                }
                emit_axioms = true;
                axioms_path = value;
            } else if (std.mem.eql(u8, arg, "--recheck")) {
                recheck = true;
            } else if (std.mem.eql(u8, arg, "--emit-cert")) {
                emit_cert = true;
                recheck = true;
            } else if (std.mem.startsWith(u8, arg, "--emit-cert=")) {
                const value = arg["--emit-cert=".len..];
                if (value.len == 0) {
                    return .{ .err = .{ .kind = .empty_cert_path, .argument = arg } };
                }
                emit_cert = true;
                recheck = true;
                cert_path = value;
            } else {
                return .{ .err = .{ .kind = .unknown_option, .argument = arg } };
            }
            continue;
        }

        if (target != null) {
            return .{ .err = .{ .kind = .duplicate_path, .argument = arg } };
        }
        target = arg;
    }

    const path = target orelse return .{ .err = .{ .kind = .missing_path } };
    return .{ .ok = .{
        .target = path,
        .kernel_mode = kernel_mode,
        .only_prefix = only_prefix,
        .format = format,
        .emit_axioms = emit_axioms,
        .axioms_path = axioms_path,
        .recheck = recheck,
        .emit_cert = emit_cert,
        .cert_path = cert_path,
    } };
}

pub fn checkPassed(had_parse_errors: bool, type_check_passed: bool) bool {
    return !had_parse_errors and type_check_passed;
}

pub fn typeCheckOutcome(options: Options, type_check_passed: bool) TypeCheckOutcome {
    if (type_check_passed) return .passed;
    return if (options.allow_type_errors) .continue_by_request else .fail;
}

pub fn isWindowsTargetTriple(value: []const u8) bool {
    const triples = [_][]const u8{
        "x86_64-windows",
        "x86_64-windows-msvc",
        "x86_64-windows-gnu",
        "x86_64-pc-windows-msvc",
        "x86_64-pc-windows-gnu",
        "aarch64-windows",
        "aarch64-windows-msvc",
        "aarch64-windows-gnu",
        "arm64-windows",
        "arm64-windows-msvc",
    };
    for (triples) |t| {
        if (std.mem.eql(u8, value, t)) return true;
    }
    return false;
}

fn parseTrimMode(value: []const u8) ?TrimMode {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "aggressive")) return .aggressive;
    if (std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "none")) return .off;
    return null;
}

fn parseExplainMode(value: []const u8) ?ExplainMode {
    if (std.mem.eql(u8, value, "text")) return .text;
    if (std.mem.eql(u8, value, "json")) return .json;
    if (std.mem.eql(u8, value, "none") or std.mem.eql(u8, value, "off")) return .none;
    return null;
}

fn parseEvalMode(value: []const u8) ?EvalMode {
    if (std.mem.eql(u8, value, "auto")) return .auto;
    if (std.mem.eql(u8, value, "allow")) return .allow;
    if (std.mem.eql(u8, value, "disabled") or std.mem.eql(u8, value, "off") or std.mem.eql(u8, value, "none")) return .disabled;
    return null;
}

fn parseOptLevel(value: []const u8) ?OptLevel {
    if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "O0")) return .O0;
    if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "O1")) return .O1;
    if (std.mem.eql(u8, value, "2") or std.mem.eql(u8, value, "O2")) return .O2;
    if (std.mem.eql(u8, value, "3") or std.mem.eql(u8, value, "O3")) return .O3;
    if (std.mem.eql(u8, value, "s") or std.mem.eql(u8, value, "Os")) return .Os;
    if (std.mem.eql(u8, value, "z") or std.mem.eql(u8, value, "Oz")) return .Oz;
    return null;
}

/// Parse options for `home compile <entry> [options]` (implies `--compile --aot` unless `--no-aot` is passed).
pub fn parseCompile(args: []const [:0]const u8) ParseResult {
    return parseImpl(args, true);
}

pub fn parse(args: []const [:0]const u8) ParseResult {
    return parseImpl(args, false);
}

fn parseImpl(args: []const [:0]const u8, default_compile_aot: bool) ParseResult {
    var entrypoint: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var outdir: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var format: []const u8 = "esm";
    var sourcemap: ?[]const u8 = null;
    var emit_raw: ?[]const u8 = null;
    var kernel_mode = false;
    var compile = default_compile_aot;
    var bytecode = false;
    var allow_type_errors = false;
    var aot = default_compile_aot;
    var aot_explicit = false;
    var no_aot = false;
    var pure_native = false;
    var trim: TrimMode = if (default_compile_aot) .auto else .off;
    var trim_explicit = false;
    var trim_report = false;
    var keep_features: [max_keep_features][]const u8 = @splat("");
    var keep_count: usize = 0;
    var explain: ExplainMode = .none;
    var eval_mode: EvalMode = .auto;
    var eval_explicit = false;
    var opt_level: OptLevel = .O2;
    var lto = true;
    var windows_gui = false;
    var macos_app = false;
    var dump_ir = false;
    var emit_axioms = false;
    var axioms_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--kernel")) {
            kernel_mode = true;
        } else if (std.mem.eql(u8, arg, "--compile")) {
            compile = true;
        } else if (std.mem.eql(u8, arg, "--bytecode")) {
            bytecode = true;
        } else if (std.mem.eql(u8, arg, "--allow-type-errors")) {
            allow_type_errors = true;
        } else if (std.mem.eql(u8, arg, "--aot")) {
            aot = true;
            aot_explicit = true;
        } else if (std.mem.eql(u8, arg, "--no-aot")) {
            aot = false;
            no_aot = true;
        } else if (std.mem.eql(u8, arg, "--pure-native") or std.mem.eql(u8, arg, "--no-runtime")) {
            pure_native = true;
            aot = true;
            compile = true;
        } else if (std.mem.eql(u8, arg, "--trim")) {
            trim = .auto;
            trim_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--trim=")) {
            const value = arg["--trim=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--trim" } };
            trim = parseTrimMode(value) orelse return .{ .err = .{ .kind = .unsupported_trim, .argument = value } };
            trim_explicit = true;
        } else if (std.mem.eql(u8, arg, "--trim-report")) {
            trim_report = true;
            trim_explicit = true;
            if (trim == .off) trim = .auto;
        } else if (std.mem.eql(u8, arg, "--keep")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            if (keep_count >= max_keep_features) return .{ .err = .{ .kind = .too_many_keep_features, .argument = args[i] } };
            keep_features[keep_count] = args[i];
            keep_count += 1;
        } else if (std.mem.startsWith(u8, arg, "--keep=")) {
            const value = arg["--keep=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--keep" } };
            if (keep_count >= max_keep_features) return .{ .err = .{ .kind = .too_many_keep_features, .argument = value } };
            keep_features[keep_count] = value;
            keep_count += 1;
        } else if (std.mem.eql(u8, arg, "--explain") or std.mem.eql(u8, arg, "--explain-aot")) {
            explain = .text;
        } else if (std.mem.startsWith(u8, arg, "--explain=")) {
            const value = arg["--explain=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--explain" } };
            explain = parseExplainMode(value) orelse return .{ .err = .{ .kind = .unsupported_explain, .argument = value } };
        } else if (std.mem.eql(u8, arg, "--no-eval")) {
            eval_mode = .disabled;
            eval_explicit = true;
        } else if (std.mem.startsWith(u8, arg, "--eval=")) {
            const value = arg["--eval=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--eval" } };
            eval_mode = parseEvalMode(value) orelse return .{ .err = .{ .kind = .unsupported_eval, .argument = value } };
            eval_explicit = true;
        } else if (std.mem.eql(u8, arg, "-O0") or std.mem.eql(u8, arg, "-O1") or
            std.mem.eql(u8, arg, "-O2") or std.mem.eql(u8, arg, "-O3") or
            std.mem.eql(u8, arg, "-Os") or std.mem.eql(u8, arg, "-Oz"))
        {
            opt_level = parseOptLevel(arg[1..]).?;
        } else if (std.mem.startsWith(u8, arg, "-O") and arg.len > 2) {
            return .{ .err = .{ .kind = .unsupported_opt_level, .argument = arg } };
        } else if (std.mem.eql(u8, arg, "--lto")) {
            lto = true;
        } else if (std.mem.eql(u8, arg, "--no-lto")) {
            lto = false;
        } else if (std.mem.eql(u8, arg, "--windows-gui")) {
            windows_gui = true;
        } else if (std.mem.eql(u8, arg, "--macos-app")) {
            macos_app = true;
        } else if (std.mem.eql(u8, arg, "--dump-ir")) {
            dump_ir = true;
        } else if (std.mem.eql(u8, arg, "--emit-axioms")) {
            emit_axioms = true;
        } else if (std.mem.startsWith(u8, arg, "--emit-axioms=")) {
            const value = arg["--emit-axioms=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--emit-axioms" } };
            emit_axioms = true;
            axioms_path = value;
        } else if (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--outfile")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            output_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "--outfile=")) {
            const value = arg["--outfile=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--outfile" } };
            output_path = value;
        } else if (std.mem.startsWith(u8, arg, "-o") and arg.len > 2) {
            output_path = arg[2..];
        } else if (std.mem.eql(u8, arg, "--outdir")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            outdir = args[i];
        } else if (std.mem.startsWith(u8, arg, "--outdir=")) {
            const value = arg["--outdir=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--outdir" } };
            outdir = value;
        } else if (std.mem.eql(u8, arg, "--target")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            target = args[i];
        } else if (std.mem.startsWith(u8, arg, "--target=")) {
            const value = arg["--target=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--target" } };
            target = value;
        } else if (std.mem.eql(u8, arg, "--format")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            format = args[i];
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            format = arg["--format=".len..];
            if (format.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--format" } };
        } else if (std.mem.eql(u8, arg, "--sourcemap")) {
            sourcemap = "external";
        } else if (std.mem.startsWith(u8, arg, "--sourcemap=")) {
            const value = arg["--sourcemap=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--sourcemap" } };
            sourcemap = value;
        } else if (std.mem.eql(u8, arg, "--emit")) {
            if (i + 1 >= args.len) return .{ .err = .{ .kind = .missing_value, .argument = arg } };
            i += 1;
            if (args[i].len == 0) return .{ .err = .{ .kind = .empty_value, .argument = arg } };
            emit_raw = args[i];
        } else if (std.mem.startsWith(u8, arg, "--emit=")) {
            const value = arg["--emit=".len..];
            if (value.len == 0) return .{ .err = .{ .kind = .empty_value, .argument = "--emit" } };
            emit_raw = value;
        } else if (arg.len > 0 and arg[0] == '-') {
            return .{ .err = .{ .kind = .unknown_option, .argument = arg } };
        } else if (entrypoint != null) {
            return .{ .err = .{ .kind = .duplicate_entrypoint, .argument = arg } };
        } else {
            entrypoint = arg;
        }
    }

    if (entrypoint == null) return .{ .err = .{ .kind = .missing_entrypoint } };
    if (!std.mem.eql(u8, format, "esm") and !std.mem.eql(u8, format, "cjs") and !std.mem.eql(u8, format, "iife")) {
        return .{ .err = .{ .kind = .unsupported_format, .argument = format } };
    }
    if (target) |value| {
        if (kernel_mode) {
            if (codegen.KernelArch.parseTriple(value) == null) {
                return .{ .err = .{ .kind = .unsupported_kernel_target, .argument = value } };
            }
        } else if (!std.mem.eql(u8, value, "browser") and
            !std.mem.eql(u8, value, "bun") and
            !std.mem.eql(u8, value, "node") and
            codegen.NativeTarget.parse(value) == null and
            !isWindowsTargetTriple(value))
        {
            return .{ .err = .{ .kind = .unsupported_target, .argument = value } };
        }
    }
    if (sourcemap) |value| {
        if (!std.mem.eql(u8, value, "external") and
            !std.mem.eql(u8, value, "inline") and
            !std.mem.eql(u8, value, "linked") and
            !std.mem.eql(u8, value, "none"))
        {
            return .{ .err = .{ .kind = .unsupported_sourcemap, .argument = value } };
        }
    }
    var emit: EmitMode = if (kernel_mode) .@"asm" else .exe;
    if (emit_raw) |value| {
        if (std.mem.eql(u8, value, "exe")) {
            emit = .exe;
        } else if (std.mem.eql(u8, value, "obj") or std.mem.eql(u8, value, "object")) {
            emit = .obj;
        } else if (std.mem.eql(u8, value, "asm") or std.mem.eql(u8, value, "s")) {
            emit = .@"asm";
        } else {
            return .{ .err = .{ .kind = .unsupported_emit, .argument = value } };
        }
    }
    if (output_path != null and outdir != null) return .{ .err = .{ .kind = .output_path_conflicts_with_outdir } };
    if (bytecode and !compile) return .{ .err = .{ .kind = .bytecode_requires_compile, .argument = "--bytecode" } };
    if (trim_explicit and !compile) return .{ .err = .{ .kind = .trim_requires_compile, .argument = "--trim" } };
    if (aot_explicit and no_aot) return .{ .err = .{ .kind = .aot_conflicts_with_no_aot, .argument = "--no-aot" } };
    if (pure_native and eval_explicit and eval_mode == .allow) {
        return .{ .err = .{ .kind = .pure_native_conflicts_with_eval, .argument = "--eval=allow" } };
    }

    return .{ .ok = .{
        .entrypoint = entrypoint.?,
        .output_path = output_path,
        .outdir = outdir,
        .target = target,
        .format = format,
        .sourcemap = sourcemap,
        .emit = emit,
        .kernel_mode = kernel_mode,
        .compile = compile,
        .bytecode = bytecode,
        .allow_type_errors = allow_type_errors,
        .aot = aot,
        .no_aot = no_aot,
        .pure_native = pure_native,
        .trim = trim,
        .trim_explicit = trim_explicit,
        .trim_report = trim_report,
        .keep_features = keep_features,
        .keep_count = keep_count,
        .explain = explain,
        .eval_mode = eval_mode,
        .eval_explicit = eval_explicit,
        .opt_level = opt_level,
        .lto = lto,
        .windows_gui = windows_gui,
        .macos_app = macos_app,
        .dump_ir = dump_ir,
        .emit_axioms = emit_axioms,
        .axioms_path = axioms_path,
    } };
}

test "build options accept Bun compile flags and explicit type-error opt-out" {
    const args = [_][:0]const u8{
        "--compile",
        "--bytecode",
        "--allow-type-errors",
        "--format=esm",
        "/tmp/project/c.ts",
        "--outfile",
        "/tmp/project/compiled",
    };
    const options = switch (parse(&args)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(options.compile);
    try std.testing.expect(options.bytecode);
    try std.testing.expect(options.allow_type_errors);
    try std.testing.expectEqualStrings("/tmp/project/c.ts", options.entrypoint);
    try std.testing.expectEqualStrings("/tmp/project/compiled", options.output_path.?);
}

test "build options keep type errors fatal by default" {
    const args = [_][:0]const u8{"entry.home"};
    const options = switch (parse(&args)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(!options.allow_type_errors);
}

test "build options support --kernel --target=aarch64-freestanding --emit=asm|obj (#15, #583)" {
    const asm_args = [_][:0]const u8{ "--kernel", "--target=aarch64-freestanding", "kernel.home" };
    const asm_opts = switch (parse(&asm_args)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(asm_opts.kernel_mode);
    try std.testing.expectEqual(EmitMode.@"asm", asm_opts.emit);
    try std.testing.expectEqualStrings("aarch64-freestanding", asm_opts.target.?);

    const obj_args = [_][:0]const u8{ "--kernel", "--target=aarch64-freestanding", "--emit=obj", "kernel.home", "-o", "kernel.o" };
    const obj_opts = switch (parse(&obj_args)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(obj_opts.kernel_mode);
    try std.testing.expectEqual(EmitMode.obj, obj_opts.emit);
    try std.testing.expectEqualStrings("kernel.o", obj_opts.output_path.?);
}

test "build options retain output target and sourcemap validation" {
    const valid = [_][:0]const u8{ "./index.ts", "--target=browser", "--sourcemap=external", "--outdir=./out" };
    const options = switch (parse(&valid)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expectEqualStrings("./out", options.outdir.?);
    try std.testing.expectEqualStrings("browser", options.target.?);

    const invalid = [_][:0]const u8{ "entry.ts", "--outfile=app", "--outdir=dist" };
    switch (parse(&invalid)) {
        .err => |parse_error| try std.testing.expectEqual(.output_path_conflicts_with_outdir, parse_error.kind),
        .ok => return error.ExpectedBuildParseError,
    }
}

test "build options support compact output and separate format options" {
    const args = [_][:0]const u8{ "entry.ts", "-odist/app", "--format", "cjs", "--compile" };
    const options = switch (parse(&args)) {
        .ok => |value| value,
        .err => return error.ExpectedBuildOptions,
    };

    try std.testing.expectEqualStrings("entry.ts", options.entrypoint);
    try std.testing.expectEqualStrings("dist/app", options.output_path.?);
    try std.testing.expectEqualStrings("cjs", options.format);
}

test "build options reject malformed arguments" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        kind: ErrorKind,
    }{
        .{ .args = &.{ "entry.ts", "--outfile" }, .kind = .missing_value },
        .{ .args = &.{ "--wat", "entry.ts" }, .kind = .unknown_option },
        .{ .args = &.{ "one.ts", "two.ts" }, .kind = .duplicate_entrypoint },
        .{ .args = &.{ "--bytecode", "entry.ts" }, .kind = .bytecode_requires_compile },
        .{ .args = &.{ "entry.ts", "--sourcemap=wat" }, .kind = .unsupported_sourcemap },
    };

    for (cases) |case| {
        switch (parse(case.args)) {
            .err => |parse_error| try std.testing.expectEqual(case.kind, parse_error.kind),
            .ok => return error.ExpectedBuildParseError,
        }
    }
}

test "check rejects parse errors without an environment toggle" {
    try std.testing.expect(checkPassed(false, true));
    try std.testing.expect(!checkPassed(true, true));
    try std.testing.expect(!checkPassed(false, false));
}

test "build type errors are fatal unless explicitly allowed" {
    const strict = Options{ .entrypoint = "entry.home" };
    try std.testing.expectEqual(TypeCheckOutcome.passed, typeCheckOutcome(strict, true));
    try std.testing.expectEqual(TypeCheckOutcome.fail, typeCheckOutcome(strict, false));

    var permissive = strict;
    permissive.allow_type_errors = true;
    try std.testing.expectEqual(TypeCheckOutcome.continue_by_request, typeCheckOutcome(permissive, false));
}

test "build options support --emit=obj and reject invalid emit modes" {
    const obj_eq = [_][:0]const u8{ "app.home", "--emit=obj", "-o", "app.o" };
    const opts1 = switch (parse(&obj_eq)) {
        .ok => |v| v,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expectEqual(EmitMode.obj, opts1.emit);
    try std.testing.expectEqualStrings("app.o", opts1.output_path.?);

    const obj_sep = [_][:0]const u8{ "app.home", "--emit", "obj" };
    const opts2 = switch (parse(&obj_sep)) {
        .ok => |v| v,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expectEqual(EmitMode.obj, opts2.emit);

    const bad = [_][:0]const u8{ "app.home", "--emit=wat" };
    switch (parse(&bad)) {
        .err => |e| try std.testing.expectEqual(ErrorKind.unsupported_emit, e.kind),
        .ok => return error.ExpectedBuildParseError,
    }
}

test "build options accept native cross-compilation --target triples (#795)" {
    const triples = [_][:0]const u8{
        "x86_64-linux",
        "x86_64-linux-musl",
        "aarch64-linux-gnu",
        "x86_64-macos",
        "arm64-apple-darwin",
    };
    for (triples) |triple| {
        const args = [_][:0]const u8{ "app.home", "--target", triple };
        const opts = switch (parse(&args)) {
            .ok => |v| v,
            .err => return error.ExpectedBuildOptions,
        };
        try std.testing.expectEqualStrings(triple, opts.target.?);
    }

    const bad_target = [_][:0]const u8{ "app.home", "--target=mips64-plan9" };
    switch (parse(&bad_target)) {
        .err => |e| try std.testing.expectEqual(ErrorKind.unsupported_target, e.kind),
        .ok => return error.ExpectedBuildParseError,
    }
}

test "compile options enable AOT by default and accept full #1072 flag surface" {
    const args = [_][:0]const u8{
        "cli.ts",
        "-o",
        "dist/cli",
        "--trim=aggressive",
        "--trim-report",
        "--keep=sqlite",
        "--keep",
        "tls",
        "--explain=json",
        "--no-eval",
        "-O3",
        "--no-lto",
        "--windows-gui",
        "--target=x86_64-windows-msvc",
    };
    const opts = switch (parseCompile(&args)) {
        .ok => |v| v,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(opts.compile);
    try std.testing.expect(opts.aot);
    try std.testing.expect(!opts.no_aot);
    try std.testing.expectEqual(TrimMode.aggressive, opts.trim);
    try std.testing.expect(opts.trim_report);
    try std.testing.expectEqual(@as(usize, 2), opts.keepSlice().len);
    try std.testing.expectEqualStrings("sqlite", opts.keepSlice()[0]);
    try std.testing.expectEqualStrings("tls", opts.keepSlice()[1]);
    try std.testing.expectEqual(ExplainMode.json, opts.explain);
    try std.testing.expectEqual(EvalMode.disabled, opts.eval_mode);
    try std.testing.expectEqual(OptLevel.O3, opts.opt_level);
    try std.testing.expect(!opts.lto);
    try std.testing.expect(opts.windows_gui);
    try std.testing.expectEqualStrings("x86_64-windows-msvc", opts.target.?);
}

test "build/compile options reject conflicting AOT/trim/eval combinations (#1072)" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        kind: ErrorKind,
    }{
        .{ .args = &.{ "app.ts", "--trim" }, .kind = .trim_requires_compile },
        .{ .args = &.{ "app.ts", "--compile", "--aot", "--no-aot" }, .kind = .aot_conflicts_with_no_aot },
        .{ .args = &.{ "app.ts", "--pure-native", "--eval=allow" }, .kind = .pure_native_conflicts_with_eval },
        .{ .args = &.{ "app.ts", "--compile", "--trim=invalid" }, .kind = .unsupported_trim },
        .{ .args = &.{ "app.ts", "--compile", "--explain=xml" }, .kind = .unsupported_explain },
        .{ .args = &.{ "app.ts", "--compile", "--eval=wat" }, .kind = .unsupported_eval },
        .{ .args = &.{ "app.ts", "--compile", "-O9" }, .kind = .unsupported_opt_level },
    };
    for (cases) |c| {
        switch (parse(c.args)) {
            .err => |e| try std.testing.expectEqual(c.kind, e.kind),
            .ok => return error.ExpectedBuildParseError,
        }
    }
}

test "check options support --kernel in any position for files and directories (#1069)" {
    const trailing = [_][:0]const u8{ "uart.home", "--kernel" };
    const trailing_opts = switch (parseCheck(&trailing)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(trailing_opts.kernel_mode);
    try std.testing.expect(!trailing_opts.aot);
    try std.testing.expectEqualStrings("uart.home", trailing_opts.target);

    const leading = [_][:0]const u8{ "--kernel", "kernel/src" };
    const leading_opts = switch (parseCheck(&leading)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(leading_opts.kernel_mode);
    try std.testing.expectEqualStrings("kernel/src", leading_opts.target);

    const hosted = [_][:0]const u8{"app.home"};
    const hosted_opts = switch (parseCheck(&hosted)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(!hosted_opts.kernel_mode);
    try std.testing.expectEqualStrings("app.home", hosted_opts.target);

    const aot_json = [_][:0]const u8{ "--aot", "--explain=json", "cli.ts" };
    const aot_opts = switch (parseCheck(&aot_json)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(aot_opts.aot);
    try std.testing.expect(!aot_opts.kernel_mode);
    try std.testing.expectEqual(ExplainMode.json, aot_opts.explain);
    try std.testing.expectEqualStrings("cli.ts", aot_opts.target);
}

test "check options reject unknown flags, missing/duplicate paths, and conflicts (#1069)" {
    const cases = [_]struct {
        args: []const [:0]const u8,
        kind: CheckErrorKind,
    }{
        .{ .args = &.{}, .kind = .missing_path },
        .{ .args = &.{"--kernel"}, .kind = .missing_path },
        .{ .args = &.{ "a.home", "b.home" }, .kind = .duplicate_path },
        .{ .args = &.{ "uart.home", "--unknown" }, .kind = .unknown_option },
        .{ .args = &.{ "-k", "uart.home" }, .kind = .unknown_option },
        .{ .args = &.{ "--aot", "--explain=xml", "cli.ts" }, .kind = .unsupported_explain },
        .{ .args = &.{ "--explain=json", "cli.ts" }, .kind = .explain_requires_aot },
        .{ .args = &.{ "--kernel", "--aot", "uart.home" }, .kind = .kernel_conflicts_with_aot },
        .{ .args = &.{ "--emit-axioms=", "app.home" }, .kind = .empty_axioms_path },
        .{ .args = &.{ "--emit-axioms", "--aot", "app.ts" }, .kind = .emit_axioms_conflicts_with_aot },
    };

    for (cases) |c| {
        switch (parseCheck(c.args)) {
            .err => |e| try std.testing.expectEqual(c.kind, e.kind),
            .ok => return error.ExpectedCheckParseError,
        }
    }
}

test "check and build options support --emit-axioms[=<path>] (RFC 0002)" {
    const check_default = [_][:0]const u8{ "--emit-axioms", "app.home" };
    const check_default_opts = switch (parseCheck(&check_default)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(check_default_opts.emit_axioms);
    try std.testing.expect(check_default_opts.axioms_path == null);
    try std.testing.expectEqualStrings("app.home", check_default_opts.target);

    const check_custom = [_][:0]const u8{ "app.home", "--emit-axioms=out.verdict.axioms" };
    const check_custom_opts = switch (parseCheck(&check_custom)) {
        .ok => |v| v,
        .err => return error.ExpectedCheckOptions,
    };
    try std.testing.expect(check_custom_opts.emit_axioms);
    try std.testing.expectEqualStrings("out.verdict.axioms", check_custom_opts.axioms_path.?);

    const build_default = [_][:0]const u8{ "--emit-axioms", "app.home" };
    const build_default_opts = switch (parse(&build_default)) {
        .ok => |v| v,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(build_default_opts.emit_axioms);
    try std.testing.expect(build_default_opts.axioms_path == null);

    const build_custom = [_][:0]const u8{ "--emit-axioms=-", "app.home" };
    const build_custom_opts = switch (parse(&build_custom)) {
        .ok => |v| v,
        .err => return error.ExpectedBuildOptions,
    };
    try std.testing.expect(build_custom_opts.emit_axioms);
    try std.testing.expectEqualStrings("-", build_custom_opts.axioms_path.?);

    const build_empty = [_][:0]const u8{ "--emit-axioms=", "app.home" };
    switch (parse(&build_empty)) {
        .err => |e| try std.testing.expectEqual(ErrorKind.empty_value, e.kind),
        .ok => return error.ExpectedBuildParseError,
    }
}

test "verify options parse --only, --format, --kernel, and --emit-axioms (RFC 0002 Phase 2)" {
    const basic = [_][:0]const u8{ "--only", "clamp", "--format=json", "--emit-axioms=-", "math.home" };
    const opts = switch (parseVerify(&basic)) {
        .ok => |v| v,
        .err => return error.ExpectedVerifyOptions,
    };
    try std.testing.expectEqualStrings("math.home", opts.target);
    try std.testing.expectEqualStrings("clamp", opts.only_prefix.?);
    try std.testing.expectEqual(VerifyFormat.json, opts.format);
    try std.testing.expect(opts.emit_axioms);
    try std.testing.expectEqualStrings("-", opts.axioms_path.?);
    try std.testing.expect(!opts.kernel_mode);

    const eq_only = [_][:0]const u8{ "driver.home", "--only=poke", "--kernel", "--json", "--emit-axioms", "--recheck", "--emit-cert=out.cert" };
    const opts2 = switch (parseVerify(&eq_only)) {
        .ok => |v| v,
        .err => return error.ExpectedVerifyOptions,
    };
    try std.testing.expectEqualStrings("poke", opts2.only_prefix.?);
    try std.testing.expect(opts2.kernel_mode);
    try std.testing.expectEqual(VerifyFormat.json, opts2.format);
    try std.testing.expect(opts2.emit_axioms);
    try std.testing.expect(opts2.axioms_path == null);
    try std.testing.expect(opts2.recheck);
    try std.testing.expect(opts2.emit_cert);
    try std.testing.expectEqualStrings("out.cert", opts2.cert_path.?);

    const bad_cases = [_]struct {
        args: []const [:0]const u8,
        kind: VerifyErrorKind,
    }{
        .{ .args = &.{}, .kind = .missing_path },
        .{ .args = &.{ "a.home", "b.home" }, .kind = .duplicate_path },
        .{ .args = &.{"--only"}, .kind = .missing_only_value },
        .{ .args = &.{ "--only=", "a.home" }, .kind = .empty_only_value },
        .{ .args = &.{"--format"}, .kind = .missing_format_value },
        .{ .args = &.{ "--format=xml", "a.home" }, .kind = .unsupported_format },
        .{ .args = &.{ "--emit-axioms=", "a.home" }, .kind = .empty_axioms_path },
        .{ .args = &.{ "--emit-cert=", "a.home" }, .kind = .empty_cert_path },
        .{ .args = &.{ "--unknown", "a.home" }, .kind = .unknown_option },
    };
    for (bad_cases) |c| {
        switch (parseVerify(c.args)) {
            .err => |e| try std.testing.expectEqual(c.kind, e.kind),
            .ok => return error.ExpectedVerifyParseError,
        }
    }
}
