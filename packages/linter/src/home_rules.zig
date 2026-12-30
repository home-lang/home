//! High-signal `.home` semantic, performance, test-quality, and dead-code lint rules
//! inspired by Blood's `compiler/lint/` catalog (RFC 0003), emitting Pickier-compatible
//! diagnostics and honoring Pickier disable directives (`D018`).

const std = @import("std");
const ast = @import("ast");
const linter_mod = @import("linter.zig");
const pickier_bridge = @import("pickier_bridge.zig");
const LintDiagnostic = linter_mod.LintDiagnostic;
const Severity = linter_mod.Severity;

pub const RuleId = struct {
    pub const silent_catch = "home/silent-catch";
    pub const assertless_test = "home/assertless-test";
    pub const conditional_assert = "home/conditional-assert";
    pub const sleep_in_test = "home/sleep-in-test";
    pub const todo_left_in_prod = "home/todo-left-in-prod";
    pub const duplicate_match_arm = "home/duplicate-match-arm";
    pub const wildcard_enum_match = "home/wildcard-enum-match";
    pub const swappable_str_params = "home/swappable-str-params";
    pub const bool_param_flag = "home/bool-param-flag";
    pub const clone_in_loop = "home/clone-in-loop";
    pub const remove_front_in_loop = "home/remove-front-in-loop";
    pub const unwired_export = "home/unwired-export";
};

const WalkContext = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    in_test: bool = false,
    loop_depth: usize = 0,
    out: *std.ArrayList(LintDiagnostic),

    fn emit(
        self: *WalkContext,
        rule_id: []const u8,
        severity: Severity,
        message: []const u8,
        loc: ast.SourceLocation,
        owns_message: bool,
    ) !void {
        if (pickier_bridge.isLineSuppressed(self.source, loc.line, rule_id)) {
            if (owns_message) self.allocator.free(message);
            return;
        }
        try self.out.append(self.allocator, .{
            .rule_id = rule_id,
            .severity = severity,
            .message = message,
            .line = loc.line,
            .column = loc.column,
            .end_line = loc.line,
            .end_column = loc.column + 1,
            .owns_message = owns_message,
        });
    }
};

const TestAssertStats = struct {
    unconditional_asserts: usize = 0,
    conditional_asserts: usize = 0,
    sleep_loc: ?ast.SourceLocation = null,
};

pub fn runSemanticRules(
    allocator: std.mem.Allocator,
    source: []const u8,
    program: *const ast.Program,
    out: *std.ArrayList(LintDiagnostic),
) !void {
    var ctx = WalkContext{
        .allocator = allocator,
        .source = source,
        .out = out,
    };
    for (program.statements) |stmt| {
        try checkStmt(&ctx, stmt);
    }
}

/// Whole-module dead-code reachability check (`home lint --dead [--entry NAME]`).
/// Traces callees/references from `main`, `test` functions, `export` functions, and
/// any explicit `entry_names`, reporting unreachable top-level functions.
pub fn runDeadCodeCheck(
    allocator: std.mem.Allocator,
    source: []const u8,
    program: *const ast.Program,
    entry_names: []const []const u8,
    out: *std.ArrayList(LintDiagnostic),
) !void {
    var fns = std.StringHashMap(*const ast.FnDecl).init(allocator);
    defer fns.deinit();

    var roots = std.ArrayList([]const u8).empty;
    defer roots.deinit(allocator);

    for (program.statements) |stmt| {
        if (stmt == .FnDecl) {
            const f = stmt.FnDecl;
            if (f.is_extern or f.is_forward_decl) continue;
            try fns.put(f.name, f);
            var is_root = f.is_test or f.is_exported or std.mem.eql(u8, f.name, "main");
            if (!is_root) {
                for (entry_names) |entry| {
                    if (std.mem.eql(u8, f.name, entry)) {
                        is_root = true;
                        break;
                    }
                }
            }
            if (is_root) try roots.append(allocator, f.name);
        }
    }

    // If the file is a pure library with no main/tests/entries, treat `pub` fns as roots
    // only when no explicit `--entry` was supplied.
    if (roots.items.len == 0 and entry_names.len == 0) {
        for (program.statements) |stmt| {
            if (stmt == .FnDecl and stmt.FnDecl.is_public) {
                try roots.append(allocator, stmt.FnDecl.name);
            }
        }
    }

    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();

    var queue = std.ArrayList([]const u8).empty;
    defer queue.deinit(allocator);

    for (roots.items) |r| {
        if (!visited.contains(r)) {
            try visited.put(r, {});
            try queue.append(allocator, r);
        }
    }

    var refs = std.StringHashMap(void).init(allocator);
    defer refs.deinit();

    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const name = queue.items[idx];
        const f = fns.get(name) orelse continue;
        refs.clearRetainingCapacity();
        try collectBlockRefs(f.body, &refs);
        var it = refs.keyIterator();
        while (it.next()) |ref_name| {
            if (fns.contains(ref_name.*) and !visited.contains(ref_name.*)) {
                try visited.put(ref_name.*, {});
                try queue.append(allocator, ref_name.*);
            }
        }
    }

    var ctx = WalkContext{
        .allocator = allocator,
        .source = source,
        .out = out,
    };

    for (program.statements) |stmt| {
        if (stmt != .FnDecl) continue;
        const f = stmt.FnDecl;
        if (f.is_extern or f.is_forward_decl) continue;
        if (!visited.contains(f.name)) {
            const msg = try std.fmt.allocPrint(
                allocator,
                "Function '{s}' is never reached from any entry point or test",
                .{f.name},
            );
            try ctx.emit(RuleId.unwired_export, .warning, msg, f.node.loc, true);
        }
    }
}

