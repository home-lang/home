//! Bounded RFC 1950/1951/1952 data operations for the repository-tool host.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

pub const max_bytes = 64 * 1024 * 1024;
const zstd_max_bytes = 32 * 1024 * 1024;
const brotli_max_bytes = 64 * 1024 * 1024;

const BrotliEncFns = struct {
    createInstance: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    setParameter: *const fn (*anyopaque, c_int, u32) callconv(.c) c_int,
    compressStream: *const fn (*anyopaque, c_int, *usize, *?[*]const u8, *usize, *?[*]u8, ?*usize) callconv(.c) c_int,
    isFinished: *const fn (*anyopaque) callconv(.c) c_int,
    destroyInstance: *const fn (*anyopaque) callconv(.c) void,
};

const BrotliDecFns = struct {
    createInstance: *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque,
    setParameter: *const fn (*anyopaque, c_int, u32) callconv(.c) c_int,
    decompressStream: *const fn (*anyopaque, *usize, *?[*]const u8, *usize, *?[*]u8, ?*usize) callconv(.c) c_int,
    destroyInstance: *const fn (*anyopaque) callconv(.c) void,
};

var g_brotli_enc_loaded: bool = false;
var g_brotli_enc_fns: ?BrotliEncFns = null;
var g_brotli_dec_loaded: bool = false;
var g_brotli_dec_fns: ?BrotliDecFns = null;
var g_brotli_decs: [64]?*anyopaque = @splat(null);

fn loadLibBrotliEnc() ?BrotliEncFns {
    if (comptime builtin.os.tag == .windows) return null;
    if (g_brotli_enc_loaded) return g_brotli_enc_fns;
    g_brotli_enc_loaded = true;
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "/opt/homebrew/lib/libbrotlienc.dylib",
            "/usr/local/lib/libbrotlienc.dylib",
            "libbrotlienc.1.dylib",
            "libbrotlienc.dylib",
        },
        .linux => &.{
            "libbrotlienc.so.1",
            "libbrotlienc.so",
            "/lib/x86_64-linux-gnu/libbrotlienc.so.1",
            "/usr/lib/x86_64-linux-gnu/libbrotlienc.so.1",
            "/usr/lib/aarch64-linux-gnu/libbrotlienc.so.1",
        },
        else => &.{},
    };
    for (candidates) |path| {
        var lib = std.DynLib.open(path) catch continue;
        const create_fn = lib.lookup(@TypeOf(@as(BrotliEncFns, undefined).createInstance), "BrotliEncoderCreateInstance") orelse continue;
        const set_fn = lib.lookup(@TypeOf(@as(BrotliEncFns, undefined).setParameter), "BrotliEncoderSetParameter") orelse continue;
        const comp_fn = lib.lookup(@TypeOf(@as(BrotliEncFns, undefined).compressStream), "BrotliEncoderCompressStream") orelse continue;
        const fin_fn = lib.lookup(@TypeOf(@as(BrotliEncFns, undefined).isFinished), "BrotliEncoderIsFinished") orelse continue;
        const dest_fn = lib.lookup(@TypeOf(@as(BrotliEncFns, undefined).destroyInstance), "BrotliEncoderDestroyInstance") orelse continue;
        g_brotli_enc_fns = .{
            .createInstance = create_fn,
            .setParameter = set_fn,
            .compressStream = comp_fn,
            .isFinished = fin_fn,
            .destroyInstance = dest_fn,
        };
        return g_brotli_enc_fns;
    }
    return null;
}

fn loadLibBrotliDec() ?BrotliDecFns {
    if (comptime builtin.os.tag == .windows) return null;
    if (g_brotli_dec_loaded) return g_brotli_dec_fns;
    g_brotli_dec_loaded = true;
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "/opt/homebrew/lib/libbrotlidec.dylib",
            "/usr/local/lib/libbrotlidec.dylib",
            "libbrotlidec.1.dylib",
            "libbrotlidec.dylib",
        },
        .linux => &.{
            "libbrotlidec.so.1",
            "libbrotlidec.so",
            "/lib/x86_64-linux-gnu/libbrotlidec.so.1",
            "/usr/lib/x86_64-linux-gnu/libbrotlidec.so.1",
            "/usr/lib/aarch64-linux-gnu/libbrotlidec.so.1",
        },
        else => &.{},
    };
    for (candidates) |path| {
        var lib = std.DynLib.open(path) catch continue;
        const create_fn = lib.lookup(@TypeOf(@as(BrotliDecFns, undefined).createInstance), "BrotliDecoderCreateInstance") orelse continue;
        const set_fn = lib.lookup(@TypeOf(@as(BrotliDecFns, undefined).setParameter), "BrotliDecoderSetParameter") orelse continue;
        const dec_fn = lib.lookup(@TypeOf(@as(BrotliDecFns, undefined).decompressStream), "BrotliDecoderDecompressStream") orelse continue;
        const dest_fn = lib.lookup(@TypeOf(@as(BrotliDecFns, undefined).destroyInstance), "BrotliDecoderDestroyInstance") orelse continue;
        g_brotli_dec_fns = .{
            .createInstance = create_fn,
            .setParameter = set_fn,
            .decompressStream = dec_fn,
            .destroyInstance = dest_fn,
        };
        return g_brotli_dec_fns;
    }
    return null;
}

fn brotliErrorString(ctx: *types.JSContextRef, code: [:0]const u8) ?*types.JSValue {
    const text = api.JSStringCreateWithUTF8CString(code.ptr) orelse return null;
    defer api.JSStringRelease(text);
    return api.JSValueMakeString(ctx, text);
}

