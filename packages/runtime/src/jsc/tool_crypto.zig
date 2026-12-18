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
    if (bytes.len > 0) {
        const raw = api.JSObjectGetTypedArrayBytesPtr(ctx, result, exception) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(raw))[0..bytes.len], bytes);
    }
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
        const kp = X25519.KeyPair.generateDeterministic(seed) catch return api.JSValueMakeNull(c);
        var out: [64]u8 = undefined;
        @memcpy(out[0..32], &kp.secret_key);
        @memcpy(out[32..64], &kp.public_key);
        return managedBytes(c, &out, exception);
    }
    if (op == 1 and count >= 2) {
        const priv = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNull(c);
        if (priv.len != X25519.secret_length) return api.JSValueMakeNull(c);
        const pub_key = X25519.recoverPublicKey(priv[0..32].*) catch return api.JSValueMakeNull(c);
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
            const cost: u6 = @intCast(@min(@as(u32, 31), @max(@as(u32, 4), if (p1 == 0) @as(u32, 10) else p1)));
            const out = std.crypto.pwhash.bcrypt.strHash(password, .{
                .params = .{ .rounds_log = cost, .silently_truncate_password = true },
                .encoding = .crypt,
            }, &outbuf, io) catch return api.JSValueMakeNull(c);
            return rsaMakeJsString(c, out);
        },
        else => return api.JSValueMakeNull(c),
    }
}

/// `__home_tool_crypto_password_verify(passwordBytes, hashBytes)` -> 1 (ok) | 0 (mismatch) | -1 (unsupported)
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
    if (hash.len == 0) return api.JSValueMakeNumber(c, 0);

    const allocator = std.heap.smp_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    if (std.mem.startsWith(u8, hash, "$argon2")) {
        std.crypto.pwhash.argon2.strVerify(hash, password, .{ .allocator = allocator }, io) catch |err| {
            if (err == error.PasswordVerificationFailed) return api.JSValueMakeNumber(c, 0);
            return api.JSValueMakeNumber(c, -1);
        };
        return api.JSValueMakeNumber(c, 1);
    }
    if (std.mem.startsWith(u8, hash, "$2")) {
        std.crypto.pwhash.bcrypt.strVerify(hash, password, .{ .silently_truncate_password = true }) catch |err| {
            if (err == error.PasswordVerificationFailed) return api.JSValueMakeNumber(c, 0);
            return api.JSValueMakeNumber(c, -1);
        };
        return api.JSValueMakeNumber(c, 1);
    }
    return api.JSValueMakeNumber(c, -1);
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
    callback.registerCallback(ctx, global, "__home_tool_crypto_cipher", cryptoCipher);
    callback.registerCallback(ctx, global, "__home_tool_crypto_x25519", cryptoX25519);
    callback.registerCallback(ctx, global, "__home_tool_crypto_password_hash", cryptoPasswordHash);
    callback.registerCallback(ctx, global, "__home_tool_crypto_password_verify", cryptoPasswordVerify);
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
