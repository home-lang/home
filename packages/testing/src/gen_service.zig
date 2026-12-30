//! Checkout-token-checked `Gen` property generator service with `sometimes`
//! coverage tracking (RFC 0003 Wave 2).
//!
//! Wraps `tape.Tape` with a monotonic checkout token so a leaked `Gen` handle
//! from a finished test case fails immediately with `error.StaleCheckoutToken`
//! instead of silently corrupting the next test case's deterministic draw stream.

const std = @import("std");
const tape_mod = @import("tape.zig");

pub const GenError = tape_mod.TapeError || error{
    StaleCheckoutToken,
    InvalidRange,
};

pub const SometimesStat = struct {
    hits: u64 = 0,
    evaluations: u64 = 0,
};

/// Tracks `sometimes(label, cond)` observations across a property-test run so
/// vacuous tests that never reach an interesting branch fail loudly.
pub const CoverageTracker = struct {
    allocator: std.mem.Allocator,
    stats: std.StringHashMap(SometimesStat),

    pub fn init(allocator: std.mem.Allocator) CoverageTracker {
        return .{
            .allocator = allocator,
            .stats = std.StringHashMap(SometimesStat).init(allocator),
        };
    }

    pub fn deinit(self: *CoverageTracker) void {
        self.stats.deinit();
    }

    pub fn record(self: *CoverageTracker, label: []const u8, cond: bool) !void {
        const gop = try self.stats.getOrPut(label);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.evaluations += 1;
        if (cond) gop.value_ptr.hits += 1;
    }

    /// Returns the first `sometimes` label that was evaluated at least once
    /// but never observed `true`, or `null` if all branches were covered.
    pub fn firstUncovered(self: *const CoverageTracker) ?[]const u8 {
        var it = self.stats.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.evaluations > 0 and entry.value_ptr.hits == 0) {
                return entry.key_ptr.*;
            }
        }
        return null;
    }
};

/// Scoped checkout manager owning the active generation token for a `Tape`.
pub const GenLease = struct {
    tape: *tape_mod.Tape,
    coverage: ?*CoverageTracker = null,
    active_token: u64 = 0,
    checked_out: bool = false,

    pub fn init(tape: *tape_mod.Tape, coverage: ?*CoverageTracker) GenLease {
        return .{
            .tape = tape,
            .coverage = coverage,
        };
    }

    pub fn checkout(self: *GenLease) Gen {
        self.active_token +%= 1;
        if (self.active_token == 0) self.active_token = 1;
        self.checked_out = true;
        return .{
            .lease = self,
            .token = self.active_token,
        };
    }

    pub fn checkin(self: *GenLease, gen: Gen) GenError!void {
        if (!self.checked_out or gen.token != self.active_token) {
            return error.StaleCheckoutToken;
        }
        self.checked_out = false;
    }
};

pub const Gen = struct {
    lease: *GenLease,
    token: u64,

    fn ensureValid(self: Gen) GenError!void {
        if (!self.lease.checked_out or self.token != self.lease.active_token) {
            return error.StaleCheckoutToken;
        }
    }

    pub fn bool_(self: Gen) GenError!bool {
        try self.ensureValid();
        return (try self.lease.tape.pick(2)) == 1;
    }

    pub fn rangeI64(self: Gen, min_val: i64, max_val: i64) GenError!i64 {
        try self.ensureValid();
        if (min_val > max_val) return error.InvalidRange;
        const span_u128: u128 = @intCast(@as(i128, max_val) - @as(i128, min_val) + 1);
        if (span_u128 > std.math.maxInt(u64)) return error.InvalidRange;
        const offset = try self.lease.tape.pick(@intCast(span_u128));
        return @intCast(@as(i128, min_val) + @as(i128, offset));
    }

    pub fn asciiStringAlloc(self: Gen, allocator: std.mem.Allocator, max_len: usize) GenError![]u8 {
        try self.ensureValid();
        const len: usize = @intCast(try self.lease.tape.pick(@intCast(max_len + 1)));
        const out = try allocator.alloc(u8, len);
        errdefer allocator.free(out);
        for (out) |*ch| {
            // Printable ASCII 'a'..'z' (choice 0 -> 'a' so shrinking simplifies strings).
            const offset: u8 = @intCast(try self.lease.tape.pick(26));
            ch.* = 'a' + offset;
        }
        return out;
    }

    pub fn sometimes(self: Gen, label: []const u8, cond: bool) GenError!void {
        try self.ensureValid();
        if (self.lease.coverage) |cov| {
            try cov.record(label, cond);
        }
    }
};

test "gen_service: enforces checkout token and tracks sometimes coverage" {
    const alloc = std.testing.allocator;
    var t = tape_mod.Tape.initSeed(alloc, 0xC0FFEE);
    defer t.deinit();

    var cov = CoverageTracker.init(alloc);
    defer cov.deinit();

    var lease = GenLease.init(&t, &cov);
    const g1 = lease.checkout();

    for (0..32) |_| {
        const x = try g1.rangeI64(-10, 10);
        try g1.sometimes("negative_branch", x < 0);
        try g1.sometimes("impossible_branch", x > 100);
    }

    const s = try g1.asciiStringAlloc(alloc, 8);
    defer alloc.free(s);
    try std.testing.expect(s.len <= 8);

    try lease.checkin(g1);

    // Using `g1` after checkin MUST fail with StaleCheckoutToken.
    try std.testing.expectError(error.StaleCheckoutToken, g1.bool_());

    // Starting a new checkout invalidates old tokens too.
    const g2 = lease.checkout();
    try std.testing.expectError(error.StaleCheckoutToken, g1.rangeI64(0, 5));
    _ = try g2.bool_();
    try lease.checkin(g2);

    // `sometimes` caught the vacuous branch.
    try std.testing.expectEqualStrings("impossible_branch", cov.firstUncovered().?);
}
