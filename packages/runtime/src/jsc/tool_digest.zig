//! Streaming digests and HMACs, PBKDF2 and HKDF: the native half of
//! tool_digest.js. State lives here between updates, so a hash of a large file
//! holds none of it.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");
const hash = std.crypto.hash;

const allocator = std.heap.c_allocator;

/// In the order of `ALGORITHMS` in tool_digest.js.
const Algorithm = enum(u8) {
    md4,
    md5,
    ripemd160,
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,
    sha512_224,
    sha512_256,
    sha3_224,
    sha3_256,
    sha3_384,
    sha3_512,
    blake2b256,
    blake2b512,
    blake2s256,
    shake128,
    shake256,
    md5_sha1,
};

const State = union(Algorithm) {
    md4: Md4,
    md5: hash.Md5,
    ripemd160: Ripemd160,
    sha1: hash.Sha1,
    sha224: hash.sha2.Sha224,
    sha256: hash.sha2.Sha256,
    sha384: hash.sha2.Sha384,
    sha512: hash.sha2.Sha512,
    sha512_224: hash.sha2.Sha512_224,
    sha512_256: hash.sha2.Sha512_256,
    sha3_224: hash.sha3.Sha3_224,
    sha3_256: hash.sha3.Sha3_256,
    sha3_384: hash.sha3.Sha3_384,
    sha3_512: hash.sha3.Sha3_512,
    blake2b256: hash.blake2.Blake2b256,
    blake2b512: hash.blake2.Blake2b512,
    blake2s256: hash.blake2.Blake2s256,
    shake128: hash.sha3.Shake128,
    shake256: hash.sha3.Shake256,
    md5_sha1: Md5Sha1,

    fn init(algorithm: Algorithm) State {
        switch (algorithm) {
            inline else => |tag| return @unionInit(State, @tagName(tag), @FieldType(State, @tagName(tag)).init(.{})),
        }
    }

    fn update(self: *State, bytes: []const u8) void {
        switch (self.*) {
            inline else => |*state| state.update(bytes),
        }
    }

    /// Fills `out`, which is the digest's own size unless it is extendable.
    fn final(self: *State, out: []u8) void {
        switch (self.*) {
            .shake128, .shake256 => {},
            inline else => |*state| {
                var digest: [@TypeOf(state.*).digest_length]u8 = undefined;
                state.final(&digest);
                const length = @min(out.len, digest.len);
                @memcpy(out[0..length], digest[0..length]);
            },
        }
        switch (self.*) {
            inline .shake128, .shake256 => |*state| state.squeeze(out),
            else => {},
        }
    }

    fn digestLength(algorithm: Algorithm) usize {
        return switch (algorithm) {
            inline else => |tag| @FieldType(State, @tagName(tag)).digest_length,
        };
    }

    fn blockLength(algorithm: Algorithm) usize {
        return switch (algorithm) {
            inline else => |tag| @FieldType(State, @tagName(tag)).block_length,
        };
    }
};

/// The pair of digests TLS 1.0 signs, one after the other.
const Md5Sha1 = struct {
    pub const digest_length = hash.Md5.digest_length + hash.Sha1.digest_length;
    pub const block_length = 64;

    md5: hash.Md5,
    sha1: hash.Sha1,

    pub fn init(_: struct {}) Md5Sha1 {
        return .{ .md5 = .init(.{}), .sha1 = .init(.{}) };
    }

    pub fn update(self: *Md5Sha1, bytes: []const u8) void {
        self.md5.update(bytes);
        self.sha1.update(bytes);
    }

    pub fn final(self: *Md5Sha1, out: *[digest_length]u8) void {
        self.md5.final(out[0..hash.Md5.digest_length]);
        self.sha1.final(out[hash.Md5.digest_length..]);
    }
};

