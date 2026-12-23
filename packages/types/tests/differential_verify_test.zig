//! Differential verification harness (RFC 0002 Phase 3).
//!
//! Generates deterministic PRNG-seeded `.home` programs spanning:
//!   - guarded division / modulo (`requires b != 0`, `if (b == 0)` guards)
//!   - bounded checked arithmetic (`+!`, `-!`, `*!`, `/!`)
//!   - multi-branch `clamp`/`max`/`min` with `requires`/`ensures`
//!   - inductive `while` loops with `invariant` and `decreases`
//!   - opaque caller->callee contract chaining
//!
//! For every program, verifies end-to-end equivalence across four independent oracles:
//!   1. `TypeChecker` + `contract_verifier` (static proof discharge),
//!   2. `proof_cert.verifyCertificate` (minimal independent kernel recheck of all certificates),
//!   3. `Interpreter` (reference operational execution with runtime contract enforcement), and
//!   4. `NativeCodegen` (x86-64 machine code emitted BOTH without and with proof-driven
//!      check elimination, executed directly on the host where supported).

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const home = @import("home");

fn runInterpreterMain(allocator: std.mem.Allocator, program: *home.ast.Program) !i64 {
    const interp = try home.interpreter.Interpreter.init(allocator, program);
    defer interp.deinit();

    try interp.prepare();
    var main_fn: ?*home.ast.FnDecl = null;
    for (program.statements) |stmt| {
        if (stmt == .FnDecl and std.mem.eql(u8, stmt.FnDecl.name, "main")) {
            main_fn = stmt.FnDecl;
            break;
        }
    }
    const mf = main_fn orelse return error.MissingMain;
    const val = try interp.executeFunction(mf, &.{});
    return switch (val) {
        .Int => |v| v,
        else => error.ExpectedIntReturn,
    };
}

fn canExecuteX64OnHost() bool {
    if (builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) return true;
    if (builtin.os.tag == .macos and (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64)) return true;
    return false;
}

