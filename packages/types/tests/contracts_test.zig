const std = @import("std");
const home = @import("home");

fn parseSource(allocator: std.mem.Allocator, source: []const u8) !*home.ast.Program {
    var lexer = home.lexer.Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);

    var parser = try home.parser.Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    errdefer program.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    return program;
}

fn checkSource(source: []const u8) !bool {
    const allocator = std.testing.allocator;
    const program = try parseSource(allocator, source);
    defer program.deinit(allocator);

    var checker = home.types.TypeChecker.init(allocator, program);
    defer checker.deinit();
    return checker.check();
}

fn checkSourceContainsError(source: []const u8, expected_substring: []const u8) !bool {
    const allocator = std.testing.allocator;
    const program = try parseSource(allocator, source);
    defer program.deinit(allocator);

    var checker = home.types.TypeChecker.init(allocator, program);
    defer checker.deinit();
    const ok = try checker.check();
    if (ok) return false;
    for (checker.errors.items) |err_info| {
        if (std.mem.indexOf(u8, err_info.message, expected_substring) != null) return true;
    }
    return false;
}

test "parser supports interleaved requires/ensures, result binder, spans, and struct-literal suppression" {
    const allocator = std.testing.allocator;
    const clean_source =
        \\fn clamp(x: i32, lo: i32, hi: i32, ok: bool): i32
        \\  ensures |res| res >= lo, "at least lo"
        \\  requires lo <= hi, "lo must not exceed hi"
        \\  ensures result <= hi
        \\  requires ok
        \\{
        \\  if (x < lo) { return lo }
        \\  if (x > hi) { return hi }
        \\  return x
        \\}
    ;
    const program = try parseSource(allocator, clean_source);
    defer program.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), program.statements.len);
    const fn_decl = program.statements[0].FnDecl;
    try std.testing.expectEqual(@as(usize, 2), fn_decl.requires_clauses.len);
    try std.testing.expectEqual(@as(usize, 2), fn_decl.ensures_clauses.len);

    // First requires clause: line 3, with message
    try std.testing.expectEqual(@as(usize, 3), fn_decl.requires_clauses[0].loc.line);
    try std.testing.expectEqualStrings("lo must not exceed hi", fn_decl.requires_clauses[0].message.?);
    try std.testing.expect(fn_decl.requires_clauses[0].result_binding == null);

    // Second requires clause: bare identifier immediately before `{` must NOT swallow body block
    try std.testing.expectEqual(@as(usize, 5), fn_decl.requires_clauses[1].loc.line);
    try std.testing.expect(fn_decl.requires_clauses[1].condition.* == .Identifier);

    // First ensures clause: explicit `|res|` binder + message
    try std.testing.expectEqual(@as(usize, 2), fn_decl.ensures_clauses[0].loc.line);
    try std.testing.expectEqualStrings("res", fn_decl.ensures_clauses[0].result_binding.?);
    try std.testing.expectEqualStrings("at least lo", fn_decl.ensures_clauses[0].message.?);

    // Second ensures clause: implicit result binding
    try std.testing.expectEqual(@as(usize, 4), fn_decl.ensures_clauses[1].loc.line);
    try std.testing.expect(fn_decl.ensures_clauses[1].result_binding == null);

    // Body parsed intact (3 statements)
    try std.testing.expectEqual(@as(usize, 3), fn_decl.body.statements.len);
}

test "type checker accepts well-typed requires and ensures clauses with explicit or implicit result" {
    try std.testing.expect(try checkSource(
        \\fn is_non_negative(n: i32): bool {
        \\  return n >= 0
        \\}
        \\fn clamp(x: i32, lo: i32, hi: i32): i32
        \\  requires lo <= hi, "ordered bounds"
        \\  ensures |r| r >= lo && r <= hi
        \\  ensures is_non_negative(result - lo)
        \\{
        \\  if (x < lo) { return lo }
        \\  if (x > hi) { return hi }
        \\  return x
        \\}
    ));
}