/// Bosselaers' and Rivest's designs share MD5's padding and feed 64-byte
/// blocks to a compression function over 32-bit words.
fn LittleEndianHash(comptime words: usize, comptime compress: fn (*[words]u32, [16]u32) void) type {
    return struct {
        const Self = @This();
        pub const digest_length = words * 4;
        pub const block_length = 64;
        pub const Options = struct {};

        words: [words]u32,
        buffer: [64]u8 = undefined,
        buffered: usize = 0,
        total: u64 = 0,

        pub fn init(_: Options) Self {
            const initial = [_]u32{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 };
            return .{ .words = initial[0..words].* };
        }

        pub fn hash(bytes: []const u8, out: *[digest_length]u8, options: Options) void {
            var self = init(options);
            self.update(bytes);
            self.final(out);
        }

        fn block(self: *Self, bytes: *const [64]u8) void {
            var message: [16]u32 = undefined;
            for (&message, 0..) |*word, index| word.* = std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
            compress(&self.words, message);
        }

        pub fn update(self: *Self, bytes: []const u8) void {
            self.total +%= bytes.len;
            var rest = bytes;
            if (self.buffered > 0) {
                const taken = @min(64 - self.buffered, rest.len);
                @memcpy(self.buffer[self.buffered..][0..taken], rest[0..taken]);
                self.buffered += taken;
                rest = rest[taken..];
                if (self.buffered < 64) return;
                self.block(&self.buffer);
                self.buffered = 0;
            }
            while (rest.len >= 64) : (rest = rest[64..]) self.block(rest[0..64]);
            @memcpy(self.buffer[0..rest.len], rest);
            self.buffered = rest.len;
        }

        pub fn final(self: *Self, out: *[digest_length]u8) void {
            const bits = self.total *% 8;
            var padding: [72]u8 = @splat(0);
            padding[0] = 0x80;
            const length = (if (self.buffered < 56) @as(usize, 56) else 120) - self.buffered;
            self.update(padding[0..length]);
            var count: [8]u8 = undefined;
            std.mem.writeInt(u64, &count, bits, .little);
            self.update(&count);
            for (self.words, 0..) |word, index| std.mem.writeInt(u32, out[index * 4 ..][0..4], word, .little);
        }
    };
}

/// RFC 1320.
const Md4 = LittleEndianHash(4, struct {
    fn compress(state: *[4]u32, x: [16]u32) void {
        const orders = [3][16]u8{
            .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
            .{ 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15 },
            .{ 0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15 },
        };
        const shifts = [3][4]u5{ .{ 3, 7, 11, 19 }, .{ 3, 5, 9, 13 }, .{ 3, 9, 11, 15 } };
        var s = state.*;
        for (orders, shifts, [_]u32{ 0, 0x5a827999, 0x6ed9eba1 }, 0..) |order, shift, constant, round| {
            for (order, 0..) |word, step| {
                const f = switch (round) {
                    0 => (s[1] & s[2]) | (~s[1] & s[3]),
                    1 => (s[1] & s[2]) | (s[1] & s[3]) | (s[2] & s[3]),
                    else => s[1] ^ s[2] ^ s[3],
                };
                const next = std.math.rotl(u32, s[0] +% f +% x[word] +% constant, @as(u32, shift[step % 4]));
                // Assigning the literal straight to `s` would overwrite what it reads.
                const turned = [4]u32{ s[3], next, s[1], s[2] };
                s = turned;
            }
        }
        for (state, s) |*word, added| word.* +%= added;
    }
}.compress);

