const std = @import("std");
const ast = @import("ast");
const contract_verifier = @import("contract_verifier.zig");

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
    tier: []const u8 = "tier1-dynamic-contracts",
    discharged_obligations: usize = 0,
    partial_filter: ?[]const u8 = null,
    entries: std.ArrayList(AxiomEntry),
    owned_symbols: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *AxiomReport, allocator: std.mem.Allocator) void {
        for (self.owned_symbols.items) |sym| allocator.free(sym);
        self.owned_symbols.deinit(allocator);
        self.entries.deinit(allocator);
    }

    fn internQualifiedSymbol(self: *AxiomReport, allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) std.mem.Allocator.Error![]const u8 {
        const joined = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ prefix, name });
        errdefer allocator.free(joined);
        try self.owned_symbols.append(allocator, joined);
        return joined;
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
    fn appendEscaped(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) std.mem.Allocator.Error!void {
        for (text) |ch| {
            switch (ch) {
                '"' => try buf.appendSlice(allocator, "\\\""),
                '\\' => try buf.appendSlice(allocator, "\\\\"),
                '\n' => try buf.appendSlice(allocator, "\\n"),
                '\r' => try buf.appendSlice(allocator, "\\r"),
                else => try buf.append(allocator, ch),
            }
        }
    }

    fn formatSanitizedAlloc(allocator: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        try appendEscaped(allocator, &out, text);
        return out.toOwnedSlice(allocator);
    }

    pub fn formatAlloc(self: *const AxiomReport, allocator: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        const safe_source = try formatSanitizedAlloc(allocator, self.source_path);
        defer allocator.free(safe_source);

        const s = self.summary();
        const header = if (self.discharged_obligations > 0 or !std.mem.eql(u8, self.tier, "tier1-dynamic-contracts"))
            try std.fmt.allocPrint(
                allocator,
                "# Home Verification Axiom Ledger (Phase 2 - RFC 0002)\n" ++
                    "source: {s}\n" ++
                    "tier: {s}\n" ++
                    "discharged_obligations: {d}\n" ++
                    "total_axioms: {d}\n" ++
                    "summary: unsafe_fn={d} extern_fn={d} unsafe_block={d} inline_asm={d} unproved_requires={d} unproved_ensures={d}\n",
                .{
                    safe_source,
                    self.tier,
                    self.discharged_obligations,
                    s.total,
                    s.unsafe_fn,
                    s.extern_fn,
                    s.unsafe_block,
                    s.inline_asm,
                    s.unproved_requires,
                    s.unproved_ensures,
                },
            )
        else
            try std.fmt.allocPrint(
                allocator,
                "# Home Verification Axiom Ledger (Phase 1 - RFC 0002)\n" ++
                    "source: {s}\n" ++
                    "tier: {s}\n" ++
                    "total_axioms: {d}\n" ++
                    "summary: unsafe_fn={d} extern_fn={d} unsafe_block={d} inline_asm={d} unproved_requires={d} unproved_ensures={d}\n",
                .{
                    safe_source,
                    self.tier,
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

        if (self.partial_filter) |prefix| {
            const safe_prefix = try formatSanitizedAlloc(allocator, prefix);
            defer allocator.free(safe_prefix);
            const p = try std.fmt.allocPrint(
                allocator,
                "verdict: partial (non-verdict; --only={s} filter active)\n",
                .{safe_prefix},
            );
            defer allocator.free(p);
            try buf.appendSlice(allocator, p);
        }

        if (self.entries.items.len == 0) {
            try buf.appendSlice(allocator, "\n(no axioms recorded)\n");
            return buf.toOwnedSlice(allocator);
        }

        try buf.append(allocator, '\n');
        for (self.entries.items) |entry| {
            const safe_symbol = try formatSanitizedAlloc(allocator, entry.symbol);
            defer allocator.free(safe_symbol);
            const safe_detail = try formatSanitizedAlloc(allocator, entry.detail);
            defer allocator.free(safe_detail);

            const line = try std.fmt.allocPrint(
                allocator,
                "[{s}] {s}:{d}:{d} symbol={s} detail=\"{s}\"",
                .{
                    entry.kind.label(),
                    safe_source,
                    entry.loc.line,
                    entry.loc.column,
                    safe_symbol,
                    safe_detail,
                },
            );
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);

            if (entry.message) |msg| {
                try buf.appendSlice(allocator, " message=\"");
                try appendEscaped(allocator, &buf, msg);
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
/// and unproved contract clause into an `AxiomReport` (Tier 1 — all contracts unproved).
pub fn collectProgramAxioms(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
) !AxiomReport {
    return collectProgramAxiomsWithVerification(allocator, source_path, program, null);
}

/// Walk a parsed Home program and collect trust assumptions, optionally
/// accounting for static verification results (Tier 2 — RFC 0002 Phase 2).
/// Statically discharged `ensures` clauses are counted under `discharged_obligations`
/// instead of `unproved_ensures`, while `unsafe`/`extern`/inline-asm and all
/// open obligations or unverified entry preconditions remain loudly recorded.
pub fn collectProgramAxiomsWithVerification(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
    verification: ?*const contract_verifier.VerificationReport,
) !AxiomReport {
    var report = AxiomReport{
        .source_path = source_path,
        .tier = if (verification != null) "tier2-static-verification" else "tier1-dynamic-contracts",
        .discharged_obligations = if (verification) |v| v.summary().discharged else 0,
        .partial_filter = if (verification) |v| v.only_prefix else null,
        .entries = std.ArrayList(AxiomEntry).empty,
    };
    errdefer report.deinit(allocator);

    const checks: ?*const contract_verifier.VerifiedChecks = if (verification) |v| &v.checks else null;
    for (program.statements) |stmt| {
        try collectStmt(allocator, &report, stmt, "<top-level>", checks);
    }

    return report;
}

fn collectFnDecl(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    fn_decl: *const ast.FnDecl,
    qualified_owner: ?[]const u8,
    checks: ?*const contract_verifier.VerifiedChecks,
) std.mem.Allocator.Error!void {
    const symbol_name = if (qualified_owner) |owner|
        try report.internQualifiedSymbol(allocator, owner, fn_decl.name)
    else
        fn_decl.name;

    if (fn_decl.is_extern) {
        try report.entries.append(allocator, .{
            .kind = .extern_fn,
            .symbol = symbol_name,
            .detail = "extern function boundary (assumed contract)",
            .loc = fn_decl.node.loc,
        });
    }
    if (fn_decl.is_unsafe) {
        try report.entries.append(allocator, .{
            .kind = .unsafe_fn,
            .symbol = symbol_name,
            .detail = "unsafe function body",
            .loc = fn_decl.node.loc,
        });
    }
    // Check whether an internal function's preconditions were discharged at
    // every checked call site with zero open caller obligations.
    const internal_requires_discharged = blk: {
        const c = checks orelse break :blk false;
        if (qualified_owner != null) break :blk false;
        if (fn_decl.is_public or fn_decl.is_exported or fn_decl.is_extern or std.mem.eql(u8, fn_decl.name, "main")) {
            break :blk false;
        }
        if (report.partial_filter != null) break :blk false;
        // If the function's address was taken (indirect call / callback), not
        // all callers can be audited statically — retain the unproved_requires axiom.
        if (c.address_taken_functions.contains(fn_decl.name)) break :blk false;
        const discharged_calls = c.checked_call_requires_discharged.get(fn_decl.name) orelse 0;
        const open_calls = c.checked_call_requires_open.get(fn_decl.name) orelse 0;
        break :blk discharged_calls > 0 and open_calls == 0;
    };
    for (fn_decl.requires_clauses) |clause| {
        if (!internal_requires_discharged) {
            const loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();
            try report.entries.append(allocator, .{
                .kind = .unproved_requires,
                .symbol = symbol_name,
                .detail = if (checks != null)
                    "requires clause (caller/entry assumption; not discharged at all boundaries)"
                else
                    "requires clause (runtime-checked; not statically discharged)",
                .message = clause.message,
                .loc = loc,
            });
        }
        try collectExpr(allocator, report, clause.condition, symbol_name, checks);
    }
    for (fn_decl.ensures_clauses) |clause| {
        const ensures_proved = if (checks) |c| c.isEnsuresDischarged(clause.condition) else false;
        if (!ensures_proved) {
            const loc = if (clause.loc.line > 0) clause.loc else clause.condition.getLocation();
            try report.entries.append(allocator, .{
                .kind = .unproved_ensures,
                .symbol = symbol_name,
                .detail = if (checks != null)
                    "ensures clause (open obligation; not statically discharged)"
                else
                    "ensures clause (runtime-checked; not statically discharged)",
                .message = clause.message,
                .loc = loc,
            });
        }
        try collectExpr(allocator, report, clause.condition, symbol_name, checks);
    }
    try collectBlock(allocator, report, fn_decl.body, symbol_name, checks);
}

fn collectBlock(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    block: *const ast.BlockStmt,
    enclosing_symbol: []const u8,
    checks: ?*const contract_verifier.VerifiedChecks,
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
        try collectStmt(allocator, report, stmt, enclosing_symbol, checks);
    }
}

fn collectStmt(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    stmt: ast.Stmt,
    enclosing_symbol: []const u8,
    checks: ?*const contract_verifier.VerifiedChecks,
) std.mem.Allocator.Error!void {
    switch (stmt) {
        .FnDecl => |fn_decl| try collectFnDecl(allocator, report, fn_decl, null, checks),
        .StructDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method, decl.name, checks);
        },
        .EnumDecl => |decl| {
            for (decl.methods) |method| try collectFnDecl(allocator, report, method, decl.name, checks);
        },
        .ImplDecl => |decl| {
            const owner_name: []const u8 = switch (decl.for_type.*) {
                .Named => |n| n,
                .Generic => |g| g.base,
                else => "<impl>",
            };
            for (decl.methods) |method| try collectFnDecl(allocator, report, method, owner_name, checks);
        },
        .ExtendDecl => |decl| {
            const owner_name: []const u8 = switch (decl.target_type.*) {
                .Named => |n| n,
                .Generic => |g| g.base,
                else => "<extend>",
            };
            for (decl.methods) |method| try collectFnDecl(allocator, report, method, owner_name, checks);
        },
        .ItTestDecl => |decl| try collectBlock(allocator, report, decl.body, decl.description, checks),
        .BlockStmt => |block| try collectBlock(allocator, report, block, enclosing_symbol, checks),
        .LetDecl => |decl| {
            if (decl.value) |val| try collectExpr(allocator, report, val, enclosing_symbol, checks);
        },
        .TupleDestructureDecl => |decl| try collectExpr(allocator, report, decl.value, enclosing_symbol, checks),
        .ReturnStmt => |ret| {
            if (ret.value) |val| try collectExpr(allocator, report, val, enclosing_symbol, checks);
        },
        .ExprStmt => |expr| try collectExpr(allocator, report, expr, enclosing_symbol, checks),
        .AssertStmt => |a| {
            try collectExpr(allocator, report, a.condition, enclosing_symbol, checks);
            if (a.message) |m| try collectExpr(allocator, report, m, enclosing_symbol, checks);
        },
        .DeferStmt => |d| try collectExpr(allocator, report, d.body, enclosing_symbol, checks),
        .IfStmt => |if_stmt| {
            try collectExpr(allocator, report, if_stmt.condition, enclosing_symbol, checks);
            try collectBlock(allocator, report, if_stmt.then_block, enclosing_symbol, checks);
            if (if_stmt.else_block) |eb| try collectBlock(allocator, report, eb, enclosing_symbol, checks);
        },
        .IfLetStmt => |if_let| {
            try collectExpr(allocator, report, if_let.value, enclosing_symbol, checks);
            try collectBlock(allocator, report, if_let.then_block, enclosing_symbol, checks);
            if (if_let.else_block) |eb| try collectBlock(allocator, report, eb, enclosing_symbol, checks);
        },
        .WhileStmt => |w| {
            try collectExpr(allocator, report, w.condition, enclosing_symbol, checks);
            if (w.continue_expr) |ce| try collectExpr(allocator, report, ce, enclosing_symbol, checks);
            try collectBlock(allocator, report, w.body, enclosing_symbol, checks);
        },
        .DoWhileStmt => |dw| {
            try collectBlock(allocator, report, dw.body, enclosing_symbol, checks);
            try collectExpr(allocator, report, dw.condition, enclosing_symbol, checks);
        },
        .ForStmt => |f| {
            try collectExpr(allocator, report, f.iterable, enclosing_symbol, checks);
            try collectBlock(allocator, report, f.body, enclosing_symbol, checks);
        },
        .SwitchStmt => |sw| {
            try collectExpr(allocator, report, sw.value, enclosing_symbol, checks);
            for (sw.cases) |case| {
                for (case.patterns) |pat| try collectExpr(allocator, report, pat, enclosing_symbol, checks);
                for (case.body) |bs| try collectStmt(allocator, report, bs, enclosing_symbol, checks);
            }
        },
        .MatchStmt => |m| {
            try collectExpr(allocator, report, m.value, enclosing_symbol, checks);
            for (m.arms) |arm| {
                if (arm.guard) |g| try collectExpr(allocator, report, g, enclosing_symbol, checks);
                try collectExpr(allocator, report, arm.body, enclosing_symbol, checks);
            }
        },
        .TryStmt => |t| {
            try collectBlock(allocator, report, t.try_block, enclosing_symbol, checks);
            for (t.catch_clauses) |cc| try collectBlock(allocator, report, cc.body, enclosing_symbol, checks);
            if (t.finally_block) |fb| try collectBlock(allocator, report, fb, enclosing_symbol, checks);
        },
        .TraitDecl => |decl| {
            for (decl.methods) |method| {
                if (method.default_body) |body| {
                    const sym = if (method.name.len > 0) method.name else decl.name;
                    try collectBlock(allocator, report, body, sym, checks);
                }
            }
        },
        .UnionDecl => {},
        .ConstDecl => {},
        .ArrayComprehension => |ac| {
            try collectExpr(allocator, report, ac.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, ac.iterable, enclosing_symbol, checks);
            if (ac.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .DictComprehension => |dc| {
            try collectExpr(allocator, report, dc.key_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, dc.value_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, dc.iterable, enclosing_symbol, checks);
            if (dc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .SetComprehension => |sc| {
            try collectExpr(allocator, report, sc.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, sc.iterable, enclosing_symbol, checks);
            if (sc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .NestedComprehension => |nc| {
            try collectExpr(allocator, report, nc.element_expr, enclosing_symbol, checks);
            for (nc.clauses) |clause| try collectExpr(allocator, report, clause.iterable, enclosing_symbol, checks);
            if (nc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .GeneratorExpr => |ge| {
            try collectExpr(allocator, report, ge.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, ge.iterable, enclosing_symbol, checks);
            if (ge.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .CaseClause => |cc| {
            for (cc.patterns) |pat| try collectExpr(allocator, report, pat, enclosing_symbol, checks);
            for (cc.body) |bs| try collectStmt(allocator, report, bs, enclosing_symbol, checks);
        },
        .MatchArm => |arm| {
            if (arm.guard) |g| try collectExpr(allocator, report, g, enclosing_symbol, checks);
            try collectExpr(allocator, report, arm.body, enclosing_symbol, checks);
        },
        .CatchClause => |cc| try collectBlock(allocator, report, cc.body, enclosing_symbol, checks),
        // Leaf / non-executable statement variants & expression-only void tags:
        // enumerated explicitly so any future AST addition causes a compile error until audited.
        .ImportDecl,
        .TypeAliasDecl,
        .BreakStmt,
        .ContinueStmt,
        .Program,
        .IntegerLiteral,
        .FloatLiteral,
        .StringLiteral,
        .CharLiteral,
        .InterpolatedString,
        .BooleanLiteral,
        .NullLiteral,
        .ArrayLiteral,
        .ArrayRepeat,
        .MapLiteral,
        .Identifier,
        .BinaryExpr,
        .UnaryExpr,
        .AssignmentExpr,
        .CallExpr,
        .StaticCallExpr,
        .TryExpr,
        .TypeCastExpr,
        .IndexExpr,
        .MemberExpr,
        .RangeExpr,
        .SliceExpr,
        .TernaryExpr,
        .PipeExpr,
        .SpreadExpr,
        .NullCoalesceExpr,
        .SafeNavExpr,
        .ElvisExpr,
        .SafeIndexExpr,
        .IfExpr,
        .IsExpr,
        .ReturnExpr,
        .MatchExpr,
        .TupleExpr,
        .GenericTypeExpr,
        .AwaitExpr,
        .SpawnExpr,
        .ComptimeExpr,
        .ReflectExpr,
        .MacroExpr,
        .InlineAsm,
        .ClosureExpr,
        .BlockExpr,
        .StructLiteral,
        .TupleStructLiteral,
        .AnonymousStruct,
        .SplatExpr,
        .ArrayDestructuring,
        .ObjectDestructuring,
        .DispatchCall,
        => {},
    }
}

fn collectExpr(
    allocator: std.mem.Allocator,
    report: *AxiomReport,
    expr: *const ast.Expr,
    enclosing_symbol: []const u8,
    checks: ?*const contract_verifier.VerifiedChecks,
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
                try collectStmt(allocator, report, stmt, enclosing_symbol, checks);
            }
        },
        .BinaryExpr => |b| {
            try collectExpr(allocator, report, b.left, enclosing_symbol, checks);
            try collectExpr(allocator, report, b.right, enclosing_symbol, checks);
        },
        .UnaryExpr => |u| try collectExpr(allocator, report, u.operand, enclosing_symbol, checks),
        .AssignmentExpr => |a| {
            try collectExpr(allocator, report, a.target, enclosing_symbol, checks);
            try collectExpr(allocator, report, a.value, enclosing_symbol, checks);
        },
        .CallExpr => |c| {
            try collectExpr(allocator, report, c.callee, enclosing_symbol, checks);
            for (c.args) |arg| try collectExpr(allocator, report, arg, enclosing_symbol, checks);
            for (c.named_args) |na| try collectExpr(allocator, report, na.value, enclosing_symbol, checks);
        },
        .StaticCallExpr => |sc| {
            for (sc.args) |arg| try collectExpr(allocator, report, arg, enclosing_symbol, checks);
            for (sc.named_args) |na| try collectExpr(allocator, report, na.value, enclosing_symbol, checks);
        },
        .IndexExpr => |idx| {
            try collectExpr(allocator, report, idx.array, enclosing_symbol, checks);
            try collectExpr(allocator, report, idx.index, enclosing_symbol, checks);
        },
        .MemberExpr => |m| try collectExpr(allocator, report, m.object, enclosing_symbol, checks),
        .SliceExpr => |s| {
            try collectExpr(allocator, report, s.array, enclosing_symbol, checks);
            if (s.start) |st| try collectExpr(allocator, report, st, enclosing_symbol, checks);
            if (s.end) |en| try collectExpr(allocator, report, en, enclosing_symbol, checks);
        },
        .TernaryExpr => |t| {
            try collectExpr(allocator, report, t.condition, enclosing_symbol, checks);
            try collectExpr(allocator, report, t.true_val, enclosing_symbol, checks);
            try collectExpr(allocator, report, t.false_val, enclosing_symbol, checks);
        },
        .PipeExpr => |p| {
            try collectExpr(allocator, report, p.left, enclosing_symbol, checks);
            try collectExpr(allocator, report, p.right, enclosing_symbol, checks);
        },
        .NullCoalesceExpr => |nc| {
            try collectExpr(allocator, report, nc.left, enclosing_symbol, checks);
            try collectExpr(allocator, report, nc.right, enclosing_symbol, checks);
        },
        .SafeNavExpr => |sn| try collectExpr(allocator, report, sn.object, enclosing_symbol, checks),
        .ElvisExpr => |e| {
            try collectExpr(allocator, report, e.left, enclosing_symbol, checks);
            try collectExpr(allocator, report, e.right, enclosing_symbol, checks);
        },
        .SafeIndexExpr => |si| {
            try collectExpr(allocator, report, si.object, enclosing_symbol, checks);
            try collectExpr(allocator, report, si.index, enclosing_symbol, checks);
        },
        .IfExpr => |ie| {
            try collectExpr(allocator, report, ie.condition, enclosing_symbol, checks);
            try collectExpr(allocator, report, ie.then_branch, enclosing_symbol, checks);
            try collectExpr(allocator, report, ie.else_branch, enclosing_symbol, checks);
        },
        .IsExpr => |is_e| try collectExpr(allocator, report, is_e.value, enclosing_symbol, checks),
        .TypeCastExpr => |tc| try collectExpr(allocator, report, tc.value, enclosing_symbol, checks),
        .RangeExpr => |r| {
            try collectExpr(allocator, report, r.start, enclosing_symbol, checks);
            try collectExpr(allocator, report, r.end, enclosing_symbol, checks);
            if (r.step) |st| try collectExpr(allocator, report, st, enclosing_symbol, checks);
        },
        .ArrayLiteral => |arr| {
            for (arr.elements) |el| try collectExpr(allocator, report, el, enclosing_symbol, checks);
        },
        .TupleExpr => |tup| {
            for (tup.elements) |el| try collectExpr(allocator, report, el, enclosing_symbol, checks);
        },
        .StructLiteral => |sl| {
            for (sl.fields) |field| try collectExpr(allocator, report, field.value, enclosing_symbol, checks);
        },
        .MatchExpr => |m| {
            try collectExpr(allocator, report, m.value, enclosing_symbol, checks);
            for (m.arms) |arm| {
                if (arm.guard) |g| try collectExpr(allocator, report, g, enclosing_symbol, checks);
                try collectExpr(allocator, report, arm.body, enclosing_symbol, checks);
            }
        },
        .ClosureExpr => |cl| switch (cl.body) {
            .Expression => |e| try collectExpr(allocator, report, e, enclosing_symbol, checks),
            .Block => |b| try collectBlock(allocator, report, b, enclosing_symbol, checks),
        },
        .TryExpr => |te| {
            try collectExpr(allocator, report, te.operand, enclosing_symbol, checks);
            if (te.else_branch) |eb| try collectExpr(allocator, report, eb, enclosing_symbol, checks);
        },
        .AwaitExpr => |ae| try collectExpr(allocator, report, ae.expression, enclosing_symbol, checks),
        .SpawnExpr => |se| try collectExpr(allocator, report, se.expression, enclosing_symbol, checks),
        .ComptimeExpr => |ce| try collectExpr(allocator, report, ce.expression, enclosing_symbol, checks),
        .ReturnExpr => |re| {
            if (re.value) |v| try collectExpr(allocator, report, v, enclosing_symbol, checks);
        },
        .InterpolatedString => |is| {
            for (is.expressions) |*sub| try collectExpr(allocator, report, sub, enclosing_symbol, checks);
        },
        .MapLiteral => |ml| {
            for (ml.entries) |entry| {
                try collectExpr(allocator, report, entry.key, enclosing_symbol, checks);
                try collectExpr(allocator, report, entry.value, enclosing_symbol, checks);
            }
        },
        .ArrayRepeat => |ar| {
            try collectExpr(allocator, report, ar.value, enclosing_symbol, checks);
            if (ar.count_expr) |ce| try collectExpr(allocator, report, ce, enclosing_symbol, checks);
        },
        .TupleStructLiteral => |tsl| {
            for (tsl.values) |v| try collectExpr(allocator, report, v, enclosing_symbol, checks);
        },
        .AnonymousStruct => |as| {
            for (as.fields) |field| try collectExpr(allocator, report, field.value, enclosing_symbol, checks);
        },
        .ArrayComprehension => |ac| {
            try collectExpr(allocator, report, ac.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, ac.iterable, enclosing_symbol, checks);
            if (ac.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .DictComprehension => |dc| {
            try collectExpr(allocator, report, dc.key_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, dc.value_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, dc.iterable, enclosing_symbol, checks);
            if (dc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .SetComprehension => |sc| {
            try collectExpr(allocator, report, sc.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, sc.iterable, enclosing_symbol, checks);
            if (sc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .NestedComprehension => |nc| {
            try collectExpr(allocator, report, nc.element_expr, enclosing_symbol, checks);
            for (nc.clauses) |clause| try collectExpr(allocator, report, clause.iterable, enclosing_symbol, checks);
            if (nc.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .GeneratorExpr => |ge| {
            try collectExpr(allocator, report, ge.element_expr, enclosing_symbol, checks);
            try collectExpr(allocator, report, ge.iterable, enclosing_symbol, checks);
            if (ge.condition) |cond| try collectExpr(allocator, report, cond, enclosing_symbol, checks);
        },
        .SpreadExpr => |sp| try collectExpr(allocator, report, sp.operand, enclosing_symbol, checks),
        .SplatExpr => |sp| try collectExpr(allocator, report, sp.expr, enclosing_symbol, checks),
        .ReflectExpr => |re| {
            try collectExpr(allocator, report, re.target, enclosing_symbol, checks);
            if (re.second_arg) |a2| try collectExpr(allocator, report, a2, enclosing_symbol, checks);
            if (re.third_arg) |a3| try collectExpr(allocator, report, a3, enclosing_symbol, checks);
        },
        .MacroExpr => |me| {
            for (me.args) |arg| try collectExpr(allocator, report, arg, enclosing_symbol, checks);
        },
        .DispatchCall => |dc| {
            for (dc.arguments) |arg| try collectExpr(allocator, report, arg, enclosing_symbol, checks);
        },
        .ExtendDecl => |decl| {
            const owner_name: ?[]const u8 = switch (decl.target_type.*) {
                .Named => |n| n,
                .Generic => |g| g.base,
                else => null,
            };
            for (decl.methods) |method| try collectFnDecl(allocator, report, method, owner_name, checks);
        },
        // Leaf expressions and statement-only void tags:
        // enumerated explicitly so any future AST addition causes a compile error until audited.
        .IntegerLiteral,
        .FloatLiteral,
        .StringLiteral,
        .CharLiteral,
        .BooleanLiteral,
        .NullLiteral,
        .Identifier,
        .GenericTypeExpr,
        .ArrayDestructuring,
        .ObjectDestructuring,
        .ImportDecl,
        .LetDecl,
        .TupleDestructureDecl,
        .ConstDecl,
        .FnDecl,
        .ItTestDecl,
        .StructDecl,
        .EnumDecl,
        .TypeAliasDecl,
        .UnionDecl,
        .TraitDecl,
        .ImplDecl,
        .AssertStmt,
        .ReturnStmt,
        .IfStmt,
        .IfLetStmt,
        .WhileStmt,
        .DoWhileStmt,
        .ForStmt,
        .SwitchStmt,
        .CaseClause,
        .MatchStmt,
        .MatchArm,
        .TryStmt,
        .CatchClause,
        .DeferStmt,
        .BlockStmt,
        .ExprStmt,
        .BreakStmt,
        .ContinueStmt,
        .Program,
        => {},
    }
}