fn checkFnSignature(ctx: *WalkContext, f: *const ast.FnDecl) !void {
    if (f.is_test) return;

    // home/swappable-str-params: 4+ consecutive `string` parameters
    var str_run: usize = 0;
    var bool_count: usize = 0;
    for (f.params) |p| {
        if (std.mem.eql(u8, p.type_name, "string") or std.mem.eql(u8, p.type_name, "str")) {
            str_run += 1;
            if (str_run == 4) {
                const msg = try std.fmt.allocPrint(
                    ctx.allocator,
                    "Function '{s}' takes 4+ consecutive string parameters; group them in a struct to prevent argument swaps",
                    .{f.name},
                );
                try ctx.emit(RuleId.swappable_str_params, .warning, msg, f.node.loc, true);
            }
        } else {
            str_run = 0;
        }
        if (std.mem.eql(u8, p.type_name, "bool")) {
            bool_count += 1;
        }
    }

    // home/bool-param-flag: 2+ bool flag parameters on public functions
    if (f.is_public and bool_count >= 2) {
        const msg = try std.fmt.allocPrint(
            ctx.allocator,
            "Public function '{s}' has {d} bool flag parameters; prefer an explicit options struct or enum",
            .{ f.name, bool_count },
        );
        try ctx.emit(RuleId.bool_param_flag, .warning, msg, f.node.loc, true);
    }
}

