const std = @import("std");
const builtin = @import("builtin");
const native_os = builtin.os.tag;
const ast = @import("ast");
const ir = @import("ir");
pub const byte_load_opt = @import("byte_load_opt.zig");
pub const MergeWitness = byte_load_opt.MergeWitness;
pub const matchByteLoadTree = byte_load_opt.matchByteLoadTree;

/// Optimization pass manager
///
/// Manages and executes optimization passes in the correct order.
/// Supports multiple optimization levels (O0, O1, O2, O3) similar to LLVM.
pub const PassManager = struct {
    allocator: std.mem.Allocator,
    passes: std.ArrayList(*Pass),
    optimization_level: OptimizationLevel,
    stats: OptimizationStats,

    pub const OptimizationLevel = enum {
        O0, // No optimization
        O1, // Basic optimizations
        O2, // Moderate optimizations
        O3, // Aggressive optimizations
        Os, // Optimize for size
    };

    pub const OptimizationStats = struct {
        constant_folds: usize,
        dead_code_removed: usize,
        functions_inlined: usize,
        loops_unrolled: usize,
        redundant_loads_eliminated: usize,
        allocations_elided: usize,
        loops_vectorized: usize,
        functions_merged: usize,
        total_passes_run: usize,
        total_time_ms: i64,

        pub fn init() OptimizationStats {
            return .{
                .constant_folds = 0,
                .dead_code_removed = 0,
                .functions_inlined = 0,
                .loops_unrolled = 0,
                .redundant_loads_eliminated = 0,
                .allocations_elided = 0,
                .loops_vectorized = 0,
                .functions_merged = 0,
                .total_passes_run = 0,
                .total_time_ms = 0,
            };
        }

        pub fn print(self: *const OptimizationStats) void {
            std.debug.print("\n=== Optimization Statistics ===\n", .{});
            std.debug.print("Constant folds:          {d}\n", .{self.constant_folds});
            std.debug.print("Dead code removed:       {d}\n", .{self.dead_code_removed});
            std.debug.print("Functions inlined:       {d}\n", .{self.functions_inlined});
            std.debug.print("Loops unrolled:          {d}\n", .{self.loops_unrolled});
            std.debug.print("Redundant loads elim:    {d}\n", .{self.redundant_loads_eliminated});
            std.debug.print("Allocations elided:      {d}\n", .{self.allocations_elided});
            std.debug.print("Loops vectorized:        {d}\n", .{self.loops_vectorized});
            std.debug.print("Functions merged:        {d}\n", .{self.functions_merged});
            std.debug.print("Total passes run:        {d}\n", .{self.total_passes_run});
            std.debug.print("Total time:              {d}ms\n", .{self.total_time_ms});
            std.debug.print("===============================\n\n", .{});
        }
    };

    pub fn init(allocator: std.mem.Allocator, level: OptimizationLevel) PassManager {
        return .{
            .allocator = allocator,
            .passes = .empty,
            .optimization_level = level,
            .stats = OptimizationStats.init(),
        };
    }

    pub fn deinit(self: *PassManager) void {
        for (self.passes.items) |pass| {
            pass.deinit();
            self.allocator.destroy(pass);
        }
        self.passes.deinit(self.allocator);
    }

    /// Add a pass to the manager
    pub fn addPass(self: *PassManager, pass: *Pass) !void {
        try self.passes.append(self.allocator, pass);
    }

    /// Configure passes based on optimization level
    pub fn configureForLevel(self: *PassManager) !void {
        switch (self.optimization_level) {
            .O0 => {
                // No optimizations
            },
            .O1 => {
                try self.addBasicPasses();
            },
            .O2 => {
                try self.addBasicPasses();
                try self.addModeratePasses();
            },
            .O3 => {
                try self.addBasicPasses();
                try self.addModeratePasses();
                try self.addAggressivePasses();
            },
            .Os => {
                try self.addBasicPasses();
                try self.addSizeOptimizationPasses();
            },
        }
    }

    fn addBasicPasses(self: *PassManager) !void {
        // Constant folding and propagation
        const const_fold = try self.allocator.create(Pass);
        const_fold.* = Pass.constantFolding(self.allocator);
        try self.addPass(const_fold);

        // Dead code elimination
        const dce = try self.allocator.create(Pass);
        dce.* = Pass.deadCodeElimination(self.allocator);
        try self.addPass(dce);

        // Common subexpression elimination
        const cse = try self.allocator.create(Pass);
        cse.* = Pass.commonSubexpressionElimination(self.allocator);
        try self.addPass(cse);
    }

    fn addModeratePasses(self: *PassManager) !void {
        // Function inlining
        const inline_pass = try self.allocator.create(Pass);
        inline_pass.* = Pass.inlining(self.allocator, 50); // Inline functions < 50 instructions
        try self.addPass(inline_pass);

        // Loop optimization
        const loop_opt = try self.allocator.create(Pass);
        loop_opt.* = Pass.loopOptimization(self.allocator);
        try self.addPass(loop_opt);

        // Redundancy elimination
        const redundancy = try self.allocator.create(Pass);
        redundancy.* = Pass.redundancyElimination(self.allocator);
        try self.addPass(redundancy);
    }

    fn addAggressivePasses(self: *PassManager) !void {
        // Aggressive inlining
        const aggressive_inline = try self.allocator.create(Pass);
        aggressive_inline.* = Pass.inlining(self.allocator, 200);
        try self.addPass(aggressive_inline);

        // Loop unrolling
        const loop_unroll = try self.allocator.create(Pass);
        loop_unroll.* = Pass.loopUnrolling(self.allocator, 8);
        try self.addPass(loop_unroll);

        // Escape analysis
        const escape = try self.allocator.create(Pass);
        escape.* = Pass.escapeAnalysis(self.allocator);
        try self.addPass(escape);

        // Vectorization
        const vector = try self.allocator.create(Pass);
        vector.* = Pass.vectorization(self.allocator);
        try self.addPass(vector);
    }

    fn addSizeOptimizationPasses(self: *PassManager) !void {
        // Focus on code size reduction
        const merge_funcs = try self.allocator.create(Pass);
        merge_funcs.* = Pass.functionMerging(self.allocator);
        try self.addPass(merge_funcs);
    }

    /// Cross-platform nanosecond timestamp for timing
    fn getNanoTimestamp() i128 {
        if (comptime native_os == .windows) {
            const ntdll = std.os.windows.ntdll;
            var counter: i64 = undefined;
            var freq: i64 = undefined;
            _ = ntdll.RtlQueryPerformanceCounter(&counter);
            _ = ntdll.RtlQueryPerformanceFrequency(&freq);
            return @divFloor(@as(i128, counter) * std.time.ns_per_s, @as(i128, freq));
        } else if (comptime native_os == .linux) {
            const linux = std.os.linux;
            var ts: linux.timespec = .{ .sec = 0, .nsec = 0 };
            _ = linux.clock_gettime(.MONOTONIC, &ts);
            return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
        } else {
            var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
            _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
            return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
        }
    }

    /// Run all passes on a program
    pub fn runOnProgram(self: *PassManager, program: *ast.Program) !void {
        const start_ns = getNanoTimestamp();

        var changed = true;
        var iteration: usize = 0;

        // Run passes until fixed point (no more changes)
        while (changed and iteration < 10) : (iteration += 1) {
            changed = false;

            for (self.passes.items) |pass| {
                const pass_changed = try pass.run(program, &self.stats);
                changed = changed or pass_changed;
                self.stats.total_passes_run += 1;
            }
        }

        const end_ns = getNanoTimestamp();
        const elapsed_ns = end_ns - start_ns;
        self.stats.total_time_ms = @intCast(@divFloor(elapsed_ns, std.time.ns_per_ms));
    }

    /// Print optimization statistics
    pub fn printStats(self: *PassManager) void {
        self.stats.print();
    }
};

