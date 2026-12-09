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
    if (alg_num == 2) {
        const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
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