fn checkStmt(ctx: *WalkContext, stmt: ast.Stmt) anyerror!void {
    switch (stmt) {
        .FnDecl => |f| {
            try checkFnSignature(ctx, f);
            const prev_test = ctx.in_test;
            const prev_loop = ctx.loop_depth;
            ctx.in_test = f.is_test;
            ctx.loop_depth = 0;
            defer {
                ctx.in_test = prev_test;
                ctx.loop_depth = prev_loop;
            }
            if (f.is_test) {
                try auditTestBody(ctx, f.body, f.node.loc);
            }
            try checkBlock(ctx, f.body);
        },
        .ItTestDecl => |t| {
            const prev_test = ctx.in_test;
            ctx.in_test = true;
            defer ctx.in_test = prev_test;
            try auditTestBody(ctx, t.body, t.node.loc);
            try checkBlock(ctx, t.body);
        },
        .ImplDecl => |impl_decl| {
            for (impl_decl.methods) |m| {
                try checkFnSignature(ctx, m);
                try checkBlock(ctx, m.body);
            }
        },
        .TryStmt => |ts| {
            try checkBlock(ctx, ts.try_block);
            for (ts.catch_clauses) |cc| {
                if (cc.body.statements.len == 0) {
                    try ctx.emit(
                        RuleId.silent_catch,
                        .warning,
                        "Empty catch block silently swallows errors; handle, log, or re-propagate",
                        cc.node.loc,
                        false,
                    );
                }
                try checkBlock(ctx, cc.body);
            }
            if (ts.finally_block) |fb| try checkBlock(ctx, fb);
        },
        .MatchStmt => |ms| {
            try checkExpr(ctx, ms.value);
            try checkMatchArms(ctx, ms.arms);
        },
        .WhileStmt => |w| {
            try checkExpr(ctx, w.condition);
            ctx.loop_depth += 1;
            defer ctx.loop_depth -= 1;
            try checkBlock(ctx, w.body);
        },
        .DoWhileStmt => |dw| {
            ctx.loop_depth += 1;
            defer ctx.loop_depth -= 1;
            try checkBlock(ctx, dw.body);
            try checkExpr(ctx, dw.condition);
        },
        .ForStmt => |f| {
            try checkExpr(ctx, f.iterable);
            ctx.loop_depth += 1;
            defer ctx.loop_depth -= 1;
            try checkBlock(ctx, f.body);
        },
        .IfStmt => |i| {
            try checkExpr(ctx, i.condition);
            try checkBlock(ctx, i.then_block);
            if (i.else_block) |eb| try checkBlock(ctx, eb);
        },
        .IfLetStmt => |il| {
            try checkExpr(ctx, il.value);
            try checkBlock(ctx, il.then_block);
            if (il.else_block) |eb| try checkBlock(ctx, eb);
        },
        .BlockStmt => |b| try checkBlock(ctx, b),
        .LetDecl => |d| {
            if (d.value) |v| try checkExpr(ctx, v);
        },
        .ReturnStmt => |r| {
            if (r.value) |v| try checkExpr(ctx, v);
        },
        .DeferStmt => |d| try checkExpr(ctx, d.body),
        .AssertStmt => |a| {
            try checkExpr(ctx, a.condition);
            if (a.message) |m| try checkExpr(ctx, m);
        },
        .ExprStmt => |e| try checkExpr(ctx, e),
        else => {},
    }
}

fn checkBlock(ctx: *WalkContext, block: *const ast.BlockStmt) anyerror!void {
    for (block.statements) |s| try checkStmt(ctx, s);
}

fn checkMatchArms(ctx: *WalkContext, arms: []const *ast.MatchArm) !void {
    var seen_keys = std.StringHashMap(void).init(ctx.allocator);
    defer {
        var it = seen_keys.keyIterator();
        while (it.next()) |k| ctx.allocator.free(k.*);
        seen_keys.deinit();
    }

    var saw_enum_variant = false;
    var wildcard_loc: ?ast.SourceLocation = null;

    for (arms) |arm| {
        if (arm.guard == null) {
            if (try patternKeyAlloc(ctx.allocator, arm.pattern)) |key| {
                if (seen_keys.contains(key)) {
                    ctx.allocator.free(key);
                    try ctx.emit(
                        RuleId.duplicate_match_arm,
                        .warning,
                        "Duplicate match arm pattern is unreachable",
                        arm.node.loc,
                        false,
                    );
                } else {
                    try seen_keys.put(key, {});
                }
            }
        }
        switch (arm.pattern.*) {
            .EnumVariant => saw_enum_variant = true,
            .Wildcard => wildcard_loc = arm.node.loc,
            else => {},
        }
        if (arm.guard) |g| try checkExpr(ctx, g);
        try checkExpr(ctx, arm.body);
    }

    if (saw_enum_variant) {
        if (wildcard_loc) |wloc| {
            try ctx.emit(
                RuleId.wildcard_enum_match,
                .info,
                "Wildcard `_` arm on enum match can silently hide newly added variants; match variants explicitly",
                wloc,
                false,
            );
        }
    }
}

fn patternKeyAlloc(allocator: std.mem.Allocator, pat: *const ast.Pattern) !?[]u8 {
    return switch (pat.*) {
        .Wildcard => try allocator.dupe(u8, "_"),
        .BoolLiteral => |b| try allocator.dupe(u8, if (b) "bool:true" else "bool:false"),
        .IntLiteral => |i| try std.fmt.allocPrint(allocator, "int:{d}", .{i}),
        .StringLiteral => |s| try std.fmt.allocPrint(allocator, "str:{s}", .{s}),
        .EnumVariant => |ev| if (ev.payload == null)
            try std.fmt.allocPrint(allocator, "enum:{s}", .{ev.variant})
        else
            null,
        else => null,
    };
}

