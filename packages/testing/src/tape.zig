//! Deterministic property-testing `Tape`, automatic shrinking, and `hm1_` replay tokens,
//! inspired by Blood's `std.Tape` and `bt1_` token codec (RFC 0003).
//!
//! Choice `0` always represents the simplest / healthy path so shrinking automatically
//! minimizes numeric inputs and strips away unnecessary injected faults.

const std = @import("std");

pub const MAX_TOKEN_DRAWS: usize = 1_048_576;
pub const TOKEN_PREFIX: []const u8 = "hm1_";

pub const TapeError = error{
    DriftedReplay,
    InvalidToken,
    TokenTooLarge,
    OutOfMemory,
};

fn splitMix64(state: *u64) u64 {
    state.* +%= 0x9e3779b97f4a7c15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

pub const Tape = struct {
    allocator: std.mem.Allocator,
    mode: enum { generate, replay },
    prng_state: u64 = 0,
    draws: std.ArrayList(u64) = .empty,
    replay_source: []const u64 = &.{},
    cursor: usize = 0,
    drifted: bool = false,

    pub fn initSeed(allocator: std.mem.Allocator, seed: u64) Tape {
        return .{
            .allocator = allocator,
            .mode = .generate,
            .prng_state = seed,
        };
    }

    pub fn initReplay(allocator: std.mem.Allocator, recorded: []const u64) Tape {
        return .{
            .allocator = allocator,
            .mode = .replay,
            .replay_source = recorded,
        };
    }

    pub fn deinit(self: *Tape) void {
        self.draws.deinit(self.allocator);
    }

    pub fn drawU64(self: *Tape) TapeError!u64 {
        switch (self.mode) {
            .generate => {
                const v = splitMix64(&self.prng_state);
                try self.draws.append(self.allocator, v);
                return v;
            },
            .replay => {
                if (self.cursor >= self.replay_source.len) {
                    self.drifted = true;
                    return error.DriftedReplay;
                }
                const v = self.replay_source[self.cursor];
                self.cursor += 1;
                return v;
            },
        }
    }

    /// Draw a value in `[0, limit)` (returns `0` when `limit <= 1`).
    /// Records the bounded value so shrinking operates monotonically in `[0, limit)`.
    pub fn pick(self: *Tape, limit: u64) TapeError!u64 {
        switch (self.mode) {
            .generate => {
                const raw = splitMix64(&self.prng_state);
                const val: u64 = if (limit <= 1) 0 else raw % limit;
                try self.draws.append(self.allocator, val);
                return val;
            },
            .replay => {
                if (self.cursor >= self.replay_source.len) {
                    self.drifted = true;
                    return error.DriftedReplay;
                }
                const raw = self.replay_source[self.cursor];
                self.cursor += 1;
                return if (limit <= 1) 0 else raw % limit;
            },
        }
    }

    /// Draw a value in `[lo, hi]` inclusive.
    pub fn uintSpan(self: *Tape, lo: u64, hi: u64) TapeError!u64 {
        if (hi <= lo) return lo;
        const span = hi - lo;
        if (span == std.math.maxInt(u64)) return try self.drawU64();
        return lo + try self.pick(span + 1);
    }

    pub fn drawBool(self: *Tape) TapeError!bool {
        return (try self.pick(2)) != 0;
    }

    pub fn recordedDraws(self: *const Tape) []const u64 {
        return if (self.mode == .generate) self.draws.items else self.replay_source[0..self.cursor];
    }

    /// Strict replay check: every draw in the replay token must have been consumed.
    pub fn checkStrictExhausted(self: *const Tape) TapeError!void {
        if (self.mode == .replay and (self.drifted or self.cursor != self.replay_source.len)) {
            return error.DriftedReplay;
        }
    }
};

/// Encode a draw tape into a copy-pasteable `hm1_...` base64url token.
pub fn encodeTokenAlloc(allocator: std.mem.Allocator, draws: []const u64) TapeError![]u8 {
    if (draws.len > MAX_TOKEN_DRAWS) return error.TokenTooLarge;
    const raw_len = 4 + draws.len * 8;
    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);

    std.mem.writeInt(u32, raw[0..4], @intCast(draws.len), .little);
    for (draws, 0..) |d, i| {
        std.mem.writeInt(u64, raw[4 + i * 8 ..][0..8], d, .little);
    }

    const enc_len = std.base64.url_safe_no_pad.Encoder.calcSize(raw_len);
    const out = try allocator.alloc(u8, TOKEN_PREFIX.len + enc_len);
    @memcpy(out[0..TOKEN_PREFIX.len], TOKEN_PREFIX);
    _ = std.base64.url_safe_no_pad.Encoder.encode(out[TOKEN_PREFIX.len..], raw);
    return out;
}

