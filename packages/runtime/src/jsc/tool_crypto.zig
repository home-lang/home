//! OS entropy and managed streaming SHA-256 for the repository tool.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const Sha256 = std.crypto.hash.sha2.Sha256;
const state_length = 32 + 64 + 1 + 8;

// A canonical private state carries no allocator, pointer, struct padding or
// uninitialized tail bytes. JS owns its lifetime; copying it forks the digest.
fn encodeState(hasher: *const Sha256) [state_length]u8 {
    var bytes: [state_length]u8 = @splat(0);
    for (hasher.s, 0..) |word, index| std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .big);
    @memcpy(bytes[32..][0..hasher.buf_len], hasher.buf[0..hasher.buf_len]);
    bytes[96] = hasher.buf_len;
    std.mem.writeInt(u64, bytes[97..105], hasher.total_len, .big);
    return bytes;
}

fn decodeState(bytes: *const [state_length]u8) ?Sha256 {
    if (bytes[96] >= 64) return null;
    var hasher = Sha256.init(.{});
    for (&hasher.s, 0..) |*word, index| word.* = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .big);
    hasher.buf_len = bytes[96];
    hasher.total_len = std.mem.readInt(u64, bytes[97..105], .big);
    if (hasher.total_len % 64 != hasher.buf_len) return null;
    @memcpy(hasher.buf[0..hasher.buf_len], bytes[32..][0..hasher.buf_len]);
    return hasher;
}

fn managedBytes(ctx: *types.JSContextRef, bytes: []const u8, exception: api.ExceptionRef) ?*types.JSValue {
    const result = api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, bytes.len, exception) orelse return null;
    if (bytes.len == 0) return @ptrCast(result);
    const raw = api.JSObjectGetTypedArrayBytesPtr(ctx, result, exception) orelse return null;
    @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
    return @ptrCast(result);
}

fn sha256(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const mode = api.JSValueToNumber(c, args[0], exception);
    if (mode == 0 and count == 1) {
        const hasher = Sha256.init(.{});
        return managedBytes(c, &encodeState(&hasher), exception);
    }
    if ((mode != 1 and mode != 2) or count != (if (mode == 1) @as(usize, 3) else 2) or
        args[1] == null or api.JSValueGetTypedArrayType(c, args[1], exception) != .kJSTypedArrayTypeUint8Array)
        return api.JSValueMakeBoolean(c, false);
    const state = api.JSValueToObject(c, args[1], exception) orelse return null;
    if (api.JSObjectGetTypedArrayByteLength(c, state, exception) != state_length) return api.JSValueMakeBoolean(c, false);
    const state_offset = api.JSObjectGetTypedArrayByteOffset(c, state, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, state, exception) orelse return null;
    // Decode before another JS call can invalidate the borrowed managed view.
    const state_bytes: *const [state_length]u8 = @ptrCast(@as([*]const u8, @ptrCast(raw)) + state_offset);
    var hasher = decodeState(state_bytes) orelse return api.JSValueMakeBoolean(c, false);
    if (mode == 2) {
        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        return managedBytes(c, &digest, exception);
    }
    if (args[2] == null or api.JSValueGetTypedArrayType(c, args[2], exception) != .kJSTypedArrayTypeUint8Array)
        return api.JSValueMakeBoolean(c, false);
    const input = api.JSValueToObject(c, args[2], exception) orelse return null;
    const length = api.JSObjectGetTypedArrayByteLength(c, input, exception);
    const offset = api.JSObjectGetTypedArrayByteOffset(c, input, exception);
    if (length != 0) {
        const input_raw = api.JSObjectGetTypedArrayBytesPtr(c, input, exception) orelse return null;
        // JSC returns the backing buffer pointer; consume only the view window.
        hasher.update(@as([*]const u8, @ptrCast(input_raw))[offset..][0..length]);
    }
    const next = encodeState(&hasher);
    const target_offset = api.JSObjectGetTypedArrayByteOffset(c, state, exception);
    const target = api.JSObjectGetTypedArrayBytesPtr(c, state, exception) orelse return null;
    @memcpy(@as([*]u8, @ptrCast(target))[target_offset..][0..state_length], &next);
    return api.JSValueMakeBoolean(c, true);
}

fn randomBytes(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count != 1 or args[0] == null or api.JSValueGetTypedArrayType(c, args[0], exception) != .kJSTypedArrayTypeUint8Array)
        return api.JSValueMakeBoolean(c, false);
    const object = api.JSValueToObject(c, args[0], exception) orelse return api.JSValueMakeBoolean(c, false);
    const length = api.JSObjectGetTypedArrayByteLength(c, object, exception);
    if (length == 0) return api.JSValueMakeBoolean(c, true);
    const offset = api.JSObjectGetTypedArrayByteOffset(c, object, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, object, exception) orelse return api.JSValueMakeBoolean(c, false);
    const bytes: [*]u8 = @ptrCast(raw);
    // Unlike Io.random, randomSecure never substitutes a weak seed when the
    // OS entropy source fails. No JS calls occur while the borrowed view is held.
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(bytes[offset..][0..length]) catch return api.JSValueMakeBoolean(c, false);
    return api.JSValueMakeBoolean(c, true);
}

fn sliceFromUint8Array(ctx: *types.JSContextRef, val: ?*types.JSValue, exception: api.ExceptionRef) ?[]const u8 {
    const v = val orelse return null;
    if (api.JSValueGetTypedArrayType(ctx, v, exception) != .kJSTypedArrayTypeUint8Array) return null;
    const obj = api.JSValueToObject(ctx, v, exception) orelse return null;
    const length = api.JSObjectGetTypedArrayByteLength(ctx, obj, exception);
    if (length == 0) return &.{};
    const offset = api.JSObjectGetTypedArrayByteOffset(ctx, obj, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, exception) orelse return null;
    return @as([*]const u8, @ptrCast(raw))[offset..][0..length];
}

fn md4Hash(data: []const u8) [16]u8 {
    var a0: u32 = 0x67452301;
    var b0: u32 = 0xefcdab89;
    var c0: u32 = 0x98badcfe;
    var d0: u32 = 0x10325476;

    const processBlock = struct {
        fn run(block: *const [64]u8, s_a: *u32, s_b: *u32, s_c: *u32, s_d: *u32) void {
            var x: [16]u32 = undefined;
            for (0..16) |i| {
                x[i] = std.mem.readInt(u32, block[i * 4 ..][0..4], .little);
            }
            var a = s_a.*;
            var b = s_b.*;
            var c = s_c.*;
            var d = s_d.*;

            const r1_s = [4]u5{ 3, 7, 11, 19 };
            for (0..16) |i| {
                const f = (b & c) | ((~b) & d);
                const tmp = std.math.rotl(u32, a +% f +% x[i], r1_s[i & 3]);
                a = d;
                d = c;
                c = b;
                b = tmp;
            }
            const r2_idx = [16]usize{ 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15 };
            const r2_s = [4]u5{ 3, 5, 9, 13 };
            for (0..16) |i| {
                const g = (b & c) | (b & d) | (c & d);
                const tmp = std.math.rotl(u32, a +% g +% x[r2_idx[i]] +% 0x5a827999, r2_s[i & 3]);
                a = d;
                d = c;
                c = b;
                b = tmp;
            }
            const r3_idx = [16]usize{ 0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15 };
            const r3_s = [4]u5{ 3, 9, 11, 15 };
            for (0..16) |i| {
                const h = b ^ c ^ d;
                const tmp = std.math.rotl(u32, a +% h +% x[r3_idx[i]] +% 0x6ed9eba1, r3_s[i & 3]);
                a = d;
                d = c;
                c = b;
                b = tmp;
            }
            s_a.* +%= a;
            s_b.* +%= b;
            s_c.* +%= c;
            s_d.* +%= d;
        }
    }.run;

    var pos: usize = 0;
    while (pos + 64 <= data.len) : (pos += 64) {
        processBlock(data[pos..][0..64], &a0, &b0, &c0, &d0);
    }
    var tail: [128]u8 = @splat(0);
    const rem = data.len - pos;
    @memcpy(tail[0..rem], data[pos..]);
    tail[rem] = 0x80;
    const total_len: usize = if (rem < 56) 64 else 128;
    const bit_len: u64 = @as(u64, @intCast(data.len)) *% 8;
    std.mem.writeInt(u64, tail[total_len - 8 ..][0..8], bit_len, .little);
    processBlock(tail[0..64], &a0, &b0, &c0, &d0);
    if (total_len == 128) processBlock(tail[64..128], &a0, &b0, &c0, &d0);

    var out: [16]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], a0, .little);
    std.mem.writeInt(u32, out[4..8], b0, .little);
    std.mem.writeInt(u32, out[8..12], c0, .little);
    std.mem.writeInt(u32, out[12..16], d0, .little);
    return out;
}

fn cryptoHash(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if ((count != 2 and count != 3) or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const alg_num = api.JSValueToNumber(c, args[0], exception);
    const data = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (alg_num == 1) {
        var out: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        std.crypto.hash.Sha1.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 2) {
        var out: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 3) {
        var out: [std.crypto.hash.sha2.Sha384.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha384.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 4) {
        var out: [std.crypto.hash.sha2.Sha512.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha512.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 5) {
        var out: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 6) {
        var out: [std.crypto.hash.sha3.Sha3_256.digest_length]u8 = undefined;
        std.crypto.hash.sha3.Sha3_256.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 7) {
        var out: [std.crypto.hash.sha3.Sha3_384.digest_length]u8 = undefined;
        std.crypto.hash.sha3.Sha3_384.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 8) {
        var out: [std.crypto.hash.sha3.Sha3_512.digest_length]u8 = undefined;
        std.crypto.hash.sha3.Sha3_512.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 9) {
        var out: [std.crypto.hash.blake2.Blake2b512.digest_length]u8 = undefined;
        std.crypto.hash.blake2.Blake2b512.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 10) {
        var out: [std.crypto.hash.blake2.Blake2s256.digest_length]u8 = undefined;
        std.crypto.hash.blake2.Blake2s256.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 11) {
        var out: [std.crypto.hash.sha2.Sha224.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha224.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 12) {
        var out: [std.crypto.hash.sha2.Sha512_256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha512_256.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 13) {
        var out = md4Hash(data);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 14) {
        var out: [std.crypto.hash.sha3.Sha3_224.digest_length]u8 = undefined;
        std.crypto.hash.sha3.Sha3_224.hash(data, &out, .{});
        return managedBytes(c, &out, exception);
    } else if (alg_num == 15 or alg_num == 16) {
        const default_len: usize = if (alg_num == 15) 16 else 32;
        var out_len: usize = default_len;
        if (count >= 3 and args[2] != null and !api.JSValueIsUndefined(c, args[2])) {
            const len_f = api.JSValueToNumber(c, args[2], exception);
            if (!std.math.isFinite(len_f) or len_f < 0 or len_f > 64 * 1024 * 1024)
                return api.JSValueMakeBoolean(c, false);
            out_len = @intFromFloat(len_f);
        }
        const out_obj = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, out_len, exception) orelse return null;
        if (out_len > 0) {
            const raw = api.JSObjectGetTypedArrayBytesPtr(c, out_obj, exception) orelse return null;
            const out_slice = @as([*]u8, @ptrCast(raw))[0..out_len];
            if (alg_num == 15) {
                var h = std.crypto.hash.sha3.Shake128.init(.{});
                h.update(data);
                h.squeeze(out_slice);
            } else {
                var h = std.crypto.hash.sha3.Shake256.init(.{});
                h.update(data);
                h.squeeze(out_slice);
            }
        }
        return @ptrCast(out_obj);
    }
    return api.JSValueMakeBoolean(c, false);
}

fn cryptoHmac(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count != 3 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const alg_num = api.JSValueToNumber(c, args[0], exception);
    const key = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const data = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (alg_num == 1) {
        const Hmac = std.crypto.auth.hmac.HmacSha1;
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 2) {
        const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 3) {
        const Hmac = std.crypto.auth.hmac.sha2.HmacSha384;
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 4) {
        const Hmac = std.crypto.auth.hmac.sha2.HmacSha512;
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 5) {
        const Hmac = std.crypto.auth.hmac.HmacMd5;
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 6) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.sha3.Sha3_256);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 7) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.sha3.Sha3_384);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 8) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.sha3.Sha3_512);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 9) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.blake2.Blake2b512);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 10) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.blake2.Blake2s256);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 11) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.sha2.Sha224);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    } else if (alg_num == 12) {
        const Hmac = std.crypto.auth.hmac.Hmac(std.crypto.hash.sha2.Sha512_256);
        var out: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&out, data, key);
        return managedBytes(c, &out, exception);
    }
    return api.JSValueMakeBoolean(c, false);
}

fn cryptoPbkdf2(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count != 5 or args[0] == null or args[3] == null or args[4] == null) return api.JSValueMakeBoolean(c, false);
    const alg_num = api.JSValueToNumber(c, args[0], exception);
    const password = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const salt = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    const rounds_f = api.JSValueToNumber(c, args[3], exception);
    const keylen_f = api.JSValueToNumber(c, args[4], exception);
    if (!std.math.isFinite(rounds_f) or rounds_f < 1 or rounds_f > 10_000_000) return api.JSValueMakeBoolean(c, false);
    if (!std.math.isFinite(keylen_f) or keylen_f < 0 or keylen_f > 1024 * 1024) return api.JSValueMakeBoolean(c, false);
    const rounds: u32 = @intFromFloat(rounds_f);
    const keylen: usize = @intFromFloat(keylen_f);
    const allocator = std.heap.smp_allocator;
    const dk = allocator.alloc(u8, keylen) catch return api.JSValueMakeBoolean(c, false);
    defer allocator.free(dk);
    if (alg_num == 1) {
        std.crypto.pwhash.pbkdf2(dk, password, salt, rounds, std.crypto.auth.hmac.HmacSha1) catch return api.JSValueMakeBoolean(c, false);
    } else if (alg_num == 2) {
        std.crypto.pwhash.pbkdf2(dk, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha256) catch return api.JSValueMakeBoolean(c, false);
    } else if (alg_num == 3) {
        std.crypto.pwhash.pbkdf2(dk, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha384) catch return api.JSValueMakeBoolean(c, false);
    } else if (alg_num == 4) {
        std.crypto.pwhash.pbkdf2(dk, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha512) catch return api.JSValueMakeBoolean(c, false);
    } else {
        return api.JSValueMakeBoolean(c, false);
    }
    return managedBytes(c, dk, exception);
}