test "type checker rejects non-boolean requires and ensures conditions" {
    try std.testing.expect(try checkSourceContainsError(
        \\fn bad_req(x: i32): i32
        \\  requires x + 1
        \\{
        \\  return x
        \\}
    , "Contract 'requires' condition must have type bool"));

    try std.testing.expect(try checkSourceContainsError(
        \\fn bad_ens(x: i32): i32
        \\  ensures |r| r + 1
        \\{
        \\  return x
        \\}
    , "Contract 'ensures' condition must have type bool"));
}

test "type checker scopes ensures result binder strictly to the ensures clause" {
    // Result binder carries the declared return type (`i32` is not valid in `&&`,
    // and `string` is not valid in arithmetic).
    try std.testing.expect(!try checkSource(
        \\fn bad_result_type_int(x: i32): i32
        \\  ensures |r| r && true
        \\{
        \\  return x
        \\}
    ));

    try std.testing.expect(!try checkSource(
        \\fn bad_result_type_str(s: string): string
        \\  ensures |r| (r - 1) >= 0
        \\{
        \\  return s
        \\}
    ));

    // Result binder must not leak into function body
    try std.testing.expect(!try checkSource(
        \\fn leak_check(x: i32): i32
        \\  ensures |ret_val| ret_val >= 0
        \\{
        \\  return ret_val
        \\}
    ));
}

test "type checker enforces contract purity (rejects assignments, impure builtins, unsafe/extern calls, and unsafe blocks)" {
    try std.testing.expect(try checkSourceContainsError(
        \\fn impure_print(x: i32): i32
        \\  requires { print(x); true }
        \\{
        \\  return x
        \\}
    , "must be pure"));

    try std.testing.expect(try checkSourceContainsError(
        \\extern fn c_check(x: i32): bool
        \\fn calls_extern(x: i32): i32
        \\  requires c_check(x)
        \\{
        \\  return x
        \\}
    , "must be pure"));

    try std.testing.expect(try checkSourceContainsError(
        \\unsafe fn raw_probe(x: i32): bool { return x > 0 }
        \\unsafe fn unsafe_caller(x: i32): i32
        \\  requires raw_probe(x)
        \\{
        \\  return x
        \\}
    , "must be pure"));

    try std.testing.expect(try checkSourceContainsError(
        \\unsafe fn unsafe_block_in_contract(x: i32): i32
        \\  requires unsafe { x > 0 }
        \\{
        \\  return x
        \\}
    , "must be pure"));
}

test "axioms ledger reports zero axioms for clean pure programs" {
    const allocator = std.testing.allocator;
    const program = try parseSource(allocator,
        \\fn add(a: i32, b: i32): i32 {
        \\  return a + b
        \\}
    );
    defer program.deinit(allocator);

    var report = try home.types.axioms.collectProgramAxioms(allocator, "pure.home", program);
    defer report.deinit(allocator);

    const s = report.summary();
    try std.testing.expectEqual(@as(usize, 0), s.total);

    const rendered = try report.formatAlloc(allocator);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "total_axioms: 0") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "(no axioms recorded)") != null);
}

test "axioms ledger inventories extern, unsafe fn, unsafe block, and unproved contracts" {
    const allocator = std.testing.allocator;
    const program = try parseSource(allocator,
        \\extern fn c_memcpy(dst: u64, src: u64, n: u64): u64
        \\unsafe fn poke(addr: u64, val: u32): u32
        \\  requires addr != 0, "non-null \"addr\""
        \\  ensures |r| r == val
        \\{
        \\  unsafe {
        \\    let _x = val
        \\  }
        \\  return val
        \\}
    );
    defer program.deinit(allocator);

    var report = try home.types.axioms.collectProgramAxioms(allocator, "driver.home", program);
    defer report.deinit(allocator);

    const s = report.summary();
    try std.testing.expectEqual(@as(usize, 1), s.extern_fn);
    try std.testing.expectEqual(@as(usize, 1), s.unsafe_fn);
    try std.testing.expectEqual(@as(usize, 1), s.unsafe_block);
    try std.testing.expectEqual(@as(usize, 1), s.unproved_requires);
    try std.testing.expectEqual(@as(usize, 1), s.unproved_ensures);
    try std.testing.expectEqual(@as(usize, 5), s.total);

    const rendered = try report.formatAlloc(allocator);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "source: driver.home") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "total_axioms: 5") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[extern_fn] driver.home:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[unsafe_fn] driver.home:2:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[unproved_requires] driver.home:3:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[unproved_ensures] driver.home:4:") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[unsafe_block] driver.home:6:") != null);

    const default_path = try home.types.axioms.defaultOutputPath(allocator, "driver.home");
    defer allocator.free(default_path);
    try std.testing.expectEqualStrings("driver.home.verdict.axioms", default_path);
}

