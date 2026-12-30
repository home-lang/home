//! Seeded deterministic differential fuzzer and `ddmin` statement shrinker
//! for comparing Home compiler backends / optimization levels (RFC 0003 Wave 2).
//!
//! Generates guaranteed-terminating, well-typed `.home` integer programs,
//! provides an in-process reference interpreter (`evalProgram`), normalizes
//! differential outcomes, and delta-debugs failing statement lists down to
//! a minimal reproducer.

const std = @import("std");

pub const BinOp = enum {
    add,
    sub,
    mul,
    xor_op,
};

pub const Stmt = struct {
    /// Destination slot `0..7`.
    dst: u8,
    lhs: u8,
    rhs: u8,
    op: BinOp,
    imm: i32,
    use_imm: bool,
};

pub const Program = struct {
    stmts: []Stmt,
    return_slot: u8,

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        allocator.free(self.stmts);
    }
};

pub const Outcome = union(enum) {
    ok: i64,
    compile_error,
    runtime_trap,
    timeout,

    pub fn eql(a: Outcome, b: Outcome) bool {
        return switch (a) {
            .ok => |va| switch (b) {
                .ok => |vb| va == vb,
                else => false,
            },
            .compile_error => b == .compile_error,
            .runtime_trap => b == .runtime_trap,
            .timeout => b == .timeout,
        };
    }
};

fn splitMix(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

/// Generate a deterministic, well-typed, guaranteed-terminating program of
/// `stmt_count` statements from `seed`.
pub fn generateProgramAlloc(allocator: std.mem.Allocator, seed: u64, stmt_count: usize) !Program {
    var rng = seed;
    const stmts = try allocator.alloc(Stmt, stmt_count);
    const ops = [_]BinOp{ .add, .sub, .mul, .xor_op };

    for (stmts) |*st| {
        const r = splitMix(&rng);
        st.* = .{
            .dst = @intCast(r & 7),
            .lhs = @intCast((r >> 3) & 7),
            .rhs = @intCast((r >> 6) & 7),
            .op = ops[@intCast((r >> 9) & 3)],
            .imm = @as(i32, @intCast((r >> 12) & 0x1f)) - 16,
            .use_imm = ((r >> 18) & 1) == 1,
        };
    }

    return .{
        .stmts = stmts,
        .return_slot = @intCast(splitMix(&rng) & 7),
    };
}

/// Reference semantics for `Program` (wrapping 64-bit integer arithmetic so
/// generated programs never hit UB or non-termination).
pub fn evalProgram(prog: Program) i64 {
    var regs: [8]i64 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
    for (prog.stmts) |st| {
        const a = regs[st.lhs & 7];
        const b: i64 = if (st.use_imm) st.imm else regs[st.rhs & 7];
        regs[st.dst & 7] = switch (st.op) {
            .add => a +% b,
            .sub => a -% b,
            .mul => a *% b,
            .xor_op => a ^ b,
        };
    }
    return regs[prog.return_slot & 7];
}

/// Render `Program` as valid, self-contained `.home` source text.
pub fn renderHomeSourceAlloc(allocator: std.mem.Allocator, prog: Program) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "fn main() -> i64 {\n");
    for (0..8) |i| {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "    let mut r{d}: i64 = {d}\n", .{ i, i }) catch unreachable;
        try out.appendSlice(allocator, line);
    }
    for (prog.stmts) |st| {
        const op_sym = switch (st.op) {
            .add => "+%",
            .sub => "-%",
            .mul => "*%",
            .xor_op => "^",
        };
        var buf: [96]u8 = undefined;
        const line = if (st.use_imm)
            std.fmt.bufPrint(&buf, "    r{d} = r{d} {s} ({d})\n", .{ st.dst, st.lhs, op_sym, st.imm }) catch unreachable
        else
            std.fmt.bufPrint(&buf, "    r{d} = r{d} {s} r{d}\n", .{ st.dst, st.lhs, op_sym, st.rhs }) catch unreachable;
        try out.appendSlice(allocator, line);
    }
    {
        var buf: [64]u8 = undefined;
        const ret_line = std.fmt.bufPrint(&buf, "    return r{d}\n}}\n", .{prog.return_slot}) catch unreachable;
        try out.appendSlice(allocator, ret_line);
    }
    return out.toOwnedSlice(allocator);
}