fn cryptoHkdf(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count != 5 or args[0] == null or args[4] == null) return api.JSValueMakeBoolean(c, false);
    const alg_num = api.JSValueToNumber(c, args[0], exception);
    const ikm = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const salt = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    const info = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
    const keylen_f = api.JSValueToNumber(c, args[4], exception);
    if (!std.math.isFinite(keylen_f) or keylen_f < 0 or keylen_f > 255 * 64) return api.JSValueMakeBoolean(c, false);
    const keylen: usize = @intFromFloat(keylen_f);
    const allocator = std.heap.smp_allocator;
    const out = allocator.alloc(u8, keylen) catch return api.JSValueMakeBoolean(c, false);
    defer allocator.free(out);
    if (alg_num == 1) {
        const Hkdf = std.crypto.kdf.hkdf.Hkdf(std.crypto.auth.hmac.HmacSha1);
        if (keylen > 255 * Hkdf.prk_length) return api.JSValueMakeBoolean(c, false);
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(out, info, prk);
    } else if (alg_num == 2) {
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
        if (keylen > 255 * Hkdf.prk_length) return api.JSValueMakeBoolean(c, false);
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(out, info, prk);
    } else if (alg_num == 3) {
        const Hkdf = std.crypto.kdf.hkdf.Hkdf(std.crypto.auth.hmac.sha2.HmacSha384);
        if (keylen > 255 * Hkdf.prk_length) return api.JSValueMakeBoolean(c, false);
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(out, info, prk);
    } else if (alg_num == 4) {
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha512;
        if (keylen > 255 * Hkdf.prk_length) return api.JSValueMakeBoolean(c, false);
        const prk = Hkdf.extract(salt, ikm);
        Hkdf.expand(out, info, prk);
    } else {
        return api.JSValueMakeBoolean(c, false);
    }
    return managedBytes(c, out, exception);
}

fn cryptoTimingSafeEqual(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count != 2) return api.JSValueMakeBoolean(c, false);
    const a = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeBoolean(c, false);
    const b = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (a.len != b.len) return api.JSValueMakeBoolean(c, false);
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return api.JSValueMakeBoolean(c, diff == 0);
}

// Pure FIPS-197 AES-192 block cipher (12 rounds, 192-bit key) to complement
// Zig's std.crypto.core.aes.{Aes128,Aes256} for AES-192-GCM and RFC 3394 AES-192-KW.
const aes_sbox: [256]u8 = .{
    0x63, 0x7c, 0x77, 0x7b, 0xf2, 0x6b, 0x6f, 0xc5, 0x30, 0x01, 0x67, 0x2b, 0xfe, 0xd7, 0xab, 0x76,
    0xca, 0x82, 0xc9, 0x7d, 0xfa, 0x59, 0x47, 0xf0, 0xad, 0xd4, 0xa2, 0xaf, 0x9c, 0xa4, 0x72, 0xc0,
    0xb7, 0xfd, 0x93, 0x26, 0x36, 0x3f, 0xf7, 0xcc, 0x34, 0xa5, 0xe5, 0xf1, 0x71, 0xd8, 0x31, 0x15,
    0x04, 0xc7, 0x23, 0xc3, 0x18, 0x96, 0x05, 0x9a, 0x07, 0x12, 0x80, 0xe2, 0xeb, 0x27, 0xb2, 0x75,
    0x09, 0x83, 0x2c, 0x1a, 0x1b, 0x6e, 0x5a, 0xa0, 0x52, 0x3b, 0xd6, 0xb3, 0x29, 0xe3, 0x2f, 0x84,
    0x53, 0xd1, 0x00, 0xed, 0x20, 0xfc, 0xb1, 0x5b, 0x6a, 0xcb, 0xbe, 0x39, 0x4a, 0x4c, 0x58, 0xcf,
    0xd0, 0xef, 0xaa, 0xfb, 0x43, 0x4d, 0x33, 0x85, 0x45, 0xf9, 0x02, 0x7f, 0x50, 0x3c, 0x9f, 0xa8,
    0x51, 0xa3, 0x40, 0x8f, 0x92, 0x9d, 0x38, 0xf5, 0xbc, 0xb6, 0xda, 0x21, 0x10, 0xff, 0xf3, 0xd2,
    0xcd, 0x0c, 0x13, 0xec, 0x5f, 0x97, 0x44, 0x17, 0xc4, 0xa7, 0x7e, 0x3d, 0x64, 0x5d, 0x19, 0x73,
    0x60, 0x81, 0x4f, 0xdc, 0x22, 0x2a, 0x90, 0x88, 0x46, 0xee, 0xb8, 0x14, 0xde, 0x5e, 0x0b, 0xdb,
    0xe0, 0x32, 0x3a, 0x0a, 0x49, 0x06, 0x24, 0x5c, 0xc2, 0xd3, 0xac, 0x62, 0x91, 0x95, 0xe4, 0x79,
    0xe7, 0xc8, 0x37, 0x6d, 0x8d, 0xd5, 0x4e, 0xa9, 0x6c, 0x56, 0xf4, 0xea, 0x65, 0x7a, 0xae, 0x08,
    0xba, 0x78, 0x25, 0x2e, 0x1c, 0xa6, 0xb4, 0xc6, 0xe8, 0xdd, 0x74, 0x1f, 0x4b, 0xbd, 0x8b, 0x8a,
    0x70, 0x3e, 0xb5, 0x66, 0x48, 0x03, 0xf6, 0x0e, 0x61, 0x35, 0x57, 0xb9, 0x86, 0xc1, 0x1d, 0x9e,
    0xe1, 0xf8, 0x98, 0x11, 0x69, 0xd9, 0x8e, 0x94, 0x9b, 0x1e, 0x87, 0xe9, 0xce, 0x55, 0x28, 0xdf,
    0x8c, 0xa1, 0x89, 0x0d, 0xbf, 0xe6, 0x42, 0x68, 0x41, 0x99, 0x2d, 0x0f, 0xb0, 0x54, 0xbb, 0x16,
};

const aes_inv_sbox: [256]u8 = .{
    0x52, 0x09, 0x6a, 0xd5, 0x30, 0x36, 0xa5, 0x38, 0xbf, 0x40, 0xa3, 0x9e, 0x81, 0xf3, 0xd7, 0xfb,
    0x7c, 0xe3, 0x39, 0x82, 0x9b, 0x2f, 0xff, 0x87, 0x34, 0x8e, 0x43, 0x44, 0xc4, 0xde, 0xe9, 0xcb,
    0x54, 0x7b, 0x94, 0x32, 0xa6, 0xc2, 0x23, 0x3d, 0xee, 0x4c, 0x95, 0x0b, 0x42, 0xfa, 0xc3, 0x4e,
    0x08, 0x2e, 0xa1, 0x66, 0x28, 0xd9, 0x24, 0xb2, 0x76, 0x5b, 0xa2, 0x49, 0x6d, 0x8b, 0xd1, 0x25,
    0x72, 0xf8, 0xf6, 0x64, 0x86, 0x68, 0x98, 0x16, 0xd4, 0xa4, 0x5c, 0xcc, 0x5d, 0x65, 0xb6, 0x92,
    0x6c, 0x70, 0x48, 0x50, 0xfd, 0xed, 0xb9, 0xda, 0x5e, 0x15, 0x46, 0x57, 0xa7, 0x8d, 0x9d, 0x84,
    0x90, 0xd8, 0xab, 0x00, 0x8c, 0xbc, 0xd3, 0x0a, 0xf7, 0xe4, 0x58, 0x05, 0xb8, 0xb3, 0x45, 0x06,
    0xd0, 0x2c, 0x1e, 0x8f, 0xca, 0x3f, 0x0f, 0x02, 0xc1, 0xaf, 0xbd, 0x03, 0x01, 0x13, 0x8a, 0x6b,
    0x3a, 0x91, 0x11, 0x41, 0x4f, 0x67, 0xdc, 0xea, 0x97, 0xf2, 0xcf, 0xce, 0xf0, 0xb4, 0xe6, 0x73,
    0x96, 0xac, 0x74, 0x22, 0xe7, 0xad, 0x35, 0x85, 0xe2, 0xf9, 0x37, 0xe8, 0x1c, 0x75, 0xdf, 0x6e,
    0x47, 0xf1, 0x1a, 0x71, 0x1d, 0x29, 0xc5, 0x89, 0x6f, 0xb7, 0x62, 0x0e, 0xaa, 0x18, 0xbe, 0x1b,
    0xfc, 0x56, 0x3e, 0x4b, 0xc6, 0xd2, 0x79, 0x20, 0x9a, 0xdb, 0xc0, 0xfe, 0x78, 0xcd, 0x5a, 0xf4,
    0x1f, 0xdd, 0xa8, 0x33, 0x88, 0x07, 0xc7, 0x31, 0xb1, 0x12, 0x10, 0x59, 0x27, 0x80, 0xec, 0x5f,
    0x60, 0x51, 0x7f, 0xa9, 0x19, 0xb5, 0x4a, 0x0d, 0x2d, 0xe5, 0x7a, 0x9f, 0x93, 0xc9, 0x9c, 0xef,
    0xa0, 0xe0, 0x3b, 0x4d, 0xae, 0x2a, 0xf5, 0xb0, 0xc8, 0xeb, 0xbb, 0x3c, 0x83, 0x53, 0x99, 0x61,
    0x17, 0x2b, 0x04, 0x7e, 0xba, 0x77, 0xd6, 0x26, 0xe1, 0x69, 0x14, 0x63, 0x55, 0x21, 0x0c, 0x7d,
};

fn gfMul(a_in: u8, b_in: u8) u8 {
    var a = a_in;
    var b = b_in;
    var p: u8 = 0;
    for (0..8) |_| {
        if ((b & 1) != 0) p ^= a;
        const hi = (a & 0x80) != 0;
        a <<= 1;
        if (hi) a ^= 0x1b;
        b >>= 1;
    }
    return p;
}

const Aes192 = struct {
    pub const key_bits = 192;
    pub const block = struct {
        pub const block_length = 16;
    };
    round_keys: [13][16]u8,

    pub fn initEnc(key: [24]u8) Aes192 {
        const rcon = [_]u8{ 0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80 };
        var w: [52][4]u8 = undefined;
        for (0..6) |i| {
            w[i] = key[i * 4 ..][0..4].*;
        }
        var i: usize = 6;
        while (i < 52) : (i += 1) {
            var temp = w[i - 1];
            if (i % 6 == 0) {
                const t0 = temp[0];
                temp[0] = aes_sbox[temp[1]] ^ rcon[(i / 6) - 1];
                temp[1] = aes_sbox[temp[2]];
                temp[2] = aes_sbox[temp[3]];
                temp[3] = aes_sbox[t0];
            }
            for (0..4) |j| w[i][j] = w[i - 6][j] ^ temp[j];
        }
        var rk: [13][16]u8 = undefined;
        for (0..13) |r| {
            for (0..4) |c| {
                rk[r][c * 4 ..][0..4].* = w[r * 4 + c];
            }
        }
        return .{ .round_keys = rk };
    }

    pub fn encrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var s: [16]u8 = undefined;
        for (0..16) |i| s[i] = src[i] ^ self.round_keys[0][i];
        for (1..12) |r| {
            // SubBytes
            for (0..16) |i| s[i] = aes_sbox[s[i]];
            // ShiftRows (column-major layout: row = i % 4, col = i / 4)
            var t: [16]u8 = undefined;
            for (0..4) |col| {
                t[col * 4 + 0] = s[col * 4 + 0];
                t[col * 4 + 1] = s[((col + 1) % 4) * 4 + 1];
                t[col * 4 + 2] = s[((col + 2) % 4) * 4 + 2];
                t[col * 4 + 3] = s[((col + 3) % 4) * 4 + 3];
            }
            // MixColumns + AddRoundKey
            for (0..4) |col| {
                const a0 = t[col * 4 + 0];
                const a1 = t[col * 4 + 1];
                const a2 = t[col * 4 + 2];
                const a3 = t[col * 4 + 3];
                s[col * 4 + 0] = gfMul(a0, 2) ^ gfMul(a1, 3) ^ a2 ^ a3 ^ self.round_keys[r][col * 4 + 0];
                s[col * 4 + 1] = a0 ^ gfMul(a1, 2) ^ gfMul(a2, 3) ^ a3 ^ self.round_keys[r][col * 4 + 1];
                s[col * 4 + 2] = a0 ^ a1 ^ gfMul(a2, 2) ^ gfMul(a3, 3) ^ self.round_keys[r][col * 4 + 2];
                s[col * 4 + 3] = gfMul(a0, 3) ^ a1 ^ a2 ^ gfMul(a3, 2) ^ self.round_keys[r][col * 4 + 3];
            }
        }
        // Final round (SubBytes + ShiftRows + AddRoundKey, no MixColumns)
        for (0..16) |i| s[i] = aes_sbox[s[i]];
        for (0..4) |col| {
            dst[col * 4 + 0] = s[col * 4 + 0] ^ self.round_keys[12][col * 4 + 0];
            dst[col * 4 + 1] = s[((col + 1) % 4) * 4 + 1] ^ self.round_keys[12][col * 4 + 1];
            dst[col * 4 + 2] = s[((col + 2) % 4) * 4 + 2] ^ self.round_keys[12][col * 4 + 2];
            dst[col * 4 + 3] = s[((col + 3) % 4) * 4 + 3] ^ self.round_keys[12][col * 4 + 3];
        }
    }

    pub fn decrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var s: [16]u8 = undefined;
        for (0..16) |i| s[i] = src[i] ^ self.round_keys[12][i];
        var r: usize = 11;
        while (r >= 1) : (r -= 1) {
            // InvShiftRows + InvSubBytes
            var t: [16]u8 = undefined;
            for (0..4) |col| {
                t[col * 4 + 0] = aes_inv_sbox[s[col * 4 + 0]];
                t[col * 4 + 1] = aes_inv_sbox[s[((col + 3) % 4) * 4 + 1]];
                t[col * 4 + 2] = aes_inv_sbox[s[((col + 2) % 4) * 4 + 2]];
                t[col * 4 + 3] = aes_inv_sbox[s[((col + 1) % 4) * 4 + 3]];
            }
            // AddRoundKey
            for (0..16) |i| t[i] ^= self.round_keys[r][i];
            // InvMixColumns
            for (0..4) |col| {
                const a0 = t[col * 4 + 0];
                const a1 = t[col * 4 + 1];
                const a2 = t[col * 4 + 2];
                const a3 = t[col * 4 + 3];
                s[col * 4 + 0] = gfMul(a0, 0x0e) ^ gfMul(a1, 0x0b) ^ gfMul(a2, 0x0d) ^ gfMul(a3, 0x09);
                s[col * 4 + 1] = gfMul(a0, 0x09) ^ gfMul(a1, 0x0e) ^ gfMul(a2, 0x0b) ^ gfMul(a3, 0x0d);
                s[col * 4 + 2] = gfMul(a0, 0x0d) ^ gfMul(a1, 0x09) ^ gfMul(a2, 0x0e) ^ gfMul(a3, 0x0b);
                s[col * 4 + 3] = gfMul(a0, 0x0b) ^ gfMul(a1, 0x0d) ^ gfMul(a2, 0x09) ^ gfMul(a3, 0x0e);
            }
        }
        // Final round
        for (0..4) |col| {
            dst[col * 4 + 0] = aes_inv_sbox[s[col * 4 + 0]] ^ self.round_keys[0][col * 4 + 0];
            dst[col * 4 + 1] = aes_inv_sbox[s[((col + 3) % 4) * 4 + 1]] ^ self.round_keys[0][col * 4 + 1];
            dst[col * 4 + 2] = aes_inv_sbox[s[((col + 2) % 4) * 4 + 2]] ^ self.round_keys[0][col * 4 + 2];
            dst[col * 4 + 3] = aes_inv_sbox[s[((col + 1) % 4) * 4 + 3]] ^ self.round_keys[0][col * 4 + 3];
        }
    }
};