// ============================================================================
// RFC 0002 Phase 2: Static Discharge, Check Elimination & Open-Goal Diagnostics
// ============================================================================

test "verifier statically discharges clamp and max ensures via difference logic and branch negation" {
    const allocator = std.testing.allocator;
    const program = try parseSource(allocator,
        \\fn clamp(x: i32, lo: i32, hi: i32): i32
        \\  requires lo <= hi
        \\  ensures |r| r >= lo && r <= hi
        \\{
        \\  if (x < lo) { return lo }
        \\  if (x > hi) { return hi }
        \\  return x
        \\}
        \\fn max2(a: i32, b: i32): i32
        \\  ensures |r| r >= a && r >= b
        \\{
        \\  if (a < b) { return b }
        \\  return a
        \\}
    );
    defer program.deinit(allocator);

    var report = try home.types.contract_verifier.verifyProgram(allocator, "math.home", program, .{});
    defer report.deinit(allocator);

    const s = report.summary();
    try std.testing.expect(report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), s.functions_checked);
    try std.testing.expectEqual(@as(usize, 0), s.open);
    try std.testing.expectEqual(@as(usize, 5), s.discharged); // 3 returns in clamp + 2 in max2

    const text = try report.formatTextAlloc(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "verdict: VERIFIED") != null);
}

test "verifier discharges slice/array bounds from requires and for-range loops, and flags open HM9103" {
    const allocator = std.testing.allocator;
    const ok_prog = try parseSource(allocator,
        \\fn get_unchecked(items: [i32], idx: i32): i32
        \\  requires idx >= 0 && idx < items.len
        \\{
        \\  return items[idx]
        \\}
        \\fn sum_fixed(buf: [i32; 4]): i32 {
        \\  let mut acc: i32 = 0
        \\  for i in 0..4 {
        \\    acc = acc + buf[i]
        \\  }
        \\  return acc
        \\}
    );
    defer ok_prog.deinit(allocator);

    var ok_report = try home.types.contract_verifier.verifyProgram(allocator, "bounds.home", ok_prog, .{});
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), ok_report.summary().elided_bounds_checks);

    // Unchecked index leaves an open HM9103 goal with facts in scope.
    const bad_prog = try parseSource(allocator,
        \\fn unchecked_read(items: [i32], idx: i32): i32 {
        \\  return items[idx]
        \\}
    );
    defer bad_prog.deinit(allocator);

    var bad_report = try home.types.contract_verifier.verifyProgram(allocator, "bounds_bad.home", bad_prog, .{});
    defer bad_report.deinit(allocator);
    try std.testing.expect(!bad_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 1), bad_report.summary().open);
    const bad_text = try bad_report.formatTextAlloc(allocator);
    defer allocator.free(bad_text);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "error[HM9103]") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "0 <= idx && idx < items.len") != null);
}

test "verifier discharges division-by-zero and checked-overflow obligations and flags open HM9104/HM9105" {
    const allocator = std.testing.allocator;
    const ok_prog = try parseSource(allocator,
        \\fn safe_div(a: i32, b: i32): i32
        \\  requires b != 0
        \\{
        \\  return a / b
        \\}
        \\fn guarded_div(a: i32, b: i32): i32 {
        \\  if (b == 0) { return 0 }
        \\  return a /! b
        \\}
        \\fn bounded_add(a: i32, b: i32): i32
        \\  requires a >= 0 && a <= 1000 && b >= 0 && b <= 1000
        \\  ensures |r| r >= 0 && r <= 2000
        \\{
        \\  return a +! b
        \\}
    );
    defer ok_prog.deinit(allocator);

    var ok_report = try home.types.contract_verifier.verifyProgram(allocator, "arith.home", ok_prog, .{});
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), ok_report.summary().elided_div_checks);
    try std.testing.expectEqual(@as(usize, 1), ok_report.summary().elided_overflow_checks);

    // Unguarded division and unbounded checked multiplication stay open (HM9104, HM9105).
    const bad_prog = try parseSource(allocator,
        \\fn risky(a: i64, b: i64): i64 {
        \\  let p = a *! b
        \\  return p / b
        \\}
    );
    defer bad_prog.deinit(allocator);

    var bad_report = try home.types.contract_verifier.verifyProgram(allocator, "risky.home", bad_prog, .{});
    defer bad_report.deinit(allocator);
    try std.testing.expect(!bad_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), bad_report.summary().open);
    const bad_text = try bad_report.formatTextAlloc(allocator);
    defer allocator.free(bad_text);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "error[HM9104]") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "error[HM9105]") != null);
}

