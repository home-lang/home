//! Small-TCB verification primitives inspired by Blood's `compiler/prove` (RFC 0002 / RFC 0003):
//! - Zero-search, zero-allocation, non-recursive difference-logic & negative-cycle witness replay oracle
//! - Fail-closed `VerifiedUnit` certificate token (no `assume` ops, no bypass flags)
//! - `CAP_LIMIT` (`1 << 48`) 64-bit buffer capacity niche ceiling invariant
//! - `@budget(max_steps, max_heap_allocs, max_buffer_copies)` comptime & runtime budget enforcement
//! - `@overflow(default | trap | wrap)` function-level overflow policy
//! - Refinement type bounds (`type Percent = u64 where self <= 100`)

const std = @import("std");

/// Maximum valid capacity/length for 64-bit slices and buffers (`2^48 - 1`).
/// Values `>= CAP_LIMIT` are reserved for niche representations (`Option<Vec<T>>`).
pub const CAP_LIMIT: u64 = @as(u64, 1) << 48;

pub const VerifyMode = enum {
    /// Discovers provable facts and leaves unproved sites explicitly checked.
    infer,
    /// Fail-closed check: rejects any claimed proof that cannot be re-verified.
    check,
};

/// Difference-logic edge representing the inequality `to - from <= weight`.
pub const DiffEdge = struct {
    from: u32,
    to: u32,
    weight: i64,
};

/// Zero-search, zero-allocation witness replay verifying that `path_indices`
/// forms a valid chain from `src` to `dst` whose summed edge weights are
/// `<= claimed_bound` (without signed 64-bit overflow).
///
/// Empty paths are accepted iff `src == dst` and `0 <= claimed_bound` (`v - v = 0`).
pub fn replayDiffWitness(
    edges: []const DiffEdge,
    path_indices: []const u32,
    src: u32,
    dst: u32,
    claimed_bound: i64,
) bool {
    if (path_indices.len == 0) {
        return src == dst and 0 <= claimed_bound;
    }

    var cur = src;
    var sum: i64 = 0;
    for (path_indices) |idx| {
        if (idx >= edges.len) return false;
        const e = edges[idx];
        if (e.from != cur) return false;
        sum = std.math.add(i64, sum, e.weight) catch return false;
        cur = e.to;
    }
    return cur == dst and sum <= claimed_bound;
}

/// Zero-search, zero-allocation replay of a negative-weight cycle witnessing
/// branch infeasibility (`sum(weights) < 0` around a closed loop).
/// Empty cycles are always rejected.
pub fn replayNegCycleI64(
    edges: []const DiffEdge,
    cycle_indices: []const u32,
) bool {
    if (cycle_indices.len == 0) return false;
    const first_idx = cycle_indices[0];
    if (first_idx >= edges.len) return false;

    const start = edges[first_idx].from;
    var cur = start;
    var sum: i64 = 0;
    for (cycle_indices) |idx| {
        if (idx >= edges.len) return false;
        const e = edges[idx];
        if (e.from != cur) return false;
        sum = std.math.add(i64, sum, e.weight) catch return false;
        cur = e.to;
    }
    return cur == start and sum < 0;
}

/// Proof claim attached to a lowered IR/AST check site.
pub const CheckClaim = struct {
    kind: enum { bounds, no_wrap, non_zero, in_range },
    src: u32,
    dst: u32,
    claimed_bound: i64,
    witness_path: []const u32,
};

pub const VerificationFailure = error{
    ProofInvalid,
    CapacityNicheExceeded,
};

/// Fail-closed verification certificate minted solely by `verifyUnit`.
/// Downstream check-eliminating emitters require this token so unverified
/// or forged claims can never bypass runtime guards.
pub const VerifiedUnit = struct {
    unit_name: []const u8,
    discharged_count: usize,
    checked_count: usize,

    pub fn verifyUnit(
        unit_name: []const u8,
        mode: VerifyMode,
        edges: []const DiffEdge,
        claims: []const CheckClaim,
        max_declared_cap: u64,
    ) VerificationFailure!VerifiedUnit {
        if (max_declared_cap >= CAP_LIMIT) return error.CapacityNicheExceeded;

        var discharged: usize = 0;
        var remaining_checked: usize = 0;
        for (claims) |c| {
            const ok = replayDiffWitness(edges, c.witness_path, c.src, c.dst, c.claimed_bound);
            if (ok) {
                discharged += 1;
            } else switch (mode) {
                .check => return error.ProofInvalid,
                .infer => remaining_checked += 1,
            }
        }
        return .{
            .unit_name = unit_name,
            .discharged_count = discharged,
            .checked_count = remaining_checked,
        };
    }
};