fn extractParamPairs(c: *types.JSContextRef, val: ?*types.JSValue, allocator: std.mem.Allocator, exception: api.ExceptionRef) ?[]u8 {
    const v = val orelse return null;
    if (api.JSValueGetTypedArrayType(c, v, exception) != .kJSTypedArrayTypeInt32Array) return null;
    const obj = api.JSValueToObject(c, v, exception) orelse return null;
    const len = api.JSObjectGetTypedArrayByteLength(c, obj, exception);
    if (len < 8) return null;
    const byte_off = api.JSObjectGetTypedArrayByteOffset(c, obj, exception);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, obj, exception) orelse return null;
    return allocator.dupe(u8, @as([*]const u8, @ptrCast(ptr))[byte_off .. byte_off + len]) catch null;
}

fn brotliOneShot(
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
    if (count < 2 or args[0] == null or args[1] == null or api.JSValueGetTypedArrayType(c, args[1], exception) != .kJSTypedArrayTypeUint8Array)
        return failure(c, error.BadInput);
    const mode = api.JSValueToNumber(c, args[0], exception);
    if (mode != 0 and mode != 1) return failure(c, error.BadInput);
    var limit: usize = brotli_max_bytes;
    if (count >= 3 and args[2] != null and api.JSValueIsNumber(c, args[2])) {
        const lim_f = api.JSValueToNumber(c, args[2], exception);
        if (std.math.isFinite(lim_f) and lim_f >= 0) {
            limit = @min(brotli_max_bytes, @as(usize, @intFromFloat(@floor(lim_f))));
        }
    }
    const allocator = std.heap.smp_allocator;
    const obj = api.JSValueToObject(c, args[1], exception) orelse return null;
    const length = api.JSObjectGetTypedArrayByteLength(c, obj, exception);
    const byte_off = if (length != 0) api.JSObjectGetTypedArrayByteOffset(c, obj, exception) else 0;
    const raw = if (length != 0) api.JSObjectGetTypedArrayBytesPtr(c, obj, exception) orelse return null else null;
    const borrowed: []const u8 = if (raw) |p| @as([*]const u8, @ptrCast(p))[byte_off .. byte_off + length] else &.{};
    const input = allocator.dupe(u8, borrowed) catch return failure(c, error.OutOfMemory);
    defer allocator.free(input);
    const params_raw = if (count >= 4) extractParamPairs(c, args[3], allocator, exception) else null;
    defer if (params_raw) |pr| allocator.free(pr);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var tmp: [65536]u8 = undefined;

    if (mode == 0) {
        const fns = loadLibBrotliEnc() orelse return api.JSValueMakeUndefined(c);
        const state = fns.createInstance(null, null, null) orelse return failure(c, error.OutOfMemory);
        defer fns.destroyInstance(state);
        if (params_raw) |pr| {
            var off: usize = 0;
            while (off + 8 <= pr.len) : (off += 8) {
                const k = std.mem.readInt(i32, pr[off..][0..4], .little);
                const v = std.mem.readInt(i32, pr[off + 4 ..][0..4], .little);
                if (fns.setParameter(state, @intCast(k), @bitCast(v)) == 0) {
                    return brotliErrorString(c, "ERR_ZLIB_INITIALIZATION_FAILED");
                }
            }
        }
        var avail_in: usize = input.len;
        var next_in: ?[*]const u8 = if (input.len > 0) input.ptr else null;
        while (fns.isFinished(state) == 0) {
            var avail_out: usize = tmp.len;
            var next_out: ?[*]u8 = &tmp;
            const ok = fns.compressStream(state, 2, &avail_in, &next_in, &avail_out, &next_out, null);
            if (ok == 0) return failure(c, error.BadHeader);
            const produced = tmp.len - avail_out;
            if (produced > 0) {
                if (out.items.len + produced > limit) return failure(c, error.LimitExceeded);
                out.appendSlice(allocator, tmp[0..produced]) catch return failure(c, error.OutOfMemory);
            }
        }
    } else {
        const fns = loadLibBrotliDec() orelse return api.JSValueMakeUndefined(c);
        const state = fns.createInstance(null, null, null) orelse return failure(c, error.OutOfMemory);
        defer fns.destroyInstance(state);
        if (params_raw) |pr| {
            var off: usize = 0;
            while (off + 8 <= pr.len) : (off += 8) {
                const k = std.mem.readInt(i32, pr[off..][0..4], .little);
                const v = std.mem.readInt(i32, pr[off + 4 ..][0..4], .little);
                if (fns.setParameter(state, @intCast(k), @bitCast(v)) == 0) {
                    return brotliErrorString(c, "ERR_ZLIB_INITIALIZATION_FAILED");
                }
            }
        }
        var avail_in: usize = input.len;
        var next_in: ?[*]const u8 = if (input.len > 0) input.ptr else null;
        while (true) {
            var avail_out: usize = tmp.len;
            var next_out: ?[*]u8 = &tmp;
            const res = fns.decompressStream(state, &avail_in, &next_in, &avail_out, &next_out, null);
            const produced = tmp.len - avail_out;
            if (produced > 0) {
                if (out.items.len + produced > limit) return failure(c, error.LimitExceeded);
                out.appendSlice(allocator, tmp[0..produced]) catch return failure(c, error.OutOfMemory);
            }
            if (res == 1) break;
            if (res == 0) return failure(c, error.BadHeader);
            if (res == 2) return failure(c, error.TruncatedInput);
        }
    }

    const result = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, out.items.len, exception) orelse return null;
    if (out.items.len != 0) {
        const target = api.JSObjectGetTypedArrayBytesPtr(c, result, exception) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(target))[0..out.items.len], out.items);
    }
    return @ptrCast(result);
}

