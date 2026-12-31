const std = @import("std");
const testing = std.testing;
const Interpreter = @import("interpreter").Interpreter;
const Parser = @import("parser").Parser;
const Lexer = @import("lexer").Lexer;

/// Lex + parse + interpret a full program, mapping the normal `error.Return`
/// from `main` to a clean success and surfacing any other interpreter error.
fn runProgram(source: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, source);
    const tokens = try lexer.tokenize();

    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();

    const interpreter = try Interpreter.init(testing.allocator, program);
    defer interpreter.deinit();

    interpreter.interpret() catch |err| {
        if (err == error.Return) return;
        return err;
    };
}

// Regression for the uninitialized expression-depth bug: `Interpreter.init`
// allocates with `allocator.create` (uninitialized memory) and sets fields
// individually, so the struct-field default never applied. The garbage value
// tripped the depth guard on the *first* expression, so
// no program could evaluate an expression (hello world included). Each of these
// evaluates at least one expression and must complete without a spurious
// "expression recursion depth exceeded" RuntimeError.

test "eval: print an integer literal" {
    try runProgram("fn main() { print(42) }");
}

test "eval: print a string literal (hello world)" {
    try runProgram(
        \\fn main() {
        \\  print("Hello, Home!")
        \\}
    );
}

test "eval: floor, ceil and round keep 2^63 as a float" {
    try runProgram(
        \\fn main() {
        \\  let max = 9223372036854775807.0
        \\  assert(is_float(floor(max)))
        \\  assert(is_float(ceil(max)))
        \\  assert(is_float(round(max)))
        \\  assert(is_int(floor(9223372036854774784.0)))
        \\  assert(floor(9223372036854774784.0) == 9223372036854774784)
        \\  assert(is_int(ceil(-9223372036854775808.0)))
        \\  assert(ceil(-9223372036854775808.0) == -9223372036854775807 - 1)
        \\  assert(is_int(round(2.5)))
        \\  assert(round(2.5) == 3)
        \\}
    );
}

test "eval: let-binding then use" {
    try runProgram(
        \\fn main() {
        \\  let x = 5
        \\  print(x)
        \\}
    );
}

test "eval: nested arithmetic expression" {
    try runProgram("fn main() { print((1 + 2) * 3 - 4) }");
}

test "eval: dividing the minimum integer by -1 reports the overflow" {
    try testing.expectError(error.RuntimeError, runProgram(
        \\fn main() {
        \\  let x = -9223372036854775807 - 1
        \\  print(x / -1)
        \\}
    ));
    try testing.expectError(error.RuntimeError, runProgram(
        \\fn main() {
        \\  let x = -9223372036854775807 - 1
        \\  print(x ~/ -1)
        \\}
    ));
    try testing.expectError(error.RuntimeError, runProgram(
        \\fn main() {
        \\  let x = -9223372036854775807 - 1
        \\  print(x /! -1)
        \\}
    ));
    try runProgram(
        \\fn main() {
        \\  let x = -9223372036854775807 - 1
        \\  assert(is_none(x /? -1))
        \\  assert(x / 1 == x)
        \\  assert(x ~/ 2 == -4611686018427387904)
        \\}
    );
}

test "eval: multiple statements and a returning function" {
    // Exercises several evaluateExpression entries across statements and a
    // user-function call — all of which were unreachable while expression depth
    // started as garbage.
    try runProgram(
        \\fn add(a: i32, b: i32): i32 {
        \\  return a + b
        \\}
        \\fn main() {
        \\  let a = 2
        \\  let b = 3
        \\  print(add(a, b))
        \\}
    );
}

test "eval: match statement range and or patterns" {
    try runProgram(
        \\fn classify(x: int): int {
        \\  match x {
        \\    0..=9 => return 1,
        \\    10..20 => return 2,
        \\    30 | 40 => return 3,
        \\    60 | 70..=75 => return 4,
        \\    50 => return 5,
        \\    n if n > 100 => return n,
        \\    _ => return 0,
        \\  }
        \\  return -1
        \\}
        \\
        \\fn main() {
        \\  assert(classify(0) == 1)
        \\  assert(classify(9) == 1)
        \\  assert(classify(10) == 2)
        \\  assert(classify(19) == 2)
        \\  assert(classify(20) == 0)
        \\  assert(classify(30) == 3)
        \\  assert(classify(40) == 3)
        \\  assert(classify(41) == 0)
        \\  assert(classify(60) == 4)
        \\  assert(classify(75) == 4)
        \\  assert(classify(76) == 0)
        \\  assert(classify(50) == 5)
        \\  assert(classify(101) == 101)
        \\  assert(classify(-1) == 0)
        \\}
    );
}

