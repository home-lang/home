const std = @import("std");
const ast = @import("ast");
const overflow_detection = @import("overflow_detection.zig");
const proof_cert = @import("proof_cert.zig");

/// Diagnostic codes for static verification obligations (RFC 0002 Phase 2 & 3).
/// Reserves the HM91xx range alongside `home.sound`'s HM90xx rules.
pub const ObligationKind = enum {
    ensures,
    callee_requires,
    bounds,
    div_non_zero,
    overflow,
    loop_invariant,
    loop_decreases,

    pub fn code(self: ObligationKind) []const u8 {
        return switch (self) {
            .ensures => "HM9101",
            .callee_requires => "HM9102",
            .bounds => "HM9103",
            .div_non_zero => "HM9104",
            .overflow => "HM9105",
            .loop_invariant => "HM9106",
            .loop_decreases => "HM9107",
        };
    }

    pub fn label(self: ObligationKind) []const u8 {
        return switch (self) {
            .ensures => "ensures",
            .callee_requires => "callee_requires",
            .bounds => "bounds",
            .div_non_zero => "div_non_zero",
            .overflow => "overflow",
            .loop_invariant => "loop_invariant",
            .loop_decreases => "loop_decreases",
        };
    }
};

pub const GoalStatus = enum {
    discharged,
    open,
};

pub const Obligation = struct {
    kind: ObligationKind,
    status: GoalStatus,
    function_name: []const u8,
    expr_text: []const u8,
    clause_message: ?[]const u8 = null,
    loc: ast.SourceLocation,
    facts_in_scope: []const []const u8 = &.{},
    /// For `ensures` obligations, points to the AST clause condition expression.
    clause_condition: ?*const ast.Expr = null,

    pub fn deinit(self: *Obligation, allocator: std.mem.Allocator) void {
        allocator.free(self.expr_text);
        for (self.facts_in_scope) |f| allocator.free(f);
        if (self.facts_in_scope.len > 0) allocator.free(self.facts_in_scope);
    }
};

/// Map of statically proved AST sites that downstream codegen / optimizers
/// may safely use to elide redundant runtime checks without weakening safety.
pub const VerifiedChecks = struct {
    div_non_zero_proved: std.AutoHashMap(*const ast.BinaryExpr, void),
    overflow_free_proved: std.AutoHashMap(*const ast.BinaryExpr, void),
    bounds_proved: std.AutoHashMap(*const ast.IndexExpr, void),
    discharged_ensures: std.AutoHashMap(*const ast.Expr, void),
    open_ensures: std.AutoHashMap(*const ast.Expr, void),
    checked_call_requires_open: std.StringHashMap(usize),
    checked_call_requires_discharged: std.StringHashMap(usize),

    pub fn init(allocator: std.mem.Allocator) VerifiedChecks {
        return .{
            .div_non_zero_proved = std.AutoHashMap(*const ast.BinaryExpr, void).init(allocator),
            .overflow_free_proved = std.AutoHashMap(*const ast.BinaryExpr, void).init(allocator),
            .bounds_proved = std.AutoHashMap(*const ast.IndexExpr, void).init(allocator),
            .discharged_ensures = std.AutoHashMap(*const ast.Expr, void).init(allocator),
            .open_ensures = std.AutoHashMap(*const ast.Expr, void).init(allocator),
            .checked_call_requires_open = std.StringHashMap(usize).init(allocator),
            .checked_call_requires_discharged = std.StringHashMap(usize).init(allocator),
        };
    }

    pub fn deinit(self: *VerifiedChecks) void {
        self.div_non_zero_proved.deinit();
        self.overflow_free_proved.deinit();
        self.bounds_proved.deinit();
        self.discharged_ensures.deinit();
        self.open_ensures.deinit();
        self.checked_call_requires_open.deinit();
        self.checked_call_requires_discharged.deinit();
    }

    pub fn isDivNonZeroProved(self: *const VerifiedChecks, expr: *const ast.BinaryExpr) bool {
        return self.div_non_zero_proved.contains(expr);
    }

    pub fn isOverflowFreeProved(self: *const VerifiedChecks, expr: *const ast.BinaryExpr) bool {
        return self.overflow_free_proved.contains(expr);
    }

    pub fn isBoundsProved(self: *const VerifiedChecks, expr: *const ast.IndexExpr) bool {
        return self.bounds_proved.contains(expr);
    }

    /// True iff the `ensures` clause was checked on at least one return path
    /// and had zero open obligations on every return path.
    pub fn isEnsuresDischarged(self: *const VerifiedChecks, cond: *const ast.Expr) bool {
        return self.discharged_ensures.contains(cond) and !self.open_ensures.contains(cond);
    }
};

pub const VerifyOptions = struct {
    /// When non-null, only verify functions whose name starts with `only_prefix`.
    /// Filtered runs are explicitly marked partial (non-verdict) per RFC 0002 §2.6.
    only_prefix: ?[]const u8 = null,
};

pub const VerifySummary = struct {
    functions_checked: usize = 0,
    functions_skipped: usize = 0,
    total_obligations: usize = 0,
    discharged: usize = 0,
    open: usize = 0,
    elided_div_checks: usize = 0,
    elided_overflow_checks: usize = 0,
    elided_bounds_checks: usize = 0,
};

pub const VerificationReport = struct {
    source_path: []const u8,
    only_prefix: ?[]const u8 = null,
    functions_checked: usize = 0,
    functions_skipped: usize = 0,
    obligations: std.ArrayList(Obligation),
    checks: VerifiedChecks,
    certificates: proof_cert.CertificateBundle,

    pub fn init(allocator: std.mem.Allocator, source_path: []const u8, only_prefix: ?[]const u8) VerificationReport {
        return .{
            .source_path = source_path,
            .only_prefix = only_prefix,
            .obligations = std.ArrayList(Obligation).empty,
            .checks = VerifiedChecks.init(allocator),
            .certificates = proof_cert.CertificateBundle.init(source_path),
        };
    }

    pub fn deinit(self: *VerificationReport, allocator: std.mem.Allocator) void {
        for (self.obligations.items) |*ob| ob.deinit(allocator);
        self.obligations.deinit(allocator);
        self.checks.deinit();
        self.certificates.deinit(allocator);
    }

    /// Independently recheck every emitted proof certificate using the minimal
    /// zero-dependency `proof_cert.verifyCertificate` kernel (RFC 0002 Phase 3).
    pub fn recheckCertificates(self: *const VerificationReport) proof_cert.RecheckResult {
        return self.certificates.verifyAll();
    }

    pub fn isPartial(self: *const VerificationReport) bool {
        return self.only_prefix != null;
    }

    pub fn summary(self: *const VerificationReport) VerifySummary {
        var s = VerifySummary{
            .functions_checked = self.functions_checked,
            .functions_skipped = self.functions_skipped,
            .total_obligations = self.obligations.items.len,
            .elided_div_checks = self.checks.div_non_zero_proved.count(),
            .elided_overflow_checks = self.checks.overflow_free_proved.count(),
            .elided_bounds_checks = self.checks.bounds_proved.count(),
        };
        for (self.obligations.items) |ob| {
            switch (ob.status) {
                .discharged => s.discharged += 1,
                .open => s.open += 1,
            }
        }
        return s;
    }

    pub fn allDischarged(self: *const VerificationReport) bool {
        for (self.obligations.items) |ob| {
            if (ob.status == .open) return false;
        }
        return true;
    }

    pub fn formatTextAlloc(self: *const VerificationReport, allocator: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        const s = self.summary();
        const verdict: []const u8 = if (self.isPartial())
            "PARTIAL (non-verdict; --only filter active)"
        else if (s.open == 0)
            "VERIFIED"
        else
            "OPEN_GOALS";

        const header = try std.fmt.allocPrint(
            allocator,
            "Home Static Verifier (Phase 2 - RFC 0002)\n" ++
                "source: {s}\n" ++
                "verdict: {s}\n" ++
                "functions: checked={d} skipped={d}\n" ++
                "obligations: total={d} discharged={d} open={d}\n" ++
                "check_elisions: div={d} overflow={d} bounds={d}\n",
            .{
                self.source_path,
                verdict,
                s.functions_checked,
                s.functions_skipped,
                s.total_obligations,
                s.discharged,
                s.open,
                s.elided_div_checks,
                s.elided_overflow_checks,
                s.elided_bounds_checks,
            },
        );
        defer allocator.free(header);
        try buf.appendSlice(allocator, header);

        if (self.only_prefix) |prefix| {
            const p = try std.fmt.allocPrint(allocator, "filter: --only={s}\n", .{prefix});
            defer allocator.free(p);
            try buf.appendSlice(allocator, p);
        }

        if (s.open > 0) {
            try buf.append(allocator, '\n');
            for (self.obligations.items) |ob| {
                if (ob.status != .open) continue;
                const line = try std.fmt.allocPrint(
                    allocator,
                    "error[{s}]: open {s} obligation in `{s}` ({s}:{d}:{d})\n  goal: {s}\n",
                    .{
                        ob.kind.code(),
                        ob.kind.label(),
                        ob.function_name,
                        self.source_path,
                        ob.loc.line,
                        ob.loc.column,
                        ob.expr_text,
                    },
                );
                defer allocator.free(line);
                try buf.appendSlice(allocator, line);

                if (ob.clause_message) |msg| {
                    const m = try std.fmt.allocPrint(allocator, "  message: \"{s}\"\n", .{msg});
                    defer allocator.free(m);
                    try buf.appendSlice(allocator, m);
                }

                if (ob.facts_in_scope.len > 0) {
                    try buf.appendSlice(allocator, "  facts in scope:\n");
                    for (ob.facts_in_scope) |fact| {
                        const fl = try std.fmt.allocPrint(allocator, "    - {s}\n", .{fact});
                        defer allocator.free(fl);
                        try buf.appendSlice(allocator, fl);
                    }
                } else {
                    try buf.appendSlice(allocator, "  facts in scope: (none)\n");
                }
            }
        }

        return buf.toOwnedSlice(allocator);
    }

    pub fn formatJsonAlloc(self: *const VerificationReport, allocator: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        const s = self.summary();
        const verdict: []const u8 = if (self.isPartial())
            "partial"
        else if (s.open == 0)
            "verified"
        else
            "open_goals";

        try buf.appendSlice(allocator, "{\n  \"source\": ");
        try appendJsonString(allocator, &buf, self.source_path);
        try buf.appendSlice(allocator, ",\n  \"verdict\": ");
        try appendJsonString(allocator, &buf, verdict);
        const partial_str = if (self.isPartial()) "true" else "false";
        const meta = try std.fmt.allocPrint(
            allocator,
            ",\n  \"is_partial\": {s},\n  \"summary\": {{\n" ++
                "    \"functions_checked\": {d},\n" ++
                "    \"functions_skipped\": {d},\n" ++
                "    \"total_obligations\": {d},\n" ++
                "    \"discharged\": {d},\n" ++
                "    \"open\": {d},\n" ++
                "    \"elided_div_checks\": {d},\n" ++
                "    \"elided_overflow_checks\": {d},\n" ++
                "    \"elided_bounds_checks\": {d}\n  }},\n  \"open_goals\": [",
            .{
                partial_str,
                s.functions_checked,
                s.functions_skipped,
                s.total_obligations,
                s.discharged,
                s.open,
                s.elided_div_checks,
                s.elided_overflow_checks,
                s.elided_bounds_checks,
            },
        );
        defer allocator.free(meta);
        try buf.appendSlice(allocator, meta);

        var first_goal = true;
        for (self.obligations.items) |ob| {
            if (ob.status != .open) continue;
            if (!first_goal) try buf.append(allocator, ',');
            first_goal = false;
            try buf.appendSlice(allocator, "\n    {\n      \"code\": ");
            try appendJsonString(allocator, &buf, ob.kind.code());
            try buf.appendSlice(allocator, ",\n      \"kind\": ");
            try appendJsonString(allocator, &buf, ob.kind.label());
            try buf.appendSlice(allocator, ",\n      \"function\": ");
            try appendJsonString(allocator, &buf, ob.function_name);
            const loc_json = try std.fmt.allocPrint(
                allocator,
                ",\n      \"line\": {d},\n      \"column\": {d},\n      \"goal\": ",
                .{ ob.loc.line, ob.loc.column },
            );
            defer allocator.free(loc_json);
            try buf.appendSlice(allocator, loc_json);
            try appendJsonString(allocator, &buf, ob.expr_text);
            try buf.appendSlice(allocator, ",\n      \"facts\": [");
            for (ob.facts_in_scope, 0..) |fact, fi| {
                if (fi > 0) try buf.appendSlice(allocator, ", ");
                try appendJsonString(allocator, &buf, fact);
            }
            try buf.appendSlice(allocator, "]\n    }");
        }
        if (!first_goal) try buf.appendSlice(allocator, "\n  ");
        try buf.appendSlice(allocator, "]\n}\n");
        return buf.toOwnedSlice(allocator);
    }
};

fn appendJsonString(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(allocator, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => try buf.append(allocator, ch),
        }
    }
    try buf.append(allocator, '"');
}

// ============================================================================
// Interval + Difference-Logic Abstract Domain
// ============================================================================

pub const Interval = struct {
    min: i128,
    max: i128,

    pub const min_bound: i128 = std.math.minInt(i64);
    pub const max_bound: i128 = std.math.maxInt(i64);

    pub fn unbounded() Interval {
        return .{ .min = min_bound, .max = max_bound };
    }

    pub fn fromConst(v: i128) Interval {
        return .{ .min = v, .max = v };
    }

    pub fn intersect(a: Interval, b: Interval) Interval {
        return .{ .min = @max(a.min, b.min), .max = @min(a.max, b.max) };
    }

    pub fn join(a: Interval, b: Interval) Interval {
        return .{ .min = @min(a.min, b.min), .max = @max(a.max, b.max) };
    }

    pub fn isEmpty(self: Interval) bool {
        return self.min > self.max;
    }

    pub fn containsZero(self: Interval) bool {
        return self.min <= 0 and self.max >= 0;
    }
};

pub fn intervalForTypeName(type_name: []const u8) ?Interval {
    const trimmed = std.mem.trim(u8, type_name, " \t");
    if (std.mem.eql(u8, trimmed, "u8")) return .{ .min = 0, .max = 255 };
    if (std.mem.eql(u8, trimmed, "u16")) return .{ .min = 0, .max = 65535 };
    if (std.mem.eql(u8, trimmed, "u32")) return .{ .min = 0, .max = 4294967295 };
    if (std.mem.eql(u8, trimmed, "u64") or std.mem.eql(u8, trimmed, "usize"))
        return .{ .min = 0, .max = std.math.maxInt(u64) };
    if (std.mem.eql(u8, trimmed, "i8")) return .{ .min = -128, .max = 127 };
    if (std.mem.eql(u8, trimmed, "i16")) return .{ .min = -32768, .max = 32767 };
    if (std.mem.eql(u8, trimmed, "i32")) return .{ .min = std.math.minInt(i32), .max = std.math.maxInt(i32) };
    if (std.mem.eql(u8, trimmed, "i64") or std.mem.eql(u8, trimmed, "isize") or std.mem.eql(u8, trimmed, "int"))
        return .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
    return null;
}

/// Relational constraint `lhs - rhs <= k` over integer-valued symbolic terms.
const DiffBound = struct {
    lhs: []const u8,
    rhs: []const u8,
    k: i128,
};

