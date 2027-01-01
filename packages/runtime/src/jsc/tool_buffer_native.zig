//! High-throughput native Zig Buffer codecs (UTF-8, Hex, Base64/Base64URL,
//! ASCII, Latin1, UTF-16LE) — eliminates pure-JS byte-pushing and quadratic
//! string concatenation in tool_buffer.js.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const ENC_UTF8: i32 = 0;
const ENC_HEX: i32 = 1;
const ENC_BASE64: i32 = 2;
const ENC_BASE64URL: i32 = 3;
const ENC_ASCII: i32 = 4;
const ENC_LATIN1: i32 = 5;
const ENC_UTF16LE: i32 = 6;

const HEX_DIGITS = "0123456789abcdef";
const B64_STD = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const B64_URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

const HEX_LUT: [128]i8 = blk: {
    var t: [128]i8 = @splat(-1);
    for ('0'..'9' + 1) |ch| t[ch] = @intCast(ch - '0');
    for ('a'..'f' + 1) |ch| t[ch] = @intCast(ch - 'a' + 10);
    for ('A'..'F' + 1) |ch| t[ch] = @intCast(ch - 'A' + 10);
    break :blk t;
};

const B64_LUT: [128]i8 = blk: {
    var t: [128]i8 = @splat(-1);
    for ('A'..'Z' + 1) |ch| t[ch] = @intCast(ch - 'A');
    for ('a'..'z' + 1) |ch| t[ch] = @intCast(ch - 'a' + 26);
    for ('0'..'9' + 1) |ch| t[ch] = @intCast(ch - '0' + 52);
    t['+'] = 62;
    t['-'] = 62;
    t['/'] = 63;
    t['_'] = 63;
    break :blk t;
};

fn makeUint8Array(ctx: *types.JSContextRef, bytes: []const u8, exception: api.ExceptionRef) ?*types.JSValue {
    const arr = api.JSObjectMakeTypedArray(ctx, .kJSTypedArrayTypeUint8Array, bytes.len, exception) orelse return null;
    if (bytes.len > 0) {
        const ptr = api.JSObjectGetTypedArrayBytesPtr(ctx, arr, exception) orelse return null;
        @memcpy(@as([*]u8, @ptrCast(ptr))[0..bytes.len], bytes);
    }
    return @ptrCast(arr);
}

