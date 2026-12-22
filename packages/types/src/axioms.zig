const std = @import("std");
const ast = @import("ast");

/// Categories of unproved assumptions and trust boundaries recorded in a
/// `*.verdict.axioms` manifest (RFC 0002 Phase 1).
pub const AxiomKind = enum {
    unsafe_fn,
    extern_fn,
    unsafe_block,
    inline_asm,
    unproved_requires,
    unproved_ensures,

    pub fn label(self: AxiomKind) []const u8 {
        return switch (self) {
            .unsafe_fn => "unsafe_fn",
            .extern_fn => "extern_fn",
            .unsafe_block => "unsafe_block",
            .inline_asm => "inline_asm",
            .unproved_requires => "unproved_requires",
            .unproved_ensures => "unproved_ensures",
        };
    }
};

/// A single audited assumption / trust boundary in a Home program.
/// All string slices are either static literals or borrowed from the AST.
pub const AxiomEntry = struct {
    kind: AxiomKind,
    symbol: []const u8,
    detail: []const u8,
    message: ?[]const u8 = null,
    loc: ast.SourceLocation,
};

pub const AxiomSummary = struct {
    total: usize = 0,
    unsafe_fn: usize = 0,
    extern_fn: usize = 0,
    unsafe_block: usize = 0,
    inline_asm: usize = 0,
    unproved_requires: usize = 0,
    unproved_ensures: usize = 0,
};

/// Collected axiom audit ledger for a parsed Home source file.
pub const AxiomReport = struct {
    source_path: []const u8,
    entries: std.ArrayList(AxiomEntry),

    pub fn deinit(self: *AxiomReport, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    pub fn summary(self: *const AxiomReport) AxiomSummary {
        var s = AxiomSummary{};
        s.total = self.entries.items.len;
        for (self.entries.items) |entry| {
            switch (entry.kind) {
                .unsafe_fn => s.unsafe_fn += 1,
                .extern_fn => s.extern_fn += 1,
                .unsafe_block => s.unsafe_block += 1,
                .inline_asm => s.inline_asm += 1,
                .unproved_requires => s.unproved_requires += 1,
                .unproved_ensures => s.unproved_ensures += 1,
            }
        }
        return s;
    }

    /// Format the report into deterministic, line-oriented `.verdict.axioms` text.
    pub fn formatAlloc(self: *const AxiomReport, allocator: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        const s = self.summary();
        const header = try std.fmt.allocPrint(
            allocator,
            "# Home Verification Axiom Ledger (Phase 1 - RFC 0002)\n" ++
                "source: {s}\n" ++
                "tier: tier1-dynamic-contracts\n" ++
                "total_axioms: {d}\n" ++
                "summary: unsafe_fn={d} extern_fn={d} unsafe_block={d} inline_asm={d} unproved_requires={d} unproved_ensures={d}\n",
            .{
                self.source_path,
                s.total,
                s.unsafe_fn,
                s.extern_fn,
                s.unsafe_block,
                s.inline_asm,
                s.unproved_requires,
                s.unproved_ensures,
            },
        );
        defer allocator.free(header);
        try buf.appendSlice(allocator, header);

        if (self.entries.items.len == 0) {
            try buf.appendSlice(allocator, "\n(no axioms recorded)\n");
            return buf.toOwnedSlice(allocator);
        }

        try buf.append(allocator, '\n');
        for (self.entries.items) |entry| {
            const line = try std.fmt.allocPrint(
                allocator,
                "[{s}] {s}:{d}:{d} symbol={s} detail=\"{s}\"",
                .{
                    entry.kind.label(),
                    self.source_path,
                    entry.loc.line,
                    entry.loc.column,
                    entry.symbol,
                    entry.detail,
                },
            );
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);

            if (entry.message) |msg| {
                try buf.appendSlice(allocator, " message=\"");
                for (msg) |ch| {
                    switch (ch) {
                        '"' => try buf.appendSlice(allocator, "\\\""),
                        '\\' => try buf.appendSlice(allocator, "\\\\"),
                        '\n' => try buf.appendSlice(allocator, "\\n"),
                        '\r' => try buf.appendSlice(allocator, "\\r"),
                        else => try buf.append(allocator, ch),
                    }
                }
                try buf.append(allocator, '"');
            }
            try buf.append(allocator, '\n');
        }

        return buf.toOwnedSlice(allocator);
    }
};

