//! Interleaved ABBA statistical microbenchmark strobe runner (RFC 0003 Wave 2).
//!
//! Runs candidate `A` (baseline) and `B` (optimized) in interleaved `A, B, B, A`
//! rounds to cancel linear thermal throttling and clock drift, guards against
//! broken optimizations via output checksum comparison, and returns exit code 2
//! on regressions exceeding the configured threshold.

const std = @import("std");

/// Prevent dead-code elimination of benchmark outputs.
pub fn blackBox(val: anytype) @TypeOf(val) {
    var copy = val;
    std.mem.doNotOptimizeAway(&copy);
    return copy;
}

pub const StrobeConfig = struct {
    rounds: usize = 16,
    iters_per_sample: usize = 100,
    /// Relative slowdown ratio above which `B` is flagged as a regression (e.g. 1.05 = >5% slower).
    max_regression_ratio: f64 = 1.05,
};

pub const Verdict = enum {
    ok,
    regressed,
    checksum_mismatch,

    pub fn exitCode(self: Verdict) u8 {
        return switch (self) {
            .ok => 0,
            .regressed => 2,
            .checksum_mismatch => 3,
        };
    }
};

pub const StrobeReport = struct {
    rounds: usize,
    median_a_ns: u64,
    median_b_ns: u64,
    p95_a_ns: u64,
    p95_b_ns: u64,
    /// `median_b / median_a` (>1.0 means B is slower than A; <1.0 means B is faster).
    ratio_b_over_a: f64,
    checksum_a: u64,
    checksum_b: u64,
    verdict: Verdict,
};

fn percentileSorted(sorted: []const u64, pct: usize) u64 {
    if (sorted.len == 0) return 0;
    const idx = ((sorted.len - 1) * pct) / 100;
    return sorted[idx];
}

/// Run an interleaved `A, B, B, A` benchmark using an injectable nanosecond clock
/// (`clockFn(clock_ctx) -> u64`) so both real wall-clock runs and deterministic
/// unit tests use the exact same statistical core.
pub fn runAbbaWithClock(
    allocator: std.mem.Allocator,
    config: StrobeConfig,
    clock_ctx: anytype,
    comptime clockFn: fn (@TypeOf(clock_ctx)) u64,
    bench_ctx: anytype,
    comptime fnA: fn (@TypeOf(bench_ctx)) u64,
    comptime fnB: fn (@TypeOf(bench_ctx)) u64,
) !StrobeReport {
    const rounds = @max(@as(usize, 1), config.rounds);
    const iters = @max(@as(usize, 1), config.iters_per_sample);

    const samples_a = try allocator.alloc(u64, rounds * 2);
    defer allocator.free(samples_a);
    const samples_b = try allocator.alloc(u64, rounds * 2);
    defer allocator.free(samples_b);

    var checksum_a: u64 = 0;
    var checksum_b: u64 = 0;
    var mismatch = false;

    for (0..rounds) |r| {
        // Order: A1, B1, B2, A2 (cancels monotonic drift across each round).
        const t0 = clockFn(clock_ctx);
        var acc_a1: u64 = 0;
        for (0..iters) |_| acc_a1 +%= blackBox(fnA(bench_ctx));
        const t1 = clockFn(clock_ctx);
        samples_a[r * 2] = t1 -| t0;

        const t2 = clockFn(clock_ctx);
        var acc_b1: u64 = 0;
        for (0..iters) |_| acc_b1 +%= blackBox(fnB(bench_ctx));
        const t3 = clockFn(clock_ctx);
        samples_b[r * 2] = t3 -| t2;

        const t4 = clockFn(clock_ctx);
        var acc_b2: u64 = 0;
        for (0..iters) |_| acc_b2 +%= blackBox(fnB(bench_ctx));
        const t5 = clockFn(clock_ctx);
        samples_b[r * 2 + 1] = t5 -| t4;

        const t6 = clockFn(clock_ctx);
        var acc_a2: u64 = 0;
        for (0..iters) |_| acc_a2 +%= blackBox(fnA(bench_ctx));
        const t7 = clockFn(clock_ctx);
        samples_a[r * 2 + 1] = t7 -| t6;

        if (r == 0) {
            checksum_a = acc_a1;
            checksum_b = acc_b1;
        }
        if (acc_a1 != acc_b1 or acc_a2 != acc_b2 or acc_a1 != acc_a2) {
            mismatch = true;
        }
    }

    std.mem.sort(u64, samples_a, {}, std.sort.asc(u64));
    std.mem.sort(u64, samples_b, {}, std.sort.asc(u64));

    const med_a = percentileSorted(samples_a, 50);
    const med_b = percentileSorted(samples_b, 50);
    const p95_a = percentileSorted(samples_a, 95);
    const p95_b = percentileSorted(samples_b, 95);

    const ratio: f64 = if (med_a == 0)
        if (med_b == 0) 1.0 else std.math.inf(f64)
    else
        @as(f64, @floatFromInt(med_b)) / @as(f64, @floatFromInt(med_a));

    const verdict: Verdict = if (mismatch)
        .checksum_mismatch
    else if (ratio > config.max_regression_ratio)
        .regressed
    else
        .ok;

    return .{
        .rounds = rounds,
        .median_a_ns = med_a,
        .median_b_ns = med_b,
        .p95_a_ns = p95_a,
        .p95_b_ns = p95_b,
        .ratio_b_over_a = ratio,
        .checksum_a = checksum_a,
        .checksum_b = checksum_b,
        .verdict = verdict,
    };
}

