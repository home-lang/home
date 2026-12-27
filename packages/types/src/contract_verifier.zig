const std = @import("std");
const ast = @import("ast");
const overflow_detection = @import("overflow_detection.zig");

/// Diagnostic codes for static verification obligations (RFC 0002 Phase 2).
/// Reserves the HM91xx range alongside `home.sound`'s HM90xx rules.
pub const ObligationKind = enum {
    ensures,
    callee_requires,
    bounds,
    div_non_zero,
    overflow,

    pub fn code(self: ObligationKind) []const u8 {
        return switch (self) {
            .ensures => "HM9101",
            .callee_requires => "HM9102",
            .bounds => "HM9103",
            .div_non_zero => "HM9104",
            .overflow => "HM9105",
        };
    }

    pub fn label(self: ObligationKind) []const u8 {
        return switch (self) {
            .ensures => "ensures",
            .callee_requires => "callee_requires",
            .bounds => "bounds",
            .div_non_zero => "div_non_zero",
            .overflow => "overflow",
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
    /// Internal functions referenced as first-class values (function pointers
    /// or callbacks) where indirect callers cannot be statically audited.
    address_taken_functions: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) VerifiedChecks {
        return .{
            .div_non_zero_proved = std.AutoHashMap(*const ast.BinaryExpr, void).init(allocator),
            .overflow_free_proved = std.AutoHashMap(*const ast.BinaryExpr, void).init(allocator),
            .bounds_proved = std.AutoHashMap(*const ast.IndexExpr, void).init(allocator),
            .discharged_ensures = std.AutoHashMap(*const ast.Expr, void).init(allocator),
            .open_ensures = std.AutoHashMap(*const ast.Expr, void).init(allocator),
            .checked_call_requires_open = std.StringHashMap(usize).init(allocator),
            .checked_call_requires_discharged = std.StringHashMap(usize).init(allocator),
            .address_taken_functions = std.StringHashMap(void).init(allocator),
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
        self.address_taken_functions.deinit();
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

    pub fn init(allocator: std.mem.Allocator, source_path: []const u8, only_prefix: ?[]const u8) VerificationReport {
        return .{
            .source_path = source_path,
            .only_prefix = only_prefix,
            .obligations = std.ArrayList(Obligation).empty,
            .checks = VerifiedChecks.init(allocator),
        };
    }

    pub fn deinit(self: *VerificationReport, allocator: std.mem.Allocator) void {
        for (self.obligations.items) |*ob| ob.deinit(allocator);
        self.obligations.deinit(allocator);
        self.checks.deinit();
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
    pub const max_bound: i128 = std.math.maxInt(u64);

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
    var trimmed = std.mem.trim(u8, type_name, " \t");
    if (std.mem.startsWith(u8, trimmed, "mut ")) {
        trimmed = std.mem.trimStart(u8, trimmed["mut ".len..], " \t");
    } else if (std.mem.startsWith(u8, trimmed, "const ")) {
        trimmed = std.mem.trimStart(u8, trimmed["const ".len..], " \t");
    } else if (std.mem.startsWith(u8, trimmed, "readonly ")) {
        trimmed = std.mem.trimStart(u8, trimmed["readonly ".len..], " \t");
    }
    if (std.mem.eql(u8, trimmed, "usize")) return .{ .min = 0, .max = std.math.maxInt(u64) };
    if (std.mem.eql(u8, trimmed, "isize") or std.mem.eql(u8, trimmed, "int"))
        return .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
    if (trimmed.len >= 2 and (trimmed[0] == 'u' or trimmed[0] == 'i')) {
        const bits = std.fmt.parseInt(u8, trimmed[1..], 10) catch return null;
        if (bits >= 1 and bits <= 64) {
            if (trimmed[0] == 'u') {
                const max_v: i128 = (@as(i128, 1) << @as(u7, @intCast(bits))) - 1;
                return .{ .min = 0, .max = max_v };
            } else {
                const half: i128 = @as(i128, 1) << @as(u7, @intCast(bits - 1));
                return .{ .min = -half, .max = half - 1 };
            }
        }
    }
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
    /// Declared machine-type intervals for variables in scope.
    /// Restored across `havoc` because a typed variable cannot hold values outside its type.
    type_intervals: std.StringHashMap(Interval),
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
            .type_intervals = std.StringHashMap(Interval).init(allocator),
            .diffs = std.ArrayList(DiffBound).empty,
            .neqs = std.ArrayList(NeqPair).empty,
            .non_zero = std.StringHashMap(void).init(allocator),
            .non_null = std.StringHashMap(void).init(allocator),
            .unreachable_path = false,
        };
    }

    pub fn deinit(self: *FactState) void {
        self.intervals.deinit();
        self.type_intervals.deinit();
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
        var tiv_it = self.type_intervals.iterator();
        while (tiv_it.next()) |e| try copy.type_intervals.put(e.key_ptr.*, e.value_ptr.*);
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

        var new_tiv = std.StringHashMap(Interval).init(self.allocator);
        errdefer new_tiv.deinit();
        var tiv_it = self.type_intervals.iterator();
        while (tiv_it.next()) |e| {
            if (other.type_intervals.get(e.key_ptr.*)) |other_tiv| {
                try new_tiv.put(e.key_ptr.*, e.value_ptr.join(other_tiv));
            }
        }
        self.type_intervals.deinit();
        self.type_intervals = new_tiv;
    }

    pub fn setTypeInterval(self: *FactState, raw_key: []const u8, iv: Interval) std.mem.Allocator.Error!void {
        const key = try self.key_interner.intern(raw_key);
        try self.type_intervals.put(key, iv);
        try self.tightenInterval(key, iv);
    }

    pub fn clearTypeInterval(self: *FactState, var_name: []const u8) void {
        _ = self.type_intervals.remove(var_name);
    }

    /// Soundly remove every fact referencing `var_name` (on reassignment or loop modification),
    /// preserving only the variable's declared machine-type interval.
    pub fn havoc(self: *FactState, var_name: []const u8) void {
        _ = self.intervals.remove(var_name);
        _ = self.non_zero.remove(var_name);
        _ = self.non_null.remove(var_name);

        // Also forget any derived property like `<var_name>.len` across
        // intervals, non_zero, and non_null when the owning variable is reassigned.
        var keys_to_remove = std.ArrayList([]const u8).empty;
        defer keys_to_remove.deinit(self.allocator);
        var it = self.intervals.iterator();
        while (it.next()) |e| {
            if (isOwnedByVar(e.key_ptr.*, var_name)) {
                keys_to_remove.append(self.allocator, e.key_ptr.*) catch {};
            }
        }
        for (keys_to_remove.items) |k| _ = self.intervals.remove(k);

        keys_to_remove.clearRetainingCapacity();
        var nz_it = self.non_zero.keyIterator();
        while (nz_it.next()) |k| {
            if (isOwnedByVar(k.*, var_name)) {
                keys_to_remove.append(self.allocator, k.*) catch {};
            }
        }
        for (keys_to_remove.items) |k| _ = self.non_zero.remove(k);

        keys_to_remove.clearRetainingCapacity();
        var nn_it = self.non_null.keyIterator();
        while (nn_it.next()) |k| {
            if (isOwnedByVar(k.*, var_name)) {
                keys_to_remove.append(self.allocator, k.*) catch {};
            }
        }
        for (keys_to_remove.items) |k| _ = self.non_null.remove(k);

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

        if (self.type_intervals.getEntry(var_name)) |entry| {
            self.intervals.put(entry.key_ptr.*, entry.value_ptr.*) catch {};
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
                    // For wrapping `.Add`, only emit an affine term if the
                    // machine type width is known and mathematical addition
                    // cannot wrap outside `[type_iv.min, type_iv.max]`.
                    if (bin.op == .Add) {
                        const type_iv = self.inferExprTypeInterval(expr) orelse return null;
                        const l_iv = (try self.evalInterval(bin.left)) orelse return null;
                        const r_iv = (try self.evalInterval(bin.right)) orelse return null;
                        const lo = safeAdd(l_iv.min, r_iv.min) orelse return null;
                        const hi = safeAdd(l_iv.max, r_iv.max) orelse return null;
                        if (lo < type_iv.min or hi > type_iv.max) return null;
                    }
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
                    if (bin.op == .Sub) {
                        const type_iv = self.inferExprTypeInterval(expr) orelse return null;
                        const l_iv = (try self.evalInterval(bin.left)) orelse return null;
                        const r_iv = (try self.evalInterval(bin.right)) orelse return null;
                        const lo = safeSub(l_iv.min, r_iv.max) orelse return null;
                        const hi = safeSub(l_iv.max, r_iv.min) orelse return null;
                        if (lo < type_iv.min or hi > type_iv.max) return null;
                    }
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
            .TypeCastExpr => |tc| {
                // Value-preserving cast (inner interval fits strictly inside target type).
                if (intervalForTypeName(tc.target_type)) |target_iv| {
                    if (try self.evalInterval(tc.value)) |inner_iv| {
                        if (inner_iv.min >= target_iv.min and inner_iv.max <= target_iv.max) {
                            return self.toAffineTerm(tc.value);
                        }
                    }
                }
                return null;
            },
            .ReflectExpr => |re| {
                if (re.kind == .As or re.kind == .IntCast) {
                    if (re.target_type) |tt| {
                        if (intervalForTypeName(tt)) |target_iv| {
                            if (try self.evalInterval(re.target)) |inner_iv| {
                                if (inner_iv.min >= target_iv.min and inner_iv.max <= target_iv.max) {
                                    return self.toAffineTerm(re.target);
                                }
                            }
                        }
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    fn inferExprTypeInterval(self: *const FactState, expr: *const ast.Expr) ?Interval {
        return switch (expr.*) {
            .Identifier => |id| self.type_intervals.get(id.name),
            .MemberExpr => |mem| if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len"))
                Interval{ .min = 0, .max = std.math.maxInt(u64) }
            else
                null,
            .CallExpr => |call| blk: {
                if (call.args.len == 0 and call.callee.* == .MemberExpr) {
                    const mem = call.callee.MemberExpr;
                    if (mem.object.* == .Identifier and std.mem.eql(u8, mem.member, "len")) {
                        break :blk Interval{ .min = 0, .max = std.math.maxInt(u64) };
                    }
                }
                break :blk null;
            },
            .TypeCastExpr => |tc| intervalForTypeName(tc.target_type),
            .ReflectExpr => |re| switch (re.kind) {
                .As, .Truncate, .IntCast => if (re.target_type) |tt| intervalForTypeName(tt) else null,
                else => null,
            },
            .UnaryExpr => |u| self.inferExprTypeInterval(u.operand),
            .BinaryExpr => |b| blk: {
                if (b.left.* == .IntegerLiteral and b.right.* == .IntegerLiteral) {
                    break :blk Interval{ .min = std.math.minInt(i128), .max = std.math.maxInt(i128) };
                }
                const lt = self.inferExprTypeInterval(b.left);
                const rt = self.inferExprTypeInterval(b.right);
                if (lt != null and rt != null) {
                    if (lt.?.min == rt.?.min and lt.?.max == rt.?.max) break :blk lt;
                    break :blk null;
                }
                if (lt != null and b.right.* == .IntegerLiteral) break :blk lt;
                if (rt != null and b.left.* == .IntegerLiteral) break :blk rt;
                break :blk null;
            },
            else => null,
        };
    }

    /// Guard wrapping binary arithmetic (`.Add`, `.Sub`, `.Mul`): only return the
    /// mathematical interval when the expression's machine type width is known and
    /// the mathematical result stays strictly within `[type.min, type.max]`.
    fn guardWrappingResult(self: *const FactState, expr: *const ast.Expr, math_iv: Interval) ?Interval {
        const type_iv = self.inferExprTypeInterval(expr) orelse return null;
        if (math_iv.min >= type_iv.min and math_iv.max <= type_iv.max) {
            return math_iv;
        }
        // Expression may wrap around its machine type; fail closed to the full
        // machine range (or null for unbounded i128) instead of returning an
        // out-of-range mathematical interval like [256, 256] for u8.
        if (type_iv.min == std.math.minInt(i128) and type_iv.max == std.math.maxInt(i128)) {
            return null;
        }
        return type_iv;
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
            .TypeCastExpr => |tc| {
                if (intervalForTypeName(tc.target_type)) |target_iv| {
                    if (try self.evalInterval(tc.value)) |inner_iv| {
                        if (inner_iv.min >= target_iv.min and inner_iv.max <= target_iv.max) {
                            return inner_iv;
                        }
                    }
                    return target_iv;
                }
                return null;
            },
            .ReflectExpr => |re| {
                switch (re.kind) {
                    .As, .Truncate, .IntCast => {
                        if (re.target_type) |tt| {
                            if (intervalForTypeName(tt)) |target_iv| {
                                if (try self.evalInterval(re.target)) |inner_iv| {
                                    if (inner_iv.min >= target_iv.min and inner_iv.max <= target_iv.max) {
                                        return inner_iv;
                                    }
                                }
                                return target_iv;
                            }
                        }
                        return null;
                    },
                    .Min => {
                        const second = re.second_arg orelse return null;
                        const a = (try self.evalInterval(re.target)) orelse return null;
                        const b = (try self.evalInterval(second)) orelse return null;
                        return Interval{ .min = @min(a.min, b.min), .max = @min(a.max, b.max) };
                    },
                    .Max => {
                        const second = re.second_arg orelse return null;
                        const a = (try self.evalInterval(re.target)) orelse return null;
                        const b = (try self.evalInterval(second)) orelse return null;
                        return Interval{ .min = @max(a.min, b.min), .max = @max(a.max, b.max) };
                    },
                    .Abs => {
                        const a = (try self.evalInterval(re.target)) orelse return null;
                        if (a.min >= 0) return a;
                        if (a.max <= 0) {
                            return Interval{
                                .min = safeSub(0, a.max) orelse return null,
                                .max = safeSub(0, a.min) orelse return null,
                            };
                        }
                        const hi_neg = safeSub(0, a.min) orelse return null;
                        return Interval{ .min = 0, .max = @max(hi_neg, a.max) };
                    },
                    else => return null,
                }
            },
            .UnaryExpr => |un| {
                if (un.op == .Neg) {
                    const inner = (try self.evalInterval(un.operand)) orelse return null;
                    const lo = safeSub(0, inner.max) orelse return null;
                    const hi = safeSub(0, inner.min) orelse return null;
                    const math_iv = Interval{ .min = lo, .max = hi };
                    if (un.operand.* == .IntegerLiteral) return math_iv;
                    return self.guardWrappingResult(expr, math_iv);
                }
                return null;
            },
            .BinaryExpr => |bin| {
                const l_opt = try self.evalInterval(bin.left);
                const r_opt = try self.evalInterval(bin.right);
                if (bin.op == .BitAnd) {
                    if (l_opt != null and l_opt.?.min >= 0 and r_opt != null and r_opt.?.min >= 0) {
                        return .{ .min = 0, .max = @min(l_opt.?.max, r_opt.?.max) };
                    }
                    if (r_opt != null and r_opt.?.min >= 0) {
                        return .{ .min = 0, .max = r_opt.?.max };
                    }
                    if (l_opt != null and l_opt.?.min >= 0) {
                        return .{ .min = 0, .max = l_opt.?.max };
                    }
                    return null;
                }
                const l = l_opt orelse return null;
                const r = r_opt orelse return null;
                return switch (bin.op) {
                    .CheckedAdd => .{
                        .min = safeAdd(l.min, r.min) orelse return null,
                        .max = safeAdd(l.max, r.max) orelse return null,
                    },
                    .Add => blk: {
                        const math_iv = Interval{
                            .min = safeAdd(l.min, r.min) orelse break :blk null,
                            .max = safeAdd(l.max, r.max) orelse break :blk null,
                        };
                        break :blk self.guardWrappingResult(expr, math_iv);
                    },
                    .CheckedSub => .{
                        .min = safeSub(l.min, r.max) orelse return null,
                        .max = safeSub(l.max, r.min) orelse return null,
                    },
                    .Sub => blk: {
                        const math_iv = Interval{
                            .min = safeSub(l.min, r.max) orelse break :blk null,
                            .max = safeSub(l.max, r.min) orelse break :blk null,
                        };
                        break :blk self.guardWrappingResult(expr, math_iv);
                    },
                    .CheckedMul => blk: {
                        const p1 = safeMul(l.min, r.min) orelse return null;
                        const p2 = safeMul(l.min, r.max) orelse return null;
                        const p3 = safeMul(l.max, r.min) orelse return null;
                        const p4 = safeMul(l.max, r.max) orelse return null;
                        break :blk .{
                            .min = @min(@min(p1, p2), @min(p3, p4)),
                            .max = @max(@max(p1, p2), @max(p3, p4)),
                        };
                    },
                    .Mul => blk: {
                        const p1 = safeMul(l.min, r.min) orelse break :blk null;
                        const p2 = safeMul(l.min, r.max) orelse break :blk null;
                        const p3 = safeMul(l.max, r.min) orelse break :blk null;
                        const p4 = safeMul(l.max, r.max) orelse break :blk null;
                        const math_iv = Interval{
                            .min = @min(@min(p1, p2), @min(p3, p4)),
                            .max = @max(@max(p1, p2), @max(p3, p4)),
                        };
                        break :blk self.guardWrappingResult(expr, math_iv);
                    },
                    .Div, .IntDiv, .CheckedDiv => blk: {
                        if (l.min >= 0 and r.min >= 1) {
                            break :blk .{
                                .min = @divTrunc(l.min, r.max),
                                .max = @divTrunc(l.max, r.min),
                            };
                        }
                        break :blk null;
                    },
                    .Mod => blk: {
                        if (l.min >= 0 and r.min >= 1) {
                            const r_m1 = safeSub(r.max, 1) orelse break :blk null;
                            break :blk .{
                                .min = 0,
                                .max = @min(l.max, r_m1),
                            };
                        }
                        break :blk null;
                    },
                    .RightShift => blk: {
                        if (l.min >= 0 and r.min >= 0 and r.max < 64) {
                            const sh_lo: u7 = @intCast(r.min);
                            const sh_hi: u7 = @intCast(r.max);
                            break :blk .{
                                .min = l.min >> sh_hi,
                                .max = l.max >> sh_lo,
                            };
                        }
                        break :blk null;
                    },
                    .LeftShift => blk: {
                        if (l.min >= 0 and r.min >= 0 and r.max <= 60 and l.max <= (@as(i128, 1) << 62)) {
                            const sh_lo: u7 = @intCast(r.min);
                            const sh_hi: u7 = @intCast(r.max);
                            const factor_hi = @as(i128, 1) << sh_hi;
                            const max_v = safeMul(l.max, factor_hi) orelse break :blk null;
                            const math_iv = Interval{
                                .min = l.min << sh_lo,
                                .max = max_v,
                            };
                            break :blk self.guardWrappingResult(expr, math_iv);
                        }
                        break :blk null;
                    },
                    .BitOr => blk: {
                        if (l.min >= 0 and r.min >= 0) {
                            const hi = safeAdd(l.max, r.max) orelse Interval.max_bound;
                            break :blk .{
                                .min = @max(l.min, r.min),
                                .max = hi,
                            };
                        }
                        break :blk null;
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

        // Floating-point zero guards: `x != 0.0`, `x > 0.0`, `x < 0.0` (and symmetric).
        if (op == .NotEqual or op == .Greater or op == .Less) {
            if (left.* == .Identifier and right.* == .FloatLiteral and right.FloatLiteral.value == 0.0) {
                try self.addNonZero(left.Identifier.name);
                return;
            }
            if (right.* == .Identifier and left.* == .FloatLiteral and left.FloatLiteral.value == 0.0) {
                try self.addNonZero(right.Identifier.name);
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
        switch (expr.*) {
            .FloatLiteral => |fl| return fl.value != 0.0,
            .UnaryExpr => |un| {
                if (un.op == .Neg and un.operand.* == .FloatLiteral) {
                    return un.operand.FloatLiteral.value != 0.0;
                }
            },
            else => {},
        }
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
    /// Methods indexed by name; `null` marks an ambiguous method name defined
    /// on multiple types so distinct types never collide or cross-discharge.
    methods: std.StringHashMap(?*const ast.FnDecl),
    /// Immutable top-level `const` integer definitions (`const N: u32 = 64`).
    const_ints: std.StringHashMap(i128),
    /// Module-level fixed-size array lengths (`var arr: [64]u8`, `var arr: [T; 64]`).
    global_array_lens: std.StringHashMap(usize),
    /// Module-level scalar variable declared machine-type intervals.
    global_type_intervals: std.StringHashMap(Interval),
    /// Module-level mutable scalar variable names (havoced across function calls).
    mutable_globals: std.StringHashMap(void),
    /// Parameter & local variable names in the current function (shadow globals).
    local_names: std.StringHashMap(void),
    /// Variables whose address or mutable borrow was taken anywhere in the current function.
    address_taken_vars: std.StringHashMap(void),
    options: VerifyOptions,
    current_fn: ?*const ast.FnDecl = null,
    /// Tracks statically known fixed array lengths (from `[a, b, c]` literals)
    /// or type annotations (`[T; N]` / `[N]T`) per variable in the current function.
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
            .methods = std.StringHashMap(?*const ast.FnDecl).init(allocator),
            .const_ints = std.StringHashMap(i128).init(allocator),
            .global_array_lens = std.StringHashMap(usize).init(allocator),
            .global_type_intervals = std.StringHashMap(Interval).init(allocator),
            .mutable_globals = std.StringHashMap(void).init(allocator),
            .local_names = std.StringHashMap(void).init(allocator),
            .address_taken_vars = std.StringHashMap(void).init(allocator),
            .options = options,
            .known_array_lens = std.StringHashMap(usize).init(allocator),
        };
    }

    fn deinit(self: *Verifier) void {
        self.functions.deinit();
        self.methods.deinit();
        self.const_ints.deinit();
        self.global_array_lens.deinit();
        self.global_type_intervals.deinit();
        self.mutable_globals.deinit();
        self.local_names.deinit();
        self.address_taken_vars.deinit();
        self.known_array_lens.deinit();
    }

    fn indexTopLevelDecls(self: *Verifier, program: *const ast.Program) std.mem.Allocator.Error!void {
        for (program.statements) |stmt| {
            switch (stmt) {
                .LetDecl => |decl| {
                    if (!decl.is_mutable) {
                        if (decl.value) |val| {
                            if (evalConstIntExpr(val, &self.const_ints)) |cval| {
                                try self.const_ints.put(decl.name, cval);
                            }
                        }
                    } else {
                        try self.mutable_globals.put(decl.name, {});
                    }
                    if (decl.type_name) |tn| {
                        if (parseFixedArrayLen(tn, &self.const_ints)) |arr_len| {
                            try self.global_array_lens.put(decl.name, arr_len);
                        } else if (intervalForTypeName(tn)) |iv| {
                            try self.global_type_intervals.put(decl.name, iv);
                        }
                    } else if (decl.value) |val| {
                        if (val.* == .ArrayLiteral) {
                            try self.global_array_lens.put(decl.name, val.ArrayLiteral.elements.len);
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn registerMethod(self: *Verifier, m: *const ast.FnDecl) std.mem.Allocator.Error!void {
        const gop = try self.methods.getOrPut(m.name);
        if (gop.found_existing) {
            // Multiple types define a method with this name: mark ambiguous so
            // receiver-untyped lookup cannot cross-discharge or mis-check contracts.
            gop.value_ptr.* = null;
        } else {
            gop.value_ptr.* = m;
        }
    }

    fn indexFunctions(self: *Verifier, program: *const ast.Program) std.mem.Allocator.Error!void {
        for (program.statements) |stmt| {
            switch (stmt) {
                .FnDecl => |fn_decl| try self.functions.put(fn_decl.name, fn_decl),
                .StructDecl => |sd| {
                    for (sd.methods) |m| try self.registerMethod(m);
                },
                .EnumDecl => |ed| {
                    for (ed.methods) |m| try self.registerMethod(m);
                },
                .ImplDecl => |id| {
                    for (id.methods) |m| try self.registerMethod(m);
                },
                .ExtendDecl => |ed| {
                    for (ed.methods) |m| try self.registerMethod(m);
                },
                else => {},
            }
        }
    }

    fn isNeverCall(self: *const Verifier, expr: *const ast.Expr) bool {
        if (expr.* != .CallExpr) return false;
        const call = expr.CallExpr;
        if (call.callee.* == .Identifier) {
            const name = call.callee.Identifier.name;
            if (self.functions.get(name)) |fn_decl| {
                if (fn_decl.return_type) |rt| {
                    return std.mem.eql(u8, rt, "never") or std.mem.eql(u8, rt, "noreturn");
                }
                return false;
            }
            return std.mem.eql(u8, name, "panic");
        }
        return false;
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
        self.local_names.clearRetainingCapacity();
        self.address_taken_vars.clearRetainingCapacity();
        try collectAddressTakenVarsInBlock(fn_decl.body, &self.address_taken_vars);

        var state = FactState.init(self.allocator, self.interner);
        defer state.deinit();

        // Seed module-level immutable constants, fixed array lengths, and scalar types
        // (skipping any identifier shadowed by a function parameter).
        var ci_it = self.const_ints.iterator();
        while (ci_it.next()) |e| {
            if (!hasParamNamed(fn_decl, e.key_ptr.*)) {
                try state.setTypeInterval(e.key_ptr.*, Interval.fromConst(e.value_ptr.*));
            }
        }
        var ga_it = self.global_array_lens.iterator();
        while (ga_it.next()) |e| {
            if (!hasParamNamed(fn_decl, e.key_ptr.*)) {
                const len_key = try self.interner.internLen(e.key_ptr.*);
                try state.tightenInterval(len_key, Interval.fromConst(e.value_ptr.*));
                try self.known_array_lens.put(e.key_ptr.*, e.value_ptr.*);
            }
        }
        var gt_it = self.global_type_intervals.iterator();
        while (gt_it.next()) |e| {
            if (!hasParamNamed(fn_decl, e.key_ptr.*)) {
                try state.setTypeInterval(e.key_ptr.*, e.value_ptr.*);
            }
        }

        // Seed parameter intervals from declared machine/integer types.
        for (fn_decl.params) |param| {
            try self.local_names.put(param.name, {});
            if (intervalForTypeName(param.type_name)) |iv| {
                try state.setTypeInterval(param.name, iv);
            }
            if (parseFixedArrayLen(param.type_name, &self.const_ints)) |arr_len| {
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

        const flow = try self.verifyBlock(fn_decl.body, &state, null);
        if (flow != .returned and fn_decl.ensures_clauses.len > 0) {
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

    const FlowOutcome = enum { normal, broke, continued, returned };

    fn mergeBreakState(break_join: ?*?FactState, state: *const FactState) std.mem.Allocator.Error!void {
        const slot = break_join orelse return;
        if (state.unreachable_path) return;
        if (slot.*) |*existing| {
            try existing.joinWith(state);
        } else {
            slot.* = try state.clone();
        }
    }

    fn havocAddressTakenVars(self: *const Verifier, state: *FactState) void {
        var at_it = self.address_taken_vars.keyIterator();
        while (at_it.next()) |k| {
            state.havoc(k.*);
        }
    }

    fn verifyBlock(
        self: *Verifier,
        block: *const ast.BlockStmt,
        state: *FactState,
        break_join: ?*?FactState,
    ) std.mem.Allocator.Error!FlowOutcome {
        var saved_locals = try self.local_names.clone();
        defer {
            // Remove block-scoped locals that were introduced inside this block
            // so outer mutable-global havocs are never permanently suppressed.
            var to_remove = std.ArrayList([]const u8).empty;
            defer to_remove.deinit(self.allocator);
            var cur_it = self.local_names.keyIterator();
            while (cur_it.next()) |k| {
                if (!saved_locals.contains(k.*)) {
                    to_remove.append(self.allocator, k.*) catch {};
                }
            }
            for (to_remove.items) |k| {
                _ = self.local_names.remove(k);
            }
            saved_locals.deinit();
        }
        for (block.statements) |stmt| {
            if (state.unreachable_path) return .returned;
            const out = try self.verifyStmt(stmt, state, break_join);
            if (out != .normal) return out;
        }
        return .normal;
    }

    /// Soundly models normal fallthrough, `break`, `continue`, and function `return`.
    fn verifyStmt(
        self: *Verifier,
        stmt: ast.Stmt,
        state: *FactState,
        break_join: ?*?FactState,
    ) std.mem.Allocator.Error!FlowOutcome {
        switch (stmt) {
            .BlockStmt => |b| return self.verifyBlock(b, state, break_join),
            .LetDecl => |decl| {
                if (decl.value) |val| {
                    try self.verifyExpr(val, state);
                    try self.bindVariableFact(decl.name, decl.type_name, val, state);
                } else {
                    try self.local_names.put(decl.name, {});
                    state.clearTypeInterval(decl.name);
                    state.havoc(decl.name);
                    if (decl.type_name) |tn| {
                        if (intervalForTypeName(tn)) |iv| {
                            try state.setTypeInterval(decl.name, iv);
                        }
                        if (parseFixedArrayLen(tn, &self.const_ints)) |arr_len| {
                            const len_key = try self.interner.internLen(decl.name);
                            try state.tightenInterval(len_key, Interval.fromConst(arr_len));
                            try self.known_array_lens.put(decl.name, arr_len);
                        } else if (isSliceOrArrayType(tn)) {
                            const len_key = try self.interner.internLen(decl.name);
                            try state.tightenInterval(len_key, .{ .min = 0, .max = std.math.maxInt(u64) });
                        }
                    }
                }
                return .normal;
            },
            .ExprStmt => |expr| {
                try self.verifyExpr(expr, state);
                return if (self.isNeverCall(expr)) .returned else .normal;
            },
            .AssertStmt => |a| {
                try self.verifyExpr(a.condition, state);
                try state.assumeCondition(a.condition, false);
                return .normal;
            },
            .BreakStmt => {
                try mergeBreakState(break_join, state);
                return .broke;
            },
            .ContinueStmt => return .continued,
            .ReturnStmt => |ret| {
                if (ret.value) |val| {
                    try self.verifyExpr(val, state);
                }
                if (self.current_fn) |fn_decl| {
                    if (fn_decl.ensures_clauses.len > 0) {
                        try self.checkEnsuresAtReturn(fn_decl, ret.value, state, ret.node.loc);
                    }
                }
                return .returned;
            },
            .IfStmt => |if_stmt| {
                try self.verifyExpr(if_stmt.condition, state);

                var then_state = try state.clone();
                defer then_state.deinit();
                try then_state.assumeCondition(if_stmt.condition, false);
                const then_out = try self.verifyBlock(if_stmt.then_block, &then_state, break_join);

                var else_state = try state.clone();
                defer else_state.deinit();
                try else_state.assumeCondition(if_stmt.condition, true);
                const else_out: FlowOutcome = if (if_stmt.else_block) |eb|
                    try self.verifyBlock(eb, &else_state, break_join)
                else
                    .normal;

                if (then_out != .normal and else_out != .normal) {
                    if (then_out == .returned and else_out == .returned) {
                        state.unreachable_path = true;
                        return .returned;
                    }
                    if (then_out == .broke or else_out == .broke) return .broke;
                    return .continued;
                }
                if (then_out != .normal and else_out == .normal) {
                    state.deinit();
                    state.* = try else_state.clone();
                    return .normal;
                }
                if (then_out == .normal and else_out != .normal) {
                    state.deinit();
                    state.* = try then_state.clone();
                    return .normal;
                }
                try then_state.joinWith(&else_state);
                state.deinit();
                state.* = try then_state.clone();
                return .normal;
            },
            .WhileStmt => |w| {
                // Save pre-loop intervals of variables modified in the loop (including continue_expr!).
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(w.body, &modified);
                if (w.continue_expr) |ce| try collectAssignedVarsInExpr(ce, &modified);

                var pre_intervals = std.StringHashMap(Interval).init(self.allocator);
                defer pre_intervals.deinit();
                {
                    var pre_it = modified.iterator();
                    while (pre_it.next()) |e| {
                        if (state.intervals.get(e.key_ptr.*)) |iv| {
                            try pre_intervals.put(e.key_ptr.*, iv);
                        }
                    }
                }

                // Soundly havoc every variable mutated inside the loop and any
                // address-taken local before checking the condition and loop body.
                var it = modified.iterator();
                while (it.next()) |e| state.havoc(e.key_ptr.*);
                self.havocAddressTakenVars(state);

                // If the loop condition, continue_expr, or body contains a call, havoc non-shadowed mutable globals.
                const has_cont_call = if (w.continue_expr) |ce| exprHasCall(ce) else false;
                if (exprHasCall(w.condition) or has_cont_call or blockHasCall(w.body)) {
                    var mg_it = self.mutable_globals.iterator();
                    while (mg_it.next()) |e| {
                        const gname = e.key_ptr.*;
                        if (!self.local_names.contains(gname) and !self.global_array_lens.contains(gname)) {
                            state.havoc(gname);
                        }
                    }
                }

                // Sound inductive invariant synthesis (skip when continue_expr also mutates the variable
                // or the variable's address/mutable-borrow was taken anywhere in the function).
                {
                    var inv_it = pre_intervals.iterator();
                    while (inv_it.next()) |e| {
                        const vname = e.key_ptr.*;
                        if (self.mutable_globals.contains(vname) and !self.local_names.contains(vname)) continue;
                        if (self.address_taken_vars.contains(vname) or varAddressTakenInBlock(w.body, vname)) continue;
                        if (w.continue_expr != null) continue;
                        if (try computeInductiveLoopInterval(w.body, vname, e.value_ptr.*, state)) |inv_iv| {
                            try state.tightenInterval(vname, inv_iv);
                        }
                    }
                }

                try self.verifyExpr(w.condition, state);

                var body_state = try state.clone();
                defer body_state.deinit();
                try body_state.assumeCondition(w.condition, false);
                var loop_breaks: ?FactState = null;
                defer if (loop_breaks) |*lb| lb.deinit();
                _ = try self.verifyBlock(w.body, &body_state, &loop_breaks);
                if (w.continue_expr) |ce| try self.verifyExpr(ce, &body_state);

                // Post-loop state: modified variables remain havoced (retaining
                // any sound inductive interval proved above).
                var post_ivs = std.StringHashMap(Interval).init(self.allocator);
                defer post_ivs.deinit();
                {
                    var it2 = modified.iterator();
                    while (it2.next()) |e| {
                        if (state.intervals.get(e.key_ptr.*)) |iv| {
                            try post_ivs.put(e.key_ptr.*, iv);
                        }
                        state.havoc(e.key_ptr.*);
                    }
                    var pi_it = post_ivs.iterator();
                    while (pi_it.next()) |e| {
                        try state.tightenInterval(e.key_ptr.*, e.value_ptr.*);
                    }
                }
                return .normal;
            },
            .ForStmt => |f| {
                try self.verifyExpr(f.iterable, state);
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(f.body, &modified);
                var it = modified.iterator();
                while (it.next()) |e| state.havoc(e.key_ptr.*);
                self.havocAddressTakenVars(state);

                if (blockHasCall(f.body)) {
                    var mg_it = self.mutable_globals.iterator();
                    while (mg_it.next()) |e| {
                        const gname = e.key_ptr.*;
                        if (!self.local_names.contains(gname) and !self.global_array_lens.contains(gname)) {
                            state.havoc(gname);
                        }
                    }
                }

                var body_state = try state.clone();
                defer body_state.deinit();
                // If iterating over `lo..hi` or `lo..=hi`, seed loop variable bounds
                // only according to the proven step direction! A negative step counts
                // down (`end < v <= start`), and an unknown step leaves `v` havoced so
                // countdown loops are never falsely marked unreachable.
                if (f.iterable.* == .RangeExpr) {
                    const range = f.iterable.RangeExpr;
                    if (f.iterator.len > 0) {
                        const v = f.iterator;
                        body_state.havoc(v);
                        const StepDir = enum { positive, negative, unknown };
                        const step_dir: StepDir = if (range.step) |step_expr| blk: {
                            const siv = (try state.evalInterval(step_expr)) orelse break :blk .unknown;
                            if (siv.min > 0) break :blk .positive;
                            if (siv.max < 0) break :blk .negative;
                            break :blk .unknown;
                        } else .positive;

                        switch (step_dir) {
                            .positive => {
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
                            },
                            .negative => {
                                // Countdown: `end <= v <= start` (inclusive) or `end < v <= start` (exclusive).
                                if (try state.toAffineTerm(range.start)) |st| {
                                    if (st.term == null) {
                                        try body_state.tightenInterval(v, .{ .min = Interval.min_bound, .max = st.offset });
                                    } else {
                                        try body_state.addDiff(v, st.term.?, st.offset);
                                    }
                                }
                                if (try state.toAffineTerm(range.end)) |en| {
                                    if (en.term == null) {
                                        const lo = if (range.inclusive) en.offset else (safeAdd(en.offset, 1) orelse en.offset);
                                        try body_state.tightenInterval(v, .{ .min = lo, .max = Interval.max_bound });
                                    } else {
                                        const k = if (range.inclusive) en.offset else (safeAdd(en.offset, 1) orelse en.offset);
                                        const neg = safeSub(0, k) orelse 0;
                                        try body_state.addDiff(en.term.?, v, neg);
                                    }
                                }
                            },
                            .unknown => {},
                        }
                    }
                }
                var loop_breaks: ?FactState = null;
                defer if (loop_breaks) |*lb| lb.deinit();
                _ = try self.verifyBlock(f.body, &body_state, &loop_breaks);
                return .normal;
            },
            .DoWhileStmt => |dw| {
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(dw.body, &modified);
                try collectAssignedVarsInExpr(dw.condition, &modified);

                var it = modified.iterator();
                while (it.next()) |e| state.havoc(e.key_ptr.*);
                self.havocAddressTakenVars(state);

                if (blockHasCall(dw.body) or exprHasCall(dw.condition)) {
                    var mg_it = self.mutable_globals.iterator();
                    while (mg_it.next()) |e| {
                        const gname = e.key_ptr.*;
                        if (!self.local_names.contains(gname) and !self.global_array_lens.contains(gname)) {
                            state.havoc(gname);
                        }
                    }
                }

                var body_state = try state.clone();
                defer body_state.deinit();
                var loop_breaks: ?FactState = null;
                defer if (loop_breaks) |*lb| lb.deinit();
                _ = try self.verifyBlock(dw.body, &body_state, &loop_breaks);
                try self.verifyExpr(dw.condition, &body_state);

                var it2 = modified.iterator();
                while (it2.next()) |e| state.havoc(e.key_ptr.*);
                return .normal;
            },
            .SwitchStmt => |sw| {
                try self.verifyExpr(sw.value, state);

                var has_default = false;
                var all_return = true;
                var joined: ?FactState = null;
                defer if (joined) |*j| j.deinit();

                for (sw.cases) |case_clause| {
                    if (case_clause.is_default) has_default = true;
                    var case_state = try state.clone();
                    defer case_state.deinit();

                    for (case_clause.patterns) |pat| {
                        try self.verifyExpr(pat, &case_state);
                    }
                    // When a single non-default pattern matches, assume `sw.value == pat`.
                    if (!case_clause.is_default and case_clause.patterns.len == 1) {
                        try case_state.assumeComparison(.Equal, sw.value, case_clause.patterns[0]);
                    }

                    var case_breaks: ?FactState = null;
                    defer if (case_breaks) |*cb| cb.deinit();
                    var case_out: FlowOutcome = .normal;
                    for (case_clause.body) |body_stmt| {
                        if (case_state.unreachable_path) {
                            case_out = .returned;
                            break;
                        }
                        const st_out = try self.verifyStmt(body_stmt, &case_state, &case_breaks);
                        if (st_out != .normal) {
                            case_out = st_out;
                            break;
                        }
                    }

                    // Any `break` inside the switch case exits the switch normally (NOT function return!).
                    if (case_breaks) |*cb| {
                        all_return = false;
                        if (joined) |*j| {
                            try j.joinWith(cb);
                        } else {
                            joined = try cb.clone();
                        }
                    }
                    if (case_out == .normal) {
                        all_return = false;
                        if (joined) |*j| {
                            try j.joinWith(&case_state);
                        } else {
                            joined = try case_state.clone();
                        }
                    } else if (case_out == .continued) {
                        all_return = false;
                    }
                }

                if (!has_default) {
                    all_return = false;
                    if (joined) |*j| {
                        try j.joinWith(state);
                    } else {
                        joined = try state.clone();
                    }
                }

                if (all_return and has_default) {
                    state.unreachable_path = true;
                    return .returned;
                }
                if (joined) |*j| {
                    state.deinit();
                    state.* = try j.clone();
                }
                return .normal;
            },
            .IfLetStmt => |il| {
                try self.verifyExpr(il.value, state);

                var then_state = try state.clone();
                defer then_state.deinit();
                if (il.binding) |bname| {
                    then_state.havoc(bname);
                }
                const then_out = try self.verifyBlock(il.then_block, &then_state, break_join);

                var else_state = try state.clone();
                defer else_state.deinit();
                const else_out: FlowOutcome = if (il.else_block) |eb|
                    try self.verifyBlock(eb, &else_state, break_join)
                else
                    .normal;

                if (then_out != .normal and else_out != .normal) {
                    if (then_out == .returned and else_out == .returned) {
                        state.unreachable_path = true;
                        return .returned;
                    }
                    if (then_out == .broke or else_out == .broke) return .broke;
                    return .continued;
                }
                if (then_out != .normal and else_out == .normal) {
                    state.deinit();
                    state.* = try else_state.clone();
                    return .normal;
                }
                if (then_out == .normal and else_out != .normal) {
                    state.deinit();
                    state.* = try then_state.clone();
                    return .normal;
                }
                try then_state.joinWith(&else_state);
                state.deinit();
                state.* = try then_state.clone();
                return .normal;
            },
            .DeferStmt => |d| {
                try self.verifyExpr(d.body, state);
                return .normal;
            },
            .TryStmt => |ts| {
                var modified = std.StringHashMap(void).init(self.allocator);
                defer modified.deinit();
                try collectAssignedVarsInBlock(ts.try_block, &modified);
                for (ts.catch_clauses) |cc| try collectAssignedVarsInBlock(cc.body, &modified);
                if (ts.finally_block) |fb| try collectAssignedVarsInBlock(fb, &modified);

                var try_state = try state.clone();
                defer try_state.deinit();
                _ = try self.verifyBlock(ts.try_block, &try_state, break_join);

                var it = modified.iterator();
                while (it.next()) |e| state.havoc(e.key_ptr.*);

                for (ts.catch_clauses) |cc| {
                    var cstate = try state.clone();
                    defer cstate.deinit();
                    if (cc.error_name) |en| cstate.havoc(en);
                    _ = try self.verifyBlock(cc.body, &cstate, break_join);
                }
                if (ts.finally_block) |fb| {
                    _ = try self.verifyBlock(fb, state, break_join);
                }
                return .normal;
            },
            .MatchStmt => |ms| {
                try self.verifyExpr(ms.value, state);
                var joined: ?FactState = null;
                defer if (joined) |*j| j.deinit();
                var any_normal = false;
                var all_returned = ms.arms.len > 0;
                var all_broke = ms.arms.len > 0;
                var has_catch_all = false;
                for (ms.arms) |arm| {
                    if (arm.guard == null and (arm.pattern.* == .Wildcard or arm.pattern.* == .Identifier)) {
                        has_catch_all = true;
                    }
                    var arm_s = try state.clone();
                    defer arm_s.deinit();
                    try self.havocPatternBindings(arm.pattern, &arm_s);
                    if (arm.guard) |g| {
                        try self.verifyExpr(g, &arm_s);
                        try arm_s.assumeCondition(g, false);
                    }
                    if (arm.body.* == .BlockExpr) {
                        var term: FlowOutcome = .normal;
                        for (arm.body.BlockExpr.statements) |s| {
                            if (arm_s.unreachable_path) {
                                term = .returned;
                                break;
                            }
                            term = try self.verifyStmt(s, &arm_s, break_join);
                            if (term != .normal) break;
                        }
                        if (term != .returned) all_returned = false;
                        if (term != .broke) all_broke = false;
                        if (term == .normal) {
                            any_normal = true;
                            if (joined) |*j| {
                                try j.joinWith(&arm_s);
                            } else {
                                joined = try arm_s.clone();
                            }
                        }
                    } else {
                        try self.verifyExpr(arm.body, &arm_s);
                        all_returned = false;
                        all_broke = false;
                        any_normal = true;
                        if (joined) |*j| {
                            try j.joinWith(&arm_s);
                        } else {
                            joined = try arm_s.clone();
                        }
                    }
                }
                if (joined) |*j| {
                    state.deinit();
                    state.* = try j.clone();
                } else if (has_catch_all and all_returned) {
                    state.unreachable_path = true;
                    return .returned;
                } else if (has_catch_all and all_broke) {
                    return .broke;
                }
                return .normal;
            },
            .TupleDestructureDecl => |td| {
                try self.verifyExpr(td.value, state);
                for (td.names) |n| {
                    try self.local_names.put(n, {});
                    state.clearTypeInterval(n);
                    state.havoc(n);
                }
                return .normal;
            },
            else => return .normal,
        }
    }

    fn havocPatternBindings(self: *Verifier, pattern: *const ast.Pattern, state: *FactState) std.mem.Allocator.Error!void {
        switch (pattern.*) {
            .Identifier => |name| {
                try self.local_names.put(name, {});
                state.clearTypeInterval(name);
                state.havoc(name);
            },
            .Tuple => |elems| for (elems) |el| try self.havocPatternBindings(el, state),
            .Array => |arr| {
                for (arr.elements) |el| try self.havocPatternBindings(el, state);
                if (arr.rest) |r| {
                    try self.local_names.put(r, {});
                    state.clearTypeInterval(r);
                    state.havoc(r);
                }
            },
            .Struct => |sp| for (sp.fields) |f| try self.havocPatternBindings(f.pattern, state),
            .EnumVariant => |ev| if (ev.payload) |p| try self.havocPatternBindings(p, state),
            .Or => |alts| for (alts) |a| try self.havocPatternBindings(a, state),
            .As => |ap| {
                try self.local_names.put(ap.identifier, {});
                state.clearTypeInterval(ap.identifier);
                state.havoc(ap.identifier);
                try self.havocPatternBindings(ap.pattern, state);
            },
            else => {},
        }
    }

    fn bindVariableFact(
        self: *Verifier,
        var_name: []const u8,
        declared_type: ?[]const u8,
        val: *const ast.Expr,
        state: *FactState,
    ) std.mem.Allocator.Error!void {
        // Snapshot pre-havoc RHS facts BEFORE clearing/havocing `var_name` so
        // self-shadowing `let x = callee(x)` or `let x = x + 1` never reads
        // post-havoc state or injects vacuous `x == x + c`.
        var pre_state = try state.clone();
        defer pre_state.deinit();

        try self.local_names.put(var_name, {});
        state.clearTypeInterval(var_name);
        state.havoc(var_name);
        var decl_type_iv: ?Interval = null;
        if (declared_type) |tn| {
            if (intervalForTypeName(tn)) |iv| {
                decl_type_iv = iv;
                try state.setTypeInterval(var_name, iv);
            }
            if (parseFixedArrayLen(tn, &self.const_ints)) |arr_len| {
                const len_key = try self.interner.internLen(var_name);
                try state.tightenInterval(len_key, Interval.fromConst(arr_len));
                try self.known_array_lens.put(var_name, arr_len);
            } else if (isSliceOrArrayType(tn)) {
                const len_key = try self.interner.internLen(var_name);
                try state.tightenInterval(len_key, .{ .min = 0, .max = std.math.maxInt(u64) });
            }
        }

        if (val.* == .ArrayLiteral) {
            const len = val.ArrayLiteral.elements.len;
            const len_key = try self.interner.internLen(var_name);
            try state.tightenInterval(len_key, Interval.fromConst(len));
            try self.known_array_lens.put(var_name, len);
        }

        const val_iv = try pre_state.evalInterval(val);
        // Only assert exact affine/interval equality when the RHS is statically
        // proven to fit inside the variable's declared machine type without wrapping.
        // An unbounded RHS (`val_iv == null`) must NOT be assumed to fit a narrow type.
        const val_fits_type = blk: {
            const tiv = decl_type_iv orelse break :blk true;
            const iv = val_iv orelse break :blk false;
            break :blk iv.min >= tiv.min and iv.max <= tiv.max;
        };

        // Affine relation: `let y = x + c` => `y - x == c`
        if (val_fits_type) {
            if (try pre_state.toAffineTerm(val)) |aff| {
                if (aff.term == null) {
                    const fits_const = if (decl_type_iv) |tiv|
                        aff.offset >= tiv.min and aff.offset <= tiv.max
                    else
                        true;
                    if (fits_const) {
                        try state.tightenInterval(var_name, Interval.fromConst(aff.offset));
                    }
                } else {
                    const rhs_key = aff.term.?;
                    if (!std.mem.eql(u8, var_name, rhs_key)) {
                        try state.addDiff(var_name, rhs_key, aff.offset);
                        if (safeSub(0, aff.offset)) |neg| {
                            try state.addDiff(rhs_key, var_name, neg);
                        }
                        if (aff.offset == 0 and pre_state.knowsNonZeroKey(rhs_key)) {
                            try state.addNonZero(var_name);
                        }
                        if (aff.offset == 0 and pre_state.non_null.contains(rhs_key)) {
                            try state.addNonNull(var_name);
                        }
                    }
                }
            }

            if (val_iv) |iv| {
                try state.tightenInterval(var_name, iv);
            }
        }

        // Opaque callee contract absorption: if `val` is a call to a known
        // function with `ensures` clauses, learn its postconditions with the
        // return binding mapped to `var_name` and params mapped to call args!
        if (val.* == .CallExpr) {
            try self.assumeCalleeEnsures(val.CallExpr, var_name, &pre_state, state);
        }
    }

    fn verifyExpr(self: *Verifier, expr: *const ast.Expr, state: *FactState) std.mem.Allocator.Error!void {
        switch (expr.*) {
            .AssignmentExpr => |assign| {
                try self.verifyExpr(assign.value, state);
                if (assign.target.* == .Identifier) {
                    const target_name = assign.target.Identifier.name;
                    // Evaluate interval BEFORE havoc if RHS mentions target,
                    // otherwise safely havoc first (preserving declared machine type).
                    const rhs_iv = try state.evalInterval(assign.value);
                    state.havoc(target_name);
                    if (rhs_iv) |iv| {
                        const fits = if (state.type_intervals.get(target_name)) |tiv|
                            iv.min >= tiv.min and iv.max <= tiv.max
                        else
                            true;
                        if (fits) {
                            try state.tightenInterval(target_name, iv);
                        }
                    }
                } else {
                    try self.verifyExpr(assign.target, state);
                    // A write through a dereference/pointer/index may alias any
                    // local whose address or mutable borrow was taken.
                    self.havocAddressTakenVars(state);
                }
            },
            .BinaryExpr => |bin| {
                if (bin.op == .And) {
                    try self.verifyExpr(bin.left, state);
                    var rhs_state = try state.clone();
                    defer rhs_state.deinit();
                    try rhs_state.assumeCondition(bin.left, false);
                    try self.verifyExpr(bin.right, &rhs_state);
                    return;
                }
                if (bin.op == .Or) {
                    try self.verifyExpr(bin.left, state);
                    var rhs_state = try state.clone();
                    defer rhs_state.deinit();
                    try rhs_state.assumeCondition(bin.left, true);
                    try self.verifyExpr(bin.right, &rhs_state);
                    return;
                }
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
                // Direct `foo(...)` calls are audited below; only verify non-identifier
                // callees as general expressions so indirect calls / function pointers
                // still trigger `address_taken_functions` tracking.
                if (call.callee.* != .Identifier) {
                    try self.verifyExpr(call.callee, state);
                }
                for (call.args) |arg| try self.verifyExpr(arg, state);
                for (call.named_args) |na| try self.verifyExpr(na.value, state);

                // Check callee's `requires` preconditions at this call site (HM9102).
                if (call.callee.* == .Identifier) {
                    if (self.functions.get(call.callee.Identifier.name)) |callee_fn| {
                        try self.checkCalleeRequires(callee_fn, call, state);
                    }
                } else if (call.callee.* == .MemberExpr) {
                    const mem = call.callee.MemberExpr;
                    if (self.methods.get(mem.member)) |maybe_method| {
                        if (maybe_method) |callee_fn| {
                            try self.checkCalleeRequiresMethod(callee_fn, mem.object, call, state);
                        }
                    }
                }

                // Soundly havoc mutable module-level variables and address-taken
                // locals across calls (preserving declared machine types).
                var mg_it = self.mutable_globals.iterator();
                while (mg_it.next()) |e| {
                    const gname = e.key_ptr.*;
                    if (!self.local_names.contains(gname) and !self.global_array_lens.contains(gname)) {
                        state.havoc(gname);
                    }
                }
                self.havocAddressTakenVars(state);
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

                try then_s.joinWith(&else_s);
                state.deinit();
                state.* = try then_s.clone();
            },
            .BlockExpr => |be| {
                var sub = try state.clone();
                defer sub.deinit();
                var block_locals = std.StringHashMap(void).init(self.allocator);
                defer block_locals.deinit();
                var shadowed_locals = std.StringHashMap(void).init(self.allocator);
                defer shadowed_locals.deinit();
                for (be.statements) |s| {
                    if (s == .LetDecl) {
                        const name = s.LetDecl.name;
                        if (self.local_names.contains(name)) {
                            try shadowed_locals.put(name, {});
                        } else {
                            try block_locals.put(name, {});
                        }
                    }
                    if ((try self.verifyStmt(s, &sub, null)) != .normal) break;
                }
                // Drop block-local variables and conservatively havoc shadowed
                // names, while propagating all mutations/havocs of outer
                // variables back into `state` so side effects are never lost.
                var bl_it = block_locals.keyIterator();
                while (bl_it.next()) |k| {
                    sub.clearTypeInterval(k.*);
                    sub.havoc(k.*);
                    _ = self.local_names.remove(k.*);
                }
                var sh_it = shadowed_locals.keyIterator();
                while (sh_it.next()) |k| {
                    sub.havoc(k.*);
                }
                state.deinit();
                state.* = try sub.clone();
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

                try then_s.joinWith(&else_s);
                state.deinit();
                state.* = try then_s.clone();
            },
            .Identifier => |id| {
                if (!self.local_names.contains(id.name) and self.functions.contains(id.name)) {
                    try self.report.checks.address_taken_functions.put(id.name, {});
                }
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
            .ReflectExpr => |re| {
                try self.verifyExpr(re.target, state);
                if (re.second_arg) |a2| try self.verifyExpr(a2, state);
                if (re.third_arg) |a3| try self.verifyExpr(a3, state);
            },
            .InlineAsm => |ia| {
                for (ia.inputs) |inp| try self.verifyExpr(inp.expr, state);
                for (ia.outputs) |out| {
                    if (out.expr.* == .Identifier) {
                        state.havoc(out.expr.Identifier.name);
                    }
                }
            },
            .StaticCallExpr => |sc| {
                for (sc.args) |arg| try self.verifyExpr(arg, state);
                for (sc.named_args) |na| try self.verifyExpr(na.value, state);
                var mg_it = self.mutable_globals.iterator();
                while (mg_it.next()) |e| {
                    const gname = e.key_ptr.*;
                    if (!self.local_names.contains(gname) and !self.global_array_lens.contains(gname)) {
                        state.havoc(gname);
                    }
                }
                self.havocAddressTakenVars(state);
            },
            .SliceExpr => |sl| {
                try self.verifyExpr(sl.array, state);
                if (sl.start) |s| try self.verifyExpr(s, state);
                if (sl.end) |e| try self.verifyExpr(e, state);
            },
            .PipeExpr => |pe| {
                try self.verifyExpr(pe.left, state);
                try self.verifyExpr(pe.right, state);
            },
            .NullCoalesceExpr => |nc| {
                try self.verifyExpr(nc.left, state);
                var rhs_s = try state.clone();
                defer rhs_s.deinit();
                try self.verifyExpr(nc.right, &rhs_s);
            },
            .ElvisExpr => |el| {
                try self.verifyExpr(el.left, state);
                var rhs_s = try state.clone();
                defer rhs_s.deinit();
                try self.verifyExpr(el.right, &rhs_s);
            },
            .SafeNavExpr => |sn| try self.verifyExpr(sn.object, state),
            .SafeIndexExpr => |si| {
                try self.verifyExpr(si.object, state);
                try self.verifyExpr(si.index, state);
            },
            .TryExpr => |te| {
                try self.verifyExpr(te.operand, state);
                if (te.else_branch) |eb| {
                    var else_s = try state.clone();
                    defer else_s.deinit();
                    try self.verifyExpr(eb, &else_s);
                }
            },
            .ReturnExpr => |re| {
                if (re.value) |v| try self.verifyExpr(v, state);
                if (self.current_fn) |cur_fn| {
                    try self.checkEnsuresAtReturn(cur_fn, re.value, state, re.node.loc);
                }
            },
            .MatchExpr => |me| {
                try self.verifyExpr(me.value, state);
                var joined: ?FactState = null;
                defer if (joined) |*j| j.deinit();
                for (me.arms) |arm| {
                    var arm_s = try state.clone();
                    defer arm_s.deinit();
                    try self.havocExprPatternBindings(arm.pattern, &arm_s);
                    if (arm.guard) |g| {
                        try self.verifyExpr(g, &arm_s);
                        try arm_s.assumeCondition(g, false);
                    }
                    try self.verifyExpr(arm.body, &arm_s);
                    if (joined) |*j| {
                        try j.joinWith(&arm_s);
                    } else {
                        joined = try arm_s.clone();
                    }
                }
                if (joined) |*j| {
                    state.deinit();
                    state.* = try j.clone();
                }
            },
            .ClosureExpr => |closure| {
                // Verify closure bodies under a fresh havoced state (closures
                // may be invoked later after outer variables mutate), and
                // suppress outer `current_fn` ensures checks on closure returns.
                var closure_state = FactState.init(self.allocator, self.interner);
                defer closure_state.deinit();
                const saved_fn = self.current_fn;
                self.current_fn = null;
                defer self.current_fn = saved_fn;
                var saved_locals = try self.local_names.clone();
                defer {
                    var to_remove = std.ArrayList([]const u8).empty;
                    defer to_remove.deinit(self.allocator);
                    var cur_it = self.local_names.keyIterator();
                    while (cur_it.next()) |k| {
                        if (!saved_locals.contains(k.*)) to_remove.append(self.allocator, k.*) catch {};
                    }
                    for (to_remove.items) |k| _ = self.local_names.remove(k);
                    saved_locals.deinit();
                }
                for (closure.params) |param| {
                    try self.local_names.put(param.name, {});
                }
                switch (closure.body) {
                    .Expression => |be| try self.verifyExpr(be, &closure_state),
                    .Block => |bb| _ = try self.verifyBlock(bb, &closure_state, null),
                }
            },
            .ArrayRepeat => |rep| {
                try self.verifyExpr(rep.value, state);
                if (rep.count_expr) |c| try self.verifyExpr(c, state);
            },
            .MapLiteral => |ml| {
                for (ml.entries) |entry| {
                    try self.verifyExpr(entry.key, state);
                    try self.verifyExpr(entry.value, state);
                }
            },
            .InterpolatedString => |is| {
                for (is.expressions) |*part| try self.verifyExpr(part, state);
            },
            .ComptimeExpr => |ce| try self.verifyExpr(ce.expression, state),
            .SpawnExpr => |se| {
                try self.verifyExpr(se.expression, state);
                self.havocAddressTakenVars(state);
            },
            .AwaitExpr => |ae| {
                try self.verifyExpr(ae.expression, state);
                self.havocAddressTakenVars(state);
            },
            .SpreadExpr => |sp| try self.verifyExpr(sp.operand, state),
            .TupleStructLiteral => |tsl| {
                for (tsl.values) |v| try self.verifyExpr(v, state);
            },
            .AnonymousStruct => |as| {
                for (as.fields) |f| try self.verifyExpr(f.value, state);
            },
            .RangeExpr => |re| {
                try self.verifyExpr(re.start, state);
                try self.verifyExpr(re.end, state);
                if (re.step) |s| try self.verifyExpr(s, state);
            },
            .IsExpr => |ie| try self.verifyExpr(ie.value, state),
            .ArrayComprehension => |ac| {
                try self.verifyExpr(ac.iterable, state);
                var sub = try state.clone();
                defer sub.deinit();
                sub.havoc(ac.variable);
                if (ac.condition) |cond| try self.verifyExpr(cond, &sub);
                try self.verifyExpr(ac.element_expr, &sub);
            },
            .DictComprehension => |dc| {
                try self.verifyExpr(dc.iterable, state);
                var sub = try state.clone();
                defer sub.deinit();
                sub.havoc(dc.variable);
                if (dc.condition) |cond| try self.verifyExpr(cond, &sub);
                try self.verifyExpr(dc.key_expr, &sub);
                try self.verifyExpr(dc.value_expr, &sub);
            },
            .SetComprehension => |sc| {
                try self.verifyExpr(sc.iterable, state);
                var sub = try state.clone();
                defer sub.deinit();
                sub.havoc(sc.variable);
                if (sc.condition) |cond| try self.verifyExpr(cond, &sub);
                try self.verifyExpr(sc.element_expr, &sub);
            },
            .SplatExpr => |sp| try self.verifyExpr(sp.expr, state),
            .IntegerLiteral,
            .FloatLiteral,
            .StringLiteral,
            .CharLiteral,
            .BooleanLiteral,
            .NullLiteral,
            .GenericTypeExpr,
            => {},
            else => {},
        }
    }

    fn havocExprPatternBindings(self: *Verifier, pattern: *const ast.Expr, state: *FactState) std.mem.Allocator.Error!void {
        switch (pattern.*) {
            .Identifier => |id| {
                if (id.name.len > 0 and !std.mem.eql(u8, id.name, "_")) {
                    state.clearTypeInterval(id.name);
                    state.havoc(id.name);
                }
            },
            .CallExpr => |call| {
                for (call.args) |arg| try self.havocExprPatternBindings(arg, state);
            },
            .TupleExpr => |tup| {
                for (tup.elements) |el| try self.havocExprPatternBindings(el, state);
            },
            .ArrayLiteral => |arr| {
                for (arr.elements) |el| try self.havocExprPatternBindings(el, state);
            },
            .StructLiteral => |sl| {
                for (sl.fields) |f| try self.havocExprPatternBindings(f.value, state);
            },
            else => {},
        }
    }

    fn inferOperandTypeInterval(expr: *const ast.Expr, state: *const FactState) ?Interval {
        return switch (expr.*) {
            .Identifier => |id| state.type_intervals.get(id.name),
            .UnaryExpr => |u| inferOperandTypeInterval(u.operand, state),
            .BinaryExpr => |b| blk: {
                const lt = inferOperandTypeInterval(b.left, state);
                const rt = inferOperandTypeInterval(b.right, state);
                if (lt != null and rt != null) {
                    if (lt.?.min == rt.?.min and lt.?.max == rt.?.max) break :blk lt;
                    break :blk null; // mismatched widths -> fail closed
                }
                if (lt != null and b.right.* == .IntegerLiteral) break :blk lt;
                if (rt != null and b.left.* == .IntegerLiteral) break :blk rt;
                break :blk null;
            },
            else => null,
        };
    }

    fn integerInfoFromInterval(iv: Interval) ?overflow_detection.IntegerInfo {
        if (iv.min == 0) {
            if (iv.max == std.math.maxInt(u8)) return .{ .is_signed = false, .bit_width = 8, .min_value = 0, .max_value = std.math.maxInt(u8) };
            if (iv.max == std.math.maxInt(u16)) return .{ .is_signed = false, .bit_width = 16, .min_value = 0, .max_value = std.math.maxInt(u16) };
            if (iv.max == std.math.maxInt(u32)) return .{ .is_signed = false, .bit_width = 32, .min_value = 0, .max_value = std.math.maxInt(u32) };
            if (iv.max == std.math.maxInt(u64)) return .{ .is_signed = false, .bit_width = 64, .min_value = 0, .max_value = std.math.maxInt(u64) };
        } else {
            if (iv.min == std.math.minInt(i8) and iv.max == std.math.maxInt(i8)) return .{ .is_signed = true, .bit_width = 8, .min_value = std.math.minInt(i8), .max_value = std.math.maxInt(i8) };
            if (iv.min == std.math.minInt(i16) and iv.max == std.math.maxInt(i16)) return .{ .is_signed = true, .bit_width = 16, .min_value = std.math.minInt(i16), .max_value = std.math.maxInt(i16) };
            if (iv.min == std.math.minInt(i32) and iv.max == std.math.maxInt(i32)) return .{ .is_signed = true, .bit_width = 32, .min_value = std.math.minInt(i32), .max_value = std.math.maxInt(i32) };
            if (iv.min == std.math.minInt(i64) and iv.max == std.math.maxInt(i64)) return .{ .is_signed = true, .bit_width = 64, .min_value = std.math.minInt(i64), .max_value = std.math.maxInt(i64) };
        }
        return null;
    }

    fn proveCheckedBinaryOverflowFree(self: *Verifier, bin: *const ast.BinaryExpr, state: *const FactState) std.mem.Allocator.Error!bool {
        _ = self;
        const l = (try state.evalInterval(bin.left)) orelse return false;
        const r = (try state.evalInterval(bin.right)) orelse return false;
        // Resolve the actual machine integer width of the checked binary operation!
        // Never assume i64 for narrower types (u8/i8/u16/i16/u32/i32/u64) — fail closed if width is unknown!
        const info: overflow_detection.IntegerInfo = blk: {
            if (bin.left.* == .IntegerLiteral and bin.right.* == .IntegerLiteral) {
                break :blk .{ .is_signed = true, .bit_width = 64, .min_value = std.math.minInt(i64), .max_value = std.math.maxInt(i64) };
            }
            const lt = inferOperandTypeInterval(bin.left, state);
            const rt = inferOperandTypeInterval(bin.right, state);
            const target_iv: Interval = if (lt != null and rt != null)
                (if (lt.?.min == rt.?.min and lt.?.max == rt.?.max) lt.? else return false)
            else if (lt != null and bin.right.* == .IntegerLiteral)
                lt.?
            else if (rt != null and bin.left.* == .IntegerLiteral)
                rt.?
            else
                return false;
            break :blk integerInfoFromInterval(target_iv) orelse return false;
        };
        const lr = overflow_detection.ValueRange.init(l.min, l.max);
        const rr = overflow_detection.ValueRange.init(r.min, r.max);
        return switch (bin.op) {
            .CheckedAdd => !lr.canOverflowAdd(rr, info),
            .CheckedSub => !lr.canOverflowSub(rr, info),
            .CheckedMul => !lr.canOverflowMul(rr, info),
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
                // Always clear any pre-existing local variable named `binder`
                // before binding the returned expression (even when `rx` is not
                // affine or `ret_expr` is null) so stale local facts can never
                // falsely discharge a postcondition.
                eval_state.havoc(binder);
                if (ret_expr) |rx| {
                    // Evaluate `rx` in the pre-havoc `state`, then bind `binder`
                    // in `eval_state`.
                    if (try state.toAffineTerm(rx)) |aff| {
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
            try self.recordObligation(.ensures, proved, goal_text, clause.message, loc, &eval_state, clause.condition);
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
    /// Evaluates argument mappings against `pre_state` and rejects any affine
    /// reference to `dest_var` so self-shadowing `let x = callee(x)` can never
    /// inject vacuous `x == x + c` contradictions.
    fn assumeCalleeEnsures(
        self: *Verifier,
        call: *const ast.CallExpr,
        dest_var: []const u8,
        pre_state: *const FactState,
        caller_state: *FactState,
    ) std.mem.Allocator.Error!void {
        if (call.callee.* != .Identifier) return;
        const callee = self.functions.get(call.callee.Identifier.name) orelse return;
        if (callee.ensures_clauses.len == 0) return;

        // Build parameter -> actual affine mapping for simple substitution.
        var base_subst = std.StringHashMap(AffineTerm).init(self.allocator);
        defer base_subst.deinit();

        const dest_key = try self.interner.intern(dest_var);
        for (callee.params, 0..) |param, idx| {
            if (idx >= call.args.len) break;
            if (try pre_state.toAffineTerm(call.args[idx])) |aff| {
                if (aff.term) |t| {
                    if (std.mem.eql(u8, t, dest_key)) {
                        // Self-shadowing arg: only substitute if pre-havoc value
                        // was a known constant; never bind to the overwritten `dest_var`.
                        if (try pre_state.evalInterval(call.args[idx])) |iv| {
                            if (iv.min == iv.max) {
                                try base_subst.put(param.name, AffineTerm{ .term = null, .offset = iv.min });
                            }
                        }
                        continue;
                    }
                }
                try base_subst.put(param.name, aff);
            } else if (try pre_state.evalInterval(call.args[idx])) |iv| {
                if (iv.min == iv.max) {
                    try base_subst.put(param.name, AffineTerm{ .term = null, .offset = iv.min });
                }
            }
        }

        for (callee.ensures_clauses) |clause| {
            var clause_subst = try base_subst.clone();
            defer clause_subst.deinit();
            const binder = clause.result_binding orelse "result";
            try clause_subst.put(binder, AffineTerm{ .term = dest_key, .offset = 0 });
            try absorbSubstitutedCondition(clause.condition, &clause_subst, caller_state);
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

fn evalConstIntExpr(expr: *const ast.Expr, const_ints: *const std.StringHashMap(i128)) ?i128 {
    return switch (expr.*) {
        .IntegerLiteral => |lit| lit.value,
        .Identifier => |id| const_ints.get(id.name),
        .UnaryExpr => |un| switch (un.op) {
            .Neg => safeSub(0, evalConstIntExpr(un.operand, const_ints) orelse return null),
            else => null,
        },
        .TypeCastExpr => |tc| evalConstIntExpr(tc.value, const_ints),
        .ReflectExpr => |re| switch (re.kind) {
            .As, .IntCast => evalConstIntExpr(re.target, const_ints),
            else => null,
        },
        .BinaryExpr => |bin| blk: {
            const l = evalConstIntExpr(bin.left, const_ints) orelse break :blk null;
            const r = evalConstIntExpr(bin.right, const_ints) orelse break :blk null;
            break :blk switch (bin.op) {
                .Add, .CheckedAdd => safeAdd(l, r),
                .Sub, .CheckedSub => safeSub(l, r),
                .Mul, .CheckedMul => safeMul(l, r),
                .Div, .IntDiv, .CheckedDiv => if (r != 0) @divTrunc(l, r) else null,
                .Mod => if (r != 0) @rem(l, r) else null,
                .LeftShift => if (r >= 0 and r <= 60 and l >= 0 and l <= (@as(i128, 1) << 62))
                    safeMul(l, @as(i128, 1) << @as(u7, @intCast(r)))
                else
                    null,
                .RightShift => if (r >= 0 and r < 64 and l >= 0)
                    l >> @as(u7, @intCast(r))
                else
                    null,
                .BitAnd => l & r,
                .BitOr => l | r,
                .BitXor => l ^ r,
                else => null,
            };
        },
        else => null,
    };
}

fn parseFixedArrayLen(type_name: []const u8, const_ints: *const std.StringHashMap(i128)) ?usize {
    var trimmed = std.mem.trim(u8, type_name, " \t");
    // Strip optional pointer / reference / qualifier wrappers around a fixed array (`*[16]u8`, `&[u8; 64]`).
    while (true) {
        if (std.mem.startsWith(u8, trimmed, "*const volatile ")) {
            trimmed = std.mem.trimStart(u8, trimmed["*const volatile ".len..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "*const ")) {
            trimmed = std.mem.trimStart(u8, trimmed["*const ".len..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "*volatile ")) {
            trimmed = std.mem.trimStart(u8, trimmed["*volatile ".len..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "&mut ")) {
            trimmed = std.mem.trimStart(u8, trimmed["&mut ".len..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "mut ")) {
            trimmed = std.mem.trimStart(u8, trimmed["mut ".len..], " \t");
        } else if (std.mem.startsWith(u8, trimmed, "readonly ")) {
            trimmed = std.mem.trimStart(u8, trimmed["readonly ".len..], " \t");
        } else if (trimmed.len > 1 and (trimmed[0] == '*' or trimmed[0] == '&')) {
            trimmed = std.mem.trimStart(u8, trimmed[1..], " \t");
        } else {
            break;
        }
    }

    if (trimmed.len < 3 or trimmed[0] != '[') return null;

    // Find the matching `]` for the leading `[`.
    var depth: usize = 0;
    var close_idx: ?usize = null;
    for (trimmed, 0..) |ch, idx| {
        if (ch == '[') {
            depth += 1;
        } else if (ch == ']') {
            if (depth == 0) return null;
            depth -= 1;
            if (depth == 0) {
                close_idx = idx;
                break;
            }
        }
    }
    const ci = close_idx orelse return null;
    const inside = std.mem.trim(u8, trimmed[1..ci], " \t");
    const after = std.mem.trim(u8, trimmed[ci + 1 ..], " \t");

    // Case A: `[N]T` or `[CONST]T` (Home native fixed array, incl. `[64][256]u8`).
    if (after.len > 0) {
        if (inside.len == 0 or std.mem.eql(u8, inside, "*") or std.mem.indexOfScalar(u8, inside, ';') != null) {
            return null;
        }
        if (std.fmt.parseInt(usize, inside, 10)) |n| {
            return n;
        } else |_| {}
        if (const_ints.get(inside)) |cv| {
            if (cv >= 0 and cv <= std.math.maxInt(usize)) return @intCast(cv);
        }
        return null;
    }

    // Case B: `[T; N]` or `[T; CONST]` (find top-level `;`).
    var semi_idx: ?usize = null;
    depth = 0;
    for (inside, 0..) |ch, idx| {
        if (ch == '[') {
            depth += 1;
        } else if (ch == ']') {
            if (depth > 0) depth -= 1;
        } else if (ch == ';' and depth == 0) {
            semi_idx = idx;
        }
    }
    const si = semi_idx orelse return null;
    const len_str = std.mem.trim(u8, inside[si + 1 ..], " \t");
    if (std.fmt.parseInt(usize, len_str, 10)) |n| {
        return n;
    } else |_| {}
    if (const_ints.get(len_str)) |cv| {
        if (cv >= 0 and cv <= std.math.maxInt(usize)) return @intCast(cv);
    }
    return null;
}

fn blockHasCall(block: *const ast.BlockStmt) bool {
    for (block.statements) |stmt| {
        if (stmtHasCall(stmt)) return true;
    }
    return false;
}

fn stmtHasCall(stmt: ast.Stmt) bool {
    return switch (stmt) {
        .BlockStmt => |b| blockHasCall(b),
        .IfStmt => |is| exprHasCall(is.condition) or blockHasCall(is.then_block) or
            (if (is.else_block) |eb| blockHasCall(eb) else false),
        .IfLetStmt => |il| exprHasCall(il.value) or blockHasCall(il.then_block) or
            (if (il.else_block) |eb| blockHasCall(eb) else false),
        .WhileStmt => |w| exprHasCall(w.condition) or blockHasCall(w.body) or
            (if (w.continue_expr) |ce| exprHasCall(ce) else false),
        .DoWhileStmt => |dw| blockHasCall(dw.body) or exprHasCall(dw.condition),
        .ForStmt => |f| exprHasCall(f.iterable) or blockHasCall(f.body),
        .SwitchStmt => |sw| blk: {
            if (exprHasCall(sw.value)) break :blk true;
            for (sw.cases) |cc| {
                for (cc.patterns) |p| if (exprHasCall(p)) break :blk true;
                for (cc.body) |bs| if (stmtHasCall(bs)) break :blk true;
            }
            break :blk false;
        },
        .MatchStmt => |ms| blk: {
            if (exprHasCall(ms.value)) break :blk true;
            for (ms.arms) |arm| {
                if (arm.guard) |g| if (exprHasCall(g)) break :blk true;
                if (exprHasCall(arm.body)) break :blk true;
            }
            break :blk false;
        },
        .TryStmt => |ts| blk: {
            if (blockHasCall(ts.try_block)) break :blk true;
            for (ts.catch_clauses) |cc| if (blockHasCall(cc.body)) break :blk true;
            if (ts.finally_block) |fb| if (blockHasCall(fb)) break :blk true;
            break :blk false;
        },
        .TupleDestructureDecl => |td| exprHasCall(td.value),
        .DeferStmt => |d| exprHasCall(d.body),
        .ExprStmt => |e| exprHasCall(e),
        .LetDecl => |ld| if (ld.value) |v| exprHasCall(v) else false,
        .ReturnStmt => |r| if (r.value) |v| exprHasCall(v) else false,
        .AssertStmt => |a| exprHasCall(a.condition),
        else => false,
    };
}

fn exprHasCall(expr: *const ast.Expr) bool {
    return switch (expr.*) {
        .CallExpr, .StaticCallExpr, .DispatchCall, .SpawnExpr, .AwaitExpr => true,
        .AssignmentExpr => |a| exprHasCall(a.target) or exprHasCall(a.value),
        .BinaryExpr => |b| exprHasCall(b.left) or exprHasCall(b.right),
        .UnaryExpr => |u| exprHasCall(u.operand),
        .IndexExpr => |ix| exprHasCall(ix.array) or exprHasCall(ix.index),
        .SliceExpr => |sl| exprHasCall(sl.array) or
            (if (sl.start) |s| exprHasCall(s) else false) or
            (if (sl.end) |e| exprHasCall(e) else false),
        .MemberExpr => |m| exprHasCall(m.object),
        .IfExpr => |ie| exprHasCall(ie.condition) or exprHasCall(ie.then_branch) or exprHasCall(ie.else_branch),
        .TernaryExpr => |t| exprHasCall(t.condition) or exprHasCall(t.true_val) or exprHasCall(t.false_val),
        .PipeExpr => |pe| exprHasCall(pe.left) or exprHasCall(pe.right),
        .NullCoalesceExpr => |nc| exprHasCall(nc.left) or exprHasCall(nc.right),
        .ElvisExpr => |el| exprHasCall(el.left) or exprHasCall(el.right),
        .SafeNavExpr => |sn| exprHasCall(sn.object),
        .SafeIndexExpr => |si| exprHasCall(si.object) or exprHasCall(si.index),
        .TryExpr => |te| exprHasCall(te.operand) or (if (te.else_branch) |eb| exprHasCall(eb) else false),
        .ReturnExpr => |re| if (re.value) |v| exprHasCall(v) else false,
        .MatchExpr => |me| blk: {
            if (exprHasCall(me.value)) break :blk true;
            for (me.arms) |arm| {
                if (arm.guard) |g| if (exprHasCall(g)) break :blk true;
                if (exprHasCall(arm.body)) break :blk true;
            }
            break :blk false;
        },
        .TypeCastExpr => |tc| exprHasCall(tc.value),
        .ReflectExpr => |re| exprHasCall(re.target) or
            (if (re.second_arg) |a2| exprHasCall(a2) else false) or
            (if (re.third_arg) |a3| exprHasCall(a3) else false),
        .ArrayLiteral => |al| blk: {
            for (al.elements) |el| if (exprHasCall(el)) break :blk true;
            break :blk false;
        },
        .ArrayRepeat => |rep| exprHasCall(rep.value) or (if (rep.count_expr) |c| exprHasCall(c) else false),
        .MapLiteral => |ml| blk: {
            for (ml.entries) |en| if (exprHasCall(en.key) or exprHasCall(en.value)) break :blk true;
            break :blk false;
        },
        .InterpolatedString => |is| blk: {
            for (is.expressions) |*part| if (exprHasCall(part)) break :blk true;
            break :blk false;
        },
        .TupleExpr => |te| blk: {
            for (te.elements) |el| if (exprHasCall(el)) break :blk true;
            break :blk false;
        },
        .StructLiteral => |sl| blk: {
            for (sl.fields) |f| if (exprHasCall(f.value)) break :blk true;
            break :blk false;
        },
        .BlockExpr => |be| blk: {
            for (be.statements) |s| if (stmtHasCall(s)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

fn collectAddressTakenVarsInBlock(block: *const ast.BlockStmt, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    for (block.statements) |stmt| try collectAddressTakenVarsInStmt(stmt, out);
}

fn collectAddressTakenVarsInStmt(stmt: ast.Stmt, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    switch (stmt) {
        .BlockStmt => |b| try collectAddressTakenVarsInBlock(b, out),
        .IfStmt => |is| {
            try collectAddressTakenVarsInExpr(is.condition, out);
            try collectAddressTakenVarsInBlock(is.then_block, out);
            if (is.else_block) |eb| try collectAddressTakenVarsInBlock(eb, out);
        },
        .IfLetStmt => |il| {
            try collectAddressTakenVarsInExpr(il.value, out);
            try collectAddressTakenVarsInBlock(il.then_block, out);
            if (il.else_block) |eb| try collectAddressTakenVarsInBlock(eb, out);
        },
        .WhileStmt => |w| {
            try collectAddressTakenVarsInExpr(w.condition, out);
            try collectAddressTakenVarsInBlock(w.body, out);
            if (w.continue_expr) |ce| try collectAddressTakenVarsInExpr(ce, out);
        },
        .DoWhileStmt => |dw| {
            try collectAddressTakenVarsInBlock(dw.body, out);
            try collectAddressTakenVarsInExpr(dw.condition, out);
        },
        .ForStmt => |f| {
            try collectAddressTakenVarsInExpr(f.iterable, out);
            try collectAddressTakenVarsInBlock(f.body, out);
        },
        .SwitchStmt => |sw| {
            try collectAddressTakenVarsInExpr(sw.value, out);
            for (sw.cases) |cc| {
                for (cc.patterns) |p| try collectAddressTakenVarsInExpr(p, out);
                for (cc.body) |bs| try collectAddressTakenVarsInStmt(bs, out);
            }
        },
        .MatchStmt => |ms| {
            try collectAddressTakenVarsInExpr(ms.value, out);
            for (ms.arms) |arm| {
                if (arm.guard) |g| try collectAddressTakenVarsInExpr(g, out);
                try collectAddressTakenVarsInExpr(arm.body, out);
            }
        },
        .TryStmt => |ts| {
            try collectAddressTakenVarsInBlock(ts.try_block, out);
            for (ts.catch_clauses) |cc| try collectAddressTakenVarsInBlock(cc.body, out);
            if (ts.finally_block) |fb| try collectAddressTakenVarsInBlock(fb, out);
        },
        .TupleDestructureDecl => |td| try collectAddressTakenVarsInExpr(td.value, out),
        .DeferStmt => |d| try collectAddressTakenVarsInExpr(d.body, out),
        .ExprStmt => |e| try collectAddressTakenVarsInExpr(e, out),
        .LetDecl => |ld| if (ld.value) |v| try collectAddressTakenVarsInExpr(v, out),
        .ReturnStmt => |r| if (r.value) |v| try collectAddressTakenVarsInExpr(v, out),
        else => {},
    }
}

fn collectAddressTakenVarsInExpr(expr: *const ast.Expr, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .UnaryExpr => |u| {
            if ((u.op == .AddressOf or u.op == .BorrowMut) and u.operand.* == .Identifier) {
                try out.put(u.operand.Identifier.name, {});
            }
            try collectAddressTakenVarsInExpr(u.operand, out);
        },
        .AssignmentExpr => |a| {
            try collectAddressTakenVarsInExpr(a.target, out);
            try collectAddressTakenVarsInExpr(a.value, out);
        },
        .BinaryExpr => |b| {
            try collectAddressTakenVarsInExpr(b.left, out);
            try collectAddressTakenVarsInExpr(b.right, out);
        },
        .IndexExpr => |ix| {
            try collectAddressTakenVarsInExpr(ix.array, out);
            try collectAddressTakenVarsInExpr(ix.index, out);
        },
        .SliceExpr => |sl| {
            try collectAddressTakenVarsInExpr(sl.array, out);
            if (sl.start) |s| try collectAddressTakenVarsInExpr(s, out);
            if (sl.end) |e| try collectAddressTakenVarsInExpr(e, out);
        },
        .MemberExpr => |m| try collectAddressTakenVarsInExpr(m.object, out),
        .IfExpr => |ie| {
            try collectAddressTakenVarsInExpr(ie.condition, out);
            try collectAddressTakenVarsInExpr(ie.then_branch, out);
            try collectAddressTakenVarsInExpr(ie.else_branch, out);
        },
        .TernaryExpr => |t| {
            try collectAddressTakenVarsInExpr(t.condition, out);
            try collectAddressTakenVarsInExpr(t.true_val, out);
            try collectAddressTakenVarsInExpr(t.false_val, out);
        },
        .MatchExpr => |me| {
            try collectAddressTakenVarsInExpr(me.value, out);
            for (me.arms) |arm| {
                if (arm.guard) |g| try collectAddressTakenVarsInExpr(g, out);
                try collectAddressTakenVarsInExpr(arm.body, out);
            }
        },
        .TypeCastExpr => |tc| try collectAddressTakenVarsInExpr(tc.value, out),
        .CallExpr => |c| {
            try collectAddressTakenVarsInExpr(c.callee, out);
            for (c.args) |arg| try collectAddressTakenVarsInExpr(arg, out);
            for (c.named_args) |na| try collectAddressTakenVarsInExpr(na.value, out);
        },
        .StaticCallExpr => |sc| {
            for (sc.args) |arg| try collectAddressTakenVarsInExpr(arg, out);
            for (sc.named_args) |na| try collectAddressTakenVarsInExpr(na.value, out);
        },
        .ArrayLiteral => |al| for (al.elements) |el| try collectAddressTakenVarsInExpr(el, out),
        .TupleExpr => |te| for (te.elements) |el| try collectAddressTakenVarsInExpr(el, out),
        .StructLiteral => |sl| for (sl.fields) |f| try collectAddressTakenVarsInExpr(f.value, out),
        .BlockExpr => |be| for (be.statements) |s| try collectAddressTakenVarsInStmt(s, out),
        .ClosureExpr => |cl| switch (cl.body) {
            .Expression => |e| try collectAddressTakenVarsInExpr(e, out),
            .Block => |b| try collectAddressTakenVarsInBlock(b, out),
        },
        .ReflectExpr => |re| {
            try collectAddressTakenVarsInExpr(re.target, out);
            if (re.second_arg) |a2| try collectAddressTakenVarsInExpr(a2, out);
            if (re.third_arg) |a3| try collectAddressTakenVarsInExpr(a3, out);
        },
        else => {},
    }
}

fn varAddressTakenInBlock(block: *const ast.BlockStmt, name: []const u8) bool {
    for (block.statements) |stmt| {
        if (varAddressTakenInStmt(stmt, name)) return true;
    }
    return false;
}

fn varAddressTakenInStmt(stmt: ast.Stmt, name: []const u8) bool {
    return switch (stmt) {
        .BlockStmt => |b| varAddressTakenInBlock(b, name),
        .IfStmt => |is| varAddressTakenInExpr(is.condition, name) or
            varAddressTakenInBlock(is.then_block, name) or
            (if (is.else_block) |eb| varAddressTakenInBlock(eb, name) else false),
        .IfLetStmt => |il| varAddressTakenInExpr(il.value, name) or
            varAddressTakenInBlock(il.then_block, name) or
            (if (il.else_block) |eb| varAddressTakenInBlock(eb, name) else false),
        .WhileStmt => |w| varAddressTakenInExpr(w.condition, name) or varAddressTakenInBlock(w.body, name) or
            (if (w.continue_expr) |ce| varAddressTakenInExpr(ce, name) else false),
        .DoWhileStmt => |dw| varAddressTakenInBlock(dw.body, name) or varAddressTakenInExpr(dw.condition, name),
        .ForStmt => |f| varAddressTakenInExpr(f.iterable, name) or varAddressTakenInBlock(f.body, name),
        .SwitchStmt => |sw| blk: {
            if (varAddressTakenInExpr(sw.value, name)) break :blk true;
            for (sw.cases) |cc| {
                for (cc.patterns) |p| if (varAddressTakenInExpr(p, name)) break :blk true;
                for (cc.body) |bs| if (varAddressTakenInStmt(bs, name)) break :blk true;
            }
            break :blk false;
        },
        .MatchStmt => |ms| blk: {
            if (varAddressTakenInExpr(ms.value, name)) break :blk true;
            for (ms.arms) |arm| {
                if (arm.guard) |g| if (varAddressTakenInExpr(g, name)) break :blk true;
                if (varAddressTakenInExpr(arm.body, name)) break :blk true;
            }
            break :blk false;
        },
        .TryStmt => |ts| blk: {
            if (varAddressTakenInBlock(ts.try_block, name)) break :blk true;
            for (ts.catch_clauses) |cc| if (varAddressTakenInBlock(cc.body, name)) break :blk true;
            if (ts.finally_block) |fb| if (varAddressTakenInBlock(fb, name)) break :blk true;
            break :blk false;
        },
        .TupleDestructureDecl => |td| varAddressTakenInExpr(td.value, name),
        .DeferStmt => |d| varAddressTakenInExpr(d.body, name),
        .ExprStmt => |e| varAddressTakenInExpr(e, name),
        .LetDecl => |ld| if (ld.value) |v| varAddressTakenInExpr(v, name) else false,
        .ReturnStmt => |r| if (r.value) |v| varAddressTakenInExpr(v, name) else false,
        else => false,
    };
}

fn varAddressTakenInExpr(expr: *const ast.Expr, name: []const u8) bool {
    return switch (expr.*) {
        .UnaryExpr => |u| ((u.op == .AddressOf or u.op == .BorrowMut) and u.operand.* == .Identifier and std.mem.eql(u8, u.operand.Identifier.name, name)) or
            varAddressTakenInExpr(u.operand, name),
        .AssignmentExpr => |a| varAddressTakenInExpr(a.target, name) or varAddressTakenInExpr(a.value, name),
        .BinaryExpr => |b| varAddressTakenInExpr(b.left, name) or varAddressTakenInExpr(b.right, name),
        .IndexExpr => |ix| varAddressTakenInExpr(ix.array, name) or varAddressTakenInExpr(ix.index, name),
        .MemberExpr => |m| varAddressTakenInExpr(m.object, name),
        .IfExpr => |ie| varAddressTakenInExpr(ie.condition, name) or varAddressTakenInExpr(ie.then_branch, name) or varAddressTakenInExpr(ie.else_branch, name),
        .TernaryExpr => |t| varAddressTakenInExpr(t.condition, name) or varAddressTakenInExpr(t.true_val, name) or varAddressTakenInExpr(t.false_val, name),
        .TypeCastExpr => |tc| varAddressTakenInExpr(tc.value, name),
        .CallExpr => |c| blk: {
            if (varAddressTakenInExpr(c.callee, name)) break :blk true;
            for (c.args) |arg| {
                if (varAddressTakenInExpr(arg, name)) break :blk true;
            }
            break :blk false;
        },
        .ArrayLiteral => |al| blk: {
            for (al.elements) |el| if (varAddressTakenInExpr(el, name)) break :blk true;
            break :blk false;
        },
        .TupleExpr => |te| blk: {
            for (te.elements) |el| if (varAddressTakenInExpr(el, name)) break :blk true;
            break :blk false;
        },
        .StructLiteral => |sl| blk: {
            for (sl.fields) |f| if (varAddressTakenInExpr(f.value, name)) break :blk true;
            break :blk false;
        },
        .BlockExpr => |be| blk: {
            for (be.statements) |s| if (varAddressTakenInStmt(s, name)) break :blk true;
            break :blk false;
        },
        .ReflectExpr => |re| varAddressTakenInExpr(re.target, name) or
            (if (re.second_arg) |a2| varAddressTakenInExpr(a2, name) else false) or
            (if (re.third_arg) |a3| varAddressTakenInExpr(a3, name) else false),
        else => false,
    };
}

/// Computes a sound inductive interval for variable `name` across a loop body:
/// joins `pre_iv` with `havoc_state.evalInterval(rhs)` for every assignment to `name`
/// in `block`. Returns null if any assignment cannot be bounded under `havoc_state`.
fn computeInductiveLoopInterval(
    block: *const ast.BlockStmt,
    name: []const u8,
    pre_iv: Interval,
    havoc_state: *const FactState,
) std.mem.Allocator.Error!?Interval {
    var acc = pre_iv;
    var ok = true;
    try foldLoopAssignedIntervalsBlock(block, name, havoc_state, &acc, &ok);
    if (!ok) return null;
    if (havoc_state.type_intervals.get(name)) |tiv| {
        if (acc.min < tiv.min or acc.max > tiv.max) return null;
    }
    return acc;
}

fn foldLoopAssignedIntervalsBlock(
    block: *const ast.BlockStmt,
    name: []const u8,
    havoc_state: *const FactState,
    acc: *Interval,
    ok: *bool,
) std.mem.Allocator.Error!void {
    if (!ok.*) return;
    for (block.statements) |stmt| {
        if (!ok.*) return;
        try foldLoopAssignedIntervalsStmt(stmt, name, havoc_state, acc, ok);
    }
}

fn foldLoopAssignedIntervalsStmt(
    stmt: ast.Stmt,
    name: []const u8,
    havoc_state: *const FactState,
    acc: *Interval,
    ok: *bool,
) std.mem.Allocator.Error!void {
    if (!ok.*) return;
    switch (stmt) {
        .BlockStmt => |b| try foldLoopAssignedIntervalsBlock(b, name, havoc_state, acc, ok),
        .IfStmt => |is| {
            try foldLoopAssignedIntervalsExpr(is.condition, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsBlock(is.then_block, name, havoc_state, acc, ok);
            if (is.else_block) |eb| try foldLoopAssignedIntervalsBlock(eb, name, havoc_state, acc, ok);
        },
        .IfLetStmt => |il| {
            try foldLoopAssignedIntervalsExpr(il.value, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsBlock(il.then_block, name, havoc_state, acc, ok);
            if (il.else_block) |eb| try foldLoopAssignedIntervalsBlock(eb, name, havoc_state, acc, ok);
        },
        .WhileStmt => |w| {
            try foldLoopAssignedIntervalsExpr(w.condition, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsBlock(w.body, name, havoc_state, acc, ok);
            if (w.continue_expr) |ce| try foldLoopAssignedIntervalsExpr(ce, name, havoc_state, acc, ok);
        },
        .DoWhileStmt => |dw| {
            try foldLoopAssignedIntervalsBlock(dw.body, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(dw.condition, name, havoc_state, acc, ok);
        },
        .ForStmt => |f| {
            try foldLoopAssignedIntervalsExpr(f.iterable, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsBlock(f.body, name, havoc_state, acc, ok);
        },
        .SwitchStmt => |sw| {
            try foldLoopAssignedIntervalsExpr(sw.value, name, havoc_state, acc, ok);
            for (sw.cases) |cc| {
                for (cc.patterns) |p| try foldLoopAssignedIntervalsExpr(p, name, havoc_state, acc, ok);
                for (cc.body) |bs| try foldLoopAssignedIntervalsStmt(bs, name, havoc_state, acc, ok);
            }
        },
        .MatchStmt => |ms| {
            try foldLoopAssignedIntervalsExpr(ms.value, name, havoc_state, acc, ok);
            for (ms.arms) |arm| {
                if (arm.guard) |g| try foldLoopAssignedIntervalsExpr(g, name, havoc_state, acc, ok);
                try foldLoopAssignedIntervalsExpr(arm.body, name, havoc_state, acc, ok);
            }
        },
        .TryStmt => |ts| {
            try foldLoopAssignedIntervalsBlock(ts.try_block, name, havoc_state, acc, ok);
            for (ts.catch_clauses) |cc| try foldLoopAssignedIntervalsBlock(cc.body, name, havoc_state, acc, ok);
            if (ts.finally_block) |fb| try foldLoopAssignedIntervalsBlock(fb, name, havoc_state, acc, ok);
        },
        .TupleDestructureDecl => |td| try foldLoopAssignedIntervalsExpr(td.value, name, havoc_state, acc, ok),
        .DeferStmt => |d| try foldLoopAssignedIntervalsExpr(d.body, name, havoc_state, acc, ok),
        .ExprStmt => |e| try foldLoopAssignedIntervalsExpr(e, name, havoc_state, acc, ok),
        .LetDecl => |ld| {
            if (ld.value) |v| try foldLoopAssignedIntervalsExpr(v, name, havoc_state, acc, ok);
        },
        .ReturnStmt => |r| {
            if (r.value) |v| try foldLoopAssignedIntervalsExpr(v, name, havoc_state, acc, ok);
        },
        else => {},
    }
}

fn foldLoopAssignedIntervalsExpr(
    expr: *const ast.Expr,
    name: []const u8,
    havoc_state: *const FactState,
    acc: *Interval,
    ok: *bool,
) std.mem.Allocator.Error!void {
    if (!ok.*) return;
    switch (expr.*) {
        .AssignmentExpr => |a| {
            if (a.target.* == .Identifier and std.mem.eql(u8, a.target.Identifier.name, name)) {
                if (try havoc_state.evalInterval(a.value)) |rhs_iv| {
                    acc.* = acc.join(rhs_iv);
                } else {
                    ok.* = false;
                    return;
                }
            }
            try foldLoopAssignedIntervalsExpr(a.target, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(a.value, name, havoc_state, acc, ok);
        },
        .BinaryExpr => |b| {
            try foldLoopAssignedIntervalsExpr(b.left, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(b.right, name, havoc_state, acc, ok);
        },
        .UnaryExpr => |u| try foldLoopAssignedIntervalsExpr(u.operand, name, havoc_state, acc, ok),
        .IndexExpr => |ix| {
            try foldLoopAssignedIntervalsExpr(ix.array, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(ix.index, name, havoc_state, acc, ok);
        },
        .MemberExpr => |m| try foldLoopAssignedIntervalsExpr(m.object, name, havoc_state, acc, ok),
        .IfExpr => |ie| {
            try foldLoopAssignedIntervalsExpr(ie.condition, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(ie.then_branch, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(ie.else_branch, name, havoc_state, acc, ok);
        },
        .TernaryExpr => |t| {
            try foldLoopAssignedIntervalsExpr(t.condition, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(t.true_val, name, havoc_state, acc, ok);
            try foldLoopAssignedIntervalsExpr(t.false_val, name, havoc_state, acc, ok);
        },
        .TypeCastExpr => |tc| try foldLoopAssignedIntervalsExpr(tc.value, name, havoc_state, acc, ok),
        .ReflectExpr => |re| {
            try foldLoopAssignedIntervalsExpr(re.target, name, havoc_state, acc, ok);
            if (re.second_arg) |a2| try foldLoopAssignedIntervalsExpr(a2, name, havoc_state, acc, ok);
            if (re.third_arg) |a3| try foldLoopAssignedIntervalsExpr(a3, name, havoc_state, acc, ok);
        },
        .CallExpr => |c| {
            try foldLoopAssignedIntervalsExpr(c.callee, name, havoc_state, acc, ok);
            for (c.args) |arg| try foldLoopAssignedIntervalsExpr(arg, name, havoc_state, acc, ok);
        },
        .ArrayLiteral => |al| {
            for (al.elements) |el| try foldLoopAssignedIntervalsExpr(el, name, havoc_state, acc, ok);
        },
        .TupleExpr => |te| {
            for (te.elements) |el| try foldLoopAssignedIntervalsExpr(el, name, havoc_state, acc, ok);
        },
        .StructLiteral => |sl| {
            for (sl.fields) |f| try foldLoopAssignedIntervalsExpr(f.value, name, havoc_state, acc, ok);
        },
        .InlineAsm => |ia| {
            for (ia.outputs) |out_op| {
                if (out_op.expr.* == .Identifier and std.mem.eql(u8, out_op.expr.Identifier.name, name)) {
                    ok.* = false;
                    return;
                }
            }
        },
        .BlockExpr => |be| {
            for (be.statements) |s| try foldLoopAssignedIntervalsStmt(s, name, havoc_state, acc, ok);
        },
        else => {},
    }
}

fn collectAssignedVarsInBlock(block: *const ast.BlockStmt, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    for (block.statements) |stmt| {
        try collectAssignedVarsInStmt(stmt, out);
    }
}

fn collectAssignedVarsInStmt(stmt: ast.Stmt, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    switch (stmt) {
        .BlockStmt => |b| try collectAssignedVarsInBlock(b, out),
        .IfStmt => |is| {
            try collectAssignedVarsInExpr(is.condition, out);
            try collectAssignedVarsInBlock(is.then_block, out);
            if (is.else_block) |eb| try collectAssignedVarsInBlock(eb, out);
        },
        .IfLetStmt => |il| {
            try collectAssignedVarsInExpr(il.value, out);
            try collectAssignedVarsInBlock(il.then_block, out);
            if (il.else_block) |eb| try collectAssignedVarsInBlock(eb, out);
        },
        .WhileStmt => |w| {
            try collectAssignedVarsInExpr(w.condition, out);
            try collectAssignedVarsInBlock(w.body, out);
            if (w.continue_expr) |ce| try collectAssignedVarsInExpr(ce, out);
        },
        .DoWhileStmt => |dw| {
            try collectAssignedVarsInBlock(dw.body, out);
            try collectAssignedVarsInExpr(dw.condition, out);
        },
        .ForStmt => |f| {
            try collectAssignedVarsInExpr(f.iterable, out);
            try collectAssignedVarsInBlock(f.body, out);
        },
        .SwitchStmt => |sw| {
            try collectAssignedVarsInExpr(sw.value, out);
            for (sw.cases) |cc| {
                for (cc.patterns) |p| try collectAssignedVarsInExpr(p, out);
                for (cc.body) |bs| try collectAssignedVarsInStmt(bs, out);
            }
        },
        .MatchStmt => |ms| {
            try collectAssignedVarsInExpr(ms.value, out);
            for (ms.arms) |arm| {
                if (arm.guard) |g| try collectAssignedVarsInExpr(g, out);
                try collectAssignedVarsInExpr(arm.body, out);
            }
        },
        .TryStmt => |ts| {
            try collectAssignedVarsInBlock(ts.try_block, out);
            for (ts.catch_clauses) |cc| try collectAssignedVarsInBlock(cc.body, out);
            if (ts.finally_block) |fb| try collectAssignedVarsInBlock(fb, out);
        },
        .TupleDestructureDecl => |td| {
            try collectAssignedVarsInExpr(td.value, out);
            for (td.names) |n| try out.put(n, {});
        },
        .DeferStmt => |d| try collectAssignedVarsInExpr(d.body, out),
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

fn collectAssignedVarsInExpr(expr: *const ast.Expr, out: *std.StringHashMap(void)) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .AssignmentExpr => |a| {
            if (a.target.* == .Identifier) {
                try out.put(a.target.Identifier.name, {});
            } else {
                try collectAssignedVarsInExpr(a.target, out);
            }
            try collectAssignedVarsInExpr(a.value, out);
        },
        .BinaryExpr => |b| {
            try collectAssignedVarsInExpr(b.left, out);
            try collectAssignedVarsInExpr(b.right, out);
        },
        .UnaryExpr => |u| try collectAssignedVarsInExpr(u.operand, out),
        .IndexExpr => |ix| {
            try collectAssignedVarsInExpr(ix.array, out);
            try collectAssignedVarsInExpr(ix.index, out);
        },
        .MemberExpr => |m| try collectAssignedVarsInExpr(m.object, out),
        .IfExpr => |ie| {
            try collectAssignedVarsInExpr(ie.condition, out);
            try collectAssignedVarsInExpr(ie.then_branch, out);
            try collectAssignedVarsInExpr(ie.else_branch, out);
        },
        .TernaryExpr => |t| {
            try collectAssignedVarsInExpr(t.condition, out);
            try collectAssignedVarsInExpr(t.true_val, out);
            try collectAssignedVarsInExpr(t.false_val, out);
        },
        .TypeCastExpr => |tc| try collectAssignedVarsInExpr(tc.value, out),
        .ReflectExpr => |re| {
            try collectAssignedVarsInExpr(re.target, out);
            if (re.second_arg) |a2| try collectAssignedVarsInExpr(a2, out);
            if (re.third_arg) |a3| try collectAssignedVarsInExpr(a3, out);
        },
        .CallExpr => |c| {
            try collectAssignedVarsInExpr(c.callee, out);
            for (c.args) |arg| try collectAssignedVarsInExpr(arg, out);
        },
        .ArrayLiteral => |al| {
            for (al.elements) |el| try collectAssignedVarsInExpr(el, out);
        },
        .TupleExpr => |te| {
            for (te.elements) |el| try collectAssignedVarsInExpr(el, out);
        },
        .StructLiteral => |sl| {
            for (sl.fields) |f| try collectAssignedVarsInExpr(f.value, out);
        },
        .InlineAsm => |ia| {
            for (ia.outputs) |out_op| {
                if (out_op.expr.* == .Identifier) {
                    try out.put(out_op.expr.Identifier.name, {});
                }
            }
        },
        .BlockExpr => |be| {
            for (be.statements) |s| try collectAssignedVarsInStmt(s, out);
        },
        .StaticCallExpr => |sc| {
            for (sc.args) |arg| try collectAssignedVarsInExpr(arg, out);
            for (sc.named_args) |na| try collectAssignedVarsInExpr(na.value, out);
        },
        .SliceExpr => |sl| {
            try collectAssignedVarsInExpr(sl.array, out);
            if (sl.start) |s| try collectAssignedVarsInExpr(s, out);
            if (sl.end) |e| try collectAssignedVarsInExpr(e, out);
        },
        .PipeExpr => |pe| {
            try collectAssignedVarsInExpr(pe.left, out);
            try collectAssignedVarsInExpr(pe.right, out);
        },
        .NullCoalesceExpr => |nc| {
            try collectAssignedVarsInExpr(nc.left, out);
            try collectAssignedVarsInExpr(nc.right, out);
        },
        .ElvisExpr => |el| {
            try collectAssignedVarsInExpr(el.left, out);
            try collectAssignedVarsInExpr(el.right, out);
        },
        .SafeNavExpr => |sn| try collectAssignedVarsInExpr(sn.object, out),
        .SafeIndexExpr => |si| {
            try collectAssignedVarsInExpr(si.object, out);
            try collectAssignedVarsInExpr(si.index, out);
        },
        .TryExpr => |te| {
            try collectAssignedVarsInExpr(te.operand, out);
            if (te.else_branch) |eb| try collectAssignedVarsInExpr(eb, out);
        },
        .ReturnExpr => |re| {
            if (re.value) |v| try collectAssignedVarsInExpr(v, out);
        },
        .MatchExpr => |me| {
            try collectAssignedVarsInExpr(me.value, out);
            for (me.arms) |arm| {
                if (arm.guard) |g| try collectAssignedVarsInExpr(g, out);
                try collectAssignedVarsInExpr(arm.body, out);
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

    try verifier.indexTopLevelDecls(program);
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
            .ItTestDecl => |td| {
                if (verifier.matchesFilter(td.description)) {
                    verifier.known_array_lens.clearRetainingCapacity();
                    verifier.local_names.clearRetainingCapacity();
                    verifier.address_taken_vars.clearRetainingCapacity();
                    try collectAddressTakenVarsInBlock(td.body, &verifier.address_taken_vars);
                    var test_state = FactState.init(allocator, &interner);
                    defer test_state.deinit();
                    _ = try verifier.verifyBlock(td.body, &test_state, null);
                }
            },
            .TraitDecl => |tr| {
                for (tr.methods) |m| {
                    if (m.default_body) |body| {
                        if (verifier.matchesFilter(m.name)) {
                            verifier.known_array_lens.clearRetainingCapacity();
                            verifier.local_names.clearRetainingCapacity();
                            verifier.address_taken_vars.clearRetainingCapacity();
                            try collectAddressTakenVarsInBlock(body, &verifier.address_taken_vars);
                            var trait_state = FactState.init(allocator, &interner);
                            defer trait_state.deinit();
                            _ = try verifier.verifyBlock(body, &trait_state, null);
                        }
                    }
                }
            },
            .LetDecl => |ld| {
                if (ld.value) |val| {
                    verifier.known_array_lens.clearRetainingCapacity();
                    verifier.local_names.clearRetainingCapacity();
                    verifier.address_taken_vars.clearRetainingCapacity();
                    var init_state = FactState.init(allocator, &interner);
                    defer init_state.deinit();
                    try verifier.verifyExpr(val, &init_state);
                }
            },
            else => {},
        }
    }

    return report;
}