/// Symbolic disequality `lhs != rhs`.
const NeqPair = struct {
    lhs: []const u8,
    rhs: []const u8,
};

/// Normalized affine expression `term + offset` (or constant `offset` when `term == null`).
const AffineTerm = struct {
    term: ?[]const u8 = null,
    offset: i128 = 0,
};

fn safeAdd(a: i128, b: i128) ?i128 {
    return std.math.add(i128, a, b) catch null;
}

fn safeSub(a: i128, b: i128) ?i128 {
    return std.math.sub(i128, a, b) catch null;
}

fn safeMul(a: i128, b: i128) ?i128 {
    return std.math.mul(i128, a, b) catch null;
}

/// Flow-sensitive abstract state holding intervals, difference bounds,
/// disequalities, non-zero terms, and non-null terms.
pub const FactState = struct {
    allocator: std.mem.Allocator,
    /// Arena used only for short-lived owned term keys (e.g. `"arr.len"`).
    /// All FactStates within one function share the same key interner.
    key_interner: *KeyInterner,
    intervals: std.StringHashMap(Interval),
    diffs: std.ArrayList(DiffBound),
    neqs: std.ArrayList(NeqPair),
    non_zero: std.StringHashMap(void),
    non_null: std.StringHashMap(void),
    unreachable_path: bool = false,

    pub fn init(allocator: std.mem.Allocator, key_interner: *KeyInterner) FactState {
        return .{
            .allocator = allocator,
            .key_interner = key_interner,
            .intervals = std.StringHashMap(Interval).init(allocator),
            .diffs = std.ArrayList(DiffBound).empty,
            .neqs = std.ArrayList(NeqPair).empty,
            .non_zero = std.StringHashMap(void).init(allocator),
            .non_null = std.StringHashMap(void).init(allocator),
            .unreachable_path = false,
        };
    }

    pub fn deinit(self: *FactState) void {
        self.intervals.deinit();
        self.diffs.deinit(self.allocator);
        self.neqs.deinit(self.allocator);
        self.non_zero.deinit();
        self.non_null.deinit();
    }

    pub fn clone(self: *const FactState) std.mem.Allocator.Error!FactState {
        var copy = FactState.init(self.allocator, self.key_interner);
        errdefer copy.deinit();
        copy.unreachable_path = self.unreachable_path;

        var iv_it = self.intervals.iterator();
        while (iv_it.next()) |e| try copy.intervals.put(e.key_ptr.*, e.value_ptr.*);
        try copy.diffs.appendSlice(self.allocator, self.diffs.items);
        try copy.neqs.appendSlice(self.allocator, self.neqs.items);
        var nz_it = self.non_zero.iterator();
        while (nz_it.next()) |e| try copy.non_zero.put(e.key_ptr.*, {});
        var nn_it = self.non_null.iterator();
        while (nn_it.next()) |e| try copy.non_null.put(e.key_ptr.*, {});
        return copy;
    }

    /// Sound join (intersection of facts) after converging control-flow branches.
    pub fn joinWith(self: *FactState, other: *const FactState) std.mem.Allocator.Error!void {
        if (other.unreachable_path) return;
        if (self.unreachable_path) {
            self.deinit();
            self.* = try other.clone();
            return;
        }

        // Join intervals: keep keys present in both with widened [min, max].
        var new_intervals = std.StringHashMap(Interval).init(self.allocator);
        errdefer new_intervals.deinit();
        var it = self.intervals.iterator();
        while (it.next()) |e| {
            if (other.intervals.get(e.key_ptr.*)) |other_iv| {
                try new_intervals.put(e.key_ptr.*, e.value_ptr.join(other_iv));
            }
        }
        self.intervals.deinit();
        self.intervals = new_intervals;

        // Join diffs: keep constraints implied by BOTH branches (with max k).
        var new_diffs = std.ArrayList(DiffBound).empty;
        errdefer new_diffs.deinit(self.allocator);
        for (self.diffs.items) |d| {
            if (other.bestDiffBound(d.lhs, d.rhs)) |other_k| {
                try new_diffs.append(self.allocator, .{
                    .lhs = d.lhs,
                    .rhs = d.rhs,
                    .k = @max(d.k, other_k),
                });
            }
        }
        self.diffs.deinit(self.allocator);
        self.diffs = new_diffs;

        // Join neqs: keep pairs known != in both branches.
        var new_neqs = std.ArrayList(NeqPair).empty;
        errdefer new_neqs.deinit(self.allocator);
        for (self.neqs.items) |p| {
            if (other.knowsNeq(p.lhs, p.rhs)) {
                try new_neqs.append(self.allocator, p);
            }
        }
        self.neqs.deinit(self.allocator);
        self.neqs = new_neqs;

        // Join non_zero & non_null: intersection.
        var new_nz = std.StringHashMap(void).init(self.allocator);
        errdefer new_nz.deinit();
        var nz_it = self.non_zero.iterator();
        while (nz_it.next()) |e| {
            if (other.knowsNonZeroKey(e.key_ptr.*)) {
                try new_nz.put(e.key_ptr.*, {});
            }
        }
        self.non_zero.deinit();
        self.non_zero = new_nz;

        var new_nn = std.StringHashMap(void).init(self.allocator);
        errdefer new_nn.deinit();
        var nn_it = self.non_null.iterator();
        while (nn_it.next()) |e| {
            if (other.non_null.contains(e.key_ptr.*)) {
                try new_nn.put(e.key_ptr.*, {});
            }
        }
        self.non_null.deinit();
        self.non_null = new_nn;
    }

    /// Soundly remove every fact referencing `var_name` (on reassignment or loop modification).
    pub fn havoc(self: *FactState, var_name: []const u8) void {
        _ = self.intervals.remove(var_name);
        _ = self.non_zero.remove(var_name);
        _ = self.non_null.remove(var_name);

        // Also forget any derived property like `<var_name>.len` if the array itself was reassigned.
        var iv_to_remove = std.ArrayList([]const u8).empty;
        defer iv_to_remove.deinit(self.allocator);
        var it = self.intervals.iterator();
        while (it.next()) |e| {
            if (isOwnedByVar(e.key_ptr.*, var_name)) {
                iv_to_remove.append(self.allocator, e.key_ptr.*) catch {};
            }
        }
        for (iv_to_remove.items) |k| _ = self.intervals.remove(k);

        var i: usize = 0;
        while (i < self.diffs.items.len) {
            const d = self.diffs.items[i];
            if (isOwnedByVar(d.lhs, var_name) or isOwnedByVar(d.rhs, var_name)) {
                _ = self.diffs.swapRemove(i);
            } else {
                i += 1;
            }
        }

        i = 0;
        while (i < self.neqs.items.len) {
            const p = self.neqs.items[i];
            if (isOwnedByVar(p.lhs, var_name) or isOwnedByVar(p.rhs, var_name)) {
                _ = self.neqs.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    fn isOwnedByVar(key: []const u8, var_name: []const u8) bool {
        if (std.mem.eql(u8, key, var_name)) return true;
        if (key.len > var_name.len + 1 and std.mem.startsWith(u8, key, var_name) and key[var_name.len] == '.') {
            return true;
        }
        return false;
    }

    pub fn tightenInterval(self: *FactState, raw_key: []const u8, iv: Interval) std.mem.Allocator.Error!void {
        const key = try self.key_interner.intern(raw_key);
        const merged = if (self.intervals.get(key)) |existing|
            existing.intersect(iv)
        else
            iv;
        if (merged.isEmpty()) {
            self.unreachable_path = true;
            return;
        }
        try self.intervals.put(key, merged);
        if (!merged.containsZero()) {
            try self.non_zero.put(key, {});
        }
        try self.propagateIntervalThroughDiffs(key);
    }

    pub fn addDiff(self: *FactState, raw_lhs: []const u8, raw_rhs: []const u8, k: i128) std.mem.Allocator.Error!void {
        const lhs = try self.key_interner.intern(raw_lhs);
        const rhs = try self.key_interner.intern(raw_rhs);
        if (std.mem.eql(u8, lhs, rhs)) {
            if (k < 0) self.unreachable_path = true;
            return;
        }
        for (self.diffs.items) |*existing| {
            if (std.mem.eql(u8, existing.lhs, lhs) and std.mem.eql(u8, existing.rhs, rhs)) {
                if (k < existing.k) existing.k = k;
                try self.tightenPairFromDiff(lhs, rhs, existing.k);
                return;
            }
        }
        try self.diffs.append(self.allocator, .{ .lhs = lhs, .rhs = rhs, .k = k });
        try self.tightenPairFromDiff(lhs, rhs, k);
    }

    fn tightenPairFromDiff(self: *FactState, lhs: []const u8, rhs: []const u8, k: i128) std.mem.Allocator.Error!void {
        // lhs - rhs <= k  =>  lhs.max <= rhs.max + k  and  rhs.min >= lhs.min - k
        if (self.intervals.get(rhs)) |rhs_iv| {
            if (safeAdd(rhs_iv.max, k)) |upper| {
                const cur = self.intervals.get(lhs) orelse Interval.unbounded();
                if (upper < cur.max) {
                    const updated = cur.intersect(.{ .min = cur.min, .max = upper });
                    if (updated.isEmpty()) {
                        self.unreachable_path = true;
                        return;
                    }
                    try self.intervals.put(lhs, updated);
                    if (!updated.containsZero()) try self.non_zero.put(lhs, {});
                }
            }
        }
        if (self.intervals.get(lhs)) |lhs_iv| {
            if (safeSub(lhs_iv.min, k)) |lower| {
                const cur = self.intervals.get(rhs) orelse Interval.unbounded();
                if (lower > cur.min) {
                    const updated = cur.intersect(.{ .min = lower, .max = cur.max });
                    if (updated.isEmpty()) {
                        self.unreachable_path = true;
                        return;
                    }
                    try self.intervals.put(rhs, updated);
                    if (!updated.containsZero()) try self.non_zero.put(rhs, {});
                }
            }
        }
    }

    fn propagateIntervalThroughDiffs(self: *FactState, changed_key: []const u8) std.mem.Allocator.Error!void {
        // One bounded relaxation pass from `changed_key` across direct diff edges.
        for (self.diffs.items) |d| {
            if (std.mem.eql(u8, d.lhs, changed_key) or std.mem.eql(u8, d.rhs, changed_key)) {
                try self.tightenPairFromDiff(d.lhs, d.rhs, d.k);
                if (self.unreachable_path) return;
            }
        }
    }

    pub fn addNeq(self: *FactState, raw_lhs: []const u8, raw_rhs: []const u8) std.mem.Allocator.Error!void {
        const lhs = try self.key_interner.intern(raw_lhs);
        const rhs = try self.key_interner.intern(raw_rhs);
        if (std.mem.eql(u8, lhs, rhs)) {
            self.unreachable_path = true;
            return;
        }
        for (self.neqs.items) |p| {
            if ((std.mem.eql(u8, p.lhs, lhs) and std.mem.eql(u8, p.rhs, rhs)) or
                (std.mem.eql(u8, p.lhs, rhs) and std.mem.eql(u8, p.rhs, lhs)))
            {
                return;
            }
        }
        try self.neqs.append(self.allocator, .{ .lhs = lhs, .rhs = rhs });
    }

    pub fn addNonZero(self: *FactState, raw_key: []const u8) std.mem.Allocator.Error!void {
        const key = try self.key_interner.intern(raw_key);
        if (self.intervals.get(key)) |iv| {
            if (iv.min == 0 and iv.max == 0) {
                self.unreachable_path = true;
                return;
            }
            if (iv.min == 0) {
                try self.tightenInterval(key, .{ .min = 1, .max = iv.max });
            } else if (iv.max == 0) {
                try self.tightenInterval(key, .{ .min = iv.min, .max = -1 });
            }
        }
        try self.non_zero.put(key, {});
    }

    pub fn addNonNull(self: *FactState, raw_key: []const u8) std.mem.Allocator.Error!void {
        const key = try self.key_interner.intern(raw_key);
        try self.non_null.put(key, {});
    }

    /// Computes the tightest known upper bound `U` such that `lhs - rhs <= U`
    /// using bounded Bellman-Ford shortest paths over the difference graph,
    /// plus direct interval bounds (`lhs.max - rhs.min`).
    pub fn bestDiffBound(self: *const FactState, lhs: []const u8, rhs: []const u8) ?i128 {
        if (std.mem.eql(u8, lhs, rhs)) return 0;

        var best: ?i128 = null;

        // Direct interval bound: lhs - rhs <= lhs.max - rhs.min.
        if (self.intervals.get(lhs)) |l_iv| {
            if (self.intervals.get(rhs)) |r_iv| {
                if (safeSub(l_iv.max, r_iv.min)) |bound| {
                    best = bound;
                }
            }
        }

        // Difference-graph shortest path from `lhs` to `rhs`:
        // edge (u -> v, weight w) means u - v <= w, so path lhs -> ... -> rhs
        // with total weight W proves lhs - rhs <= W.
        if (self.diffs.items.len > 0) {
            var dist = std.StringHashMap(i128).init(self.allocator);
            defer dist.deinit();
            dist.put(lhs, 0) catch return best;

            const max_iters = @min(self.diffs.items.len, 16);
            var iter: usize = 0;
            while (iter < max_iters) : (iter += 1) {
                var changed = false;
                for (self.diffs.items) |edge| {
                    if (dist.get(edge.lhs)) |d_u| {
                        const cand = safeAdd(d_u, edge.k) orelse continue;
                        if (dist.get(edge.rhs)) |d_v| {
                            if (cand < d_v) {
                                dist.put(edge.rhs, cand) catch break;
                                changed = true;
                            }
                        } else {
                            dist.put(edge.rhs, cand) catch break;
                            changed = true;
                        }
                    }
                }
                if (!changed) break;
            }

            if (dist.get(rhs)) |graph_bound| {
                best = if (best) |b| @min(b, graph_bound) else graph_bound;
            }
        }

        return best;
    }

    /// Soundly update all facts for a self-affine assignment `x = x + delta`.
    /// Existing intervals shift by `+delta`; diff edges `x - y <= k` shift to
    /// `x - y <= k + delta`, and `y - x <= k` shift to `y - x <= k - delta`.
    pub fn shiftVar(self: *FactState, var_name: []const u8, delta: i128) std.mem.Allocator.Error!void {
        if (delta == 0) return;

        // Shift interval if present; drop if arithmetic would overflow i128.
        if (self.intervals.get(var_name)) |iv| {
            const new_lo = safeAdd(iv.min, delta);
            const new_hi = safeAdd(iv.max, delta);
            if (new_lo != null and new_hi != null) {
                const shifted = Interval{ .min = new_lo.?, .max = new_hi.? };
                try self.intervals.put(var_name, shifted);
                _ = self.non_zero.remove(var_name);
                if (!shifted.containsZero()) {
                    try self.non_zero.put(var_name, {});
                }
            } else {
                _ = self.intervals.remove(var_name);
                _ = self.non_zero.remove(var_name);
            }
        } else {
            _ = self.non_zero.remove(var_name);
        }
        _ = self.non_null.remove(var_name);

        // Shift difference edges touching `var_name`.
        var i: usize = 0;
        while (i < self.diffs.items.len) {
            var d = &self.diffs.items[i];
            const is_lhs = std.mem.eql(u8, d.lhs, var_name);
            const is_rhs = std.mem.eql(u8, d.rhs, var_name);
            if (is_lhs and !is_rhs) {
                if (safeAdd(d.k, delta)) |nk| {
                    d.k = nk;
                    i += 1;
                } else {
                    _ = self.diffs.swapRemove(i);
                }
            } else if (is_rhs and !is_lhs) {
                if (safeSub(d.k, delta)) |nk| {
                    d.k = nk;
                    i += 1;
                } else {
                    _ = self.diffs.swapRemove(i);
                }
            } else {
                i += 1;
            }
        }

        // Conservatively drop symbolic disequalities involving `var_name`.
        i = 0;
        while (i < self.neqs.items.len) {
            const p = self.neqs.items[i];
            if (isOwnedByVar(p.lhs, var_name) or isOwnedByVar(p.rhs, var_name)) {
                _ = self.neqs.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// Reconstruct an explicit telescoping sequence of `diffs` indices from `lhs`
    /// to `rhs` whose weight sum is `<= target_k`. Used to emit checkable
    /// `proof_cert.Witness.diff_chain` certificates.
    pub fn findDiffChain(
        self: *const FactState,
        allocator: std.mem.Allocator,
        lhs: []const u8,
        rhs: []const u8,
        target_k: i128,
    ) std.mem.Allocator.Error!?[]usize {
        if (self.diffs.items.len == 0 or std.mem.eql(u8, lhs, rhs)) return null;

        var dist = std.StringHashMap(i128).init(allocator);
        defer dist.deinit();
        var pred_edge = std.StringHashMap(usize).init(allocator);
        defer pred_edge.deinit();

        try dist.put(lhs, 0);
        const max_iters = @min(self.diffs.items.len, 16);
        var iter: usize = 0;
        while (iter < max_iters) : (iter += 1) {
            var changed = false;
            for (self.diffs.items, 0..) |edge, ei| {
                if (dist.get(edge.lhs)) |d_u| {
                    const cand = safeAdd(d_u, edge.k) orelse continue;
                    const better = if (dist.get(edge.rhs)) |d_v| cand < d_v else true;
                    if (better) {
                        try dist.put(edge.rhs, cand);
                        try pred_edge.put(edge.rhs, ei);
                        changed = true;
                    }
                }
            }
            if (!changed) break;
        }

        const total = dist.get(rhs) orelse return null;
        if (total > target_k) return null;

        // Walk backward from `rhs` to `lhs`, bounded by `self.diffs.items.len` to guard against cycles.
        var rev = std.ArrayList(usize).empty;
        defer rev.deinit(allocator);

        var cur: []const u8 = rhs;
        var steps: usize = 0;
        while (!std.mem.eql(u8, cur, lhs)) {
            if (steps >= self.diffs.items.len) return null;
            const ei = pred_edge.get(cur) orelse return null;
            try rev.append(allocator, ei);
            cur = self.diffs.items[ei].lhs;
            steps += 1;
        }
        if (rev.items.len == 0) return null;

        // Reverse into forward order `lhs -> ... -> rhs`.
        const chain = try allocator.alloc(usize, rev.items.len);
        for (rev.items, 0..) |ei, idx| {
            chain[rev.items.len - 1 - idx] = ei;
        }
        return chain;
    }

    /// Export a certificate premise snapshot and emit a `proof_cert.Certificate`
    /// for a discharged `lhs - rhs <= k` claim.
    pub fn buildDiffCertificate(
        self: *const FactState,
        allocator: std.mem.Allocator,
        code: []const u8,
        fn_name: []const u8,
        goal_text: []const u8,
        loc: ast.SourceLocation,
        lhs: []const u8,
        rhs: []const u8,
        k: i128,
    ) std.mem.Allocator.Error!?proof_cert.Certificate {
        if (std.mem.eql(u8, lhs, rhs) and k >= 0) {
            return proof_cert.Certificate{
                .code = code,
                .function_name = try allocator.dupe(u8, fn_name),
                .goal_text = try allocator.dupe(u8, goal_text),
                .line = loc.line,
                .column = loc.column,
                .premises = &.{},
                .claim = .{ .diff_leq = .{
                    .lhs = try allocator.dupe(u8, lhs),
                    .rhs = try allocator.dupe(u8, rhs),
                    .k = k,
                } },
                .witness = .const_true,
            };
        }

        // Prefer a direct diff chain witness.
        if (try self.findDiffChain(allocator, lhs, rhs, k)) |raw_chain| {
            defer allocator.free(raw_chain);
            var premises = try allocator.alloc(proof_cert.Premise, raw_chain.len);
            var built: usize = 0;
            errdefer {
                for (premises[0..built]) |p| p.deinit(allocator);
                allocator.free(premises);
            }
            var witness_indices = try allocator.alloc(usize, raw_chain.len);
            errdefer allocator.free(witness_indices);
            for (raw_chain, 0..) |edge_idx, i| {
                const e = self.diffs.items[edge_idx];
                premises[i] = .{ .diff = .{
                    .lhs = try allocator.dupe(u8, e.lhs),
                    .rhs = try allocator.dupe(u8, e.rhs),
                    .k = e.k,
                } };
                built += 1;
                witness_indices[i] = i;
            }
            return proof_cert.Certificate{
                .code = code,
                .function_name = try allocator.dupe(u8, fn_name),
                .goal_text = try allocator.dupe(u8, goal_text),
                .line = loc.line,
                .column = loc.column,
                .premises = premises,
                .claim = .{ .diff_leq = .{
                    .lhs = try allocator.dupe(u8, lhs),
                    .rhs = try allocator.dupe(u8, rhs),
                    .k = k,
                } },
                .witness = .{ .diff_chain = witness_indices },
            };
        }

        // Fallback: interval difference witness (`lhs.max - rhs.min <= k`).
        if (self.intervals.get(lhs)) |l_iv| {
            if (self.intervals.get(rhs)) |r_iv| {
                if (safeSub(l_iv.max, r_iv.min)) |bound| {
                    if (bound <= k) {
                        var premises = try allocator.alloc(proof_cert.Premise, 2);
                        errdefer allocator.free(premises);
                        premises[0] = .{ .interval = .{ .term = try allocator.dupe(u8, lhs), .min = l_iv.min, .max = l_iv.max } };
                        errdefer premises[0].deinit(allocator);
                        premises[1] = .{ .interval = .{ .term = try allocator.dupe(u8, rhs), .min = r_iv.min, .max = r_iv.max } };
                        return proof_cert.Certificate{
                            .code = code,
                            .function_name = try allocator.dupe(u8, fn_name),
                            .goal_text = try allocator.dupe(u8, goal_text),
                            .line = loc.line,
                            .column = loc.column,
                            .premises = premises,
                            .claim = .{ .diff_leq = .{
                                .lhs = try allocator.dupe(u8, lhs),
                                .rhs = try allocator.dupe(u8, rhs),
                                .k = k,
                            } },
                            .witness = .{ .interval_diff = .{ .lhs_idx = 0, .rhs_idx = 1 } },
                        };
                    }
                }
            }
        }
        return null;
    }

    pub fn buildVarBoundCertificate(
        self: *const FactState,
        allocator: std.mem.Allocator,
        code: []const u8,
        fn_name: []const u8,
        goal_text: []const u8,
        loc: ast.SourceLocation,
        term: []const u8,
        is_ge: bool,
        c: i128,
    ) std.mem.Allocator.Error!?proof_cert.Certificate {
        const iv = self.intervals.get(term) orelse return null;
        if (is_ge and iv.min < c) return null;
        if (!is_ge and iv.max > c) return null;

        var premises = try allocator.alloc(proof_cert.Premise, 1);
        errdefer allocator.free(premises);
        premises[0] = .{ .interval = .{ .term = try allocator.dupe(u8, term), .min = iv.min, .max = iv.max } };
        errdefer premises[0].deinit(allocator);

        const claim: proof_cert.Claim = if (is_ge)
            .{ .var_ge = .{ .term = try allocator.dupe(u8, term), .c = c } }
        else
            .{ .var_le = .{ .term = try allocator.dupe(u8, term), .c = c } };

        return proof_cert.Certificate{
            .code = code,
            .function_name = try allocator.dupe(u8, fn_name),
            .goal_text = try allocator.dupe(u8, goal_text),
            .line = loc.line,
            .column = loc.column,
            .premises = premises,
            .claim = claim,
            .witness = .{ .interval_ref = 0 },
        };
    }

    pub fn buildNonZeroCertificate(
        self: *const FactState,
        allocator: std.mem.Allocator,
        code: []const u8,
        fn_name: []const u8,
        goal_text: []const u8,
        loc: ast.SourceLocation,
        expr: *const ast.Expr,
    ) std.mem.Allocator.Error!?proof_cert.Certificate {
        if (try self.toAffineTerm(expr)) |t| {
            if (t.term == null and t.offset != 0) {
                return proof_cert.Certificate{
                    .code = code,
                    .function_name = try allocator.dupe(u8, fn_name),
                    .goal_text = try allocator.dupe(u8, goal_text),
                    .line = loc.line,
                    .column = loc.column,
                    .premises = &.{},
                    .claim = .const_true,
                    .witness = .const_true,
                };
            }
            if (t.term != null and t.offset == 0) {
                const key = t.term.?;
                if (self.intervals.get(key)) |iv| {
                    if (!iv.containsZero()) {
                        var premises = try allocator.alloc(proof_cert.Premise, 1);
                        errdefer allocator.free(premises);
                        premises[0] = .{ .interval = .{ .term = try allocator.dupe(u8, key), .min = iv.min, .max = iv.max } };
                        errdefer premises[0].deinit(allocator);
                        return proof_cert.Certificate{
                            .code = code,
                            .function_name = try allocator.dupe(u8, fn_name),
                            .goal_text = try allocator.dupe(u8, goal_text),
                            .line = loc.line,
                            .column = loc.column,
                            .premises = premises,
                            .claim = .{ .non_zero = .{ .term = try allocator.dupe(u8, key) } },
                            .witness = .{ .interval_ref = 0 },
                        };
                    }
                }
                if (self.non_zero.contains(key)) {
                    var premises = try allocator.alloc(proof_cert.Premise, 1);
                    errdefer allocator.free(premises);
                    premises[0] = .{ .non_zero = .{ .term = try allocator.dupe(u8, key) } };
                    errdefer premises[0].deinit(allocator);
                    return proof_cert.Certificate{
                        .code = code,
                        .function_name = try allocator.dupe(u8, fn_name),
                        .goal_text = try allocator.dupe(u8, goal_text),
                        .line = loc.line,
                        .column = loc.column,
                        .premises = premises,
                        .claim = .{ .non_zero = .{ .term = try allocator.dupe(u8, key) } },
                        .witness = .{ .non_zero_ref = 0 },
                    };
                }
            }
        }
        return null;
    }

    pub fn proveDiffLeq(self: *const FactState, lhs: []const u8, rhs: []const u8, k: i128) bool {
        if (self.unreachable_path) return true;
        if (self.bestDiffBound(lhs, rhs)) |bound| {
            return bound <= k;
        }
        return false;
    }

    pub fn knowsNonZeroKey(self: *const FactState, key: []const u8) bool {
        if (self.unreachable_path) return true;
        if (self.non_zero.contains(key)) return true;
        if (self.intervals.get(key)) |iv| {
            if (!iv.containsZero()) return true;
        }
        return false;
    }

    pub fn knowsNeq(self: *const FactState, lhs: []const u8, rhs: []const u8) bool {
        if (self.unreachable_path) return true;
        if (self.proveDiffLeq(lhs, rhs, -1) or self.proveDiffLeq(rhs, lhs, -1)) return true;
        for (self.neqs.items) |p| {
            if ((std.mem.eql(u8, p.lhs, lhs) and std.mem.eql(u8, p.rhs, rhs)) or
                (std.mem.eql(u8, p.lhs, rhs) and std.mem.eql(u8, p.rhs, lhs)))
            {
                return true;
            }
        }
        return false;
    }

    /// Parse an AST expression into a normalized affine term `term + offset`.
    pub fn toAffineTerm(self: *const FactState, expr: *const ast.Expr) std.mem.Allocator.Error!?AffineTerm {
        switch (expr.*) {
            .IntegerLiteral => |lit| return AffineTerm{ .term = null, .offset = lit.value },
            .Identifier => |id| {
                const key = try self.key_interner.intern(id.name);
                return AffineTerm{ .term = key, .offset = 0 };
            },
            .MemberExpr => |mem| {
                if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len")) {
                    const key = try self.key_interner.internLen(mem.object.Identifier.name);
                    return AffineTerm{ .term = key, .offset = 0 };
                }
                return null;
            },
            .CallExpr => |call| {
                // Handle `arr.len()` method call syntax as `arr.len`.
                if (call.args.len == 0 and call.callee.* == .MemberExpr) {
                    const mem = call.callee.MemberExpr;
                    if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len")) {
                        const key = try self.key_interner.internLen(mem.object.Identifier.name);
                        return AffineTerm{ .term = key, .offset = 0 };
                    }
                }
                return null;
            },
            .UnaryExpr => |un| {
                if (un.op == .Neg) {
                    const inner = (try self.toAffineTerm(un.operand)) orelse return null;
                    if (inner.term == null) {
                        const neg = safeSub(0, inner.offset) orelse return null;
                        return AffineTerm{ .term = null, .offset = neg };
                    }
                }
                return null;
            },
            .BinaryExpr => |bin| {
                if (bin.op == .Add or bin.op == .CheckedAdd) {
                    const l = (try self.toAffineTerm(bin.left)) orelse return null;
                    const r = (try self.toAffineTerm(bin.right)) orelse return null;
                    if (l.term == null and r.term == null) {
                        const sum = safeAdd(l.offset, r.offset) orelse return null;
                        return AffineTerm{ .term = null, .offset = sum };
                    }
                    if (l.term != null and r.term == null) {
                        const sum = safeAdd(l.offset, r.offset) orelse return null;
                        return AffineTerm{ .term = l.term, .offset = sum };
                    }
                    if (l.term == null and r.term != null) {
                        const sum = safeAdd(l.offset, r.offset) orelse return null;
                        return AffineTerm{ .term = r.term, .offset = sum };
                    }
                } else if (bin.op == .Sub or bin.op == .CheckedSub) {
                    const l = (try self.toAffineTerm(bin.left)) orelse return null;
                    const r = (try self.toAffineTerm(bin.right)) orelse return null;
                    if (l.term == null and r.term == null) {
                        const diff = safeSub(l.offset, r.offset) orelse return null;
                        return AffineTerm{ .term = null, .offset = diff };
                    }
                    if (l.term != null and r.term == null) {
                        const diff = safeSub(l.offset, r.offset) orelse return null;
                        return AffineTerm{ .term = l.term, .offset = diff };
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// Evaluate the tightest provable interval for an expression.
    pub fn evalInterval(self: *const FactState, expr: *const ast.Expr) std.mem.Allocator.Error!?Interval {
        switch (expr.*) {
            .IntegerLiteral => |lit| return Interval.fromConst(lit.value),
            .Identifier => |id| return self.intervals.get(id.name),
            .MemberExpr => |mem| {
                if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len")) {
                    const key = try self.key_interner.internLen(mem.object.Identifier.name);
                    return self.intervals.get(key) orelse Interval{ .min = 0, .max = std.math.maxInt(u64) };
                }
                return null;
            },
            .CallExpr => |call| {
                if (call.args.len == 0 and call.callee.* == .MemberExpr) {
                    const mem = call.callee.MemberExpr;
                    if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len")) {
                        const key = try self.key_interner.internLen(mem.object.Identifier.name);
                        return self.intervals.get(key) orelse Interval{ .min = 0, .max = std.math.maxInt(u64) };
                    }
                }
                return null;
            },
            .UnaryExpr => |un| {
                if (un.op == .Neg) {
                    const inner = (try self.evalInterval(un.operand)) orelse return null;
                    const lo = safeSub(0, inner.max) orelse return null;
                    const hi = safeSub(0, inner.min) orelse return null;
                    return Interval{ .min = lo, .max = hi };
                }
                return null;
            },
            .BinaryExpr => |bin| {
                if (bin.op == .Sub or bin.op == .CheckedSub) {
                    var lo: i128 = 0;
                    var hi: i128 = 0;
                    var has_lo = false;
                    var has_hi = false;

                    if (try self.evalInterval(bin.left)) |l| {
                        if (try self.evalInterval(bin.right)) |r| {
                            if (safeSub(l.min, r.max)) |sub_lo| {
                                lo = sub_lo;
                                has_lo = true;
                            }
                            if (safeSub(l.max, r.min)) |sub_hi| {
                                hi = sub_hi;
                                has_hi = true;
                            }
                        }
                    }

                    // Tighten `a - b` using relational difference bounds even when
                    // unary intervals on `a` or `b` are unavailable (e.g. post-loop havoc):
                    //   a - b <= bestDiffBound(a, b)
                    //   a - b >= -bestDiffBound(b, a)
                    if (try self.toAffineTerm(bin.left)) |la| {
                        if (try self.toAffineTerm(bin.right)) |ra| {
                            if (la.term != null and ra.term != null) {
                                if (safeSub(la.offset, ra.offset)) |off| {
                                    if (self.bestDiffBound(la.term.?, ra.term.?)) |ub| {
                                        if (safeAdd(ub, off)) |rel_hi| {
                                            hi = if (has_hi) @min(hi, rel_hi) else rel_hi;
                                            has_hi = true;
                                        }
                                    }
                                    if (self.bestDiffBound(ra.term.?, la.term.?)) |lb_neg| {
                                        if (safeSub(0, lb_neg)) |neg| {
                                            if (safeAdd(neg, off)) |rel_lo| {
                                                lo = if (has_lo) @max(lo, rel_lo) else rel_lo;
                                                has_lo = true;
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if (has_lo and has_hi) return .{ .min = lo, .max = hi };
                    return null;
                }

                const l = (try self.evalInterval(bin.left)) orelse return null;
                const r = (try self.evalInterval(bin.right)) orelse return null;
                return switch (bin.op) {
                    .Add, .CheckedAdd => .{
                        .min = safeAdd(l.min, r.min) orelse return null,
                        .max = safeAdd(l.max, r.max) orelse return null,
                    },
                    .Mul, .CheckedMul => blk: {
                        const p1 = safeMul(l.min, r.min) orelse return null;
                        const p2 = safeMul(l.min, r.max) orelse return null;
                        const p3 = safeMul(l.max, r.min) orelse return null;
                        const p4 = safeMul(l.max, r.max) orelse return null;
                        break :blk .{
                            .min = @min(@min(p1, p2), @min(p3, p4)),
                            .max = @max(@max(p1, p2), @max(p3, p4)),
                        };
                    },
                    .Div, .IntDiv, .CheckedDiv => blk: {
                        // Sound interval for truncating integer division when divisor is strictly positive.
                        if (r.min < 1) return null;
                        if (l.min >= 0) {
                            break :blk .{
                                .min = @divTrunc(l.min, r.max),
                                .max = @divTrunc(l.max, r.min),
                            };
                        }
                        break :blk .{
                            .min = @min(@divTrunc(l.min, r.min), 0),
                            .max = @max(@divTrunc(l.max, r.min), 0),
                        };
                    },
                    .Mod => blk: {
                        // Sound interval for truncating integer remainder when divisor is strictly positive.
                        if (r.min < 1) return null;
                        const bound = safeSub(r.max, 1) orelse return null;
                        if (l.min >= 0) {
                            break :blk .{ .min = 0, .max = @min(l.max, bound) };
                        }
                        const neg_bound = safeSub(0, bound) orelse return null;
                        break :blk .{ .min = neg_bound, .max = bound };
                    },
                    else => null,
                };
            },
            else => return null,
        }
    }

    /// Assume that boolean expression `cond` holds (or `!cond` when `negated == true`).
    pub fn assumeCondition(self: *FactState, cond: *const ast.Expr, negated: bool) std.mem.Allocator.Error!void {
        if (self.unreachable_path) return;

        switch (cond.*) {
            .BooleanLiteral => |b| {
                const val = if (negated) !b.value else b.value;
                if (!val) self.unreachable_path = true;
            },
            .UnaryExpr => |un| {
                if (un.op == .Not) {
                    try self.assumeCondition(un.operand, !negated);
                }
            },
            .BinaryExpr => |bin| {
                switch (bin.op) {
                    .And => {
                        if (!negated) {
                            try self.assumeCondition(bin.left, false);
                            try self.assumeCondition(bin.right, false);
                        }
                    },
                    .Or => {
                        if (negated) {
                            // De Morgan: !(A || B) => !A && !B
                            try self.assumeCondition(bin.left, true);
                            try self.assumeCondition(bin.right, true);
                        }
                    },
                    .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq => {
                        const eff_op = if (negated) negateComparison(bin.op) else bin.op;
                        try self.assumeComparison(eff_op, bin.left, bin.right);
                    },
                    else => {},
                }
            },
            else => {},
        }
    }

    fn negateComparison(op: ast.BinaryOp) ast.BinaryOp {
        return switch (op) {
            .Equal => .NotEqual,
            .NotEqual => .Equal,
            .Less => .GreaterEq,
            .LessEq => .Greater,
            .Greater => .LessEq,
            .GreaterEq => .Less,
            else => op,
        };
    }

    fn assumeComparison(self: *FactState, op: ast.BinaryOp, left: *const ast.Expr, right: *const ast.Expr) std.mem.Allocator.Error!void {
        // Nullability check: `x != null` or `null != x`.
        if (op == .NotEqual) {
            if (left.* == .Identifier and right.* == .NullLiteral) {
                try self.addNonNull(left.Identifier.name);
                return;
            }
            if (right.* == .Identifier and left.* == .NullLiteral) {
                try self.addNonNull(right.Identifier.name);
                return;
            }
        }

        const l_opt = try self.toAffineTerm(left);
        const r_opt = try self.toAffineTerm(right);
        if (l_opt == null or r_opt == null) return;
        const l = l_opt.?;
        const r = r_opt.?;

        // Ensure `.len` terms always carry >= 0 lower bound.
        if (l.term) |lt| {
            if (std.mem.endsWith(u8, lt, ".len")) {
                try self.tightenInterval(lt, .{ .min = 0, .max = std.math.maxInt(u64) });
            }
        }
        if (r.term) |rt| {
            if (std.mem.endsWith(u8, rt, ".len")) {
                try self.tightenInterval(rt, .{ .min = 0, .max = std.math.maxInt(u64) });
            }
        }

        // Case 1: Both pure constants.
        if (l.term == null and r.term == null) {
            const holds = switch (op) {
                .Equal => l.offset == r.offset,
                .NotEqual => l.offset != r.offset,
                .Less => l.offset < r.offset,
                .LessEq => l.offset <= r.offset,
                .Greater => l.offset > r.offset,
                .GreaterEq => l.offset >= r.offset,
                else => true,
            };
            if (!holds) self.unreachable_path = true;
            return;
        }

        // Case 2: One variable term vs constant: `v + c1 <op> c2` => `v <op> (c2 - c1)`.
        if (l.term != null and r.term == null) {
            const v = l.term.?;
            const bound = safeSub(r.offset, l.offset) orelse return;
            try self.assumeVarVsConst(v, op, bound);
            return;
        }
        if (l.term == null and r.term != null) {
            const v = r.term.?;
            const bound = safeSub(l.offset, r.offset) orelse return;
            const flipped: ast.BinaryOp = switch (op) {
                .Less => .Greater,
                .LessEq => .GreaterEq,
                .Greater => .Less,
                .GreaterEq => .LessEq,
                else => op,
            };
            try self.assumeVarVsConst(v, flipped, bound);
            return;
        }

        // Case 3: Two variable terms: `u + c1 <op> v + c2` => `u - v <op> (c2 - c1)`.
        const u = l.term.?;
        const v = r.term.?;
        const delta = safeSub(r.offset, l.offset) orelse return;
        switch (op) {
            .LessEq => try self.addDiff(u, v, delta),
            .Less => {
                const k = safeSub(delta, 1) orelse return;
                try self.addDiff(u, v, k);
            },
            .GreaterEq => {
                const neg = safeSub(0, delta) orelse return;
                try self.addDiff(v, u, neg);
            },
            .Greater => {
                const neg = safeSub(-1, delta) orelse return;
                try self.addDiff(v, u, neg);
            },
            .Equal => {
                try self.addDiff(u, v, delta);
                const neg = safeSub(0, delta) orelse return;
                try self.addDiff(v, u, neg);
            },
            .NotEqual => {
                if (delta == 0) try self.addNeq(u, v);
            },
            else => {},
        }
    }

    fn assumeVarVsConst(self: *FactState, v: []const u8, op: ast.BinaryOp, c: i128) std.mem.Allocator.Error!void {
        switch (op) {
            .Equal => try self.tightenInterval(v, Interval.fromConst(c)),
            .LessEq => try self.tightenInterval(v, .{ .min = Interval.min_bound, .max = c }),
            .Less => {
                const hi = safeSub(c, 1) orelse return;
                try self.tightenInterval(v, .{ .min = Interval.min_bound, .max = hi });
            },
            .GreaterEq => try self.tightenInterval(v, .{ .min = c, .max = Interval.max_bound }),
            .Greater => {
                const lo = safeAdd(c, 1) orelse return;
                try self.tightenInterval(v, .{ .min = lo, .max = Interval.max_bound });
            },
            .NotEqual => {
                if (c == 0) try self.addNonZero(v);
            },
            else => {},
        }
    }

    /// Soundly check whether boolean expression `goal` is guaranteed to hold in `self`.
    pub fn proveCondition(self: *const FactState, goal: *const ast.Expr) std.mem.Allocator.Error!bool {
        if (self.unreachable_path) return true;

        switch (goal.*) {
            .BooleanLiteral => |b| return b.value,
            .UnaryExpr => |un| {
                if (un.op == .Not) {
                    return self.proveNegatedCondition(un.operand);
                }
                return false;
            },
            .BinaryExpr => |bin| {
                return switch (bin.op) {
                    .And => (try self.proveCondition(bin.left)) and (try self.proveCondition(bin.right)),
                    .Or => (try self.proveCondition(bin.left)) or (try self.proveCondition(bin.right)),
                    .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq => try self.proveComparison(bin.op, bin.left, bin.right),
                    else => false,
                };
            },
            else => return false,
        }
    }

    fn proveNegatedCondition(self: *const FactState, expr: *const ast.Expr) std.mem.Allocator.Error!bool {
        switch (expr.*) {
            .BooleanLiteral => |b| return !b.value,
            .UnaryExpr => |un| {
                if (un.op == .Not) return self.proveCondition(un.operand);
                return false;
            },
            .BinaryExpr => |bin| {
                return switch (bin.op) {
                    .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq => try self.proveComparison(negateComparison(bin.op), bin.left, bin.right),
                    .Or => (try self.proveNegatedCondition(bin.left)) and (try self.proveNegatedCondition(bin.right)),
                    .And => (try self.proveNegatedCondition(bin.left)) or (try self.proveNegatedCondition(bin.right)),
                    else => false,
                };
            },
            else => return false,
        }
    }

    fn proveComparison(self: *const FactState, op: ast.BinaryOp, left: *const ast.Expr, right: *const ast.Expr) std.mem.Allocator.Error!bool {
        if (op == .NotEqual) {
            if (left.* == .Identifier and right.* == .NullLiteral) {
                return self.non_null.contains(left.Identifier.name);
            }
            if (right.* == .Identifier and left.* == .NullLiteral) {
                return self.non_null.contains(right.Identifier.name);
            }
        }

        // First try affine + difference-logic proof (strongest: handles symbolic relations).
        if (try self.toAffineTerm(left)) |l| {
            if (try self.toAffineTerm(right)) |r| {
                if (self.proveAffineComparison(op, l, r)) return true;
            }
        }

        // Fallback: interval comparison for general arithmetic expressions (e.g. `a + b >= 0`).
        const l_iv = (try self.evalInterval(left)) orelse return false;
        const r_iv = (try self.evalInterval(right)) orelse return false;
        return switch (op) {
            .Less => l_iv.max < r_iv.min,
            .LessEq => l_iv.max <= r_iv.min,
            .Greater => l_iv.min > r_iv.max,
            .GreaterEq => l_iv.min >= r_iv.max,
            .Equal => l_iv.min == l_iv.max and r_iv.min == r_iv.max and l_iv.min == r_iv.min,
            .NotEqual => l_iv.max < r_iv.min or l_iv.min > r_iv.max,
            else => false,
        };
    }

    fn proveAffineComparison(self: *const FactState, op: ast.BinaryOp, l: AffineTerm, r: AffineTerm) bool {
        // Case 1: constant vs constant
        if (l.term == null and r.term == null) {
            return switch (op) {
                .Equal => l.offset == r.offset,
                .NotEqual => l.offset != r.offset,
                .Less => l.offset < r.offset,
                .LessEq => l.offset <= r.offset,
                .Greater => l.offset > r.offset,
                .GreaterEq => l.offset >= r.offset,
                else => false,
            };
        }

        // Case 2: variable vs constant
        if (l.term != null and r.term == null) {
            const v = l.term.?;
            const c = safeSub(r.offset, l.offset) orelse return false;
            return self.proveVarVsConst(v, op, c);
        }
        if (l.term == null and r.term != null) {
            const v = r.term.?;
            const c = safeSub(l.offset, r.offset) orelse return false;
            const flipped: ast.BinaryOp = switch (op) {
                .Less => .Greater,
                .LessEq => .GreaterEq,
                .Greater => .Less,
                .GreaterEq => .LessEq,
                else => op,
            };
            return self.proveVarVsConst(v, flipped, c);
        }

        // Case 3: variable vs variable
        const u = l.term.?;
        const v = r.term.?;
        const delta = safeSub(r.offset, l.offset) orelse return false;
        return switch (op) {
            .LessEq => self.proveDiffLeq(u, v, delta),
            .Less => blk: {
                const k = safeSub(delta, 1) orelse break :blk false;
                break :blk self.proveDiffLeq(u, v, k);
            },
            .GreaterEq => blk: {
                const neg = safeSub(0, delta) orelse break :blk false;
                break :blk self.proveDiffLeq(v, u, neg);
            },
            .Greater => blk: {
                const neg = safeSub(-1, delta) orelse break :blk false;
                break :blk self.proveDiffLeq(v, u, neg);
            },
            .Equal => blk: {
                const neg = safeSub(0, delta) orelse break :blk false;
                break :blk self.proveDiffLeq(u, v, delta) and self.proveDiffLeq(v, u, neg);
            },
            .NotEqual => blk: {
                if (delta == 0) break :blk self.knowsNeq(u, v);
                const lt_k = safeSub(delta, 1) orelse break :blk false;
                const gt_k = safeSub(-1, delta) orelse break :blk false;
                break :blk self.proveDiffLeq(u, v, lt_k) or self.proveDiffLeq(v, u, gt_k);
            },
            else => false,
        };
    }

    fn proveVarVsConst(self: *const FactState, v: []const u8, op: ast.BinaryOp, c: i128) bool {
        if (op == .NotEqual and c == 0) {
            return self.knowsNonZeroKey(v);
        }
        const iv = self.intervals.get(v) orelse return false;
        return switch (op) {
            .Less => iv.max < c,
            .LessEq => iv.max <= c,
            .Greater => iv.min > c,
            .GreaterEq => iv.min >= c,
            .Equal => iv.min == c and iv.max == c,
            .NotEqual => iv.max < c or iv.min > c,
            else => false,
        };
    }

    pub fn proveExprNonZero(self: *const FactState, expr: *const ast.Expr) std.mem.Allocator.Error!bool {
        if (self.unreachable_path) return true;
        if (try self.toAffineTerm(expr)) |t| {
            if (t.term == null) return t.offset != 0;
            if (t.offset == 0 and self.knowsNonZeroKey(t.term.?)) return true;
        }
        if (try self.evalInterval(expr)) |iv| {
            if (!iv.containsZero()) return true;
        }
        return false;
    }

    /// Snapshot human-readable facts currently in scope (for open-goal diagnostics).
    pub fn renderFacts(self: *const FactState, allocator: std.mem.Allocator) std.mem.Allocator.Error![]const []const u8 {
        var facts = std.ArrayList([]const u8).empty;
        errdefer {
            for (facts.items) |f| allocator.free(f);
            facts.deinit(allocator);
        }

        var iv_it = self.intervals.iterator();
        while (iv_it.next()) |e| {
            const iv = e.value_ptr.*;
            if (iv.min == Interval.min_bound and iv.max == Interval.max_bound) continue;
            const s = if (iv.min == iv.max)
                try std.fmt.allocPrint(allocator, "{s} == {d}", .{ e.key_ptr.*, iv.min })
            else
                try std.fmt.allocPrint(allocator, "{s} in [{d}, {d}]", .{ e.key_ptr.*, iv.min, iv.max });
            try facts.append(allocator, s);
        }

        for (self.diffs.items) |d| {
            const s = if (d.k == 0)
                try std.fmt.allocPrint(allocator, "{s} <= {s}", .{ d.lhs, d.rhs })
            else if (d.k == -1)
                try std.fmt.allocPrint(allocator, "{s} < {s}", .{ d.lhs, d.rhs })
            else
                try std.fmt.allocPrint(allocator, "{s} - {s} <= {d}", .{ d.lhs, d.rhs, d.k });
            try facts.append(allocator, s);
        }

        var nz_it = self.non_zero.iterator();
        while (nz_it.next()) |e| {
            // Skip redundant != 0 if interval already excludes 0.
            if (self.intervals.get(e.key_ptr.*)) |iv| {
                if (!iv.containsZero()) continue;
            }
            const s = try std.fmt.allocPrint(allocator, "{s} != 0", .{e.key_ptr.*});
            try facts.append(allocator, s);
        }

        var nn_it = self.non_null.iterator();
        while (nn_it.next()) |e| {
            const s = try std.fmt.allocPrint(allocator, "{s} != null", .{e.key_ptr.*});
            try facts.append(allocator, s);
        }

        for (self.neqs.items) |p| {
            const s = try std.fmt.allocPrint(allocator, "{s} != {s}", .{ p.lhs, p.rhs });
            try facts.append(allocator, s);
        }

        return facts.toOwnedSlice(allocator);
    }
};

/// Interns derived term keys (`"arr.len"`, etc.) for the duration of verification.
pub const KeyInterner = struct {
    allocator: std.mem.Allocator,
    keys: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) KeyInterner {
        return .{
            .allocator = allocator,
            .keys = std.StringHashMap(void).init(allocator),
        };
    }

    pub fn deinit(self: *KeyInterner) void {
        var it = self.keys.iterator();
        while (it.next()) |e| self.allocator.free(e.key_ptr.*);
        self.keys.deinit();
    }

    pub fn intern(self: *KeyInterner, key: []const u8) std.mem.Allocator.Error![]const u8 {
        if (self.keys.getKey(key)) |existing| return existing;
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.keys.put(owned, {});
        return owned;
    }

    pub fn internLen(self: *KeyInterner, base: []const u8) std.mem.Allocator.Error![]const u8 {
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}.len", .{base});
        if (self.keys.getKey(tmp)) |existing| {
            self.allocator.free(tmp);
            return existing;
        }
        errdefer self.allocator.free(tmp);
        try self.keys.put(tmp, {});
        return tmp;
    }
};

// ============================================================================
// AST Pretty-Printer for Obligation Display
// ============================================================================

pub fn formatExprAlloc(allocator: std.mem.Allocator, expr: *const ast.Expr) std.mem.Allocator.Error![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try writeExpr(allocator, &buf, expr);
    return buf.toOwnedSlice(allocator);
}

fn writeExpr(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), expr: *const ast.Expr) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .IntegerLiteral => |lit| {
            const s = try std.fmt.allocPrint(allocator, "{d}", .{lit.value});
            defer allocator.free(s);
            try buf.appendSlice(allocator, s);
        },
        .BooleanLiteral => |b| try buf.appendSlice(allocator, if (b.value) "true" else "false"),
        .NullLiteral => try buf.appendSlice(allocator, "null"),
        .StringLiteral => |sl| {
            try buf.append(allocator, '"');
            try buf.appendSlice(allocator, sl.value);
            try buf.append(allocator, '"');
        },
        .Identifier => |id| try buf.appendSlice(allocator, id.name),
        .UnaryExpr => |un| {
            const op_s: []const u8 = switch (un.op) {
                .Neg => "-",
                .Not => "!",
                .BitNot => "~",
                .Deref => "*",
                .AddressOf => "&",
                else => "?",
            };
            try buf.appendSlice(allocator, op_s);
            try writeExpr(allocator, buf, un.operand);
        },
        .BinaryExpr => |bin| {
            const op_s: []const u8 = switch (bin.op) {
                .Add => " + ",
                .Sub => " - ",
                .Mul => " * ",
                .Div, .IntDiv => " / ",
                .Mod => " % ",
                .CheckedAdd => " +! ",
                .CheckedSub => " -! ",
                .CheckedMul => " *! ",
                .CheckedDiv => " /! ",
                .Equal => " == ",
                .NotEqual => " != ",
                .Less => " < ",
                .LessEq => " <= ",
                .Greater => " > ",
                .GreaterEq => " >= ",
                .And => " && ",
                .Or => " || ",
                else => " ? ",
            };
            try writeExpr(allocator, buf, bin.left);
            try buf.appendSlice(allocator, op_s);
            try writeExpr(allocator, buf, bin.right);
        },
        .MemberExpr => |m| {
            try writeExpr(allocator, buf, m.object);
            try buf.append(allocator, '.');
            try buf.appendSlice(allocator, m.member);
        },
        .IndexExpr => |idx| {
            try writeExpr(allocator, buf, idx.array);
            try buf.append(allocator, '[');
            try writeExpr(allocator, buf, idx.index);
            try buf.append(allocator, ']');
        },
        .CallExpr => |call| {
            try writeExpr(allocator, buf, call.callee);
            try buf.append(allocator, '(');
            for (call.args, 0..) |arg, i| {
                if (i > 0) try buf.appendSlice(allocator, ", ");
                try writeExpr(allocator, buf, arg);
            }
            try buf.append(allocator, ')');
        },
        else => try buf.appendSlice(allocator, "<expr>"),
    }
}

// ============================================================================
// Program Verification Driver
// ============================================================================

const Verifier = struct {
    allocator: std.mem.Allocator,
    report: *VerificationReport,
    interner: *KeyInterner,
    functions: std.StringHashMap(*const ast.FnDecl),
    options: VerifyOptions,
    current_fn: ?*const ast.FnDecl = null,
    /// Tracks statically known fixed array lengths (from `[a, b, c]` literals)
    /// or type annotations (`[T; N]`) per variable in the current function.
    known_array_lens: std.StringHashMap(usize),

    fn init(
        allocator: std.mem.Allocator,
        report: *VerificationReport,
        interner: *KeyInterner,
        options: VerifyOptions,
    ) Verifier {
        return .{
            .allocator = allocator,
            .report = report,
            .interner = interner,
            .functions = std.StringHashMap(*const ast.FnDecl).init(allocator),
            .options = options,
            .known_array_lens = std.StringHashMap(usize).init(allocator),
        };
    }

    fn deinit(self: *Verifier) void {
        self.functions.deinit();
        self.known_array_lens.deinit();
    }

    fn indexFunctions(self: *Verifier, program: *const ast.Program) std.mem.Allocator.Error!void {
        for (program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| try self.functions.put(fn_decl.name, fn_decl),
                .StructDecl => |sd| {
                    for (sd.methods) |m| try self.functions.put(m.name, m);
                },
                .EnumDecl => |ed| {
                    for (ed.methods) |m| try self.functions.put(m.name, m);
                },
                .ImplDecl => |id| {
                    for (id.methods) |m| try self.functions.put(m.name, m);
                },
                .ExtendDecl => |ed| {
                    for (ed.methods) |m| try self.functions.put(m.name, m);
                },
                else => {},
            }
        }
    }

    fn matchesFilter(self: *const Verifier, fn_name: []const u8) bool {
        if (self.options.only_prefix) |prefix| {
            return std.mem.startsWith(u8, fn_name, prefix);
        }
        return true;
    }

    fn verifyFunction(self: *Verifier, fn_decl: *const ast.FnDecl) std.mem.Allocator.Error!void {
        if (fn_decl.is_extern or fn_decl.is_forward_decl) return;
        if (!self.matchesFilter(fn_decl.name)) {
            self.report.functions_skipped += 1;
            return;
        }
        self.report.functions_checked += 1;
        self.current_fn = fn_decl;
        defer self.current_fn = null;
        self.known_array_lens.clearRetainingCapacity();

        var state = FactState.init(self.allocator, self.interner);
        defer state.deinit();

        // Seed parameter intervals from declared machine/integer types.
        for (fn_decl.params) |param| {
            if (intervalForTypeName(param.type_name)) |iv| {
                try state.tightenInterval(param.name, iv);
            }
            if (parseFixedArrayLen(param.type_name)) |arr_len| {
                const len_key = try self.interner.internLen(param.name);
                try state.tightenInterval(len_key, Interval.fromConst(arr_len));
                try self.known_array_lens.put(param.name, arr_len);
            } else if (isSliceOrArrayType(param.type_name)) {
                const len_key = try self.interner.internLen(param.name);
                try state.tightenInterval(len_key, .{ .min = 0, .max = std.math.maxInt(u64) });
            }
        }

        // Seed preconditions from `requires` clauses.
        for (fn_decl.requires_clauses) |clause| {
            try state.assumeCondition(clause.condition, false);
        }

        const always_returns = try self.verifyBlock(fn_decl.body, &state);
        if (!always_returns and fn_decl.ensures_clauses.len > 0) {
            // Implicit void fallthrough return path.
            try self.checkEnsuresAtReturn(fn_decl, null, &state, fn_decl.node.loc);
        }
    }

    fn recordObligation(
        self: *Verifier,
        kind: ObligationKind,
        discharged: bool,
        expr_text: []u8,
        clause_message: ?[]const u8,
        loc: ast.SourceLocation,
        state: *const FactState,
        clause_condition: ?*const ast.Expr,
    ) std.mem.Allocator.Error!void {
        errdefer self.allocator.free(expr_text);
        const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
        const facts = if (discharged)
            &[_][]const u8{}
        else
            try state.renderFacts(self.allocator);
        errdefer {
            for (facts) |f| self.allocator.free(f);
            if (facts.len > 0) self.allocator.free(facts);
        }

        try self.report.obligations.append(self.allocator, .{
            .kind = kind,
            .status = if (discharged) .discharged else .open,
            .function_name = fn_name,
            .expr_text = expr_text,
            .clause_message = clause_message,
            .loc = loc,
            .facts_in_scope = facts,
            .clause_condition = clause_condition,
        });

        if (kind == .ensures) {
            if (clause_condition) |cond| {
                if (discharged) {
                    try self.report.checks.discharged_ensures.put(cond, {});
                } else {
                    try self.report.checks.open_ensures.put(cond, {});
                }
            }
        }
    }

    fn verifyBlock(self: *Verifier, block: *const ast.BlockStmt, state: *FactState) std.mem.Allocator.Error!bool {
        for (block.statements) |stmt| {
            if (state.unreachable_path) return true;
            if (try self.verifyStmt(stmt, state)) {
                return true;
            }
        }
        return false;
    }

    /// Returns `true` if `stmt` unconditionally exits the current function via `return`.
    fn verifyStmt(self: *Verifier, stmt: ast.Stmt, state: *FactState) std.mem.Allocator.Error!bool {
        switch (stmt) {
            .BlockStmt => |b| return self.verifyBlock(b, state),
            .LetDecl => |decl| {
                if (decl.value) |val| {
                    try self.verifyExpr(val, state);
                    try self.bindVariableFact(decl.name, decl.type_name, val, state);
                } else if (decl.type_name) |tn| {
                    if (intervalForTypeName(tn)) |iv| {
                        try state.tightenInterval(decl.name, iv);
                    }
                }
                return false;
            },
            .ExprStmt => |expr| {
                try self.verifyExpr(expr, state);
                return false;
            },
            .AssertStmt => |a| {
                try self.verifyExpr(a.condition, state);
                try state.assumeCondition(a.condition, false);
                return false;
            },
            .ReturnStmt => |ret| {
                if (ret.value) |val| {
                    try self.verifyExpr(val, state);
                }
                if (self.current_fn) |fn_decl| {
                    if (fn_decl.ensures_clauses.len > 0) {
                        try self.checkEnsuresAtReturn(fn_decl, ret.value, state, ret.node.loc);
                    }
                }
                return true;
            },
            .IfStmt => |if_stmt| {
                try self.verifyExpr(if_stmt.condition, state);

                var then_state = try state.clone();
                defer then_state.deinit();
                try then_state.assumeCondition(if_stmt.condition, false);
                const then_returns = try self.verifyBlock(if_stmt.then_block, &then_state);

                var else_state = try state.clone();
                defer else_state.deinit();
                try else_state.assumeCondition(if_stmt.condition, true);
                const else_returns = if (if_stmt.else_block) |eb|
                    try self.verifyBlock(eb, &else_state)
                else
                    false;

                if (then_returns and else_returns) {
                    state.unreachable_path = true;
                    return true;
                }
                if (then_returns and !else_returns) {
                    state.deinit();
                    state.* = try else_state.clone();
                    return false;
                }
                if (!then_returns and else_returns) {
                    state.deinit();
                    state.* = try then_state.clone();
                    return false;
                }
                try then_state.joinWith(&else_state);
                state.deinit();
                state.* = try then_state.clone();
                return false;
            },
            .WhileStmt => |w| {
                // Collect every variable mutated inside the loop body / continue_expr.
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(w.body, &modified);
                if (w.continue_expr) |ce| try collectAssignedVarsInExpr(ce, &modified);

                if (w.invariant_clauses.len > 0) {
                    // 1. Base case: prove every invariant holds on loop entry.
                    for (w.invariant_clauses) |clause| {
                        const base_ok = try state.proveCondition(clause.condition);
                        const raw = try formatExprAlloc(self.allocator, clause.condition);
                        defer self.allocator.free(raw);
                        const goal_text = try std.fmt.allocPrint(self.allocator, "invariant(entry): {s}", .{raw});
                        const loc = if (clause.loc.line > 0) clause.loc else w.node.loc;
                        if (base_ok) {
                            try self.emitConditionCertificates(.loop_invariant, clause.condition, loc, state);
                        }
                        try self.recordObligation(.loop_invariant, base_ok, goal_text, clause.message, loc, state, null);
                    }

                    // 2. Inductive step: havoc modified variables, assume invariants + loop condition,
                    // verify body & continue_expr, then prove invariants are re-established.
                    var body_state = try state.clone();
                    defer body_state.deinit();
                    var it = modified.iterator();
                    while (it.next()) |e| body_state.havoc(e.key_ptr.*);
                    for (w.invariant_clauses) |clause| {
                        try body_state.assumeCondition(clause.condition, false);
                    }
                    try self.verifyExpr(w.condition, &body_state);
                    try body_state.assumeCondition(w.condition, false);

                    // Snapshot termination measures before body execution.
                    var dec_snaps = std.ArrayList(DecreasesSnapshot).empty;
                    defer dec_snaps.deinit(self.allocator);
                    try self.checkAndSnapshotDecreases(w.decreases_clauses, w.node.loc, &body_state, &dec_snaps);

                    const body_always_returns = try self.verifyBlock(w.body, &body_state);
                    if (!body_always_returns) {
                        if (w.continue_expr) |ce| try self.verifyExpr(ce, &body_state);

                        // Re-prove every invariant at end of iteration.
                        for (w.invariant_clauses) |clause| {
                            const step_ok = try body_state.proveCondition(clause.condition);
                            const raw = try formatExprAlloc(self.allocator, clause.condition);
                            defer self.allocator.free(raw);
                            const goal_text = try std.fmt.allocPrint(self.allocator, "invariant(step): {s}", .{raw});
                            const loc = if (clause.loc.line > 0) clause.loc else w.node.loc;
                            if (step_ok) {
                                try self.emitConditionCertificates(.loop_invariant, clause.condition, loc, &body_state);
                            }
                            try self.recordObligation(.loop_invariant, step_ok, goal_text, clause.message, loc, &body_state, null);
                        }

                        // Prove strict decrease of every termination measure.
                        try self.verifyDecreasesProgress(w.decreases_clauses, dec_snaps.items, w.node.loc, &body_state);
                    }

                    // 3. Post-loop state: havoc modified variables, assume invariants,
                    // and assume `!cond` when the loop body has no `break`.
                    var it2 = modified.iterator();
                    while (it2.next()) |e| state.havoc(e.key_ptr.*);
                    for (w.invariant_clauses) |clause| {
                        try state.assumeCondition(clause.condition, false);
                    }
                    if (!blockContainsBreak(w.body)) {
                        try state.assumeCondition(w.condition, true);
                    }
                } else {
                    // Unannotated loop: soundly havoc all mutated variables.
                    var it = modified.iterator();
                    while (it.next()) |e| state.havoc(e.key_ptr.*);

                    try self.verifyExpr(w.condition, state);

                    var body_state = try state.clone();
                    defer body_state.deinit();
                    try body_state.assumeCondition(w.condition, false);

                    var dec_snaps = std.ArrayList(DecreasesSnapshot).empty;
                    defer dec_snaps.deinit(self.allocator);
                    try self.checkAndSnapshotDecreases(w.decreases_clauses, w.node.loc, &body_state, &dec_snaps);

                    const body_always_returns = try self.verifyBlock(w.body, &body_state);
                    if (!body_always_returns) {
                        if (w.continue_expr) |ce| try self.verifyExpr(ce, &body_state);
                        try self.verifyDecreasesProgress(w.decreases_clauses, dec_snaps.items, w.node.loc, &body_state);
                    }

                    // Post-loop state: modified variables remain havoced.
                    var it2 = modified.iterator();
                    while (it2.next()) |e| state.havoc(e.key_ptr.*);
                }
                return false;
            },
            .ForStmt => |f| {
                try self.verifyExpr(f.iterable, state);
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(f.body, &modified);
                var it = modified.iterator();
                while (it.next()) |e| state.havoc(e.key_ptr.*);

                var body_state = try state.clone();
                defer body_state.deinit();
                // If iterating over `lo..hi` or `lo..=hi`, seed loop variable bounds!
                if (f.iterable.* == .RangeExpr) {
                    const range = f.iterable.RangeExpr;
                    if (f.iterator.len > 0) {
                        const v = f.iterator;
                        body_state.havoc(v);
                        if (try state.toAffineTerm(range.start)) |st| {
                            if (st.term == null) {
                                try body_state.tightenInterval(v, .{ .min = st.offset, .max = Interval.max_bound });
                            } else {
                                const neg = safeSub(0, st.offset) orelse 0;
                                try body_state.addDiff(st.term.?, v, neg);
                            }
                        }
                        if (try state.toAffineTerm(range.end)) |en| {
                            if (en.term == null) {
                                const hi = if (range.inclusive) en.offset else (safeSub(en.offset, 1) orelse en.offset);
                                try body_state.tightenInterval(v, .{ .min = Interval.min_bound, .max = hi });
                            } else {
                                const k = if (range.inclusive) en.offset else (safeSub(en.offset, 1) orelse en.offset);
                                try body_state.addDiff(v, en.term.?, k);
                            }
                        }
                    }
                }
                _ = try self.verifyBlock(f.body, &body_state);
                return false;
            },
            else => return false,
        }
    }

    fn bindVariableFact(
        self: *Verifier,
        var_name: []const u8,
        declared_type: ?[]const u8,
        val: *const ast.Expr,
        state: *FactState,
    ) std.mem.Allocator.Error!void {
        state.havoc(var_name);
        if (declared_type) |tn| {
            if (intervalForTypeName(tn)) |iv| {
                try state.tightenInterval(var_name, iv);
            }
            if (parseFixedArrayLen(tn)) |arr_len| {
                const len_key = try self.interner.internLen(var_name);
                try state.tightenInterval(len_key, Interval.fromConst(arr_len));
                try self.known_array_lens.put(var_name, arr_len);
            }
        }

        if (val.* == .ArrayLiteral) {
            const len = val.ArrayLiteral.elements.len;
            const len_key = try self.interner.internLen(var_name);
            try state.tightenInterval(len_key, Interval.fromConst(len));
            try self.known_array_lens.put(var_name, len);
        }

        // Affine relation: `let y = x + c` => `y - x == c`
        if (try state.toAffineTerm(val)) |aff| {
            if (aff.term == null) {
                try state.tightenInterval(var_name, Interval.fromConst(aff.offset));
            } else {
                const rhs_key = aff.term.?;
                if (!std.mem.eql(u8, var_name, rhs_key)) {
                    try state.addDiff(var_name, rhs_key, aff.offset);
                    if (safeSub(0, aff.offset)) |neg| {
                        try state.addDiff(rhs_key, var_name, neg);
                    }
                    if (aff.offset == 0 and state.knowsNonZeroKey(rhs_key)) {
                        try state.addNonZero(var_name);
                    }
                    if (aff.offset == 0 and state.non_null.contains(rhs_key)) {
                        try state.addNonNull(var_name);
                    }
                }
            }
        }

        if (try state.evalInterval(val)) |iv| {
            try state.tightenInterval(var_name, iv);
        }

        // Opaque callee contract absorption: if `val` is a call to a known
        // function with `ensures` clauses, learn its postconditions with the
        // return binding mapped to `var_name` and params mapped to call args!
        if (val.* == .CallExpr) {
            try self.assumeCalleeEnsures(val.CallExpr, var_name, state);
        }
    }

    fn verifyExpr(self: *Verifier, expr: *const ast.Expr, state: *FactState) std.mem.Allocator.Error!void {
        switch (expr.*) {
            .AssignmentExpr => |assign| {
                try self.verifyExpr(assign.value, state);
                if (assign.target.* == .Identifier) {
                    const target_name = assign.target.Identifier.name;
                    // Handle self-affine update (`i = i + 1`, `n = n - 1`)
                    // while preserving relational edges (critical for inductive loops).
                    if (try state.toAffineTerm(assign.value)) |aff| {
                        if (aff.term != null and std.mem.eql(u8, aff.term.?, target_name)) {
                            try state.shiftVar(target_name, aff.offset);
                            return;
                        }
                    }
                    // Otherwise evaluate interval/affine before havoc, then re-bind cleanly.
                    const rhs_iv = try state.evalInterval(assign.value);
                    const rhs_aff = try state.toAffineTerm(assign.value);
                    state.havoc(target_name);
                    if (rhs_aff) |aff| {
                        if (aff.term == null) {
                            try state.tightenInterval(target_name, Interval.fromConst(aff.offset));
                        } else if (!std.mem.eql(u8, target_name, aff.term.?)) {
                            try state.addDiff(target_name, aff.term.?, aff.offset);
                            if (safeSub(0, aff.offset)) |neg| {
                                try state.addDiff(aff.term.?, target_name, neg);
                            }
                        }
                    }
                    if (rhs_iv) |iv| try state.tightenInterval(target_name, iv);
                } else {
                    try self.verifyExpr(assign.target, state);
                }
            },
            .BinaryExpr => |bin| {
                try self.verifyExpr(bin.left, state);
                try self.verifyExpr(bin.right, state);

                // Division / modulo non-zero obligation (HM9104).
                if (bin.op == .Div or bin.op == .Mod or bin.op == .IntDiv or bin.op == .CheckedDiv) {
                    const proved = try state.proveExprNonZero(bin.right);
                    if (proved) {
                        try self.report.checks.div_non_zero_proved.put(bin, {});
                    }
                    const rhs_s = try formatExprAlloc(self.allocator, bin.right);
                    defer self.allocator.free(rhs_s);
                    const goal_text = try std.fmt.allocPrint(self.allocator, "{s} != 0", .{rhs_s});
                    if (proved) {
                        const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
                        if (try state.buildNonZeroCertificate(self.allocator, ObligationKind.div_non_zero.code(), fn_name, goal_text, bin.node.loc, bin.right)) |cert| {
                            try self.report.certificates.certificates.append(self.allocator, cert);
                        }
                    }
                    try self.recordObligation(.div_non_zero, proved, goal_text, null, bin.node.loc, state, null);
                }

                // Explicit checked arithmetic overflow obligation (HM9105).
                if (bin.op == .CheckedAdd or bin.op == .CheckedSub or bin.op == .CheckedMul) {
                    const proved = try self.proveCheckedBinaryOverflowFree(bin, state);
                    if (proved) {
                        try self.report.checks.overflow_free_proved.put(bin, {});
                    }
                    const expr_s = try formatExprAlloc(self.allocator, expr);
                    defer self.allocator.free(expr_s);
                    const goal_text = try std.fmt.allocPrint(self.allocator, "no_overflow({s})", .{expr_s});
                    if (proved) {
                        try self.emitOverflowCertificate(bin, goal_text, state);
                    }
                    try self.recordObligation(.overflow, proved, goal_text, null, bin.node.loc, state, null);
                }
            },
            .UnaryExpr => |un| try self.verifyExpr(un.operand, state),
            .IndexExpr => |idx| {
                try self.verifyExpr(idx.array, state);
                try self.verifyExpr(idx.index, state);

                // Bounds check obligation (HM9103): `0 <= idx && idx < arr.len`.
                if (idx.array.* == .Identifier) {
                    const arr_name = idx.array.Identifier.name;
                    const len_key = try self.interner.internLen(arr_name);
                    const non_neg = blk: {
                        if (try state.evalInterval(idx.index)) |iv| {
                            if (iv.min >= 0) break :blk true;
                        }
                        if (try state.toAffineTerm(idx.index)) |aff| {
                            if (aff.term == null) break :blk aff.offset >= 0;
                            const min_needed = safeSub(0, aff.offset) orelse break :blk false;
                            break :blk state.proveVarVsConst(aff.term.?, .GreaterEq, min_needed);
                        }
                        break :blk false;
                    };
                    const below_len = blk: {
                        if (try state.toAffineTerm(idx.index)) |aff| {
                            if (aff.term == null) {
                                // constant index < arr.len  <=>  arr.len >= offset + 1
                                const needed = safeAdd(aff.offset, 1) orelse break :blk false;
                                break :blk state.proveVarVsConst(len_key, .GreaterEq, needed);
                            }
                            // idx_var + offset < arr.len  <=>  idx_var - arr.len <= -1 - offset
                            const k = safeSub(-1, aff.offset) orelse break :blk false;
                            break :blk state.proveDiffLeq(aff.term.?, len_key, k);
                        }
                        if (try state.evalInterval(idx.index)) |iv| {
                            if (state.intervals.get(len_key)) |len_iv| {
                                break :blk iv.max < len_iv.min;
                            }
                        }
                        break :blk false;
                    };
                    const proved = non_neg and below_len;
                    if (proved) {
                        try self.report.checks.bounds_proved.put(idx, {});
                    }
                    const idx_s = try formatExprAlloc(self.allocator, idx.index);
                    defer self.allocator.free(idx_s);
                    const goal_text = try std.fmt.allocPrint(self.allocator, "0 <= {s} && {s} < {s}.len", .{ idx_s, idx_s, arr_name });
                    try self.recordObligation(.bounds, proved, goal_text, null, idx.node.loc, state, null);
                }
            },
            .CallExpr => |call| {
                try self.verifyExpr(call.callee, state);
                for (call.args) |arg| try self.verifyExpr(arg, state);
                for (call.named_args) |na| try self.verifyExpr(na.value, state);

                // Check callee's `requires` preconditions at this call site (HM9102).
                if (call.callee.* == .Identifier) {
                    if (self.functions.get(call.callee.Identifier.name)) |callee_fn| {
                        try self.checkCalleeRequires(callee_fn, call, state);
                    }
                } else if (call.callee.* == .MemberExpr) {
                    const mem = call.callee.MemberExpr;
                    if (self.functions.get(mem.member)) |callee_fn| {
                        try self.checkCalleeRequiresMethod(callee_fn, mem.object, call, state);
                    }
                }
            },
            .IfExpr => |ie| {
                try self.verifyExpr(ie.condition, state);
                var then_s = try state.clone();
                defer then_s.deinit();
                try then_s.assumeCondition(ie.condition, false);
                try self.verifyExpr(ie.then_branch, &then_s);

                var else_s = try state.clone();
                defer else_s.deinit();
                try else_s.assumeCondition(ie.condition, true);
                try self.verifyExpr(ie.else_branch, &else_s);
            },
            .BlockExpr => |be| {
                var sub = try state.clone();
                defer sub.deinit();
                for (be.statements) |s| {
                    if (try self.verifyStmt(s, &sub)) break;
                }
            },
            .TernaryExpr => |t| {
                try self.verifyExpr(t.condition, state);
                var then_s = try state.clone();
                defer then_s.deinit();
                try then_s.assumeCondition(t.condition, false);
                try self.verifyExpr(t.true_val, &then_s);

                var else_s = try state.clone();
                defer else_s.deinit();
                try else_s.assumeCondition(t.condition, true);
                try self.verifyExpr(t.false_val, &else_s);
            },
            .MemberExpr => |m| try self.verifyExpr(m.object, state),
            .ArrayLiteral => |al| {
                for (al.elements) |el| try self.verifyExpr(el, state);
            },
            .TupleExpr => |te| {
                for (te.elements) |el| try self.verifyExpr(el, state);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.verifyExpr(f.value, state);
            },
            .TypeCastExpr => |tc| try self.verifyExpr(tc.value, state),
            else => {},
        }
    }

    fn proveCheckedBinaryOverflowFree(self: *Verifier, bin: *const ast.BinaryExpr, state: *const FactState) std.mem.Allocator.Error!bool {
        _ = self;
        const l = (try state.evalInterval(bin.left)) orelse return false;
        const r = (try state.evalInterval(bin.right)) orelse return false;
        const i64_info = overflow_detection.IntegerInfo{
            .is_signed = true,
            .bit_width = 64,
            .min_value = std.math.minInt(i64),
            .max_value = std.math.maxInt(i64),
        };
        const lr = overflow_detection.ValueRange.init(l.min, l.max);
        const rr = overflow_detection.ValueRange.init(r.min, r.max);
        return switch (bin.op) {
            .CheckedAdd => !lr.canOverflowAdd(rr, i64_info),
            .CheckedSub => !lr.canOverflowSub(rr, i64_info),
            .CheckedMul => !lr.canOverflowMul(rr, i64_info),
            else => false,
        };
    }

    fn checkEnsuresAtReturn(
        self: *Verifier,
        fn_decl: *const ast.FnDecl,
        ret_expr: ?*const ast.Expr,
        state: *const FactState,
        return_loc: ast.SourceLocation,
    ) std.mem.Allocator.Error!void {
        for (fn_decl.ensures_clauses) |clause| {
            var eval_state = try state.clone();
            defer eval_state.deinit();

            const binder = clause.result_binding orelse "result";
            // Bind the return value to `binder` (avoiding name clash if a
            // parameter itself is named `result` and no explicit binder was used).
            const should_bind = clause.result_binding != null or !hasParamNamed(fn_decl, "result");
            if (should_bind) {
                if (ret_expr) |rx| {
                    // Use an internal fresh-like alias if needed; directly bind `binder`.
                    if (try state.toAffineTerm(rx)) |aff| {
                        eval_state.havoc(binder);
                        if (aff.term == null) {
                            try eval_state.tightenInterval(binder, Interval.fromConst(aff.offset));
                        } else if (!std.mem.eql(u8, binder, aff.term.?)) {
                            try eval_state.addDiff(binder, aff.term.?, aff.offset);
                            if (safeSub(0, aff.offset)) |neg| {
                                try eval_state.addDiff(aff.term.?, binder, neg);
                            }
                            if (aff.offset == 0 and state.knowsNonZeroKey(aff.term.?)) {
                                try eval_state.addNonZero(binder);
                            }
                            if (aff.offset == 0 and state.non_null.contains(aff.term.?)) {
                                try eval_state.addNonNull(binder);
                            }
                        }
                    }
                    if (try state.evalInterval(rx)) |iv| {
                        try eval_state.tightenInterval(binder, iv);
                    }
                }
            }

            const proved = try eval_state.proveCondition(clause.condition);
            const loc = if (return_loc.line > 0) return_loc else clause.loc;
            const goal_text = try formatExprAlloc(self.allocator, clause.condition);
            if (proved) {
                try self.emitConditionCertificates(.ensures, clause.condition, loc, &eval_state);
            }
            try self.recordObligation(.ensures, proved, goal_text, clause.message, loc, &eval_state, clause.condition);
        }
    }

    const DecreasesForm = union(enum) {
        single: struct { term: []const u8, offset: i128, snap: []const u8 },
        diff: struct { lhs: []const u8, rhs: []const u8, offset: i128, snap_lhs: []const u8, snap_rhs: []const u8 },
        unsupported: void,
    };

    const DecreasesSnapshot = struct {
        form: DecreasesForm,
    };

    fn parseDecreasesExpr(self: *Verifier, expr: *const ast.Expr, state: *const FactState, idx: usize) std.mem.Allocator.Error!DecreasesForm {
        // Case 1: single affine term `v + c`.
        if (try state.toAffineTerm(expr)) |aff| {
            if (aff.term) |t| {
                const snap_buf = try std.fmt.allocPrint(self.allocator, "__dec_s_{d}", .{idx});
                defer self.allocator.free(snap_buf);
                const snap = try self.interner.intern(snap_buf);
                return .{ .single = .{ .term = t, .offset = aff.offset, .snap = snap } };
            }
        }
        // Case 2: difference of two affine terms `(a + c1) - (b + c2)` => `a - b + (c1 - c2)` (e.g., `n - i`, `hi - lo`).
        if (expr.* == .BinaryExpr and (expr.BinaryExpr.op == .Sub or expr.BinaryExpr.op == .CheckedSub)) {
            if (try state.toAffineTerm(expr.BinaryExpr.left)) |l| {
                if (try state.toAffineTerm(expr.BinaryExpr.right)) |r| {
                    if (l.term != null and r.term != null) {
                        const off = safeSub(l.offset, r.offset) orelse return .unsupported;
                        const sa_buf = try std.fmt.allocPrint(self.allocator, "__dec_a_{d}", .{idx});
                        defer self.allocator.free(sa_buf);
                        const sb_buf = try std.fmt.allocPrint(self.allocator, "__dec_b_{d}", .{idx});
                        defer self.allocator.free(sb_buf);
                        return .{ .diff = .{
                            .lhs = l.term.?,
                            .rhs = r.term.?,
                            .offset = off,
                            .snap_lhs = try self.interner.intern(sa_buf),
                            .snap_rhs = try self.interner.intern(sb_buf),
                        } };
                    }
                }
            }
        }
        return .unsupported;
    }

    fn checkAndSnapshotDecreases(
        self: *Verifier,
        clauses: []const ast.ContractClause,
        fallback_loc: ast.SourceLocation,
        state: *FactState,
        out_snaps: *std.ArrayList(DecreasesSnapshot),
    ) std.mem.Allocator.Error!void {
        for (clauses, 0..) |clause, di| {
            const loc = if (clause.loc.line > 0) clause.loc else fallback_loc;
            const form = try self.parseDecreasesExpr(clause.condition, state, di);
            try out_snaps.append(self.allocator, .{ .form = form });

            const non_neg = switch (form) {
                .single => |s| blk: {
                    const min_needed = safeSub(0, s.offset) orelse break :blk false;
                    break :blk state.proveVarVsConst(s.term, .GreaterEq, min_needed);
                },
                .diff => |d| state.proveDiffLeq(d.rhs, d.lhs, d.offset),
                .unsupported => blk: {
                    if (try state.evalInterval(clause.condition)) |iv| break :blk iv.min >= 0;
                    break :blk false;
                },
            };

            const raw = try formatExprAlloc(self.allocator, clause.condition);
            defer self.allocator.free(raw);
            const goal_text = try std.fmt.allocPrint(self.allocator, "decreases(non_negative): {s} >= 0", .{raw});
            if (non_neg) {
                const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
                switch (form) {
                    .diff => |d| {
                        if (try state.buildDiffCertificate(self.allocator, ObligationKind.loop_decreases.code(), fn_name, goal_text, loc, d.rhs, d.lhs, d.offset)) |cert| {
                            try self.report.certificates.certificates.append(self.allocator, cert);
                        }
                    },
                    .single => |s| {
                        if (safeSub(0, s.offset)) |min_needed| {
                            if (try state.buildVarBoundCertificate(self.allocator, ObligationKind.loop_decreases.code(), fn_name, goal_text, loc, s.term, true, min_needed)) |cert| {
                                try self.report.certificates.certificates.append(self.allocator, cert);
                            }
                        }
                    },
                    .unsupported => {},
                }
            }
            try self.recordObligation(.loop_decreases, non_neg, goal_text, clause.message, loc, state, null);

            // Seed pre-iteration equality snapshots so post-body strict decrease can be proved.
            switch (form) {
                .single => |s| {
                    try state.addDiff(s.term, s.snap, 0);
                    try state.addDiff(s.snap, s.term, 0);
                },
                .diff => |d| {
                    try state.addDiff(d.lhs, d.snap_lhs, 0);
                    try state.addDiff(d.snap_lhs, d.lhs, 0);
                    try state.addDiff(d.rhs, d.snap_rhs, 0);
                    try state.addDiff(d.snap_rhs, d.rhs, 0);
                },
                .unsupported => {},
            }
        }
    }

    fn verifyDecreasesProgress(
        self: *Verifier,
        clauses: []const ast.ContractClause,
        snaps: []const DecreasesSnapshot,
        fallback_loc: ast.SourceLocation,
        state: *const FactState,
    ) std.mem.Allocator.Error!void {
        for (clauses, 0..) |clause, di| {
            const loc = if (clause.loc.line > 0) clause.loc else fallback_loc;
            const form = if (di < snaps.len) snaps[di].form else DecreasesForm.unsupported;
            const decreased = switch (form) {
                .single => |s| state.proveDiffLeq(s.term, s.snap, -1),
                .diff => |d| blk: {
                    const da = state.bestDiffBound(d.lhs, d.snap_lhs) orelse break :blk false;
                    const db = state.bestDiffBound(d.snap_rhs, d.rhs) orelse break :blk false;
                    const delta = safeAdd(da, db) orelse break :blk false;
                    break :blk delta <= -1;
                },
                .unsupported => false,
            };

            const raw = try formatExprAlloc(self.allocator, clause.condition);
            defer self.allocator.free(raw);
            const goal_text = try std.fmt.allocPrint(self.allocator, "decreases(strict): {s} < old({s})", .{ raw, raw });
            if (decreased) {
                const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
                switch (form) {
                    .single => |s| {
                        if (try state.buildDiffCertificate(self.allocator, ObligationKind.loop_decreases.code(), fn_name, goal_text, loc, s.term, s.snap, -1)) |cert| {
                            try self.report.certificates.certificates.append(self.allocator, cert);
                        }
                    },
                    .diff => |d| {
                        // Emit certificates for both halves of `(a_after - a_before) + (b_before - b_after) <= -1`.
                        if (state.bestDiffBound(d.lhs, d.snap_lhs)) |da| {
                            if (try state.buildDiffCertificate(self.allocator, ObligationKind.loop_decreases.code(), fn_name, goal_text, loc, d.lhs, d.snap_lhs, da)) |cert| {
                                try self.report.certificates.certificates.append(self.allocator, cert);
                            }
                        }
                        if (state.bestDiffBound(d.snap_rhs, d.rhs)) |db| {
                            if (try state.buildDiffCertificate(self.allocator, ObligationKind.loop_decreases.code(), fn_name, goal_text, loc, d.snap_rhs, d.rhs, db)) |cert| {
                                try self.report.certificates.certificates.append(self.allocator, cert);
                            }
                        }
                    },
                    .unsupported => {},
                }
            }
            try self.recordObligation(.loop_decreases, decreased, goal_text, clause.message, loc, state, null);
        }
    }

    fn emitOverflowCertificate(
        self: *Verifier,
        bin: *const ast.BinaryExpr,
        goal_text: []const u8,
        state: *const FactState,
    ) std.mem.Allocator.Error!void {
        const l = (try state.evalInterval(bin.left)) orelse return;
        const r = (try state.evalInterval(bin.right)) orelse return;
        const op: proof_cert.ArithOp = switch (bin.op) {
            .CheckedAdd => .add,
            .CheckedSub => .sub,
            .CheckedMul => .mul,
            else => return,
        };
        const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
        try self.report.certificates.certificates.append(self.allocator, .{
            .code = ObligationKind.overflow.code(),
            .function_name = try self.allocator.dupe(u8, fn_name),
            .goal_text = try self.allocator.dupe(u8, goal_text),
            .line = bin.node.loc.line,
            .column = bin.node.loc.column,
            .premises = &.{},
            .claim = .{ .no_overflow_i64 = .{
                .op = op,
                .l_min = l.min,
                .l_max = l.max,
                .r_min = r.min,
                .r_max = r.max,
            } },
            .witness = .overflow_bounds,
        });
    }

    fn emitConditionCertificates(
        self: *Verifier,
        kind: ObligationKind,
        cond: *const ast.Expr,
        loc: ast.SourceLocation,
        state: *const FactState,
    ) std.mem.Allocator.Error!void {
        switch (cond.*) {
            .BinaryExpr => |bin| {
                if (bin.op == .And) {
                    try self.emitConditionCertificates(kind, bin.left, loc, state);
                    try self.emitConditionCertificates(kind, bin.right, loc, state);
                    return;
                }
                const l_opt = try state.toAffineTerm(bin.left);
                const r_opt = try state.toAffineTerm(bin.right);
                if (l_opt == null or r_opt == null) return;
                const l = l_opt.?;
                const r = r_opt.?;
                const fn_name = if (self.current_fn) |f| f.name else "<top-level>";
                const goal_text = try formatExprAlloc(self.allocator, cond);
                defer self.allocator.free(goal_text);

                if (l.term != null and r.term == null) {
                    const c = safeSub(r.offset, l.offset) orelse return;
                    const maybe_cert: ?proof_cert.Certificate = switch (bin.op) {
                        .GreaterEq => try state.buildVarBoundCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, true, c),
                        .Greater => if (safeAdd(c, 1)) |c1| try state.buildVarBoundCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, true, c1) else null,
                        .LessEq => try state.buildVarBoundCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, false, c),
                        .Less => if (safeSub(c, 1)) |c1| try state.buildVarBoundCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, false, c1) else null,
                        else => null,
                    };
                    if (maybe_cert) |cert| try self.report.certificates.certificates.append(self.allocator, cert);
                } else if (l.term != null and r.term != null) {
                    const delta = safeSub(r.offset, l.offset) orelse return;
                    switch (bin.op) {
                        .LessEq => {
                            if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, r.term.?, delta)) |cert| {
                                try self.report.certificates.certificates.append(self.allocator, cert);
                            }
                        },
                        .Less => {
                            if (safeSub(delta, 1)) |k| {
                                if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, r.term.?, k)) |cert| {
                                    try self.report.certificates.certificates.append(self.allocator, cert);
                                }
                            }
                        },
                        .GreaterEq => {
                            if (safeSub(0, delta)) |k| {
                                if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, r.term.?, l.term.?, k)) |cert| {
                                    try self.report.certificates.certificates.append(self.allocator, cert);
                                }
                            }
                        },
                        .Greater => {
                            if (safeSub(-1, delta)) |k| {
                                if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, r.term.?, l.term.?, k)) |cert| {
                                    try self.report.certificates.certificates.append(self.allocator, cert);
                                }
                            }
                        },
                        .Equal => {
                            if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, l.term.?, r.term.?, delta)) |cert| {
                                try self.report.certificates.certificates.append(self.allocator, cert);
                            }
                            if (safeSub(0, delta)) |k| {
                                if (try state.buildDiffCertificate(self.allocator, kind.code(), fn_name, goal_text, loc, r.term.?, l.term.?, k)) |cert| {
                                    try self.report.certificates.certificates.append(self.allocator, cert);
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
            else => {},
        }
    }

    fn checkCalleeRequires(
        self: *Verifier,
        callee: *const ast.FnDecl,
        call: *const ast.CallExpr,
        caller_state: *const FactState,
    ) std.mem.Allocator.Error!void {
        if (callee.requires_clauses.len == 0) return;

        var call_state = try self.buildCallFactState(callee, null, call.args, caller_state);
        defer call_state.deinit();

        for (callee.requires_clauses) |clause| {
            const proved = try call_state.proveCondition(clause.condition);
            const raw_cond = try formatExprAlloc(self.allocator, clause.condition);
            defer self.allocator.free(raw_cond);
            const goal_text = try std.fmt.allocPrint(self.allocator, "{s} requires {s}", .{ callee.name, raw_cond });
            try self.recordObligation(.callee_requires, proved, goal_text, clause.message, call.node.loc, &call_state, null);

            if (proved) {
                const gop = try self.report.checks.checked_call_requires_discharged.getOrPut(callee.name);
                gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
            } else {
                const gop = try self.report.checks.checked_call_requires_open.getOrPut(callee.name);
                gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
            }
        }
    }

    fn checkCalleeRequiresMethod(
        self: *Verifier,
        callee: *const ast.FnDecl,
        self_arg: *const ast.Expr,
        call: *const ast.CallExpr,
        caller_state: *const FactState,
    ) std.mem.Allocator.Error!void {
        if (callee.requires_clauses.len == 0) return;

        var call_state = try self.buildCallFactState(callee, self_arg, call.args, caller_state);
        defer call_state.deinit();

        for (callee.requires_clauses) |clause| {
            const proved = try call_state.proveCondition(clause.condition);
            const raw_cond = try formatExprAlloc(self.allocator, clause.condition);
            defer self.allocator.free(raw_cond);
            const goal_text = try std.fmt.allocPrint(self.allocator, "{s} requires {s}", .{ callee.name, raw_cond });
            try self.recordObligation(.callee_requires, proved, goal_text, clause.message, call.node.loc, &call_state, null);
        }
    }

    /// Build a fresh FactState expressing caller facts mapped onto callee formal parameter names
    /// (preserving relational constraints between pairs of arguments, e.g. `lo <= hi` and `i < arr.len`).
    fn buildCallFactState(
        self: *Verifier,
        callee: *const ast.FnDecl,
        self_arg: ?*const ast.Expr,
        args: []const *ast.Expr,
        caller_state: *const FactState,
    ) std.mem.Allocator.Error!FactState {
        var call_state = FactState.init(self.allocator, self.interner);
        errdefer call_state.deinit();
        call_state.unreachable_path = caller_state.unreachable_path;

        // Collect (formal_name, actual_expr) pairs.
        const ParamBinding = struct { formal: []const u8, actual: *const ast.Expr };
        var bindings = std.ArrayList(ParamBinding).empty;
        defer bindings.deinit(self.allocator);

        var param_idx: usize = 0;
        if (self_arg) |sa| {
            if (callee.params.len > 0 and std.mem.eql(u8, callee.params[0].name, "self")) {
                try bindings.append(self.allocator, .{ .formal = "self", .actual = sa });
                param_idx = 1;
            }
        }
        for (args) |arg| {
            if (param_idx >= callee.params.len) break;
            try bindings.append(self.allocator, .{ .formal = callee.params[param_idx].name, .actual = arg });
            param_idx += 1;
        }

        // Transfer unary facts (intervals, non-zero, non-null, array lengths).
        for (bindings.items) |b| {
            if (try caller_state.evalInterval(b.actual)) |iv| {
                try call_state.tightenInterval(b.formal, iv);
            }
            if (try caller_state.proveExprNonZero(b.actual)) {
                try call_state.addNonZero(b.formal);
            }
            if (b.actual.* == .Identifier) {
                const actual_name = b.actual.Identifier.name;
                if (caller_state.non_null.contains(actual_name)) {
                    try call_state.addNonNull(b.formal);
                }
                const actual_len_key = try self.interner.internLen(actual_name);
                if (caller_state.intervals.get(actual_len_key)) |len_iv| {
                    const formal_len_key = try self.interner.internLen(b.formal);
                    try call_state.tightenInterval(formal_len_key, len_iv);
                }
            }
        }

        // Transfer pairwise relational facts between formal parameters and their `.len`s.
        for (bindings.items, 0..) |ba, ia| {
            const aff_a = (try caller_state.toAffineTerm(ba.actual)) orelse continue;
            for (bindings.items, 0..) |bb, ib| {
                if (ia == ib) continue;
                const aff_b = (try caller_state.toAffineTerm(bb.actual)) orelse continue;

                // Relation between `ba` and `bb`:
                if (aff_a.term != null and aff_b.term != null) {
                    if (caller_state.bestDiffBound(aff_a.term.?, aff_b.term.?)) |ub| {
                        // actual_a - actual_b = (ta - tb) + (oa - ob) <= ub + oa - ob
                        if (safeAdd(ub, aff_a.offset)) |tmp| {
                            if (safeSub(tmp, aff_b.offset)) |k| {
                                try call_state.addDiff(ba.formal, bb.formal, k);
                            }
                        }
                    }
                    if (aff_a.offset == aff_b.offset and caller_state.knowsNeq(aff_a.term.?, aff_b.term.?)) {
                        try call_state.addNeq(ba.formal, bb.formal);
                    }
                }

                // Relation between `ba` (index) and `bb.len` (array length):
                if (aff_a.term != null and bb.actual.* == .Identifier) {
                    const actual_len_b = try self.interner.internLen(bb.actual.Identifier.name);
                    if (caller_state.bestDiffBound(aff_a.term.?, actual_len_b)) |ub| {
                        if (safeAdd(ub, aff_a.offset)) |k| {
                            const formal_len_b = try self.interner.internLen(bb.formal);
                            try call_state.addDiff(ba.formal, formal_len_b, k);
                        }
                    }
                }
            }
        }

        return call_state;
    }

    /// After `let dest = callee(args...)`, soundly absorb callee's `ensures`
    /// clauses into `caller_state` (opaque boundary — never inspects callee body).
    fn assumeCalleeEnsures(
        self: *Verifier,
        call: *const ast.CallExpr,
        dest_var: []const u8,
        caller_state: *FactState,
    ) std.mem.Allocator.Error!void {
        if (call.callee.* != .Identifier) return;
        const callee = self.functions.get(call.callee.Identifier.name) orelse return;
        if (callee.ensures_clauses.len == 0) return;

        // Build parameter -> actual affine mapping for simple substitution.
        var subst = std.StringHashMap(AffineTerm).init(self.allocator);
        defer subst.deinit();

        const dest_key = try self.interner.intern(dest_var);
        for (callee.params, 0..) |param, idx| {
            if (idx >= call.args.len) break;
            if (try caller_state.toAffineTerm(call.args[idx])) |aff| {
                try subst.put(param.name, aff);
            }
        }

        for (callee.ensures_clauses) |clause| {
            const binder = clause.result_binding orelse "result";
            try subst.put(binder, AffineTerm{ .term = dest_key, .offset = 0 });
            try absorbSubstitutedCondition(clause.condition, &subst, caller_state);
        }
    }
};

