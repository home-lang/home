const std = @import("std");
const testing = std.testing;
const Lexer = @import("lexer").Lexer;
const Parser = @import("parser").Parser;
const diagnostics = @import("diagnostics");
const EnhancedReporter = diagnostics.enhanced_reporter.EnhancedReporter;
const compiler = @import("compiler");
const BorrowCheckPass = compiler.BorrowCheckPass;

fn runBorrowCheck(source: []const u8) !struct {
    passed: bool,
    codes: []const []const u8,
} {
    const allocator = testing.allocator;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_alloc = arena.allocator();

    var lexer = Lexer.init(arena_alloc, source);
    const tokens = try lexer.tokenize();

    var parser = try Parser.init(arena_alloc, tokens.items);
    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var reporter = EnhancedReporter.init(allocator, .{ .use_color = false });
    defer reporter.deinit();

    var pass = BorrowCheckPass.init(allocator, &reporter);
    defer pass.deinit();

    const passed = try pass.check(program);
    const codes = try allocator.alloc([]const u8, pass.errors.items.len);
    for (pass.errors.items, 0..) |err, i| {
        codes[i] = err.diagnosticCode();
    }
    return .{ .passed = passed, .codes = codes };
}

test "Send/Sync #806: sending non-Send Rc<i32> into spawn is rejected with HM2002" {
    const res = try runBorrowCheck(
        \\fn run(rc: Rc<i32>) {
        \\    spawn(rc)
        \\}
    );
    defer testing.allocator.free(res.codes);
    try testing.expect(!res.passed);
    try testing.expectEqual(@as(usize, 1), res.codes.len);
    try testing.expectEqualStrings("HM2002", res.codes[0]);
}

test "Send/Sync #806: sending raw pointer or struct containing raw pointer into spawn is rejected with HM2002" {
    const res_ptr = try runBorrowCheck(
        \\fn run(raw: *u8) {
        \\    spawn(raw)
        \\}
    );
    defer testing.allocator.free(res_ptr.codes);
    try testing.expect(!res_ptr.passed);
    try testing.expectEqualStrings("HM2002", res_ptr.codes[0]);

    const res_struct = try runBorrowCheck(
        \\struct UnsafeHolder { ptr: *u8, count: i64 }
        \\fn run(holder: UnsafeHolder) {
        \\    spawn(holder)
        \\}
    );
    defer testing.allocator.free(res_struct.codes);
    try testing.expect(!res_struct.passed);
    try testing.expectEqualStrings("HM2002", res_struct.codes[0]);
}

test "Send/Sync #806: sharing &mut across threads is rejected with HM2004" {
    const res_direct = try runBorrowCheck(
        \\fn run(mut_ref: &mut i64) {
        \\    spawn(mut_ref)
        \\}
    );
    defer testing.allocator.free(res_direct.codes);
    try testing.expect(!res_direct.passed);
    try testing.expectEqualStrings("HM2004", res_direct.codes[0]);

    const res_expr = try runBorrowCheck(
        \\fn run() {
        \\    let counter: i64 = 0
        \\    scoped_spawn(&mut counter)
        \\}
    );
    defer testing.allocator.free(res_expr.codes);
    try testing.expect(!res_expr.passed);
    try testing.expectEqualStrings("HM2004", res_expr.codes[0]);
}

test "Send/Sync #806: sharing &RefCell<i32> across scoped thread is rejected with HM2003" {
    const res = try runBorrowCheck(
        \\fn run(cell: RefCell<i32>) {
        \\    scoped_spawn(&cell)
        \\}
    );
    defer testing.allocator.free(res.codes);
    try testing.expect(!res.passed);
    try testing.expectEqualStrings("HM2003", res.codes[0]);
}

test "Send/Sync #806: unscoped borrow rejected with HM2005 while scoped borrow of Sync value is accepted" {
    const unscoped = try runBorrowCheck(
        \\fn run() {
        \\    let x: i64 = 42
        \\    spawn(&x)
        \\}
    );
    defer testing.allocator.free(unscoped.codes);
    try testing.expect(!unscoped.passed);
    try testing.expectEqualStrings("HM2005", unscoped.codes[0]);

    const scoped = try runBorrowCheck(
        \\fn run() {
        \\    let x: i64 = 42
        \\    scoped_spawn(&x)
        \\}
    );
    defer testing.allocator.free(scoped.codes);
    try testing.expect(scoped.passed);
    try testing.expectEqual(@as(usize, 0), scoped.codes.len);
}

test "Send/Sync #806: Arc<Mutex<T>>, Atomic<T>, and Send structs are accepted in spawn" {
    const res = try runBorrowCheck(
        \\struct SafeJob { id: i64, state: Arc<Mutex<i64>> }
        \\fn run(shared: Arc<Mutex<i64>>, counter: Atomic<u64>, job: SafeJob) {
        \\    spawn(shared)
        \\    spawn(counter)
        \\    spawn(job)
        \\}
    );
    defer testing.allocator.free(res.codes);
    try testing.expect(res.passed);
    try testing.expectEqual(@as(usize, 0), res.codes.len);
}

test "borrow check: a Copy value can be read while it is borrowed" {
    const res = try runBorrowCheck(
        \\fn read() {
        \\    let local: i32 = 1
        \\    let p = &local
        \\    let copy: i32 = local
        \\}
    );
    defer testing.allocator.free(res.codes);
    try testing.expect(res.passed);
}

test "borrow check: moving a borrowed value is reported as E0505" {
    const res = try runBorrowCheck(
        \\fn take() {
        \\    let text = "hi"
        \\    let p = &text
        \\    let moved = text
        \\}
    );
    defer testing.allocator.free(res.codes);
    try testing.expect(!res.passed);
    try testing.expectEqual(@as(usize, 1), res.codes.len);
    try testing.expectEqualStrings("E0505", res.codes[0]);
}