fn bufFromStr(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 2 or !api.JSValueIsString(c, args[0]) or !api.JSValueIsNumber(c, args[1])) {
        return api.JSValueMakeNull(c);
    }
    const enc_f = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(enc_f) or enc_f < 0 or enc_f > 6) return api.JSValueMakeNull(c);
    const enc: i32 = @intFromFloat(enc_f);
    const js_str = api.JSValueToStringCopy(c, args[0], exception) orelse return null;
    defer api.JSStringRelease(js_str);

    const len = api.JSStringGetLength(js_str);
    if (len == 0) return makeUint8Array(c, &.{}, exception);
    const chars = api.JSStringGetCharactersPtr(js_str)[0..len];
    const allocator = std.heap.smp_allocator;

    switch (enc) {
        ENC_ASCII, ENC_LATIN1 => {
            const arr = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, len, exception) orelse return null;
            const ptr = api.JSObjectGetTypedArrayBytesPtr(c, arr, exception) orelse return null;
            const dst: [*]u8 = @ptrCast(ptr);
            for (chars, 0..) |ch, i| dst[i] = @truncate(ch);
            return @ptrCast(arr);
        },
        ENC_UTF16LE => {
            const byte_len = len * 2;
            const arr = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, byte_len, exception) orelse return null;
            const ptr = api.JSObjectGetTypedArrayBytesPtr(c, arr, exception) orelse return null;
            const dst: [*]u8 = @ptrCast(ptr);
            for (chars, 0..) |ch, i| {
                dst[i * 2] = @truncate(ch);
                dst[i * 2 + 1] = @truncate(ch >> 8);
            }
            return @ptrCast(arr);
        },
        ENC_HEX => {
            const max_out = len / 2;
            const buf = allocator.alloc(u8, max_out) catch return api.JSValueMakeNull(c);
            defer allocator.free(buf);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i + 1 < len) : (i += 2) {
                const raw0 = chars[i];
                const raw1 = chars[i + 1];
                if (raw0 >= 128 or raw1 >= 128) break;
                const h = HEX_LUT[@as(u8, @truncate(raw0))];
                const l = HEX_LUT[@as(u8, @truncate(raw1))];
                if (h < 0 or l < 0) break;
                buf[out_i] = (@as(u8, @intCast(h)) << 4) | @as(u8, @intCast(l));
                out_i += 1;
            }
            return makeUint8Array(c, buf[0..out_i], exception);
        },
        ENC_BASE64, ENC_BASE64URL => {
            const max_out = (len * 3) / 4 + 3;
            const buf = allocator.alloc(u8, max_out) catch return api.JSValueMakeNull(c);
            defer allocator.free(buf);
            var out_i: usize = 0;
            var pending: u32 = 0;
            var bits: u5 = 0;
            for (chars) |raw_ch| {
                if (raw_ch == '=') break;
                if (raw_ch >= 128) continue;
                const v = B64_LUT[@as(u8, @truncate(raw_ch))];
                if (v < 0) continue;
                pending = (pending << 6) | @as(u32, @intCast(v));
                bits += 6;
                if (bits >= 8) {
                    bits -= 8;
                    buf[out_i] = @truncate(pending >> bits);
                    out_i += 1;
                }
            }
            return makeUint8Array(c, buf[0..out_i], exception);
        },
        ENC_UTF8 => {
            // Fast scan: check if pure ASCII (most common case!)
            var all_ascii = true;
            for (chars) |ch| {
                if (ch > 0x7f) {
                    all_ascii = false;
                    break;
                }
            }
            if (all_ascii) {
                const arr = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, len, exception) orelse return null;
                const ptr = api.JSObjectGetTypedArrayBytesPtr(c, arr, exception) orelse return null;
                const dst: [*]u8 = @ptrCast(ptr);
                for (chars, 0..) |ch, i| dst[i] = @truncate(ch);
                return @ptrCast(arr);
            }
            const buf = allocator.alloc(u8, len * 3) catch return api.JSValueMakeNull(c);
            defer allocator.free(buf);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i < len) : (i += 1) {
                var cp: u21 = chars[i];
                if (cp >= 0xd800 and cp <= 0xdbff) {
                    if (i + 1 < len and chars[i + 1] >= 0xdc00 and chars[i + 1] <= 0xdfff) {
                        cp = 0x10000 + ((@as(u21, cp) - 0xd800) << 10) + (@as(u21, chars[i + 1]) - 0xdc00);
                        i += 1;
                    } else {
                        cp = 0xfffd;
                    }
                } else if (cp >= 0xdc00 and cp <= 0xdfff) {
                    cp = 0xfffd;
                }
                if (cp <= 0x7f) {
                    buf[out_i] = @truncate(cp);
                    out_i += 1;
                } else if (cp <= 0x7ff) {
                    buf[out_i] = @intCast(0xc0 | (cp >> 6));
                    buf[out_i + 1] = @intCast(0x80 | (cp & 0x3f));
                    out_i += 2;
                } else if (cp <= 0xffff) {
                    buf[out_i] = @intCast(0xe0 | (cp >> 12));
                    buf[out_i + 1] = @intCast(0x80 | ((cp >> 6) & 0x3f));
                    buf[out_i + 2] = @intCast(0x80 | (cp & 0x3f));
                    out_i += 3;
                } else {
                    buf[out_i] = @intCast(0xf0 | (cp >> 18));
                    buf[out_i + 1] = @intCast(0x80 | ((cp >> 12) & 0x3f));
                    buf[out_i + 2] = @intCast(0x80 | ((cp >> 6) & 0x3f));
                    buf[out_i + 3] = @intCast(0x80 | (cp & 0x3f));
                    out_i += 4;
                }
            }
            return makeUint8Array(c, buf[0..out_i], exception);
        },
        else => return api.JSValueMakeNull(c),
    }
}