fn absorbSubstitutedCondition(
    cond: *const ast.Expr,
    subst: *const std.StringHashMap(AffineTerm),
    state: *FactState,
) std.mem.Allocator.Error!void {
    switch (cond.*) {
        .BinaryExpr => |bin| {
            switch (bin.op) {
                .And => {
                    try absorbSubstitutedCondition(bin.left, subst, state);
                    try absorbSubstitutedCondition(bin.right, subst, state);
                },
                .Equal, .NotEqual, .Less, .LessEq, .Greater, .GreaterEq => {
                    const l = evalSubstAffine(bin.left, subst) orelse return;
                    const r = evalSubstAffine(bin.right, subst) orelse return;
                    try assumeAffineComparison(state, bin.op, l, r);
                },
                else => {},
            }
        },
        else => {},
    }
}

fn evalSubstAffine(expr: *const ast.Expr, subst: *const std.StringHashMap(AffineTerm)) ?AffineTerm {
    return switch (expr.*) {
        .IntegerLiteral => |lit| AffineTerm{ .term = null, .offset = lit.value },
        .Identifier => |id| subst.get(id.name),
        .UnaryExpr => |un| blk: {
            if (un.op != .Neg) break :blk null;
            const inner = evalSubstAffine(un.operand, subst) orelse break :blk null;
            if (inner.term != null) break :blk null;
            break :blk AffineTerm{ .term = null, .offset = safeSub(0, inner.offset) orelse break :blk null };
        },
        .BinaryExpr => |bin| blk: {
            const l = evalSubstAffine(bin.left, subst) orelse break :blk null;
            const r = evalSubstAffine(bin.right, subst) orelse break :blk null;
            if (bin.op == .Add or bin.op == .CheckedAdd) {
                if (l.term == null) break :blk AffineTerm{ .term = r.term, .offset = safeAdd(l.offset, r.offset) orelse break :blk null };
                if (r.term == null) break :blk AffineTerm{ .term = l.term, .offset = safeAdd(l.offset, r.offset) orelse break :blk null };
            } else if (bin.op == .Sub or bin.op == .CheckedSub) {
                if (r.term == null) break :blk AffineTerm{ .term = l.term, .offset = safeSub(l.offset, r.offset) orelse break :blk null };
            }
            break :blk null;
        },
        else => null,
    };
}