test "verifier chains opaque callee requires and ensures across function calls (HM9102)" {
    const allocator = std.testing.allocator;
    const ok_prog = try parseSource(allocator,
        \\fn clamp(x: i32, lo: i32, hi: i32): i32
        \\  requires lo <= hi
        \\  ensures |r| r >= lo && r <= hi
        \\{
        \\  if (x < lo) { return lo }
        \\  if (x > hi) { return hi }
        \\  return x
        \\}
        \\fn positive_div(a: i32, d: i32): i32
        \\  requires d >= 1
        \\{
        \\  return a / d
        \\}
        \\fn pipeline(x: i32): i32 {
        \\  let d = clamp(x, 1, 100)
        \\  return positive_div(x, d)
        \\}
    );
    defer ok_prog.deinit(allocator);

    var ok_report = try home.types.contract_verifier.verifyProgram(allocator, "chain.home", ok_prog, .{});
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.allDischarged());

    // Caller failing to satisfy callee `requires` gets an open HM9102 goal.
    const bad_prog = try parseSource(allocator,
        \\fn need_pos(n: i32): i32
        \\  requires n > 0
        \\{
        \\  return n
        \\}
        \\fn bad_caller(k: i32): i32 {
        \\  return need_pos(k)
        \\}
    );
    defer bad_prog.deinit(allocator);

    var bad_report = try home.types.contract_verifier.verifyProgram(allocator, "bad_call.home", bad_prog, .{});
    defer bad_report.deinit(allocator);
    try std.testing.expect(!bad_report.allDischarged());
    const bad_text = try bad_report.formatTextAlloc(allocator);
    defer allocator.free(bad_text);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "error[HM9102]") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_text, "need_pos requires n > 0") != null);
}

test "verifier is sound under mutation and loops (havocs modified vars, no false proofs)" {
    const allocator = std.testing.allocator;
    const prog = try parseSource(allocator,
        \\fn mutated_breaks_ensures(x: i32): i32
        \\  requires x >= 10
        \\  ensures |r| r >= 10
        \\{
        \\  let mut y = x
        \\  while (y > 0) {
        \\    y = y - 1
        \\  }
        \\  return y
        \\}
    );
    defer prog.deinit(allocator);

    var report = try home.types.contract_verifier.verifyProgram(allocator, "loop.home", prog, .{});
    defer report.deinit(allocator);
    try std.testing.expect(!report.allDischarged());
    const text = try report.formatTextAlloc(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "error[HM9101]") != null);
}

test "verifier --only prefix filter marks partial non-verdict and formats clean JSON" {
    const allocator = std.testing.allocator;
    const prog = try parseSource(allocator,
        \\fn good_fn(x: i32): i32
        \\  requires x >= 0
        \\  ensures |r| r >= 0
        \\{
        \\  return x
        \\}
        \\fn broken_fn(x: i32): i32
        \\  ensures |r| r > 0
        \\{
        \\  return x
        \\}
    );
    defer prog.deinit(allocator);

    var partial = try home.types.contract_verifier.verifyProgram(allocator, "filter.home", prog, .{
        .only_prefix = "good_",
    });
    defer partial.deinit(allocator);

    try std.testing.expect(partial.isPartial());
    try std.testing.expect(partial.allDischarged());
    try std.testing.expectEqual(@as(usize, 1), partial.summary().functions_checked);
    try std.testing.expectEqual(@as(usize, 1), partial.summary().functions_skipped);

    const text = try partial.formatTextAlloc(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "PARTIAL (non-verdict; --only filter active)") != null);

    var full = try home.types.contract_verifier.verifyProgram(allocator, "filter.home", prog, .{});
    defer full.deinit(allocator);
    try std.testing.expect(!full.allDischarged());
    const json = try full.formatJsonAlloc(allocator);
    defer allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"verdict\": \"open_goals\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"code\": \"HM9101\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"function\": \"broken_fn\"") != null);
}