fn makeJsStringChars(ctx: *types.JSContextRef, chars: []const u16) ?*types.JSValue {
    const s = api.JSStringCreateWithCharacters(chars.ptr, chars.len) orelse return api.JSValueMakeNull(ctx);
    defer api.JSStringRelease(s);
    return api.JSValueMakeString(ctx, s);
}

/// Well-formed UTF-8 as a JavaScript string. The engine keeps text as UTF-8, so
/// it is handed over as it is. Null when the text has to be decoded instead: it
/// is malformed, or holds a NUL, which would end it early.
pub fn stringFromUtf8(ctx: *types.JSContextRef, text: [:0]const u8) ?*types.JSValue {
    if (std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return null;
    const string = api.JSStringCreateWithUTF8CString(text.ptr) orelse return null;
    defer api.JSStringRelease(string);
    return api.JSValueMakeString(ctx, string);
}

fn bufToStr(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4 or args[0] == null) return api.JSValueMakeNull(c);
    if (api.JSValueGetTypedArrayType(c, args[0], exception) != .kJSTypedArrayTypeUint8Array) {
        return api.JSValueMakeNull(c);
    }
    const obj = api.JSValueToObject(c, args[0], exception) orelse return null;
    const total_len = api.JSObjectGetTypedArrayByteLength(c, obj, exception);
    const start_f = api.JSValueToNumber(c, args[1], exception);
    const end_f = api.JSValueToNumber(c, args[2], exception);
    const enc_f = api.JSValueToNumber(c, args[3], exception);
    if (!std.math.isFinite(enc_f) or enc_f < 0 or enc_f > 6) return api.JSValueMakeNull(c);
    const enc: i32 = @intFromFloat(enc_f);

    const total_len_f: f64 = @floatFromInt(total_len);
    const start: usize = if (std.math.isFinite(start_f) and start_f > 0)
        (if (start_f >= total_len_f) total_len else @as(usize, @intFromFloat(start_f)))
    else
        0;
    const end: usize = if (std.math.isFinite(end_f) and end_f > 0)
        (if (end_f >= total_len_f) total_len else @as(usize, @intFromFloat(end_f)))
    else
        0;
    if (end <= start) {
        const empty = api.JSStringCreateWithUTF8CString("") orelse return api.JSValueMakeNull(c);
        defer api.JSStringRelease(empty);
        return api.JSValueMakeString(c, empty);
    }

    const offset = api.JSObjectGetTypedArrayByteOffset(c, obj, exception);
    const raw = api.JSObjectGetTypedArrayBytesPtr(c, obj, exception) orelse return api.JSValueMakeNull(c);
    const src = @as([*]const u8, @ptrCast(raw))[offset + start .. offset + end];
    const allocator = std.heap.smp_allocator;

    switch (enc) {
        ENC_HEX => {
            const out = allocator.alloc(u16, src.len * 2) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            for (src, 0..) |b, i| {
                out[i * 2] = HEX_DIGITS[b >> 4];
                out[i * 2 + 1] = HEX_DIGITS[b & 0x0f];
            }
            return makeJsStringChars(c, out);
        },
        ENC_BASE64, ENC_BASE64URL => {
            const is_url = (enc == ENC_BASE64URL);
            const alpha = if (is_url) B64_URL else B64_STD;
            const out_cap = ((src.len + 2) / 3) * 4;
            const out = allocator.alloc(u16, out_cap) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i + 3 <= src.len) : (i += 3) {
                const a = src[i];
                const b = src[i + 1];
                const d = src[i + 2];
                out[out_i] = alpha[a >> 2];
                out[out_i + 1] = alpha[((a & 3) << 4) | (b >> 4)];
                out[out_i + 2] = alpha[((b & 15) << 2) | (d >> 6)];
                out[out_i + 3] = alpha[d & 63];
                out_i += 4;
            }
            const rem = src.len - i;
            if (rem == 1) {
                const a = src[i];
                out[out_i] = alpha[a >> 2];
                out[out_i + 1] = alpha[(a & 3) << 4];
                out_i += 2;
                if (!is_url) {
                    out[out_i] = '=';
                    out[out_i + 1] = '=';
                    out_i += 2;
                }
            } else if (rem == 2) {
                const a = src[i];
                const b = src[i + 1];
                out[out_i] = alpha[a >> 2];
                out[out_i + 1] = alpha[((a & 3) << 4) | (b >> 4)];
                out[out_i + 2] = alpha[(b & 15) << 2];
                out_i += 3;
                if (!is_url) {
                    out[out_i] = '=';
                    out_i += 1;
                }
            }
            return makeJsStringChars(c, out[0..out_i]);
        },
        ENC_ASCII => {
            const out = allocator.alloc(u16, src.len) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            for (src, 0..) |b, i| out[i] = b & 0x7f;
            return makeJsStringChars(c, out);
        },
        ENC_LATIN1 => {
            const out = allocator.alloc(u16, src.len) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            for (src, 0..) |b, i| out[i] = b;
            return makeJsStringChars(c, out);
        },
        ENC_UTF16LE => {
            const units = src.len / 2;
            const out = allocator.alloc(u16, units) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            for (0..units) |i| {
                out[i] = @as(u16, src[i * 2]) | (@as(u16, src[i * 2 + 1]) << 8);
            }
            return makeJsStringChars(c, out);
        },
        ENC_UTF8 => {
            if (allocator.dupeSentinel(u8, src, 0)) |text| {
                defer allocator.free(text);
                if (stringFromUtf8(c, text)) |string| return string;
            } else |_| {}
            const out = allocator.alloc(u16, src.len) catch return api.JSValueMakeNull(c);
            defer allocator.free(out);
            var out_i: usize = 0;
            var i: usize = 0;
            while (i < src.len) {
                const b0 = src[i];
                if (b0 < 0x80) {
                    out[out_i] = b0;
                    out_i += 1;
                    i += 1;
                } else if (b0 >= 0xc2 and b0 <= 0xdf) {
                    if (i + 1 < src.len and (src[i + 1] & 0xc0) == 0x80) {
                        out[out_i] = (@as(u16, b0 & 0x1f) << 6) | @as(u16, src[i + 1] & 0x3f);
                        out_i += 1;
                        i += 2;
                    } else {
                        out[out_i] = 0xfffd;
                        out_i += 1;
                        i += 1;
                    }
                } else if (b0 >= 0xe0 and b0 <= 0xef) {
                    if (i + 1 < src.len) {
                        const b1 = src[i + 1];
                        const b1_ok = (b1 & 0xc0) == 0x80 and !(b0 == 0xe0 and b1 < 0xa0) and !(b0 == 0xed and b1 >= 0xa0);
                        if (b1_ok) {
                            if (i + 2 < src.len and (src[i + 2] & 0xc0) == 0x80) {
                                out[out_i] = (@as(u16, b0 & 0x0f) << 12) | (@as(u16, b1 & 0x3f) << 6) | @as(u16, src[i + 2] & 0x3f);
                                out_i += 1;
                                i += 3;
                            } else {
                                out[out_i] = 0xfffd;
                                out_i += 1;
                                i += 2;
                            }
                        } else {
                            out[out_i] = 0xfffd;
                            out_i += 1;
                            i += 1;
                        }
                    } else {
                        out[out_i] = 0xfffd;
                        out_i += 1;
                        i += 1;
                    }
                } else if (b0 >= 0xf0 and b0 <= 0xf4) {
                    if (i + 1 < src.len) {
                        const b1 = src[i + 1];
                        const b1_ok = (b1 & 0xc0) == 0x80 and !(b0 == 0xf0 and b1 < 0x90) and !(b0 == 0xf4 and b1 >= 0x90);
                        if (b1_ok) {
                            if (i + 2 < src.len and (src[i + 2] & 0xc0) == 0x80) {
                                if (i + 3 < src.len and (src[i + 3] & 0xc0) == 0x80) {
                                    const cp: u21 = (@as(u21, b0 & 0x07) << 18) | (@as(u21, b1 & 0x3f) << 12) | (@as(u21, src[i + 2] & 0x3f) << 6) | @as(u21, src[i + 3] & 0x3f);
                                    const adj = cp - 0x10000;
                                    out[out_i] = @intCast(0xd800 | (adj >> 10));
                                    out[out_i + 1] = @intCast(0xdc00 | (adj & 0x3ff));
                                    out_i += 2;
                                    i += 4;
                                } else {
                                    out[out_i] = 0xfffd;
                                    out_i += 1;
                                    i += 3;
                                }
                            } else {
                                out[out_i] = 0xfffd;
                                out_i += 1;
                                i += 2;
                            }
                        } else {
                            out[out_i] = 0xfffd;
                            out_i += 1;
                            i += 1;
                        }
                    } else {
                        out[out_i] = 0xfffd;
                        out_i += 1;
                        i += 1;
                    }
                } else {
                    out[out_i] = 0xfffd;
                    out_i += 1;
                    i += 1;
                }
            }
            return makeJsStringChars(c, out[0..out_i]);
        },
        else => return api.JSValueMakeNull(c),
    }
}