fn assumeAffineComparison(state: *FactState, op: ast.BinaryOp, l: AffineTerm, r: AffineTerm) std.mem.Allocator.Error!void {
    if (l.term == null and r.term == null) return;
    if (l.term != null and r.term == null) {
        const bound = safeSub(r.offset, l.offset) orelse return;
        try state.assumeVarVsConst(l.term.?, op, bound);
        return;
    }
    if (l.term == null and r.term != null) {
        const bound = safeSub(l.offset, r.offset) orelse return;
        const flipped: ast.BinaryOp = switch (op) {
            .Less => .Greater,
            .LessEq => .GreaterEq,
            .Greater => .Less,
            .GreaterEq => .LessEq,
            else => op,
        };
        try state.assumeVarVsConst(r.term.?, flipped, bound);
        return;
    }
    const u = l.term.?;
    const v = r.term.?;
    const delta = safeSub(r.offset, l.offset) orelse return;
    switch (op) {
        .LessEq => try state.addDiff(u, v, delta),
        .Less => if (safeSub(delta, 1)) |k| try state.addDiff(u, v, k),
        .GreaterEq => if (safeSub(0, delta)) |k| try state.addDiff(v, u, k),
        .Greater => if (safeSub(-1, delta)) |k| try state.addDiff(v, u, k),
        .Equal => {
            try state.addDiff(u, v, delta);
            if (safeSub(0, delta)) |k| try state.addDiff(v, u, k);
        },
        .NotEqual => if (delta == 0) try state.addNeq(u, v),
        else => {},
    }
}