fn brotliDecOpen(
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
    const fns = loadLibBrotliDec() orelse return api.JSValueMakeNumber(c, 0);
    var slot: usize = 0;
    for (g_brotli_decs, 0..) |entry, idx| {
        if (entry == null) {
            slot = idx + 1;
            break;
        }
    }
    if (slot == 0) return api.JSValueMakeNumber(c, 0);
    const state = fns.createInstance(null, null, null) orelse return api.JSValueMakeNumber(c, 0);
    const allocator = std.heap.smp_allocator;
    const params_raw = if (count >= 1) extractParamPairs(c, args[0], allocator, exception) else null;
    defer if (params_raw) |pr| allocator.free(pr);
    if (params_raw) |pr| {
        var off: usize = 0;
        while (off + 8 <= pr.len) : (off += 8) {
            const k = std.mem.readInt(i32, pr[off..][0..4], .little);
            const v = std.mem.readInt(i32, pr[off + 4 ..][0..4], .little);
            if (fns.setParameter(state, @intCast(k), @bitCast(v)) == 0) {
                fns.destroyInstance(state);
                return api.JSValueMakeNumber(c, -1);
            }
        }
    }
    g_brotli_decs[slot - 1] = state;
    return api.JSValueMakeNumber(c, @floatFromInt(slot));
}

fn brotliDecStep(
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
    const fns = loadLibBrotliDec() orelse return api.JSValueMakeUndefined(c);
    if (count < 4 or args[0] == null or args[1] == null or api.JSValueGetTypedArrayType(c, args[1], exception) != .kJSTypedArrayTypeUint8Array)
        return api.JSValueMakeUndefined(c);
    const handle_f = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(handle_f) or handle_f < 1 or handle_f > g_brotli_decs.len) return api.JSValueMakeUndefined(c);
    const slot: usize = @intFromFloat(handle_f);
    const state = g_brotli_decs[slot - 1] orelse return api.JSValueMakeUndefined(c);
    const off_f = api.JSValueToNumber(c, args[2], exception);
    const chunk_f = api.JSValueToNumber(c, args[3], exception);
    const offset: usize = if (std.math.isFinite(off_f) and off_f > 0) @intFromFloat(@floor(off_f)) else 0;
    const chunk_size: usize = if (std.math.isFinite(chunk_f) and chunk_f >= 1) @min(1024 * 1024, @as(usize, @intFromFloat(@floor(chunk_f)))) else 16384;

    const allocator = std.heap.smp_allocator;
    const obj = api.JSValueToObject(c, args[1], exception) orelse return null;
    const total_len = api.JSObjectGetTypedArrayByteLength(c, obj, exception);
    const byte_off = if (total_len != 0) api.JSObjectGetTypedArrayByteOffset(c, obj, exception) else 0;
    const start = @min(offset, total_len);
    const slice_len = total_len - start;
    const raw = if (total_len != 0) api.JSObjectGetTypedArrayBytesPtr(c, obj, exception) orelse return null else null;
    const borrowed: []const u8 = if (raw != null and slice_len > 0) @as([*]const u8, @ptrCast(raw.?))[byte_off + start .. byte_off + start + slice_len] else &.{};
    const input = allocator.dupe(u8, borrowed) catch return api.JSValueMakeUndefined(c);
    defer allocator.free(input);

    const out_buf = allocator.alloc(u8, 5 + chunk_size) catch return api.JSValueMakeUndefined(c);
    defer allocator.free(out_buf);
    var avail_in: usize = input.len;
    var next_in: ?[*]const u8 = if (input.len > 0) input.ptr else null;
    var avail_out: usize = chunk_size;
    var next_out: ?[*]u8 = out_buf.ptr + 5;
    const res = fns.decompressStream(state, &avail_in, &next_in, &avail_out, &next_out, null);
    const consumed: u32 = @intCast(input.len - avail_in);
    const produced: usize = chunk_size - avail_out;
    out_buf[0] = if (res >= 0 and res <= 3) @intCast(res) else 0;
    std.mem.writeInt(u32, out_buf[1..5], consumed, .little);

    const result = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, 5 + produced, exception) orelse return null;
    const target = api.JSObjectGetTypedArrayBytesPtr(c, result, exception) orelse return null;
    @memcpy(@as([*]u8, @ptrCast(target))[0 .. 5 + produced], out_buf[0 .. 5 + produced]);
    return @ptrCast(result);
}

fn brotliDecClose(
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
    if (count < 1 or args[0] == null) return api.JSValueMakeUndefined(c);
    const handle_f = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(handle_f) or handle_f < 1 or handle_f > g_brotli_decs.len) return api.JSValueMakeUndefined(c);
    const slot: usize = @intFromFloat(handle_f);
    if (g_brotli_decs[slot - 1]) |state| {
        if (loadLibBrotliDec()) |fns| fns.destroyInstance(state);
        g_brotli_decs[slot - 1] = null;
    }
    return api.JSValueMakeUndefined(c);
}

const ZstdFns = struct {
    compress: *const fn ([*]u8, usize, [*]const u8, usize, c_int) callconv(.c) usize,
    compressBound: *const fn (usize) callconv(.c) usize,
    decompress: *const fn ([*]u8, usize, [*]const u8, usize) callconv(.c) usize,
    getFrameContentSize: *const fn ([*]const u8, usize) callconv(.c) u64,
    isError: *const fn (usize) callconv(.c) c_uint,
    getErrorCode: ?*const fn (usize) callconv(.c) c_uint,
};

