const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const codegen = @import("codegen");
const Lexer = @import("lexer").Lexer;
const parser_mod = @import("parser");
const Parser = parser_mod.Parser;
const SymbolTable = parser_mod.SymbolTable;
const ModuleResolver = parser_mod.ModuleResolver;
const TypeChecker = @import("types").TypeChecker;
const ComptimeValueStore = @import("comptime").integration.ComptimeValueStore;

test "codegen: x64 assembler creation" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try testing.expect(true);
}

test "codegen: emit push instruction" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.pushReg(.rbp);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit pop instruction" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.popReg(.rbp);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit mov register to register" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.movRegReg(.rax, .rbx);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit mov immediate to register" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.movRegImm64(.rax, 42);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: undefined reserves storage without writing a zero initializer" {
    const allocator = testing.allocator;
    const source =
        \\fn main() -> i32 {
        \\    var value: i32 = undefined
        \\    var bytes: [4]u8 = undefined
        \\    return 0
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var checker = TypeChecker.init(allocator, program);
    defer checker.deinit();
    try testing.expect(try checker.check());

    var x64_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer x64_codegen.deinit();
    const x64_code = try x64_codegen.generate();
    defer allocator.free(x64_code);
    try testing.expectEqual(@as(usize, 32), x64_codegen.locals.get("bytes").?.size);
    const zero_then_push = [_]u8{ 0x48, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0x50 };
    try testing.expect(std.mem.indexOf(u8, x64_code, &zero_then_push) == null);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    const arm64_path = try std.fs.path.join(allocator, &.{ dir_path, "undefined-arm64" });
    defer allocator.free(arm64_path);
    var arm64_codegen = codegen.Aarch64NativeCodegen.init(allocator, program);
    defer arm64_codegen.deinit();
    arm64_codegen.io = testing.io;
    try arm64_codegen.writeExecutable(arm64_path);
    try testing.expectEqual(@as(u32, 4), arm64_codegen.local_array_lens.get("bytes").?);
    var pos: usize = 0;
    while (pos + 4 <= arm64_codegen.assembler.code.items.len) : (pos += 4) {
        const instruction = std.mem.readInt(u32, arm64_codegen.assembler.code.items[pos..][0..4], .little);
        try testing.expect(instruction & 0xffc00000 != 0xf9000000);
    }

    var symbol_table = SymbolTable.init(allocator);
    defer symbol_table.deinit();
    var module_resolver = try ModuleResolver.init(allocator, null);
    defer module_resolver.deinit();
    var kernel_codegen = codegen.HomeKernelCodegen.init(allocator, &symbol_table, &module_resolver);
    defer kernel_codegen.deinit();
    const assembly = try kernel_codegen.generate(program);
    try testing.expect(std.mem.indexOf(u8, assembly, "movq %rax, -") == null);
}

test "codegen: emit syscall" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.syscall();

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit xor register to register" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.xorRegReg(.rax, .rax);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit add register to register" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.addRegReg(.rax, .rbx);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit sub register from register" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.subRegReg(.rax, .rbx);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: emit return instruction" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    try assembler.ret();

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: function prologue pattern" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    // Standard x64 function prologue
    try assembler.pushReg(.rbp);
    try assembler.movRegReg(.rbp, .rsp);

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: function epilogue pattern" {
    const allocator = testing.allocator;

    var assembler = codegen.x64.Assembler.init(allocator);
    defer assembler.deinit();

    // Standard x64 function epilogue
    try assembler.movRegReg(.rsp, .rbp);
    try assembler.popReg(.rbp);
    try assembler.ret();

    const code = try assembler.getCode();
    defer allocator.free(code);

    try testing.expect(code.len > 0);
}