/// Build the default `*.verdict.axioms` output path for a given source or build path.
pub fn defaultOutputPath(allocator: std.mem.Allocator, base_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.verdict.axioms", .{base_path});
}

/// Walk a parsed Home program and collect every `unsafe`, `extern`, inline-asm,
/// and unproved contract clause into an `AxiomReport`.
pub fn collectProgramAxioms(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
) !AxiomReport {
    var report = AxiomReport{
        .source_path = source_path,
        .entries = std.ArrayList(AxiomEntry).empty,
    };
    errdefer report.deinit(allocator);

    for (program.statements) |stmt| {
        try collectStmt(allocator, &report, stmt, "<top-level>");
    }

    return report;
}

fn collectFnDecl(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    fn_decl: *const ast.FnDecl,
) std.mem.Allocator.Error!void {
    if (fn_decl.is_extern) {
        try report.entries.append(allocator, .{
            .kind = .extern_fn,
            .symbol = fn_decl.name,
            .detail = "extern function boundary (assumed contract)",
            .loc = fn_decl.node.loc,
        });
    }
    if (fn_decl.is_unsafe) {
        try report.entries.append(allocator, .{
            .kind = .unsafe_fn,
            .symbol = fn_decl.name,
            .detail = "unsafe function body",
            .loc = fn_decl.node.loc,
        });
    }
    for (fn_decl.requires_clauses) |clause| {
        const loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();
        try report.entries.append(allocator, .{
            .kind = .unproved_requires,
            .symbol = fn_decl.name,
            .detail = "requires clause (runtime-checked; not statically discharged)",
            .message = clause.message,
            .loc = loc,
        });
        try collectExpr(allocator, report, clause.condition, fn_decl.name);
    }
    for (fn_decl.ensures_clauses) |clause| {
        const loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();
        try report.entries.append(allocator, .{
            .kind = .unproved_ensures,
            .symbol = fn_decl.name,
            .detail = "ensures clause (runtime-checked; not statically discharged)",
            .message = clause.message,
            .loc = loc,
        });
        try collectExpr(allocator, report, clause.condition, fn_decl.name);
    }
    try collectBlock(allocator, report, fn_decl.body, fn_decl.name);
}

fn collectBlock(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    block: *const ast.BlockStmt,
    enclosing_symbol: []const u8,
) std.mem.Allocator.Error!void {
    if (block.is_unsafe) {
        try report.entries.append(allocator, .{
            .kind = .unsafe_block,
            .symbol = enclosing_symbol,
            .detail = "unsafe block",
            .loc = block.node.loc,
        });
    }
    for (block.statements) |stmt| {
        try collectStmt(allocator, report, stmt, enclosing_symbol);
    }
}