fn hasParamNamed(fn_decl: *const ast.FnDecl, name: []const u8) bool {
    for (fn_decl.params) |p| {
        if (std.mem.eql(u8, p.name, name)) return true;
    }
    return false;
}

fn isSliceOrArrayType(type_name: []const u8) bool {
    const trimmed = std.mem.trim(u8, type_name, " \t");
    return std.mem.startsWith(u8, trimmed, "[");
}

fn parseFixedArrayLen(type_name: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, type_name, " \t");
    if (trimmed.len < 4 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return null;
    const inner = trimmed[1 .. trimmed.len - 1];
    const semi = std.mem.indexOfScalar(u8, inner, ';') orelse return null;
    const len_str = std.mem.trim(u8, inner[semi + 1 ..], " \t");
    return std.fmt.parseInt(usize, len_str, 10) catch null;
}

fn blockContainsBreak(block: *const ast.BlockStmt) bool {
    for (block.statements) |stmt| {
        switch (stmt) {
            .BreakStmt => return true,
            .BlockStmt => |b| if (blockContainsBreak(b)) return true,
            .IfStmt => |is| {
                if (blockContainsBreak(is.then_block)) return true;
                if (is.else_block) |eb| if (blockContainsBreak(eb)) return true;
            },
            else => {},
        }
    }
    return false;
}