test "tier 2 axiom ledger drops statically discharged ensures while retaining unsafe/extern/open assumptions" {
    const allocator = std.testing.allocator;
    const prog = try parseSource(allocator,
        \\extern fn c_sync(): i32
        \\fn helper_div(a: i32, b: i32): i32
        \\  requires b > 0
        \\  ensures |r| b > 0
        \\{
        \\  return a / b
        \\}
        \\fn main(): i32 {
        \\  return helper_div(10, 2)
        \\}
    );
    defer prog.deinit(allocator);

    var verify_report = try home.types.contract_verifier.verifyProgram(allocator, "tier2.home", prog, .{});
    defer verify_report.deinit(allocator);
    try std.testing.expect(verify_report.allDischarged());

    var axiom_report = try home.types.axioms.collectProgramAxiomsWithVerification(allocator, "tier2.home", prog, &verify_report);
    defer axiom_report.deinit(allocator);

    const s = axiom_report.summary();
    try std.testing.expectEqual(@as(usize, 1), s.extern_fn);
    // Both helper_div's ensures and its internal caller-checked requires were statically discharged!
    try std.testing.expectEqual(@as(usize, 0), s.unproved_ensures);
    try std.testing.expectEqual(@as(usize, 0), s.unproved_requires);
    try std.testing.expectEqual(@as(usize, 1), s.total);

    const rendered = try axiom_report.formatAlloc(allocator);
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "tier: tier2-static-verification") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "discharged_obligations:") != null);
}

test "type checker seeds overflow and null trackers from requires preconditions" {
    // Tightening `a` and `b` via `requires` lets TypeChecker's overflow tracker
    // see the bounded interval and accept bounded addition cleanly, and checked
    // arithmetic operators (`+!`, `-!`, `*!`, `/!`) type as integers.
    try std.testing.expect(try checkSource(
        \\fn bounded(a: u8, b: u8): u8
        \\  requires a >= 0 && a <= 100 && b >= 0 && b <= 100
        \\{
        \\  return a + b
        \\}
        \\fn checked_ops(a: i32, b: i32): i32
        \\  requires b != 0
        \\{
        \\  let s = a +! b
        \\  return s /! b
        \\}
    ));
}

test "NativeCodegen elides proven div-by-zero and checked-overflow guards in x86-64 machine code" {
    const allocator = std.testing.allocator;
    const prog = try parseSource(allocator,
        \\fn fast_ops(a: i32, b: i32): i32
        \\  requires a >= 0 && a <= 1000 && b >= 1 && b <= 1000
        \\{
        \\  let s = a +! b
        \\  let q1 = s / b
        \\  let q2 = q1 /! b
        \\  return q2
        \\}
        \\fn main(): i32 {
        \\  return fast_ops(100, 5)
        \\}
    );
    defer prog.deinit(allocator);

    var verify_report = try home.types.contract_verifier.verifyProgram(allocator, "fast.home", prog, .{});
    defer verify_report.deinit(allocator);
    try std.testing.expect(verify_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), verify_report.summary().elided_div_checks);
    try std.testing.expectEqual(@as(usize, 1), verify_report.summary().elided_overflow_checks);

    // Baseline x86-64 codegen without verified checks.
    var cg_base = home.codegen.NativeCodegen.init(allocator, prog, null, null);
    defer cg_base.deinit();
    const base_bytes = try cg_base.generate();
    defer allocator.free(base_bytes);
    try std.testing.expectEqual(@as(usize, 0), cg_base.elided_div_checks);
    try std.testing.expectEqual(@as(usize, 0), cg_base.elided_overflow_checks);

    // Proof-driven x86-64 codegen with `&verify_report.checks`.
    var cg_opt = home.codegen.NativeCodegen.init(allocator, prog, null, null);
    defer cg_opt.deinit();
    cg_opt.verified_checks = &verify_report.checks;
    const opt_bytes = try cg_opt.generate();
    defer allocator.free(opt_bytes);

    try std.testing.expectEqual(@as(usize, 2), cg_opt.elided_div_checks);
    try std.testing.expectEqual(@as(usize, 1), cg_opt.elided_overflow_checks);
    try std.testing.expect(opt_bytes.len < base_bytes.len);
}