test "eval: failed or-pattern alternatives leave no bindings" {
    try runProgram(
        \\struct P {
        \\  a: int,
        \\  b: int,
        \\}
        \\
        \\fn after_failed_alternatives(p: P): int {
        \\  let x = 99
        \\  match p {
        \\    P { a: x, b: 0 } | P { a: x, b: 3 } => return -1,
        \\    _ => return x,
        \\  }
        \\  return -2
        \\}
        \\
        \\fn from_matching_alternative(p: P): int {
        \\  match p {
        \\    P { a: y, b: 0 } | P { a: y, b: 2 } => return y,
        \\    _ => return -1,
        \\  }
        \\  return -2
        \\}
        \\
        \\fn main() {
        \\  let p = P { a: 1, b: 2 }
        \\  assert(after_failed_alternatives(p) == 99)
        \\  assert(from_matching_alternative(p) == 1)
        \\}
    );
}

test "eval: finite recursive calls remain valid" {
    try runProgram(
        \\fn countdown(n: i32): i32 {
        \\  if n == 0 {
        \\    return 0
        \\  }
        \\  return countdown(n - 1)
        \\}
        \\fn main() {
        \\  print(countdown(8))
        \\}
    );
}

test "eval: interpolated strings decode escape sequences" {
    try runProgram(
        \\fn main() {
        \\  let x = 1
        \\  assert(len("\n${x}") == 2)
        \\  assert("a\t${x}\tb" == "a\t1\tb")
        \\  assert("q: \"${x}\"" == "q: \"1\"")
        \\  assert(len("\${x} is ${x}") == 9)
        \\}
    );
}

test "eval: raw and triple-quoted strings keep a backslash before $" {
    try runProgram(
        \\fn main() {
        \\  assert(r"\$".contains("\\"))
        \\  assert(r#"\$"#.contains("\\"))
        \\  assert("""\$""".contains("\\"))
        \\}
    );
}

test "eval: runaway user recursion returns a runtime error" {
    try testing.expectError(error.RuntimeError, runProgram(
        \\fn recurse(n: i32): i32 {
        \\  return recurse(n + 1)
        \\}
        \\fn main() {
        \\  print(recurse(0))
        \\}
    ));
}

test "eval #805: 8-thread parallel sum via spawn/join reaches half the ideal speedup" {
    const seq_source =
        \\fn sum_range(start: i64, end: i64): i64 {
        \\  let mut acc = 0
        \\  let mut i = start
        \\  while (i < end) {
        \\    acc = acc + i
        \\    i = i + 1
        \\  }
        \\  return acc
        \\}
        \\fn main() {
        \\  let total = sum_range(0, 400000)
        \\  assert(total == 79999800000)
        \\}
    ;

    const par_source =
        \\fn sum_range(start: i64, end: i64): i64 {
        \\  let mut acc = 0
        \\  let mut i = start
        \\  while (i < end) {
        \\    acc = acc + i
        \\    i = i + 1
        \\  }
        \\  return acc
        \\}
        \\fn main() {
        \\  let h0 = spawn sum_range(0, 50000)
        \\  let h1 = spawn sum_range(50000, 100000)
        \\  let h2 = spawn sum_range(100000, 150000)
        \\  let h3 = spawn sum_range(150000, 200000)
        \\  let h4 = spawn sum_range(200000, 250000)
        \\  let h5 = spawn sum_range(250000, 300000)
        \\  let h6 = spawn sum_range(300000, 350000)
        \\  let h7 = spawn sum_range(350000, 400000)
        \\  let total = h0.join() + h1.join() + h2.join() + h3.join() + h4.join() + h5.join() + h6.join() + h7.join()
        \\  assert(total == 79999800000)
        \\}
    ;

    const start = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try runProgram(seq_source);
    const between = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try runProgram(par_source);
    const end = std.Io.Clock.awake.now(testing.io).nanoseconds;

    const seq_ns: i128 = between - start;
    const par_ns: i128 = end - between;
    const speedup: f64 = @as(f64, @floatFromInt(seq_ns)) / @as(f64, @floatFromInt(@max(par_ns, 1)));
    std.debug.print("\n[interpreter #805] seq={d}ms par(8T)={d}ms speedup={d:.2}x\n", .{
        @divTrunc(seq_ns, 1_000_000),
        @divTrunc(par_ns, 1_000_000),
        speedup,
    });
    // Eight threads cannot run faster than the CPUs they share: 4x on eight
    // CPUs, 2x on four. Fewer leave too little room to tell.
    const usable: f64 = @floatFromInt(@min(std.Thread.getCpuCount() catch 1, 8));
    if (usable >= 4) {
        try testing.expect(speedup >= usable / 2);
    }
}

test "eval #805: channel producer/consumer and Mutex concurrent increments across OS threads" {
    try runProgram(
        \\fn produce(tx: i64, n: i64) {
        \\  let mut i = 1
        \\  while (i <= n) {
        \\    tx.send(i * 10)
        \\    i = i + 1
        \\  }
        \\  tx.close()
        \\}
        \\fn bump(mtx: i64, amount: i64) {
        \\  let mut k = 0
        \\  while (k < 100) {
        \\    mtx.add(amount)
        \\    k = k + 1
        \\  }
        \\}
        \\fn main() {
        \\  let (tx, rx) = channel()
        \\  let p = spawn produce(tx, 10)
        \\  let mut sum = 0
        \\  let mut done = false
        \\  while (!done) {
        \\    let r = rx.recv()
        \\    match r {
        \\      Ok(v) => { sum = sum + v },
        \\      Err(_) => { done = true },
        \\    }
        \\  }
        \\  p.join()
        \\  assert(sum == 550)
        \\
        \\  let counter = Mutex.new(0)
        \\  let t1 = spawn bump(counter, 1)
        \\  let t2 = spawn bump(counter, 2)
        \\  let t3 = spawn bump(counter, 3)
        \\  let t4 = spawn bump(counter, 4)
        \\  t1.join()
        \\  t2.join()
        \\  t3.join()
        \\  t4.join()
        \\  assert(counter.get() == 1000)
        \\}
    );
}

test "eval #805: awaiting an unresolved pending future errors instead of returning Void" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, "fn main() { let x = await pending_fut }");
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();

    const interpreter = try Interpreter.init(testing.allocator, program);
    defer interpreter.deinit();

    // Inject an unresolved pending Future with no backing task into global_env.
    try interpreter.global_env.define("pending_fut", .{ .Future = .{
        .resolved = null,
        .is_resolved = false,
        .task = null,
    } });

    try testing.expectError(error.PendingFuture, interpreter.interpret());
}