/// Delta-debugging (`ddmin`) statement shrinker: deletes subsets of statements
/// while `isMismatch(ctx, candidate)` remains `true`, returning a newly allocated
/// minimal `Program`.
pub fn shrinkProgramAlloc(
    allocator: std.mem.Allocator,
    original: Program,
    ctx: anytype,
    comptime isMismatch: fn (@TypeOf(ctx), Program) bool,
) !Program {
    var current = try allocator.dupe(Stmt, original.stmts);
    errdefer allocator.free(current);

    if (!isMismatch(ctx, .{ .stmts = current, .return_slot = original.return_slot })) {
        return .{ .stmts = current, .return_slot = original.return_slot };
    }

    var gran: usize = 2;
    while (current.len >= 1) {
        const chunk_len = @max(@as(usize, 1), current.len / gran);
        var reduced = false;
        var start: usize = 0;

        while (start < current.len) {
            const end = @min(current.len, start + chunk_len);
            const new_len = current.len - (end - start);
            const cand = try allocator.alloc(Stmt, new_len);
            @memcpy(cand[0..start], current[0..start]);
            @memcpy(cand[start..], current[end..]);

            if (isMismatch(ctx, .{ .stmts = cand, .return_slot = original.return_slot })) {
                allocator.free(current);
                current = cand;
                gran = @max(@as(usize, 2), gran - 1);
                reduced = true;
                break;
            }
            allocator.free(cand);
            start = end;
        }

        if (!reduced) {
            if (gran >= current.len) break;
            gran = @min(current.len, gran * 2);
        }
    }

    return .{
        .stmts = current,
        .return_slot = original.return_slot,
    };
}

test "diff_fuzz: generates valid Home source and shrinks failing differential bug to 1 statement" {
    const alloc = std.testing.allocator;
    var prog = try generateProgramAlloc(alloc, 1234567, 24);
    defer prog.deinit(alloc);

    // Inject a synthetic backend bug on a live write to `return_slot`.
    prog.stmts[prog.stmts.len - 1] = .{
        .dst = prog.return_slot,
        .lhs = 2,
        .rhs = 3,
        .op = .xor_op,
        .imm = 0,
        .use_imm = false,
    };

    const BuggyOracle = struct {
        fn evalBuggy(p: Program) Outcome {
            var regs: [8]i64 = .{ 0, 1, 2, 3, 4, 5, 6, 7 };
            for (p.stmts) |st| {
                const a = regs[st.lhs & 7];
                const b: i64 = if (st.use_imm) st.imm else regs[st.rhs & 7];
                regs[st.dst & 7] = switch (st.op) {
                    .add => a +% b,
                    .sub => a -% b,
                    .mul => a *% b,
                    .xor_op => (a ^ b) +% 1, // injected miscompile!
                };
            }
            return .{ .ok = regs[p.return_slot & 7] };
        }

        fn mismatches(_: void, p: Program) bool {
            const ref = Outcome{ .ok = evalProgram(p) };
            const buggy = evalBuggy(p);
            return !Outcome.eql(ref, buggy);
        }
    };

    try std.testing.expect(BuggyOracle.mismatches({}, prog));

    var shrunk = try shrinkProgramAlloc(alloc, prog, {}, BuggyOracle.mismatches);
    defer shrunk.deinit(alloc);

    // ddmin must isolate the single miscompiled xor_op statement!
    try std.testing.expectEqual(@as(usize, 1), shrunk.stmts.len);
    try std.testing.expectEqual(BinOp.xor_op, shrunk.stmts[0].op);

    const src = try renderHomeSourceAlloc(alloc, shrunk);
    defer alloc.free(src);
    try std.testing.expect(std.mem.indexOf(u8, src, "fn main() -> i64") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, " ^ ") != null);
}