fn aes192GcmCtr(aes: Aes192, dst: []u8, src: []const u8, iv_start: [16]u8) void {
    var ctr = iv_start;
    var offset: usize = 0;
    while (offset < src.len) {
        var ks: [16]u8 = undefined;
        aes.encrypt(&ks, &ctr);
        const take = @min(16, src.len - offset);
        for (0..take) |i| dst[offset + i] = src[offset + i] ^ ks[i];
        offset += take;
        const c32 = std.mem.readInt(u32, ctr[12..16], .big);
        std.mem.writeInt(u32, ctr[12..16], c32 +% 1, .big);
    }
}

fn aes192GcmEncrypt(c_out: []u8, tag: *[16]u8, m: []const u8, ad: []const u8, npub: [12]u8, key: [24]u8) void {
    const Ghash = std.crypto.onetimeauth.Ghash;
    const aes = Aes192.initEnc(key);
    var h: [16]u8 = undefined;
    const zero: [16]u8 = @splat(0);
    aes.encrypt(&h, &zero);

    var j: [16]u8 = undefined;
    j[0..12].* = npub;
    std.mem.writeInt(u32, j[12..16], 1, .big);
    var t: [16]u8 = undefined;
    aes.encrypt(&t, &j);

    const block_count = @divCeil(ad.len, Ghash.block_length) + @divCeil(m.len, Ghash.block_length) + 1;
    var mac = Ghash.initForBlockCount(&h, block_count);
    mac.update(ad);
    mac.pad();

    std.mem.writeInt(u32, j[12..16], 2, .big);
    aes192GcmCtr(aes, c_out, m, j);
    mac.update(c_out);
    mac.pad();

    var final_block: [16]u8 = undefined;
    std.mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
    std.mem.writeInt(u64, final_block[8..16], @as(u64, m.len) * 8, .big);
    mac.update(&final_block);
    mac.final(tag);
    for (t, 0..) |x, i| tag[i] ^= x;
}

fn aes192GcmDecrypt(m_out: []u8, c_in: []const u8, tag: [16]u8, ad: []const u8, npub: [12]u8, key: [24]u8) std.crypto.errors.AuthenticationError!void {
    const Ghash = std.crypto.onetimeauth.Ghash;
    const aes = Aes192.initEnc(key);
    var h: [16]u8 = undefined;
    const zero: [16]u8 = @splat(0);
    aes.encrypt(&h, &zero);

    var j: [16]u8 = undefined;
    j[0..12].* = npub;
    std.mem.writeInt(u32, j[12..16], 1, .big);
    var t: [16]u8 = undefined;
    aes.encrypt(&t, &j);

    const block_count = @divCeil(ad.len, Ghash.block_length) + @divCeil(c_in.len, Ghash.block_length) + 1;
    var mac = Ghash.initForBlockCount(&h, block_count);
    mac.update(ad);
    mac.pad();
    mac.update(c_in);
    mac.pad();

    var final_block: [16]u8 = undefined;
    std.mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
    std.mem.writeInt(u64, final_block[8..16], @as(u64, c_in.len) * 8, .big);
    mac.update(&final_block);
    var computed_tag: [16]u8 = undefined;
    mac.final(&computed_tag);
    for (t, 0..) |x, i| computed_tag[i] ^= x;

    var diff: u8 = 0;
    for (computed_tag, tag) |a, b| diff |= a ^ b;
    if (diff != 0) {
        @memset(m_out, 0);
        return error.AuthenticationFailed;
    }

    std.mem.writeInt(u32, j[12..16], 2, .big);
    aes192GcmCtr(aes, m_out, c_in, j);
}

fn aesBlockEncrypt(key: []const u8, dst: *[16]u8, src: *const [16]u8) void {
    if (key.len == 16) {
        std.crypto.core.aes.Aes128.initEnc(key[0..16].*).encrypt(dst, src);
    } else if (key.len == 24) {
        Aes192.initEnc(key[0..24].*).encrypt(dst, src);
    } else {
        std.crypto.core.aes.Aes256.initEnc(key[0..32].*).encrypt(dst, src);
    }
}

fn aesBlockDecrypt(key: []const u8, dst: *[16]u8, src: *const [16]u8) void {
    if (key.len == 16) {
        std.crypto.core.aes.Aes128.initDec(key[0..16].*).decrypt(dst, src);
    } else if (key.len == 24) {
        Aes192.initEnc(key[0..24].*).decrypt(dst, src);
    } else {
        std.crypto.core.aes.Aes256.initDec(key[0..32].*).decrypt(dst, src);
    }
}

// RFC 3394 AES Key Wrap / Unwrap (128, 192, 256-bit KEK)
fn aesKeyWrap(kek: []const u8, plaintext: []const u8, out: []u8) void {
    const n = plaintext.len / 8;
    var a: [8]u8 = .{ 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6 };
    @memcpy(out[8..], plaintext);
    var block_in: [16]u8 = undefined;
    var block_out: [16]u8 = undefined;
    for (0..6) |j| {
        for (1..n + 1) |i| {
            block_in[0..8].* = a;
            block_in[8..16].* = out[i * 8 ..][0..8].*;
            aesBlockEncrypt(kek, &block_out, &block_in);
            const t_val: u64 = @as(u64, @intCast(n * j + i));
            const msb = std.mem.readInt(u64, block_out[0..8], .big) ^ t_val;
            std.mem.writeInt(u64, &a, msb, .big);
            out[i * 8 ..][0..8].* = block_out[8..16].*;
        }
    }
    out[0..8].* = a;
}

fn aesKeyUnwrap(kek: []const u8, ciphertext: []const u8, out: []u8) bool {
    const n = (ciphertext.len / 8) - 1;
    var a: [8]u8 = ciphertext[0..8].*;
    @memcpy(out, ciphertext[8..]);
    var block_in: [16]u8 = undefined;
    var block_out: [16]u8 = undefined;
    var j: usize = 6;
    while (j > 0) {
        j -= 1;
        var i: usize = n;
        while (i >= 1) : (i -= 1) {
            const t_val: u64 = @as(u64, @intCast(n * j + i));
            const msb = std.mem.readInt(u64, &a, .big) ^ t_val;
            std.mem.writeInt(u64, block_in[0..8], msb, .big);
            block_in[8..16].* = out[(i - 1) * 8 ..][0..8].*;
            aesBlockDecrypt(kek, &block_out, &block_in);
            a = block_out[0..8].*;
            out[(i - 1) * 8 ..][0..8].* = block_out[8..16].*;
        }
    }
    var diff: u8 = 0;
    for (a) |byte| diff |= byte ^ 0xA6;
    if (diff != 0) {
        @memset(out, 0);
        return false;
    }
    return true;
}