test "verifier discharges non-zero float division and break/continue loop guards" {
    const allocator = std.testing.allocator;
    const ok_prog = try parseSource(allocator,
        \\fn float_recip(x: f64): f64 {
        \\  let third = 1.0 / 3.0
        \\  if (x == 0.0) { return third }
        \\  return third / x
        \\}
        \\fn sum_prefix(arr: [4]u32, limit: u32): u32 {
        \\  var acc: u32 = 0
        \\  var i: u32 = 0
        \\  while (i < limit) {
        \\    let idx: u32 = i
        \\    if (idx >= arr.len) { break }
        \\    acc = acc + arr[idx]
        \\    i = i + 1
        \\  }
        \\  return acc
        \\}
    );
    defer ok_prog.deinit(allocator);

    var ok_report = try home.types.contract_verifier.verifyProgram(allocator, "float_break.home", ok_prog, .{});
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), ok_report.summary().elided_div_checks);
    try std.testing.expectEqual(@as(usize, 1), ok_report.summary().elided_bounds_checks);
}

test "verifier tracks top-level consts, [N]T/[T;N] globals, unsigned loop vars, and bitwise/div/mod intervals" {
    const allocator = std.testing.allocator;
    const ok_prog = try parseSource(allocator,
        \\const TABLE_SIZE: u32 = 256
        \\const TABLE_MASK: u32 = TABLE_SIZE - 1
        \\const BITMAP_LEN: u32 = 32
        \\var table: [TABLE_SIZE]u32 = undefined
        \\var bitmap: [u8; BITMAP_LEN] = undefined
        \\
        \\fn init_all() {
        \\  var i: u32 = 0
        \\  while (i < TABLE_SIZE) {
        \\    table[i] = 0
        \\    bitmap[i / 8] = 0
        \\    i = i + 1
        \\  }
        \\}
        \\
        \\fn probe_hash(seed: u32, dest: *[16]u8): u32 {
        \\  var h: u32 = seed & TABLE_MASK
        \\  var probes: u32 = 0
        \\  while (probes < 16) {
        \\    dest[probes] = @as(u8, probes)
        \\    if (table[h] == seed) { return h }
        \\    h = (h + 1) & TABLE_MASK
        \\    probes = probes + 1
        \\  }
        \\  return table[seed % TABLE_SIZE]
        \\}
    );
    defer ok_prog.deinit(allocator);

    var ok_report = try home.types.contract_verifier.verifyProgram(allocator, "kernel_idioms.home", ok_prog, .{});
    defer ok_report.deinit(allocator);
    try std.testing.expect(ok_report.allDischarged());
    try std.testing.expectEqual(@as(usize, 5), ok_report.summary().elided_bounds_checks);
    try std.testing.expectEqual(@as(usize, 2), ok_report.summary().elided_div_checks);
}

test "verifier stays sound for signed loop indices, mutated globals across calls, and OOB constants" {
    const allocator = std.testing.allocator;
    const bad_signed = try parseSource(allocator,
        \\var arr: [16]u32 = undefined
        \\fn bad_loop(start: i32) {
        \\  var i: i32 = start
        \\  while (i < 16) {
        \\    arr[i] = 0
        \\    i = i + 1
        \\  }
        \\}
    );
    defer bad_signed.deinit(allocator);
    var r1 = try home.types.contract_verifier.verifyProgram(allocator, "bad_signed.home", bad_signed, .{});
    defer r1.deinit(allocator);
    try std.testing.expect(!r1.allDischarged());

    const bad_toctou = try parseSource(allocator,
        \\var arr: [16]u32 = undefined
        \\var count: u32 = 0
        \\fn clobber() { count = 99 }
        \\fn use_after_call() {
        \\  if (count < 16) {
        \\    clobber()
        \\    arr[count] = 1
        \\  }
        \\}
    );
    defer bad_toctou.deinit(allocator);
    var r2 = try home.types.contract_verifier.verifyProgram(allocator, "bad_toctou.home", bad_toctou, .{});
    defer r2.deinit(allocator);
    try std.testing.expect(!r2.allDischarged());

    const bad_oob = try parseSource(allocator,
        \\var arr: [16]u32 = undefined
        \\fn oob() { arr[16] = 1 }
    );
    defer bad_oob.deinit(allocator);
    var r3 = try home.types.contract_verifier.verifyProgram(allocator, "bad_oob.home", bad_oob, .{});
    defer r3.deinit(allocator);
    try std.testing.expect(!r3.allDischarged());
}