var g_zstd_loaded: bool = false;
var g_zstd_fns: ?ZstdFns = null;

fn loadLibZstd() ?ZstdFns {
    // std.DynLib has no Windows support, and Windows ships no libzstd: use the built-in codec.
    if (comptime builtin.os.tag == .windows) return null;
    if (g_zstd_loaded) return g_zstd_fns;
    g_zstd_loaded = true;
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "/opt/homebrew/lib/libzstd.dylib",
            "/usr/local/lib/libzstd.dylib",
            "libzstd.1.dylib",
            "libzstd.dylib",
        },
        .linux => &.{
            "libzstd.so.1",
            "libzstd.so",
            "/lib/x86_64-linux-gnu/libzstd.so.1",
            "/usr/lib/x86_64-linux-gnu/libzstd.so.1",
            "/usr/lib/aarch64-linux-gnu/libzstd.so.1",
        },
        else => &.{},
    };
    for (candidates) |path| {
        var lib = std.DynLib.open(path) catch continue;
        const c_fn = lib.lookup(@TypeOf(@as(ZstdFns, undefined).compress), "ZSTD_compress") orelse continue;
        const cb_fn = lib.lookup(@TypeOf(@as(ZstdFns, undefined).compressBound), "ZSTD_compressBound") orelse continue;
        const d_fn = lib.lookup(@TypeOf(@as(ZstdFns, undefined).decompress), "ZSTD_decompress") orelse continue;
        const g_fn = lib.lookup(@TypeOf(@as(ZstdFns, undefined).getFrameContentSize), "ZSTD_getFrameContentSize") orelse continue;
        const e_fn = lib.lookup(@TypeOf(@as(ZstdFns, undefined).isError), "ZSTD_isError") orelse continue;
        const ec_fn = lib.lookup(*const fn (usize) callconv(.c) c_uint, "ZSTD_getErrorCode");
        g_zstd_fns = .{
            .compress = c_fn,
            .compressBound = cb_fn,
            .decompress = d_fn,
            .getFrameContentSize = g_fn,
            .isError = e_fn,
            .getErrorCode = ec_fn,
        };
        return g_zstd_fns;
    }
    return null;
}

pub fn zstdCompress(allocator: std.mem.Allocator, input: []const u8, level: c_int) ![]u8 {
    if (input.len > zstd_max_bytes) return error.LimitExceeded;
    if (loadLibZstd()) |fns| {
        const bound = fns.compressBound(input.len);
        const dst = try allocator.alloc(u8, @max(bound, 64));
        errdefer allocator.free(dst);
        const src_ptr: [*]const u8 = if (input.len > 0) input.ptr else @ptrCast(&[_]u8{0});
        const written = fns.compress(dst.ptr, dst.len, src_ptr, input.len, level);
        if (fns.isError(written) != 0) return error.BadHeader;
        return try allocator.realloc(dst, written);
    }
    // RFC 8878 fallback frame encoder (Raw/RLE blocks, readable by any zstd decoder).
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &.{ 0x28, 0xb5, 0x2f, 0xfd });
    if (input.len <= 255) {
        try out.append(allocator, 0x20); // Single_Segment, 1-byte FCS
        try out.append(allocator, @intCast(input.len));
    } else if (input.len <= 65535 + 256) {
        try out.append(allocator, 0x60); // Single_Segment, 2-byte FCS
        var len_buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &len_buf, @intCast(input.len - 256), .little);
        try out.appendSlice(allocator, &len_buf);
    } else {
        try out.append(allocator, 0xa0); // Single_Segment, 4-byte FCS
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(input.len), .little);
        try out.appendSlice(allocator, &len_buf);
    }
    if (input.len == 0) {
        try out.appendSlice(allocator, &.{ 0x01, 0x00, 0x00 }); // Last empty Raw block
        return try out.toOwnedSlice(allocator);
    }
    const max_block: usize = 128 * 1024;
    var offset: usize = 0;
    while (offset < input.len) {
        const chunk_len = @min(max_block, input.len - offset);
        const chunk = input[offset .. offset + chunk_len];
        const is_last: u32 = if (offset + chunk_len == input.len) 1 else 0;
        const is_rle = chunk_len >= 4 and std.mem.allEqual(u8, chunk, chunk[0]);
        const block_type: u32 = if (is_rle) 1 else 0;
        const hdr: u32 = (@as(u32, @intCast(chunk_len)) << 3) | (block_type << 1) | is_last;
        try out.appendSlice(allocator, &.{ @truncate(hdr), @truncate(hdr >> 8), @truncate(hdr >> 16) });
        if (is_rle) {
            try out.append(allocator, chunk[0]);
        } else {
            try out.appendSlice(allocator, chunk);
        }
        offset += chunk_len;
    }
    return try out.toOwnedSlice(allocator);
}

