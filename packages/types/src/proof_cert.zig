//! Minimal, zero-dependency proof-certificate rechecker kernel (RFC 0002 Phase 3).
//!
//! Design principle (from Anthropic's Rattle / AnTT `antt-core`):
//! The abstract interpreter, difference-logic solver, and optimizer are UNTRUSTED
//! proof generators. Every discharged obligation emits a self-contained
//! `Certificate` listing:
//!   1. The local `Premise` facts assumed at the program point,
//!   2. The claimed atomic `Claim`, and
//!   3. An explicit `Witness` (e.g., telescoping `diff_chain` edge indices or
//!      interval arithmetic bounds).
//!
//! This kernel imports ONLY `std`, runs no graph search or abstract
//! interpretation, and independently checks every witness step directly in
//! checked `i128` arithmetic. Any tampered, broken, or out-of-bounds witness
//! is unconditionally rejected.

const std = @import("std");

pub const ArithOp = enum {
    add,
    sub,
    mul,

    pub fn symbol(self: ArithOp) []const u8 {
        return switch (self) {
            .add => "+",
            .sub => "-",
            .mul => "*",
        };
    }
};

pub const Premise = union(enum) {
    interval: struct { term: []const u8, min: i128, max: i128 },
    diff: struct { lhs: []const u8, rhs: []const u8, k: i128 },
    non_zero: struct { term: []const u8 },
    non_null: struct { term: []const u8 },
    neq: struct { lhs: []const u8, rhs: []const u8 },

    pub fn deinit(self: Premise, allocator: std.mem.Allocator) void {
        switch (self) {
            .interval => |iv| allocator.free(iv.term),
            .diff => |d| {
                allocator.free(d.lhs);
                allocator.free(d.rhs);
            },
            .non_zero => |nz| allocator.free(nz.term),
            .non_null => |nn| allocator.free(nn.term),
            .neq => |nq| {
                allocator.free(nq.lhs);
                allocator.free(nq.rhs);
            },
        }
    }
};

pub const Claim = union(enum) {
    const_true: void,
    diff_leq: struct { lhs: []const u8, rhs: []const u8, k: i128 },
    var_ge: struct { term: []const u8, c: i128 },
    var_le: struct { term: []const u8, c: i128 },
    non_zero: struct { term: []const u8 },
    non_null: struct { term: []const u8 },
    no_overflow_i64: struct { op: ArithOp, l_min: i128, l_max: i128, r_min: i128, r_max: i128 },

    pub fn deinit(self: Claim, allocator: std.mem.Allocator) void {
        switch (self) {
            .diff_leq => |d| {
                allocator.free(d.lhs);
                allocator.free(d.rhs);
            },
            .var_ge => |v| allocator.free(v.term),
            .var_le => |v| allocator.free(v.term),
            .non_zero => |v| allocator.free(v.term),
            .non_null => |v| allocator.free(v.term),
            .const_true, .no_overflow_i64 => {},
        }
    }
};

pub const Witness = union(enum) {
    /// Trivial constant identity / reflexivity (e.g. `x - x <= 0` when `k >= 0`, `true`).
    const_true: void,
    /// Single interval premise directly entails `var_ge`, `var_le`, or `non_zero`.
    interval_ref: usize,
    /// Two interval premises directly entail `lhs - rhs <= lhs.max - rhs.min <= k`.
    interval_diff: struct { lhs_idx: usize, rhs_idx: usize },
    /// Explicit sequence of `.diff` premise indices telescoping from `claim.lhs` to `claim.rhs`
    /// whose checked sum of weights is `<= claim.k`.
    diff_chain: []const usize,
    /// Direct `.non_zero` premise index.
    non_zero_ref: usize,
    /// Direct `.non_null` premise index.
    non_null_ref: usize,
    /// Checked `i128` interval arithmetic bounds proving `no_overflow_i64`.
    overflow_bounds: void,
    /// Contradictory interval premise (`min > max`) on an unreachable path.
    unreachable_interval: usize,

    pub fn deinit(self: Witness, allocator: std.mem.Allocator) void {
        switch (self) {
            .diff_chain => |edges| if (edges.len > 0) allocator.free(edges),
            else => {},
        }
    }
};

pub const Certificate = struct {
    code: []const u8,
    function_name: []const u8,
    goal_text: []const u8,
    line: usize,
    column: usize,
    premises: []const Premise,
    claim: Claim,
    witness: Witness,

    pub fn deinit(self: *Certificate, allocator: std.mem.Allocator) void {
        allocator.free(self.function_name);
        allocator.free(self.goal_text);
        for (self.premises) |p| p.deinit(allocator);
        if (self.premises.len > 0) allocator.free(self.premises);
        self.claim.deinit(allocator);
        self.witness.deinit(allocator);
    }
};