/// Function-level overflow policy (`@overflow(default | trap | wrap)`, RFC 0003).
pub const OverflowPolicy = enum {
    default,
    trap,
    wrap,

    pub fn parse(name: []const u8) ?OverflowPolicy {
        if (std.mem.eql(u8, name, "default")) return .default;
        if (std.mem.eql(u8, name, "trap")) return .trap;
        if (std.mem.eql(u8, name, "wrap")) return .wrap;
        return null;
    }
};

/// Resource budget (`@budget(max_steps, max_heap_allocs, max_buffer_copies)`).
/// Enforces compile-time evaluation ceilings and zero-allocation runtime tests.
pub const BudgetPolicy = struct {
    max_steps: ?u64 = null,
    max_heap_allocs: ?u64 = null,
    max_buffer_copies: ?u64 = null,
    max_call_depth: u32 = 4096,

    /// Default compile-time evaluation limits (matching Blood's comptime defaults).
    pub const comptime_default = BudgetPolicy{
        .max_steps = 50_000_000,
        .max_heap_allocs = 1_000_000,
        .max_buffer_copies = null,
        .max_call_depth = 4096,
    };

    pub const zero_alloc_test = BudgetPolicy{
        .max_heap_allocs = 0,
    };
};

pub const BudgetError = error{
    StepBudgetExceeded,
    HeapBudgetExceeded,
    BufferCopyBudgetExceeded,
    CallDepthExceeded,
};

pub const BudgetTracker = struct {
    policy: BudgetPolicy,
    steps: u64 = 0,
    heap_allocs: u64 = 0,
    buffer_copies: u64 = 0,
    call_depth: u32 = 0,

    pub fn init(policy: BudgetPolicy) BudgetTracker {
        return .{ .policy = policy };
    }

    pub fn chargeSteps(self: *BudgetTracker, n: u64) BudgetError!void {
        self.steps +|= n;
        if (self.policy.max_steps) |cap| {
            if (self.steps > cap) return error.StepBudgetExceeded;
        }
    }

    pub fn chargeHeapAlloc(self: *BudgetTracker, n: u64) BudgetError!void {
        self.heap_allocs +|= n;
        if (self.policy.max_heap_allocs) |cap| {
            if (self.heap_allocs > cap) return error.HeapBudgetExceeded;
        }
    }

    pub fn chargeBufferCopy(self: *BudgetTracker, n: u64) BudgetError!void {
        self.buffer_copies +|= n;
        if (self.policy.max_buffer_copies) |cap| {
            if (self.buffer_copies > cap) return error.BufferCopyBudgetExceeded;
        }
    }

    pub fn enterCall(self: *BudgetTracker) BudgetError!void {
        self.call_depth += 1;
        if (self.call_depth > self.policy.max_call_depth) return error.CallDepthExceeded;
    }

    pub fn leaveCall(self: *BudgetTracker) void {
        self.call_depth -|= 1;
    }
};

/// Closed integer refinement bounds (`type T = Base where lo <= self <= hi`, optional `!= 0`).
pub const RefinementBounds = struct {
    min_inclusive: i128 = std.math.minInt(i64),
    max_inclusive: i128 = std.math.maxInt(i64),
    forbid_zero: bool = false,

    pub fn checkValue(self: RefinementBounds, value: i128) bool {
        if (value < self.min_inclusive or value > self.max_inclusive) return false;
        if (self.forbid_zero and value == 0) return false;
        return true;
    }

    pub fn subsumesInterval(self: RefinementBounds, lo: i128, hi: i128) bool {
        if (lo > hi) return true; // empty interval
        if (lo < self.min_inclusive or hi > self.max_inclusive) return false;
        if (self.forbid_zero and lo <= 0 and hi >= 0) return false;
        return true;
    }
};

