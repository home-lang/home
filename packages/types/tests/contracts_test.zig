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