test "abba_strobe: detects regressions (exit 2), speedups (exit 0), and checksum mismatches (exit 3)" {
    const alloc = std.testing.allocator;

    const SimEnv = struct {
        now: u64 = 0,
        cost_a: u64 = 100,
        cost_b: u64 = 100,
        result_b: u64 = 42,

        fn clock(self: *@This()) u64 {
            return self.now;
        }
        fn runA(self: *@This()) u64 {
            self.now += self.cost_a;
            return 42;
        }
        fn runB(self: *@This()) u64 {
            self.now += self.cost_b;
            return self.result_b;
        }
    };

    // Case 1: B is faster (75ns vs 100ns) with matching checksum -> ok (exit 0)
    var fast = SimEnv{ .cost_a = 100, .cost_b = 75 };
    const r_fast = try runAbbaWithClock(
        alloc,
        .{ .rounds = 8, .iters_per_sample = 10, .max_regression_ratio = 1.05 },
        &fast,
        SimEnv.clock,
        &fast,
        SimEnv.runA,
        SimEnv.runB,
    );
    try std.testing.expectEqual(Verdict.ok, r_fast.verdict);
    try std.testing.expectEqual(@as(u8, 0), r_fast.verdict.exitCode());
    try std.testing.expect(r_fast.ratio_b_over_a < 0.8);

    // Case 2: B regressed (130ns vs 100ns) -> regressed (exit 2)
    var slow = SimEnv{ .cost_a = 100, .cost_b = 130 };
    const r_slow = try runAbbaWithClock(
        alloc,
        .{ .rounds = 8, .iters_per_sample = 10, .max_regression_ratio = 1.05 },
        &slow,
        SimEnv.clock,
        &slow,
        SimEnv.runA,
        SimEnv.runB,
    );
    try std.testing.expectEqual(Verdict.regressed, r_slow.verdict);
    try std.testing.expectEqual(@as(u8, 2), r_slow.verdict.exitCode());

    // Case 3: B is faster but computes wrong checksum -> checksum_mismatch (exit 3)
    var broken = SimEnv{ .cost_a = 100, .cost_b = 20, .result_b = 99 };
    const r_broken = try runAbbaWithClock(
        alloc,
        .{ .rounds = 4, .iters_per_sample = 5 },
        &broken,
        SimEnv.clock,
        &broken,
        SimEnv.runA,
        SimEnv.runB,
    );
    try std.testing.expectEqual(Verdict.checksum_mismatch, r_broken.verdict);
    try std.testing.expectEqual(@as(u8, 3), r_broken.verdict.exitCode());
}