pub fn zstdDecompress(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    if (input.len == 0) return try allocator.alloc(u8, 0);
    if (input.len < 4) return error.ZstdBadMagic;
    const is_std_frame = std.mem.eql(u8, input[0..4], &.{ 0x28, 0xb5, 0x2f, 0xfd });
    const is_skippable_frame = (input[0] & 0xf0) == 0x50 and input[1] == 0x2a and input[2] == 0x4d and input[3] == 0x18;
    if (!is_std_frame and !is_skippable_frame) return error.ZstdBadMagic;
    if (loadLibZstd()) |fns| {
        const ZSTD_CONTENTSIZE_UNKNOWN: u64 = std.math.maxInt(u64);
        const ZSTD_CONTENTSIZE_ERROR: u64 = std.math.maxInt(u64) - 1;
        const ZSTD_ERROR_PREFIX_UNKNOWN: c_uint = 10;
        const ZSTD_ERROR_DST_SIZE_TOO_SMALL: c_uint = 70;
        const content_size = fns.getFrameContentSize(input.ptr, input.len);
        if (content_size == ZSTD_CONTENTSIZE_ERROR) return error.ZstdCorrupt;
        if (content_size != ZSTD_CONTENTSIZE_UNKNOWN) {
            if (content_size > zstd_max_bytes) return error.LimitExceeded;
            const out_len: usize = @intCast(content_size);
            if (out_len == 0) {
                var dummy: [1]u8 = undefined;
                const written = fns.decompress(&dummy, 0, input.ptr, input.len);
                if (fns.isError(written) != 0) {
                    const ec = if (fns.getErrorCode) |gec| gec(written) else 0;
                    return if (ec == ZSTD_ERROR_PREFIX_UNKNOWN) error.ZstdBadMagic else error.ZstdCorrupt;
                }
                return try allocator.alloc(u8, 0);
            }
            const dst = try allocator.alloc(u8, out_len);
            errdefer allocator.free(dst);
            const written = fns.decompress(dst.ptr, out_len, input.ptr, input.len);
            if (fns.isError(written) != 0) {
                const ec = if (fns.getErrorCode) |gec| gec(written) else 0;
                return if (ec == ZSTD_ERROR_PREFIX_UNKNOWN) error.ZstdBadMagic else error.ZstdCorrupt;
            }
            if (written == 0) {
                allocator.free(dst);
                return try allocator.alloc(u8, 0);
            }
            return try allocator.realloc(dst, written);
        } else {
            var cap: usize = @min(@max(input.len * 8, 65536), zstd_max_bytes);
            while (true) {
                const dst = try allocator.alloc(u8, cap);
                const written = fns.decompress(dst.ptr, cap, input.ptr, input.len);
                if (fns.isError(written) == 0) {
                    if (written == 0) {
                        allocator.free(dst);
                        return try allocator.alloc(u8, 0);
                    }
                    return try allocator.realloc(dst, written);
                }
                allocator.free(dst);
                const ec: c_uint = if (fns.getErrorCode) |gec| gec(written) else ZSTD_ERROR_DST_SIZE_TOO_SMALL;
                if (ec != ZSTD_ERROR_DST_SIZE_TOO_SMALL) {
                    return if (ec == ZSTD_ERROR_PREFIX_UNKNOWN) error.ZstdBadMagic else error.ZstdCorrupt;
                }
                if (cap == zstd_max_bytes) return error.LimitExceeded;
                cap = @min(cap * 4, zstd_max_bytes);
            }
        }
    }
    var source: std.Io.Reader = .fixed(input);
    const window = try allocator.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
    defer allocator.free(window);
    var decoder: std.compress.zstd.Decompress = .init(&source, window, .{ .verify_checksum = true });
    return decoder.reader.allocRemaining(allocator, .limited(zstd_max_bytes)) catch |err| {
        if (err == error.StreamTooLong) return error.LimitExceeded;
        return error.ZstdCorrupt;
    };
}

pub fn compress(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return compressFramedBounded(allocator, input, .gzip, max_bytes);
}

pub fn compressBounded(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    return compressFramedBounded(allocator, input, .gzip, limit);
}

pub fn deflateRaw(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return compressFramedBounded(allocator, input, .raw, max_bytes);
}

fn compressFramedBounded(allocator: std.mem.Allocator, input: []const u8, container: std.compress.flate.Container, limit: usize) ![]u8 {
    if (input.len > limit) return error.LimitExceeded;
    const storage = try allocator.alloc(u8, input.len + input.len / 8 + 1024);
    errdefer allocator.free(storage);
    var output: std.Io.Writer = .fixed(storage);
    const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(history);
    const compressor = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(compressor);
    compressor.* = try .init(&output, history, container, .default);
    try compressor.writer.writeAll(input);
    try compressor.finish();
    return try allocator.realloc(storage, output.end);
}

// stdlib's decoder exposes footer metadata rather than verifying it. Check
// RFC 1952 header flags/header CRC and each member's data CRC/ISIZE ourselves.
fn header(input: []const u8) !void {
    if (input.len >= 2 and !std.mem.eql(u8, input[0..2], &.{ 0x1f, 0x8b })) return error.BadHeader;
    if (input.len >= 4 and (input[2] != 8 or input[3] & 0xe0 != 0)) return error.BadHeader;
    if (input.len < 10) return error.TruncatedInput;
    var end: usize = 10;
    if (input[3] & 4 != 0) {
        if (input.len - end < 2) return error.TruncatedInput;
        const length = std.mem.readInt(u16, input[end..][0..2], .little);
        end += 2;
        if (input.len - end < length) return error.TruncatedInput;
        end += length;
    }
    for ([_]u8{ 8, 16 }) |flag| {
        if (input[3] & flag == 0) continue;
        const length = std.mem.indexOfScalar(u8, input[end..], 0) orelse return error.TruncatedInput;
        end += length + 1;
    }
    if (input[3] & 2 != 0) {
        if (input.len - end < 2) return error.TruncatedInput;
        if (@as(u16, @truncate(std.hash.Crc32.hash(input[0..end]))) != std.mem.readInt(u16, input[end..][0..2], .little))
            return error.BadHeaderChecksum;
    }
}

pub fn decompress(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return decompressBounded(allocator, input, max_bytes);
}