test "codegen: match expression fallthrough emits a non-returning panic" {
    const allocator = testing.allocator;
    const source =
        \\fn classify(value: bool) -> i32 {
        \\    return match value { true => 1 }
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var native_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer native_codegen.deinit();
    const machine_code = try native_codegen.generate();
    defer allocator.free(machine_code);

    var found = false;
    for (native_codegen.string_literals.items) |literal| {
        if (std.mem.startsWith(u8, literal, codegen.match_expression_fallthrough_panic)) found = true;
    }
    try testing.expect(found);
}

test "codegen: unmatched match expression executable exits instead of returning zero" {
    // NativeTarget has no Windows executables, so there is nothing to run there.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = testing.allocator;
    const source =
        \\fn main() -> i32 {
        \\    return match true { false => 7 }
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    const executable_path = try std.fs.path.join(allocator, &.{ dir_path, "match-fallthrough" });
    defer allocator.free(executable_path);

    var native_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer native_codegen.deinit();
    native_codegen.io = testing.io;
    try native_codegen.writeExecutable(executable_path);

    const result = try std.process.run(allocator, testing.io, .{
        .argv = &.{executable_path},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 101) {
        std.debug.print("match fallthrough term={} stderr={s}\n", .{ result.term, result.stderr });
    }
    try testing.expectEqual(std.process.Child.Term{ .exited = 101 }, result.term);
    try testing.expect(std.mem.indexOf(u8, result.stderr, codegen.match_expression_fallthrough_panic) != null);
}

test "codegen: panic writes its message and exits with status 101" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = testing.allocator;
    const source =
        \\fn main() -> i32 {
        \\    panic("fatal from home")
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var checker = TypeChecker.init(allocator, program);
    defer checker.deinit();
    try testing.expect(try checker.check());

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    const executable_path = try std.fs.path.join(allocator, &.{ dir_path, "panic-builtin-x64" });
    defer allocator.free(executable_path);

    var native_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer native_codegen.deinit();
    native_codegen.io = testing.io;
    try native_codegen.writeExecutable(executable_path);

    const result = try std.process.run(allocator, testing.io, .{
        .argv = &.{executable_path},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 101) {
        std.debug.print("panic builtin term={} stderr={s}\n", .{ result.term, result.stderr });
    }
    try testing.expectEqual(std.process.Child.Term{ .exited = 101 }, result.term);
    try testing.expectEqualStrings("fatal from home\n", result.stderr);

    const arm64_path = try std.fs.path.join(allocator, &.{ dir_path, "panic-builtin-arm64" });
    defer allocator.free(arm64_path);
    var arm64_codegen = codegen.Aarch64NativeCodegen.init(allocator, program);
    defer arm64_codegen.deinit();
    arm64_codegen.io = testing.io;
    try arm64_codegen.writeExecutable(arm64_path);
    try testing.expectEqual(@as(usize, 1), arm64_codegen.strings.items.len);
    try testing.expectEqualStrings("fatal from home\n", arm64_codegen.strings.items[0].bytes);
}

test "codegen: comptime values are evaluated before native emission" {
    const allocator = testing.allocator;
    const source =
        \\fn main() -> i32 {
        \\    return comptime 6 * 7
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var comptime_store = ComptimeValueStore.init(allocator);
    defer comptime_store.deinit();
    var checker = TypeChecker.initWithComptime(allocator, program, &comptime_store);
    defer checker.deinit();
    const type_check_passed = try checker.check();
    if (!type_check_passed) {
        for (checker.errors.items) |type_error| {
            std.debug.print("comptime type error: {s} at {d}:{d}\n", .{
                type_error.message,
                type_error.loc.line,
                type_error.loc.column,
            });
        }
    }
    try testing.expect(type_check_passed);
    try testing.expectEqual(@as(usize, 1), comptime_store.values.count());

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    const executable_path = try std.fs.path.join(allocator, &.{ dir_path, "comptime-result" });
    defer allocator.free(executable_path);

    var native_codegen = codegen.NativeCodegen.init(allocator, program, &comptime_store, null);
    defer native_codegen.deinit();
    native_codegen.io = testing.io;
    try native_codegen.writeExecutable(executable_path);

    const result = try std.process.run(allocator, testing.io, .{
        .argv = &.{executable_path},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 42 }, result.term);
}

test "codegen: a comptime value takes a narrower type only when it fits" {
    const allocator = testing.allocator;
    const cases = [_]struct { source: []const u8, passes: bool }{
        .{ .source = "fn main() -> u8 {\n    return comptime 5 * 51\n}\n", .passes = true },
        .{ .source = "fn main() -> u8 {\n    return comptime 4 * 64\n}\n", .passes = false },
        .{ .source = "fn main() -> i32 {\n    let small: u8 = comptime 6 * 7\n    return 0\n}\n", .passes = true },
    };
    for (cases) |case| {
        var lexer = Lexer.init(allocator, case.source);
        var tokens = try lexer.tokenize();
        defer tokens.deinit(allocator);
        var parser = try Parser.init(allocator, tokens.items);
        defer parser.deinit();
        const program = try parser.parse();
        defer program.deinit(allocator);

        var comptime_store = ComptimeValueStore.init(allocator);
        defer comptime_store.deinit();
        var checker = TypeChecker.initWithComptime(allocator, program, &comptime_store);
        defer checker.deinit();
        errdefer std.debug.print("{s}", .{case.source});
        try testing.expectEqual(case.passes, try checker.check());
    }
}

test "codegen: dynamic arrays use mapped native storage" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;

    const allocator = testing.allocator;
    const source =
        \\fn main() -> i32 {
        \\    let mut values = Array.new()
        \\    values.push(7)
        \\    return values.pop()
        \\}
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(dir_path);
    const executable_path = try std.fs.path.join(allocator, &.{ dir_path, "mapped-array" });
    defer allocator.free(executable_path);

    var native_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer native_codegen.deinit();
    native_codegen.io = testing.io;
    try native_codegen.writeExecutable(executable_path);

    const result = try std.process.run(allocator, testing.io, .{
        .argv = &.{executable_path},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
}

test "codegen: native module symbols keep same-named helpers distinct" {
    const allocator = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", tmp.sub_path[0..] });
    defer allocator.free(root);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "left.home", .data = "fn helper() -> i32 { return 19 }\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "right.home", .data = "fn helper() -> i32 { return 23 }\n" });

    const source =
        \\import left as left
        \\import right as right
        \\fn main() -> i32 { return left.helper() + right.helper() }
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    parser.module_resolver.io = testing.io;
    try parser.module_resolver.setSourceRootDirect(root);
    const program = try parser.parse();
    defer program.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    const main_path = try std.fs.path.join(allocator, &.{ root, "main.home" });
    defer allocator.free(main_path);

    const arm64_path = try std.fs.path.join(allocator, &.{ root, "module-symbols-arm64" });
    defer allocator.free(arm64_path);
    var arm64_codegen = codegen.Aarch64NativeCodegen.init(allocator, program);
    defer arm64_codegen.deinit();
    arm64_codegen.io = testing.io;
    try arm64_codegen.setSourceRoot(main_path);
    switch (builtin.os.tag) {
        .macos, .linux => try arm64_codegen.writeExecutable(arm64_path),
        else => arm64_codegen.writeExecutable(arm64_path) catch |err| {
            try testing.expectEqual(error.UnsupportedPlatform, err);
        },
    }
    const arm64_left = arm64_codegen.functions.get("left::helper") orelse return error.TestUnexpectedResult;
    const arm64_right = arm64_codegen.functions.get("right::helper") orelse return error.TestUnexpectedResult;
    try testing.expect(arm64_left != arm64_right);
    const arm64_main = arm64_codegen.functions.get("main") orelse return error.TestUnexpectedResult;
    var arm64_calls_left = false;
    var arm64_calls_right = false;
    var arm64_call_pos = arm64_main;
    while (arm64_call_pos + 4 <= arm64_codegen.assembler.code.items.len) : (arm64_call_pos += 4) {
        const instruction = std.mem.readInt(u32, arm64_codegen.assembler.code.items[arm64_call_pos..][0..4], .little);
        if (instruction & 0xfc000000 != 0x94000000) continue;
        const immediate = instruction & 0x03ffffff;
        var word_offset: i64 = immediate;
        if (immediate & 0x02000000 != 0) word_offset -= 1 << 26;
        const target = @as(i64, @intCast(arm64_call_pos)) + word_offset * 4;
        if (target == @as(i64, @intCast(arm64_left))) arm64_calls_left = true;
        if (target == @as(i64, @intCast(arm64_right))) arm64_calls_right = true;
    }
    try testing.expect(arm64_calls_left);
    try testing.expect(arm64_calls_right);

    var x64_codegen = codegen.NativeCodegen.init(allocator, program, null, null);
    defer x64_codegen.deinit();
    x64_codegen.io = testing.io;
    try x64_codegen.setSourceRoot(main_path);
    const x64_code = try x64_codegen.generate();
    defer allocator.free(x64_code);
    const x64_left = x64_codegen.functions.get("left::helper") orelse return error.TestUnexpectedResult;
    const x64_right = x64_codegen.functions.get("right::helper") orelse return error.TestUnexpectedResult;
    try testing.expect(x64_left != x64_right);
    const x64_main = x64_codegen.functions.get("main") orelse return error.TestUnexpectedResult;
    var x64_calls_left = false;
    var x64_calls_right = false;
    var x64_call_pos = x64_main;
    while (x64_call_pos + 5 <= x64_code.len) : (x64_call_pos += 1) {
        if (x64_code[x64_call_pos] != 0xe8) continue;
        const relative = std.mem.readInt(i32, x64_code[x64_call_pos + 1 ..][0..4], .little);
        const target = @as(i64, @intCast(x64_call_pos + 5)) + @as(i64, relative);
        if (target == @as(i64, @intCast(x64_left))) x64_calls_left = true;
        if (target == @as(i64, @intCast(x64_right))) x64_calls_right = true;
    }
    try testing.expect(x64_calls_left);
    try testing.expect(x64_calls_right);
}

test "kernel word arithmetic respects unsigned and signed operands on both targets" {
    const allocator = testing.allocator;
    const source =
        \\fn unsigned_digits(value: u64): u64 {
        \\    var n: u64 = value
        \\    if n > 0 { return (n / 10) + (n % 10) }
        \\    return 0
        \\}
        \\fn signed_digits(value: i64): i64 {
        \\    if value > 0 { return (value / 10) + (value % 10) }
        \\    return 0
        \\}
        \\fn limit(value: usize): bool { return 1 <= (value + 1) }
    ;
    var lexer = Lexer.init(allocator, source);
    var tokens = try lexer.tokenize();
    defer tokens.deinit(allocator);
    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const program = try parser.parse();
    defer program.deinit(allocator);
    inline for (.{ false, true }) |arm| {
        var table = SymbolTable.init(allocator);
        defer table.deinit();
        var resolver = try ModuleResolver.init(allocator, null);
        defer resolver.deinit();
        var generator = codegen.HomeKernelCodegen.init(allocator, &table, &resolver);
        defer generator.deinit();
        generator.arch = if (arm) .aarch64 else .x86_64;
        const assembly = try generator.generate(program);
        const instructions = if (arm)
            [_][]const u8{ "cset x0, hi", "cset x0, ls", "udiv x0, x0, x1", "udiv x9, x0, x1", "cset x0, gt", "sdiv x0, x0, x1", "sdiv x9, x0, x1" }
        else
            [_][]const u8{ "seta %al", "setbe %al", "xorq %rdx, %rdx", "    divq %rcx", "setg %al", "cqto", "idivq %rcx" };
        for (instructions) |insn| try testing.expect(std.mem.indexOf(u8, assembly, insn) != null);
    }
}

test "kernel codegen: minimal aarch64 entry with extern decl shuts down without leaks" {
    const allocator = testing.allocator;
    const source =
        \\extern fn board_putc(ch: u8): void
        \\export fn kernel_main(dtb: u64): void {}
        \\
    ;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    var lexer = Lexer.init(arena_allocator, source);
    const tokens = try lexer.tokenize();

    var parser = try Parser.init(arena_allocator, tokens.items);
    parser.source_text = source;
    parser.source_file = "minimal.home";

    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var generator = codegen.HomeKernelCodegen.init(allocator, &parser.symbol_table, &parser.module_resolver);
    defer generator.deinit();
    generator.arch = .aarch64;
    generator.source_file = "minimal.home";

    const assembly = try generator.generate(program);
    try testing.expect(std.mem.indexOf(u8, assembly, ".global kernel_main") != null);
    try testing.expect(std.mem.indexOf(u8, assembly, "kernel_main:") != null);
}

test "atomics #807: x64 disassembly encodings across every memory ordering" {
    const allocator = testing.allocator;
    const x64 = codegen.x64;

    // Fence ordering encodings: only seq_cst emits MFENCE (0F AE F0) under x86-64 TSO.
    const fence_orders = [_]struct { ord: x64.Assembler.AtomicOrder, expected: []const u8 }{
        .{ .ord = .relaxed, .expected = &.{} },
        .{ .ord = .acquire, .expected = &.{} },
        .{ .ord = .release, .expected = &.{} },
        .{ .ord = .acq_rel, .expected = &.{} },
        .{ .ord = .seq_cst, .expected = &.{ 0x0F, 0xAE, 0xF0 } },
    };
    for (fence_orders) |c| {
        var asm_x64 = x64.Assembler.init(allocator);
        defer asm_x64.deinit();
        try asm_x64.atomicFence(c.ord);
        const bytes = try asm_x64.getCode();
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, c.expected, bytes);
    }

    // Store ordering: relaxed/release -> mov [rcx], rdx (48 89 11); seq_cst appends mfence (0F AE F0).
    {
        var relaxed_store = x64.Assembler.init(allocator);
        defer relaxed_store.deinit();
        try relaxed_store.atomicStore(.rcx, .rdx, .w64, .relaxed);
        const rbytes = try relaxed_store.getCode();
        defer allocator.free(rbytes);
        try testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0x11 }, rbytes);

        var seq_store = x64.Assembler.init(allocator);
        defer seq_store.deinit();
        try seq_store.atomicStore(.rcx, .rdx, .w64, .seq_cst);
        const sbytes = try seq_store.getCode();
        defer allocator.free(sbytes);
        try testing.expectEqualSlices(u8, &.{ 0x48, 0x89, 0x11, 0x0F, 0xAE, 0xF0 }, sbytes);
    }

    // Load: mov rax, [rcx] -> 48 8B 01
    {
        var ld = x64.Assembler.init(allocator);
        defer ld.deinit();
        try ld.atomicLoad(.rax, .rcx, .w64, .acquire);
        const bytes = try ld.getCode();
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, &.{ 0x48, 0x8B, 0x01 }, bytes);
    }

    // Swap: xchg [rcx], rax -> 48 87 01 (implicit LOCK on memory)
    {
        var sw = x64.Assembler.init(allocator);
        defer sw.deinit();
        try sw.atomicSwap(.rcx, .rax, .w64, .acq_rel);
        const bytes = try sw.getCode();
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, &.{ 0x48, 0x87, 0x01 }, bytes);
    }

    // fetch_add: lock xadd [rcx], rax -> F0 48 0F C1 01 (64-bit), F0 0F C1 01 (32-bit), F0 0F C0 01 (8-bit)
    {
        var fa64 = x64.Assembler.init(allocator);
        defer fa64.deinit();
        try fa64.atomicFetchAdd(.rcx, .rax, .w64, .seq_cst);
        const b64 = try fa64.getCode();
        defer allocator.free(b64);
        try testing.expectEqualSlices(u8, &.{ 0xF0, 0x48, 0x0F, 0xC1, 0x01 }, b64);

        var fa32 = x64.Assembler.init(allocator);
        defer fa32.deinit();
        try fa32.atomicFetchAdd(.rcx, .rax, .w32, .acq_rel);
        const b32 = try fa32.getCode();
        defer allocator.free(b32);
        try testing.expectEqualSlices(u8, &.{ 0xF0, 0x0F, 0xC1, 0x01 }, b32);

        var fa8 = x64.Assembler.init(allocator);
        defer fa8.deinit();
        try fa8.atomicFetchAdd(.rcx, .rax, .w8, .relaxed);
        const b8 = try fa8.getCode();
        defer allocator.free(b8);
        // movzx rax, al clears the bytes that an 8-bit xadd leaves alone.
        try testing.expectEqualSlices(u8, &.{ 0xF0, 0x0F, 0xC0, 0x01, 0x48, 0x0F, 0xB6, 0xC0 }, b8);
    }

    // fetch_sub: neg rax (48 F7 D8) + lock xadd [rcx], rax (F0 48 0F C1 01)
    {
        var fs = x64.Assembler.init(allocator);
        defer fs.deinit();
        try fs.atomicFetchSub(.rcx, .rax, .w64, .acq_rel);
        const bytes = try fs.getCode();
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, &.{ 0x48, 0xF7, 0xD8, 0xF0, 0x48, 0x0F, 0xC1, 0x01 }, bytes);
    }

    // cas: lock cmpxchg [rcx], rdx -> F0 48 0F B1 11
    {
        var cas = x64.Assembler.init(allocator);
        defer cas.deinit();
        try cas.atomicCas(.rcx, .rdx, .w64, .seq_cst);
        const bytes = try cas.getCode();
        defer allocator.free(bytes);
        try testing.expectEqualSlices(u8, &.{ 0xF0, 0x48, 0x0F, 0xB1, 0x11 }, bytes);
    }

    // fetch_and / fetch_or emit LOCK CMPXCHG (F0 4C 0F B1 01) + JNE retry loop (0x75)
    {
        var fand = x64.Assembler.init(allocator);
        defer fand.deinit();
        try fand.atomicFetchAnd(.rcx, .rdx, .r8, .w64, .acq_rel);
        const b_and = try fand.getCode();
        defer allocator.free(b_and);
        try testing.expect(std.mem.indexOf(u8, b_and, &.{ 0xF0, 0x4C, 0x0F, 0xB1, 0x01 }) != null);
        try testing.expectEqual(@as(u8, 0x75), b_and[b_and.len - 2]);

        var for_ = x64.Assembler.init(allocator);
        defer for_.deinit();
        try for_.atomicFetchOr(.rcx, .rdx, .r8, .w64, .seq_cst);
        const b_or = try for_.getCode();
        defer allocator.free(b_or);
        try testing.expect(std.mem.indexOf(u8, b_or, &.{ 0xF0, 0x4C, 0x0F, 0xB1, 0x01 }) != null);
        try testing.expectEqual(@as(u8, 0x75), b_or[b_or.len - 2]);
    }
}

