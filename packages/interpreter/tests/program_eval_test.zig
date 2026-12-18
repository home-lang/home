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

test "eval #805: 8-thread parallel sum via spawn/join achieves >= 4x speedup" {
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

    var ts0: std.c.timespec = undefined;
    var ts1: std.c.timespec = undefined;
    var ts2: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts0);
    try runProgram(seq_source);
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts1);
    try runProgram(par_source);
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts2);

    const seq_ns = (@as(i128, ts1.sec) - @as(i128, ts0.sec)) * 1_000_000_000 + (@as(i128, ts1.nsec) - @as(i128, ts0.nsec));
    const par_ns = (@as(i128, ts2.sec) - @as(i128, ts1.sec)) * 1_000_000_000 + (@as(i128, ts2.nsec) - @as(i128, ts1.nsec));
    const speedup: f64 = @as(f64, @floatFromInt(seq_ns)) / @as(f64, @floatFromInt(@max(par_ns, 1)));
    std.debug.print("\n[interpreter #805] seq={d}ms par(8T)={d}ms speedup={d:.2}x\n", .{
        @divTrunc(seq_ns, 1_000_000),
        @divTrunc(par_ns, 1_000_000),
        speedup,
    });
    const cpus = std.Thread.getCpuCount() catch 1;
    if (cpus >= 4) {
        try testing.expect(speedup >= 4.0);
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