fn cryptoAesKw(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    // (is_wrap: bool, kek: u8[16|24|32], data: u8[])
    if (count != 3 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const is_wrap = api.JSValueToBoolean(c, args[0]);
    const kek = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const data = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (kek.len != 16 and kek.len != 24 and kek.len != 32) return api.JSValueMakeBoolean(c, false);
    if (data.len % 8 != 0) return api.JSValueMakeBoolean(c, false);

    const allocator = std.heap.smp_allocator;
    if (is_wrap) {
        if (data.len < 16) return api.JSValueMakeBoolean(c, false);
        const out = allocator.alloc(u8, data.len + 8) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        aesKeyWrap(kek, data, out);
        return managedBytes(c, out, exception);
    } else {
        if (data.len < 24) return api.JSValueMakeBoolean(c, false);
        const out = allocator.alloc(u8, data.len - 8) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        if (!aesKeyUnwrap(kek, data, out)) return api.JSValueMakeBoolean(c, false);
        return managedBytes(c, out, exception);
    }
}

fn aesGcmCtrWithKey(key: []const u8, dst: []u8, src: []const u8, iv_start: [16]u8) void {
    var ctr = iv_start;
    var offset: usize = 0;
    if (key.len == 16) {
        const aes = std.crypto.core.aes.Aes128.initEnc(key[0..16].*);
        while (offset < src.len) {
            var ks: [16]u8 = undefined;
            aes.encrypt(&ks, &ctr);
            const take = @min(16, src.len - offset);
            for (0..take) |i| dst[offset + i] = src[offset + i] ^ ks[i];
            offset += take;
            const c32 = std.mem.readInt(u32, ctr[12..16], .big);
            std.mem.writeInt(u32, ctr[12..16], c32 +% 1, .big);
        }
    } else if (key.len == 24) {
        const aes = Aes192.initEnc(key[0..24].*);
        aes192GcmCtr(aes, dst, src, iv_start);
    } else {
        const aes = std.crypto.core.aes.Aes256.initEnc(key[0..32].*);
        while (offset < src.len) {
            var ks: [16]u8 = undefined;
            aes.encrypt(&ks, &ctr);
            const take = @min(16, src.len - offset);
            for (0..take) |i| dst[offset + i] = src[offset + i] ^ ks[i];
            offset += take;
            const c32 = std.mem.readInt(u32, ctr[12..16], .big);
            std.mem.writeInt(u32, ctr[12..16], c32 +% 1, .big);
        }
    }
}

// NIST SP 800-38D Section 7.1 J0 derivation for arbitrary non-empty IV lengths.
fn aesGcmDeriveJ0(h: *const [16]u8, iv: []const u8) [16]u8 {
    var j0: [16]u8 = undefined;
    if (iv.len == 12) {
        j0[0..12].* = iv[0..12].*;
        std.mem.writeInt(u32, j0[12..16], 1, .big);
        return j0;
    }
    const Ghash = std.crypto.onetimeauth.Ghash;
    const j0_blocks = @divCeil(iv.len, Ghash.block_length) + 1;
    var j0_mac = Ghash.initForBlockCount(h, j0_blocks);
    j0_mac.update(iv);
    j0_mac.pad();
    var len_block: [16]u8 = @splat(0);
    std.mem.writeInt(u64, len_block[8..16], @as(u64, iv.len) * 8, .big);
    j0_mac.update(&len_block);
    j0_mac.final(&j0);
    return j0;
}

fn aesGcmAnyIvEncrypt(c_out: []u8, tag: *[16]u8, m: []const u8, ad: []const u8, iv: []const u8, key: []const u8) void {
    const Ghash = std.crypto.onetimeauth.Ghash;
    var h: [16]u8 = undefined;
    const zero: [16]u8 = @splat(0);
    aesBlockEncrypt(key, &h, &zero);

    var j = aesGcmDeriveJ0(&h, iv);
    var t: [16]u8 = undefined;
    aesBlockEncrypt(key, &t, &j);

    const block_count = @divCeil(ad.len, Ghash.block_length) + @divCeil(m.len, Ghash.block_length) + 1;
    var mac = Ghash.initForBlockCount(&h, block_count);
    mac.update(ad);
    mac.pad();

    const c32 = std.mem.readInt(u32, j[12..16], .big);
    std.mem.writeInt(u32, j[12..16], c32 +% 1, .big);
    aesGcmCtrWithKey(key, c_out, m, j);
    mac.update(c_out);
    mac.pad();

    var final_block: [16]u8 = undefined;
    std.mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
    std.mem.writeInt(u64, final_block[8..16], @as(u64, m.len) * 8, .big);
    mac.update(&final_block);
    mac.final(tag);
    for (t, 0..) |x, i| tag[i] ^= x;
}

fn aesGcmAnyIvDecrypt(m_out: []u8, c_in: []const u8, tag: [16]u8, ad: []const u8, iv: []const u8, key: []const u8) std.crypto.errors.AuthenticationError!void {
    const Ghash = std.crypto.onetimeauth.Ghash;
    var h: [16]u8 = undefined;
    const zero: [16]u8 = @splat(0);
    aesBlockEncrypt(key, &h, &zero);

    var j = aesGcmDeriveJ0(&h, iv);
    var t: [16]u8 = undefined;
    aesBlockEncrypt(key, &t, &j);

    const block_count = @divCeil(ad.len, Ghash.block_length) + @divCeil(c_in.len, Ghash.block_length) + 1;
    var mac = Ghash.initForBlockCount(&h, block_count);
    mac.update(ad);
    mac.pad();
    mac.update(c_in);
    mac.pad();

    var final_block: [16]u8 = undefined;
    std.mem.writeInt(u64, final_block[0..8], @as(u64, ad.len) * 8, .big);
    std.mem.writeInt(u64, final_block[8..16], @as(u64, c_in.len) * 8, .big);
    mac.update(&final_block);
    var computed_tag: [16]u8 = undefined;
    mac.final(&computed_tag);
    for (t, 0..) |x, i| computed_tag[i] ^= x;

    var diff: u8 = 0;
    for (computed_tag, tag) |a, b| diff |= a ^ b;
    if (diff != 0) {
        @memset(m_out, 0);
        return error.AuthenticationFailed;
    }

    const c32 = std.mem.readInt(u32, j[12..16], .big);
    std.mem.writeInt(u32, j[12..16], c32 +% 1, .big);
    aesGcmCtrWithKey(key, m_out, c_in, j);
}

fn cryptoAesGcm(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    // (encrypt: bool, key: u8[16|24|32], iv: u8[>=1], aad: u8[], data: u8[])
    if (count != 5 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const is_encrypt = api.JSValueToBoolean(c, args[0]);
    const key = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const iv = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    const aad = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
    const data = sliceFromUint8Array(c, args[4], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (iv.len == 0) return api.JSValueMakeBoolean(c, false);
    if (key.len != 16 and key.len != 24 and key.len != 32) return api.JSValueMakeBoolean(c, false);

    const allocator = std.heap.smp_allocator;
    if (is_encrypt) {
        const out = allocator.alloc(u8, data.len + 16) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        var tag: [16]u8 = undefined;
        if (iv.len == 12) {
            if (key.len == 16) {
                std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(out[0..data.len], &tag, data, aad, iv[0..12].*, key[0..16].*);
            } else if (key.len == 24) {
                aes192GcmEncrypt(out[0..data.len], &tag, data, aad, iv[0..12].*, key[0..24].*);
            } else {
                std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(out[0..data.len], &tag, data, aad, iv[0..12].*, key[0..32].*);
            }
        } else {
            aesGcmAnyIvEncrypt(out[0..data.len], &tag, data, aad, iv, key);
        }
        @memcpy(out[data.len..][0..16], &tag);
        return managedBytes(c, out, exception);
    } else {
        if (data.len < 16) return api.JSValueMakeBoolean(c, false);
        const ct_len = data.len - 16;
        const out = allocator.alloc(u8, ct_len) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        const tag = data[ct_len..][0..16].*;
        if (iv.len == 12) {
            if (key.len == 16) {
                std.crypto.aead.aes_gcm.Aes128Gcm.decrypt(out, data[0..ct_len], tag, aad, iv[0..12].*, key[0..16].*) catch return api.JSValueMakeBoolean(c, false);
            } else if (key.len == 24) {
                aes192GcmDecrypt(out, data[0..ct_len], tag, aad, iv[0..12].*, key[0..24].*) catch return api.JSValueMakeBoolean(c, false);
            } else {
                std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(out, data[0..ct_len], tag, aad, iv[0..12].*, key[0..32].*) catch return api.JSValueMakeBoolean(c, false);
            }
        } else {
            aesGcmAnyIvDecrypt(out, data[0..ct_len], tag, aad, iv, key) catch return api.JSValueMakeBoolean(c, false);
        }
        return managedBytes(c, out, exception);
    }
}

fn cryptoEd25519(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const op = api.JSValueToNumber(c, args[0], exception);
    const Ed25519 = std.crypto.sign.Ed25519;

    // op 0: generate keypair -> [seed(32) || pub(32)]
    if (op == 0) {
        var seed: [Ed25519.KeyPair.seed_length]u8 = undefined;
        const io = std.Io.Threaded.global_single_threaded.io();
        io.randomSecure(&seed) catch return api.JSValueMakeBoolean(c, false);
        const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return api.JSValueMakeBoolean(c, false);
        var out: [64]u8 = undefined;
        @memcpy(out[0..32], &seed);
        @memcpy(out[32..64], &kp.public_key.bytes);
        return managedBytes(c, &out, exception);
    }
    // op 1: derive public key from 32-byte seed
    if (op == 1 and count == 2) {
        const seed = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
        if (seed.len != Ed25519.KeyPair.seed_length) return api.JSValueMakeBoolean(c, false);
        const kp = Ed25519.KeyPair.generateDeterministic(seed[0..32].*) catch return api.JSValueMakeBoolean(c, false);
        return managedBytes(c, &kp.public_key.bytes, exception);
    }
    // op 2: sign(seed32, message) -> sig64
    if (op == 2 and count == 3) {
        const seed = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
        const msg = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
        if (seed.len != Ed25519.KeyPair.seed_length) return api.JSValueMakeBoolean(c, false);
        const kp = Ed25519.KeyPair.generateDeterministic(seed[0..32].*) catch return api.JSValueMakeBoolean(c, false);
        const sig = kp.sign(msg, null) catch return api.JSValueMakeBoolean(c, false);
        const sig_bytes = sig.toBytes();
        return managedBytes(c, &sig_bytes, exception);
    }
    // op 3: verify(pub32, message, sig64) -> bool
    if (op == 3 and count == 4) {
        const pub_bytes = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
        const msg = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
        const sig_bytes = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
        if (pub_bytes.len != Ed25519.PublicKey.encoded_length or sig_bytes.len != Ed25519.Signature.encoded_length) {
            return api.JSValueMakeBoolean(c, false);
        }
        const pk = Ed25519.PublicKey.fromBytes(pub_bytes[0..32].*) catch return api.JSValueMakeBoolean(c, false);
        const sig = Ed25519.Signature.fromBytes(sig_bytes[0..64].*);
        sig.verify(msg, pk) catch return api.JSValueMakeBoolean(c, false);
        return api.JSValueMakeBoolean(c, true);
    }
    return api.JSValueMakeBoolean(c, false);
}

// ---- Native RSA (std.math.big.int.Managed + OS CSPRNG + Miller-Rabin, #587) ----
const BigInt = std.math.big.int.Managed;

fn rsaReadHex(ctx: *types.JSContextRef, val: ?*types.JSValue, allocator: std.mem.Allocator) ?[]u8 {
    if (val == null or !api.JSValueIsString(ctx, val)) return null;
    const js_str = api.JSValueToStringCopy(ctx, val, null) orelse return null;
    defer api.JSStringRelease(js_str);
    const max_len = api.JSStringGetMaximumUTF8CStringSize(js_str);
    const buf = allocator.alloc(u8, max_len) catch return null;
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, max_len);
    const len = if (written > 0) written - 1 else 0;
    return allocator.realloc(buf, len) catch buf[0..len];
}

fn rsaMakeJsString(ctx: *types.JSContextRef, text: []const u8) ?*types.JSValue {
    const z = std.heap.smp_allocator.allocSentinel(u8, text.len, 0) catch return api.JSValueMakeNull(ctx);
    defer std.heap.smp_allocator.free(z);
    @memcpy(z[0..text.len], text);
    const s = api.JSStringCreateWithUTF8CString(z.ptr) orelse return api.JSValueMakeNull(ctx);
    defer api.JSStringRelease(s);
    return api.JSValueMakeString(ctx, s);
}

fn rsaSetProp(ctx: *types.JSContextRef, obj: *types.JSObject, name: [:0]const u8, val: ?*types.JSValue) void {
    const k = api.JSStringCreateWithUTF8CString(name.ptr) orelse return;
    defer api.JSStringRelease(k);
    api.JSObjectSetProperty(ctx, obj, k, val, 0, null);
}

fn bigMod(allocator: std.mem.Allocator, a: *const BigInt, m: *const BigInt) !BigInt {
    var q = try BigInt.init(allocator);
    defer q.deinit();
    var r = try BigInt.init(allocator);
    errdefer r.deinit();
    try q.divTrunc(&r, a, m);
    if (!r.isPositive() and !r.eqlZero()) {
        try r.add(&r, m);
    }
    return r;
}

const Limb = std.math.big.Limb;
const DoubleLimb = std.math.big.DoubleLimb;
const limb_bits = @bitSizeOf(Limb);
const MAX_MONT_LIMBS = 128; // up to 8192-bit moduli on 64-bit hosts

fn montMul(out: []Limb, a: []const Limb, b: []const Limb, m: []const Limb, k: usize, n0_inv: Limb) void {
    var t: [MAX_MONT_LIMBS + 2]Limb = undefined;
    @memset(t[0 .. k + 2], 0);
    for (0..k) |i| {
        const ai: DoubleLimb = a[i];
        var carry: DoubleLimb = 0;
        for (0..k) |j| {
            const prod = ai * @as(DoubleLimb, b[j]) + @as(DoubleLimb, t[j]) + carry;
            t[j] = @truncate(prod);
            carry = prod >> limb_bits;
        }
        const sum1 = @as(DoubleLimb, t[k]) + carry;
        t[k] = @truncate(sum1);
        t[k + 1] = @intCast(sum1 >> limb_bits);

        const u: DoubleLimb = t[0] *% n0_inv;
        var mcarry: DoubleLimb = (@as(DoubleLimb, t[0]) + u * @as(DoubleLimb, m[0])) >> limb_bits;
        for (1..k) |j| {
            const prod = u * @as(DoubleLimb, m[j]) + @as(DoubleLimb, t[j]) + mcarry;
            t[j - 1] = @truncate(prod);
            mcarry = prod >> limb_bits;
        }
        const sum2 = @as(DoubleLimb, t[k]) + mcarry;
        t[k - 1] = @truncate(sum2);
        t[k] = t[k + 1] + @as(Limb, @intCast(sum2 >> limb_bits));
        t[k + 1] = 0;
    }

    var ge = t[k] != 0;
    if (!ge) {
        var idx = k;
        while (idx > 0) {
            idx -= 1;
            if (t[idx] != m[idx]) {
                ge = t[idx] > m[idx];
                break;
            }
            if (idx == 0) ge = true;
        }
    }
    if (ge) {
        var borrow: u1 = 0;
        for (0..k) |j| {
            const sub1 = @subWithOverflow(t[j], m[j]);
            const sub2 = @subWithOverflow(sub1[0], @as(Limb, borrow));
            out[j] = sub2[0];
            borrow = sub1[1] | sub2[1];
        }
    } else {
        @memcpy(out[0..k], t[0..k]);
    }
}

fn montDoubleMod(x: []Limb, m: []const Limb, k: usize) void {
    var carry: Limb = 0;
    for (0..k) |j| {
        const next_carry = x[j] >> (limb_bits - 1);
        x[j] = (x[j] << 1) | carry;
        carry = next_carry;
    }
    var ge = carry != 0;
    if (!ge) {
        var idx = k;
        while (idx > 0) {
            idx -= 1;
            if (x[idx] != m[idx]) {
                ge = x[idx] > m[idx];
                break;
            }
            if (idx == 0) ge = true;
        }
    }
    if (ge) {
        var borrow: u1 = 0;
        for (0..k) |j| {
            const sub1 = @subWithOverflow(x[j], m[j]);
            const sub2 = @subWithOverflow(sub1[0], @as(Limb, borrow));
            x[j] = sub2[0];
            borrow = sub1[1] | sub2[1];
        }
    }
}

fn montModPow(allocator: std.mem.Allocator, base_in: *const BigInt, exp_in: *const BigInt, mod: *const BigInt) !BigInt {
    const mod_c = mod.toConst();
    const k = mod_c.limbs.len;
    if (exp_in.eqlZero()) return BigInt.initSet(allocator, 1);

    var m_buf: [MAX_MONT_LIMBS]Limb = undefined;
    @memcpy(m_buf[0..k], mod_c.limbs);
    const m = m_buf[0..k];

    // n0_inv = -m[0]^(-1) mod 2^limb_bits via Newton-Raphson
    var inv: Limb = 1;
    inline for (0..6) |_| {
        inv = inv *% (2 -% m[0] *% inv);
    }
    const n0_inv: Limb = 0 -% inv;

    // r2 = (2^(k * limb_bits))^2 mod m
    var r2_big = try BigInt.initSet(allocator, 1);
    defer r2_big.deinit();
    try r2_big.shiftLeft(&r2_big, 2 * k * limb_bits);
    var q_tmp = try BigInt.init(allocator);
    defer q_tmp.deinit();
    var r2_mod = try BigInt.init(allocator);
    defer r2_mod.deinit();
    try q_tmp.divTrunc(&r2_mod, &r2_big, mod);

    var r2_buf: [MAX_MONT_LIMBS]Limb = undefined;
    @memset(r2_buf[0..k], 0);
    const r2_c = r2_mod.toConst();
    if (!r2_mod.eqlZero()) {
        @memcpy(r2_buf[0..r2_c.limbs.len], r2_c.limbs);
    }

    var base_mod = try bigMod(allocator, base_in, mod);
    defer base_mod.deinit();
    var base_buf: [MAX_MONT_LIMBS]Limb = undefined;
    @memset(base_buf[0..k], 0);
    const base_c = base_mod.toConst();
    if (!base_mod.eqlZero()) {
        @memcpy(base_buf[0..base_c.limbs.len], base_c.limbs);
    }

    var one_buf: [MAX_MONT_LIMBS]Limb = undefined;
    @memset(one_buf[0..k], 0);
    one_buf[0] = 1;

    var res_buf: [MAX_MONT_LIMBS]Limb = undefined;
    var tmp_buf: [MAX_MONT_LIMBS]Limb = undefined;
    var base_mont: [MAX_MONT_LIMBS]Limb = undefined;
    montMul(res_buf[0..k], one_buf[0..k], r2_buf[0..k], m, k, n0_inv);
    const base_is_two = base_c.limbs.len == 1 and base_c.limbs[0] == 2;
    if (!base_is_two) {
        montMul(base_mont[0..k], base_buf[0..k], r2_buf[0..k], m, k, n0_inv);
    }

    const exp_c = exp_in.toConst();
    var top_limb = exp_c.limbs.len;
    while (top_limb > 0 and exp_c.limbs[top_limb - 1] == 0) top_limb -= 1;
    if (top_limb > 0) {
        const hi = exp_c.limbs[top_limb - 1];
        const top_bit_in_limb: usize = limb_bits - 1 - @as(usize, @clz(hi));
        var bit_idx: usize = (top_limb - 1) * limb_bits + top_bit_in_limb + 1;
        while (bit_idx > 0) {
            bit_idx -= 1;
            montMul(tmp_buf[0..k], res_buf[0..k], res_buf[0..k], m, k, n0_inv);
            const bit = (exp_c.limbs[bit_idx / limb_bits] >> @intCast(bit_idx % limb_bits)) & 1;
            if (bit != 0) {
                if (base_is_two) {
                    montDoubleMod(tmp_buf[0..k], m, k);
                    @memcpy(res_buf[0..k], tmp_buf[0..k]);
                } else {
                    montMul(res_buf[0..k], tmp_buf[0..k], base_mont[0..k], m, k, n0_inv);
                }
            } else {
                @memcpy(res_buf[0..k], tmp_buf[0..k]);
            }
        }
    }

    montMul(tmp_buf[0..k], res_buf[0..k], one_buf[0..k], m, k, n0_inv);
    var trimmed = k;
    while (trimmed > 1 and tmp_buf[trimmed - 1] == 0) trimmed -= 1;
    var out = try BigInt.init(allocator);
    errdefer out.deinit();
    try out.copy(.{ .limbs = tmp_buf[0..trimmed], .positive = true });
    return out;
}

fn bigModPow(allocator: std.mem.Allocator, base_in: *const BigInt, exp_in: *const BigInt, mod: *const BigInt) !BigInt {
    const mod_c = mod.toConst();
    if (mod.isOdd() and mod.isPositive() and mod_c.limbs.len > 0 and mod_c.limbs.len <= MAX_MONT_LIMBS and !mod.eqlZero() and !(mod_c.limbs.len == 1 and mod_c.limbs[0] == 1)) {
        return montModPow(allocator, base_in, exp_in, mod);
    }
    var result = try BigInt.initSet(allocator, 1);
    errdefer result.deinit();
    var base = try bigMod(allocator, base_in, mod);
    defer base.deinit();
    var exp = try exp_in.clone();
    defer exp.deinit();
    var tmp = try BigInt.init(allocator);
    defer tmp.deinit();
    var q = try BigInt.init(allocator);
    defer q.deinit();

    while (!exp.eqlZero()) {
        if (exp.isOdd()) {
            try tmp.mul(&result, &base);
            try q.divTrunc(&result, &tmp, mod);
        }
        try exp.shiftRight(&exp, 1);
        if (!exp.eqlZero()) {
            try tmp.mul(&base, &base);
            try q.divTrunc(&base, &tmp, mod);
        }
    }
    return result;
}

fn bigModInv(allocator: std.mem.Allocator, a_in: *const BigInt, m_in: *const BigInt) !?BigInt {
    var t = try BigInt.initSet(allocator, 0);
    defer t.deinit();
    var new_t = try BigInt.initSet(allocator, 1);
    defer new_t.deinit();
    var r = try m_in.clone();
    defer r.deinit();
    var new_r = try bigMod(allocator, a_in, m_in);
    defer new_r.deinit();
    var q = try BigInt.init(allocator);
    defer q.deinit();
    var rem = try BigInt.init(allocator);
    defer rem.deinit();
    var prod = try BigInt.init(allocator);
    defer prod.deinit();
    var next_t = try BigInt.init(allocator);
    defer next_t.deinit();

    while (!new_r.eqlZero()) {
        try q.divTrunc(&rem, &r, &new_r);
        try prod.mul(&q, &new_t);
        try next_t.sub(&t, &prod);
        t.swap(&new_t);
        new_t.swap(&next_t);
        r.swap(&new_r);
        new_r.swap(&rem);
    }
    var one = try BigInt.initSet(allocator, 1);
    defer one.deinit();
    if (r.order(one) != .eq) return null;
    if (!t.isPositive()) {
        try t.add(&t, m_in);
    }
    return try t.clone();
}

const small_primes = blk: {
    @setEvalBranchQuota(200_000);
    var primes: [512]u32 = undefined;
    var count: usize = 0;
    var cand: u32 = 3;
    while (count < primes.len) : (cand += 2) {
        var is_p = true;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const p = primes[i];
            if (p * p > cand) break;
            if (cand % p == 0) {
                is_p = false;
                break;
            }
        }
        if (is_p) {
            primes[count] = cand;
            count += 1;
        }
    }
    break :blk primes;
};

fn isProbablePrimeCore(allocator: std.mem.Allocator, n: *const BigInt, skip_trial: bool) !bool {
    var two = try BigInt.initSet(allocator, 2);
    defer two.deinit();
    if (n.order(two) == .lt) return false;
    if (!n.isOdd()) return n.order(two) == .eq;

    var q = try BigInt.init(allocator);
    defer q.deinit();
    var r = try BigInt.init(allocator);
    defer r.deinit();
    if (!skip_trial) {
        var p_big = try BigInt.init(allocator);
        defer p_big.deinit();
        for (small_primes) |sp| {
            try p_big.set(sp);
            if (n.order(p_big) == .eq) return true;
            try q.divTrunc(&r, n, &p_big);
            if (r.eqlZero()) return false;
        }
    }

    var n_minus_1 = try BigInt.init(allocator);
    defer n_minus_1.deinit();
    var one = try BigInt.initSet(allocator, 1);
    defer one.deinit();
    try n_minus_1.sub(n, &one);

    var d = try n_minus_1.clone();
    defer d.deinit();
    var s: usize = 0;
    while (!d.isOdd()) {
        try d.shiftRight(&d, 1);
        s += 1;
    }

    const witnesses = [_]u32{ 2, 3, 5, 7, 11, 13, 17, 19 };
    var a = try BigInt.init(allocator);
    defer a.deinit();
    var tmp = try BigInt.init(allocator);
    defer tmp.deinit();

    for (witnesses) |w| {
        try a.set(w);
        if (a.order(n_minus_1) != .lt) continue;
        var x = try bigModPow(allocator, &a, &d, n);
        defer x.deinit();
        if (x.order(one) == .eq or x.order(n_minus_1) == .eq) continue;
        var composite = true;
        var j: usize = 1;
        while (j < s) : (j += 1) {
            try tmp.mul(&x, &x);
            try q.divTrunc(&x, &tmp, n);
            if (x.order(n_minus_1) == .eq) {
                composite = false;
                break;
            }
            if (x.order(one) == .eq) return false;
        }
        if (composite) return false;
    }
    return true;
}

fn isProbablePrime(allocator: std.mem.Allocator, n: *const BigInt) !bool {
    return isProbablePrimeCore(allocator, n, false);
}

fn bigModU64(n: *const BigInt, m: u64) u64 {
    // Compute n mod m directly from little-endian limbs without allocating.
    const c = n.toConst();
    var rem: u128 = 0;
    var i: usize = c.limbs.len;
    while (i > 0) {
        i -= 1;
        const limb: u128 = c.limbs[i];
        rem = ((rem << @bitSizeOf(std.math.big.Limb)) | limb) % @as(u128, m);
    }
    return @intCast(rem);
}

fn generatePrimeForExponent(allocator: std.mem.Allocator, bits: usize, pub_exp: u64) !BigInt {
    const byte_len = (bits + 7) / 8;
    const raw = try allocator.alloc(u8, byte_len);
    defer allocator.free(raw);
    const hex_buf = try allocator.alloc(u8, byte_len * 2);
    defer allocator.free(hex_buf);
    const hex_chars = "0123456789abcdef";
    const io = std.Io.Threaded.global_single_threaded.io();

    var candidate = try BigInt.init(allocator);
    errdefer candidate.deinit();
    var step_big = try BigInt.init(allocator);
    defer step_big.deinit();
    var rems: [small_primes.len]u32 = undefined;
    const use_sieve = bits > 16;
    const check_exp = use_sieve and pub_exp >= 3 and (pub_exp & 1) == 1 and pub_exp <= 0xFFFF_FFFF;

    while (true) {
        try io.randomSecure(raw);
        // Mask unused high bits and set top two bits so p has exact bit length, plus bottom bit odd.
        const top_bits = bits % 8;
        if (top_bits == 0) {
            raw[0] |= 0xC0;
        } else if (top_bits == 1) {
            raw[0] = 0x01;
            if (byte_len > 1) raw[1] |= 0x80;
        } else {
            const shift: u3 = @intCast(top_bits - 1);
            const hi_mask: u8 = @as(u8, @intCast((@as(u16, 1) << @intCast(top_bits)) - 1));
            raw[0] = (raw[0] & hi_mask) | (@as(u8, 1) << shift) | (@as(u8, 1) << (shift - 1));
        }
        raw[byte_len - 1] |= 0x01;
        for (raw, 0..) |b, i| {
            hex_buf[i * 2] = hex_chars[b >> 4];
            hex_buf[i * 2 + 1] = hex_chars[b & 0x0F];
        }
        try candidate.setString(16, hex_buf);
        if (use_sieve) {
            for (small_primes, 0..) |sp, idx| {
                rems[idx] = @intCast(bigModU64(&candidate, sp));
            }
        }
        var rem_e: u64 = if (check_exp) bigModU64(&candidate, pub_exp) else 0;

        var pending_delta: u64 = 0;
        var steps: usize = 0;
        while (steps < 2048) : (steps += 1) {
            var divisible = false;
            if (use_sieve) {
                if (check_exp and rem_e == 1) {
                    divisible = true;
                } else {
                    for (rems) |rm| {
                        if (rm == 0) {
                            divisible = true;
                            break;
                        }
                    }
                }
            }
            if (!divisible) {
                if (pending_delta > 0) {
                    try step_big.set(pending_delta);
                    try candidate.add(&candidate, &step_big);
                    pending_delta = 0;
                    if (candidate.bitCountAbs() != bits) break;
                }
                if (try isProbablePrimeCore(allocator, &candidate, use_sieve)) {
                    return candidate;
                }
            }
            pending_delta += 2;
            if (use_sieve) {
                for (small_primes, 0..) |sp, idx| {
                    const nr = rems[idx] + 2;
                    rems[idx] = if (nr >= sp) nr - sp else nr;
                }
                if (check_exp) {
                    const ne = rem_e + 2;
                    rem_e = if (ne >= pub_exp) ne - pub_exp else ne;
                }
            }
        }
    }
}

fn generatePrime(allocator: std.mem.Allocator, bits: usize) !BigInt {
    return generatePrimeForExponent(allocator, bits, 0);
}

fn cryptoRsa(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(c);
    const op_f = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(op_f) or op_f < @as(f64, @floatFromInt(std.math.minInt(i32))) or op_f > @as(f64, @floatFromInt(std.math.maxInt(i32)))) {
        return api.JSValueMakeNull(c);
    }
    const op: i32 = @intFromFloat(op_f);
    const allocator = std.heap.smp_allocator;

    // op 0: generate(modulusBits, publicExponent) -> { n, e, d, p, q, dp, dq, qi }
    if (op == 0) {
        const mod_bits_f = if (count >= 2) api.JSValueToNumber(c, args[1], null) else 2048.0;
        const pub_exp_f = if (count >= 3) api.JSValueToNumber(c, args[2], null) else 65537.0;
        if (!std.math.isFinite(mod_bits_f) or mod_bits_f < 512 or mod_bits_f > 4096) return api.JSValueMakeNull(c);
        const mod_bits: usize = @intFromFloat(mod_bits_f);
        const pub_exp: u64 = if (std.math.isFinite(pub_exp_f) and pub_exp_f >= 3 and pub_exp_f <= 9007199254740991.0) @intFromFloat(pub_exp_f) else 65537;

        const half_bits = mod_bits / 2;
        var e = BigInt.initSet(allocator, pub_exp) catch return api.JSValueMakeNull(c);
        defer e.deinit();
        var one = BigInt.initSet(allocator, 1) catch return api.JSValueMakeNull(c);
        defer one.deinit();

        var attempts: usize = 0;
        while (attempts < 64) : (attempts += 1) {
            var p = generatePrimeForExponent(allocator, half_bits, pub_exp) catch return api.JSValueMakeNull(c);
            defer p.deinit();
            var q = generatePrimeForExponent(allocator, mod_bits - half_bits, pub_exp) catch return api.JSValueMakeNull(c);
            defer q.deinit();
            if (p.order(q) == .eq) continue;
            if (p.order(q) == .lt) p.swap(&q);

            var n = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
            defer n.deinit();
            n.mul(&p, &q) catch return api.JSValueMakeNull(c);

            var p1 = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
            defer p1.deinit();
            var q1 = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
            defer q1.deinit();
            p1.sub(&p, &one) catch return api.JSValueMakeNull(c);
            q1.sub(&q, &one) catch return api.JSValueMakeNull(c);

            var phi = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
            defer phi.deinit();
            phi.mul(&p1, &q1) catch return api.JSValueMakeNull(c);

            var d = (bigModInv(allocator, &e, &phi) catch return api.JSValueMakeNull(c)) orelse continue;
            defer d.deinit();
            var dp = bigMod(allocator, &d, &p1) catch return api.JSValueMakeNull(c);
            defer dp.deinit();
            var dq = bigMod(allocator, &d, &q1) catch return api.JSValueMakeNull(c);
            defer dq.deinit();
            var qi = (bigModInv(allocator, &q, &p) catch return api.JSValueMakeNull(c)) orelse continue;
            defer qi.deinit();

            const obj = api.JSObjectMake(c, null, null) orelse return api.JSValueMakeNull(c);
            const fields = .{
                .{ "n", &n },
                .{ "e", &e },
                .{ "d", &d },
                .{ "p", &p },
                .{ "q", &q },
                .{ "dp", &dp },
                .{ "dq", &dq },
                .{ "qi", &qi },
            };
            inline for (fields) |f| {
                const hex = f[1].toString(allocator, 16, .lower) catch return api.JSValueMakeNull(c);
                defer allocator.free(hex);
                rsaSetProp(c, obj, f[0], rsaMakeJsString(c, hex));
            }
            return @ptrCast(obj);
        }
        return api.JSValueMakeNull(c);
    }

    // op 1: modPow(baseHex, expHex, modHex) -> hex
    if (op == 1 and count >= 4) {
        const b_hex = rsaReadHex(c, args[1], allocator) orelse return api.JSValueMakeNull(c);
        defer allocator.free(b_hex);
        const e_hex = rsaReadHex(c, args[2], allocator) orelse return api.JSValueMakeNull(c);
        defer allocator.free(e_hex);
        const m_hex = rsaReadHex(c, args[3], allocator) orelse return api.JSValueMakeNull(c);
        defer allocator.free(m_hex);

        var base = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
        defer base.deinit();
        var exp = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
        defer exp.deinit();
        var mod = BigInt.init(allocator) catch return api.JSValueMakeNull(c);
        defer mod.deinit();
        base.setString(16, if (b_hex.len > 0) b_hex else "0") catch return api.JSValueMakeNull(c);
        exp.setString(16, if (e_hex.len > 0) e_hex else "0") catch return api.JSValueMakeNull(c);
        mod.setString(16, if (m_hex.len > 0) m_hex else "1") catch return api.JSValueMakeNull(c);

        var res = bigModPow(allocator, &base, &exp, &mod) catch return api.JSValueMakeNull(c);
        defer res.deinit();
        const hex = res.toString(allocator, 16, .lower) catch return api.JSValueMakeNull(c);
        defer allocator.free(hex);
        return rsaMakeJsString(c, hex);
    }

    // op 2: generatePrime(bits) -> hex
    if (op == 2 and count >= 2) {
        const bits_f = api.JSValueToNumber(c, args[1], null);
        if (!std.math.isFinite(bits_f) or bits_f < 16 or bits_f > 8192) return api.JSValueMakeNull(c);
        const bits: usize = @intFromFloat(bits_f);
        var p = generatePrime(allocator, bits) catch return api.JSValueMakeNull(c);
        defer p.deinit();
        const hex = p.toString(allocator, 16, .lower) catch return api.JSValueMakeNull(c);
        defer allocator.free(hex);
        return rsaMakeJsString(c, hex);
    }

    return api.JSValueMakeNull(c);
}