test "atomics #807: aarch64 disassembly encodings across every memory ordering" {
    const allocator = testing.allocator;
    const arm64 = codegen.arm64;

    const readWord = struct {
        fn at(bytes: []const u8, idx: usize) u32 {
            return std.mem.readInt(u32, bytes[idx * 4 ..][0..4], .little);
        }
    }.at;

    // Fences: relaxed=empty, acquire=dmb ishld, release=dmb ishst, acq_rel/seq_cst=dmb ish
    {
        var a_rel = arm64.Assembler.init(allocator);
        defer a_rel.deinit();
        try a_rel.atomicFence(.relaxed);
        try testing.expectEqual(@as(usize, 0), a_rel.getCode().len);

        var a_acq = arm64.Assembler.init(allocator);
        defer a_acq.deinit();
        try a_acq.atomicFence(.acquire);
        try testing.expectEqual(@as(u32, 0xD50339BF), readWord(a_acq.getCode(), 0));

        var a_rls = arm64.Assembler.init(allocator);
        defer a_rls.deinit();
        try a_rls.atomicFence(.release);
        try testing.expectEqual(@as(u32, 0xD5033ABF), readWord(a_rls.getCode(), 0));

        var a_ar = arm64.Assembler.init(allocator);
        defer a_ar.deinit();
        try a_ar.atomicFence(.acq_rel);
        try testing.expectEqual(@as(u32, 0xD5033BBF), readWord(a_ar.getCode(), 0));

        var a_sc = arm64.Assembler.init(allocator);
        defer a_sc.deinit();
        try a_sc.atomicFence(.seq_cst);
        try testing.expectEqual(@as(u32, 0xD5033BBF), readWord(a_sc.getCode(), 0));
    }

    // Load: relaxed -> LDR x0, [x9] (0xF9400120); acquire/seq_cst -> LDAR x0, [x9] (0xC8DFFD20)
    {
        var ld_rel = arm64.Assembler.init(allocator);
        defer ld_rel.deinit();
        try ld_rel.atomicLoad(.x0, .x9, .w64, .relaxed);
        try testing.expectEqual(@as(u32, 0xF9400120), readWord(ld_rel.getCode(), 0));

        var ld_acq = arm64.Assembler.init(allocator);
        defer ld_acq.deinit();
        try ld_acq.atomicLoad(.x0, .x9, .w64, .acquire);
        try testing.expectEqual(@as(u32, 0xC8DFFD20), readWord(ld_acq.getCode(), 0));

        var ld_sc8 = arm64.Assembler.init(allocator);
        defer ld_sc8.deinit();
        try ld_sc8.atomicLoad(.x0, .x9, .w8, .seq_cst);
        try testing.expectEqual(@as(u32, 0x08DFFD20), readWord(ld_sc8.getCode(), 0));
    }

    // Store: relaxed -> STR x10, [x9] (0xF900012A); release/seq_cst -> STLR x10, [x9] (0xC89FFD2A)
    {
        var st_rel = arm64.Assembler.init(allocator);
        defer st_rel.deinit();
        try st_rel.atomicStore(.x10, .x9, .w64, .relaxed);
        try testing.expectEqual(@as(u32, 0xF900012A), readWord(st_rel.getCode(), 0));

        var st_rls = arm64.Assembler.init(allocator);
        defer st_rls.deinit();
        try st_rls.atomicStore(.x10, .x9, .w64, .release);
        try testing.expectEqual(@as(u32, 0xC89FFD2A), readWord(st_rls.getCode(), 0));

        var st_sc32 = arm64.Assembler.init(allocator);
        defer st_sc32.deinit();
        try st_sc32.atomicStore(.x10, .x9, .w32, .seq_cst);
        try testing.expectEqual(@as(u32, 0x889FFD2A), readWord(st_sc32.getCode(), 0));
    }

    // RMW ordering matrix on fetch_add: verify exact LDXR/LDAXR + STXR/STLXR pairs
    const rmw_cases = [_]struct { ord: arm64.Assembler.AtomicOrder, ldxr_word: u32, stxr_word: u32 }{
        .{ .ord = .relaxed, .ldxr_word = 0xC85F7D20, .stxr_word = 0xC80C7D2B },
        .{ .ord = .acquire, .ldxr_word = 0xC85FFD20, .stxr_word = 0xC80C7D2B },
        .{ .ord = .release, .ldxr_word = 0xC85F7D20, .stxr_word = 0xC80CFD2B },
        .{ .ord = .acq_rel, .ldxr_word = 0xC85FFD20, .stxr_word = 0xC80CFD2B },
        .{ .ord = .seq_cst, .ldxr_word = 0xC85FFD20, .stxr_word = 0xC80CFD2B },
    };
    for (rmw_cases) |c| {
        var fa = arm64.Assembler.init(allocator);
        defer fa.deinit();
        try fa.atomicFetchAdd(.x0, .x9, .x10, .x11, .x12, .w64, c.ord);
        const bytes = fa.getCode();
        try testing.expectEqual(@as(usize, 16), bytes.len);
        try testing.expectEqual(c.ldxr_word, readWord(bytes, 0));
        try testing.expectEqual(c.stxr_word, readWord(bytes, 2));
        // word 3 is cbnz w12, #-12
        try testing.expectEqual(@as(u32, 0x35FFFFAC), readWord(bytes, 3));
    }
}