/// Dobbertin, Bosselaers and Preneel, "RIPEMD-160: A Strengthened Version of RIPEMD".
const Ripemd160 = LittleEndianHash(5, struct {
    const left_words = [5][16]u8{
        .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 },
        .{ 7, 4, 13, 1, 10, 6, 15, 3, 12, 0, 9, 5, 2, 14, 11, 8 },
        .{ 3, 10, 14, 4, 9, 15, 8, 1, 2, 7, 0, 6, 13, 11, 5, 12 },
        .{ 1, 9, 11, 10, 0, 8, 12, 4, 13, 3, 7, 15, 14, 5, 6, 2 },
        .{ 4, 0, 5, 9, 7, 12, 2, 10, 14, 1, 3, 8, 11, 6, 15, 13 },
    };
    const right_words = [5][16]u8{
        .{ 5, 14, 7, 0, 9, 2, 11, 4, 13, 6, 15, 8, 1, 10, 3, 12 },
        .{ 6, 11, 3, 7, 0, 13, 5, 10, 14, 15, 8, 12, 4, 9, 1, 2 },
        .{ 15, 5, 1, 3, 7, 14, 6, 9, 11, 8, 12, 2, 10, 0, 4, 13 },
        .{ 8, 6, 4, 1, 3, 11, 15, 0, 5, 12, 2, 13, 9, 7, 10, 14 },
        .{ 12, 15, 10, 4, 1, 5, 8, 7, 6, 2, 13, 14, 0, 3, 9, 11 },
    };
    const left_shifts = [5][16]u5{
        .{ 11, 14, 15, 12, 5, 8, 7, 9, 11, 13, 14, 15, 6, 7, 9, 8 },
        .{ 7, 6, 8, 13, 11, 9, 7, 15, 7, 12, 15, 9, 11, 7, 13, 12 },
        .{ 11, 13, 6, 7, 14, 9, 13, 15, 14, 8, 13, 6, 5, 12, 7, 5 },
        .{ 11, 12, 14, 15, 14, 15, 9, 8, 9, 14, 5, 6, 8, 6, 5, 12 },
        .{ 9, 15, 5, 11, 6, 8, 13, 12, 5, 12, 13, 14, 11, 8, 5, 6 },
    };
    const right_shifts = [5][16]u5{
        .{ 8, 9, 9, 11, 13, 15, 15, 5, 7, 7, 8, 11, 14, 14, 12, 6 },
        .{ 9, 13, 15, 7, 12, 8, 9, 11, 7, 7, 12, 7, 6, 15, 13, 11 },
        .{ 9, 7, 15, 11, 8, 6, 6, 14, 12, 13, 5, 14, 13, 13, 7, 5 },
        .{ 15, 5, 8, 11, 14, 14, 6, 14, 6, 9, 12, 9, 12, 5, 15, 8 },
        .{ 8, 5, 12, 9, 12, 5, 14, 6, 8, 13, 6, 5, 15, 13, 11, 11 },
    };
    const left_constants = [5]u32{ 0, 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xa953fd4e };
    const right_constants = [5]u32{ 0x50a28be6, 0x5c4dd124, 0x6d703ef3, 0x7a6d76e9, 0 };

    fn mix(round: usize, b: u32, c: u32, d: u32) u32 {
        return switch (round) {
            0 => b ^ c ^ d,
            1 => (b & c) | (~b & d),
            2 => (b | ~c) ^ d,
            3 => (b & d) | (c & ~d),
            else => b ^ (c | ~d),
        };
    }

    fn line(start: [5]u32, x: [16]u32, order: [5][16]u8, shifts: [5][16]u5, constants: [5]u32, reversed: bool) [5]u32 {
        var s = start;
        for (order, shifts, constants, 0..) |words, amounts, constant, round| {
            for (words, amounts) |word, amount| {
                const f = mix(if (reversed) 4 - round else round, s[1], s[2], s[3]);
                const next = std.math.rotl(u32, s[0] +% f +% x[word] +% constant, @as(u32, amount)) +% s[4];
                // Assigning the literal straight to `s` would overwrite what it reads.
                const turned = [5]u32{ s[4], next, s[1], std.math.rotl(u32, s[2], 10), s[3] };
                s = turned;
            }
        }
        return s;
    }

    fn compress(state: *[5]u32, x: [16]u32) void {
        const left = line(state.*, x, left_words, left_shifts, left_constants, false);
        const right = line(state.*, x, right_words, right_shifts, right_constants, true);
        const h = state.*;
        state.* = .{
            h[1] +% left[2] +% right[3],
            h[2] +% left[3] +% right[4],
            h[3] +% left[4] +% right[0],
            h[4] +% left[0] +% right[1],
            h[0] +% left[1] +% right[2],
        };
    }
}.compress);