fn aesCbcCrypt(comptime Aes: type, encrypt: bool, key: []const u8, iv: *const [16]u8, data: []const u8, out: []u8) void {
    var prev: [16]u8 = iv.*;
    if (encrypt) {
        const enc = Aes.initEnc(key[0..Aes.key_bits / 8].*);
        var offset: usize = 0;
        while (offset < data.len) : (offset += 16) {
            var block: [16]u8 = undefined;
            for (0..16) |i| block[i] = data[offset + i] ^ prev[i];
            enc.encrypt(out[offset..][0..16], &block);
            prev = out[offset..][0..16].*;
        }
    } else {
        const dec = Aes.initDec(key[0..Aes.key_bits / 8].*);
        var offset: usize = 0;
        while (offset < data.len) : (offset += 16) {
            var block: [16]u8 = undefined;
            dec.decrypt(&block, data[offset..][0..16]);
            for (0..16) |i| out[offset + i] = block[i] ^ prev[i];
            prev = data[offset..][0..16].*;
        }
    }
}

fn aesCtrCrypt(comptime Aes: type, key: []const u8, iv: *const [16]u8, data: []const u8, out: []u8) void {
    const enc = Aes.initEnc(key[0..Aes.key_bits / 8].*);
    var ctr: [16]u8 = iv.*;
    var offset: usize = 0;
    while (offset < data.len) : (offset += 16) {
        var ks: [16]u8 = undefined;
        enc.encrypt(&ks, &ctr);
        const take = @min(@as(usize, 16), data.len - offset);
        for (0..take) |i| out[offset + i] = data[offset + i] ^ ks[i];
        // Big-endian 128-bit counter increment (matches OpenSSL/Node aes-*-ctr).
        var idx: usize = 16;
        while (idx > 0) {
            idx -= 1;
            ctr[idx] +%= 1;
            if (ctr[idx] != 0) break;
        }
    }
}