fn checkExpr(ctx: *WalkContext, expr: *const ast.Expr) anyerror!void {
    switch (expr.*) {
        .CallExpr => |call| {
            try checkExpr(ctx, call.callee);
            for (call.args) |arg| try checkExpr(ctx, arg);

            // home/todo-left-in-prod
            if (!ctx.in_test and call.callee.* == .Identifier) {
                const name = call.callee.Identifier.name;
                if (std.mem.eql(u8, name, "todo") or std.mem.eql(u8, name, "unimplemented")) {
                    try ctx.emit(
                        RuleId.todo_left_in_prod,
                        .warning,
                        "Placeholder `todo`/`unimplemented` call left in non-test code",
                        call.node.loc,
                        false,
                    );
                }
            }

            // Loop performance rules: `.clone()` and `.remove(0)`
            if (ctx.loop_depth > 0 and call.callee.* == .MemberExpr) {
                const member = call.callee.MemberExpr.member;
                if (std.mem.eql(u8, member, "clone") and call.args.len == 0) {
                    try ctx.emit(
                        RuleId.clone_in_loop,
                        .warning,
                        "Cloning inside a loop allocates on every iteration; borrow or hoist outside the loop",
                        call.node.loc,
                        false,
                    );
                } else if (std.mem.eql(u8, member, "remove") and call.args.len == 1 and
                    call.args[0].* == .IntegerLiteral and call.args[0].IntegerLiteral.value == 0)
                {
                    try ctx.emit(
                        RuleId.remove_front_in_loop,
                        .warning,
                        "Removing index 0 inside a loop is O(N^2); use a cursor or VecDeque.pop_front",
                        call.node.loc,
                        false,
                    );
                }
            }
        },
        .BinaryExpr => |b| {
            try checkExpr(ctx, b.left);
            try checkExpr(ctx, b.right);
        },
        .UnaryExpr => |u| try checkExpr(ctx, u.operand),
        .AssignmentExpr => |a| {
            try checkExpr(ctx, a.target);
            try checkExpr(ctx, a.value);
        },
        .MemberExpr => |m| try checkExpr(ctx, m.object),
        .IndexExpr => |ix| {
            try checkExpr(ctx, ix.array);
            try checkExpr(ctx, ix.index);
        },
        .ArrayLiteral => |arr| {
            for (arr.elements) |el| try checkExpr(ctx, el);
        },
        .BlockExpr => |b| {
            for (b.statements) |s| try checkStmt(ctx, s);
        },
        .IfExpr => |ie| {
            try checkExpr(ctx, ie.condition);
            try checkExpr(ctx, ie.then_branch);
            try checkExpr(ctx, ie.else_branch);
        },
        .MatchExpr => |me| {
            try checkExpr(ctx, me.value);
            var saw_enum_variant = false;
            var wildcard_loc: ?ast.SourceLocation = null;
            for (me.arms) |arm| {
                switch (arm.pattern.*) {
                    .MemberExpr, .CallExpr => saw_enum_variant = true,
                    .Identifier => |id| {
                        if (std.mem.eql(u8, id.name, "_")) wildcard_loc = arm.pattern.getLocation();
                    },
                    else => {},
                }
                if (arm.guard) |g| try checkExpr(ctx, g);
                try checkExpr(ctx, arm.body);
            }
            if (saw_enum_variant) {
                if (wildcard_loc) |wloc| {
                    try ctx.emit(
                        RuleId.wildcard_enum_match,
                        .info,
                        "Wildcard `_` arm on enum match can silently hide newly added variants; match variants explicitly",
                        wloc,
                        false,
                    );
                }
            }
        },
        else => {},
    }
}

fn auditTestBody(ctx: *WalkContext, body: *const ast.BlockStmt, loc: ast.SourceLocation) !void {
    var stats = TestAssertStats{};
    scanTestBlock(body, false, &stats);
    if (stats.sleep_loc) |sloc| {
        try ctx.emit(
            RuleId.sleep_in_test,
            .warning,
            "Avoid sleeping in tests; use deterministic virtual clocks or explicit synchronization",
            sloc,
            false,
        );
    }
    if (stats.unconditional_asserts == 0 and stats.conditional_asserts == 0) {
        try ctx.emit(
            RuleId.assertless_test,
            .warning,
            "Test contains no assertions (`assert` / `expect`); add an explicit verification check",
            loc,
            false,
        );
    } else if (stats.unconditional_asserts == 0 and stats.conditional_asserts > 0) {
        try ctx.emit(
            RuleId.conditional_assert,
            .warning,
            "Test only asserts inside conditional branches and may pass vacuously",
            loc,
            false,
        );
    }
}