fn bufUtf8Len(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or !api.JSValueIsString(c, args[0])) return api.JSValueMakeNull(c);
    const js_str = api.JSValueToStringCopy(c, args[0], exception) orelse return null;
    defer api.JSStringRelease(js_str);
    const len = api.JSStringGetLength(js_str);
    if (len == 0) return api.JSValueMakeNumber(c, 0);
    const chars = api.JSStringGetCharactersPtr(js_str)[0..len];
    var total: usize = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const ch = chars[i];
        if (ch <= 0x7f) {
            total += 1;
        } else if (ch <= 0x7ff) {
            total += 2;
        } else if (ch >= 0xd800 and ch <= 0xdbff and i + 1 < len and chars[i + 1] >= 0xdc00 and chars[i + 1] <= 0xdfff) {
            total += 4;
            i += 1;
        } else {
            total += 3;
        }
    }
    return api.JSValueMakeNumber(c, @floatFromInt(total));
}

fn sliceFromUint8Array(ctx: *types.JSContextRef, val: ?*types.JSValue, exception: api.ExceptionRef) ?[]const u8 {
    if (val == null) return null;
    if (api.JSValueGetTypedArrayType(ctx, val, exception) != .kJSTypedArrayTypeUint8Array) return null;
    const obj = api.JSValueToObject(ctx, val, exception) orelse return null;
    const byte_len = api.JSObjectGetTypedArrayByteLength(ctx, obj, exception);
    if (byte_len == 0) return &.{};
    const byte_off = api.JSObjectGetTypedArrayByteOffset(ctx, obj, exception);
    const ptr = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, exception) orelse return null;
    return @as([*]const u8, @ptrCast(ptr))[byte_off .. byte_off + byte_len];
}

