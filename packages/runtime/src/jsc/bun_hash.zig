//! The hashes behind `Bun.hash`, shared by both runtimes.
const std = @import("std");

/// Runs the hash that `Bun.hash` numbers `algo`: 0 wyhash, 1 crc32, 2 adler32,
/// 3 cityHash32, 4 cityHash64, 5 murmur32v3, 6 murmur64v2, 7 xxHash32,
/// 8 xxHash64, 9 xxHash3, 10 murmur32v2, 11 rapidhash.
pub fn hash(algo: u8, seed: u64, input: []const u8) u64 {
    return switch (algo) {
        0 => std.hash.Wyhash.hash(seed, input),
        1 => crc32(@truncate(seed), input),
        2 => std.hash.Adler32.hash(input),
        3 => std.hash.cityhash.CityHash32.hash(input),
        4 => std.hash.cityhash.CityHash64.hashWithSeed(input, seed),
        5 => std.hash.murmur.Murmur3_32.hashWithSeed(input, @truncate(seed)),
        6 => std.hash.murmur.Murmur2_64.hashWithSeed(input, seed),
        7 => std.hash.XxHash32.hash(@truncate(seed), input),
        8 => std.hash.XxHash64.hash(seed, input),
        9 => std.hash.XxHash3.hash(seed, input),
        10 => std.hash.murmur.Murmur2_32.hashWithSeed(input, @truncate(seed)),
        11 => rapidHash(seed, input),
        else => 0,
    };
}

// RapidHash — ported from Bun's `bun.deprecated.RapidHash` (src/hash/rapidhash.rs),
// inlined here rather than importing deprecated.zig (which is not build-wired and
// carries an unrelated Zig-0.17 syntax error). `Bun.hash.rapidhash` calls this
// with the default seed 0.
fn rhRead64(p: []const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}
fn rhRead32(p: []const u8) u64 {
    return std.mem.readInt(u32, p[0..4], .little);
}
fn rhMum(a: *u64, b: *u64) void {
    const r = @as(u128, a.*) * @as(u128, b.*);
    a.* = @truncate(r);
    b.* = @truncate(r >> 64);
}
fn rhMix(a: u64, b: u64) u64 {
    var ca = a;
    var cb = b;
    rhMum(&ca, &cb);
    return ca ^ cb;
}
fn rapidHash(seed: u64, input: []const u8) u64 {
    const sc = [3]u64{ 0x2d358dccaa6c78a5, 0x8bb84b93962eacc9, 0x4b33a62ed433d4a3 };
    const len = input.len;
    const len64: u64 = @intCast(len);
    var a: u64 = 0;
    var b: u64 = 0;
    var k = input;
    var is = [3]u64{ seed, 0, 0 };
    is[0] ^= rhMix(seed ^ sc[0], sc[1]) ^ len64;
    if (len <= 16) {
        if (len >= 4) {
            const d: usize = (len & 24) >> @as(u6, @intCast(len >> 3));
            const e = len - 4;
            a = (rhRead32(k) << 32) | rhRead32(k[e..]);
            b = (rhRead32(k[d..]) << 32) | rhRead32(k[e - d ..]);
        } else if (len > 0) {
            a = (@as(u64, k[0]) << 56) | (@as(u64, k[len >> 1]) << 32) | @as(u64, k[len - 1]);
        }
    } else {
        var remain = len;
        if (len > 48) {
            is[1] = is[0];
            is[2] = is[0];
            while (remain >= 96) {
                var i: usize = 0;
                while (i < 6) : (i += 1) {
                    const m1 = rhRead64(k[8 * i * 2 ..]);
                    const m2 = rhRead64(k[8 * (i * 2 + 1) ..]);
                    is[i % 3] = rhMix(m1 ^ sc[i % 3], m2 ^ is[i % 3]);
                }
                k = k[96..];
                remain -= 96;
            }
            if (remain >= 48) {
                var i: usize = 0;
                while (i < 3) : (i += 1) {
                    const m1 = rhRead64(k[8 * i * 2 ..]);
                    const m2 = rhRead64(k[8 * (i * 2 + 1) ..]);
                    is[i] = rhMix(m1 ^ sc[i], m2 ^ is[i]);
                }
                k = k[48..];
                remain -= 48;
            }
            is[0] ^= is[1] ^ is[2];
        }
        if (remain > 16) {
            is[0] = rhMix(rhRead64(k) ^ sc[2], rhRead64(k[8..]) ^ is[0] ^ sc[1]);
            if (remain > 32) {
                is[0] = rhMix(rhRead64(k[16..]) ^ sc[2], rhRead64(k[24..]) ^ is[0]);
            }
        }
        a = rhRead64(input[len - 16 ..]);
        b = rhRead64(input[len - 8 ..]);
    }
    a ^= sc[1];
    b ^= is[0];
    rhMum(&a, &b);
    return rhMix(a ^ sc[0] ^ len64, b ^ sc[1]);
}

/// The seed is the checksum of what came before `input`.
fn crc32(seed: u32, input: []const u8) u32 {
    var crc = std.hash.Crc32.init();
    crc.crc = ~seed;
    crc.update(input);
    return crc.final();
}

test "hashes match Bun" {
    const expected = [_]u64{
        0x668d5e431c3b2573, 0x0d4a1185, 0x1a0b045d,         0x19a7581a,
        0xc7920bbdbecee42f, 0x5e928f0f, 0xd3ba2368a832afce, 0xcebb6622,
        0x45ab6734b21e6968, 0xd447b1ea40e6988b, 0x44a81419, 0x58a89bdcee89c08c,
    };
    for (expected, 0..) |value, algo| try std.testing.expectEqual(value, hash(@intCast(algo), 0, "hello world"));
    try std.testing.expectEqual(3224619365169652240, hash(8, 16269921104521594740, ""));
    try std.testing.expectEqual(871334697, hash(1, 5, "abc"));
}