/// Decode an `hm1_...` replay token back into its exact `[]u64` draw sequence.
pub fn decodeTokenAlloc(allocator: std.mem.Allocator, token: []const u8) TapeError![]u64 {
    if (!std.mem.startsWith(u8, token, TOKEN_PREFIX)) return error.InvalidToken;
    const payload = token[TOKEN_PREFIX.len..];
    const raw_len = std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(payload) catch return error.InvalidToken;
    if (raw_len < 4) return error.InvalidToken;

    const raw = try allocator.alloc(u8, raw_len);
    defer allocator.free(raw);
    std.base64.url_safe_no_pad.Decoder.decode(raw, payload) catch return error.InvalidToken;

    const count = std.mem.readInt(u32, raw[0..4], .little);
    if (count > MAX_TOKEN_DRAWS) return error.TokenTooLarge;
    if (raw_len != 4 + @as(usize, count) * 8) return error.InvalidToken;

    const out = try allocator.alloc(u64, count);
    for (out, 0..) |*slot, i| {
        slot.* = std.mem.readInt(u64, raw[4 + i * 8 ..][0..8], .little);
    }
    return out;
}

/// Shrink a failing draw tape toward smaller values (especially `0`) while preserving failure.
/// `predicate(tape)` returns `true` when the property PASSES and `false` when it FAILS.
pub fn shrinkFailingDrawsAlloc(
    allocator: std.mem.Allocator,
    initial_draws: []const u64,
    predicate: *const fn (*Tape) bool,
    max_probes: usize,
) !struct { draws: []u64, probes: usize } {
    var best = try allocator.dupe(u64, initial_draws);
    errdefer allocator.free(best);
    var candidate = try allocator.dupe(u64, initial_draws);
    defer allocator.free(candidate);

    var probes: usize = 0;

    // Pass 1: try zeroing each draw directly, then binary-searching each non-zero draw down.
    for (0..best.len) |idx| {
        if (probes >= max_probes) break;
        if (best[idx] == 0) continue;

        // First test 0 directly (fast path for shrinking away faults / large ints).
        @memcpy(candidate, best);
        candidate[idx] = 0;
        probes += 1;
        if (failsOn(allocator, candidate, predicate)) {
            best[idx] = 0;
            continue;
        }

        // Binary search in `[0, best[idx])` for the minimal failing draw value.
        var lo: u64 = 0;
        var hi: u64 = best[idx];
        while (lo + 1 < hi and probes < max_probes) {
            const mid = lo + (hi - lo) / 2;
            @memcpy(candidate, best);
            candidate[idx] = mid;
            probes += 1;
            if (failsOn(allocator, candidate, predicate)) {
                hi = mid;
                best[idx] = mid;
            } else {
                lo = mid;
            }
        }
    }

    return .{ .draws = best, .probes = probes };
}

fn failsOn(allocator: std.mem.Allocator, draws: []const u64, predicate: *const fn (*Tape) bool) bool {
    var t = Tape.initReplay(allocator, draws);
    defer t.deinit();
    const ok = predicate(&t);
    return !ok and !t.drifted;
}

test "Tape: pagination property shrinks failure to minimal counterexample and round-trips hm1_ token" {
    const allocator = std.testing.allocator;
    const paginationProp = struct {
        fn check(t: *Tape) bool {
            const rows = t.pick(1000) catch return true;
            const pages = rows / 25;
            return pages * 25 >= rows;
        }
    }.check;

    // Seed 0 triggers a failing input; shrinker reduces it down to `rows == 1`.
    var initial = Tape.initSeed(allocator, 0);
    defer initial.deinit();
    try std.testing.expect(!paginationProp(&initial));

    const shrunk = try shrinkFailingDrawsAlloc(allocator, initial.recordedDraws(), paginationProp, 256);
    defer allocator.free(shrunk.draws);
    try std.testing.expectEqual(@as(u64, 1), shrunk.draws[0] % 1000);

    // Round-trip `hm1_` replay token and confirm strict replay reproduces failure.
    const token = try encodeTokenAlloc(allocator, shrunk.draws);
    defer allocator.free(token);
    try std.testing.expect(std.mem.startsWith(u8, token, "hm1_"));

    const decoded = try decodeTokenAlloc(allocator, token);
    defer allocator.free(decoded);
    var replay = Tape.initReplay(allocator, decoded);
    defer replay.deinit();
    try std.testing.expect(!paginationProp(&replay));
    try replay.checkStrictExhausted();
}