test "eval contracts: passing requires and ensures clauses succeed" {
    try runProgram(
        \\fn is_in_bounds(v: i32, lo: i32, hi: i32): bool {
        \\  return v >= lo && v <= hi
        \\}
        \\fn clamp(x: i32, lo: i32, hi: i32): i32
        \\  requires lo <= hi, "lo must be <= hi"
        \\  ensures |r| r >= lo && r <= hi, "result out of bounds"
        \\  ensures is_in_bounds(result, lo, hi)
        \\{
        \\  if (x < lo) { return lo }
        \\  if (x > hi) { return hi }
        \\  return x
        \\}
        \\fn main() {
        \\  assert(clamp(5, 0, 10) == 5)
        \\  assert(clamp(-4, 0, 10) == 0)
        \\  assert(clamp(42, 0, 10) == 10)
        \\}
    );
}

test "eval contracts: violated requires fails with ContractViolation before body runs" {
    try testing.expectError(error.ContractViolation, runProgram(
        \\fn safe_div(a: i32, b: i32): i32
        \\  requires b != 0, "divisor must be non-zero"
        \\{
        \\  return a / b
        \\}
        \\fn main() {
        \\  let _x = safe_div(10, 0)
        \\}
    ));
}

test "eval contracts: violated ensures with explicit binder fails with ContractViolation" {
    try testing.expectError(error.ContractViolation, runProgram(
        \\fn broken_abs(x: i32): i32
        \\  ensures |r| r >= 0, "abs must be non-negative"
        \\{
        \\  return x
        \\}
        \\fn main() {
        \\  let _x = broken_abs(-3)
        \\}
    ));
}

test "eval contracts: violated ensures with implicit result binder fails with ContractViolation" {
    try testing.expectError(error.ContractViolation, runProgram(
        \\fn broken_positive(x: i32): i32
        \\  ensures result > 0
        \\{
        \\  return x - 10
        \\}
        \\fn main() {
        \\  let _x = broken_positive(5)
        \\}
    ));
}

test "eval contracts: recursive function enforces contracts across frames" {
    try runProgram(
        \\fn fact(n: i32): i32
        \\  requires n >= 0
        \\  ensures |r| r >= 1
        \\{
        \\  if (n <= 1) { return 1 }
        \\  return n * fact(n - 1)
        \\}
        \\fn main() {
        \\  assert(fact(5) == 120)
        \\}
    );

    try testing.expectError(error.ContractViolation, runProgram(
        \\fn fact(n: i32): i32
        \\  requires n >= 0
        \\  ensures |r| r >= 1
        \\{
        \\  if (n <= 1) { return 1 }
        \\  return n * fact(n - 1)
        \\}
        \\fn main() {
        \\  let _x = fact(-1)
        \\}
    ));
}