test "witness_oracle: zero-search difference and negative-cycle replay" {
    const edges = [_]DiffEdge{
        .{ .from = 0, .to = 1, .weight = 5 }, // x1 - x0 <= 5
        .{ .from = 1, .to = 2, .weight = -2 }, // x2 - x1 <= -2  => x2 - x0 <= 3
        .{ .from = 2, .to = 0, .weight = -4 }, // cycle sum = 5 - 2 - 4 = -1 < 0
    };

    try std.testing.expect(replayDiffWitness(&edges, &.{}, 0, 0, 0));
    try std.testing.expect(!replayDiffWitness(&edges, &.{}, 0, 0, -1));
    try std.testing.expect(replayDiffWitness(&edges, &.{ 0, 1 }, 0, 2, 3));
    try std.testing.expect(!replayDiffWitness(&edges, &.{ 0, 1 }, 0, 2, 2));
    try std.testing.expect(replayNegCycleI64(&edges, &.{ 0, 1, 2 }));
    try std.testing.expect(!replayNegCycleI64(&edges, &.{}));
}

test "witness_oracle: VerifiedUnit fails closed in check mode and degrades safely in infer mode" {
    const edges = [_]DiffEdge{
        .{ .from = 0, .to = 1, .weight = -1 }, // index - len <= -1  => index < len
    };
    const good_claim = CheckClaim{ .kind = .bounds, .src = 0, .dst = 1, .claimed_bound = -1, .witness_path = &.{0} };
    const forged_claim = CheckClaim{ .kind = .bounds, .src = 0, .dst = 1, .claimed_bound = -5, .witness_path = &.{0} };

    const cert = try VerifiedUnit.verifyUnit("get_unchecked", .check, &edges, &.{good_claim}, 1024);
    try std.testing.expectEqual(@as(usize, 1), cert.discharged_count);
    try std.testing.expectEqual(@as(usize, 0), cert.checked_count);

    try std.testing.expectError(
        error.ProofInvalid,
        VerifiedUnit.verifyUnit("forged", .check, &edges, &.{forged_claim}, 1024),
    );
    try std.testing.expectError(
        error.CapacityNicheExceeded,
        VerifiedUnit.verifyUnit("huge", .check, &edges, &.{good_claim}, CAP_LIMIT),
    );

    const inferred = try VerifiedUnit.verifyUnit("mixed", .infer, &edges, &.{ good_claim, forged_claim }, 1024);
    try std.testing.expectEqual(@as(usize, 1), inferred.discharged_count);
    try std.testing.expectEqual(@as(usize, 1), inferred.checked_count);
}

test "witness_oracle: BudgetTracker enforces zero-alloc and step budgets" {
    var zero_alloc = BudgetTracker.init(BudgetPolicy.zero_alloc_test);
    try std.testing.expectError(error.HeapBudgetExceeded, zero_alloc.chargeHeapAlloc(1));

    var ct = BudgetTracker.init(.{ .max_steps = 100, .max_buffer_copies = 2 });
    try ct.chargeSteps(60);
    try ct.chargeSteps(40);
    try std.testing.expectError(error.StepBudgetExceeded, ct.chargeSteps(1));
    try ct.chargeBufferCopy(2);
    try std.testing.expectError(error.BufferCopyBudgetExceeded, ct.chargeBufferCopy(1));
}

test "witness_oracle: RefinementBounds validates Percent and NonZero intervals" {
    const percent = RefinementBounds{ .min_inclusive = 0, .max_inclusive = 100 };
    try std.testing.expect(percent.checkValue(0));
    try std.testing.expect(percent.checkValue(100));
    try std.testing.expect(!percent.checkValue(101));
    try std.testing.expect(percent.subsumesInterval(10, 90));
    try std.testing.expect(!percent.subsumesInterval(-1, 50));

    const nonzero = RefinementBounds{ .min_inclusive = 0, .max_inclusive = std.math.maxInt(u64), .forbid_zero = true };
    try std.testing.expect(!nonzero.checkValue(0));
    try std.testing.expect(nonzero.checkValue(1));
    try std.testing.expect(!nonzero.subsumesInterval(0, 10));
    try std.testing.expect(nonzero.subsumesInterval(1, 10));
}