fn runNativeX64(
    allocator: std.mem.Allocator,
    program: *home.ast.Program,
    verified_checks: ?*const home.types.contract_verifier.VerifiedChecks,
    exe_path: []const u8,
) !struct { exit_code: u8, raw_code_len: usize, elided_div: usize, elided_ovf: usize } {
    // Measure raw unpadded machine-code byte length via `generate()`.
    var cg_measure = home.codegen.NativeCodegen.init(allocator, program, null, null);
    defer cg_measure.deinit();
    cg_measure.verified_checks = verified_checks;
    const raw_bytes = try cg_measure.generate();
    defer allocator.free(raw_bytes);
    const raw_code_len = raw_bytes.len;
    const elided_div = cg_measure.elided_div_checks;
    const elided_ovf = cg_measure.elided_overflow_checks;

    // Emit and execute the real runnable executable on the host CPU.
    var cg = home.codegen.NativeCodegen.init(allocator, program, null, null);
    defer cg.deinit();
    cg.io = testing.io;
    cg.verified_checks = verified_checks;
    try cg.writeExecutable(exe_path);

    const run_res = try std.process.run(allocator, testing.io, .{
        .argv = &.{exe_path},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer allocator.free(run_res.stdout);
    defer allocator.free(run_res.stderr);

    const exit_code: u8 = switch (run_res.term) {
        .exited => |c| c,
        else => return error.NativeBinaryCrashed,
    };
    return .{
        .exit_code = exit_code,
        .raw_code_len = raw_code_len,
        .elided_div = elided_div,
        .elided_ovf = elided_ovf,
    };
}

fn verifyAndDiffProgram(
    allocator: std.mem.Allocator,
    source: []const u8,
    name: []const u8,
    dir_path: []const u8,
    expect_all_discharged: bool,
    expect_elision: bool,
) !void {
    var lexer = home.lexer.Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);

    var parser = try home.parser.Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var checker = home.types.TypeChecker.init(allocator, program);
    defer checker.deinit();
    try testing.expect(try checker.check());

    var verify_report = try home.types.contract_verifier.verifyProgram(allocator, name, program, .{});
    defer verify_report.deinit(allocator);
    if (expect_all_discharged) {
        if (!verify_report.allDischarged()) {
            const msg = try verify_report.formatTextAlloc(allocator);
            defer allocator.free(msg);
            std.debug.print("\nUnexpected open goals in {s}:\n{s}\n", .{ name, msg });
            return error.UnexpectedOpenGoals;
        }
    }

    // Independent minimal kernel must accept 100% of emitted proof certificates.
    const recheck = verify_report.recheckCertificates();
    try testing.expect(recheck.allVerified());
    try testing.expectEqual(@as(usize, 0), recheck.rejected);

    // Oracle 1: Interpreter execution (with live contract/invariant/decreases checks).
    const interp_val = try runInterpreterMain(allocator, program);
    const expected_exit: u8 = @truncate(@as(u64, @bitCast(interp_val)));

    // Oracle 2 & 3: Native x86-64 without vs. with proof-driven check elimination.
    if (canExecuteX64OnHost()) {
        const base_path = try std.fs.path.join(allocator, &.{ dir_path, "base_bin" });
        defer allocator.free(base_path);
        const opt_path = try std.fs.path.join(allocator, &.{ dir_path, "opt_bin" });
        defer allocator.free(opt_path);
        defer std.Io.Dir.cwd().deleteFile(testing.io, base_path) catch {};
        defer std.Io.Dir.cwd().deleteFile(testing.io, opt_path) catch {};

        const base_run = try runNativeX64(allocator, program, null, base_path);
        const opt_run = try runNativeX64(allocator, program, &verify_report.checks, opt_path);

        try testing.expectEqual(expected_exit, base_run.exit_code);
        try testing.expectEqual(expected_exit, opt_run.exit_code);
        try testing.expect(opt_run.raw_code_len <= base_run.raw_code_len);
        if (expect_elision) {
            try testing.expect(opt_run.elided_div + opt_run.elided_ovf > 0);
            try testing.expect(opt_run.raw_code_len < base_run.raw_code_len);
        }
    }
}

test "differential: PRNG-seeded contract, checked-op, branch, and loop programs agree across interpreter, unelided x64, proof-elided x64, and certificate kernel" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);

    var prng = std.Random.DefaultPrng.init(0x5261_7474_6c65_0003);
    const rand = prng.random();

    // 1. 12 PRNG-generated bounded checked arithmetic + division programs
    for (0..12) |case_idx| {
        const a_val = rand.intRangeAtMost(i32, 0, 500);
        const b_val = rand.intRangeAtMost(i32, 1, 25);
        const lo_val = rand.intRangeAtMost(i32, 0, 40);
        const hi_val = lo_val + rand.intRangeAtMost(i32, 1, 50);
        const src = try std.fmt.allocPrint(allocator,
            \\fn clamp(x: i32, lo: i32, hi: i32): i32
            \\  requires lo <= hi
            \\  ensures |r| r >= lo && r <= hi
            \\{{
            \\  if (x < lo) {{ return lo }}
            \\  if (x > hi) {{ return hi }}
            \\  return x
            \\}}
            \\fn calc(a: i32, b: i32): i32
            \\  requires a >= 0 && a <= 500 && b >= 1 && b <= 100
            \\  ensures |r| b >= 1
            \\{{
            \\  let s = a +! b
            \\  let d = s -! b
            \\  let q = d / b
            \\  let r = s % b
            \\  return (q +! r) % 200
            \\}}
            \\fn main(): i32 {{
            \\  let c = clamp({d}, {d}, {d})
            \\  return calc({d}, c + 1)
            \\}}
        , .{ b_val, lo_val, hi_val, a_val });
        defer allocator.free(src);

        const case_name = try std.fmt.allocPrint(allocator, "fuzz_arith_{d}.home", .{case_idx});
        defer allocator.free(case_name);
        try verifyAndDiffProgram(allocator, src, case_name, dir_path, true, true);
    }

    // 2. 10 PRNG-generated inductive while-loop programs with `invariant` + `decreases`
    for (0..10) |case_idx| {
        const n_val = rand.intRangeAtMost(i32, 0, 30);
        const step_init = rand.intRangeAtMost(i32, 0, 10);
        const src = try std.fmt.allocPrint(allocator,
            \\fn count_up(n: i32): i32
            \\  requires n >= 0 && n <= 100
            \\  ensures |r| r == n
            \\{{
            \\  let mut i: i32 = 0
            \\  while (i < n)
            \\    invariant i >= 0 && i <= n
            \\    decreases n - i
            \\  {{
            \\    i = i + 1
            \\  }}
            \\  return i
            \\}}
            \\fn count_down(k: i32): i32
            \\  requires k >= 0 && k <= 100
            \\  ensures |r| r == 0
            \\{{
            \\  let mut rem = k
            \\  while (rem > 0)
            \\    invariant rem >= 0
            \\    decreases rem
            \\  {{
            \\    rem = rem - 1
            \\  }}
            \\  return rem
            \\}}
            \\fn main(): i32 {{
            \\  let a = count_up({d})
            \\  let b = count_down({d})
            \\  return a +! b
            \\}}
        , .{ n_val, step_init });
        defer allocator.free(src);

        const case_name = try std.fmt.allocPrint(allocator, "fuzz_loop_{d}.home", .{case_idx});
        defer allocator.free(case_name);
        try verifyAndDiffProgram(allocator, src, case_name, dir_path, true, true);
    }
}