/// `__home_tool_crypto_cipher(mode, encrypt, key, iv, aad, data)` -> Uint8Array | null
/// mode 0 = chacha20-poly1305 (encrypt outputs ct||tag16; decrypt takes ct||tag16)
/// mode 1 = aes-128-cbc / aes-256-cbc (data length must be a multiple of 16)
/// mode 2 = aes-128-ctr / aes-256-ctr (arbitrary data length)
fn cryptoCipher(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 6 or args[0] == null or args[2] == null or args[3] == null or args[4] == null or args[5] == null) {
        return api.JSValueMakeNull(c);
    }
    const mode: i32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const encrypt = api.JSValueToBoolean(c, args[1]);
    const key = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeNull(c);
    const iv = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeNull(c);
    const aad = sliceFromUint8Array(c, args[4], exception) orelse return api.JSValueMakeNull(c);
    const data = sliceFromUint8Array(c, args[5], exception) orelse return api.JSValueMakeNull(c);
    const allocator = std.heap.smp_allocator;

    if (mode == 0) {
        const ChaCha = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
        if (key.len != ChaCha.key_length or iv.len != ChaCha.nonce_length) return api.JSValueMakeNull(c);
        if (encrypt) {
            const out = allocator.alloc(u8, data.len + ChaCha.tag_length) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            var tag: [ChaCha.tag_length]u8 = undefined;
            ChaCha.encrypt(out[0..data.len], &tag, data, aad, iv[0..ChaCha.nonce_length].*, key[0..ChaCha.key_length].*);
            @memcpy(out[data.len..], &tag);
            return managedBytes(c, out, exception);
        } else {
            if (data.len < ChaCha.tag_length) return api.JSValueMakeNull(c);
            const ct_len = data.len - ChaCha.tag_length;
            const out = allocator.alloc(u8, ct_len) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            ChaCha.decrypt(out, data[0..ct_len], data[ct_len..][0..ChaCha.tag_length].*, aad, iv[0..ChaCha.nonce_length].*, key[0..ChaCha.key_length].*) catch {
                return api.JSValueMakeNull(c);
            };
            return managedBytes(c, out, exception);
        }
    }

    if (mode == 1) {
        if (iv.len != 16 or (data.len % 16) != 0) return api.JSValueMakeNull(c);
        if (key.len != 16 and key.len != 32) return api.JSValueMakeNull(c);
        const out = allocator.alloc(u8, data.len) catch return api.JSValueMakeNull(c);
        defer allocator.free(out);
        if (key.len == 16) {
            aesCbcCrypt(std.crypto.core.aes.Aes128, encrypt, key, iv[0..16], data, out);
        } else {
            aesCbcCrypt(std.crypto.core.aes.Aes256, encrypt, key, iv[0..16], data, out);
        }
        return managedBytes(c, out, exception);
    }

    if (mode == 2) {
        if (iv.len != 16) return api.JSValueMakeNull(c);
        if (key.len != 16 and key.len != 32) return api.JSValueMakeNull(c);
        const out = allocator.alloc(u8, data.len) catch return api.JSValueMakeNull(c);
        defer allocator.free(out);
        if (key.len == 16) {
            aesCtrCrypt(std.crypto.core.aes.Aes128, key, iv[0..16], data, out);
        } else {
            aesCtrCrypt(std.crypto.core.aes.Aes256, key, iv[0..16], data, out);
        }
        return managedBytes(c, out, exception);
    }

    return api.JSValueMakeNull(c);
}

/// `__home_tool_crypto_x25519(op, a?, b?)` -> Uint8Array | null
/// op 0: generate() -> 64-byte priv(32) || pub(32)
/// op 1: publicFromPrivate(priv32) -> 32-byte pub
/// op 2: scalarmult(priv32, peerPub32) -> 32-byte shared secret
fn cryptoX25519(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(c);
    const op: i32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const X25519 = std.crypto.dh.X25519;

    if (op == 0) {
        var seed: [X25519.secret_length]u8 = undefined;
        const io = std.Io.Threaded.global_single_threaded.io();
        io.randomSecure(&seed) catch return api.JSValueMakeNull(c);
        const raw_kp = X25519.KeyPair.generateDeterministic(seed);
        const kp = if (@typeInfo(@TypeOf(raw_kp)) == .error_union) raw_kp catch return api.JSValueMakeNull(c) else raw_kp;
        var out: [64]u8 = undefined;
        @memcpy(out[0..32], &kp.secret_key);
        @memcpy(out[32..64], &kp.public_key);
        return managedBytes(c, &out, exception);
    }
    if (op == 1 and count >= 2) {
        const priv = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNull(c);
        if (priv.len != X25519.secret_length) return api.JSValueMakeNull(c);
        const raw_pub = X25519.recoverPublicKey(priv[0..32].*);
        const pub_key = if (@typeInfo(@TypeOf(raw_pub)) == .error_union) raw_pub catch return api.JSValueMakeNull(c) else raw_pub;
        return managedBytes(c, &pub_key, exception);
    }
    if (op == 2 and count >= 3) {
        const priv = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNull(c);
        const peer = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeNull(c);
        if (priv.len != X25519.secret_length or peer.len != X25519.public_length) return api.JSValueMakeNull(c);
        const shared = X25519.scalarmult(priv[0..32].*, peer[0..32].*) catch return api.JSValueMakeNull(c);
        return managedBytes(c, &shared, exception);
    }
    return api.JSValueMakeNull(c);
}

/// Verify encoded Argon2 PHC cost parameters are within safe ceilings before
/// allocating or running the KDF (matching Bun's WeakParameters guard).
fn argon2PhcParamsWithinLimits(hash: []const u8) bool {
    if (!std.mem.startsWith(u8, hash, "$argon2")) return true;
    var it = std.mem.splitScalar(u8, hash[1..], '$');
    _ = it.next() orelse return true; // algorithm id
    var params_seg = it.next() orelse return true;
    if (std.mem.startsWith(u8, params_seg, "v=")) {
        params_seg = it.next() orelse return true;
    }
    var pit = std.mem.splitScalar(u8, params_seg, ',');
    while (pit.next()) |kv| {
        if (std.mem.startsWith(u8, kv, "m=")) {
            const m = std.fmt.parseInt(u64, kv[2..], 10) catch |err| {
                if (err == error.Overflow) return false;
                continue;
            };
            if (m == 0 or m > 4_194_304) return false;
        } else if (std.mem.startsWith(u8, kv, "t=")) {
            const t = std.fmt.parseInt(u64, kv[2..], 10) catch |err| {
                if (err == error.Overflow) return false;
                continue;
            };
            if (t == 0 or t > 65_536) return false;
        } else if (std.mem.startsWith(u8, kv, "p=")) {
            const p = std.fmt.parseInt(u64, kv[2..], 10) catch |err| {
                if (err == error.Overflow) return false;
                continue;
            };
            if (p == 0 or p > 64) return false;
        }
    }
    return true;
}