test "atomics #807: emitted aarch64 machine code executes 8 threads x 1M increments = 8M" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return;

    const c = struct {
        extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
        extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
        extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
        extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
    };

    const PROT_READ: c_int = 0x01;
    const PROT_WRITE: c_int = 0x02;
    const PROT_EXEC: c_int = 0x04;
    const MAP_PRIVATE: c_int = 0x0002;
    const MAP_ANON: c_int = 0x1000;
    const MAP_JIT: c_int = 0x0800;

    const allocator = testing.allocator;
    const arm64 = codegen.arm64;

    // Build callable AArch64 ABI functions:
    //   fn fetch_add(ptr: *u64 [x0], delta: u64 [x1]) callconv(.c) u64 [x0]
    //   fn swap(ptr: *u64 [x0], val: u64 [x1]) callconv(.c) u64 [x0]
    //   fn cas(ptr: *u64 [x0], exp: u64 [x1], des: u64 [x2]) callconv(.c) u64 [x0]
    //   fn fetch_and(ptr: *u64 [x0], mask: u64 [x1]) callconv(.c) u64 [x0]
    //   fn fetch_or(ptr: *u64 [x0], mask: u64 [x1]) callconv(.c) u64 [x0]
    var a = arm64.Assembler.init(allocator);
    defer a.deinit();

    const off_fetch_add = a.getPosition();
    try a.movRegReg(.x9, .x0);
    try a.atomicFetchAdd(.x0, .x9, .x1, .x11, .x12, .w64, .acq_rel);
    try a.ret();

    const off_swap = a.getPosition();
    try a.movRegReg(.x9, .x0);
    try a.atomicSwap(.x0, .x9, .x1, .x12, .w64, .seq_cst);
    try a.ret();

    const off_cas = a.getPosition();
    try a.movRegReg(.x9, .x0);
    try a.atomicCas(.x0, .x9, .x1, .x2, .x12, .w64, .seq_cst);
    try a.ret();

    const off_and = a.getPosition();
    try a.movRegReg(.x9, .x0);
    try a.atomicFetchAnd(.x0, .x9, .x1, .x11, .x12, .w64, .acq_rel);
    try a.ret();

    const off_or = a.getPosition();
    try a.movRegReg(.x9, .x0);
    try a.atomicFetchOr(.x0, .x9, .x1, .x11, .x12, .w64, .acq_rel);
    try a.ret();

    const page_size: usize = 16384;
    const mem = c.mmap(null, page_size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0) orelse return error.OutOfMemory;
    defer _ = c.munmap(mem, page_size);
    const base_ptr: [*]u8 = @ptrCast(mem);

    c.pthread_jit_write_protect_np(0);
    @memcpy(base_ptr[0..a.getCode().len], a.getCode());
    c.pthread_jit_write_protect_np(1);
    c.sys_icache_invalidate(mem, a.getCode().len);

    const BinaryFn = *const fn (*u64, u64) callconv(.c) u64;
    const CasFn = *const fn (*u64, u64, u64) callconv(.c) u64;

    const jit_fetch_add: BinaryFn = @ptrCast(@alignCast(base_ptr + off_fetch_add));
    const jit_swap: BinaryFn = @ptrCast(@alignCast(base_ptr + off_swap));
    const jit_cas: CasFn = @ptrCast(@alignCast(base_ptr + off_cas));
    const jit_and: BinaryFn = @ptrCast(@alignCast(base_ptr + off_and));
    const jit_or: BinaryFn = @ptrCast(@alignCast(base_ptr + off_or));

    // Verify swap, cas, fetch_and, fetch_or on generated machine code
    var val: u64 = 0x0F;
    try testing.expectEqual(@as(u64, 0x0F), jit_or(&val, 0xF0));
    try testing.expectEqual(@as(u64, 0xFF), val);
    try testing.expectEqual(@as(u64, 0xFF), jit_and(&val, 0x3C));
    try testing.expectEqual(@as(u64, 0x3C), val);
    try testing.expectEqual(@as(u64, 0x3C), jit_cas(&val, 0x00, 0x99)); // mismatch keeps 0x3C
    try testing.expectEqual(@as(u64, 0x3C), val);
    try testing.expectEqual(@as(u64, 0x3C), jit_cas(&val, 0x3C, 0x99)); // match updates to 0x99
    try testing.expectEqual(@as(u64, 0x99), val);
    try testing.expectEqual(@as(u64, 0x99), jit_swap(&val, 0));
    try testing.expectEqual(@as(u64, 0), val);

    // 8 threads x 1,000,000 increments using our emitted AArch64 LDAXR/STLXR code -> exact 8,000,000
    const WorkerCtx = struct {
        counter: *u64,
        func: BinaryFn,

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            while (i < 1_000_000) : (i += 1) {
                _ = ctx.func(ctx.counter, 1);
            }
        }
    };
    var shared_counter: u64 = 0;
    var ctx = WorkerCtx{ .counter = &shared_counter, .func = jit_fetch_add };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    }
    for (threads) |th| th.join();

    try testing.expectEqual(@as(u64, 8_000_000), shared_counter);
}

test "atomics #807: emitted x86-64 machine code executes 8 threads x 1M increments = 8M on x86_64 hosts" {
    if (builtin.cpu.arch != .x86_64 or (builtin.os.tag != .linux and builtin.os.tag != .macos)) return;

    const c = struct {
        extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) ?*anyopaque;
        extern "c" fn munmap(addr: *anyopaque, len: usize) c_int;
    };

    const PROT_READ: c_int = 0x01;
    const PROT_WRITE: c_int = 0x02;
    const PROT_EXEC: c_int = 0x04;
    const MAP_PRIVATE: c_int = 0x0002;
    const MAP_ANON: c_int = if (builtin.os.tag == .macos) 0x1000 else 0x0020;

    const allocator = testing.allocator;
    const x64 = codegen.x64;

    // System V AMD64 ABI: fn fetch_add(ptr: *u64 [rdi], delta: u64 [rsi]) callconv(.c) u64 [rax]
    var a = x64.Assembler.init(allocator);
    defer a.deinit();
    try a.movRegReg(.rax, .rsi);
    try a.atomicFetchAdd(.rdi, .rax, .w64, .acq_rel);
    try a.ret();

    const code = try a.getCode();
    defer allocator.free(code);

    const page_size: usize = 4096;
    const mem = c.mmap(null, page_size, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON, -1, 0) orelse return error.OutOfMemory;
    defer _ = c.munmap(mem, page_size);
    const base_ptr: [*]u8 = @ptrCast(mem);
    @memcpy(base_ptr[0..code.len], code);

    const FetchAddFn = *const fn (*u64, u64) callconv(.c) u64;
    const jit_fetch_add: FetchAddFn = @ptrCast(@alignCast(base_ptr));

    const WorkerCtx = struct {
        counter: *u64,
        func: FetchAddFn,

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            while (i < 1_000_000) : (i += 1) {
                _ = ctx.func(ctx.counter, 1);
            }
        }
    };
    var shared_counter: u64 = 0;
    var ctx = WorkerCtx{ .counter = &shared_counter, .func = jit_fetch_add };
    var threads: [8]std.Thread = undefined;
    for (&threads) |*th| {
        th.* = try std.Thread.spawn(.{}, WorkerCtx.run, .{&ctx});
    }
    for (threads) |th| th.join();

    try testing.expectEqual(@as(u64, 8_000_000), shared_counter);
}