const Hasher = struct {
    state: State,
    /// HMAC's outer hash, already fed its padded key.
    outer: ?State = null,

    fn initKeyed(algorithm: Algorithm, key: []const u8) Hasher {
        var block: [200]u8 = @splat(0);
        const size = State.blockLength(algorithm);
        if (key.len > size) {
            var short: State = .init(algorithm);
            short.update(key);
            short.final(block[0..State.digestLength(algorithm)]);
        } else @memcpy(block[0..key.len], key);
        var self: Hasher = .{ .state = .init(algorithm), .outer = .init(algorithm) };
        for (block[0..size]) |*byte| byte.* ^= 0x36;
        self.state.update(block[0..size]);
        for (block[0..size]) |*byte| byte.* ^= 0x36 ^ 0x5c;
        self.outer.?.update(block[0..size]);
        return self;
    }

    fn final(self: *Hasher, out: []u8) void {
        if (self.outer) |*outer| {
            var inner: [64]u8 = undefined;
            const digest = inner[0..State.digestLength(self.state)];
            self.state.final(digest);
            outer.update(digest);
            outer.final(out);
        } else self.state.final(out);
    }
};

/// HMAC over `parts`, starting from a keyed state that is left alone.
fn mac(keyed: Hasher, parts: []const []const u8, out: []u8) void {
    var hasher = keyed;
    for (parts) |part| hasher.state.update(part);
    hasher.final(out);
}

fn pbkdf2(algorithm: Algorithm, password: []const u8, salt: []const u8, rounds: u32, out: []u8) void {
    const keyed: Hasher = .initKeyed(algorithm, password);
    const size = State.digestLength(algorithm);
    var index: u32 = 1;
    var rest = out;
    while (rest.len > 0) : (index += 1) {
        var counter: [4]u8 = undefined;
        std.mem.writeInt(u32, &counter, index, .big);
        var last: [64]u8 = undefined;
        mac(keyed, &.{ salt, &counter }, last[0..size]);
        var sum = last;
        for (1..rounds) |_| {
            const previous = last;
            mac(keyed, &.{previous[0..size]}, last[0..size]);
            for (sum[0..size], last[0..size]) |*byte, added| byte.* ^= added;
        }
        const taken = @min(size, rest.len);
        @memcpy(rest[0..taken], sum[0..taken]);
        rest = rest[taken..];
    }
}

/// RFC 5869. The caller keeps `out` within 255 digests.
fn hkdf(algorithm: Algorithm, key: []const u8, salt: []const u8, info: []const u8, out: []u8) void {
    const size = State.digestLength(algorithm);
    var extracted: [64]u8 = undefined;
    mac(.initKeyed(algorithm, salt), &.{key}, extracted[0..size]);
    const keyed: Hasher = .initKeyed(algorithm, extracted[0..size]);
    var last: [64]u8 = undefined;
    var used: usize = 0;
    var index: u8 = 1;
    var rest = out;
    while (rest.len > 0) : (index += 1) {
        const previous = last;
        mac(keyed, &.{ previous[0..used], info, &.{index} }, last[0..size]);
        used = size;
        const taken = @min(size, rest.len);
        @memcpy(rest[0..taken], last[0..taken]);
        rest = rest[taken..];
        if (rest.len == 0) break;
    }
}

// --- JavaScript bindings ---

const Class = extern struct {
    version: c_int = 0,
    attributes: c_uint = 0,
    class_name: [*:0]const u8,
    before: [4]?*const anyopaque = @splat(null),
    finalize: ?*const fn (?*types.JSObject) callconv(.c) void,
    after: [9]?*const anyopaque = @splat(null),
};
extern "c" fn JSClassCreate(definition: *const Class) ?*anyopaque;
extern "c" fn JSObjectGetPrivate(object: ?*types.JSObject) ?*anyopaque;
extern "c" fn JSValueIsObjectOfClass(ctx: ?*types.JSContextRef, value: ?*types.JSValue, class: ?*anyopaque) bool;

var hasher_class: std.atomic.Value(?*anyopaque) = .init(null);