fn collectStmt(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    stmt: ast.Stmt,
    enclosing_symbol: []const u8,
) std.mem.Allocator.Error!void {
    switch (stmt) {
        .FnDecl => |fn_decl| try collectFnDecl(allocator, report, fn_decl),
        .StructDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method);
        },
        .EnumDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method);
        },
        .ImplDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method);
        },
        .ExtendDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method);
        },
        .ItTestDecl => |decl| try collectBlock(allocator, report, decl.body, decl.description),
        .BlockStmt => |block| try collectBlock(allocator, report, block, enclosing_symbol),
        .LetDecl => |decl| {
            if (decl.value) |val| try collectExpr(allocator, report, val, enclosing_symbol);
        },
        .TupleDestructureDecl => |decl| try collectExpr(allocator, report, decl.value, enclosing_symbol),
        .ReturnStmt => |ret| {
            if (ret.value) |val| try collectExpr(allocator, report, val, enclosing_symbol);
        },
        .ExprStmt => |expr| try collectExpr(allocator, report, expr, enclosing_symbol),
        .AssertStmt => |a| {
            try collectExpr(allocator, report, a.condition, enclosing_symbol);
            if (a.message) |m| try collectExpr(allocator, report, m, enclosing_symbol);
        },
        .DeferStmt => |d| try collectExpr(allocator, report, d.body, enclosing_symbol),
        .IfStmt => |if_stmt| {
            try collectExpr(allocator, report, if_stmt.condition, enclosing_symbol);
            try collectBlock(allocator, report, if_stmt.then_block, enclosing_symbol);
            if (if_stmt.else_block) |eb| try collectBlock(allocator, report, eb, enclosing_symbol);
        },
        .IfLetStmt => |if_let| {
            try collectExpr(allocator, report, if_let.value, enclosing_symbol);
            try collectBlock(allocator, report, if_let.then_block, enclosing_symbol);
            if (if_let.else_block) |eb| try collectBlock(allocator, report, eb, enclosing_symbol);
        },
        .WhileStmt => |w| {
            try collectExpr(allocator, report, w.condition, enclosing_symbol);
            if (w.continue_expr) |ce| try collectExpr(allocator, report, ce, enclosing_symbol);
            try collectBlock(allocator, report, w.body, enclosing_symbol);
        },
        .DoWhileStmt => |dw| {
            try collectBlock(allocator, report, dw.body, enclosing_symbol);
            try collectExpr(allocator, report, dw.condition, enclosing_symbol);
        },
        .ForStmt => |f| {
            try collectExpr(allocator, report, f.iterable, enclosing_symbol);
            try collectBlock(allocator, report, f.body, enclosing_symbol);
        },
        .SwitchStmt => |sw| {
            try collectExpr(allocator, report, sw.value, enclosing_symbol);
            for (sw.cases) |case| {
                for (case.patterns) |pat| try collectExpr(allocator, report, pat, enclosing_symbol);
                for (case.body) |bs| try collectStmt(allocator, report, bs, enclosing_symbol);
            }
        },
        .MatchStmt => |m| {
            try collectExpr(allocator, report, m.value, enclosing_symbol);
            for (m.arms) |arm| {
                if (arm.guard) |g| try collectExpr(allocator, report, g, enclosing_symbol);
                try collectExpr(allocator, report, arm.body, enclosing_symbol);
            }
        },
        .TryStmt => |t| {
            try collectBlock(allocator, report, t.try_block, enclosing_symbol);
            for (t.catch_clauses) |cc| try collectBlock(allocator, report, cc.body, enclosing_symbol);
            if (t.finally_block) |fb| try collectBlock(allocator, report, fb, enclosing_symbol);
        },
        else => {},
    }
}