/// `__home_tool_crypto_password_hash(passwordBytes, algoId, p1, p2)` -> string | null
/// algoId: 0=argon2i, 1=argon2d, 2=argon2id, 3=bcrypt
fn cryptoPasswordHash(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4 or args[0] == null or args[1] == null or args[2] == null or args[3] == null) {
        return api.JSValueMakeNull(c);
    }
    const password = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeNull(c);
    const algo_id: u8 = @intFromFloat(@max(0.0, api.JSValueToNumber(c, args[1], null)));
    const p1: u32 = @intFromFloat(@max(0.0, api.JSValueToNumber(c, args[2], null)));
    const p2: u32 = @intFromFloat(@max(0.0, api.JSValueToNumber(c, args[3], null)));
    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var outbuf: [4096]u8 = undefined;

    switch (algo_id) {
        0, 1, 2 => {
            const defaults = std.crypto.pwhash.argon2.Params.interactive_2id;
            const params = std.crypto.pwhash.argon2.Params{
                .t = if (p1 == 0) defaults.t else p1,
                .m = if (p2 == 0) defaults.m else p2,
                .p = 1,
            };
            const mode: std.crypto.pwhash.argon2.Mode = switch (algo_id) {
                0 => .argon2i,
                1 => .argon2d,
                else => .argon2id,
            };
            const out = std.crypto.pwhash.argon2.strHash(password, .{
                .allocator = allocator,
                .params = params,
                .mode = mode,
                .encoding = .phc,
            }, &outbuf, io) catch return api.JSValueMakeNull(c);
            return rsaMakeJsString(c, out);
        },
        3 => {
            // Bcrypt truncates inputs at 72 bytes; pre-hash longer passwords with raw
            // 64-byte SHA-512 to match Bun's cross-version bcrypt compatibility.
            var sha_buf: [std.crypto.hash.sha2.Sha512.digest_length]u8 = undefined;
            var password_to_use = password;
            if (password.len > 72) {
                std.crypto.hash.sha2.Sha512.hash(password, &sha_buf, .{});
                password_to_use = sha_buf[0..];
            }
            const cost: u6 = @intCast(@min(@as(u32, 31), @max(@as(u32, 4), if (p1 == 0) @as(u32, 10) else p1)));
            const out = std.crypto.pwhash.bcrypt.strHash(password_to_use, .{
                .params = .{ .rounds_log = cost, .silently_truncate_password = true },
                .encoding = .crypt,
            }, &outbuf, io) catch return api.JSValueMakeNull(c);
            return rsaMakeJsString(c, out);
        },
        else => return api.JSValueMakeNull(c),
    }
}

/// `__home_tool_crypto_password_verify(passwordBytes, hashBytes)` ->
/// 1 (ok) | 0 (mismatch) | -1 (unsupported algo) | -2 (weak parameters) | -3 (invalid encoding)
fn cryptoPasswordVerify(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 2 or args[0] == null or args[1] == null) return api.JSValueMakeNumber(c, 0);
    const password = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeNumber(c, 0);
    const hash = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNumber(c, 0);
    if (hash.len == 0 or password.len == 0) return api.JSValueMakeNumber(c, 0);

    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    if (std.mem.startsWith(u8, hash, "$argon2")) {
        if (!argon2PhcParamsWithinLimits(hash)) return api.JSValueMakeNumber(c, -2);
        std.crypto.pwhash.argon2.strVerify(hash, password, .{ .allocator = allocator }, io) catch |err| {
            if (err == error.PasswordVerificationFailed) return api.JSValueMakeNumber(c, 0);
            if (err == error.WeakParameters) return api.JSValueMakeNumber(c, -2);
            return api.JSValueMakeNumber(c, -3);
        };
        return api.JSValueMakeNumber(c, 1);
    }
    if (std.mem.startsWith(u8, hash, "$2")) {
        var sha_buf: [std.crypto.hash.sha2.Sha512.digest_length]u8 = undefined;
        var password_to_use = password;
        if (password.len > 72) {
            std.crypto.hash.sha2.Sha512.hash(password, &sha_buf, .{});
            password_to_use = sha_buf[0..];
        }
        std.crypto.pwhash.bcrypt.strVerify(hash, password_to_use, .{ .silently_truncate_password = true }) catch |err| {
            if (err == error.PasswordVerificationFailed) return api.JSValueMakeNumber(c, 0);
            if (err == error.WeakParameters) return api.JSValueMakeNumber(c, -2);
            return api.JSValueMakeNumber(c, -3);
        };
        return api.JSValueMakeNumber(c, 1);
    }
    return api.JSValueMakeNumber(c, -1);
}

fn ecdsaGenerate(comptime Curve: type, c: *types.JSContextRef, exception: api.ExceptionRef) ?*types.JSValue {
    const Scheme = std.crypto.sign.ecdsa.Ecdsa(Curve, std.crypto.hash.sha2.Sha256);
    const io = std.Io.Threaded.global_single_threaded.io();
    const kp = Scheme.KeyPair.generate(io);
    const priv = kp.secret_key.toBytes();
    const pub_sec1 = kp.public_key.toUncompressedSec1();
    var out: [priv.len + pub_sec1.len]u8 = undefined;
    @memcpy(out[0..priv.len], &priv);
    @memcpy(out[priv.len..], &pub_sec1);
    return managedBytes(c, &out, exception);
}

fn ecdsaDerivePublic(comptime Curve: type, c: *types.JSContextRef, priv_bytes: []const u8, exception: api.ExceptionRef) ?*types.JSValue {
    const Scheme = std.crypto.sign.ecdsa.Ecdsa(Curve, std.crypto.hash.sha2.Sha256);
    if (priv_bytes.len != Scheme.SecretKey.encoded_length) return api.JSValueMakeBoolean(c, false);
    const sk = Scheme.SecretKey.fromBytes(priv_bytes[0..Scheme.SecretKey.encoded_length].*) catch return api.JSValueMakeBoolean(c, false);
    const kp = Scheme.KeyPair.fromSecretKey(sk) catch return api.JSValueMakeBoolean(c, false);
    const pub_sec1 = kp.public_key.toUncompressedSec1();
    return managedBytes(c, &pub_sec1, exception);
}

fn ecdsaSignWithHash(comptime Curve: type, comptime Hash: type, c: *types.JSContextRef, priv_bytes: []const u8, msg: []const u8, ieee: bool, exception: api.ExceptionRef) ?*types.JSValue {
    const Scheme = std.crypto.sign.ecdsa.Ecdsa(Curve, Hash);
    if (priv_bytes.len != Scheme.SecretKey.encoded_length) return api.JSValueMakeBoolean(c, false);
    const sk = Scheme.SecretKey.fromBytes(priv_bytes[0..Scheme.SecretKey.encoded_length].*) catch return api.JSValueMakeBoolean(c, false);
    const kp = Scheme.KeyPair.fromSecretKey(sk) catch return api.JSValueMakeBoolean(c, false);
    var noise: [Scheme.noise_length]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(&noise) catch return api.JSValueMakeBoolean(c, false);
    const sig = kp.sign(msg, noise) catch return api.JSValueMakeBoolean(c, false);
    if (ieee) {
        const raw = sig.toBytes();
        return managedBytes(c, &raw, exception);
    }
    var der_buf: [Scheme.Signature.der_encoded_length_max]u8 = undefined;
    const der = sig.toDer(&der_buf);
    return managedBytes(c, der, exception);
}

fn ecdsaVerifyWithHash(comptime Curve: type, comptime Hash: type, c: *types.JSContextRef, pub_sec1: []const u8, msg: []const u8, sig_bytes: []const u8, ieee: bool) ?*types.JSValue {
    const Scheme = std.crypto.sign.ecdsa.Ecdsa(Curve, Hash);
    const pk = Scheme.PublicKey.fromSec1(pub_sec1) catch return api.JSValueMakeBoolean(c, false);
    const sig = if (ieee) blk: {
        if (sig_bytes.len != Scheme.Signature.encoded_length) return api.JSValueMakeBoolean(c, false);
        break :blk Scheme.Signature.fromBytes(sig_bytes[0..Scheme.Signature.encoded_length].*);
    } else Scheme.Signature.fromDer(sig_bytes) catch return api.JSValueMakeBoolean(c, false);
    sig.verify(msg, pk) catch return api.JSValueMakeBoolean(c, false);
    return api.JSValueMakeBoolean(c, true);
}

fn ecdsaDispatchSign(comptime Curve: type, hash_id: i32, c: *types.JSContextRef, priv_bytes: []const u8, msg: []const u8, ieee: bool, exception: api.ExceptionRef) ?*types.JSValue {
    return switch (hash_id) {
        0 => ecdsaSignWithHash(Curve, std.crypto.hash.sha2.Sha256, c, priv_bytes, msg, ieee, exception),
        1 => ecdsaSignWithHash(Curve, std.crypto.hash.sha2.Sha384, c, priv_bytes, msg, ieee, exception),
        2 => ecdsaSignWithHash(Curve, std.crypto.hash.sha2.Sha512, c, priv_bytes, msg, ieee, exception),
        3 => ecdsaSignWithHash(Curve, std.crypto.hash.Sha1, c, priv_bytes, msg, ieee, exception),
        else => api.JSValueMakeBoolean(c, false),
    };
}

fn ecdsaDispatchVerify(comptime Curve: type, hash_id: i32, c: *types.JSContextRef, pub_sec1: []const u8, msg: []const u8, sig_bytes: []const u8, ieee: bool) ?*types.JSValue {
    return switch (hash_id) {
        0 => ecdsaVerifyWithHash(Curve, std.crypto.hash.sha2.Sha256, c, pub_sec1, msg, sig_bytes, ieee),
        1 => ecdsaVerifyWithHash(Curve, std.crypto.hash.sha2.Sha384, c, pub_sec1, msg, sig_bytes, ieee),
        2 => ecdsaVerifyWithHash(Curve, std.crypto.hash.sha2.Sha512, c, pub_sec1, msg, sig_bytes, ieee),
        3 => ecdsaVerifyWithHash(Curve, std.crypto.hash.Sha1, c, pub_sec1, msg, sig_bytes, ieee),
        else => api.JSValueMakeBoolean(c, false),
    };
}

fn cryptoEcdsa(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count < 2 or args[0] == null or args[1] == null) return api.JSValueMakeBoolean(c, false);
    const op: i32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const curve_id: i32 = @intFromFloat(api.JSValueToNumber(c, args[1], exception));

    // op 0: generate(curveId) -> [priv || uncompressed_sec1_pub]
    if (op == 0) {
        return switch (curve_id) {
            0 => ecdsaGenerate(std.crypto.ecc.P256, c, exception),
            1 => ecdsaGenerate(std.crypto.ecc.P384, c, exception),
            2 => ecdsaGenerate(std.crypto.ecc.Secp256k1, c, exception),
            else => api.JSValueMakeBoolean(c, false),
        };
    }
    // op 1: derivePublic(curveId, privBytes) -> uncompressed_sec1_pub
    if (op == 1 and count >= 3) {
        const priv = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
        return switch (curve_id) {
            0 => ecdsaDerivePublic(std.crypto.ecc.P256, c, priv, exception),
            1 => ecdsaDerivePublic(std.crypto.ecc.P384, c, priv, exception),
            2 => ecdsaDerivePublic(std.crypto.ecc.Secp256k1, c, priv, exception),
            else => api.JSValueMakeBoolean(c, false),
        };
    }
    // op 2: sign(curveId, hashId, privBytes, msgBytes, ieeeFlag) -> sigBytes
    if (op == 2 and count >= 6) {
        const hash_id: i32 = @intFromFloat(api.JSValueToNumber(c, args[2], exception));
        const priv = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
        const msg = sliceFromUint8Array(c, args[4], exception) orelse return api.JSValueMakeBoolean(c, false);
        const ieee = api.JSValueToBoolean(c, args[5]);
        return switch (curve_id) {
            0 => ecdsaDispatchSign(std.crypto.ecc.P256, hash_id, c, priv, msg, ieee, exception),
            1 => ecdsaDispatchSign(std.crypto.ecc.P384, hash_id, c, priv, msg, ieee, exception),
            2 => ecdsaDispatchSign(std.crypto.ecc.Secp256k1, hash_id, c, priv, msg, ieee, exception),
            else => api.JSValueMakeBoolean(c, false),
        };
    }
    // op 3: verify(curveId, hashId, pubSec1Bytes, msgBytes, sigBytes, ieeeFlag) -> bool
    if (op == 3 and count >= 7) {
        const hash_id: i32 = @intFromFloat(api.JSValueToNumber(c, args[2], exception));
        const pub_sec1 = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
        const msg = sliceFromUint8Array(c, args[4], exception) orelse return api.JSValueMakeBoolean(c, false);
        const sig = sliceFromUint8Array(c, args[5], exception) orelse return api.JSValueMakeBoolean(c, false);
        const ieee = api.JSValueToBoolean(c, args[6]);
        return switch (curve_id) {
            0 => ecdsaDispatchVerify(std.crypto.ecc.P256, hash_id, c, pub_sec1, msg, sig, ieee),
            1 => ecdsaDispatchVerify(std.crypto.ecc.P384, hash_id, c, pub_sec1, msg, sig, ieee),
            2 => ecdsaDispatchVerify(std.crypto.ecc.Secp256k1, hash_id, c, pub_sec1, msg, sig, ieee),
            else => api.JSValueMakeBoolean(c, false),
        };
    }
    return api.JSValueMakeBoolean(c, false);
}

