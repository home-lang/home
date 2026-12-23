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
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, state, exception) orelse return null;
    // Decode before another JS call can invalidate the borrowed managed view.
    const state_bytes: *const [state_length]u8 = @ptrCast(raw);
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
    const target = api.JSObjectGetTypedArrayBytesPtr(c, state, exception) orelse return null;
    @memcpy(@as([*]u8, @ptrCast(target))[0..state_length], &next);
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
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, object, exception) orelse return api.JSValueMakeBoolean(c, false);
    const bytes: [*]u8 = @ptrCast(raw);
    // Unlike Io.random, randomSecure never substitutes a weak seed when the
    // OS entropy source fails. No JS calls occur while the borrowed view is held.
    const io = std.Io.Threaded.global_single_threaded.io();
    io.randomSecure(bytes[0..length]) catch return api.JSValueMakeBoolean(c, false);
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
    if (count != 2 or args[0] == null) return api.JSValueMakeBoolean(c, false);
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
    // (encrypt: bool, key: u8[16|32], iv: u8[12], aad: u8[], data: u8[])
    if (count != 5 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const is_encrypt = api.JSValueToBoolean(c, args[0]);
    const key = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeBoolean(c, false);
    const iv = sliceFromUint8Array(c, args[2], exception) orelse return api.JSValueMakeBoolean(c, false);
    const aad = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeBoolean(c, false);
    const data = sliceFromUint8Array(c, args[4], exception) orelse return api.JSValueMakeBoolean(c, false);
    if (iv.len != 12) return api.JSValueMakeBoolean(c, false);
    if (key.len != 16 and key.len != 32) return api.JSValueMakeBoolean(c, false);

    const allocator = std.heap.smp_allocator;
    if (is_encrypt) {
        const out = allocator.alloc(u8, data.len + 16) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        var tag: [16]u8 = undefined;
        if (key.len == 16) {
            std.crypto.aead.aes_gcm.Aes128Gcm.encrypt(out[0..data.len], &tag, data, aad, iv[0..12].*, key[0..16].*);
        } else {
            std.crypto.aead.aes_gcm.Aes256Gcm.encrypt(out[0..data.len], &tag, data, aad, iv[0..12].*, key[0..32].*);
        }
        @memcpy(out[data.len..][0..16], &tag);
        return managedBytes(c, out, exception);
    } else {
        if (data.len < 16) return api.JSValueMakeBoolean(c, false);
        const ct_len = data.len - 16;
        const out = allocator.alloc(u8, ct_len) catch return api.JSValueMakeBoolean(c, false);
        defer allocator.free(out);
        const tag = data[ct_len..][0..16].*;
        if (key.len == 16) {
            std.crypto.aead.aes_gcm.Aes128Gcm.decrypt(out, data[0..ct_len], tag, aad, iv[0..12].*, key[0..16].*) catch return api.JSValueMakeBoolean(c, false);
        } else {
            std.crypto.aead.aes_gcm.Aes256Gcm.decrypt(out, data[0..ct_len], tag, aad, iv[0..12].*, key[0..32].*) catch return api.JSValueMakeBoolean(c, false);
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

fn bigModPow(allocator: std.mem.Allocator, base_in: *const BigInt, exp_in: *const BigInt, mod: *const BigInt) !BigInt {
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

const small_primes = [_]u32{
    3,   5,   7,   11,  13,  17,  19,  23,  29,  31,  37,  41,  43,  47,  53,  59,
    61,  67,  71,  73,  79,  83,  89,  97,  101, 103, 107, 109, 113, 127, 131, 137,
    139, 149, 151, 157, 163, 167, 173, 179, 181, 191, 193, 197, 199, 211, 223, 227,
    229, 233, 239, 241, 251, 257, 263, 269, 271, 277, 281, 283, 293, 307, 311, 313,
};

fn isProbablePrime(allocator: std.mem.Allocator, n: *const BigInt) !bool {
    var two = try BigInt.initSet(allocator, 2);
    defer two.deinit();
    if (n.order(two) == .lt) return false;
    if (!n.isOdd()) return n.order(two) == .eq;

    var q = try BigInt.init(allocator);
    defer q.deinit();
    var r = try BigInt.init(allocator);
    defer r.deinit();
    var p_big = try BigInt.init(allocator);
    defer p_big.deinit();
    for (small_primes) |sp| {
        try p_big.set(sp);
        if (n.order(p_big) == .eq) return true;
        try q.divTrunc(&r, n, &p_big);
        if (r.eqlZero()) return false;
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

    const witnesses = [_]u32{ 2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37 };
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

fn generatePrime(allocator: std.mem.Allocator, bits: usize) !BigInt {
    const byte_len = (bits + 7) / 8;
    const raw = try allocator.alloc(u8, byte_len);
    defer allocator.free(raw);
    const hex_buf = try allocator.alloc(u8, byte_len * 2);
    defer allocator.free(hex_buf);
    const hex_chars = "0123456789abcdef";
    const io = std.Io.Threaded.global_single_threaded.io();

    var candidate = try BigInt.init(allocator);
    errdefer candidate.deinit();
    var two = try BigInt.initSet(allocator, 2);
    defer two.deinit();

    while (true) {
        try io.randomSecure(raw);
        // Set top two bits so p*q has exact modulus bit length, and bottom bit so odd.
        raw[0] |= 0xC0;
        raw[byte_len - 1] |= 0x01;
        for (raw, 0..) |b, i| {
            hex_buf[i * 2] = hex_chars[b >> 4];
            hex_buf[i * 2 + 1] = hex_chars[b & 0x0F];
        }
        try candidate.setString(16, hex_buf);
        var steps: usize = 0;
        while (steps < 2048) : (steps += 1) {
            if (try isProbablePrime(allocator, &candidate)) {
                return candidate;
            }
            try candidate.add(&candidate, &two);
        }
    }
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
    const op: i32 = @intFromFloat(api.JSValueToNumber(c, args[0], exception));
    const allocator = std.heap.smp_allocator;

    // op 0: generate(modulusBits, publicExponent) -> { n, e, d, p, q, dp, dq, qi }
    if (op == 0) {
        const mod_bits_f = if (count >= 2) api.JSValueToNumber(c, args[1], null) else 2048.0;
        const pub_exp_f = if (count >= 3) api.JSValueToNumber(c, args[2], null) else 65537.0;
        if (!std.math.isFinite(mod_bits_f) or mod_bits_f < 512 or mod_bits_f > 4096) return api.JSValueMakeNull(c);
        const mod_bits: usize = @intFromFloat(mod_bits_f);
        const pub_exp: u64 = if (std.math.isFinite(pub_exp_f) and pub_exp_f >= 3) @intFromFloat(pub_exp_f) else 65537;

        const half_bits = mod_bits / 2;
        var e = BigInt.initSet(allocator, pub_exp) catch return api.JSValueMakeNull(c);
        defer e.deinit();
        var one = BigInt.initSet(allocator, 1) catch return api.JSValueMakeNull(c);
        defer one.deinit();

        var attempts: usize = 0;
        while (attempts < 16) : (attempts += 1) {
            var p = generatePrime(allocator, half_bits) catch return api.JSValueMakeNull(c);
            defer p.deinit();
            var q = generatePrime(allocator, mod_bits - half_bits) catch return api.JSValueMakeNull(c);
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

    return api.JSValueMakeNull(c);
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
    callback.registerCallback(ctx, global, "__home_tool_crypto_ed25519", cryptoEd25519);
    callback.registerCallback(ctx, global, "__home_tool_crypto_rsa", cryptoRsa);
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