pub fn decompressBounded(allocator: std.mem.Allocator, input: []const u8, limit: usize) ![]u8 {
    if (input.len > limit + limit / 8 + 1024) return error.LimitExceeded;
    if (input.len == 0) return error.TruncatedInput;
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);
    var offset: usize = 0;
    while (offset < input.len) {
        // Node accepts zero padding after the final member, but not a member
        // hidden after that padding or arbitrary trailing bytes.
        if (offset != 0 and input[offset] == 0) {
            if (!std.mem.allEqual(u8, input[offset..], 0)) return error.BadHeader;
            break;
        }
        try header(input[offset..]);
        var source: std.Io.Reader = .fixed(input[offset..]);
        const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(history);
        var decoder: std.compress.flate.Decompress = .init(&source, .gzip, history);
        const bytes = decoder.reader.allocRemaining(allocator, .limited(limit - result.items.len)) catch |err| {
            if (err == error.StreamTooLong) return error.LimitExceeded;
            if (decoder.err) |reason| {
                if (reason == error.EndOfStream) return error.TruncatedInput;
                return reason;
            }
            return err;
        };
        defer allocator.free(bytes);
        const metadata = decoder.container_metadata.gzip;
        if (metadata.crc != std.hash.Crc32.hash(bytes)) return error.BadDataChecksum;
        if (metadata.count != @as(u32, @truncate(bytes.len))) return error.BadDataSize;
        if (source.seek == 0) return error.BadHeader;
        offset += source.seek;
        try result.appendSlice(allocator, bytes);
    }
    return try result.toOwnedSlice(allocator);
}

// RFC 1950 is a separate framing format from gzip. The stdlib exposes the
// footer but leaves FCHECK, preset dictionaries and Adler-32 to the caller.
pub fn inflate(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return inflateBounded(allocator, input, max_bytes);
}

fn inflateBounded(allocator: std.mem.Allocator, input: []const u8, output_limit: usize) ![]u8 {
    if (input.len > max_bytes + max_bytes / 8 + 1024) return error.LimitExceeded;
    if (input.len < 2) return error.TruncatedInput;
    const cmf = input[0];
    const flags = input[1];
    if (cmf & 0x0f != 8 or cmf >> 4 > 7 or std.mem.readInt(u16, input[0..2], .big) % 31 != 0)
        return error.BadHeader;
    if (flags & 0x20 != 0) {
        if (input.len < 6) return error.TruncatedInput;
        return error.NeedDictionary;
    }
    var source: std.Io.Reader = .fixed(input);
    const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(history);
    var decoder: std.compress.flate.Decompress = .init(&source, .zlib, history);
    const bytes = decoder.reader.allocRemaining(allocator, .limited(@min(max_bytes, output_limit))) catch |err| {
        if (err == error.StreamTooLong) return error.LimitExceeded;
        if (decoder.err) |reason| {
            if (reason == error.EndOfStream) return error.TruncatedInput;
            return reason;
        }
        return err;
    };
    errdefer allocator.free(bytes);
    if (decoder.container_metadata.zlib.adler != std.hash.Adler32.hash(bytes)) return error.BadDataChecksum;
    // Like Node inflateSync, stop at the first zlib stream. Trailing bytes are
    // not concatenated gzip members and do not become part of the result.
    return bytes;
}

pub fn inflateRaw(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    return inflateRawBounded(allocator, input, max_bytes);
}

fn inflateRawBounded(allocator: std.mem.Allocator, input: []const u8, output_limit: usize) ![]u8 {
    if (input.len > max_bytes + max_bytes / 8 + 1024) return error.LimitExceeded;
    var source: std.Io.Reader = .fixed(input);
    const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(history);
    var decoder: std.compress.flate.Decompress = .init(&source, .raw, history);
    const bytes = decoder.reader.allocRemaining(allocator, .limited(@min(max_bytes, output_limit))) catch |err| {
        if (err == error.StreamTooLong) return error.LimitExceeded;
        if (decoder.err) |reason| {
            if (reason == error.EndOfStream) return error.TruncatedInput;
            return reason;
        }
        return err;
    };
    return bytes;
}

pub fn deflate(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const raw = try deflateRaw(allocator, input);
    defer allocator.free(raw);
    const out = try allocator.alloc(u8, 2 + raw.len + 4);
    out[0] = 0x78;
    out[1] = 0x9c;
    @memcpy(out[2 .. 2 + raw.len], raw);
    std.mem.writeInt(u32, out[2 + raw.len ..][0..4], std.hash.Adler32.hash(input), .big);
    return out;
}

fn failure(ctx: *types.JSContextRef, err: anyerror) ?*types.JSValue {
    const code: [:0]const u8 = switch (err) {
        error.LimitExceeded => "ERR_BUFFER_TOO_LARGE",
        error.TruncatedInput => "Z_BUF_ERROR",
        error.NeedDictionary => "Z_NEED_DICT",
        error.OutOfMemory => "ERR_HOME_COMPRESSION",
        error.ZstdBadMagic => "ZSTD_error_prefix_unknown",
        error.ZstdCorrupt => "ZSTD_error_corruption_detected",
        else => "Z_DATA_ERROR",
    };
    const text = api.JSStringCreateWithUTF8CString(code.ptr) orelse return null;
    defer api.JSStringRelease(text);
    return api.JSValueMakeString(ctx, text);
}