pub const CheckError = error{
    PremiseIndexOutOfBounds,
    PremiseKindMismatch,
    TermMismatch,
    EmptyDiffChain,
    BrokenDiffChain,
    BoundNotImplied,
    ArithmeticOverflow,
    IntervalContainsZero,
    IntervalNotEmpty,
    OverflowPossible,
    InvalidWitnessForClaim,
};

pub const RecheckFailure = struct {
    cert_index: usize,
    err: CheckError,
};

pub const RecheckResult = struct {
    total: usize = 0,
    verified: usize = 0,
    rejected: usize = 0,
    first_failure: ?RecheckFailure = null,

    pub fn allVerified(self: RecheckResult) bool {
        return self.rejected == 0;
    }
};

/// Independent minimal kernel: verify a single `Certificate` purely from its
/// stated `premises`, `claim`, and `witness`. Zero search, zero allocations.
pub fn verifyCertificate(cert: *const Certificate) CheckError!void {
    // Special case: contradictory interval premise proves any claim on an unreachable path.
    if (cert.witness == .unreachable_interval) {
        const idx = cert.witness.unreachable_interval;
        if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
        const p = cert.premises[idx];
        if (p != .interval) return error.PremiseKindMismatch;
        if (p.interval.min <= p.interval.max) return error.IntervalNotEmpty;
        return;
    }

    switch (cert.claim) {
        .const_true => {
            if (cert.witness != .const_true) return error.InvalidWitnessForClaim;
        },
        .var_ge => |claim| {
            if (cert.witness != .interval_ref) return error.InvalidWitnessForClaim;
            const idx = cert.witness.interval_ref;
            if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
            const p = cert.premises[idx];
            if (p != .interval) return error.PremiseKindMismatch;
            if (!std.mem.eql(u8, p.interval.term, claim.term)) return error.TermMismatch;
            if (p.interval.min < claim.c) return error.BoundNotImplied;
        },
        .var_le => |claim| {
            if (cert.witness != .interval_ref) return error.InvalidWitnessForClaim;
            const idx = cert.witness.interval_ref;
            if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
            const p = cert.premises[idx];
            if (p != .interval) return error.PremiseKindMismatch;
            if (!std.mem.eql(u8, p.interval.term, claim.term)) return error.TermMismatch;
            if (p.interval.max > claim.c) return error.BoundNotImplied;
        },
        .non_zero => |claim| switch (cert.witness) {
            .non_zero_ref => |idx| {
                if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
                const p = cert.premises[idx];
                if (p != .non_zero) return error.PremiseKindMismatch;
                if (!std.mem.eql(u8, p.non_zero.term, claim.term)) return error.TermMismatch;
            },
            .interval_ref => |idx| {
                if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
                const p = cert.premises[idx];
                if (p != .interval) return error.PremiseKindMismatch;
                if (!std.mem.eql(u8, p.interval.term, claim.term)) return error.TermMismatch;
                if (p.interval.min <= 0 and p.interval.max >= 0) return error.IntervalContainsZero;
            },
            else => return error.InvalidWitnessForClaim,
        },
        .non_null => |claim| {
            if (cert.witness != .non_null_ref) return error.InvalidWitnessForClaim;
            const idx = cert.witness.non_null_ref;
            if (idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
            const p = cert.premises[idx];
            if (p != .non_null) return error.PremiseKindMismatch;
            if (!std.mem.eql(u8, p.non_null.term, claim.term)) return error.TermMismatch;
        },
        .diff_leq => |claim| switch (cert.witness) {
            .const_true => {
                // Reflexivity: `x - x <= k` holds iff `0 <= k`.
                if (!std.mem.eql(u8, claim.lhs, claim.rhs)) return error.TermMismatch;
                if (claim.k < 0) return error.BoundNotImplied;
            },
            .interval_diff => |pair| {
                if (pair.lhs_idx >= cert.premises.len or pair.rhs_idx >= cert.premises.len) {
                    return error.PremiseIndexOutOfBounds;
                }
                const lp = cert.premises[pair.lhs_idx];
                const rp = cert.premises[pair.rhs_idx];
                if (lp != .interval or rp != .interval) return error.PremiseKindMismatch;
                if (!std.mem.eql(u8, lp.interval.term, claim.lhs)) return error.TermMismatch;
                if (!std.mem.eql(u8, rp.interval.term, claim.rhs)) return error.TermMismatch;
                const diff = std.math.sub(i128, lp.interval.max, rp.interval.min) catch return error.ArithmeticOverflow;
                if (diff > claim.k) return error.BoundNotImplied;
            },
            .diff_chain => |edges| {
                if (edges.len == 0) return error.EmptyDiffChain;
                var cur_term: []const u8 = claim.lhs;
                var sum: i128 = 0;
                for (edges) |edge_idx| {
                    if (edge_idx >= cert.premises.len) return error.PremiseIndexOutOfBounds;
                    const p = cert.premises[edge_idx];
                    if (p != .diff) return error.PremiseKindMismatch;
                    if (!std.mem.eql(u8, p.diff.lhs, cur_term)) return error.BrokenDiffChain;
                    sum = std.math.add(i128, sum, p.diff.k) catch return error.ArithmeticOverflow;
                    cur_term = p.diff.rhs;
                }
                if (!std.mem.eql(u8, cur_term, claim.rhs)) return error.BrokenDiffChain;
                if (sum > claim.k) return error.BoundNotImplied;
            },
            else => return error.InvalidWitnessForClaim,
        },
        .no_overflow_i64 => |claim| {
            if (cert.witness != .overflow_bounds) return error.InvalidWitnessForClaim;
            if (claim.l_min > claim.l_max or claim.r_min > claim.r_max) return error.IntervalNotEmpty;
            const lo_i64: i128 = std.math.minInt(i64);
            const hi_i64: i128 = std.math.maxInt(i64);
            switch (claim.op) {
                .add => {
                    const lo = std.math.add(i128, claim.l_min, claim.r_min) catch return error.ArithmeticOverflow;
                    const hi = std.math.add(i128, claim.l_max, claim.r_max) catch return error.ArithmeticOverflow;
                    if (lo < lo_i64 or hi > hi_i64) return error.OverflowPossible;
                },
                .sub => {
                    const lo = std.math.sub(i128, claim.l_min, claim.r_max) catch return error.ArithmeticOverflow;
                    const hi = std.math.sub(i128, claim.l_max, claim.r_min) catch return error.ArithmeticOverflow;
                    if (lo < lo_i64 or hi > hi_i64) return error.OverflowPossible;
                },
                .mul => {
                    const corners = [4]i128{
                        std.math.mul(i128, claim.l_min, claim.r_min) catch return error.ArithmeticOverflow,
                        std.math.mul(i128, claim.l_min, claim.r_max) catch return error.ArithmeticOverflow,
                        std.math.mul(i128, claim.l_max, claim.r_min) catch return error.ArithmeticOverflow,
                        std.math.mul(i128, claim.l_max, claim.r_max) catch return error.ArithmeticOverflow,
                    };
                    for (corners) |c| {
                        if (c < lo_i64 or c > hi_i64) return error.OverflowPossible;
                    }
                },
            }
        },
    }
}

pub const CertificateBundle = struct {
    source_path: []const u8,
    certificates: std.ArrayList(Certificate),

    pub fn init(source_path: []const u8) CertificateBundle {
        return .{
            .source_path = source_path,
            .certificates = std.ArrayList(Certificate).empty,
        };
    }

    pub fn deinit(self: *CertificateBundle, allocator: std.mem.Allocator) void {
        for (self.certificates.items) |*cert| cert.deinit(allocator);
        self.certificates.deinit(allocator);
    }

    pub fn verifyAll(self: *const CertificateBundle) RecheckResult {
        var res = RecheckResult{ .total = self.certificates.items.len };
        for (self.certificates.items, 0..) |*cert, idx| {
            if (verifyCertificate(cert)) {
                res.verified += 1;
            } else |err| {
                res.rejected += 1;
                if (res.first_failure == null) {
                    res.first_failure = .{ .cert_index = idx, .err = err };
                }
            }
        }
        return res;
    }

    pub fn formatAlloc(self: *const CertificateBundle, allocator: std.mem.Allocator) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        const recheck = self.verifyAll();
        const header = try std.fmt.allocPrint(
            allocator,
            "# Home Proof Certificate Bundle (Phase 3 - RFC 0002)\n" ++
                "source: {s}\n" ++
                "kernel: proof_cert.verifyCertificate/v1\n" ++
                "certificates: total={d} verified={d} rejected={d}\n",
            .{ self.source_path, recheck.total, recheck.verified, recheck.rejected },
        );
        defer allocator.free(header);
        try buf.appendSlice(allocator, header);

        for (self.certificates.items, 0..) |cert, idx| {
            const c_hdr = try std.fmt.allocPrint(
                allocator,
                "\n[cert #{d}] code={s} fn={s} loc={s}:{d}:{d} goal=\"{s}\"\n",
                .{ idx, cert.code, cert.function_name, self.source_path, cert.line, cert.column, cert.goal_text },
            );
            defer allocator.free(c_hdr);
            try buf.appendSlice(allocator, c_hdr);

            for (cert.premises, 0..) |p, pi| {
                const ps = switch (p) {
                    .interval => |iv| try std.fmt.allocPrint(allocator, "  p{d}: interval({s} in [{d}, {d}])\n", .{ pi, iv.term, iv.min, iv.max }),
                    .diff => |d| try std.fmt.allocPrint(allocator, "  p{d}: diff({s} - {s} <= {d})\n", .{ pi, d.lhs, d.rhs, d.k }),
                    .non_zero => |nz| try std.fmt.allocPrint(allocator, "  p{d}: non_zero({s})\n", .{ pi, nz.term }),
                    .non_null => |nn| try std.fmt.allocPrint(allocator, "  p{d}: non_null({s})\n", .{ pi, nn.term }),
                    .neq => |nq| try std.fmt.allocPrint(allocator, "  p{d}: neq({s}, {s})\n", .{ pi, nq.lhs, nq.rhs }),
                };
                defer allocator.free(ps);
                try buf.appendSlice(allocator, ps);
            }

            const cs = switch (cert.claim) {
                .const_true => try std.fmt.allocPrint(allocator, "  claim: const_true\n", .{}),
                .diff_leq => |d| try std.fmt.allocPrint(allocator, "  claim: diff_leq({s} - {s} <= {d})\n", .{ d.lhs, d.rhs, d.k }),
                .var_ge => |v| try std.fmt.allocPrint(allocator, "  claim: var_ge({s} >= {d})\n", .{ v.term, v.c }),
                .var_le => |v| try std.fmt.allocPrint(allocator, "  claim: var_le({s} <= {d})\n", .{ v.term, v.c }),
                .non_zero => |v| try std.fmt.allocPrint(allocator, "  claim: non_zero({s})\n", .{v.term}),
                .non_null => |v| try std.fmt.allocPrint(allocator, "  claim: non_null({s})\n", .{v.term}),
                .no_overflow_i64 => |o| try std.fmt.allocPrint(
                    allocator,
                    "  claim: no_overflow_i64([{d}, {d}] {s} [{d}, {d}])\n",
                    .{ o.l_min, o.l_max, o.op.symbol(), o.r_min, o.r_max },
                ),
            };
            defer allocator.free(cs);
            try buf.appendSlice(allocator, cs);

            switch (cert.witness) {
                .const_true => try buf.appendSlice(allocator, "  witness: const_true\n"),
                .interval_ref => |pi| {
                    const ws = try std.fmt.allocPrint(allocator, "  witness: interval_ref(p{d})\n", .{pi});
                    defer allocator.free(ws);
                    try buf.appendSlice(allocator, ws);
                },
                .interval_diff => |pair| {
                    const ws = try std.fmt.allocPrint(allocator, "  witness: interval_diff(p{d}, p{d})\n", .{ pair.lhs_idx, pair.rhs_idx });
                    defer allocator.free(ws);
                    try buf.appendSlice(allocator, ws);
                },
                .diff_chain => |edges| {
                    try buf.appendSlice(allocator, "  witness: diff_chain([");
                    for (edges, 0..) |ei, j| {
                        if (j > 0) try buf.appendSlice(allocator, ", ");
                        const es = try std.fmt.allocPrint(allocator, "p{d}", .{ei});
                        defer allocator.free(es);
                        try buf.appendSlice(allocator, es);
                    }
                    try buf.appendSlice(allocator, "])\n");
                },
                .non_zero_ref => |pi| {
                    const ws = try std.fmt.allocPrint(allocator, "  witness: non_zero_ref(p{d})\n", .{pi});
                    defer allocator.free(ws);
                    try buf.appendSlice(allocator, ws);
                },
                .non_null_ref => |pi| {
                    const ws = try std.fmt.allocPrint(allocator, "  witness: non_null_ref(p{d})\n", .{pi});
                    defer allocator.free(ws);
                    try buf.appendSlice(allocator, ws);
                },
                .overflow_bounds => try buf.appendSlice(allocator, "  witness: overflow_bounds\n"),
                .unreachable_interval => |pi| {
                    const ws = try std.fmt.allocPrint(allocator, "  witness: unreachable_interval(p{d})\n", .{pi});
                    defer allocator.free(ws);
                    try buf.appendSlice(allocator, ws);
                },
            }
        }

        return buf.toOwnedSlice(allocator);
    }
};

pub fn defaultOutputPath(allocator: std.mem.Allocator, base_path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}.home.cert", .{base_path});
}