fn bufIndexOf(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4) return api.JSValueMakeNull(c);
    const hay = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeNull(c);
    const needle = sliceFromUint8Array(c, args[1], exception) orelse return api.JSValueMakeNull(c);
    const pos_f = api.JSValueToNumber(c, args[2], exception);
    const reverse = api.JSValueToBoolean(c, args[3]);
    if (needle.len == 0 or needle.len > hay.len) return api.JSValueMakeNull(c);
    if (!std.math.isFinite(pos_f) or pos_f < 0) return api.JSValueMakeNumber(c, -1);
    const pos: usize = @intFromFloat(pos_f);
    if (!reverse) {
        if (pos > hay.len - needle.len) return api.JSValueMakeNumber(c, -1);
        const idx = if (needle.len == 1)
            std.mem.indexOfScalarPos(u8, hay, pos, needle[0])
        else
            std.mem.indexOfPos(u8, hay, pos, needle);
        return api.JSValueMakeNumber(c, if (idx) |v| @as(f64, @floatFromInt(v)) else -1.0);
    } else {
        const end_limit = @min(hay.len, pos + needle.len);
        const idx = if (needle.len == 1)
            std.mem.lastIndexOfScalar(u8, hay[0..end_limit], needle[0])
        else
            std.mem.lastIndexOf(u8, hay[0..end_limit], needle);
        return api.JSValueMakeNumber(c, if (idx) |v| @as(f64, @floatFromInt(v)) else -1.0);
    }
}