fn collectAssignedVarsInBlock(block: *const ast.BlockStmt, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    for (block.statements) |stmt| {
        switch (stmt) {
            .BlockStmt => |b| try collectAssignedVarsInBlock(b, out),
            .IfStmt => |is| {
                try collectAssignedVarsInExpr(is.condition, out);
                try collectAssignedVarsInBlock(is.then_block, out);
                if (is.else_block) |eb| try collectAssignedVarsInBlock(eb, out);
            },
            .WhileStmt => |w| {
                try collectAssignedVarsInExpr(w.condition, out);
                try collectAssignedVarsInBlock(w.body, out);
            },
            .ForStmt => |f| {
                try collectAssignedVarsInBlock(f.body, out);
            },
            .ExprStmt => |e| try collectAssignedVarsInExpr(e, out),
            .LetDecl => |ld| {
                if (ld.value) |v| try collectAssignedVarsInExpr(v, out);
            },
            .ReturnStmt => |r| {
                if (r.value) |v| try collectAssignedVarsInExpr(v, out);
            },
            else => {},
        }
    }
}

fn collectAssignedVarsInExpr(expr: *const ast.Expr, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .AssignmentExpr => |a| {
            if (a.target.* == .Identifier) {
                try out.put(a.target.Identifier.name, {});
            }
            try collectAssignedVarsInExpr(a.value, out);
        },
        .BinaryExpr => |b| {
            try collectAssignedVarsInExpr(b.left, out);
            try collectAssignedVarsInExpr(b.right, out);
        },
        .UnaryExpr => |u| try collectAssignedVarsInExpr(u.operand, out),
        .CallExpr => |c| {
            for (c.args) |arg| try collectAssignedVarsInExpr(arg, out);
        },
        .BlockExpr => |be| {
            for (be.statements) |s| {
                switch (s) {
                    .ExprStmt => |e| try collectAssignedVarsInExpr(e, out),
                    .BlockStmt => |b| try collectAssignedVarsInBlock(b, out),
                    else => {},
                }
            }
        },
        else => {},
    }
}