fn operation(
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
    if ((count != 2 and count != 3) or args[0] == null or args[1] == null or api.JSValueGetTypedArrayType(c, args[1], exception) != .kJSTypedArrayTypeUint8Array)
        return failure(c, error.BadInput);
    const mode = api.JSValueToNumber(c, args[0], exception);
    if (mode != 0 and mode != 1 and mode != 2 and mode != 3 and mode != 4 and mode != 5 and mode != 6 and mode != 7) return failure(c, error.BadInput);
    var output_limit: usize = max_bytes;
    var zstd_level: c_int = 3;
    if (count == 3) {
        if (mode == 6) {
            if (args[2] != null and api.JSValueIsNumber(c, args[2])) {
                const lvl = api.JSValueToNumber(c, args[2], exception);
                if (std.math.isFinite(lvl)) {
                    zstd_level = @intFromFloat(@max(-131072.0, @min(lvl, 22.0)));
                }
            }
        } else {
            if ((mode != 2 and mode != 4) or args[2] == null or !api.JSValueIsNumber(c, args[2])) return failure(c, error.BadInput);
            const limit = api.JSValueToNumber(c, args[2], exception);
            if (!std.math.isFinite(limit) or limit < 1 or @floor(limit) != limit)
                return failure(c, error.BadInput);
            output_limit = if (limit >= @as(f64, @floatFromInt(max_bytes))) max_bytes else @intFromFloat(limit);
        }
    }
    const object = api.JSValueToObject(c, args[1], exception) orelse return null;
    const length = api.JSObjectGetTypedArrayByteLength(c, object, exception);
    const input_max: usize = if (mode == 6 or mode == 7) zstd_max_bytes else max_bytes + max_bytes / 8 + 1024;
    if (length > input_max) return failure(c, error.LimitExceeded);
    const allocator = std.heap.smp_allocator;
    const byte_off = if (length != 0) api.JSObjectGetTypedArrayByteOffset(c, object, exception) else 0;
    const raw = if (length != 0) api.JSObjectGetTypedArrayBytesPtr(c, object, exception) orelse return null else null;
    const borrowed: []const u8 = if (raw) |p| @as([*]const u8, @ptrCast(p))[byte_off .. byte_off + length] else &.{};
    // The managed view can relocate when the result is allocated. Copy it
    // before any further JS allocation and never retain a borrowed pointer.
    const input = allocator.dupe(u8, borrowed) catch return failure(c, error.OutOfMemory);
    defer allocator.free(input);
    const output = (if (mode == 0)
        compress(allocator, input)
    else if (mode == 1)
        decompress(allocator, input)
    else if (mode == 2)
        inflateBounded(allocator, input, output_limit)
    else if (mode == 3)
        deflateRaw(allocator, input)
    else if (mode == 4)
        inflateRawBounded(allocator, input, output_limit)
    else if (mode == 5)
        deflate(allocator, input)
    else if (mode == 6)
        zstdCompress(allocator, input, zstd_level)
    else
        zstdDecompress(allocator, input)) catch |err| return failure(c, err);
    defer allocator.free(output);
    const result = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, output.len, exception) orelse return null;
    if (output.len != 0) {
        const target = api.JSObjectGetTypedArrayBytesPtr(c, result, exception) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(target))[0..output.len], output);
    }
    return @ptrCast(result);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_gzip", operation);
    callback.registerCallback(ctx, global, "__home_tool_brotli", brotliOneShot);
    callback.registerCallback(ctx, global, "__home_tool_brotli_dec_open", brotliDecOpen);
    callback.registerCallback(ctx, global, "__home_tool_brotli_dec_step", brotliDecStep);
    callback.registerCallback(ctx, global, "__home_tool_brotli_dec_close", brotliDecClose);
}

test "gzip members validate actual bytes, checksum, size and truncation" {
    const allocator = std.testing.allocator;
    const encoded = try compress(allocator, "actual bytes\x00\xffactual bytes");
    defer allocator.free(encoded);
    const decoded = try decompress(allocator, encoded);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("actual bytes\x00\xffactual bytes", decoded);
    encoded[encoded.len - 8] ^= 1;
    try std.testing.expectError(error.BadDataChecksum, decompress(allocator, encoded));
    encoded[encoded.len - 8] ^= 1;
    encoded[encoded.len - 4] ^= 1;
    try std.testing.expectError(error.BadDataSize, decompress(allocator, encoded));
    encoded[encoded.len - 4] ^= 1;
    for (0..encoded.len) |length|
        try std.testing.expectError(error.TruncatedInput, decompress(allocator, encoded[0..length]));
}

