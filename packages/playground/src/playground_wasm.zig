// Home Browser Playground Compiler (wasm32-freestanding entry point)
// Runs the real Home lexer, parser, and WebAssembly code generator inside
// the browser with zero OS or filesystem dependencies.

const std = @import("std");
const builtin = @import("builtin");
const lexer = @import("lexer");
const ast = @import("ast");
const parser = @import("parser");
const wasm_codegen = @import("wasm_codegen");

const backing_allocator = if (builtin.target.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.page_allocator;

var compile_arena: ?std.heap.ArenaAllocator = null;
var last_wasm: []const u8 = &.{};
var last_wat: []const u8 = &.{};
var last_ast: []const u8 = &.{};
var last_error: []const u8 = &.{};

fn resetArena() std.mem.Allocator {
    if (compile_arena) |*a| {
        a.deinit();
    }
    compile_arena = std.heap.ArenaAllocator.init(backing_allocator);
    last_wasm = &.{};
    last_wat = &.{};
    last_ast = &.{};
    last_error = &.{};
    return compile_arena.?.allocator();
}

pub export fn alloc(len: usize) ?[*]u8 {
    if (len == 0) return null;
    const slice = backing_allocator.alloc(u8, len) catch return null;
    return slice.ptr;
}

pub export fn free(ptr: ?[*]u8, len: usize) void {
    const p = ptr orelse return;
    if (len == 0) return;
    backing_allocator.free(p[0..len]);
}

pub export fn get_wasm_ptr() [*]const u8 {
    return last_wasm.ptr;
}

pub export fn get_wasm_len() usize {
    return last_wasm.len;
}

pub export fn get_wat_ptr() [*]const u8 {
    return last_wat.ptr;
}

pub export fn get_wat_len() usize {
    return last_wat.len;
}

pub export fn get_ast_ptr() [*]const u8 {
    return last_ast.ptr;
}

pub export fn get_ast_len() usize {
    return last_ast.len;
}

pub export fn get_error_ptr() [*]const u8 {
    return last_error.ptr;
}

pub export fn get_error_len() usize {
    return last_error.len;
}

fn formatAstSummary(allocator: std.mem.Allocator, program: *const ast.Program) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    errdefer buf.deinit();
    const w = &buf.writer;
    try w.print("Program ({d} top-level statements)\n", .{program.statements.len});
    for (program.statements, 0..) |stmt, idx| {
        switch (stmt) {
            .FnDecl => |f| {
                try w.print("  [{d}] FnDecl `{s}` ({d} params", .{ idx, f.name, f.params.len });
                if (f.return_type) |rt| {
                    try w.print(" -> {s}", .{rt});
                }
                try w.print(", {d} body stmts)\n", .{f.body.statements.len});
            },
            .LetDecl => |l| {
                try w.print("  [{d}] LetDecl `{s}` (mut={})\n", .{ idx, l.name, l.is_mutable });
            },
            else => {
                try w.print("  [{d}] {s}\n", .{ idx, @tagName(stmt) });
            },
        }
    }
    return buf.toOwnedSlice();
}

fn formatParseErrors(allocator: std.mem.Allocator, errs: []const parser.ParseErrorInfo) []const u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    const w = &buf.writer;
    for (errs, 0..) |e, i| {
        if (i > 0) w.writeByte('\n') catch {};
        w.print("Parse error at {d}:{d}: {s}", .{ e.line, e.column, e.message }) catch {};
    }
    return buf.toOwnedSlice() catch "Parse error";
}

/// Compile Home source code in UTF-8 memory `[src_ptr .. src_ptr + src_len]`
/// into a runnable WASI WebAssembly module.
/// Returns 0 on success, non-zero on lex/parse/codegen error (details in get_error_*).
pub export fn compile_home(src_ptr: ?[*]const u8, src_len: usize) i32 {
    const max_source_bytes: usize = 4 * 1024 * 1024;
    const allocator = resetArena();

    if (src_len > max_source_bytes) {
        last_error = "Source exceeds maximum allowed size (4 MiB)";
        return 1;
    }

    const source: []const u8 = if (src_len == 0)
        ""
    else if (src_ptr) |ptr|
        ptr[0..src_len]
    else {
        last_error = "Null source pointer with non-zero length";
        return 1;
    };

    var lex = lexer.Lexer.init(allocator, source);
    const tokens = lex.tokenize() catch |err| {
        last_error = std.fmt.allocPrint(allocator, "Lex error: {s}", .{@errorName(err)}) catch "Lex error";
        return 1;
    };

    var p = parser.Parser.init(allocator, tokens.items) catch |err| {
        last_error = std.fmt.allocPrint(allocator, "Parser init error: {s}", .{@errorName(err)}) catch "Parser init error";
        return 2;
    };

    const program = p.parse() catch |err| {
        if (p.errors.items.len > 0) {
            last_error = formatParseErrors(allocator, p.errors.items);
        } else {
            last_error = std.fmt.allocPrint(allocator, "Parse error: {s}", .{@errorName(err)}) catch "Parse error";
        }
        return 3;
    };

    if (p.errors.items.len > 0) {
        last_error = formatParseErrors(allocator, p.errors.items);
        return 3;
    }

    last_ast = formatAstSummary(allocator, program) catch "";

    var cg = wasm_codegen.WasmCodegen.init(allocator);
    const compiled = cg.compile(program) catch |err| {
        last_error = std.fmt.allocPrint(allocator, "WASM codegen error: {s}", .{@errorName(err)}) catch "WASM codegen error";
        return 4;
    };

    last_wasm = compiled.wasm;
    last_wat = compiled.wat;
    return 0;
}