test "native #805: aarch64 8-thread parallel sum via spawn/join achieves >= 4x speedup" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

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
        \\fn main(): i64 {
        \\  let total = sum_range(0, 400000000)
        \\  assert(total == 79999999800000000)
        \\  return 0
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
        \\fn main(): i64 {
        \\  let h0 = spawn sum_range(0, 50000000)
        \\  let h1 = spawn sum_range(50000000, 100000000)
        \\  let h2 = spawn sum_range(100000000, 150000000)
        \\  let h3 = spawn sum_range(150000000, 200000000)
        \\  let h4 = spawn sum_range(200000000, 250000000)
        \\  let h5 = spawn sum_range(250000000, 300000000)
        \\  let h6 = spawn sum_range(300000000, 350000000)
        \\  let h7 = spawn sum_range(350000000, 400000000)
        \\  let total = h0.join() + h1.join() + h2.join() + h3.join() + h4.join() + h5.join() + h6.join() + h7.join()
        \\  assert(total == 79999999800000000)
        \\  return 0
        \\}
    ;

    const Helper = struct {
        fn compileAndTime(alloc: std.mem.Allocator, io_val: std.Io, source: []const u8, out_path: []const u8) !i128 {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();

            var lexer = Lexer.init(a, source);
            const tokens = try lexer.tokenize();
            var parser = try Parser.init(a, tokens.items);
            const program = try parser.parse();
            try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

            var cg = codegen.Aarch64NativeCodegen.init(alloc, program);
            defer cg.deinit();
            cg.io = io_val;
            try cg.writeExecutable(out_path);

            // Ad-hoc sign so Apple Silicon executes the binary.
            var sign = try std.process.spawn(io_val, .{
                .argv = &.{ "/usr/bin/codesign", "--sign", "-", "--force", out_path },
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            });
            const sign_term = try sign.wait(io_val);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign_term);

            // Run once to warm macOS AMFI ad-hoc signature verification, then time execution.
            var best_ns: i128 = std.math.maxInt(i128);
            var run_idx: usize = 0;
            while (run_idx < 2) : (run_idx += 1) {
                var t0: std.c.timespec = undefined;
                var t1: std.c.timespec = undefined;
                _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t0);
                var child = try std.process.spawn(io_val, .{
                    .argv = &.{out_path},
                    .stdin = .ignore,
                    .stdout = .ignore,
                    .stderr = .ignore,
                });
                const term = try child.wait(io_val);
                _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t1);
                try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
                const ns = (@as(i128, t1.sec) - @as(i128, t0.sec)) * 1_000_000_000 + (@as(i128, t1.nsec) - @as(i128, t0.nsec));
                if (ns < best_ns) best_ns = ns;
            }
            return best_ns;
        }
    };

    const seq_bin = "/tmp/home_test_805_seq";
    const par_bin = "/tmp/home_test_805_par";
    defer std.Io.Dir.cwd().deleteFile(io, seq_bin) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, par_bin) catch {};

    const seq_ns = try Helper.compileAndTime(allocator, io, seq_source, seq_bin);
    const par_ns = try Helper.compileAndTime(allocator, io, par_source, par_bin);
    const speedup: f64 = @as(f64, @floatFromInt(seq_ns)) / @as(f64, @floatFromInt(@max(par_ns, 1)));
    std.debug.print("\n[native aarch64 #805] seq={d}ms par(8T)={d}ms speedup={d:.2}x\n", .{
        @divTrunc(seq_ns, 1_000_000),
        @divTrunc(par_ns, 1_000_000),
        speedup,
    });
    const cpus = std.Thread.getCpuCount() catch 1;
    if (cpus >= 4) {
        try testing.expect(speedup >= 4.0);
    }
}

test "allocator #797: native AArch64 binary allocates and auto-drops 10M small objects under fixed RSS ceiling" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // 10,000,000 iterations allocating a 64-byte heap object each iteration,
    // automatically freed at the end of every loop iteration by ownership drop.
    // Without deallocation, 10M * 4 KiB (mmap-per-object) would require ~40 GiB RSS.
    const source =
        \\fn main(): i64 {
        \\  let mut i = 0
        \\  while (i < 10000000) {
        \\    let obj = alloc(64)
        \\    i = i + 1
        \\  }
        \\  assert(i == 10000000)
        \\  return 0
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, source);
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    const out_bin = "/tmp/home_test_797_10m";
    defer std.Io.Dir.cwd().deleteFile(io, out_bin) catch {};

    var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
    defer cg.deinit();
    cg.io = io;
    try cg.writeExecutable(out_bin);

    var sign = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/codesign", "--sign", "-", "--force", out_bin },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const sign_term = try sign.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign_term);

    // Measure exact child peak RSS via wait4(..., &rusage).
    const c = struct {
        extern "c" fn fork() std.c.pid_t;
        extern "c" fn execv(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
        extern "c" fn _exit(status: c_int) noreturn;
        extern "c" fn wait4(pid: std.c.pid_t, status: *c_int, options: c_int, rusage: *std.c.rusage) std.c.pid_t;
    };

    var t0: std.c.timespec = undefined;
    var t1: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t0);

    const pid = c.fork();
    try testing.expect(pid >= 0);
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ out_bin, null };
        _ = c.execv(out_bin, &argv);
        c._exit(127);
    }

    var status: c_int = 0;
    var ru: std.c.rusage = std.mem.zeroes(std.c.rusage);
    const waited = c.wait4(pid, &status, 0, &ru);
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &t1);

    try testing.expectEqual(pid, waited);
    try testing.expectEqual(@as(c_int, 0), status);

    // On macOS, ru_maxrss is reported in bytes.
    const peak_rss_bytes: u64 = @intCast(ru.maxrss);
    const elapsed_ns = @max(@as(i128, 1), (@as(i128, t1.sec) - @as(i128, t0.sec)) * 1_000_000_000 + (@as(i128, t1.nsec) - @as(i128, t0.nsec)));
    const ns_per_op = @as(f64, @floatFromInt(elapsed_ns)) / 10_000_000.0;
    std.debug.print("\n[native aarch64 #797] 10M alloc+auto-drop: {d}ms ({d:.1}ns/op), peak_rss={d} KiB\n", .{
        @divTrunc(elapsed_ns, 1_000_000),
        ns_per_op,
        peak_rss_bytes / 1024,
    });
    // Must stay well under 32 MiB ceiling (vs ~40 GiB for mmap-per-object).
    try testing.expect(peak_rss_bytes < 32 * 1024 * 1024);
}

test "allocator #797: x86-64 native codegen emits size-class slab allocator and munmap syscall" {
    const allocator = testing.allocator;
    const source =
        \\fn main() -> i64 {
        \\  let p = alloc(48)
        \\  free(p)
        \\  let big = alloc(8192)
        \\  free(big)
        \\  return 0
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, source);
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var cg = codegen.NativeCodegen.init(allocator, program, null, null);
    defer cg.deinit();

    const code = try cg.generate();
    defer allocator.free(code);

    // Both runtime helpers must be emitted and registered.
    try testing.expect(cg.functions.contains("__home_heap_alloc"));
    try testing.expect(cg.functions.contains("__home_heap_free"));
    try testing.expect(cg.uses_heap_allocator);

    // Verify munmap syscall immediate is encoded inside `__home_heap_free`
    // (macOS: 0x02000049 little-endian; Linux: 0x0000000B).
    const munmap_imm: u32 = switch (builtin.os.tag) {
        .macos => 0x02000049,
        else => 11,
    };
    const imm_bytes = std.mem.toBytes(munmap_imm);
    const free_off = cg.functions.get("__home_heap_free").?;
    try testing.expect(std.mem.indexOf(u8, code[free_off..], &imm_bytes) != null);
    // And syscall opcode (0F 05) must appear inside `__home_heap_free`.
    try testing.expect(std.mem.indexOf(u8, code[free_off..], &.{ 0x0F, 0x05 }) != null);
}