fn bufCompare(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 6) return api.JSValueMakeNull(c);
    const a_full = sliceFromUint8Array(c, args[0], exception) orelse return api.JSValueMakeNull(c);
    const a_start: usize = @intFromFloat(api.JSValueToNumber(c, args[1], exception));
    const a_end: usize = @intFromFloat(api.JSValueToNumber(c, args[2], exception));
    const b_full = sliceFromUint8Array(c, args[3], exception) orelse return api.JSValueMakeNull(c);
    const b_start: usize = @intFromFloat(api.JSValueToNumber(c, args[4], exception));
    const b_end: usize = @intFromFloat(api.JSValueToNumber(c, args[5], exception));
    if (a_start > a_end or a_end > a_full.len or b_start > b_end or b_end > b_full.len) {
        return api.JSValueMakeNull(c);
    }
    const ord = std.mem.order(u8, a_full[a_start..a_end], b_full[b_start..b_end]);
    const res: f64 = switch (ord) {
        .lt => -1.0,
        .eq => 0.0,
        .gt => 1.0,
    };
    return api.JSValueMakeNumber(c, res);
}

fn v8SerializePrim(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 2) return api.JSValueMakeNull(c);
    const kind_f = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(kind_f)) return api.JSValueMakeNull(c);
    const kind: i32 = @intFromFloat(kind_f);
    const bytes: []const u8 = switch (kind) {
        0 => &[_]u8{ 255, 15, 95 },       // undefined
        1 => &[_]u8{ 255, 15, 48 },       // null
        2 => &[_]u8{ 255, 15, 84 },       // true
        3 => &[_]u8{ 255, 15, 70 },       // false
        4 => &[_]u8{ 255, 15, 34, 0 },    // ""
        else => return api.JSValueMakeNull(c),
    };
    const arr = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, bytes.len, exception) orelse return null;
    const ptr = api.JSObjectGetTypedArrayBytesPtr(c, arr, exception) orelse return null;
    @memcpy(@as([*]u8, @ptrCast(ptr))[0..bytes.len], bytes);
    if (args[0] != null) {
        api.JSObjectSetPrototype(c, arr, args[0]);
    }
    return @ptrCast(arr);
}

fn isCleanFileUrlPath(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const js_str = api.JSValueToStringCopy(c, args[0], exception) orelse return api.JSValueMakeBoolean(c, false);
    defer api.JSStringRelease(js_str);
    const max_len = api.JSStringGetMaximumUTF8CStringSize(js_str);
    var stack_buf: [4096]u8 = undefined;
    const alloc = std.heap.c_allocator;
    const buf: []u8 = if (max_len <= stack_buf.len) stack_buf[0..max_len] else (alloc.alloc(u8, max_len) catch return api.JSValueMakeBoolean(c, false));
    defer if (max_len > stack_buf.len) alloc.free(buf);
    const written = api.JSStringGetUTF8CString(js_str, buf.ptr, buf.len);
    const len = if (written > 0) written - 1 else 0;
    for (buf[0..len]) |ch| {
        if (ch <= 0x20 or ch >= 0x7f) return api.JSValueMakeBoolean(c, false);
        switch (ch) {
            '"', '#', '%', '<', '>', '?', '[', '\\', ']', '^', '`', '{', '|', '}', '~' => return api.JSValueMakeBoolean(c, false),
            else => {},
        }
    }
    return api.JSValueMakeBoolean(c, true);
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_buf_from_str", bufFromStr);
    callback.registerCallback(ctx, global, "__home_tool_buf_to_str", bufToStr);
    callback.registerCallback(ctx, global, "__home_tool_buf_utf8_len", bufUtf8Len);
    callback.registerCallback(ctx, global, "__home_tool_buf_index_of", bufIndexOf);
    callback.registerCallback(ctx, global, "__home_tool_buf_compare", bufCompare);
    callback.registerCallback(ctx, global, "__home_tool_v8_serialize_prim", v8SerializePrim);
    callback.registerCallback(ctx, global, "__home_tool_is_clean_file_url_path", isCleanFileUrlPath);
}