fn hasherClass() ?*anyopaque {
    if (hasher_class.load(.acquire)) |class| return class;
    const created = JSClassCreate(&.{ .class_name = "Hasher", .finalize = finalizeHasher });
    return hasher_class.cmpxchgStrong(null, created, .acq_rel, .acquire) orelse created;
}

fn finalizeHasher(object: ?*types.JSObject) callconv(.c) void {
    const hasher: *Hasher = @ptrCast(@alignCast(JSObjectGetPrivate(object) orelse return));
    std.crypto.secureZero(u8, std.mem.asBytes(hasher));
    allocator.destroy(hasher);
}

const Args = struct {
    ctx: *types.JSContextRef,
    count: usize,
    values: [*c]const ?*types.JSValue,

    fn number(self: Args, comptime T: type, index: usize) T {
        if (index >= self.count) return 0;
        return std.math.lossyCast(T, api.JSValueToNumber(self.ctx, self.values[index], null));
    }

    fn algorithm(self: Args) ?Algorithm {
        const index = self.number(u8, 0);
        return if (index <= @backingInt(Algorithm.md5_sha1)) @fromBackingInt(index) else null;
    }

    fn hasher(self: Args) ?*Hasher {
        if (self.count == 0 or !JSValueIsObjectOfClass(self.ctx, self.values[0], hasherClass())) return null;
        return @ptrCast(@alignCast(JSObjectGetPrivate(api.JSValueToObject(self.ctx, self.values[0], null))));
    }

    fn bytes(self: Args, index: usize) ?[]u8 {
        if (index >= self.count) return null;
        if (api.JSValueGetTypedArrayType(self.ctx, self.values[index], null) != .kJSTypedArrayTypeUint8Array) return null;
        const object = api.JSValueToObject(self.ctx, self.values[index], null) orelse return null;
        const length = api.JSObjectGetTypedArrayByteLength(self.ctx, object, null);
        if (length == 0) return &.{};
        const base: [*]u8 = @ptrCast(api.JSObjectGetTypedArrayBytesPtr(self.ctx, object, null) orelse return null);
        return base[api.JSObjectGetTypedArrayByteOffset(self.ctx, object, null)..][0..length];
    }

    fn wrapHasher(self: Args, value: Hasher) ?*types.JSValue {
        const owned = allocator.create(Hasher) catch return null;
        owned.* = value;
        const object = api.JSObjectMake(self.ctx, hasherClass(), owned) orelse {
            allocator.destroy(owned);
            return null;
        };
        return @ptrCast(object);
    }
};

fn wrap(comptime native: fn (Args) ?*types.JSValue) api.JSObjectCallAsFunctionCallback {
    return struct {
        fn call(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, values: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
            const c = ctx orelse return null;
            return native(.{ .ctx = c, .count = count, .values = values }) orelse api.JSValueMakeUndefined(c);
        }
    }.call;
}

/// (algorithm, key?) => hasher
fn createNative(args: Args) ?*types.JSValue {
    const algorithm = args.algorithm() orelse return null;
    if (args.count < 2) return args.wrapHasher(.{ .state = .init(algorithm) });
    return args.wrapHasher(.initKeyed(algorithm, args.bytes(1) orelse return null));
}

/// (hasher, bytes)
fn updateNative(args: Args) ?*types.JSValue {
    const hasher = args.hasher() orelse return null;
    hasher.state.update(args.bytes(1) orelse return null);
    return null;
}

/// (hasher, out): fills `out`. The hasher must not be used again.
fn finalNative(args: Args) ?*types.JSValue {
    const hasher = args.hasher() orelse return null;
    hasher.final(args.bytes(1) orelse return null);
    return null;
}

/// (hasher) => hasher
fn copyNative(args: Args) ?*types.JSValue {
    return args.wrapHasher((args.hasher() orelse return null).*);
}

/// (algorithm, password, salt, rounds, out)
fn pbkdf2Native(args: Args) ?*types.JSValue {
    const algorithm = args.algorithm() orelse return null;
    pbkdf2(algorithm, args.bytes(1) orelse return null, args.bytes(2) orelse return null, args.number(u32, 3), args.bytes(4) orelse return null);
    return null;
}