test "allocator #797: NativeAllocator size-class slab throughput vs mmap-per-object" {
    var alloc = codegen.NativeAllocator.init();
    defer alloc.deinit();

    const iters: usize = 10_000_000;
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < iters) : (i += 1) {
        const p = alloc.alloc(48) orelse return error.OutOfMemory;
        p[0] = @truncate(i);
        sum +%= p[0];
        alloc.free(p);
    }
    try testing.expect(sum > 0);
    try testing.expectEqual(codegen.native_allocator.SLAB_SIZE, alloc.slab_bytes_mapped);
}

test "regalloc #801: NativeCodegen adopts LinearScanAllocator for callee-saved x64 GPR assignment" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, "fn main() -> i64 { return 0 }");
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();

    var cg = codegen.NativeCodegen.init(allocator, program, null, null);
    defer cg.deinit();

    const intervals = [_]codegen.LinearInterval{
        .{ .vreg = 0, .start = 0, .end = 3 },
        .{ .vreg = 1, .start = 1, .end = 10 },
        .{ .vreg = 2, .start = 1, .end = 12 },
        .{ .vreg = 3, .start = 2, .end = 14 },
        .{ .vreg = 4, .start = 2, .end = 20 },
        .{ .vreg = 5, .start = 2, .end = 7 }, // spills vreg 4
        .{ .vreg = 6, .start = 4, .end = 9 }, // reuses vreg 0's callee-saved register
    };

    const alloc = try cg.allocateLocalRegisters(&intervals);
    try testing.expect(alloc.isSpilled(4));
    const slot0 = alloc.getPhysicalRegister(0).?;
    const slot6 = alloc.getPhysicalRegister(6).?;
    try testing.expectEqual(slot0, slot6);
    try testing.expect(codegen.NativeCodegen.calleeSavedRegForSlot(slot0) != null);
}

/// A path in `tmp` that the code generators can write to on every host. Caller frees it.
fn temporaryPath(tmp: testing.TmpDir, name: []const u8) ![]u8 {
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    return std.fs.path.join(testing.allocator, &.{ directory, name });
}

test "format #796: ELF64 and Mach-O x86_64 emit PIE (ET_DYN / MH_PIE), symbols, and DWARF v4" {
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const code = [_]u8{ 0x55, 0x48, 0x89, 0xE5, 0x31, 0xC0, 0x5D, 0xC3 };
    const syms = [_]codegen.dwarf.FuncSymbol{
        .{ .name = "main", .code_offset = 0, .code_size = code.len, .decl_line = 1 },
    };
    const lines = [_]codegen.dwarf.LineEntry{
        .{ .address_offset = 0, .line = 1 },
        .{ .address_offset = 4, .line = 2 },
    };

    // 1. ELF64 x86_64 PIE executable (e_type == ET_DYN == 3) + DWARF sections
    const elf_path = try temporaryPath(tmp, "home_796_pie_x64.elf");
    defer allocator.free(elf_path);
    var ew = codegen.elf.ElfWriter.init(allocator, &code, &.{});
    ew.io = io;
    ew.symbols = &syms;
    ew.line_entries = &lines;
    ew.source_file = "sample.home";
    ew.comp_dir = "/tmp";
    try ew.write(elf_path);

    const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(io, elf_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(elf_bytes);
    try testing.expectEqualStrings("\x7FELF", elf_bytes[0..4]);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, elf_bytes[16..18], .little)); // ET_DYN (PIE)
    try testing.expect(std.mem.indexOf(u8, elf_bytes, ".debug_line") != null);
    try testing.expect(std.mem.indexOf(u8, elf_bytes, ".debug_info") != null);
    try testing.expect(std.mem.indexOf(u8, elf_bytes, ".symtab") != null);
    try testing.expect(std.mem.indexOf(u8, elf_bytes, "sample.home") != null);

    // 2. ELF64 relocatable object (e_type == ET_REL == 1)
    const elf_obj_path = try temporaryPath(tmp, "home_796_obj_x64.o");
    defer allocator.free(elf_obj_path);
    try ew.writeObject(elf_obj_path);
    const elf_obj_bytes = try std.Io.Dir.cwd().readFileAlloc(io, elf_obj_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(elf_obj_bytes);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, elf_obj_bytes[16..18], .little)); // ET_REL

    // 3. Mach-O x86_64 PIE executable (flags & MH_PIE != 0) + __DWARF
    const macho_path = try temporaryPath(tmp, "home_796_pie_x64.macho");
    defer allocator.free(macho_path);
    var mw = codegen.macho.MachOWriter.init(allocator, &code, &.{});
    mw.io = io;
    mw.symbols = &syms;
    mw.line_entries = &lines;
    mw.source_file = "sample.home";
    mw.comp_dir = "/tmp";
    try mw.write(macho_path);

    const macho_bytes = try std.Io.Dir.cwd().readFileAlloc(io, macho_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(macho_bytes);
    try testing.expectEqual(@as(u32, 0xfeedfacf), std.mem.readInt(u32, macho_bytes[0..4], .little));
    const flags = std.mem.readInt(u32, macho_bytes[24..28], .little);
    try testing.expect((flags & 0x00200000) != 0); // MH_PIE
    try testing.expect((flags & 0x00000004) != 0); // MH_DYLDLINK
    try testing.expect(std.mem.indexOf(u8, macho_bytes, "__DWARF") != null);
    try testing.expect(std.mem.indexOf(u8, macho_bytes, "__debug_line") != null);
}

test "format #796: macOS arm64 executable is PIE, uses libSystem (zero raw svc), and lldb breaks on Home source line" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const src_path = "/tmp/home_796_debug_demo.home";
    const bin_path = "/tmp/home_796_debug_demo";
    const source =
        \\fn compute(x: i64): i64 {
        \\  let doubled = x * 2
        \\  return doubled + 1
        \\}
        \\fn main(): i64 {
        \\  println("pie-libsystem-ok")
        \\  let r = compute(20)
        \\  return r
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = src_path, .data = source });
    defer std.Io.Dir.cwd().deleteFile(io, src_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, bin_path) catch {};

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var lexer = Lexer.init(a, source);
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
    defer cg.deinit();
    cg.io = io;
    try cg.setSourceRoot(src_path);
    try cg.writeExecutable(bin_path);

    // Ad-hoc sign so macOS executes the arm64 binary cleanly.
    const sign_res = try std.process.run(allocator, io, .{
        .argv = &.{ "codesign", "--sign", "-", "--force", bin_path },
    });
    defer allocator.free(sign_res.stdout);
    defer allocator.free(sign_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign_res.term);

    // 1. Run binary: verify libSystem `_write` + `_exit` work end-to-end.
    const run_res = try std.process.run(allocator, io, .{ .argv = &.{bin_path} });
    defer allocator.free(run_res.stdout);
    defer allocator.free(run_res.stderr);
    try testing.expectEqualStrings("pie-libsystem-ok\n", run_res.stdout);
    try testing.expectEqual(std.process.Child.Term{ .exited = 41 }, run_res.term);

    // 2. Verify `otool -hv` reports PIE.
    const otool_hv = try std.process.run(allocator, io, .{
        .argv = &.{ "otool", "-hv", bin_path },
    });
    defer allocator.free(otool_hv.stdout);
    defer allocator.free(otool_hv.stderr);
    try testing.expect(std.mem.indexOf(u8, otool_hv.stdout, "PIE") != null);

    // 3. Verify `otool -tV` disassembly contains ZERO raw `svc` syscalls.
    const otool_tv = try std.process.run(allocator, io, .{
        .argv = &.{ "otool", "-tV", bin_path },
    });
    defer allocator.free(otool_tv.stdout);
    defer allocator.free(otool_tv.stderr);
    try testing.expect(std.mem.indexOf(u8, otool_tv.stdout, "\tsvc\t") == null);

    // 4. Verify `dwarfdump --debug-line` resolves Home file & line numbers.
    const dd_res = try std.process.run(allocator, io, .{
        .argv = &.{ "dwarfdump", "--debug-line", bin_path },
    });
    defer allocator.free(dd_res.stdout);
    defer allocator.free(dd_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, dd_res.term);
    try testing.expect(std.mem.indexOf(u8, dd_res.stdout, "home_796_debug_demo.home") != null);

    // 5. Verify `lldb` sets a real resolved breakpoint on a Home source line!
    const lldb_res = try std.process.run(allocator, io, .{
        .argv = &.{ "lldb", "--batch", "-o", "b home_796_debug_demo.home:3", bin_path },
    });
    defer allocator.free(lldb_res.stdout);
    defer allocator.free(lldb_res.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, lldb_res.term);
    try testing.expect(std.mem.indexOf(u8, lldb_res.stdout, "Breakpoint 1: where =") != null);
    try testing.expect(std.mem.indexOf(u8, lldb_res.stdout, "`compute") != null);
    try testing.expect(std.mem.indexOf(u8, lldb_res.stdout, "at home_796_debug_demo.home:3") != null);
    try testing.expect(std.mem.indexOf(u8, lldb_res.stdout, "address = 0x") != null);
}