fn scanTestBlock(block: *const ast.BlockStmt, in_cond: bool, stats: *TestAssertStats) void {
    for (block.statements) |stmt| {
        switch (stmt) {
            .AssertStmt => {
                if (in_cond) stats.conditional_asserts += 1 else stats.unconditional_asserts += 1;
            },
            .IfStmt => |i| {
                scanTestExpr(i.condition, in_cond, stats);
                scanTestBlock(i.then_block, true, stats);
                if (i.else_block) |eb| scanTestBlock(eb, true, stats);
            },
            .IfLetStmt => |il| {
                scanTestExpr(il.value, in_cond, stats);
                scanTestBlock(il.then_block, true, stats);
                if (il.else_block) |eb| scanTestBlock(eb, true, stats);
            },
            .WhileStmt => |w| scanTestBlock(w.body, true, stats),
            .ForStmt => |f| scanTestBlock(f.body, true, stats),
            .BlockStmt => |b| scanTestBlock(b, in_cond, stats),
            .ExprStmt => |e| scanTestExpr(e, in_cond, stats),
            .LetDecl => |d| {
                if (d.value) |v| scanTestExpr(v, in_cond, stats);
            },
            else => {},
        }
    }
}

fn scanTestExpr(expr: *const ast.Expr, in_cond: bool, stats: *TestAssertStats) void {
    switch (expr.*) {
        .CallExpr => |call| {
            var callee_name: ?[]const u8 = null;
            if (call.callee.* == .Identifier) {
                callee_name = call.callee.Identifier.name;
            } else if (call.callee.* == .MemberExpr) {
                callee_name = call.callee.MemberExpr.member;
            }
            if (callee_name) |name| {
                if (std.mem.startsWith(u8, name, "assert") or std.mem.startsWith(u8, name, "expect")) {
                    if (in_cond) stats.conditional_asserts += 1 else stats.unconditional_asserts += 1;
                } else if (std.mem.eql(u8, name, "sleep") or
                    std.mem.eql(u8, name, "sleep_ms") or
                    std.mem.eql(u8, name, "sleep_ns"))
                {
                    if (stats.sleep_loc == null) stats.sleep_loc = call.node.loc;
                }
            }
            for (call.args) |arg| scanTestExpr(arg, in_cond, stats);
        },
        .BlockExpr => |b| {
            for (b.statements) |s| {
                if (s == .AssertStmt) {
                    if (in_cond) stats.conditional_asserts += 1 else stats.unconditional_asserts += 1;
                } else if (s == .ExprStmt) {
                    scanTestExpr(s.ExprStmt, in_cond, stats);
                }
            }
        },
        else => {},
    }
}

fn collectBlockRefs(block: *const ast.BlockStmt, refs: *std.StringHashMap(void)) anyerror!void {
    for (block.statements) |stmt| {
        switch (stmt) {
            .LetDecl => |d| {
                if (d.value) |v| try collectExprRefs(v, refs);
            },
            .ReturnStmt => |r| {
                if (r.value) |v| try collectExprRefs(v, refs);
            },
            .IfStmt => |i| {
                try collectExprRefs(i.condition, refs);
                try collectBlockRefs(i.then_block, refs);
                if (i.else_block) |eb| try collectBlockRefs(eb, refs);
            },
            .IfLetStmt => |il| {
                try collectExprRefs(il.value, refs);
                try collectBlockRefs(il.then_block, refs);
                if (il.else_block) |eb| try collectBlockRefs(eb, refs);
            },
            .WhileStmt => |w| {
                try collectExprRefs(w.condition, refs);
                try collectBlockRefs(w.body, refs);
            },
            .ForStmt => |f| {
                try collectExprRefs(f.iterable, refs);
                try collectBlockRefs(f.body, refs);
            },
            .BlockStmt => |b| try collectBlockRefs(b, refs),
            .TryStmt => |ts| {
                try collectBlockRefs(ts.try_block, refs);
                for (ts.catch_clauses) |cc| try collectBlockRefs(cc.body, refs);
                if (ts.finally_block) |fb| try collectBlockRefs(fb, refs);
            },
            .DeferStmt => |d| try collectExprRefs(d.body, refs),
            .AssertStmt => |a| try collectExprRefs(a.condition, refs),
            .MatchStmt => |ms| {
                try collectExprRefs(ms.value, refs);
                for (ms.arms) |arm| {
                    if (arm.guard) |g| try collectExprRefs(g, refs);
                    try collectExprRefs(arm.body, refs);
                }
            },
            .ExprStmt => |e| try collectExprRefs(e, refs),
            else => {},
        }
    }
}