fn collectExpr(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    expr: *const ast.Expr,
    enclosing_symbol: []const u8,
) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .InlineAsm => |asm_node| {
            try report.entries.append(allocator, .{
                .kind = .inline_asm,
                .symbol = enclosing_symbol,
                .detail = "inline assembly",
                .loc = asm_node.node.loc,
            });
        },
        .BlockExpr => |block| {
            if (block.is_unsafe) {
                try report.entries.append(allocator, .{
                    .kind = .unsafe_block,
                    .symbol = enclosing_symbol,
                    .detail = "unsafe block expression",
                    .loc = block.node.loc,
                });
            }
            for (block.statements) |stmt| {
                try collectStmt(allocator, report, stmt, enclosing_symbol);
            }
        },
        .BinaryExpr => |b| {
            try collectExpr(allocator, report, b.left, enclosing_symbol);
            try collectExpr(allocator, report, b.right, enclosing_symbol);
        },
        .UnaryExpr => |u| try collectExpr(allocator, report, u.operand, enclosing_symbol),
        .AssignmentExpr => |a| {
            try collectExpr(allocator, report, a.target, enclosing_symbol);
            try collectExpr(allocator, report, a.value, enclosing_symbol);
        },
        .CallExpr => |c| {
            try collectExpr(allocator, report, c.callee, enclosing_symbol);
            for (c.args) |arg| try collectExpr(allocator, report, arg, enclosing_symbol);
            for (c.named_args) |na| try collectExpr(allocator, report, na.value, enclosing_symbol);
        },
        .StaticCallExpr => |sc| {
            for (sc.args) |arg| try collectExpr(allocator, report, arg, enclosing_symbol);
            for (sc.named_args) |na| try collectExpr(allocator, report, na.value, enclosing_symbol);
        },
        .IndexExpr => |idx| {
            try collectExpr(allocator, report, idx.array, enclosing_symbol);
            try collectExpr(allocator, report, idx.index, enclosing_symbol);
        },
        .MemberExpr => |m| try collectExpr(allocator, report, m.object, enclosing_symbol),
        .SliceExpr => |s| {
            try collectExpr(allocator, report, s.array, enclosing_symbol);
            if (s.start) |st| try collectExpr(allocator, report, st, enclosing_symbol);
            if (s.end) |en| try collectExpr(allocator, report, en, enclosing_symbol);
        },
        .TernaryExpr => |t| {
            try collectExpr(allocator, report, t.condition, enclosing_symbol);
            try collectExpr(allocator, report, t.true_val, enclosing_symbol);
            try collectExpr(allocator, report, t.false_val, enclosing_symbol);
        },
        .PipeExpr => |p| {
            try collectExpr(allocator, report, p.left, enclosing_symbol);
            try collectExpr(allocator, report, p.right, enclosing_symbol);
        },
        .NullCoalesceExpr => |nc| {
            try collectExpr(allocator, report, nc.left, enclosing_symbol);
            try collectExpr(allocator, report, nc.right, enclosing_symbol);
        },
        .SafeNavExpr => |sn| try collectExpr(allocator, report, sn.object, enclosing_symbol),
        .ElvisExpr => |e| {
            try collectExpr(allocator, report, e.left, enclosing_symbol);
            try collectExpr(allocator, report, e.right, enclosing_symbol);
        },
        .SafeIndexExpr => |si| {
            try collectExpr(allocator, report, si.object, enclosing_symbol);
            try collectExpr(allocator, report, si.index, enclosing_symbol);
        },
        .IfExpr => |ie| {
            try collectExpr(allocator, report, ie.condition, enclosing_symbol);
            try collectExpr(allocator, report, ie.then_branch, enclosing_symbol);
            try collectExpr(allocator, report, ie.else_branch, enclosing_symbol);
        },
        .IsExpr => |is_e| try collectExpr(allocator, report, is_e.value, enclosing_symbol),
        .TypeCastExpr => |tc| try collectExpr(allocator, report, tc.value, enclosing_symbol),
        .RangeExpr => |r| {
            try collectExpr(allocator, report, r.start, enclosing_symbol);
            try collectExpr(allocator, report, r.end, enclosing_symbol);
        },
        .ArrayLiteral => |arr| {
            for (arr.elements) |el| try collectExpr(allocator, report, el, enclosing_symbol);
        },
        .TupleExpr => |tup| {
            for (tup.elements) |el| try collectExpr(allocator, report, el, enclosing_symbol);
        },
        .StructLiteral => |sl| {
            for (sl.fields) |field| try collectExpr(allocator, report, field.value, enclosing_symbol);
        },
        .MatchExpr => |m| {
            try collectExpr(allocator, report, m.value, enclosing_symbol);
            for (m.arms) |arm| {
                if (arm.guard) |g| try collectExpr(allocator, report, g, enclosing_symbol);
                try collectExpr(allocator, report, arm.body, enclosing_symbol);
            }
        },
        .ClosureExpr => |cl| switch (cl.body) {
            .Expression => |e| try collectExpr(allocator, report, e, enclosing_symbol),
            .Block => |b| try collectBlock(allocator, report, b, enclosing_symbol),
        },
        .TryExpr => |te| {
            try collectExpr(allocator, report, te.operand, enclosing_symbol);
            if (te.else_branch) |eb| try collectExpr(allocator, report, eb, enclosing_symbol);
        },
        .AwaitExpr => |ae| try collectExpr(allocator, report, ae.expression, enclosing_symbol),
        .SpawnExpr => |se| try collectExpr(allocator, report, se.expression, enclosing_symbol),
        .ComptimeExpr => |ce| try collectExpr(allocator, report, ce.expression, enclosing_symbol),
        .ReturnExpr => |re| {
            if (re.value) |v| try collectExpr(allocator, report, v, enclosing_symbol);
        },
        else => {},
    }
}
