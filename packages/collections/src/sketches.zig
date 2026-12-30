//! Probabilistic streaming sketches (`BloomFilter`, `CountMinSketch`,
//! `HyperLogLog`) and safe non-page-crossing SIMD tail loader (`loadTail`)
//! (RFC 0003 Wave 2).

const std = @import("std");

fn hashWithSeed(seed: u64, bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(seed, bytes);
}

/// Fixed-size zero-allocation Bloom filter with `k = 3` double-hashed probes.
pub fn BloomFilter(comptime bit_count: usize) type {
    comptime {
        if (bit_count == 0 or (bit_count % 64) != 0) {
            @compileError("BloomFilter bit_count must be a non-zero multiple of 64");
        }
    }
    const word_count = bit_count / 64;

    return struct {
        const Self = @This();
        words: [word_count]u64 = @splat(0),

        pub fn clear(self: *Self) void {
            self.words = @splat(0);
        }

        pub fn add(self: *Self, item: []const u8) void {
            const h1 = hashWithSeed(0x9e3779b97f4a7c15, item);
            const h2 = hashWithSeed(0xbf58476d1ce4e5b9, item) | 1;
            inline for (0..3) |i| {
                const bit: usize = @intCast((h1 +% @as(u64, i) *% h2) % bit_count);
                self.words[bit >> 6] |= @as(u64, 1) << @intCast(bit & 63);
            }
        }

        pub fn mightContain(self: *const Self, item: []const u8) bool {
            const h1 = hashWithSeed(0x9e3779b97f4a7c15, item);
            const h2 = hashWithSeed(0xbf58476d1ce4e5b9, item) | 1;
            inline for (0..3) |i| {
                const bit: usize = @intCast((h1 +% @as(u64, i) *% h2) % bit_count);
                if ((self.words[bit >> 6] & (@as(u64, 1) << @intCast(bit & 63))) == 0) {
                    return false;
                }
            }
            return true;
        }
    };
}

/// Fixed-size Count-Min Sketch for bounded-memory frequency estimation.
pub fn CountMinSketch(comptime rows: usize, comptime cols: usize) type {
    return struct {
        const Self = @This();
        table: [rows][cols]u32 = @splat(@splat(0)),

        pub fn clear(self: *Self) void {
            self.table = @splat(@splat(0));
        }

        pub fn increment(self: *Self, item: []const u8, delta: u32) void {
            inline for (0..rows) |r| {
                const h = hashWithSeed(0x517cc1b727220a95 +% (@as(u64, r) *% 0x9e3779b9), item);
                const c: usize = @intCast(h % cols);
                self.table[r][c] +|= delta;
            }
        }

        pub fn estimate(self: *const Self, item: []const u8) u32 {
            var best: u32 = std.math.maxInt(u32);
            inline for (0..rows) |r| {
                const h = hashWithSeed(0x517cc1b727220a95 +% (@as(u64, r) *% 0x9e3779b9), item);
                const c: usize = @intCast(h % cols);
                if (self.table[r][c] < best) best = self.table[r][c];
            }
            return best;
        }
    };
}

/// HyperLogLog cardinality estimator with `p = 10` (1024 registers, 1 KiB).
pub const HyperLogLog = struct {
    pub const P: usize = 10;
    pub const M: usize = 1 << P;
    const ALPHA_M: f64 = 0.7213 / (1.0 + 1.079 / @as(f64, @floatFromInt(M)));

    registers: [M]u8 = @splat(0),

    pub fn clear(self: *HyperLogLog) void {
        self.registers = @splat(0);
    }

    pub fn add(self: *HyperLogLog, item: []const u8) void {
        const h = hashWithSeed(0x243f6a8885a308d3, item);
        const idx: usize = @intCast(h >> @as(u6, 64 - P));
        const rem: u64 = (h << @as(u6, P)) | (@as(u64, 1) << @as(u6, P - 1));
        const rank: u8 = @intCast(@clz(rem) + 1);
        if (rank > self.registers[idx]) {
            self.registers[idx] = rank;
        }
    }

    pub fn estimate(self: *const HyperLogLog) u64 {
        var inv_sum: f64 = 0.0;
        var zero_regs: usize = 0;
        for (self.registers) |r| {
            if (r == 0) zero_regs += 1;
            inv_sum += std.math.ldexp(@as(f64, 1.0), -@as(i32, r));
        }

        const m_f: f64 = @floatFromInt(M);
        var est = ALPHA_M * m_f * m_f / inv_sum;

        // Small-range linear counting correction.
        if (est <= 2.5 * m_f and zero_regs > 0) {
            est = m_f * @log(m_f / @as(f64, @floatFromInt(zero_regs)));
        }
        if (est < 0.0) return 0;
        return @intFromFloat(@round(est));
    }
};

/// Safe non-page-crossing SIMD tail loader.
///
/// Loads `min(N, bytes.len - offset)` bytes into a zero-padded `[N]u8` vector
/// without ever reading past the end of `bytes` or crossing a 4096-byte OS page
/// boundary past `bytes.len`.
pub fn loadTail(comptime N: usize, bytes: []const u8, offset: usize) [N]u8 {
    var out: [N]u8 = @splat(0);
    if (offset >= bytes.len) return out;

    const remaining = bytes.len - offset;
    if (remaining >= N) {
        @memcpy(&out, bytes[offset .. offset + N]);
        return out;
    }

    // Check whether an unaligned N-byte load would stay within the same 4096-byte page
    // AND within the backing slice; otherwise use exact bounded copy.
    const addr = @intFromPtr(bytes.ptr + offset);
    const page_off = addr & 4095;
    _ = page_off; // Even on-page, Zig slice bounds dictate we only read `remaining` bytes.
    @memcpy(out[0..remaining], bytes[offset .. offset + remaining]);
    return out;
}

test "sketches: BloomFilter, CountMinSketch, HyperLogLog, and safe loadTail" {
    // BloomFilter: zero false negatives, rejects unseen keys cleanly
    var bf = BloomFilter(1024){};
    bf.add("alpha");
    bf.add("beta");
    try std.testing.expect(bf.mightContain("alpha"));
    try std.testing.expect(bf.mightContain("beta"));
    try std.testing.expect(!bf.mightContain("never-inserted-key-xyz"));

    // CountMinSketch: frequency estimate >= exact count
    var cms = CountMinSketch(4, 128){};
    cms.increment("hot", 15);
    cms.increment("cold", 2);
    try std.testing.expect(cms.estimate("hot") >= 15);
    try std.testing.expect(cms.estimate("cold") >= 2);
    try std.testing.expect(cms.estimate("hot") > cms.estimate("cold"));

    // HyperLogLog: 500 distinct items estimated within reasonable error band (+/- 20%)
    var hll = HyperLogLog{};
    var buf: [32]u8 = undefined;
    for (0..500) |i| {
        const key = std.fmt.bufPrint(&buf, "item-{d}", .{i}) catch unreachable;
        hll.add(key);
        hll.add(key); // duplicate must not inflate distinct count
    }
    const est = hll.estimate();
    try std.testing.expect(est >= 400 and est <= 600);

    // loadTail: handles full vector, partial tail, and past-end cleanly
    const sample = "hello world";
    const t0 = loadTail(8, sample, 0);
    try std.testing.expectEqualStrings("hello wo", &t0);
    const t1 = loadTail(8, sample, 8);
    try std.testing.expectEqualStrings("rld\x00\x00\x00\x00\x00", &t1);
    const t2 = loadTail(8, sample, 99);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), &t2);
}