fn cryptoScrypt(
    ctx: ?*types.JSContextRef,
    function: ?*types.JSObject,
    this: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    _ = function;
    _ = this;
    const c = ctx orelse return null;
    if (count < 6) return api.JSValueMakeNull(c);
    const password = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeNull(c);
    const salt = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNull(c);
    const keylen_f = api.JSValueToNumber(c, args[2], exception);
    const n_f = api.JSValueToNumber(c, args[3], exception);
    const r_f = api.JSValueToNumber(c, args[4], exception);
    const p_f = api.JSValueToNumber(c, args[5], exception);
    const maxmem_f = if (count >= 7 and args[6] != null) api.JSValueToNumber(c, args[6], exception) else 32.0 * 1024.0 * 1024.0;
    if (!(keylen_f >= 0 and keylen_f <= 16 * 1024 * 1024)) return api.JSValueMakeNull(c);
    if (!(n_f >= 2 and r_f >= 1 and p_f >= 1 and maxmem_f >= 0)) return api.JSValueMakeNull(c);
    const keylen: usize = @intFromFloat(keylen_f);
    const n_val: u64 = @intFromFloat(n_f);
    const r_val: u30 = @intFromFloat(@min(r_f, @as(f64, @floatFromInt(std.math.maxInt(u30)))));
    const p_val: u30 = @intFromFloat(@min(p_f, @as(f64, @floatFromInt(std.math.maxInt(u30)))));
    if ((n_val & (n_val - 1)) != 0) return api.JSValueMakeNull(c);
    const ln: u6 = @intCast(@ctz(n_val));
    if (ln == 0 or ln > 30) return api.JSValueMakeNull(c);
    const required_mem: u128 = 128 * @as(u128, n_val) * @as(u128, r_val);
    if (required_mem > @as(u128, @intFromFloat(maxmem_f))) return api.JSValueMakeNull(c);
    if (keylen == 0) {
        const empty: [0]u8 = .{};
        return managedBytes(c, &empty, exception);
    }
    const allocator = std.heap.smp_allocator;
    const out = allocator.alloc(u8, keylen) catch return api.JSValueMakeNull(c);
    defer allocator.free(out);
    std.crypto.pwhash.scrypt.kdf(allocator, out, password, salt, .{ .ln = ln, .r = r_val, .p = p_val }) catch return api.JSValueMakeNull(c);
    return managedBytes(c, out, exception);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_random_bytes", randomBytes);
    callback.registerCallback(ctx, global, "__home_tool_sha256", sha256);
    callback.registerCallback(ctx, global, "__home_tool_crypto_hash", cryptoHash);
    callback.registerCallback(ctx, global, "__home_tool_crypto_hmac", cryptoHmac);
    callback.registerCallback(ctx, global, "__home_tool_crypto_pbkdf2", cryptoPbkdf2);
    callback.registerCallback(ctx, global, "__home_tool_crypto_hkdf", cryptoHkdf);
    callback.registerCallback(ctx, global, "__home_tool_crypto_timing_safe_equal", cryptoTimingSafeEqual);
    callback.registerCallback(ctx, global, "__home_tool_crypto_aes_gcm", cryptoAesGcm);
    callback.registerCallback(ctx, global, "__home_tool_crypto_aes_kw", cryptoAesKw);
    callback.registerCallback(ctx, global, "__home_tool_crypto_ed25519", cryptoEd25519);
    callback.registerCallback(ctx, global, "__home_tool_crypto_rsa", cryptoRsa);
    callback.registerCallback(ctx, global, "__home_tool_crypto_cipher", cryptoCipher);
    callback.registerCallback(ctx, global, "__home_tool_crypto_x25519", cryptoX25519);
    callback.registerCallback(ctx, global, "__home_tool_crypto_password_hash", cryptoPasswordHash);
    callback.registerCallback(ctx, global, "__home_tool_crypto_password_verify", cryptoPasswordVerify);
    callback.registerCallback(ctx, global, "__home_tool_crypto_ecdsa", cryptoEcdsa);
    callback.registerCallback(ctx, global, "__home_tool_crypto_scrypt", cryptoScrypt);
}

test "managed SHA256 state round trips all block boundaries and copies" {
    var data: [300]u8 = undefined;
    for (&data, 0..) |*byte, index| byte.* = "abc"[index % 3];
    var expected: [32]u8 = undefined;
    Sha256.hash(&data, &expected, .{});
    for (0..data.len + 1) |split| {
        var hasher = Sha256.init(.{});
        hasher.update(data[0..split]);
        const saved = encodeState(&hasher);
        var restored = decodeState(&saved).?;
        restored.update(data[split..]);
        var actual: [32]u8 = undefined;
        restored.final(&actual);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
        try std.testing.expectEqualSlices(u8, &saved, &encodeState(&hasher));
    }
    var invalid = encodeState(&Sha256.init(.{}));
    invalid[96] = 64;
    try std.testing.expect(decodeState(&invalid) == null);
    invalid[96] = 1;
    try std.testing.expect(decodeState(&invalid) == null);
}

test "native AES-CBC, AES-CTR, X25519, and Argon2/bcrypt round trips" {
    const key16 = [_]u8{ 0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6, 0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c };
    const iv16 = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f };
    const pt16 = [_]u8{ 0x6b, 0xc1, 0xbe, 0xe2, 0x2e, 0x40, 0x9f, 0x96, 0xe9, 0x3d, 0x7e, 0x11, 0x73, 0x93, 0x17, 0x2a };
    // NIST SP 800-38A F.2.1 AES-128-CBC Block 1 expected ciphertext
    const expected_cbc = [_]u8{ 0x76, 0x49, 0xab, 0xac, 0x81, 0x19, 0xb2, 0x46, 0xce, 0xe9, 0x8e, 0x9b, 0x12, 0xe9, 0x19, 0x7d };
    var ct16: [16]u8 = undefined;
    var dec16: [16]u8 = undefined;
    aesCbcCrypt(std.crypto.core.aes.Aes128, true, &key16, &iv16, &pt16, &ct16);
    try std.testing.expectEqualSlices(u8, &expected_cbc, &ct16);
    aesCbcCrypt(std.crypto.core.aes.Aes128, false, &key16, &iv16, &ct16, &dec16);
    try std.testing.expectEqualSlices(u8, &pt16, &dec16);

    // AES-128-CTR round trip on non-block-aligned payload
    const msg = "streaming aes-ctr payload 12345";
    var ctr_ct: [msg.len]u8 = undefined;
    var ctr_pt: [msg.len]u8 = undefined;
    aesCtrCrypt(std.crypto.core.aes.Aes128, &key16, &iv16, msg, &ctr_ct);
    aesCtrCrypt(std.crypto.core.aes.Aes128, &key16, &iv16, &ctr_ct, &ctr_pt);
    try std.testing.expectEqualSlices(u8, msg, &ctr_pt);

    // X25519 RFC 7748 agreement
    const X25519 = std.crypto.dh.X25519;
    const alice_seed: [32]u8 = @splat(0x11);
    const bob_seed: [32]u8 = @splat(0x22);
    const alice = try X25519.KeyPair.generateDeterministic(alice_seed);
    const bob = try X25519.KeyPair.generateDeterministic(bob_seed);
    const s1 = try X25519.scalarmult(alice.secret_key, bob.public_key);
    const s2 = try X25519.scalarmult(bob.secret_key, alice.public_key);
    try std.testing.expectEqualSlices(u8, &s1, &s2);

    // Argon2id + bcrypt round trip
    const io = std.Io.Threaded.global_single_threaded.io();
    var hbuf: [512]u8 = undefined;
    const a2 = try std.crypto.pwhash.argon2.strHash("hunter2", .{
        .allocator = std.testing.allocator,
        .params = .{ .t = 1, .m = 1024, .p = 1 },
        .mode = .argon2id,
        .encoding = .phc,
    }, &hbuf, io);
    try std.testing.expect(std.mem.startsWith(u8, a2, "$argon2id$"));
    try std.crypto.pwhash.argon2.strVerify(a2, "hunter2", .{ .allocator = std.testing.allocator }, io);
    const bc = try std.crypto.pwhash.bcrypt.strHash("hunter2", .{
        .params = .{ .rounds_log = 4, .silently_truncate_password = true },
        .encoding = .crypt,
    }, &hbuf, io);
    try std.testing.expect(std.mem.startsWith(u8, bc, "$2b$04$"));
    try std.crypto.pwhash.bcrypt.strVerify(bc, "hunter2", .{ .silently_truncate_password = true });
}

test "AES-192-GCM and RFC 3394 AES-KW match NIST and RFC test vectors" {
    // NIST SP 800-38D Test Case 7 (AES-192-GCM, 0-byte key/iv/pt)
    const zero_key: [24]u8 = @splat(0);
    const zero_iv: [12]u8 = @splat(0);
    var empty_ct: [0]u8 = .{};
    var tag: [16]u8 = undefined;
    aes192GcmEncrypt(&empty_ct, &tag, &.{}, &.{}, zero_iv, zero_key);
    const expected_tag_tc7 = [_]u8{ 0xcd, 0x33, 0xb2, 0x8a, 0xc7, 0x73, 0xf7, 0x4b, 0xa0, 0x0e, 0xd1, 0xf3, 0x12, 0x57, 0x24, 0x35 };
    try std.testing.expectEqualSlices(u8, &expected_tag_tc7, &tag);
    var empty_pt: [0]u8 = .{};
    try aes192GcmDecrypt(&empty_pt, &empty_ct, tag, &.{}, zero_iv, zero_key);

    // Non-empty AES-192-GCM roundtrip with AAD + tamper detection
    const msg = "aes-192-gcm payload";
    const aad = "tenant:42";
    var ct: [msg.len]u8 = undefined;
    aes192GcmEncrypt(&ct, &tag, msg, aad, zero_iv, zero_key);
    var pt: [msg.len]u8 = undefined;
    try aes192GcmDecrypt(&pt, &ct, tag, aad, zero_iv, zero_key);
    try std.testing.expectEqualSlices(u8, msg, &pt);
    var bad_tag = tag;
    bad_tag[0] ^= 1;
    try std.testing.expectError(error.AuthenticationFailed, aes192GcmDecrypt(&pt, &ct, bad_tag, aad, zero_iv, zero_key));

    // RFC 3394 Section 4.1 (128-bit KEK wrapping 128-bit Key Data)
    const kek128 = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F };
    const kd128 = [_]u8{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    const expected_kw128 = [_]u8{
        0x1F, 0xA6, 0x8B, 0x0A, 0x81, 0x12, 0xB4, 0x47,
        0xAE, 0xF3, 0x4B, 0xD8, 0xFB, 0x5A, 0x7B, 0x82,
        0x9D, 0x3E, 0x86, 0x23, 0x71, 0xD2, 0xCF, 0xE5,
    };
    var wrapped128: [24]u8 = undefined;
    aesKeyWrap(&kek128, &kd128, &wrapped128);
    try std.testing.expectEqualSlices(u8, &expected_kw128, &wrapped128);
    var unwrapped128: [16]u8 = undefined;
    try std.testing.expect(aesKeyUnwrap(&kek128, &wrapped128, &unwrapped128));
    try std.testing.expectEqualSlices(u8, &kd128, &unwrapped128);

    // RFC 3394 Section 4.6 (256-bit KEK wrapping 256-bit Key Data)
    const kek256 = [_]u8{
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
        0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1C, 0x1D, 0x1E, 0x1F,
    };
    const kd256 = [_]u8{
        0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
        0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x0E, 0x0F,
    };
    const expected_kw256 = [_]u8{
        0x28, 0xC9, 0xF4, 0x04, 0xC4, 0xB8, 0x10, 0xF4,
        0xCB, 0xCC, 0xB3, 0x5C, 0xFB, 0x87, 0xF8, 0x26,
        0x3F, 0x57, 0x86, 0xE2, 0xD8, 0x0E, 0xD3, 0x26,
        0xCB, 0xC7, 0xF0, 0xE7, 0x1A, 0x99, 0xF4, 0x3B,
        0xFB, 0x98, 0x8B, 0x9B, 0x7A, 0x02, 0xDD, 0x21,
    };
    var wrapped256: [40]u8 = undefined;
    aesKeyWrap(&kek256, &kd256, &wrapped256);
    try std.testing.expectEqualSlices(u8, &expected_kw256, &wrapped256);
    var unwrapped256: [32]u8 = undefined;
    try std.testing.expect(aesKeyUnwrap(&kek256, &wrapped256, &unwrapped256));
    try std.testing.expectEqualSlices(u8, &kd256, &unwrapped256);
    wrapped256[0] ^= 0x80;
    try std.testing.expect(!aesKeyUnwrap(&kek256, &wrapped256, &unwrapped256));
}

test "NIST SP 800-38D AES-GCM arbitrary IV lengths (8 and 16 bytes)" {
    const pt = "hello arbitrary-iv gcm!";
    const aad = "aad-vec";
    const key16: [16]u8 = @splat(0x11);
    const key24: [24]u8 = @splat(0x11);
    const key32: [32]u8 = @splat(0x11);
    const iv16: [16]u8 = @splat(0x22);
    const iv8: [8]u8 = @splat(0x22);

    const cases = .{
        .{ &key16, &iv16, "9b5d0fb3b578f591f6c989400736810e3309ebd9f38f86", "7ca795bb705f5317051e04733af115f1" },
        .{ &key24, &iv16, "be9baae6c34cb66799f075777de718dcf3fdb3acb980c7", "6c731206ce08f9a97fb3f697bc4ea1ac" },
        .{ &key32, &iv16, "74d67d43f1c7fec051989245ae5e44096eab4fc24e3213", "0598881bbd46f9c48eb3947bd5ef9ea6" },
        .{ &key32, &iv8, "343e3e636a5ac6711cd1393064263e09fb93207ace446f", "04416079ffcddde3d6473955c77ba1fc" },
    };
    inline for (cases) |c| {
        var ct: [pt.len]u8 = undefined;
        var tag: [16]u8 = undefined;
        aesGcmAnyIvEncrypt(&ct, &tag, pt, aad, c[1], c[0]);
        var exp_ct: [pt.len]u8 = undefined;
        var exp_tag: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&exp_ct, c[2]);
        _ = try std.fmt.hexToBytes(&exp_tag, c[3]);
        try std.testing.expectEqualSlices(u8, &exp_ct, &ct);
        try std.testing.expectEqualSlices(u8, &exp_tag, &tag);

        var dec: [pt.len]u8 = undefined;
        try aesGcmAnyIvDecrypt(&dec, &ct, tag, aad, c[1], c[0]);
        try std.testing.expectEqualSlices(u8, pt, &dec);

        var bad_tag = tag;
        bad_tag[15] ^= 0x01;
        try std.testing.expectError(error.AuthenticationFailed, aesGcmAnyIvDecrypt(&dec, &ct, bad_tag, aad, c[1], c[0]));
    }
}