test "eval contracts: impl methods enforce requires and ensures" {
    try runProgram(
        \\struct Counter {
        \\  value: i32,
        \\}
        \\impl Counter {
        \\  fn add(self, delta: i32): i32
        \\    requires delta >= 0
        \\    ensures |r| r >= self.value
        \\  {
        \\    return self.value + delta
        \\  }
        \\}
        \\fn main() {
        \\  let c = Counter { value: 10 }
        \\  assert(c.add(5) == 15)
        \\}
    );

    try testing.expectError(error.ContractViolation, runProgram(
        \\struct Counter {
        \\  value: i32,
        \\}
        \\impl Counter {
        \\  fn add(self, delta: i32): i32
        \\    requires delta >= 0
        \\    ensures |r| r >= self.value
        \\  {
        \\    return self.value + delta
        \\  }
        \\}
        \\fn main() {
        \\  let c = Counter { value: 10 }
        \\  let _x = c.add(-1)
        \\}
    ));
}

test "eval: deferred user function calls keep the pending return value" {
    try runProgram(
        \\struct Box {
        \\  v: int,
        \\}
        \\
        \\impl Box {
        \\  fn get(self): int {
        \\    defer cleanup()
        \\    return self.v
        \\  }
        \\}
        \\
        \\fn cleanup() {
        \\}
        \\
        \\fn direct(): int {
        \\  defer cleanup()
        \\  return 7
        \\}
        \\
        \\fn in_if(): int {
        \\  if true {
        \\    defer cleanup()
        \\    return 8
        \\  }
        \\  return 0
        \\}
        \\
        \\fn in_else(): int {
        \\  if false {
        \\    return 0
        \\  } else {
        \\    defer cleanup()
        \\    return 9
        \\  }
        \\  return 0
        \\}
        \\
        \\fn in_while(): int {
        \\  while true {
        \\    defer cleanup()
        \\    return 10
        \\  }
        \\  return 0
        \\}
        \\
        \\fn in_range_loop(): int {
        \\  for i in 0..3 {
        \\    defer cleanup()
        \\    return i + 11
        \\  }
        \\  return 0
        \\}
        \\
        \\fn in_array_loop(): int {
        \\  for x in [12] {
        \\    defer cleanup()
        \\    return x
        \\  }
        \\  return 0
        \\}
        \\
        \\fn in_block(): int {
        \\  {
        \\    defer cleanup()
        \\    return 13
        \\  }
        \\  return 0
        \\}
        \\
        \\fn main() {
        \\  let closure = fn(): int {
        \\    defer cleanup()
        \\    return 14
        \\  }
        \\  let box = Box { v: 15 }
        \\  assert(direct() == 7)
        \\  assert(in_if() == 8)
        \\  assert(in_else() == 9)
        \\  assert(in_while() == 10)
        \\  assert(in_range_loop() == 11)
        \\  assert(in_array_loop() == 12)
        \\  assert(in_block() == 13)
        \\  assert(closure() == 14)
        \\  assert(box.get() == 15)
        \\}
    );
}

test "eval: a value left behind by a call inside a defer does not replace the pending return" {
    try runProgram(
        \\fn noop() {
        \\}
        \\
        \\fn cleanup() {
        \\  let c = fn(): int {
        \\    return 99
        \\  }
        \\  c()
        \\  defer noop()
        \\}
        \\
        \\fn outer(): int {
        \\  defer cleanup()
        \\  return 7
        \\}
        \\
        \\fn main() {
        \\  assert(outer() == 7)
        \\}
    );
}

test "eval: a return inside a deferred block does not replace the pending return" {
    try runProgram(
        \\fn final_return(): int {
        \\  defer {
        \\    return 5
        \\  }
        \\  return 7
        \\}
        \\
        \\fn earlier_return(): int {
        \\  defer {
        \\    return 6
        \\    0
        \\  }
        \\  return 7
        \\}
        \\
        \\fn in_branch(on: bool): int {
        \\  if on {
        \\    defer {
        \\      return 8
        \\    }
        \\    return 7
        \\  }
        \\  return 0
        \\}
        \\
        \\fn main() {
        \\  assert(final_return() == 7)
        \\  assert(earlier_return() == 7)
        \\  assert(in_branch(true) == 7)
        \\}
    );
}

test "eval: deferred calls run in reverse order before the return value is used" {
    try runProgram(
        \\fn inner(): int {
        \\  defer note(1)
        \\  return 99
        \\}
        \\
        \\let mut order = 0
        \\
        \\fn note(n: int) {
        \\  order = order * 10 + n
        \\}
        \\
        \\fn first() {
        \\  note(2)
        \\}
        \\
        \\fn second() {
        \\  assert(inner() == 99)
        \\  note(3)
        \\}
        \\
        \\fn outer(): int {
        \\  defer first()
        \\  defer second()
        \\  return 7
        \\}
        \\
        \\fn main() {
        \\  assert(outer() == 7)
        \\  assert(order == 132)
        \\}
    );
}