test "format #796: --emit=obj links with cc into working C+Home and standalone executables" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .macos) return error.SkipZigTest;

    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Case A: Home library functions called from a C driver via `cc home_lib.o driver.c -o app`.
    const lib_obj = "/tmp/home_796_lib.o";
    const c_driver = "/tmp/home_796_driver.c";
    const linked_app = "/tmp/home_796_linked_app";
    defer std.Io.Dir.cwd().deleteFile(io, lib_obj) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, c_driver) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, linked_app) catch {};

    const home_lib_src =
        \\fn home_add(a: i64, b: i64): i64 {
        \\  return a + b
        \\}
        \\fn home_mul_add(a: i64, b: i64, c: i64): i64 {
        \\  return home_add(a * b, c)
        \\}
    ;
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lexer = Lexer.init(a, home_lib_src);
        const tokens = try lexer.tokenize();
        var parser = try Parser.init(a, tokens.items);
        const program = try parser.parse();
        try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
        defer cg.deinit();
        cg.io = io;
        try cg.setSourceRoot("/tmp/home_796_lib.home");
        try cg.writeObject(lib_obj);
    }

    const driver_src =
        \\#include <stdio.h>
        \\extern long long home_add(long long a, long long b);
        \\extern long long home_mul_add(long long a, long long b, long long c);
        \\int main(void) {
        \\    long long r = home_mul_add(6, 7, 5);
        \\    printf("result=%lld\n", r);
        \\    return (r == 47) ? 0 : 1;
        \\}
        \\
    ;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = c_driver, .data = driver_src });

    const cc_a = try std.process.run(allocator, io, .{
        .argv = &.{ "cc", lib_obj, c_driver, "-o", linked_app },
    });
    defer allocator.free(cc_a.stdout);
    defer allocator.free(cc_a.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc_a.term);

    const run_a = try std.process.run(allocator, io, .{ .argv = &.{linked_app} });
    defer allocator.free(run_a.stdout);
    defer allocator.free(run_a.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, run_a.term);
    try testing.expectEqualStrings("result=47\n", run_a.stdout);

    // Case B: Home program with `main` + `println` (external `_write` relocation) linked by `cc`.
    const main_obj = "/tmp/home_796_main.o";
    const main_app = "/tmp/home_796_main_app";
    defer std.Io.Dir.cwd().deleteFile(io, main_obj) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, main_app) catch {};

    const home_main_src =
        \\fn main(): i64 {
        \\  println("linked-via-cc")
        \\  return 7
        \\}
    ;
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lexer = Lexer.init(a, home_main_src);
        const tokens = try lexer.tokenize();
        var parser = try Parser.init(a, tokens.items);
        const program = try parser.parse();
        try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
        defer cg.deinit();
        cg.io = io;
        try cg.setSourceRoot("/tmp/home_796_main.home");
        try cg.writeObject(main_obj);
    }

    const cc_b = try std.process.run(allocator, io, .{
        .argv = &.{ "cc", main_obj, "-o", main_app },
    });
    defer allocator.free(cc_b.stdout);
    defer allocator.free(cc_b.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc_b.term);

    const run_b = try std.process.run(allocator, io, .{ .argv = &.{main_app} });
    defer allocator.free(run_b.stdout);
    defer allocator.free(run_b.stderr);
    try testing.expectEqualStrings("linked-via-cc\n", run_b.stdout);
    try testing.expectEqual(std.process.Child.Term{ .exited = 7 }, run_b.term);
}

test "cross-compile #795: --target=x86_64-linux, aarch64-linux, x86_64-macos, aarch64-macos emit exact target formats and syscalls" {
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const source =
        \\fn compute(a: i64, b: i64): i64 {
        \\  return a * b + 2
        \\}
        \\fn main(): i64 {
        \\  print("cross-ok")
        \\  return compute(5, 8)
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lexer = Lexer.init(a, source);
    const tokens = try lexer.tokenize();
    var parser = try Parser.init(a, tokens.items);
    const program = try parser.parse();
    try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

    // 1. Cross-compile for x86_64-linux (ELF64 ET_DYN, EM_X86_64, Linux syscalls 1 & 60, ZERO macOS 0x2000001).
    const linux_x64_path = try temporaryPath(tmp, "home_795_x86_64_linux");
    defer allocator.free(linux_x64_path);
    {
        var tr = codegen.TypeRegistry.init(allocator);
        defer tr.deinit();
        var cg = codegen.NativeCodegen.init(allocator, program, null, &tr);
        defer cg.deinit();
        cg.io = io;
        cg.target = codegen.NativeTarget.parse("x86_64-linux").?;
        try cg.setSourceRoot("/tmp/home_795.home");
        try cg.writeExecutable(linux_x64_path);
    }
    const lx_bytes = try std.Io.Dir.cwd().readFileAlloc(io, linux_x64_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(lx_bytes);
    try testing.expectEqualStrings("\x7FELF", lx_bytes[0..4]);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, lx_bytes[16..18], .little)); // ET_DYN (PIE)
    try testing.expectEqual(@as(u16, 0x3E), std.mem.readInt(u16, lx_bytes[18..20], .little)); // EM_X86_64
    const macos_exit_le = std.mem.toBytes(@as(u32, 0x02000001));
    try testing.expect(std.mem.indexOf(u8, lx_bytes, &macos_exit_le) == null);
    try testing.expect(std.mem.indexOf(u8, lx_bytes, "cross-ok") != null);
    if (std.process.run(allocator, io, .{ .argv = &.{ "readelf", "-h", linux_x64_path } })) |re| {
        defer allocator.free(re.stdout);
        defer allocator.free(re.stderr);
        if (re.term == .exited and re.term.exited == 0) {
            try testing.expect(std.mem.indexOf(u8, re.stdout, "DYN") != null);
            try testing.expect(std.mem.indexOf(u8, re.stdout, "X86-64") != null);
        }
    } else |_| {}

    // 2. Cross-compile for aarch64-linux (ELF64 ET_DYN, EM_AARCH64, Linux `svc #0`, ZERO Darwin `svc #0x80`).
    const linux_arm64_path = try temporaryPath(tmp, "home_795_aarch64_linux");
    defer allocator.free(linux_arm64_path);
    {
        var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
        defer cg.deinit();
        cg.io = io;
        cg.target = codegen.NativeTarget.parse("aarch64-linux-gnu").?;
        try cg.setSourceRoot("/tmp/home_795.home");
        try cg.writeExecutable(linux_arm64_path);
    }
    const la_bytes = try std.Io.Dir.cwd().readFileAlloc(io, linux_arm64_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(la_bytes);
    try testing.expectEqualStrings("\x7FELF", la_bytes[0..4]);
    try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, la_bytes[16..18], .little)); // ET_DYN (PIE)
    try testing.expectEqual(@as(u16, 0xB7), std.mem.readInt(u16, la_bytes[18..20], .little)); // EM_AARCH64
    const svc0_le = std.mem.toBytes(@as(u32, 0xD4000001)); // svc #0
    const svc80_le = std.mem.toBytes(@as(u32, 0xD4001001)); // svc #0x80
    try testing.expect(std.mem.indexOf(u8, la_bytes, &svc0_le) != null);
    try testing.expect(std.mem.indexOf(u8, la_bytes, &svc80_le) == null);
    if (std.process.run(allocator, io, .{ .argv = &.{ "readelf", "-h", linux_arm64_path } })) |re| {
        defer allocator.free(re.stdout);
        defer allocator.free(re.stderr);
        if (re.term == .exited and re.term.exited == 0) {
            try testing.expect(std.mem.indexOf(u8, re.stdout, "DYN") != null);
            try testing.expect(std.mem.indexOf(u8, re.stdout, "AArch64") != null);
        }
    } else |_| {}

    // 3. Cross-compile for x86_64-macos (Mach-O CPU_TYPE_X86_64, MH_PIE, macOS syscalls).
    const macos_x64_path = try temporaryPath(tmp, "home_795_x86_64_macos");
    defer allocator.free(macos_x64_path);
    {
        var tr = codegen.TypeRegistry.init(allocator);
        defer tr.deinit();
        var cg = codegen.NativeCodegen.init(allocator, program, null, &tr);
        defer cg.deinit();
        cg.io = io;
        cg.target = codegen.NativeTarget.parse("x86_64-macos").?;
        try cg.setSourceRoot("/tmp/home_795.home");
        try cg.writeExecutable(macos_x64_path);
    }
    const mx_bytes = try std.Io.Dir.cwd().readFileAlloc(io, macos_x64_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(mx_bytes);
    try testing.expectEqual(@as(u32, 0xfeedfacf), std.mem.readInt(u32, mx_bytes[0..4], .little));
    try testing.expectEqual(@as(i32, 0x01000007), std.mem.readInt(i32, mx_bytes[4..8], .little)); // CPU_TYPE_X86_64
    try testing.expect((std.mem.readInt(u32, mx_bytes[24..28], .little) & 0x00200000) != 0); // MH_PIE
    try testing.expect(std.mem.indexOf(u8, mx_bytes, &macos_exit_le) != null);

    // 4. Cross-compile for aarch64-macos (Mach-O CPU_TYPE_ARM64, MH_PIE, libSystem linkage).
    const macos_arm64_path = try temporaryPath(tmp, "home_795_aarch64_macos");
    defer allocator.free(macos_arm64_path);
    {
        var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
        defer cg.deinit();
        cg.io = io;
        cg.target = codegen.NativeTarget.parse("aarch64-apple-darwin").?;
        try cg.setSourceRoot("/tmp/home_795.home");
        try cg.writeExecutable(macos_arm64_path);
    }
    const ma_bytes = try std.Io.Dir.cwd().readFileAlloc(io, macos_arm64_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(ma_bytes);
    try testing.expectEqual(@as(u32, 0xfeedfacf), std.mem.readInt(u32, ma_bytes[0..4], .little));
    try testing.expectEqual(@as(i32, 0x0100000c), std.mem.readInt(i32, ma_bytes[4..8], .little)); // CPU_TYPE_ARM64
    try testing.expect((std.mem.readInt(u32, ma_bytes[24..28], .little) & 0x00200000) != 0); // MH_PIE

    if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
        const sign_res = try std.process.run(allocator, io, .{
            .argv = &.{ "codesign", "--sign", "-", "--force", macos_arm64_path },
        });
        defer allocator.free(sign_res.stdout);
        defer allocator.free(sign_res.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign_res.term);

        const run_arm64 = try std.process.run(allocator, io, .{ .argv = &.{macos_arm64_path} });
        defer allocator.free(run_arm64.stdout);
        defer allocator.free(run_arm64.stderr);
        try testing.expectEqualStrings("cross-ok", run_arm64.stdout);
        try testing.expectEqual(std.process.Child.Term{ .exited = 42 }, run_arm64.term);
    }
}