/// Base optimization pass
pub const Pass = struct {
    name: []const u8,
    kind: PassKind,
    allocator: std.mem.Allocator,
    config: PassConfig,
    /// Monotonic counter for generated CSE temporaries so names never collide
    /// across nested blocks or repeated fixed-point pass iterations.
    cse_counter: usize = 0,

    pub const PassKind = enum {
        ConstantFolding,
        DeadCodeElimination,
        CommonSubexpressionElimination,
        Inlining,
        LoopOptimization,
        LoopUnrolling,
        RedundancyElimination,
        EscapeAnalysis,
        Vectorization,
        FunctionMerging,
    };

    pub const PassConfig = union(PassKind) {
        ConstantFolding: void,
        DeadCodeElimination: void,
        CommonSubexpressionElimination: void,
        Inlining: struct { threshold: usize },
        LoopOptimization: void,
        LoopUnrolling: struct { max_iterations: usize },
        RedundancyElimination: void,
        EscapeAnalysis: void,
        Vectorization: void,
        FunctionMerging: void,
    };

    pub fn constantFolding(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Constant Folding",
            .kind = .ConstantFolding,
            .allocator = allocator,
            .config = .{ .ConstantFolding = {} },
        };
    }

    pub fn deadCodeElimination(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Dead Code Elimination",
            .kind = .DeadCodeElimination,
            .allocator = allocator,
            .config = .{ .DeadCodeElimination = {} },
        };
    }

    pub fn commonSubexpressionElimination(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Common Subexpression Elimination",
            .kind = .CommonSubexpressionElimination,
            .allocator = allocator,
            .config = .{ .CommonSubexpressionElimination = {} },
        };
    }

    pub fn inlining(allocator: std.mem.Allocator, threshold: usize) Pass {
        return .{
            .name = "Function Inlining",
            .kind = .Inlining,
            .allocator = allocator,
            .config = .{ .Inlining = .{ .threshold = threshold } },
        };
    }

    pub fn loopOptimization(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Loop Optimization",
            .kind = .LoopOptimization,
            .allocator = allocator,
            .config = .{ .LoopOptimization = {} },
        };
    }

    pub fn loopUnrolling(allocator: std.mem.Allocator, max_iterations: usize) Pass {
        return .{
            .name = "Loop Unrolling",
            .kind = .LoopUnrolling,
            .allocator = allocator,
            .config = .{ .LoopUnrolling = .{ .max_iterations = max_iterations } },
        };
    }

    pub fn redundancyElimination(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Redundancy Elimination",
            .kind = .RedundancyElimination,
            .allocator = allocator,
            .config = .{ .RedundancyElimination = {} },
        };
    }

    pub fn escapeAnalysis(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Escape Analysis",
            .kind = .EscapeAnalysis,
            .allocator = allocator,
            .config = .{ .EscapeAnalysis = {} },
        };
    }

    pub fn vectorization(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Vectorization",
            .kind = .Vectorization,
            .allocator = allocator,
            .config = .{ .Vectorization = {} },
        };
    }

    pub fn functionMerging(allocator: std.mem.Allocator) Pass {
        return .{
            .name = "Function Merging",
            .kind = .FunctionMerging,
            .allocator = allocator,
            .config = .{ .FunctionMerging = {} },
        };
    }

    pub fn deinit(self: *Pass) void {
        _ = self;
    }

    /// Run the pass on a program
    pub fn run(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        return switch (self.kind) {
            .ConstantFolding => try self.runConstantFolding(program, stats),
            .DeadCodeElimination => try self.runDeadCodeElimination(program, stats),
            .CommonSubexpressionElimination => try self.runCSE(program, stats),
            .Inlining => try self.runInlining(program, stats),
            .LoopOptimization => try self.runLoopOptimization(program, stats),
            .LoopUnrolling => try self.runLoopUnrolling(program, stats),
            .RedundancyElimination => try self.runRedundancyElimination(program, stats),
            .EscapeAnalysis => try self.runEscapeAnalysis(program, stats),
            .Vectorization => try self.runVectorization(program, stats),
            .FunctionMerging => try self.runFunctionMerging(program, stats),
        };
    }

    fn runConstantFolding(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;

        for (program.statements) |*stmt| {
            const stmt_changed = try self.foldStmt(stmt, stats);
            changed = changed or stmt_changed;
        }

        return changed;
    }

    fn foldStmt(self: *Pass, stmt: *ast.Stmt, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;
        switch (stmt.*) {
            .LetDecl => |let_decl| {
                if (let_decl.value) |init_expr| {
                    const folded = try foldExpr(init_expr, stats);
                    changed = changed or folded;
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |expr| {
                    const folded = try foldExpr(expr, stats);
                    changed = changed or folded;
                }
            },
            .FnDecl => |func| {
                for (func.body.statements) |*body_stmt| {
                    const stmt_changed = try self.foldStmt(body_stmt, stats);
                    changed = changed or stmt_changed;
                }
            },
            .IfStmt => |if_stmt| {
                const cond_folded = try foldExpr(if_stmt.condition, stats);
                changed = changed or cond_folded;
                for (if_stmt.then_block.statements) |*body_stmt| {
                    const stmt_changed = try self.foldStmt(body_stmt, stats);
                    changed = changed or stmt_changed;
                }
                if (if_stmt.else_block) |else_block| {
                    for (else_block.statements) |*body_stmt| {
                        const stmt_changed = try self.foldStmt(body_stmt, stats);
                        changed = changed or stmt_changed;
                    }
                }
            },
            .WhileStmt => |while_stmt| {
                changed = (try foldExpr(while_stmt.condition, stats)) or changed;
                for (while_stmt.body.statements) |*body_stmt| {
                    changed = (try self.foldStmt(body_stmt, stats)) or changed;
                }
            },
            .ForStmt => |for_stmt| {
                changed = (try foldExpr(for_stmt.iterable, stats)) or changed;
                for (for_stmt.body.statements) |*body_stmt| {
                    changed = (try self.foldStmt(body_stmt, stats)) or changed;
                }
            },
            .BlockStmt => |blk| {
                for (blk.statements) |*body_stmt| {
                    changed = (try self.foldStmt(body_stmt, stats)) or changed;
                }
            },
            .ExprStmt => |expr| {
                const folded = try foldExpr(expr, stats);
                changed = changed or folded;
            },
            else => {},
        }

        return changed;
    }

    fn foldExpr(expr: *ast.Expr, stats: *PassManager.OptimizationStats) anyerror!bool {
        switch (expr.*) {
            .BinaryExpr => |bin| {
                // Recurse bottom-up so nested constant trees like `(1 + 2) + 3` fold in one pass.
                var sub_changed = try foldExpr(bin.left, stats);
                sub_changed = (try foldExpr(bin.right, stats)) or sub_changed;

                // Try to fold binary operations with constant operands
                const left_is_const = isConstant(bin.left);
                const right_is_const = isConstant(bin.right);

                if (left_is_const and right_is_const) {
                    const folded = try evaluateBinaryOp(bin);
                    if (folded) |value| {
                        expr.* = .{ .IntegerLiteral = .{ .value = value, .node = bin.node } };
                        stats.constant_folds += 1;
                        return true;
                    }
                }

                // Algebraic simplifications
                // x + 0 = x, x * 1 = x, x * 0 = 0, etc. Only apply when
                // the right operand is an *integer* literal; the float
                // path would need IEEE-754 semantics (0.0 * x is NOT x if
                // x is NaN) and isn't handled here.
                if (right_is_const and bin.right.* == .IntegerLiteral) {
                    if (bin.right.IntegerLiteral.value == 0) {
                        switch (bin.op) {
                            .Add, .Sub => {
                                expr.* = bin.left.*;
                                stats.constant_folds += 1;
                                return true;
                            },
                            .Mul => {
                                // Only fold `x * 0 -> 0` when `x` is pure (cannot have side effects or trap).
                                if (isPureSimpleExpr(bin.left)) {
                                    expr.* = .{ .IntegerLiteral = .{ .value = 0, .node = bin.node } };
                                    stats.constant_folds += 1;
                                    return true;
                                }
                            },
                            else => {},
                        }
                    } else if (bin.right.IntegerLiteral.value == 1) {
                        switch (bin.op) {
                            .Mul, .Div => {
                                expr.* = bin.left.*;
                                stats.constant_folds += 1;
                                return true;
                            },
                            else => {},
                        }
                    }
                }
                return sub_changed;
            },
            .UnaryExpr => |un| {
                const sub_changed = try foldExpr(un.operand, stats);
                if (un.op == .Neg and un.operand.* == .IntegerLiteral) {
                    if (std.math.negate(un.operand.IntegerLiteral.value)) |neg_val| {
                        expr.* = .{ .IntegerLiteral = .{ .value = neg_val, .node = un.node } };
                        stats.constant_folds += 1;
                        return true;
                    } else |_| {}
                } else if (un.op == .Not and un.operand.* == .BooleanLiteral) {
                    expr.* = .{ .BooleanLiteral = .{ .value = !un.operand.BooleanLiteral.value, .node = un.node } };
                    stats.constant_folds += 1;
                    return true;
                }
                return sub_changed;
            },
            .CallExpr => |call| {
                var sub_changed = try foldExpr(call.callee, stats);
                for (call.args) |arg| {
                    sub_changed = (try foldExpr(arg, stats)) or sub_changed;
                }
                for (call.named_args) |na| {
                    sub_changed = (try foldExpr(na.value, stats)) or sub_changed;
                }
                return sub_changed;
            },
            .IndexExpr => |idx| {
                var sub_changed = try foldExpr(idx.array, stats);
                sub_changed = (try foldExpr(idx.index, stats)) or sub_changed;
                return sub_changed;
            },
            .MemberExpr => |mem| return try foldExpr(mem.object, stats),
            .AssignmentExpr => |assign| return try foldExpr(assign.value, stats),
            .TernaryExpr => |te| {
                var sub_changed = try foldExpr(te.condition, stats);
                sub_changed = (try foldExpr(te.true_val, stats)) or sub_changed;
                sub_changed = (try foldExpr(te.false_val, stats)) or sub_changed;
                return sub_changed;
            },
            .IfExpr => |ie| {
                var sub_changed = try foldExpr(ie.condition, stats);
                sub_changed = (try foldExpr(ie.then_branch, stats)) or sub_changed;
                sub_changed = (try foldExpr(ie.else_branch, stats)) or sub_changed;
                return sub_changed;
            },
            else => {},
        }

        return false;
    }

    fn isConstant(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .IntegerLiteral => true,
            else => false,
        };
    }

    fn isConstantAny(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .IntegerLiteral, .FloatLiteral, .BooleanLiteral => true,
            else => false,
        };
    }

    fn isPureSimpleExpr(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .IntegerLiteral, .FloatLiteral, .BooleanLiteral, .StringLiteral, .Identifier => true,
            .UnaryExpr => |u| (u.op == .Neg or u.op == .Not or u.op == .BitNot) and isPureSimpleExpr(u.operand),
            .BinaryExpr => |b| (b.op != .Div and b.op != .Mod) and isPureSimpleExpr(b.left) and isPureSimpleExpr(b.right),
            else => false,
        };
    }

    fn evaluateBinaryOp(bin: *const ast.BinaryExpr) !?i128 {
        if (bin.left.* != .IntegerLiteral or bin.right.* != .IntegerLiteral) {
            return null;
        }

        const left = bin.left.IntegerLiteral.value;
        const right = bin.right.IntegerLiteral.value;

        return switch (bin.op) {
            .Add => std.math.add(i128, left, right) catch return null,
            .Sub => std.math.sub(i128, left, right) catch return null,
            .Mul => std.math.mul(i128, left, right) catch return null,
            .Div => if (right != 0 and !(left == std.math.minInt(i128) and right == -1)) @divTrunc(left, right) else null,
            .Mod => if (right != 0 and !(left == std.math.minInt(i128) and right == -1)) @rem(left, right) else null,
            else => null,
        };
    }

    fn runDeadCodeElimination(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;

        for (program.statements) |*stmt| {
            const stmt_changed = try self.eliminateDeadCodeInStmt(stmt, stats);
            changed = changed or stmt_changed;
        }

        return changed;
    }

    fn eliminateDeadCodeInStmt(self: *Pass, stmt: *ast.Stmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        switch (stmt.*) {
            .FnDecl => |func| {
                return try self.eliminateDeadCodeInBlock(func.body, stats);
            },
            .IfStmt => |if_stmt| {
                var changed = false;

                if (if_stmt.condition.* == .BooleanLiteral) {
                    const cond_val = if_stmt.condition.BooleanLiteral.value;
                    if (cond_val) {
                        if (if_stmt.else_block) |eb| {
                            if (eb.statements.len > 0) {
                                stats.dead_code_removed += eb.statements.len;
                                for (eb.statements) |s| ast.Program.deinitStmt(s, self.allocator);
                                self.allocator.free(eb.statements);
                                eb.statements = &.{};
                                changed = true;
                            }
                        }
                    } else {
                        if (if_stmt.then_block.statements.len > 0) {
                            stats.dead_code_removed += if_stmt.then_block.statements.len;
                            for (if_stmt.then_block.statements) |s| ast.Program.deinitStmt(s, self.allocator);
                            self.allocator.free(if_stmt.then_block.statements);
                            if_stmt.then_block.statements = &.{};
                            changed = true;
                        }
                    }
                }

                changed = try self.eliminateDeadCodeInBlock(if_stmt.then_block, stats) or changed;
                if (if_stmt.else_block) |else_block| {
                    changed = try self.eliminateDeadCodeInBlock(else_block, stats) or changed;
                }

                return changed;
            },
            .WhileStmt => |while_stmt| {
                return try self.eliminateDeadCodeInBlock(while_stmt.body, stats);
            },
            .BlockStmt => |block| {
                return try self.eliminateDeadCodeInBlock(block, stats);
            },
            else => return false,
        }
    }

    fn eliminateDeadCodeInBlock(self: *Pass, block: *ast.BlockStmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;
        var found_terminator = false;
        var dead_code_start: ?usize = null;

        for (block.statements, 0..) |*stmt, i| {
            if (found_terminator) {
                if (dead_code_start == null) {
                    dead_code_start = i;
                }
                stats.dead_code_removed += 1;
                changed = true;
                continue;
            }

            switch (stmt.*) {
                .ReturnStmt, .BreakStmt, .ContinueStmt => {
                    found_terminator = true;
                },
                else => {},
            }

            const nested_changed = try self.eliminateDeadCodeInStmt(stmt, stats);
            changed = changed or nested_changed;
        }

        // Deinit dead statements and reallocate the kept slice so allocator
        // free-size invariants always hold in `Program.deinit`.
        if (dead_code_start) |start| {
            for (block.statements[start..]) |dead_stmt| {
                ast.Program.deinitStmt(dead_stmt, self.allocator);
            }
            const kept = try self.allocator.alloc(ast.Stmt, start);
            @memcpy(kept, block.statements[0..start]);
            self.allocator.free(block.statements);
            block.statements = kept;
        }

        return changed;
    }

    fn runCSE(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        // CSE is complex and requires:
        // 1. Expression hashing/equality checking
        // 2. Tracking which expressions are available at each point
        // 3. Creating temporary variables to store results
        // 4. Replacing duplicate expressions with variable references
        //
        // For now, we implement a simple version that tracks expressions
        // within a single basic block (function body)

        var changed = false;

        for (program.statements) |*stmt| {
            const stmt_changed = try self.cseInStmt(stmt, stats);
            changed = changed or stmt_changed;
        }

        return changed;
    }

    fn cseInStmt(self: *Pass, stmt: *ast.Stmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        switch (stmt.*) {
            .FnDecl => |func| {
                return try self.cseInBlock(func.body, stats);
            },
            .IfStmt => |if_stmt| {
                var changed = false;
                changed = try self.cseInBlock(if_stmt.then_block, stats) or changed;
                if (if_stmt.else_block) |else_block| {
                    changed = try self.cseInBlock(else_block, stats) or changed;
                }
                return changed;
            },
            .WhileStmt => |while_stmt| {
                return try self.cseInBlock(while_stmt.body, stats);
            },
            .BlockStmt => |block| {
                return try self.cseInBlock(block, stats);
            },
            else => return false,
        }
    }

    const TempVarInfo = struct {
        temp_name: []const u8,
        first_expr: *ast.Expr,
        count: usize,
        name_transferred: bool = false,
    };

    fn collectBlockWrittenOrDeclaredVars(self: *Pass, stmts: []const ast.Stmt, written: *std.StringHashMap(void)) anyerror!void {
        for (stmts) |stmt| {
            switch (stmt) {
                .LetDecl => |ld| {
                    try written.put(ld.name, {});
                    if (ld.value) |v| try self.collectExprWrittenVars(v, written);
                },
                .ExprStmt => |e| try self.collectExprWrittenVars(e, written),
                .ReturnStmt => |r| if (r.value) |v| try self.collectExprWrittenVars(v, written),
                .IfStmt => |i| {
                    try self.collectExprWrittenVars(i.condition, written);
                    try self.collectBlockWrittenOrDeclaredVars(i.then_block.statements, written);
                    if (i.else_block) |eb| try self.collectBlockWrittenOrDeclaredVars(eb.statements, written);
                },
                .WhileStmt => |w| {
                    try self.collectExprWrittenVars(w.condition, written);
                    try self.collectBlockWrittenOrDeclaredVars(w.body.statements, written);
                },
                .ForStmt => |f| {
                    try written.put(f.iterator, {});
                    try self.collectExprWrittenVars(f.iterable, written);
                    try self.collectBlockWrittenOrDeclaredVars(f.body.statements, written);
                },
                .BlockStmt => |b| try self.collectBlockWrittenOrDeclaredVars(b.statements, written),
                else => {},
            }
        }
    }

    fn collectExprWrittenVars(self: *Pass, expr: *const ast.Expr, written: *std.StringHashMap(void)) anyerror!void {
        switch (expr.*) {
            .AssignmentExpr => |assign| {
                if (assign.target.* == .Identifier) {
                    try written.put(assign.target.Identifier.name, {});
                } else {
                    try self.collectExprWrittenVars(assign.target, written);
                }
                try self.collectExprWrittenVars(assign.value, written);
            },
            .BinaryExpr => |bin| {
                try self.collectExprWrittenVars(bin.left, written);
                try self.collectExprWrittenVars(bin.right, written);
            },
            .UnaryExpr => |un| try self.collectExprWrittenVars(un.operand, written),
            .CallExpr => |call| {
                try self.collectExprWrittenVars(call.callee, written);
                for (call.args) |arg| try self.collectExprWrittenVars(arg, written);
            },
            else => {},
        }
    }

    fn exprUsesAnyVar(expr: *const ast.Expr, vars: *const std.StringHashMap(void)) bool {
        return switch (expr.*) {
            .Identifier => |id| vars.contains(id.name),
            .BinaryExpr => |bin| exprUsesAnyVar(bin.left, vars) or exprUsesAnyVar(bin.right, vars),
            .UnaryExpr => |un| exprUsesAnyVar(un.operand, vars),
            else => false,
        };
    }

    fn cloneExprShallowDeep(self: *Pass, expr: *const ast.Expr) anyerror!*ast.Expr {
        const copy = try self.allocator.create(ast.Expr);
        errdefer self.allocator.destroy(copy);
        switch (expr.*) {
            .BinaryExpr => |bin| {
                const l = try self.cloneExprShallowDeep(bin.left);
                errdefer ast.Program.deinitExpr(l, self.allocator);
                const r = try self.cloneExprShallowDeep(bin.right);
                errdefer ast.Program.deinitExpr(r, self.allocator);
                const new_bin = try self.allocator.create(ast.BinaryExpr);
                new_bin.* = .{ .node = bin.node, .op = bin.op, .left = l, .right = r };
                copy.* = .{ .BinaryExpr = new_bin };
            },
            .UnaryExpr => |un| {
                const op = try self.cloneExprShallowDeep(un.operand);
                errdefer ast.Program.deinitExpr(op, self.allocator);
                const new_un = try self.allocator.create(ast.UnaryExpr);
                new_un.* = .{ .node = un.node, .op = un.op, .operand = op };
                copy.* = .{ .UnaryExpr = new_un };
            },
            .IndexExpr => |idx| {
                const arr = try self.cloneExprShallowDeep(idx.array);
                errdefer ast.Program.deinitExpr(arr, self.allocator);
                const index = try self.cloneExprShallowDeep(idx.index);
                errdefer ast.Program.deinitExpr(index, self.allocator);
                const new_idx = try self.allocator.create(ast.IndexExpr);
                new_idx.* = .{ .node = idx.node, .array = arr, .index = index };
                copy.* = .{ .IndexExpr = new_idx };
            },
            .MemberExpr => |mem| {
                const obj = try self.cloneExprShallowDeep(mem.object);
                errdefer ast.Program.deinitExpr(obj, self.allocator);
                const new_mem = try self.allocator.create(ast.MemberExpr);
                new_mem.* = .{ .node = mem.node, .object = obj, .member = mem.member, .is_static = mem.is_static };
                copy.* = .{ .MemberExpr = new_mem };
            },
            .CallExpr => |call| {
                const callee = try self.cloneExprShallowDeep(call.callee);
                errdefer ast.Program.deinitExpr(callee, self.allocator);
                const new_args = try self.allocator.alloc(*ast.Expr, call.args.len);
                var cloned_args: usize = 0;
                errdefer {
                    for (new_args[0..cloned_args]) |a| ast.Program.deinitExpr(a, self.allocator);
                    self.allocator.free(new_args);
                }
                for (call.args, 0..) |arg, i| {
                    new_args[i] = try self.cloneExprShallowDeep(arg);
                    cloned_args += 1;
                }
                const new_named = if (call.named_args.len > 0) blk: {
                    const na_slice = try self.allocator.alloc(ast.NamedArg, call.named_args.len);
                    var cloned_na: usize = 0;
                    errdefer {
                        for (na_slice[0..cloned_na]) |na| ast.Program.deinitExpr(na.value, self.allocator);
                        self.allocator.free(na_slice);
                    }
                    for (call.named_args, 0..) |na, i| {
                        na_slice[i] = .{
                            .name = na.name,
                            .value = try self.cloneExprShallowDeep(na.value),
                        };
                        cloned_na += 1;
                    }
                    break :blk na_slice;
                } else &.{};
                const new_call = try self.allocator.create(ast.CallExpr);
                new_call.* = .{
                    .node = call.node,
                    .callee = callee,
                    .args = new_args,
                    .named_args = new_named,
                };
                copy.* = .{ .CallExpr = new_call };
            },
            .TernaryExpr => |te| {
                const cond = try self.cloneExprShallowDeep(te.condition);
                errdefer ast.Program.deinitExpr(cond, self.allocator);
                const tv = try self.cloneExprShallowDeep(te.true_val);
                errdefer ast.Program.deinitExpr(tv, self.allocator);
                const fv = try self.cloneExprShallowDeep(te.false_val);
                errdefer ast.Program.deinitExpr(fv, self.allocator);
                const new_te = try self.allocator.create(ast.TernaryExpr);
                new_te.* = .{ .node = te.node, .condition = cond, .true_val = tv, .false_val = fv };
                copy.* = .{ .TernaryExpr = new_te };
            },
            .IfExpr => |ie| {
                const cond = try self.cloneExprShallowDeep(ie.condition);
                errdefer ast.Program.deinitExpr(cond, self.allocator);
                const tb = try self.cloneExprShallowDeep(ie.then_branch);
                errdefer ast.Program.deinitExpr(tb, self.allocator);
                const eb = try self.cloneExprShallowDeep(ie.else_branch);
                errdefer ast.Program.deinitExpr(eb, self.allocator);
                const new_ie = try self.allocator.create(ast.IfExpr);
                new_ie.* = .{ .node = ie.node, .condition = cond, .then_branch = tb, .else_branch = eb };
                copy.* = .{ .IfExpr = new_ie };
            },
            .TypeCastExpr => |tc| {
                const val = try self.cloneExprShallowDeep(tc.value);
                errdefer ast.Program.deinitExpr(val, self.allocator);
                const new_tc = try self.allocator.create(ast.TypeCastExpr);
                new_tc.* = .{ .node = tc.node, .value = val, .target_type = tc.target_type };
                copy.* = .{ .TypeCastExpr = new_tc };
            },
            .ArrayLiteral => |arr| {
                const elems = try self.allocator.alloc(*ast.Expr, arr.elements.len);
                var cloned_n: usize = 0;
                errdefer {
                    for (elems[0..cloned_n]) |el| ast.Program.deinitExpr(el, self.allocator);
                    self.allocator.free(elems);
                }
                for (arr.elements, 0..) |el, i| {
                    elems[i] = try self.cloneExprShallowDeep(el);
                    cloned_n += 1;
                }
                const new_arr = try self.allocator.create(ast.ArrayLiteral);
                new_arr.* = .{ .node = arr.node, .elements = elems };
                copy.* = .{ .ArrayLiteral = new_arr };
            },
            .TupleExpr => |tup| {
                const elems = try self.allocator.alloc(*ast.Expr, tup.elements.len);
                var cloned_n: usize = 0;
                errdefer {
                    for (elems[0..cloned_n]) |el| ast.Program.deinitExpr(el, self.allocator);
                    self.allocator.free(elems);
                }
                for (tup.elements, 0..) |el, i| {
                    elems[i] = try self.cloneExprShallowDeep(el);
                    cloned_n += 1;
                }
                const new_tup = try self.allocator.create(ast.TupleExpr);
                new_tup.* = .{ .node = tup.node, .elements = elems };
                copy.* = .{ .TupleExpr = new_tup };
            },
            else => copy.* = expr.*,
        }
        return copy;
    }

    fn cseInBlock(self: *Pass, block: *ast.BlockStmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        // Collect variables written or locally declared in this block so we never
        // hoist an expression to block start before its dependencies are initialized
        // or across a mutation.
        var unsafe_vars = std.StringHashMap(void).init(self.allocator);
        defer unsafe_vars.deinit();
        try self.collectBlockWrittenOrDeclaredVars(block.statements, &unsafe_vars);

        var expr_map = std.StringHashMap(TempVarInfo).init(self.allocator);
        defer {
            var iter = expr_map.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                // Only free `temp_name` if it was NOT transferred into the AST!
                if (!entry.value_ptr.name_transferred) {
                    self.allocator.free(entry.value_ptr.temp_name);
                }
            }
            expr_map.deinit();
        }

        var changed = false;

        // Pass 1: Identify duplicate pure expressions safe to hoist to block start
        for (block.statements) |stmt| {
            try self.findDuplicateExprs(stmt, &expr_map, &unsafe_vars, &self.cse_counter);
        }

        // Snapshot cloned initializers BEFORE Pass 2 mutates `first_expr` in place
        // (avoids emitting self-referential `let _cse_0 = _cse_0`).
        var hoisted_inits = std.StringHashMap(*ast.Expr).init(self.allocator);
        defer hoisted_inits.deinit();
        {
            var iter = expr_map.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.count > 1) {
                    const cloned_init = try self.cloneExprShallowDeep(entry.value_ptr.first_expr);
                    try hoisted_inits.put(entry.value_ptr.temp_name, cloned_init);
                }
            }
        }

        // Pass 2: Replace expressions with temp variable references
        for (block.statements) |*stmt| {
            const stmt_changed = try self.replaceWithTempVars(stmt, &expr_map);
            changed = changed or stmt_changed;
        }

        // Pass 3: Insert temp variable declarations at the beginning
        if (changed) {
            var new_stmts = try std.ArrayList(ast.Stmt).initCapacity(self.allocator, block.statements.len + expr_map.count());
            defer new_stmts.deinit(self.allocator);

            var iter = expr_map.iterator();
            while (iter.next()) |entry| {
                if (entry.value_ptr.count > 1) {
                    const init_expr = hoisted_inits.get(entry.value_ptr.temp_name) orelse continue;
                    const loc = switch (init_expr.*) {
                        .BinaryExpr => |bin| bin.node.loc,
                        .IntegerLiteral => |int| int.node.loc,
                        .Identifier => |id| id.node.loc,
                        else => ast.SourceLocation{ .line = 0, .column = 0 },
                    };
                    const let_decl = try ast.LetDecl.init(
                        self.allocator,
                        entry.value_ptr.temp_name,
                        null,
                        init_expr,
                        false,
                        loc,
                    );
                    entry.value_ptr.name_transferred = true;
                    try new_stmts.append(self.allocator, ast.Stmt{ .LetDecl = let_decl });
                    stats.dead_code_removed += 1;
                }
            }

            for (block.statements) |stmt| {
                try new_stmts.append(self.allocator, stmt);
            }

            const old_stmts = block.statements;
            block.statements = try new_stmts.toOwnedSlice(self.allocator);
            if (old_stmts.len > 0) self.allocator.free(old_stmts);
        }

        return changed;
    }

    fn findDuplicateExprs(
        self: *Pass,
        stmt: ast.Stmt,
        expr_map: *std.StringHashMap(TempVarInfo),
        unsafe_vars: *const std.StringHashMap(void),
        temp_counter: *usize,
    ) anyerror!void {
        switch (stmt) {
            .ExprStmt => |expr| {
                try self.trackExpr(expr, expr_map, unsafe_vars, temp_counter);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    try self.trackExpr(val, expr_map, unsafe_vars, temp_counter);
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    try self.trackExpr(val, expr_map, unsafe_vars, temp_counter);
                }
            },
            else => {},
        }
    }

    fn trackExpr(
        self: *Pass,
        expr: *ast.Expr,
        expr_map: *std.StringHashMap(TempVarInfo),
        unsafe_vars: *const std.StringHashMap(void),
        temp_counter: *usize,
    ) anyerror!void {
        if (expr.* != .BinaryExpr) return;

        const bin_expr = expr.BinaryExpr;
        // Exclude Div/Mod and shifts because hoisting them before guards can trap unconditionally.
        const is_pure = switch (bin_expr.op) {
            .Add, .Sub, .Mul,
            .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq,
            .BitAnd, .BitOr, .BitXor => true,
            else => false,
        };

        if (is_pure and !exprUsesAnyVar(expr, unsafe_vars)) {
            if (try self.exprToString(expr.*)) |expr_str| {
                defer self.allocator.free(expr_str);

                const entry = try expr_map.getOrPut(expr_str);
                if (!entry.found_existing) {
                    const temp_name = try std.fmt.allocPrint(self.allocator, "_cse_{d}", .{temp_counter.*});
                    errdefer self.allocator.free(temp_name);
                    temp_counter.* += 1;

                    const key_copy = try self.allocator.dupe(u8, expr_str);
                    entry.key_ptr.* = key_copy;
                    entry.value_ptr.* = .{
                        .temp_name = temp_name,
                        .first_expr = expr,
                        .count = 1,
                    };
                } else {
                    entry.value_ptr.count += 1;
                }
            }
        }

        try self.trackExpr(bin_expr.left, expr_map, unsafe_vars, temp_counter);
        try self.trackExpr(bin_expr.right, expr_map, unsafe_vars, temp_counter);
    }

    fn replaceWithTempVars(
        self: *Pass,
        stmt: *ast.Stmt,
        expr_map: *std.StringHashMap(TempVarInfo),
    ) anyerror!bool {
        switch (stmt.*) {
            .ExprStmt => |expr| {
                return try self.replaceExpr(expr, expr_map);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    return try self.replaceExpr(val, expr_map);
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    return try self.replaceExpr(val, expr_map);
                }
            },
            else => {},
        }
        return false;
    }

    fn replaceExpr(
        self: *Pass,
        expr: *ast.Expr,
        expr_map: *std.StringHashMap(TempVarInfo),
    ) anyerror!bool {
        if (try self.exprToString(expr.*)) |expr_str| {
            defer self.allocator.free(expr_str);

            if (expr_map.getPtr(expr_str)) |info| {
                if (info.count > 1) {
                    const loc = switch (expr.*) {
                        .BinaryExpr => |bin| bin.node.loc,
                        .IntegerLiteral => |int| int.node.loc,
                        .Identifier => |id| id.node.loc,
                        else => ast.SourceLocation{ .line = 0, .column = 0 },
                    };
                    info.name_transferred = true;
                    expr.* = ast.Expr{
                        .Identifier = ast.Identifier.init(info.temp_name, loc),
                    };
                    return true;
                }
            }
        }

        // Recursively replace in subexpressions
        var changed = false;
        switch (expr.*) {
            .BinaryExpr => |bin_expr| {
                changed = try self.replaceExpr(bin_expr.left, expr_map) or changed;
                changed = try self.replaceExpr(bin_expr.right, expr_map) or changed;
            },
            .UnaryExpr => |un_expr| {
                changed = try self.replaceExpr(un_expr.operand, expr_map) or changed;
            },
            .CallExpr => |call| {
                for (call.args) |arg| {
                    changed = try self.replaceExpr(arg, expr_map) or changed;
                }
            },
            else => {},
        }
        return changed;
    }

    fn analyzeStmtForCSE(self: *Pass, stmt: ast.Stmt, expr_count: *std.StringHashMap(usize)) anyerror!void {
        switch (stmt) {
            .ExprStmt => |expr| {
                try self.analyzeExprForCSE(expr.*, expr_count);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    try self.analyzeExprForCSE(val.*, expr_count);
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    try self.analyzeExprForCSE(val.*, expr_count);
                }
            },
            .IfStmt => |if_stmt| {
                try self.analyzeExprForCSE(if_stmt.condition.*, expr_count);
            },
            .WhileStmt => |while_stmt| {
                try self.analyzeExprForCSE(while_stmt.condition.*, expr_count);
            },
            else => {},
        }
    }

    fn analyzeExprForCSE(self: *Pass, expr: ast.Expr, expr_count: *std.StringHashMap(usize)) anyerror!void {
        switch (expr) {
            .BinaryExpr => |bin_expr| {
                const is_pure = switch (bin_expr.op) {
                    .Add, .Sub, .Mul,
                    .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq,
                    .BitAnd, .BitOr, .BitXor, .LeftShift, .RightShift => true,
                    else => false,
                };

                if (is_pure) {
                    if (try self.exprToString(expr)) |expr_str| {
                        defer self.allocator.free(expr_str);

                        const entry = try expr_count.getOrPut(expr_str);
                        if (!entry.found_existing) {
                            const key_copy = try self.allocator.dupe(u8, expr_str);
                            entry.key_ptr.* = key_copy;
                            entry.value_ptr.* = 1;
                        } else {
                            entry.value_ptr.* += 1;
                        }
                    }
                }

                try self.analyzeExprForCSE(bin_expr.left.*, expr_count);
                try self.analyzeExprForCSE(bin_expr.right.*, expr_count);
            },
            .UnaryExpr => |un_expr| {
                try self.analyzeExprForCSE(un_expr.operand.*, expr_count);
            },
            .CallExpr => |call| {
                for (call.args) |arg| {
                    try self.analyzeExprForCSE(arg.*, expr_count);
                }
            },
            else => {},
        }
    }

    /// Canonical string key for pure hashable expressions. Returns `null` if any
    /// subexpression is unsupported or potentially side-effecting (never aliases
    /// distinct expressions as `"?"`).
    fn exprToString(self: *Pass, expr: ast.Expr) anyerror!?[]const u8 {
        switch (expr) {
            .BinaryExpr => |bin_expr| {
                const op_str: []const u8 = switch (bin_expr.op) {
                    .Add => "+",
                    .Sub => "-",
                    .Mul => "*",
                    .Equal => "==",
                    .NotEqual => "!=",
                    .Less => "<",
                    .LessEq => "<=",
                    .Greater => ">",
                    .GreaterEq => ">=",
                    .BitAnd => "&",
                    .BitOr => "|",
                    .BitXor => "^",
                    .LeftShift => "<<",
                    .RightShift => ">>",
                    else => return null,
                };
                const left_str = (try self.exprToString(bin_expr.left.*)) orelse return null;
                defer self.allocator.free(left_str);
                const right_str = (try self.exprToString(bin_expr.right.*)) orelse return null;
                defer self.allocator.free(right_str);

                return try std.fmt.allocPrint(self.allocator, "({s}{s}{s})", .{ left_str, op_str, right_str });
            },
            .Identifier => |id| {
                return try std.fmt.allocPrint(self.allocator, "{s}", .{id.name});
            },
            .IntegerLiteral => |int_lit| {
                return try std.fmt.allocPrint(self.allocator, "{d}", .{int_lit.value});
            },
            else => return null,
        }
    }

    fn runInlining(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        const threshold = switch (self.config) {
            .Inlining => |cfg| cfg.threshold,
            else => return false,
        };

        var changed = false;

        // Build a map of function names to their declarations
        var fn_map = std.StringHashMap(*ast.FnDecl).init(self.allocator);
        defer fn_map.deinit();

        // First pass: collect all function declarations
        for (program.statements) |stmt| {
            if (stmt == .FnDecl) {
                const fn_decl = stmt.FnDecl;
                // Only inline small, non-async, non-test functions
                if (!fn_decl.is_async and !fn_decl.is_test) {
                    const size = try self.estimateFunctionSize(fn_decl);
                    if (size <= threshold) {
                        try fn_map.put(fn_decl.name, fn_decl);
                    }
                }
            }
        }

        // Second pass: inline function calls in statements with active-call-stack cycle guard
        var active_fns = std.StringHashMap(void).init(self.allocator);
        defer active_fns.deinit();
        for (program.statements) |stmt| {
            const stmt_changed = try self.inlineInStmt(stmt, &fn_map, &active_fns, stats);
            changed = changed or stmt_changed;
        }

        return changed;
    }

    fn estimateFunctionSize(self: *Pass, fn_decl: *ast.FnDecl) !usize {
        _ = self;
        // Simple heuristic: count statements in the function body
        var size: usize = 0;

        for (fn_decl.body.statements) |stmt| {
            size += 1;
            // Count nested statements in control flow
            switch (stmt) {
                .IfStmt => |if_stmt| {
                    size += if_stmt.then_block.statements.len;
                    if (if_stmt.else_block) |else_block| {
                        size += else_block.statements.len;
                    }
                },
                .WhileStmt => |while_stmt| {
                    size += while_stmt.body.statements.len;
                },
                .ForStmt => |for_stmt| {
                    size += for_stmt.body.statements.len;
                },
                else => {},
            }
        }

        return size;
    }

    fn inlineInStmt(
        self: *Pass,
        stmt: ast.Stmt,
        fn_map: *std.StringHashMap(*ast.FnDecl),
        active_fns: *std.StringHashMap(void),
        stats: *PassManager.OptimizationStats,
    ) anyerror!bool {
        var changed = false;

        switch (stmt) {
            .FnDecl => |fn_decl| {
                try active_fns.put(fn_decl.name, {});
                defer _ = active_fns.remove(fn_decl.name);
                for (fn_decl.body.statements) |body_stmt| {
                    changed = try self.inlineInStmt(body_stmt, fn_map, active_fns, stats) or changed;
                }
            },
            .BlockStmt => |blk| {
                for (blk.statements) |body_stmt| {
                    changed = try self.inlineInStmt(body_stmt, fn_map, active_fns, stats) or changed;
                }
            },
            .ExprStmt => |expr_stmt| {
                changed = try self.inlineInExpr(expr_stmt, fn_map, active_fns, stats) or changed;
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    changed = try self.inlineInExpr(val, fn_map, active_fns, stats) or changed;
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    changed = try self.inlineInExpr(val, fn_map, active_fns, stats) or changed;
                }
            },
            .IfStmt => |if_stmt| {
                changed = try self.inlineInExpr(if_stmt.condition, fn_map, active_fns, stats) or changed;
                for (if_stmt.then_block.statements) |then_stmt| {
                    changed = try self.inlineInStmt(then_stmt, fn_map, active_fns, stats) or changed;
                }
                if (if_stmt.else_block) |else_block| {
                    for (else_block.statements) |else_stmt| {
                        changed = try self.inlineInStmt(else_stmt, fn_map, active_fns, stats) or changed;
                    }
                }
            },
            .WhileStmt => |while_stmt| {
                changed = try self.inlineInExpr(while_stmt.condition, fn_map, active_fns, stats) or changed;
                for (while_stmt.body.statements) |body_stmt| {
                    changed = try self.inlineInStmt(body_stmt, fn_map, active_fns, stats) or changed;
                }
            },
            .ForStmt => |for_stmt| {
                changed = try self.inlineInExpr(for_stmt.iterable, fn_map, active_fns, stats) or changed;
                for (for_stmt.body.statements) |body_stmt| {
                    changed = try self.inlineInStmt(body_stmt, fn_map, active_fns, stats) or changed;
                }
            },
            else => {},
        }

        return changed;
    }

    fn inlineInExpr(
        self: *Pass,
        expr: *ast.Expr,
        fn_map: *std.StringHashMap(*ast.FnDecl),
        active_fns: *std.StringHashMap(void),
        stats: *PassManager.OptimizationStats,
    ) anyerror!bool {
        var changed = false;

        switch (expr.*) {
            .CallExpr => |call| {
                // Check if this is a simple function call (callee is identifier)
                if (call.callee.* == .Identifier) {
                    const fn_name = call.callee.Identifier.name;
                    if (!active_fns.contains(fn_name)) {
                        if (fn_map.get(fn_name)) |fn_decl| {
                            // Check if argument count matches
                            if (call.args.len == fn_decl.params.len and call.named_args.len == 0) {
                                // Only inline if the function has a single return statement,
                                // is non-recursive (direct or mutual), and doesn't duplicate side-effecting arguments.
                                if (try self.canInlineFunction(fn_decl)) {
                                    const return_stmt = fn_decl.body.statements[0].ReturnStmt;
                                    if (return_stmt.value) |ret_expr| {
                                        var calls_active = exprCallsName(ret_expr, fn_name);
                                        if (!calls_active) {
                                            var ait = active_fns.keyIterator();
                                            while (ait.next()) |active_name| {
                                                if (exprCallsName(ret_expr, active_name.*)) {
                                                    calls_active = true;
                                                    break;
                                                }
                                            }
                                        }
                                        if (!calls_active) {
                                            var args_safe = true;
                                            for (fn_decl.params, 0..) |param, i| {
                                                if (!exprSupportedByInliner(call.args[i])) {
                                                    args_safe = false;
                                                    break;
                                                }
                                                const uses = countIdentUses(ret_expr, param.name);
                                                if (uses != 1 and !isPureSimpleExpr(call.args[i])) {
                                                    args_safe = false;
                                                    break;
                                                }
                                            }
                                            if (args_safe) {
                                                var subst_map = std.StringHashMap(*ast.Expr).init(self.allocator);
                                                defer subst_map.deinit();

                                                for (fn_decl.params, 0..) |param, i| {
                                                    try subst_map.put(param.name, call.args[i]);
                                                }

                                                const inlined_expr = try self.cloneAndSubstitute(ret_expr, &subst_map);
                                                const old_call = call;
                                                expr.* = inlined_expr.*;
                                                self.allocator.destroy(inlined_expr);

                                                // Free the replaced CallExpr and its now-unused subexpressions.
                                                ast.Program.deinitExpr(old_call.callee, self.allocator);
                                                for (old_call.args) |arg| ast.Program.deinitExpr(arg, self.allocator);
                                                if (old_call.args.len > 0) self.allocator.free(old_call.args);
                                                self.allocator.destroy(old_call);

                                                stats.functions_inlined += 1;
                                                changed = true;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                // Recurse into arguments (only if we didn't inline)
                if (!changed) {
                    for (call.args) |arg| {
                        changed = try self.inlineInExpr(arg, fn_map, active_fns, stats) or changed;
                    }
                }
            },
            .BinaryExpr => |bin| {
                changed = try self.inlineInExpr(bin.left, fn_map, active_fns, stats) or changed;
                changed = try self.inlineInExpr(bin.right, fn_map, active_fns, stats) or changed;
            },
            .UnaryExpr => |un| {
                changed = try self.inlineInExpr(un.operand, fn_map, active_fns, stats) or changed;
            },
            else => {},
        }

        return changed;
    }

    fn cloneAndSubstitute(self: *Pass, expr: *ast.Expr, subst_map: *std.StringHashMap(*ast.Expr)) anyerror!*ast.Expr {
        switch (expr.*) {
            .Identifier => |id| {
                // Deep-clone replacement so multi-use parameters never share heap AST pointers.
                if (subst_map.get(id.name)) |replacement| {
                    return try self.cloneExprShallowDeep(replacement);
                }
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = expr.*;
                return cloned;
            },
            .BinaryExpr => |bin| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const left = try self.cloneAndSubstitute(bin.left, subst_map);
                errdefer ast.Program.deinitExpr(left, self.allocator);
                const right = try self.cloneAndSubstitute(bin.right, subst_map);
                errdefer ast.Program.deinitExpr(right, self.allocator);

                const cloned_bin = try self.allocator.create(ast.BinaryExpr);
                cloned_bin.* = .{
                    .node = bin.node,
                    .left = left,
                    .right = right,
                    .op = bin.op,
                };
                cloned.* = ast.Expr{ .BinaryExpr = cloned_bin };
                return cloned;
            },
            .UnaryExpr => |un| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const operand = try self.cloneAndSubstitute(un.operand, subst_map);
                errdefer ast.Program.deinitExpr(operand, self.allocator);

                const cloned_un = try self.allocator.create(ast.UnaryExpr);
                cloned_un.* = .{
                    .node = un.node,
                    .operand = operand,
                    .op = un.op,
                };
                cloned.* = ast.Expr{ .UnaryExpr = cloned_un };
                return cloned;
            },
            .IndexExpr => |idx| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const arr = try self.cloneAndSubstitute(idx.array, subst_map);
                errdefer ast.Program.deinitExpr(arr, self.allocator);
                const index = try self.cloneAndSubstitute(idx.index, subst_map);
                errdefer ast.Program.deinitExpr(index, self.allocator);
                const cloned_idx = try self.allocator.create(ast.IndexExpr);
                cloned_idx.* = .{ .node = idx.node, .array = arr, .index = index };
                cloned.* = ast.Expr{ .IndexExpr = cloned_idx };
                return cloned;
            },
            .MemberExpr => |mem| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const obj = try self.cloneAndSubstitute(mem.object, subst_map);
                errdefer ast.Program.deinitExpr(obj, self.allocator);
                const cloned_mem = try self.allocator.create(ast.MemberExpr);
                cloned_mem.* = .{ .node = mem.node, .object = obj, .member = mem.member, .is_static = mem.is_static };
                cloned.* = ast.Expr{ .MemberExpr = cloned_mem };
                return cloned;
            },
            .CallExpr => |call| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const callee = try self.cloneAndSubstitute(call.callee, subst_map);
                errdefer ast.Program.deinitExpr(callee, self.allocator);
                const new_args = try self.allocator.alloc(*ast.Expr, call.args.len);
                var cloned_n: usize = 0;
                errdefer {
                    for (new_args[0..cloned_n]) |a| ast.Program.deinitExpr(a, self.allocator);
                    self.allocator.free(new_args);
                }
                for (call.args, 0..) |arg, i| {
                    new_args[i] = try self.cloneAndSubstitute(arg, subst_map);
                    cloned_n += 1;
                }
                const new_named = if (call.named_args.len > 0) blk: {
                    const na_slice = try self.allocator.alloc(ast.NamedArg, call.named_args.len);
                    var cloned_na: usize = 0;
                    errdefer {
                        for (na_slice[0..cloned_na]) |na| ast.Program.deinitExpr(na.value, self.allocator);
                        self.allocator.free(na_slice);
                    }
                    for (call.named_args, 0..) |na, i| {
                        na_slice[i] = .{
                            .name = na.name,
                            .value = try self.cloneAndSubstitute(na.value, subst_map),
                        };
                        cloned_na += 1;
                    }
                    break :blk na_slice;
                } else &.{};
                const cloned_call = try self.allocator.create(ast.CallExpr);
                cloned_call.* = .{
                    .node = call.node,
                    .callee = callee,
                    .args = new_args,
                    .named_args = new_named,
                };
                cloned.* = ast.Expr{ .CallExpr = cloned_call };
                return cloned;
            },
            .TernaryExpr => |te| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const cond = try self.cloneAndSubstitute(te.condition, subst_map);
                errdefer ast.Program.deinitExpr(cond, self.allocator);
                const tv = try self.cloneAndSubstitute(te.true_val, subst_map);
                errdefer ast.Program.deinitExpr(tv, self.allocator);
                const fv = try self.cloneAndSubstitute(te.false_val, subst_map);
                errdefer ast.Program.deinitExpr(fv, self.allocator);
                const cloned_te = try self.allocator.create(ast.TernaryExpr);
                cloned_te.* = .{ .node = te.node, .condition = cond, .true_val = tv, .false_val = fv };
                cloned.* = ast.Expr{ .TernaryExpr = cloned_te };
                return cloned;
            },
            .IfExpr => |ie| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const cond = try self.cloneAndSubstitute(ie.condition, subst_map);
                errdefer ast.Program.deinitExpr(cond, self.allocator);
                const tb = try self.cloneAndSubstitute(ie.then_branch, subst_map);
                errdefer ast.Program.deinitExpr(tb, self.allocator);
                const eb = try self.cloneAndSubstitute(ie.else_branch, subst_map);
                errdefer ast.Program.deinitExpr(eb, self.allocator);
                const cloned_ie = try self.allocator.create(ast.IfExpr);
                cloned_ie.* = .{ .node = ie.node, .condition = cond, .then_branch = tb, .else_branch = eb };
                cloned.* = ast.Expr{ .IfExpr = cloned_ie };
                return cloned;
            },
            .TypeCastExpr => |tc| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const val = try self.cloneAndSubstitute(tc.value, subst_map);
                errdefer ast.Program.deinitExpr(val, self.allocator);
                const cloned_tc = try self.allocator.create(ast.TypeCastExpr);
                cloned_tc.* = .{ .node = tc.node, .value = val, .target_type = tc.target_type };
                cloned.* = ast.Expr{ .TypeCastExpr = cloned_tc };
                return cloned;
            },
            .ArrayLiteral => |arr| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const elems = try self.allocator.alloc(*ast.Expr, arr.elements.len);
                var cloned_n: usize = 0;
                errdefer {
                    for (elems[0..cloned_n]) |el| ast.Program.deinitExpr(el, self.allocator);
                    self.allocator.free(elems);
                }
                for (arr.elements, 0..) |el, i| {
                    elems[i] = try self.cloneAndSubstitute(el, subst_map);
                    cloned_n += 1;
                }
                const cloned_arr = try self.allocator.create(ast.ArrayLiteral);
                cloned_arr.* = .{ .node = arr.node, .elements = elems };
                cloned.* = ast.Expr{ .ArrayLiteral = cloned_arr };
                return cloned;
            },
            .TupleExpr => |tup| {
                const cloned = try self.allocator.create(ast.Expr);
                errdefer self.allocator.destroy(cloned);
                const elems = try self.allocator.alloc(*ast.Expr, tup.elements.len);
                var cloned_n: usize = 0;
                errdefer {
                    for (elems[0..cloned_n]) |el| ast.Program.deinitExpr(el, self.allocator);
                    self.allocator.free(elems);
                }
                for (tup.elements, 0..) |el, i| {
                    elems[i] = try self.cloneAndSubstitute(el, subst_map);
                    cloned_n += 1;
                }
                const cloned_tup = try self.allocator.create(ast.TupleExpr);
                cloned_tup.* = .{ .node = tup.node, .elements = elems };
                cloned.* = ast.Expr{ .TupleExpr = cloned_tup };
                return cloned;
            },
            .IntegerLiteral => |int| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .IntegerLiteral = int };
                return cloned;
            },
            .FloatLiteral => |float| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .FloatLiteral = float };
                return cloned;
            },
            .StringLiteral => |str| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .StringLiteral = str };
                return cloned;
            },
            .CharLiteral => |ch| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .CharLiteral = ch };
                return cloned;
            },
            .BooleanLiteral => |bool_lit| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .BooleanLiteral = bool_lit };
                return cloned;
            },
            .NullLiteral => |n| {
                const cloned = try self.allocator.create(ast.Expr);
                cloned.* = ast.Expr{ .NullLiteral = n };
                return cloned;
            },
            else => {
                // Deep-clone other expression types so no heap AST pointers are aliased.
                return try self.cloneExprShallowDeep(expr);
            },
        }
    }

    fn exprSupportedByInliner(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .Identifier, .IntegerLiteral, .FloatLiteral, .StringLiteral, .CharLiteral, .BooleanLiteral, .NullLiteral => true,
            .BinaryExpr => |b| exprSupportedByInliner(b.left) and exprSupportedByInliner(b.right),
            .UnaryExpr => |u| exprSupportedByInliner(u.operand),
            .IndexExpr => |idx| exprSupportedByInliner(idx.array) and exprSupportedByInliner(idx.index),
            .MemberExpr => |mem| exprSupportedByInliner(mem.object),
            .CallExpr => |c| exprSupportedByInliner(c.callee) and blk: {
                for (c.args) |a| if (!exprSupportedByInliner(a)) break :blk false;
                for (c.named_args) |na| if (!exprSupportedByInliner(na.value)) break :blk false;
                break :blk true;
            },
            .TernaryExpr => |te| exprSupportedByInliner(te.condition) and exprSupportedByInliner(te.true_val) and exprSupportedByInliner(te.false_val),
            .IfExpr => |ie| exprSupportedByInliner(ie.condition) and exprSupportedByInliner(ie.then_branch) and exprSupportedByInliner(ie.else_branch),
            .TypeCastExpr => |tc| exprSupportedByInliner(tc.value),
            .ArrayLiteral => |arr| blk: {
                for (arr.elements) |el| if (!exprSupportedByInliner(el)) break :blk false;
                break :blk true;
            },
            .TupleExpr => |tup| blk: {
                for (tup.elements) |el| if (!exprSupportedByInliner(el)) break :blk false;
                break :blk true;
            },
            else => false,
        };
    }

    fn canInlineFunction(self: *Pass, fn_decl: *ast.FnDecl) !bool {
        _ = self;
        // Can inline if function has a single return statement whose expression
        // consists solely of variants supported by deep-cloning & use-counting.
        if (fn_decl.body.statements.len == 1 and fn_decl.body.statements[0] == .ReturnStmt) {
            const ret = fn_decl.body.statements[0].ReturnStmt;
            if (ret.value) |val| {
                return exprSupportedByInliner(val);
            }
        }
        return false;
    }

    fn runLoopOptimization(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;

        // Apply loop optimizations to all statements
        for (program.statements) |stmt| {
            const stmt_changed = try self.optimizeLoopsInStmt(stmt, stats);
            changed = changed or stmt_changed;
        }

        return changed;
    }

    fn optimizeLoopsInStmt(self: *Pass, stmt: ast.Stmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;

        switch (stmt) {
            .ForStmt => |for_stmt| {
                // Recurse into loop body
                changed = try self.optimizeLoopsInBlock(for_stmt.body, stats);
            },
            .WhileStmt => |while_stmt| {
                // Recurse into loop body
                changed = try self.optimizeLoopsInBlock(while_stmt.body, stats);
            },
            .IfStmt => |if_stmt| {
                changed = try self.optimizeLoopsInBlock(if_stmt.then_block, stats);
                if (if_stmt.else_block) |else_block| {
                    changed = try self.optimizeLoopsInBlock(else_block, stats) or changed;
                }
            },
            .FnDecl => |fn_decl| {
                changed = try self.optimizeLoopsInBlock(fn_decl.body, stats);
            },
            else => {},
        }

        return changed;
    }

    fn exprCallsName(expr: *const ast.Expr, name: []const u8) bool {
        return switch (expr.*) {
            .CallExpr => |c| (c.callee.* == .Identifier and std.mem.eql(u8, c.callee.Identifier.name, name)) or
                exprCallsName(c.callee, name) or blk: {
                    for (c.args) |a| if (exprCallsName(a, name)) break :blk true;
                    for (c.named_args) |na| if (exprCallsName(na.value, name)) break :blk true;
                    break :blk false;
                },
            .BinaryExpr => |b| exprCallsName(b.left, name) or exprCallsName(b.right, name),
            .UnaryExpr => |u| exprCallsName(u.operand, name),
            .IndexExpr => |idx| exprCallsName(idx.array, name) or exprCallsName(idx.index, name),
            .MemberExpr => |mem| exprCallsName(mem.object, name),
            .TernaryExpr => |te| exprCallsName(te.condition, name) or exprCallsName(te.true_val, name) or exprCallsName(te.false_val, name),
            .IfExpr => |ie| exprCallsName(ie.condition, name) or exprCallsName(ie.then_branch, name) or exprCallsName(ie.else_branch, name),
            .TypeCastExpr => |tc| exprCallsName(tc.value, name),
            .ArrayLiteral => |arr| blk: {
                for (arr.elements) |el| if (exprCallsName(el, name)) break :blk true;
                break :blk false;
            },
            .TupleExpr => |tup| blk: {
                for (tup.elements) |el| if (exprCallsName(el, name)) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    fn countIdentUses(expr: *const ast.Expr, name: []const u8) usize {
        return switch (expr.*) {
            .Identifier => |id| if (std.mem.eql(u8, id.name, name)) 1 else 0,
            .BinaryExpr => |b| countIdentUses(b.left, name) + countIdentUses(b.right, name),
            .UnaryExpr => |u| countIdentUses(u.operand, name),
            .IndexExpr => |idx| countIdentUses(idx.array, name) + countIdentUses(idx.index, name),
            .MemberExpr => |mem| countIdentUses(mem.object, name),
            .CallExpr => |c| blk: {
                var total = countIdentUses(c.callee, name);
                for (c.args) |a| total += countIdentUses(a, name);
                for (c.named_args) |na| total += countIdentUses(na.value, name);
                break :blk total;
            },
            .TernaryExpr => |te| countIdentUses(te.condition, name) + countIdentUses(te.true_val, name) + countIdentUses(te.false_val, name),
            .IfExpr => |ie| countIdentUses(ie.condition, name) + countIdentUses(ie.then_branch, name) + countIdentUses(ie.else_branch, name),
            .TypeCastExpr => |tc| countIdentUses(tc.value, name),
            .ArrayLiteral => |arr| blk: {
                var total: usize = 0;
                for (arr.elements) |el| total += countIdentUses(el, name);
                break :blk total;
            },
            .TupleExpr => |tup| blk: {
                var total: usize = 0;
                for (tup.elements) |el| total += countIdentUses(el, name);
                break :blk total;
            },
            else => 0,
        };
    }

    fn blockHasCallOrMutBorrow(stmts: []const ast.Stmt) bool {
        for (stmts) |stmt| {
            switch (stmt) {
                .LetDecl => |ld| if (ld.value) |v| if (exprHasCallOrMutBorrow(v)) return true,
                .ExprStmt => |e| if (exprHasCallOrMutBorrow(e)) return true,
                .ReturnStmt => |r| if (r.value) |v| if (exprHasCallOrMutBorrow(v)) return true,
                .IfStmt => |i| {
                    if (exprHasCallOrMutBorrow(i.condition)) return true;
                    if (blockHasCallOrMutBorrow(i.then_block.statements)) return true;
                    if (i.else_block) |eb| if (blockHasCallOrMutBorrow(eb.statements)) return true;
                },
                .WhileStmt => |w| {
                    if (exprHasCallOrMutBorrow(w.condition)) return true;
                    if (blockHasCallOrMutBorrow(w.body.statements)) return true;
                },
                .ForStmt => |f| {
                    if (exprHasCallOrMutBorrow(f.iterable)) return true;
                    if (blockHasCallOrMutBorrow(f.body.statements)) return true;
                },
                .BlockStmt => |b| if (blockHasCallOrMutBorrow(b.statements)) return true,
                else => return true,
            }
        }
        return false;
    }

    fn collectReferencedVarsInExpr(expr: *const ast.Expr, vars: *std.StringHashMap(void)) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| try vars.put(id.name, {}),
            .BinaryExpr => |b| {
                try collectReferencedVarsInExpr(b.left, vars);
                try collectReferencedVarsInExpr(b.right, vars);
            },
            .UnaryExpr => |u| try collectReferencedVarsInExpr(u.operand, vars),
            .AssignmentExpr => |a| {
                try collectReferencedVarsInExpr(a.target, vars);
                try collectReferencedVarsInExpr(a.value, vars);
            },
            .CallExpr => |c| {
                try collectReferencedVarsInExpr(c.callee, vars);
                for (c.args) |arg| try collectReferencedVarsInExpr(arg, vars);
                for (c.named_args) |na| try collectReferencedVarsInExpr(na.value, vars);
            },
            .IndexExpr => |i| {
                try collectReferencedVarsInExpr(i.array, vars);
                try collectReferencedVarsInExpr(i.index, vars);
            },
            .MemberExpr => |m| try collectReferencedVarsInExpr(m.object, vars),
            else => {},
        }
    }

    fn collectReferencedVarsInStmt(stmt: ast.Stmt, vars: *std.StringHashMap(void)) anyerror!void {
        switch (stmt) {
            .LetDecl => |ld| {
                try vars.put(ld.name, {});
                if (ld.value) |v| try collectReferencedVarsInExpr(v, vars);
            },
            .ExprStmt => |e| try collectReferencedVarsInExpr(e, vars),
            .ReturnStmt => |r| if (r.value) |v| try collectReferencedVarsInExpr(v, vars),
            .IfStmt => |i| {
                try collectReferencedVarsInExpr(i.condition, vars);
                for (i.then_block.statements) |s| try collectReferencedVarsInStmt(s, vars);
                if (i.else_block) |eb| for (eb.statements) |s| try collectReferencedVarsInStmt(s, vars);
            },
            .WhileStmt => |w| {
                try collectReferencedVarsInExpr(w.condition, vars);
                for (w.body.statements) |s| try collectReferencedVarsInStmt(s, vars);
            },
            .ForStmt => |f| {
                try vars.put(f.iterator, {});
                try collectReferencedVarsInExpr(f.iterable, vars);
                for (f.body.statements) |s| try collectReferencedVarsInStmt(s, vars);
            },
            .BlockStmt => |b| for (b.statements) |s| try collectReferencedVarsInStmt(s, vars),
            else => {},
        }
    }

    fn optimizeLoopsInBlock(self: *Pass, block: *ast.BlockStmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;
        var new_statements: std.ArrayList(ast.Stmt) = .empty;
        defer new_statements.deinit(self.allocator);

        // Track enclosing-block declarations AND references so hoisting a loop-local `let`
        // can never collide with or shadow an outer binding used before or after the loop.
        var enclosing_vars = std.StringHashMap(void).init(self.allocator);
        defer enclosing_vars.deinit();
        for (block.statements) |s| {
            if (s != .ForStmt and s != .WhileStmt) {
                try collectReferencedVarsInStmt(s, &enclosing_vars);
            }
        }

        for (block.statements) |stmt| {
            if (stmt == .ForStmt or stmt == .WhileStmt) {
                const loop_body = if (stmt == .ForStmt) stmt.ForStmt.body else stmt.WhileStmt.body;

                // Conservatively bail out of hoisting when the loop body contains
                // function calls or mutable borrows that may alias/mutate outer state.
                const has_impure_alias = blockHasCallOrMutBorrow(loop_body.statements);
                if (!has_impure_alias) {
                    // Track ALL variables declared, iterated, or mutated anywhere inside the loop!
                    var loop_vars = std.StringHashMap(void).init(self.allocator);
                    defer loop_vars.deinit();

                    if (stmt == .ForStmt) {
                        try loop_vars.put(stmt.ForStmt.iterator, {});
                        if (stmt.ForStmt.index) |idx_name| {
                            try loop_vars.put(idx_name, {});
                        }
                    }
                    try self.collectBlockWrittenOrDeclaredVars(loop_body.statements, &loop_vars);

                    var loop_new_statements: std.ArrayList(ast.Stmt) = .empty;
                    defer loop_new_statements.deinit(self.allocator);
                    var loop_hoisted = false;

                    for (loop_body.statements) |body_stmt| {
                        var should_hoist = false;

                        if (body_stmt == .LetDecl) {
                            const let_decl = body_stmt.LetDecl;
                            if (!let_decl.is_mutable and !enclosing_vars.contains(let_decl.name)) {
                                if (let_decl.value) |val| {
                                    if (try self.isLoopInvariant(val, &loop_vars)) {
                                        try new_statements.append(self.allocator, body_stmt);
                                        try enclosing_vars.put(let_decl.name, {});
                                        stats.redundant_loads_eliminated += 1;
                                        changed = true;
                                        loop_hoisted = true;
                                        should_hoist = true;
                                    }
                                }
                            }
                        }

                        if (!should_hoist) {
                            try loop_new_statements.append(self.allocator, body_stmt);
                        }
                    }

                    if (loop_hoisted) {
                        const old_loop_stmts = loop_body.statements;
                        loop_body.statements = try loop_new_statements.toOwnedSlice(self.allocator);
                        if (old_loop_stmts.len > 0) self.allocator.free(old_loop_stmts);
                    }
                }

                changed = (try self.optimizeLoopsInBlock(loop_body, stats)) or changed;
            } else {
                changed = (try self.optimizeLoopsInStmt(stmt, stats)) or changed;
            }

            try new_statements.append(self.allocator, stmt);
        }

        if (changed) {
            const old_stmts = block.statements;
            block.statements = try new_statements.toOwnedSlice(self.allocator);
            if (old_stmts.len > 0) self.allocator.free(old_stmts);
        }

        return changed;
    }

    fn isLoopInvariant(self: *Pass, expr: *ast.Expr, loop_vars: *std.StringHashMap(void)) !bool {
        switch (expr.*) {
            .Identifier => |id| {
                return !loop_vars.contains(id.name);
            },
            .IntegerLiteral, .FloatLiteral, .StringLiteral, .BooleanLiteral => {
                return true;
            },
            .BinaryExpr => |bin| {
                // Never hoist trapping ops (div/mod/shifts) since a 0-trip loop must not trap!
                switch (bin.op) {
                    .Div, .IntDiv, .CheckedDiv, .Mod, .LeftShift, .RightShift => return false,
                    else => {},
                }
                return try self.isLoopInvariant(bin.left, loop_vars) and
                    try self.isLoopInvariant(bin.right, loop_vars);
            },
            .UnaryExpr => |un| {
                if (un.op == .Deref or un.op == .BorrowMut) return false;
                return try self.isLoopInvariant(un.operand, loop_vars);
            },
            .CallExpr => {
                return false;
            },
            else => {
                return false;
            },
        }
    }

    fn runLoopUnrolling(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        const max_iterations = switch (self.config) {
            .LoopUnrolling => |cfg| cfg.max_iterations,
            else => return false,
        };

        var changed = false;

        // Process all top-level statements
        for (program.statements) |stmt| {
            changed = try self.unrollLoopsRecursive(stmt, max_iterations, stats) or changed;
        }

        return changed;
    }

    fn unrollLoopsRecursive(self: *Pass, stmt: ast.Stmt, max_iterations: usize, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;

        switch (stmt) {
            .ForStmt => |for_stmt| {
                // Recurse into loop body first
                changed = try self.unrollLoopsInBlock(for_stmt.body, max_iterations, stats);
            },
            .WhileStmt => |while_stmt| {
                changed = try self.unrollLoopsInBlock(while_stmt.body, max_iterations, stats);
            },
            .IfStmt => |if_stmt| {
                changed = try self.unrollLoopsInBlock(if_stmt.then_block, max_iterations, stats);
                if (if_stmt.else_block) |else_block| {
                    changed = try self.unrollLoopsInBlock(else_block, max_iterations, stats) or changed;
                }
            },
            .FnDecl => |fn_decl| {
                changed = try self.unrollLoopsInBlock(fn_decl.body, max_iterations, stats);
            },
            else => {},
        }

        return changed;
    }

    fn exprCanUnrollSafely(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .Identifier, .IntegerLiteral, .FloatLiteral, .StringLiteral, .CharLiteral, .BooleanLiteral, .NullLiteral => true,
            .BinaryExpr => |b| exprCanUnrollSafely(b.left) and exprCanUnrollSafely(b.right),
            .UnaryExpr => |u| exprCanUnrollSafely(u.operand),
            .CallExpr => |c| c.named_args.len == 0 and exprCanUnrollSafely(c.callee) and blk: {
                for (c.args) |a| if (!exprCanUnrollSafely(a)) break :blk false;
                break :blk true;
            },
            .AssignmentExpr => |a| exprCanUnrollSafely(a.target) and exprCanUnrollSafely(a.value),
            .IndexExpr => |idx| exprCanUnrollSafely(idx.array) and exprCanUnrollSafely(idx.index),
            .MemberExpr => |mem| exprCanUnrollSafely(mem.object),
            else => false,
        };
    }

    fn blockCanUnrollSafely(block: *const ast.BlockStmt) bool {
        for (block.statements) |stmt| {
            switch (stmt) {
                .BreakStmt, .ContinueStmt => return false,
                .LetDecl => |ld| if (ld.value) |v| if (!exprCanUnrollSafely(v)) return false,
                .ExprStmt => |e| if (!exprCanUnrollSafely(e)) return false,
                .ReturnStmt => |r| if (r.value) |v| if (!exprCanUnrollSafely(v)) return false,
                .IfStmt => |i| {
                    if (!exprCanUnrollSafely(i.condition)) return false;
                    if (!blockCanUnrollSafely(i.then_block)) return false;
                    if (i.else_block) |eb| if (!blockCanUnrollSafely(eb)) return false;
                },
                .BlockStmt => |b| if (!blockCanUnrollSafely(b)) return false,
                else => return false, // Don't unroll loops containing unsupported nested control flow
            }
        }
        return true;
    }

    fn unrollLoopsInBlock(self: *Pass, block: *ast.BlockStmt, max_iterations: usize, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;
        var new_statements: std.ArrayList(ast.Stmt) = .empty;
        defer new_statements.deinit(self.allocator);

        for (block.statements) |stmt| {
            if (stmt == .ForStmt) {
                const for_stmt = stmt.ForStmt;

                // Check if this loop can be unrolled safely (no break/continue, no custom step, all nodes deep-clonable)
                if (for_stmt.iterable.* == .RangeExpr and for_stmt.iterable.RangeExpr.step == null and blockCanUnrollSafely(for_stmt.body)) {
                    const range = for_stmt.iterable.RangeExpr;

                    if (range.start.* == .IntegerLiteral and range.end.* == .IntegerLiteral) {
                        const start_val = range.start.IntegerLiteral.value;
                        const end_val = range.end.IntegerLiteral.value;
                        const in_i64 = start_val >= std.math.minInt(i64) and start_val <= std.math.maxInt(i64) and
                            end_val >= std.math.minInt(i64) and end_val <= std.math.maxInt(i64);
                        const diff: i128 = if (range.inclusive)
                            (if (end_val >= start_val) (end_val - start_val) + 1 else 0)
                        else
                            (if (end_val > start_val) (end_val - start_val) else 0);

                        if (in_i64 and diff > 0 and diff <= @as(i128, @intCast(max_iterations))) {
                            const iter_count: usize = @intCast(diff);
                            var step: usize = 0;
                            while (step < iter_count) : (step += 1) {
                                const cur_i64: i64 = @intCast(start_val + @as(i128, @intCast(step)));
                                // Wrap each unrolled iteration in its own BlockStmt so local
                                // `let` declarations do not collide in the enclosing scope.
                                const iter_blk = try self.cloneAndSubstituteBlock(for_stmt.body, for_stmt.iterator, cur_i64);
                                try new_statements.append(self.allocator, ast.Stmt{ .BlockStmt = iter_blk });
                            }

                            stats.loops_unrolled += 1;
                            changed = true;
                            continue;
                        }
                    }
                }

                // Loop couldn't be unrolled, but recurse into its body
                changed = (try self.unrollLoopsInBlock(for_stmt.body, max_iterations, stats)) or changed;
            } else {
                // Recurse into nested blocks
                changed = (try self.unrollLoopsRecursive(stmt, max_iterations, stats)) or changed;
            }

            try new_statements.append(self.allocator, stmt);
        }

        // Replace block's statements if we made changes
        if (changed) {
            const old_stmts = block.statements;
            block.statements = try new_statements.toOwnedSlice(self.allocator);
            if (old_stmts.len > 0) self.allocator.free(old_stmts);
        }

        return changed;
    }

    fn cloneAndSubstituteBlock(self: *Pass, blk: *const ast.BlockStmt, loop_var: []const u8, value: i64) anyerror!*ast.BlockStmt {
        const cloned_stmts = try self.allocator.alloc(ast.Stmt, blk.statements.len);
        var shadowed = false;
        for (blk.statements, 0..) |s, idx| {
            // Stop substituting `loop_var` once an inner `let` shadows it in this block
            // (still substituting in the shadowing `let`'s own initializer first).
            const active_var: ?[]const u8 = if (shadowed) null else loop_var;
            cloned_stmts[idx] = try self.cloneAndSubstituteStmtOpt(s, active_var, value);
            if (s == .LetDecl and std.mem.eql(u8, s.LetDecl.name, loop_var)) {
                shadowed = true;
            }
        }
        const new_blk = try self.allocator.create(ast.BlockStmt);
        new_blk.* = .{ .node = blk.node, .statements = cloned_stmts, .is_unsafe = blk.is_unsafe };
        return new_blk;
    }

    fn cloneAndSubstituteStmt(self: *Pass, stmt: ast.Stmt, loop_var: []const u8, value: i64) anyerror!ast.Stmt {
        return self.cloneAndSubstituteStmtOpt(stmt, loop_var, value);
    }

    fn cloneAndSubstituteStmtOpt(self: *Pass, stmt: ast.Stmt, loop_var: ?[]const u8, value: i64) anyerror!ast.Stmt {
        switch (stmt) {
            .LetDecl => |let_decl| {
                const new_let = try self.allocator.create(ast.LetDecl);
                new_let.* = .{
                    .node = let_decl.node,
                    .name = let_decl.name,
                    .type_name = let_decl.type_name,
                    .value = if (let_decl.value) |val| try self.cloneAndSubstituteExprForLoopOpt(val, loop_var, value) else null,
                    .is_mutable = let_decl.is_mutable,
                    .is_public = let_decl.is_public,
                };
                return ast.Stmt{ .LetDecl = new_let };
            },
            .ExprStmt => |expr| {
                const new_expr = try self.cloneAndSubstituteExprForLoopOpt(expr, loop_var, value);
                return ast.Stmt{ .ExprStmt = new_expr };
            },
            .ReturnStmt => |ret| {
                const new_ret = try self.allocator.create(ast.ReturnStmt);
                new_ret.* = .{
                    .node = ret.node,
                    .value = if (ret.value) |v| try self.cloneAndSubstituteExprForLoopOpt(v, loop_var, value) else null,
                };
                return ast.Stmt{ .ReturnStmt = new_ret };
            },
            .BlockStmt => |blk| {
                if (loop_var) |lv| {
                    const new_blk = try self.cloneAndSubstituteBlock(blk, lv, value);
                    return ast.Stmt{ .BlockStmt = new_blk };
                }
                const cloned_stmts = try self.allocator.alloc(ast.Stmt, blk.statements.len);
                for (blk.statements, 0..) |s, idx| {
                    cloned_stmts[idx] = try self.cloneAndSubstituteStmtOpt(s, null, value);
                }
                const new_blk = try self.allocator.create(ast.BlockStmt);
                new_blk.* = .{ .node = blk.node, .statements = cloned_stmts, .is_unsafe = blk.is_unsafe };
                return ast.Stmt{ .BlockStmt = new_blk };
            },
            .IfStmt => |if_stmt| {
                const cond = try self.cloneAndSubstituteExprForLoopOpt(if_stmt.condition, loop_var, value);
                const then_stmt = try self.cloneAndSubstituteStmtOpt(.{ .BlockStmt = if_stmt.then_block }, loop_var, value);
                const else_blk: ?*ast.BlockStmt = if (if_stmt.else_block) |eb|
                    (try self.cloneAndSubstituteStmtOpt(.{ .BlockStmt = eb }, loop_var, value)).BlockStmt
                else
                    null;
                const new_if = try self.allocator.create(ast.IfStmt);
                new_if.* = .{
                    .node = if_stmt.node,
                    .condition = cond,
                    .then_block = then_stmt.BlockStmt,
                    .else_block = else_blk,
                };
                return ast.Stmt{ .IfStmt = new_if };
            },
            else => return stmt,
        }
    }

    fn cloneAndSubstituteExprForLoop(self: *Pass, expr: *ast.Expr, loop_var: []const u8, value: i64) anyerror!*ast.Expr {
        return self.cloneAndSubstituteExprForLoopOpt(expr, loop_var, value);
    }

    fn cloneAndSubstituteExprForLoopOpt(self: *Pass, expr: *ast.Expr, loop_var: ?[]const u8, value: i64) anyerror!*ast.Expr {
        const cloned = try self.allocator.create(ast.Expr);

        switch (expr.*) {
            .Identifier => |id| {
                // If this is the active (unshadowed) loop variable, replace with the literal value
                if (loop_var != null and std.mem.eql(u8, id.name, loop_var.?)) {
                    const int_lit = ast.IntegerLiteral{
                        .node = id.node,
                        .value = value,
                    };
                    cloned.* = ast.Expr{ .IntegerLiteral = int_lit };
                } else {
                    cloned.* = expr.*;
                }
            },
            .BinaryExpr => |bin| {
                const left = try self.cloneAndSubstituteExprForLoopOpt(bin.left, loop_var, value);
                const right = try self.cloneAndSubstituteExprForLoopOpt(bin.right, loop_var, value);
                const cloned_bin = try self.allocator.create(ast.BinaryExpr);
                cloned_bin.* = .{
                    .node = bin.node,
                    .left = left,
                    .right = right,
                    .op = bin.op,
                };
                cloned.* = ast.Expr{ .BinaryExpr = cloned_bin };
            },
            .UnaryExpr => |un| {
                const operand = try self.cloneAndSubstituteExprForLoopOpt(un.operand, loop_var, value);
                const cloned_un = try self.allocator.create(ast.UnaryExpr);
                cloned_un.* = .{
                    .node = un.node,
                    .operand = operand,
                    .op = un.op,
                };
                cloned.* = ast.Expr{ .UnaryExpr = cloned_un };
            },
            .CallExpr => |call| {
                const callee = try self.cloneAndSubstituteExprForLoopOpt(call.callee, loop_var, value);
                var args: std.ArrayList(*ast.Expr) = .empty;
                defer args.deinit(self.allocator);

                for (call.args) |arg| {
                    const cloned_arg = try self.cloneAndSubstituteExprForLoopOpt(arg, loop_var, value);
                    try args.append(self.allocator, cloned_arg);
                }

                const cloned_call = try self.allocator.create(ast.CallExpr);
                cloned_call.* = .{
                    .node = call.node,
                    .callee = callee,
                    .args = try args.toOwnedSlice(self.allocator),
                    .named_args = &.{},
                };
                cloned.* = ast.Expr{ .CallExpr = cloned_call };
            },
            .AssignmentExpr => |assign| {
                const target = try self.cloneAndSubstituteExprForLoopOpt(assign.target, loop_var, value);
                const assign_value = try self.cloneAndSubstituteExprForLoopOpt(assign.value, loop_var, value);
                const cloned_assign = try self.allocator.create(ast.AssignmentExpr);
                cloned_assign.* = .{
                    .node = assign.node,
                    .target = target,
                    .value = assign_value,
                };
                cloned.* = ast.Expr{ .AssignmentExpr = cloned_assign };
            },
            .IndexExpr => |idx| {
                const arr = try self.cloneAndSubstituteExprForLoopOpt(idx.array, loop_var, value);
                const index = try self.cloneAndSubstituteExprForLoopOpt(idx.index, loop_var, value);
                const cloned_idx = try self.allocator.create(ast.IndexExpr);
                cloned_idx.* = .{ .node = idx.node, .array = arr, .index = index };
                cloned.* = ast.Expr{ .IndexExpr = cloned_idx };
            },
            .MemberExpr => |mem| {
                const obj = try self.cloneAndSubstituteExprForLoopOpt(mem.object, loop_var, value);
                const cloned_mem = try self.allocator.create(ast.MemberExpr);
                cloned_mem.* = .{ .node = mem.node, .object = obj, .member = mem.member, .is_static = mem.is_static };
                cloned.* = ast.Expr{ .MemberExpr = cloned_mem };
            },
            else => {
                // Only value-type literals reach here due to `exprCanUnrollSafely`.
                cloned.* = expr.*;
            },
        }

        return cloned;
    }

    fn runRedundancyElimination(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;

        // Process all statements to eliminate redundant loads
        for (program.statements) |stmt| {
            changed = try self.eliminateRedundancyInStmt(stmt, stats) or changed;
        }

        return changed;
    }

    fn eliminateRedundancyInStmt(self: *Pass, stmt: ast.Stmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;

        switch (stmt) {
            .FnDecl => |fn_decl| {
                changed = try self.eliminateRedundancyInBlock(fn_decl.body, stats);
            },
            .IfStmt => |if_stmt| {
                changed = try self.eliminateRedundancyInBlock(if_stmt.then_block, stats);
                if (if_stmt.else_block) |else_block| {
                    changed = try self.eliminateRedundancyInBlock(else_block, stats) or changed;
                }
            },
            .WhileStmt => |while_stmt| {
                changed = try self.eliminateRedundancyInBlock(while_stmt.body, stats);
            },
            .ForStmt => |for_stmt| {
                changed = try self.eliminateRedundancyInBlock(for_stmt.body, stats);
            },
            else => {},
        }

        return changed;
    }

    fn eliminateRedundancyInBlock(self: *Pass, block: *ast.BlockStmt, stats: *PassManager.OptimizationStats) anyerror!bool {
        var changed = false;

        // Track loaded expressions: map expression string → temp variable name
        var loaded_exprs = std.StringHashMap([]const u8).init(self.allocator);
        defer {
            var it = loaded_exprs.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            loaded_exprs.deinit();
        }

        var new_statements: std.ArrayList(ast.Stmt) = .empty;
        defer new_statements.deinit(self.allocator);

        for (block.statements) |stmt| {
            // Check if this statement contains redundant loads
            if (stmt == .LetDecl) {
                const let_decl = stmt.LetDecl;
                if (let_decl.value) |val| {
                    // Any call or `&mut` borrow in the initializer could alias/mutate memory.
                    if (exprHasCallOrMutBorrow(val)) {
                        var it = loaded_exprs.iterator();
                        while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
                        loaded_exprs.clearRetainingCapacity();
                    } else if (val.* == .IndexExpr or val.* == .MemberExpr) {
                        if (try self.loadExprToString(val)) |expr_key| {
                            defer self.allocator.free(expr_key);

                            if (loaded_exprs.get(expr_key)) |prev_var| {
                                const new_let = try self.allocator.create(ast.LetDecl);
                                errdefer self.allocator.destroy(new_let);
                                const prev_ident = try self.createIdentifier(prev_var, let_decl.node.loc);

                                new_let.* = .{
                                    .node = let_decl.node,
                                    .name = let_decl.name,
                                    .type_name = let_decl.type_name,
                                    .value = prev_ident,
                                    .is_mutable = let_decl.is_mutable,
                                    .is_public = let_decl.is_public,
                                };

                                // Free the replaced initializer expression and old LetDecl wrapper.
                                ast.Program.deinitExpr(val, self.allocator);
                                self.allocator.destroy(let_decl);

                                try new_statements.append(self.allocator, ast.Stmt{ .LetDecl = new_let });
                                stats.redundant_loads_eliminated += 1;
                                changed = true;
                                // Invalidate if the new binding shadows an existing variable name.
                                invalidateShadowedLoads(self.allocator, &loaded_exprs, new_let.name);
                                continue;
                            } else {
                                // Invalidate any prior entries shadowed by this `let` name before inserting.
                                invalidateShadowedLoads(self.allocator, &loaded_exprs, let_decl.name);
                                const key_copy = try self.allocator.dupe(u8, expr_key);
                                errdefer self.allocator.free(key_copy);
                                try loaded_exprs.put(key_copy, let_decl.name);
                            }
                        }
                    } else {
                        invalidateShadowedLoads(self.allocator, &loaded_exprs, let_decl.name);
                    }
                } else {
                    invalidateShadowedLoads(self.allocator, &loaded_exprs, let_decl.name);
                }
            } else if (stmt == .ExprStmt) {
                // Any store, call, or `&mut` borrow may alias tracked loads -> invalidate conservatively.
                if (stmt.ExprStmt.* == .AssignmentExpr or exprHasCallOrMutBorrow(stmt.ExprStmt)) {
                    var it = loaded_exprs.iterator();
                    while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
                    loaded_exprs.clearRetainingCapacity();
                }
            } else if (stmt == .IfStmt or stmt == .WhileStmt or stmt == .ForStmt or stmt == .BlockStmt) {
                // Control-flow blocks may mutate any tracked memory.
                var it = loaded_exprs.iterator();
                while (it.next()) |entry| self.allocator.free(entry.key_ptr.*);
                loaded_exprs.clearRetainingCapacity();
            }

            try new_statements.append(self.allocator, stmt);

            // Recurse into nested blocks
            changed = (try self.eliminateRedundancyInStmt(stmt, stats)) or changed;
        }

        // Replace block's statements if we made changes
        if (changed) {
            const old_stmts = block.statements;
            block.statements = try new_statements.toOwnedSlice(self.allocator);
            if (old_stmts.len > 0) self.allocator.free(old_stmts);
        }

        return changed;
    }

    fn invalidateShadowedLoads(allocator: std.mem.Allocator, loaded_exprs: *std.StringHashMap([]const u8), name: []const u8) void {
        // Conservatively clear entries whose cached variable or base expression references `name`.
        var to_remove: [64][]const u8 = undefined;
        var count: usize = 0;
        var it = loaded_exprs.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*, name) or
                std.mem.startsWith(u8, entry.key_ptr.*, name) or
                std.mem.indexOf(u8, entry.key_ptr.*, name) != null)
            {
                if (count < to_remove.len) {
                    to_remove[count] = entry.key_ptr.*;
                    count += 1;
                }
            }
        }
        if (count == to_remove.len) {
            var all_it = loaded_exprs.iterator();
            while (all_it.next()) |entry| allocator.free(entry.key_ptr.*);
            loaded_exprs.clearRetainingCapacity();
            return;
        }
        for (to_remove[0..count]) |k| {
            if (loaded_exprs.fetchRemove(k)) |removed| {
                allocator.free(removed.key);
            }
        }
    }

    fn exprHasCallOrMutBorrow(expr: *const ast.Expr) bool {
        return switch (expr.*) {
            .CallExpr, .StaticCallExpr, .AssignmentExpr => true,
            .BinaryExpr => |b| exprHasCallOrMutBorrow(b.left) or exprHasCallOrMutBorrow(b.right),
            .UnaryExpr => |u| u.op == .BorrowMut or exprHasCallOrMutBorrow(u.operand),
            .IndexExpr => |i| exprHasCallOrMutBorrow(i.array) or exprHasCallOrMutBorrow(i.index),
            .MemberExpr => |m| exprHasCallOrMutBorrow(m.object),
            .TernaryExpr => |te| exprHasCallOrMutBorrow(te.condition) or exprHasCallOrMutBorrow(te.true_val) or exprHasCallOrMutBorrow(te.false_val),
            .IfExpr => |ie| exprHasCallOrMutBorrow(ie.condition) or exprHasCallOrMutBorrow(ie.then_branch) or exprHasCallOrMutBorrow(ie.else_branch),
            .ArrayLiteral => |arr| blk: {
                for (arr.elements) |el| if (exprHasCallOrMutBorrow(el)) break :blk true;
                break :blk false;
            },
            .TupleExpr => |tup| blk: {
                for (tup.elements) |el| if (exprHasCallOrMutBorrow(el)) break :blk true;
                break :blk false;
            },
            .StructLiteral => |sl| blk: {
                for (sl.fields) |f| if (exprHasCallOrMutBorrow(f.value)) break :blk true;
                break :blk false;
            },
            .BlockExpr, .MatchExpr => true,
            else => false,
        };
    }

    fn loadExprToString(self: *Pass, expr: *ast.Expr) !?[]const u8 {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        if (!(try self.loadExprToStringHelper(expr, &buffer))) return null;
        return try buffer.toOwnedSlice(self.allocator);
    }

    fn loadExprToStringHelper(self: *Pass, expr: *ast.Expr, buffer: *std.ArrayList(u8)) anyerror!bool {
        switch (expr.*) {
            .Identifier => |id| {
                try buffer.appendSlice(self.allocator, id.name);
                return true;
            },
            .IndexExpr => |index| {
                if (!(try self.loadExprToStringHelper(index.array, buffer))) return false;
                try buffer.appendSlice(self.allocator, "[");
                if (!(try self.loadExprToStringHelper(index.index, buffer))) return false;
                try buffer.appendSlice(self.allocator, "]");
                return true;
            },
            .MemberExpr => |member| {
                if (!(try self.loadExprToStringHelper(member.object, buffer))) return false;
                try buffer.appendSlice(self.allocator, ".");
                try buffer.appendSlice(self.allocator, member.member);
                return true;
            },
            .IntegerLiteral => |int| {
                const str = try std.fmt.allocPrint(self.allocator, "{d}", .{int.value});
                defer self.allocator.free(str);
                try buffer.appendSlice(self.allocator, str);
                return true;
            },
            else => return false,
        }
    }

    fn createIdentifier(self: *Pass, name: []const u8, loc: ast.SourceLocation) !*ast.Expr {
        const expr = try self.allocator.create(ast.Expr);
        const ident = ast.Identifier{
            .node = .{ .type = .Identifier, .loc = loc },
            .name = name,
        };
        expr.* = ast.Expr{ .Identifier = ident };
        return expr;
    }

    fn runEscapeAnalysis(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var changed = false;

        // Track allocations and their escape status
        var allocations = std.StringHashMap(bool).init(self.allocator);
        defer allocations.deinit();

        // Process all statements to find allocations and analyze escapes
        for (program.statements) |stmt| {
            try self.analyzeEscapeInStmt(stmt, &allocations, stats, &changed);
        }

        return changed;
    }

    fn analyzeEscapeInStmt(self: *Pass, stmt: ast.Stmt, allocations: *std.StringHashMap(bool), stats: *PassManager.OptimizationStats, changed: *bool) anyerror!void {
        switch (stmt) {
            .FnDecl => |fn_decl| {
                // Each function has its own allocation context
                var local_allocs = std.StringHashMap(bool).init(self.allocator);
                defer local_allocs.deinit();

                try self.analyzeEscapeInBlock(fn_decl.body, &local_allocs, stats, changed);

                // Count non-escaping allocations ONLY after scanning the full function body.
                var ait = local_allocs.valueIterator();
                while (ait.next()) |escaped| {
                    if (!escaped.*) stats.allocations_elided += 1;
                }
            },
            .IfStmt => |if_stmt| {
                try self.analyzeEscapeInExpr(if_stmt.condition, allocations, changed);
                try self.analyzeEscapeInBlock(if_stmt.then_block, allocations, stats, changed);
                if (if_stmt.else_block) |else_block| {
                    try self.analyzeEscapeInBlock(else_block, allocations, stats, changed);
                }
            },
            .WhileStmt => |while_stmt| {
                try self.analyzeEscapeInExpr(while_stmt.condition, allocations, changed);
                try self.analyzeEscapeInBlock(while_stmt.body, allocations, stats, changed);
            },
            .ForStmt => |for_stmt| {
                try self.analyzeEscapeInExpr(for_stmt.iterable, allocations, changed);
                try self.analyzeEscapeInBlock(for_stmt.body, allocations, stats, changed);
            },
            .LetDecl => |let_decl| {
                if (let_decl.value) |val| {
                    // Check if this is an allocation
                    if (self.isAllocation(val)) {
                        // Track this variable as potentially non-escaping (counted after full body scan)
                        try allocations.put(let_decl.name, false);
                    }
                    try self.analyzeEscapeInExpr(val, allocations, changed);
                }
            },
            .ReturnStmt => |ret_stmt| {
                if (ret_stmt.value) |val| {
                    // Anything returned escapes
                    self.markEscaping(val, allocations);
                    try self.analyzeEscapeInExpr(val, allocations, changed);
                }
            },
            .ExprStmt => |expr| {
                try self.analyzeEscapeInExpr(expr, allocations, changed);
            },
            else => {},
        }
    }

    fn analyzeEscapeInBlock(self: *Pass, block: *const ast.BlockStmt, allocations: *std.StringHashMap(bool), stats: *PassManager.OptimizationStats, changed: *bool) anyerror!void {
        for (block.statements) |stmt| {
            try self.analyzeEscapeInStmt(stmt, allocations, stats, changed);
        }
    }

    fn analyzeEscapeInExpr(self: *Pass, expr: *ast.Expr, allocations: *std.StringHashMap(bool), changed: *bool) anyerror!void {
        switch (expr.*) {
            .Identifier => |id| {
                // Just using a variable doesn't cause escape
                _ = id;
            },
            .BinaryExpr => |bin| {
                try self.analyzeEscapeInExpr(bin.left, allocations, changed);
                try self.analyzeEscapeInExpr(bin.right, allocations, changed);
            },
            .UnaryExpr => |un| {
                try self.analyzeEscapeInExpr(un.operand, allocations, changed);
            },
            .CallExpr => |call| {
                try self.analyzeEscapeInExpr(call.callee, allocations, changed);

                // Arguments passed to functions escape (conservative)
                for (call.args) |arg| {
                    self.markEscaping(arg, allocations);
                    try self.analyzeEscapeInExpr(arg, allocations, changed);
                }
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |elem| {
                    try self.analyzeEscapeInExpr(elem, allocations, changed);
                }
            },
            .MemberExpr => |member| {
                try self.analyzeEscapeInExpr(member.object, allocations, changed);
            },
            .IndexExpr => |index| {
                try self.analyzeEscapeInExpr(index.array, allocations, changed);
                try self.analyzeEscapeInExpr(index.index, allocations, changed);
            },
            .AssignmentExpr => |assign| {
                // Assignment to member or index causes escape
                if (assign.target.* == .MemberExpr or assign.target.* == .IndexExpr) {
                    self.markEscaping(assign.value, allocations);
                }
                try self.analyzeEscapeInExpr(assign.target, allocations, changed);
                try self.analyzeEscapeInExpr(assign.value, allocations, changed);
            },
            else => {},
        }
    }

    fn isAllocation(self: *Pass, expr: *ast.Expr) bool {
        _ = self;
        return switch (expr.*) {
            .ArrayLiteral => true,
            .StructLiteral => true,
            .MapLiteral => true,
            .CallExpr => |call| {
                // Check if calling 'new' or similar allocation function
                if (call.callee.* == .Identifier) {
                    const name = call.callee.Identifier.name;
                    return std.mem.eql(u8, name, "new") or
                           std.mem.eql(u8, name, "alloc") or
                           std.mem.eql(u8, name, "create");
                }
                return false;
            },
            else => false,
        };
    }

    fn markEscaping(self: *Pass, expr: *ast.Expr, allocations: *std.StringHashMap(bool)) void {
        _ = self;

        if (expr.* == .Identifier) {
            const var_name = expr.Identifier.name;
            if (allocations.get(var_name)) |_| {
                // Mark as escaping
                allocations.put(var_name, true) catch {};
            }
        }
    }

    fn runVectorization(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        var dummy_changed = false;

        // Analysis-only pass: do not return `true` to PassManager's fixed-point loop
        // since the AST is not rewritten here (avoids 10-iteration spin).
        for (program.statements) |stmt| {
            try self.analyzeVectorizationInStmt(stmt, stats, &dummy_changed);
        }

        return false;
    }

    fn analyzeVectorizationInStmt(self: *Pass, stmt: ast.Stmt, stats: *PassManager.OptimizationStats, changed: *bool) anyerror!void {
        switch (stmt) {
            .FnDecl => |fn_decl| {
                try self.analyzeVectorizationInBlock(fn_decl.body, stats, changed);
            },
            .ForStmt => |for_stmt| {
                // Check if this loop is vectorizable
                if (try self.isVectorizableLoop(for_stmt, stats)) {
                    // Mark as vectorizable or transform
                    // For now, just count it
                    stats.loops_vectorized += 1;
                    changed.* = true;
                }
                try self.analyzeVectorizationInBlock(for_stmt.body, stats, changed);
            },
            .WhileStmt => |while_stmt| {
                try self.analyzeVectorizationInBlock(while_stmt.body, stats, changed);
            },
            .IfStmt => |if_stmt| {
                try self.analyzeVectorizationInBlock(if_stmt.then_block, stats, changed);
                if (if_stmt.else_block) |else_block| {
                    try self.analyzeVectorizationInBlock(else_block, stats, changed);
                }
            },
            else => {},
        }
    }

    fn analyzeVectorizationInBlock(self: *Pass, block: *const ast.BlockStmt, stats: *PassManager.OptimizationStats, changed: *bool) anyerror!void {
        for (block.statements) |stmt| {
            try self.analyzeVectorizationInStmt(stmt, stats, changed);
        }
    }

    fn isVectorizableLoop(self: *Pass, for_stmt: *ast.ForStmt, stats: *PassManager.OptimizationStats) !bool {
        _ = stats;

        // Check if loop iterates over a range or array
        if (for_stmt.iterable.* != .RangeExpr and
            for_stmt.iterable.* != .Identifier and
            for_stmt.iterable.* != .ArrayLiteral) {
            return false;
        }

        // Check if loop body contains vectorizable operations
        return self.hasVectorizableOperations(for_stmt.body);
    }

    fn hasVectorizableOperations(self: *Pass, block: *const ast.BlockStmt) bool {
        _ = self;

        // Look for array assignments with arithmetic operations
        for (block.statements) |stmt| {
            if (stmt == .ExprStmt) {
                const expr = stmt.ExprStmt;
                if (expr.* == .AssignmentExpr) {
                    const assign = expr.AssignmentExpr;

                    // Check if assigning to array index
                    if (assign.target.* == .IndexExpr) {
                        // Check if value is an arithmetic operation
                        if (assign.value.* == .BinaryExpr) {
                            const bin = assign.value.BinaryExpr;
                            const op = bin.op;

                            // These operations are vectorizable
                            if (op == .Add or op == .Sub or op == .Mul or
                                op == .Div or op == .Mod) {
                                return true;
                            }
                        }
                    }
                }
            }
        }

        return false;
    }

    fn runFunctionMerging(self: *Pass, program: *ast.Program, stats: *PassManager.OptimizationStats) !bool {
        const changed = false;

        // Build a map of function signatures to function declarations
        var function_map = std.StringHashMap(*ast.FnDecl).init(self.allocator);
        defer {
            var it = function_map.iterator();
            while (it.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            function_map.deinit();
        }

        // Collect all functions and check for duplicates
        for (program.statements) |stmt| {
            if (stmt == .FnDecl) {
                const fn_decl = stmt.FnDecl;

                // Create a signature for this function based on its body
                const signature = try self.getFunctionSignature(fn_decl);
                defer self.allocator.free(signature);

                if (function_map.get(signature)) |existing_fn| {
                    // Found a duplicate function!
                    // In a real implementation, we would:
                    // 1. Replace all calls to fn_decl with calls to existing_fn
                    // 2. Remove fn_decl from the program
                    // For now, just count it
                    _ = existing_fn;
                    stats.functions_merged += 1;
                    // Analysis-only until call rewriting is wired; don't spin PassManager.
                } else {
                    // Track this function
                    const sig_copy = try self.allocator.dupe(u8, signature);
                    try function_map.put(sig_copy, fn_decl);
                }
            }
        }

        return changed;
    }

    fn getFunctionSignature(self: *Pass, fn_decl: *ast.FnDecl) ![]const u8 {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        // Include parameter count and types in signature
        const param_str = try std.fmt.allocPrint(
            self.allocator,
            "params:{d};",
            .{fn_decl.params.len}
        );
        defer self.allocator.free(param_str);
        try buffer.appendSlice(self.allocator, param_str);

        // Include return type if present
        if (fn_decl.return_type) |ret_type| {
            try buffer.appendSlice(self.allocator, "ret:");
            try buffer.appendSlice(self.allocator, ret_type);
            try buffer.appendSlice(self.allocator, ";");
        }

        // Include body structure (simplified)
        try buffer.appendSlice(self.allocator, "body:");
        try self.appendBlockSignature(fn_decl.body, &buffer);

        return buffer.toOwnedSlice(self.allocator);
    }

    fn appendBlockSignature(self: *Pass, block: *const ast.BlockStmt, buffer: *std.ArrayList(u8)) anyerror!void {
        try buffer.appendSlice(self.allocator, "{");

        for (block.statements) |stmt| {
            try self.appendStmtSignature(stmt, buffer);
            try buffer.appendSlice(self.allocator, ";");
        }

        try buffer.appendSlice(self.allocator, "}");
    }

    fn appendExprSignature(self: *Pass, expr: *const ast.Expr, buffer: *std.ArrayList(u8)) anyerror!void {
        switch (expr.*) {
            .IntegerLiteral => |lit| {
                const s = try std.fmt.allocPrint(self.allocator, "int({d})", .{lit.value});
                defer self.allocator.free(s);
                try buffer.appendSlice(self.allocator, s);
            },
            .FloatLiteral => |lit| {
                const s = try std.fmt.allocPrint(self.allocator, "flt({d})", .{lit.value});
                defer self.allocator.free(s);
                try buffer.appendSlice(self.allocator, s);
            },
            .BooleanLiteral => |lit| try buffer.appendSlice(self.allocator, if (lit.value) "true" else "false"),
            .StringLiteral => |lit| {
                try buffer.appendSlice(self.allocator, "str(");
                try buffer.appendSlice(self.allocator, lit.value);
                try buffer.append(self.allocator, ')');
            },
            .Identifier => |id| {
                try buffer.appendSlice(self.allocator, "id(");
                try buffer.appendSlice(self.allocator, id.name);
                try buffer.append(self.allocator, ')');
            },
            .BinaryExpr => |bin| {
                try buffer.appendSlice(self.allocator, "bin(");
                try buffer.appendSlice(self.allocator, @tagName(bin.op));
                try buffer.append(self.allocator, ',');
                try self.appendExprSignature(bin.left, buffer);
                try buffer.append(self.allocator, ',');
                try self.appendExprSignature(bin.right, buffer);
                try buffer.append(self.allocator, ')');
            },
            .UnaryExpr => |un| {
                try buffer.appendSlice(self.allocator, "un(");
                try buffer.appendSlice(self.allocator, @tagName(un.op));
                try buffer.append(self.allocator, ',');
                try self.appendExprSignature(un.operand, buffer);
                try buffer.append(self.allocator, ')');
            },
            .CallExpr => |call| {
                try buffer.appendSlice(self.allocator, "call(");
                try self.appendExprSignature(call.callee, buffer);
                for (call.args) |arg| {
                    try buffer.append(self.allocator, ',');
                    try self.appendExprSignature(arg, buffer);
                }
                try buffer.append(self.allocator, ')');
            },
            else => try buffer.appendSlice(self.allocator, @tagName(expr.*)),
        }
    }

    fn appendStmtSignature(self: *Pass, stmt: ast.Stmt, buffer: *std.ArrayList(u8)) anyerror!void {
        switch (stmt) {
            .LetDecl => |decl| {
                try buffer.appendSlice(self.allocator, "let(");
                try buffer.appendSlice(self.allocator, decl.name);
                if (decl.value) |v| {
                    try buffer.append(self.allocator, '=');
                    try self.appendExprSignature(v, buffer);
                }
                try buffer.append(self.allocator, ')');
            },
            .ReturnStmt => |ret| {
                try buffer.appendSlice(self.allocator, "ret(");
                if (ret.value) |v| try self.appendExprSignature(v, buffer);
                try buffer.append(self.allocator, ')');
            },
            .IfStmt => |is| {
                try buffer.appendSlice(self.allocator, "if(");
                try self.appendExprSignature(is.condition, buffer);
                try buffer.append(self.allocator, ',');
                try self.appendBlockSignature(is.then_block, buffer);
                if (is.else_block) |eb| {
                    try buffer.append(self.allocator, ',');
                    try self.appendBlockSignature(eb, buffer);
                }
                try buffer.append(self.allocator, ')');
            },
            .WhileStmt => |ws| {
                try buffer.appendSlice(self.allocator, "while(");
                try self.appendExprSignature(ws.condition, buffer);
                try buffer.append(self.allocator, ',');
                try self.appendBlockSignature(ws.body, buffer);
                try buffer.append(self.allocator, ')');
            },
            .ForStmt => |fs| {
                try buffer.appendSlice(self.allocator, "for(");
                try buffer.appendSlice(self.allocator, fs.iterator);
                try buffer.append(self.allocator, ',');
                try self.appendExprSignature(fs.iterable, buffer);
                try buffer.append(self.allocator, ',');
                try self.appendBlockSignature(fs.body, buffer);
                try buffer.append(self.allocator, ')');
            },
            .ExprStmt => |expr| {
                try buffer.appendSlice(self.allocator, "expr(");
                try self.appendExprSignature(expr, buffer);
                try buffer.append(self.allocator, ')');
            },
            else => try buffer.appendSlice(self.allocator, @tagName(stmt)),
        }
    }
};
