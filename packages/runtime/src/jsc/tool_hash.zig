//! The algorithms behind Bun.hash.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

/// In the order of `HASHES` in tool_bun_extras.js.
const Algorithm = enum(u8) {
    wyhash,
    adler32,
    crc32,
    cityHash32,
    cityHash64,
    xxHash32,
    xxHash64,
    xxHash3,
    murmur32v2,
    murmur32v3,
    murmur64v2,
    rapidhash,
};

fn hash(algorithm: Algorithm, seed: u64, bytes: []const u8) u64 {
    const short: u32 = @truncate(seed);
    return switch (algorithm) {
        .wyhash => std.hash.Wyhash.hash(seed, bytes),
        .adler32 => std.hash.Adler32.hash(bytes),
        .crc32 => crc32(short, bytes),
        .cityHash32 => std.hash.CityHash32.hash(bytes),
        .cityHash64 => std.hash.CityHash64.hashWithSeed(bytes, seed),
        .xxHash32 => std.hash.XxHash32.hash(short, bytes),
        .xxHash64 => std.hash.XxHash64.hash(seed, bytes),
        .xxHash3 => std.hash.XxHash3.hash(seed, bytes),
        .murmur32v2 => std.hash.murmur.Murmur2_32.hashWithSeed(bytes, short),
        .murmur32v3 => std.hash.murmur.Murmur3_32.hashWithSeed(bytes, short),
        .murmur64v2 => std.hash.murmur.Murmur2_64.hashWithSeed(bytes, seed),
        .rapidhash => RapidHash.hash(seed, bytes),
    };
}

/// zlib's crc32(): the seed is the checksum of the bytes before these.
fn crc32(seed: u32, bytes: []const u8) u32 {
    var state: std.hash.Crc32 = .{ .crc = ~seed };
    state.update(bytes);
    return state.final();
}

/// Bun's copy of rapidhash v1, from src/bun_core/deprecated.zig.
const RapidHash = struct {
    const secret: [3]u64 = .{ 0x2d358dccaa6c78a5, 0x8bb84b93962eacc9, 0x4b33a62ed433d4a3 };

    fn hash(seed: u64, input: []const u8) u64 {
        const len = input.len;
        var a: u64 = 0;
        var b: u64 = 0;
        var k = input;
        var is: [3]u64 = .{ seed, 0, 0 };
        is[0] ^= mix(seed ^ secret[0], secret[1]) ^ len;

        if (len <= 16) {
            if (len >= 4) {
                const d: u64 = ((len & 24) >> @intCast(len >> 3));
                const e = len - 4;
                a = (r32(k) << 32) | r32(k[e..]);
                b = ((r32(k[d..]) << 32) | r32(k[(e - d)..]));
            } else if (len > 0) {
                a = (@as(u64, k[0]) << 56) | (@as(u64, k[len >> 1]) << 32) | @as(u64, k[len - 1]);
            }
        } else {
            var remain = len;
            if (len > 48) {
                is[1] = is[0];
                is[2] = is[0];
                while (remain >= 96) {
                    inline for (0..6) |i| {
                        const m1 = r64(k[8 * i * 2 ..]);
                        const m2 = r64(k[8 * (i * 2 + 1) ..]);
                        is[i % 3] = mix(m1 ^ secret[i % 3], m2 ^ is[i % 3]);
                    }
                    k = k[96..];
                    remain -= 96;
                }
                if (remain >= 48) {
                    inline for (0..3) |i| {
                        const m1 = r64(k[8 * i * 2 ..]);
                        const m2 = r64(k[8 * (i * 2 + 1) ..]);
                        is[i] = mix(m1 ^ secret[i], m2 ^ is[i]);
                    }
                    k = k[48..];
                    remain -= 48;
                }
                is[0] ^= is[1] ^ is[2];
            }
            if (remain > 16) {
                is[0] = mix(r64(k) ^ secret[2], r64(k[8..]) ^ is[0] ^ secret[1]);
                if (remain > 32) is[0] = mix(r64(k[16..]) ^ secret[2], r64(k[24..]) ^ is[0]);
            }
            a = r64(input[len - 16 ..]);
            b = r64(input[len - 8 ..]);
        }

        const product = @as(u128, a ^ secret[1]) * (b ^ is[0]);
        const low: u64 = @truncate(product);
        const high: u64 = @truncate(product >> 64);
        return mix(low ^ secret[0] ^ len, high ^ secret[1]);
    }

    inline fn mix(a: u64, b: u64) u64 {
        const product = @as(u128, a) * b;
        return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
    }
    inline fn r64(p: []const u8) u64 {
        return std.mem.readInt(u64, p[0..8], .little);
    }
    inline fn r32(p: []const u8) u64 {
        return std.mem.readInt(u32, p[0..4], .little);
    }
};

/// The bytes of a Uint8Array argument.
fn bytesOf(ctx: *types.JSContextRef, value: ?*types.JSValue) ?[]const u8 {
    if (value == null or api.JSValueGetTypedArrayType(ctx, value, null) != .kJSTypedArrayTypeUint8Array) return null;
    const object = api.JSValueToObject(ctx, value, null) orelse return null;
    const len = api.JSObjectGetTypedArrayLength(ctx, object, null);
    if (len == 0) return "";
    const pointer = api.JSObjectGetTypedArrayBytesPtr(ctx, object, null) orelse return null;
    const base: [*]const u8 = @ptrCast(pointer);
    return base[api.JSObjectGetTypedArrayByteOffset(ctx, object, null)..][0..len];
}

/// (algorithm, bytes, seedHigh, seedLow) => [high, low]
fn hashNative(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, args: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4) return api.JSValueMakeNull(c);
    const bytes = bytesOf(c, args[1]) orelse return api.JSValueMakeNull(c);
    const algorithm: Algorithm = @fromBackingInt(@as(u8, @intFromFloat(api.JSValueToNumber(c, args[0], null))));
    const high: u32 = @intFromFloat(api.JSValueToNumber(c, args[2], null));
    const low: u32 = @intFromFloat(api.JSValueToNumber(c, args[3], null));
    const result = hash(algorithm, @as(u64, high) << 32 | low, bytes);
    var parts = [_]?*types.JSValue{
        api.JSValueMakeNumber(c, @floatFromInt(result >> 32)),
        api.JSValueMakeNumber(c, @floatFromInt(result & 0xffffffff)),
    };
    return @ptrCast(api.JSObjectMakeArray(c, parts.len, &parts, null));
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_hash", hashNative);
}

test "known hashes" {
    try std.testing.expectEqual(@as(u64, 1019145960556548909), hash(.wyhash, 0, "hello"));
    try std.testing.expectEqual(@as(u64, 907060870), hash(.crc32, 0, "hello"));
    try std.testing.expectEqual(@as(u64, 10760762337991515389), hash(.xxHash3, 0, "hello"));
    try std.testing.expectEqual(@as(u64, 9166712279701818032), hash(.rapidhash, 0, "hello"));
}