test "http server #799: natively compile Home HTTP server using std/http, serve live HTTP request, and cross-compile x86_64-linux" {
    const allocator = testing.allocator;
    var threaded = std.Io.Threaded.init(allocator, .{ .environ = std.testing.environ });
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Cross-compile examples/http_server.home (which imports std/http) to x86_64-linux ELF64 PIE.
    const example_src = try std.Io.Dir.cwd().readFileAlloc(io, "examples/http_server.home", allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(example_src);
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lexer = Lexer.init(a, example_src);
        const tokens = try lexer.tokenize();
        var parser = try Parser.init(a, tokens.items);
        const program = try parser.parse();
        try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        const linux_http_bin = try temporaryPath(tmp, "home_799_http_server_x86_64_linux");
        defer allocator.free(linux_http_bin);
        var tr = codegen.TypeRegistry.init(allocator);
        defer tr.deinit();
        var cg = codegen.NativeCodegen.init(allocator, program, null, &tr);
        defer cg.deinit();
        cg.io = io;
        cg.target = codegen.NativeTarget.parse("x86_64-linux").?;
        try cg.setSourceRoot("examples/http_server.home");
        try cg.writeExecutable(linux_http_bin);

        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, linux_http_bin, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(bytes);
        try testing.expectEqualStrings("\x7FELF", bytes[0..4]);
        try testing.expectEqual(@as(u16, 3), std.mem.readInt(u16, bytes[16..18], .little)); // ET_DYN (PIE)
        try testing.expectEqual(@as(u16, 0x3E), std.mem.readInt(u16, bytes[18..20], .little)); // EM_X86_64
        try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 200 OK") != null);
        try testing.expect(std.mem.indexOf(u8, bytes, "Hello from Home native HTTP server!") != null);
    }

    // 2. Compile a one-shot Home HTTP server importing `std/http` to a native arm64 Mach-O PIE binary,
    //    start it, issue a real HTTP/1.1 request over 127.0.0.1, and verify response + clean exit.
    if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) {
        const oneshot_src =
            \\import std/http
            \\fn main(): i64 {
            \\  let server = http.listen(18799)
            \\  if (server < 0) {
            \\    return 2
            \\  }
            \\  let status = http.serve_once(server)
            \\  let closed = http.close(server)
            \\  return status
            \\}
        ;
        const bin_path = "/tmp/home_799_http_server_native";
        defer std.Io.Dir.cwd().deleteFile(io, bin_path) catch {};

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lexer = Lexer.init(a, oneshot_src);
        const tokens = try lexer.tokenize();
        var parser = try Parser.init(a, tokens.items);
        const program = try parser.parse();
        try testing.expectEqual(@as(usize, 0), parser.errors.items.len);

        var cg = codegen.Aarch64NativeCodegen.init(allocator, program);
        defer cg.deinit();
        cg.io = io;
        try cg.setSourceRoot("examples/http_server.home");
        try cg.writeExecutable(bin_path);

        const sign = try std.process.run(allocator, io, .{
            .argv = &.{ "codesign", "--sign", "-", "--force", bin_path },
        });
        defer allocator.free(sign.stdout);
        defer allocator.free(sign.stderr);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, sign.term);

        var child = try std.process.spawn(io, .{ .argv = &.{bin_path} });
        errdefer child.kill(io);

        // Connect over real loopback TCP with short retry while server binds.
        const c = struct {
            const sockaddr_in = extern struct {
                sin_len: u8 = 16,
                sin_family: u8 = 2, // AF_INET
                sin_port: u16,
                sin_addr: u32,
                sin_zero: [8]u8 = @splat(0),
            };
            extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
            extern "c" fn connect(fd: c_int, addr: *const sockaddr_in, len: u32) c_int;
            extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
            extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
            extern "c" fn close(fd: c_int) c_int;
            extern "c" fn usleep(usec: u32) c_int;
        };

        var sock: c_int = -1;
        var addr = c.sockaddr_in{
            .sin_port = std.mem.nativeToBig(u16, 18799),
            .sin_addr = std.mem.nativeToBig(u32, 0x7F000001), // 127.0.0.1
        };
        var attempt: usize = 0;
        while (attempt < 50) : (attempt += 1) {
            const fd = c.socket(2, 1, 0);
            if (fd >= 0) {
                if (c.connect(fd, &addr, @sizeOf(c.sockaddr_in)) == 0) {
                    sock = fd;
                    break;
                }
                _ = c.close(fd);
            }
            _ = c.usleep(10_000);
        }
        try testing.expect(sock >= 0);
        defer _ = c.close(sock);

        const req = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n";
        try testing.expect(c.write(sock, req.ptr, req.len) > 0);

        var resp_buf: [512]u8 = undefined;
        var total: usize = 0;
        while (total < resp_buf.len) {
            const n = c.read(sock, resp_buf[total..].ptr, resp_buf.len - total);
            if (n <= 0) break;
            total += @intCast(n);
        }
        const resp = resp_buf[0..total];
        try testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 200 OK\r\n"));
        try testing.expect(std.mem.indexOf(u8, resp, "\r\n\r\nHello from Home native HTTP server!\n") != null);

        const term = try child.wait(io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    }
}