fn collectExprRefs(expr: *const ast.Expr, refs: *std.StringHashMap(void)) anyerror!void {
    switch (expr.*) {
        .Identifier => |id| try refs.put(id.name, {}),
        .CallExpr => |c| {
            try collectExprRefs(c.callee, refs);
            for (c.args) |a| try collectExprRefs(a, refs);
        },
        .BinaryExpr => |b| {
            try collectExprRefs(b.left, refs);
            try collectExprRefs(b.right, refs);
        },
        .UnaryExpr => |u| try collectExprRefs(u.operand, refs),
        .AssignmentExpr => |a| {
            try collectExprRefs(a.target, refs);
            try collectExprRefs(a.value, refs);
        },
        .MemberExpr => |m| try collectExprRefs(m.object, refs),
        .IndexExpr => |ix| {
            try collectExprRefs(ix.array, refs);
            try collectExprRefs(ix.index, refs);
        },
        .ArrayLiteral => |arr| {
            for (arr.elements) |el| try collectExprRefs(el, refs);
        },
        .IfExpr => |ie| {
            try collectExprRefs(ie.condition, refs);
            try collectExprRefs(ie.then_branch, refs);
            try collectExprRefs(ie.else_branch, refs);
        },
        .BlockExpr => |b| {
            for (b.statements) |s| {
                if (s == .ExprStmt) try collectExprRefs(s.ExprStmt, refs);
            }
        },
        else => {},
    }
}

test "home_rules: catches silent-catch, clone-in-loop, remove-front-in-loop, swappable-str-params, and dead code" {
    const Lexer = @import("lexer").Lexer;
    const Parser = @import("parser").Parser;
    const allocator = std.testing.allocator;

    const src =
        \\fn bad(a: string, b: string, c: string, d: string) {
        \\    for (x in items) {
        \\        let y = x.clone()
        \\        items.remove(0)
        \\    }
        \\    try {
        \\        work()
        \\    } catch {
        \\    }
        \\}
        \\fn unused_helper() {
        \\    todo()
        \\}
        \\fn main() {
        \\    bad("a", "b", "c", "d")
        \\}
    ;

    var lex = Lexer.init(allocator, src);
    var tokens = try lex.tokenize();
    defer tokens.deinit(allocator);

    var parser = try Parser.init(allocator, tokens.items);
    defer parser.deinit();
    const prog = try parser.parse();
    defer prog.deinit(allocator);

    var diags = std.ArrayList(LintDiagnostic).empty;
    defer {
        for (diags.items) |d| {
            if (d.owns_message) allocator.free(d.message);
        }
        diags.deinit(allocator);
    }

    try runSemanticRules(allocator, src, prog, &diags);
    try runDeadCodeCheck(allocator, src, prog, &.{}, &diags);

    var saw_swappable = false;
    var saw_clone = false;
    var saw_remove = false;
    var saw_silent_catch = false;
    var saw_todo = false;
    var saw_dead = false;

    for (diags.items) |d| {
        if (std.mem.eql(u8, d.rule_id, RuleId.swappable_str_params)) saw_swappable = true;
        if (std.mem.eql(u8, d.rule_id, RuleId.clone_in_loop)) saw_clone = true;
        if (std.mem.eql(u8, d.rule_id, RuleId.remove_front_in_loop)) saw_remove = true;
        if (std.mem.eql(u8, d.rule_id, RuleId.silent_catch)) saw_silent_catch = true;
        if (std.mem.eql(u8, d.rule_id, RuleId.todo_left_in_prod)) saw_todo = true;
        if (std.mem.eql(u8, d.rule_id, RuleId.unwired_export)) saw_dead = true;
    }

    try std.testing.expect(saw_swappable);
    try std.testing.expect(saw_clone);
    try std.testing.expect(saw_remove);
    try std.testing.expect(saw_silent_catch);
    try std.testing.expect(saw_todo);
    try std.testing.expect(saw_dead);
}