test "verifier discharges short-circuit &&/|| guards and diverging : never calls" {
    const allocator = std.testing.allocator;
    const prog = try parseSource(allocator,
        \\var buf: [16]u8 = undefined
        \\fn die(): never {
        \\  loop {}
        \\}
        \\fn safe_ops(a: u64, b: u64, idx: u32): u64 {
        \\  if a != 0 and b > 100 / a {
        \\    return 1
        \\  }
        \\  if idx >= 16 or buf[idx] == 0 {
        \\    return 0
        \\  }
        \\  if b == 0 {
        \\    die()
        \\  }
        \\  return a / b
        \\}
    );
    defer prog.deinit(allocator);
    var rep = try home.types.contract_verifier.verifyProgram(allocator, "short_circuit.home", prog, .{});
    defer rep.deinit(allocator);
    try std.testing.expect(rep.allDischarged());
    try std.testing.expectEqual(@as(usize, 2), rep.summary().elided_div_checks);
    try std.testing.expectEqual(@as(usize, 1), rep.summary().elided_bounds_checks);
}

test "contract verifier soundness: u8 checked add is NOT proved overflow-free via i64 and switch break does NOT mark post-switch unreachable" {
    const allocator = std.testing.allocator;
    // 1. u8 +! u8 can overflow 255 even though [0,255]+[0,255]=[0,510] fits in i64!
    {
        const prog = try parseSource(allocator,
            \\fn add_u8(a: u8, b: u8): u8 {
            \\  return a +! b
            \\}
        );
        defer prog.deinit(allocator);
        var rep = try home.types.contract_verifier.verifyProgram(allocator, "u8_overflow.home", prog, .{});
        defer rep.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), rep.summary().elided_overflow_checks);
    }
    // 2. Bounded u8 +! u8 that DOES fit in [0, 255] IS proved overflow-free!
    {
        const prog = try parseSource(allocator,
            \\fn add_u8_safe(a: u8, b: u8): u8
            \\  requires a <= 100
            \\  requires b <= 100
            \\{
            \\  return a +! b
            \\}
        );
        defer prog.deinit(allocator);
        var rep = try home.types.contract_verifier.verifyProgram(allocator, "u8_safe.home", prog, .{});
        defer rep.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), rep.summary().elided_overflow_checks);
    }
    // 3. Switch with `break` in all cases MUST NOT mark post-switch div-by-zero unreachable!
    {
        const prog = try parseSource(allocator,
            \\fn sw_break(k: i64, d: i64): i64 {
            \\  let mut x: i64 = 1
            \\  switch (k) {
            \\    case 1: { x = 2; break }
            \\    default: { x = 3; break }
            \\  }
            \\  return x / d
            \\}
        );
        defer prog.deinit(allocator);
        var rep = try home.types.contract_verifier.verifyProgram(allocator, "sw_break.home", prog, .{});
        defer rep.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), rep.summary().elided_div_checks);
    }
    // 4. u64 > maxInt(i64) MUST NOT be treated as unreachable!
    {
        const prog = try parseSource(allocator,
            \\fn u64_high(x: u64, d: u64): u64 {
            \\  if x > 9223372036854775807 {
            \\    return x / d
            \\  }
            \\  return 0
            \\}
        );
        defer prog.deinit(allocator);
        var rep = try home.types.contract_verifier.verifyProgram(allocator, "u64_high.home", prog, .{});
        defer rep.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), rep.summary().elided_div_checks);
    }
}