test "gzip concatenated members and bounded decompression" {
    const allocator = std.testing.allocator;
    const a = try compress(allocator, "first");
    defer allocator.free(a);
    const b = try compress(allocator, "second");
    defer allocator.free(b);
    const input = try std.mem.concat(allocator, u8, &.{ a, b, &.{ 0, 0 } });
    defer allocator.free(input);
    const decoded = try decompress(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("firstsecond", decoded);
    const big = try allocator.alloc(u8, max_bytes);
    defer allocator.free(big);
    @memset(big, 'a');
    const encoded_big = try compress(allocator, big);
    defer allocator.free(encoded_big);
    const bomb = try std.mem.concat(allocator, u8, &.{ encoded_big, encoded_big });
    defer allocator.free(bomb);
    try std.testing.expectError(error.LimitExceeded, decompress(allocator, bomb));
}

test "gzip optional header fields verify their header CRC and reject reserved flags" {
    const allocator = std.testing.allocator;
    const encoded = try compress(allocator, "header fields");
    defer allocator.free(encoded);
    const prefix = try std.mem.concat(allocator, u8, &.{ encoded[0..10], &.{ 2, 0, 7, 9 }, "file\x00comment\x00" });
    defer allocator.free(prefix);
    prefix[3] = 0x1e;
    const checksum: u16 = @truncate(std.hash.Crc32.hash(prefix));
    const input = try std.mem.concat(allocator, u8, &.{ prefix, &.{ @truncate(checksum), @truncate(checksum >> 8) }, encoded[10..] });
    defer allocator.free(input);
    const decoded = try decompress(allocator, input);
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("header fields", decoded);
    input[prefix.len] ^= 1;
    try std.testing.expectError(error.BadHeaderChecksum, decompress(allocator, input));
    input[3] |= 0x20;
    try std.testing.expectError(error.BadHeader, decompress(allocator, input));
    try std.testing.expectError(error.BadHeader, decompress(allocator, &.{ 0, 0 }));
}

test "zlib independently encoded data verifies real bytes and Adler32" {
    const input = &.{ 0x78, 0x9c, 0x2b, 0x4a, 0x4d, 0xcc, 0x51, 0xa8, 0xca, 0xc9, 0x4c, 0x52, 0x48, 0xaa, 0x2c, 0x49, 0x2d, 0x66, 0x38, 0xbc, 0xf2, 0xc3, 0xfc, 0x19, 0x0d, 0x00, 0x64, 0xa4, 0x09, 0xd0 };
    const expected = &.{ 0x72, 0x65, 0x61, 0x6c, 0x20, 0x7a, 0x6c, 0x69, 0x62, 0x20, 0x62, 0x79, 0x74, 0x65, 0x73, 0x00, 0xc3, 0xa9, 0xf0, 0x9f, 0x98, 0x80 };
    const output = try inflate(std.testing.allocator, input);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualSlices(u8, expected, output);
}

test "zlib framing rejects corruption truncation and unavailable dictionaries" {
    const input = [_]u8{ 0x78, 0x9c, 0x2b, 0x4a, 0x4d, 0xcc, 0x51, 0xa8, 0xca, 0xc9, 0x4c, 0x52, 0x48, 0xaa, 0x2c, 0x49, 0x2d, 0x66, 0x38, 0xbc, 0xf2, 0xc3, 0xfc, 0x19, 0x0d, 0x00, 0x64, 0xa4, 0x09, 0xd0 };
    var corrupted = input;
    corrupted[corrupted.len - 1] ^= 1;
    try std.testing.expectError(error.BadDataChecksum, inflate(std.testing.allocator, &corrupted));
    corrupted = input;
    corrupted[1] ^= 1;
    try std.testing.expectError(error.BadHeader, inflate(std.testing.allocator, &corrupted));
    for (0..input.len) |length| try std.testing.expectError(error.TruncatedInput, inflate(std.testing.allocator, input[0..length]));
    try std.testing.expectError(error.NeedDictionary, inflate(std.testing.allocator, &.{ 0x78, 0xbb, 0x37, 0x31, 0x06, 0x7e, 0x4b, 0x41, 0xe3, 0x2b, 0xa0, 0x0b, 0x00, 0x00, 0xde, 0xd0, 0x0d, 0x1b }));
}

test "zlib output remains bounded under compressed expansion" {
    try std.testing.expectError(error.LimitExceeded, inflate(std.testing.allocator, &.{ 0x78, 0x9c, 0xed, 0xc1, 0x31, 0x01, 0x00, 0x00, 0x00, 0xc2, 0xa0, 0x6c, 0xeb, 0x5f, 0xca, 0x18, 0x3e, 0x40, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x9c, 0x0d, 0x01, 0xaf, 0x7a, 0x22 }));
}

test "zlib returns only the first stream without consuming trailing data" {
    const output = try inflate(std.testing.allocator, &.{ 0x78, 0x9c, 0x4b, 0xcb, 0x2c, 0x2a, 0x2e, 0x01, 0x00, 0x06, 0x57, 0x02, 0x29, 0x78, 0x9c, 0x2b, 0x4e, 0x4d, 0xce, 0xcf, 0x4b, 0x01, 0x00, 0x08, 0xca, 0x02, 0x7d });
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("first", output);
}

test "zlib explicit output limit bounds native decoding before returning bytes" {
    const allocator = std.testing.allocator;
    const input = "\x78\x9c\x4b\x4c\x2e\x29\x4d\xcc\x51\x48\xaa\x2c\x49\x2d\x06\x00\x1e\xa1\x04\xc2";
    for (1..12) |limit| try std.testing.expectError(error.LimitExceeded, inflateBounded(allocator, input, limit));
    for ([_]usize{ 12, 13, max_bytes, max_bytes + 1 }) |limit| {
        const output = try inflateBounded(allocator, input, limit);
        defer allocator.free(output);
        try std.testing.expectEqualStrings("actual bytes", output);
    }
}

test "raw deflate has real payloads without gzip framing" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "", "actual raw bytes\x00\xff", "repeat repeat repeat repeat repeat repeat" }) |input| {
        const encoded = try deflateRaw(allocator, input);
        defer allocator.free(encoded);
        var source: std.Io.Reader = .fixed(encoded);
        const history = try allocator.alloc(u8, std.compress.flate.max_window_len);
        defer allocator.free(history);
        var decoder: std.compress.flate.Decompress = .init(&source, .raw, history);
        const decoded = try decoder.reader.allocRemaining(allocator, .limited(max_bytes));
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(u8, input, decoded);
    }
}

test "raw deflate retains input bounds and allocation failure cleanup" {
    const Probe = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const encoded = try deflateRaw(allocator, "real allocator lifecycle");
            defer allocator.free(encoded);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Probe.run, .{});
    const oversized = try std.testing.allocator.alloc(u8, max_bytes + 1);
    defer std.testing.allocator.free(oversized);
    try std.testing.expectError(error.LimitExceeded, deflateRaw(std.testing.allocator, oversized));
}