/// Entry point: statically verify all contracts, callee preconditions, bounds,
/// division-by-zero checks, and checked-arithmetic overflow obligations in `program`.
pub fn verifyProgram(
    allocator: std.mem.Allocator,
    source_path: []const u8,
    program: *const ast.Program,
    options: VerifyOptions,
) !VerificationReport {
    var report = VerificationReport.init(allocator, source_path, options.only_prefix);
    errdefer report.deinit(allocator);

    var interner = KeyInterner.init(allocator);
    defer interner.deinit();

    var verifier = Verifier.init(allocator, &report, &interner, options);
    defer verifier.deinit();

    try verifier.indexFunctions(program);

    for (program.statements) |stmt| {
        switch (stmt) {
            .FnDecl => |fn_decl| try verifier.verifyFunction(fn_decl),
            .StructDecl => |sd| {
                for (sd.methods) |m| try verifier.verifyFunction(m);
            },
            .EnumDecl => |ed| {
                for (ed.methods) |m| try verifier.verifyFunction(m);
            },
            .ImplDecl => |id| {
                for (id.methods) |m| try verifier.verifyFunction(m);
            },
            .ExtendDecl => |ed| {
                for (ed.methods) |m| try verifier.verifyFunction(m);
            },
            else => {},
        }
    }

    return report;
}