/// (algorithm, key, salt, info, out)
fn hkdfNative(args: Args) ?*types.JSValue {
    const algorithm = args.algorithm() orelse return null;
    hkdf(algorithm, args.bytes(1) orelse return null, args.bytes(2) orelse return null, args.bytes(3) orelse return null, args.bytes(4) orelse return null);
    return null;
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_digest_create", wrap(createNative));
    callback.registerCallback(ctx, global, "__home_tool_digest_update", wrap(updateNative));
    callback.registerCallback(ctx, global, "__home_tool_digest_final", wrap(finalNative));
    callback.registerCallback(ctx, global, "__home_tool_digest_copy", wrap(copyNative));
    callback.registerCallback(ctx, global, "__home_tool_digest_pbkdf2", wrap(pbkdf2Native));
    callback.registerCallback(ctx, global, "__home_tool_digest_hkdf", wrap(hkdfNative));
}

fn expectDigest(algorithm: Algorithm, comptime expected: []const u8, bytes: []const u8) !void {
    var want: [expected.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, expected);
    var out: [want.len]u8 = undefined;
    // One update, then a byte at a time.
    var whole: State = .init(algorithm);
    whole.update(bytes);
    whole.final(&out);
    try std.testing.expectEqualSlices(u8, &want, &out);
    var pieces: State = .init(algorithm);
    for (bytes) |*byte| pieces.update(byte[0..1]);
    pieces.final(&out);
    try std.testing.expectEqualSlices(u8, &want, &out);
}

test "MD4 and RIPEMD-160 vectors" {
    const digits: [8][10]u8 = @splat("1234567890".*);
    try expectDigest(.md4, "31d6cfe0d16ae931b73c59d7e0c089c0", "");
    try expectDigest(.md4, "a448017aaf21d8525fc10ae87aa6729d", "abc");
    try expectDigest(.md4, "e33b4ddc9c38f2199c3e7b164fcc0536", std.mem.asBytes(&digits));
    try expectDigest(.ripemd160, "9c1185a5c5e9fc54612808977ee8f548b2258d31", "");
    try expectDigest(.ripemd160, "8eb208f7e05d987a9b044a8e98c6b087f15a0bfc", "abc");
    try expectDigest(.ripemd160, "9b752e45573d4b39f4dbd3323cab82bf63326bfb", std.mem.asBytes(&digits));
}

test "truncated and extendable digests" {
    try expectDigest(.md5_sha1, "900150983cd24fb0d6963f7d28e17f72a9993e364706816aba3e25717850c26c9cd0d89d", "abc");
    try expectDigest(.sha512_256, "53048e2681941ef99b2e29b76b4c7dabe4c2d0c634fc6d46e0e2f13107e7af23", "abc");
    try expectDigest(.shake128, "5881092dd8", "abc");
    try expectDigest(.blake2b256, "bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319", "abc");
}

test "keyed derivations agree with the standard library" {
    const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
    const long: [100]u8 = @splat('k');
    for ([_][]const u8{ "key", &long }) |key| {
        var want: [32]u8 = undefined;
        HmacSha256.create(&want, "abc", key);
        var got: [32]u8 = undefined;
        mac(.initKeyed(.sha256, key), &.{"abc"}, &got);
        try std.testing.expectEqualSlices(u8, &want, &got);
    }
    var want: [70]u8 = undefined;
    var got: [70]u8 = undefined;
    try std.crypto.pwhash.pbkdf2(&want, "pw", "salt", 3, HmacSha256);
    pbkdf2(.sha256, "pw", "salt", 3, &got);
    try std.testing.expectEqualSlices(u8, &want, &got);
    const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
    Hkdf.expand(&want, "info", Hkdf.extract("salt", "key"));
    hkdf(.sha256, "key", "salt", "info", &got);
    try std.testing.expectEqualSlices(u8, &want, &got);
}
