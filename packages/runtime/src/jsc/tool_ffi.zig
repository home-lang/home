//! Native POSIX `dlopen`/`dlsym`/`dlclose` + C-ABI adapter backing `bun:ffi`
//! on Home's unified runtime.
//!
//! Never fabricates symbols or fake outputs: `dlopen` and `dlsym` call libc
//! directly, `ptr()` returns live TypedArray backing-store addresses, and any
//! C-ABI signature outside our verified register/stack trampolines fails
//! explicitly with `ERR_HOME_UNSUPPORTED`.

const std = @import("std");
const builtin = @import("builtin");
const callback = @import("callback.zig");
const evaluate = @import("evaluate.zig");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const fs = @import("tool_fs.zig");

const is_windows = builtin.os.tag == .windows;
const is_aarch64 = builtin.cpu.arch == .aarch64;
const is_darwin = builtin.os.tag.isDarwin();

const PosixDl = struct {
    extern "c" fn dlopen(path: ?[*:0]const u8, mode: c_int) ?*anyopaque;
    extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
    extern "c" fn dlclose(handle: ?*anyopaque) c_int;
    extern "c" fn dlerror() ?[*:0]const u8;
};

const rtld_mode: c_int = if (builtin.os.tag.isDarwin()) 0x1 | 0x4 else 0x1;

// Bun FFIType integer codes (0..21).
const FFI_CHAR: u8 = 0;
const FFI_I8: u8 = 1;
const FFI_U8: u8 = 2;
const FFI_I16: u8 = 3;
const FFI_U16: u8 = 4;
const FFI_I32: u8 = 5;
const FFI_U32: u8 = 6;
const FFI_I64: u8 = 7;
const FFI_U64: u8 = 8;
const FFI_F64: u8 = 9;
const FFI_F32: u8 = 10;
const FFI_BOOL: u8 = 11;
const FFI_PTR: u8 = 12;
const FFI_VOID: u8 = 13;
const FFI_CSTRING: u8 = 14;
const FFI_I64_FAST: u8 = 15;
const FFI_U64_FAST: u8 = 16;
const FFI_FUNCTION: u8 = 17;
const FFI_NAPI_ENV: u8 = 18;
const FFI_NAPI_VALUE: u8 = 19;
const FFI_BUFFER: u8 = 20;
const FFI_BUFFER_LEN: u8 = 21;

fn isFloatType(code: u8) bool {
    return code == FFI_F32 or code == FFI_F64;
}

fn is64BitSlotType(code: u8) bool {
    return switch (code) {
        FFI_I64,
        FFI_U64,
        FFI_PTR,
        FFI_CSTRING,
        FFI_I64_FAST,
        FFI_U64_FAST,
        FFI_FUNCTION,
        FFI_NAPI_ENV,
        FFI_NAPI_VALUE,
        FFI_BUFFER,
        FFI_BUFFER_LEN,
        => true,
        else => false,
    };
}

fn isSupportedGprType(code: u8) bool {
    return code <= FFI_BUFFER_LEN and !isFloatType(code) and code != FFI_VOID;
}

fn makeResultObj(ctx: *types.JSContextRef) ?*types.JSObject {
    return api.JSObjectMake(ctx, null, null);
}

fn dupeZ(allocator: std.mem.Allocator, s: []const u8) ![:0]u8 {
    const buf = try allocator.allocSentinel(u8, s.len, 0);
    @memcpy(buf[0..s.len], s);
    return buf;
}

fn errResult(ctx: *types.JSContextRef, msg: []const u8) ?*types.JSValue {
    const obj = makeResultObj(ctx) orelse return null;
    fs.set(ctx, obj, "error", fs.text(ctx, msg));
    return @ptrCast(obj);
}

fn unsupportedResult(ctx: *types.JSContextRef, msg: []const u8) ?*types.JSValue {
    const obj = makeResultObj(ctx) orelse return null;
    fs.set(ctx, obj, "unsupported", fs.text(ctx, msg));
    return @ptrCast(obj);
}

fn dlopenNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (is_windows) return unsupportedResult(c, "Home bun:ffi dlopen is currently implemented on POSIX hosts only");
    if (count < 1 or args[0] == null) return errResult(c, "dlopen requires a library path");
    const allocator = std.heap.smp_allocator;
    const raw_path = fs.string(c, args[0], allocator) orelse return errResult(c, "Invalid library path");
    defer allocator.free(raw_path);
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return errResult(c, "Library path cannot contain NUL bytes");
    const path_z = dupeZ(allocator, raw_path) catch return errResult(c, "OutOfMemory");
    defer allocator.free(path_z);

    _ = PosixDl.dlerror();
    const handle = PosixDl.dlopen(if (raw_path.len == 0) null else path_z.ptr, rtld_mode) orelse {
        const msg = if (PosixDl.dlerror()) |e| std.mem.span(e) else "dlopen failed";
        return errResult(c, msg);
    };
    const obj = makeResultObj(c) orelse return null;
    fs.set(c, obj, "handle", api.JSValueMakeNumber(c, @floatFromInt(@intFromPtr(handle))));
    return @ptrCast(obj);
}

fn dlsymNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (is_windows) return unsupportedResult(c, "Home bun:ffi dlsym is currently implemented on POSIX hosts only");
    if (count < 2 or args[0] == null or args[1] == null) return errResult(c, "dlsym requires handle and symbol name");
    const handle_num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(handle_num) or handle_num <= 0) return errResult(c, "Invalid library handle");
    const handle: *anyopaque = @ptrFromInt(@as(usize, @intFromFloat(handle_num)));

    const allocator = std.heap.smp_allocator;
    const sym_name = fs.string(c, args[1], allocator) orelse return errResult(c, "Invalid symbol name");
    defer allocator.free(sym_name);
    if (sym_name.len == 0 or std.mem.indexOfScalar(u8, sym_name, 0) != null) return errResult(c, "Invalid symbol name");
    const sym_z = dupeZ(allocator, sym_name) catch return errResult(c, "OutOfMemory");
    defer allocator.free(sym_z);

    _ = PosixDl.dlerror();
    const sym = PosixDl.dlsym(handle, sym_z.ptr) orelse {
        const msg = if (PosixDl.dlerror()) |e| std.mem.span(e) else "Symbol not found";
        return errResult(c, msg);
    };
    const obj = makeResultObj(c) orelse return null;
    fs.set(c, obj, "ptr", api.JSValueMakeNumber(c, @floatFromInt(@intFromPtr(sym))));
    return @ptrCast(obj);
}

fn dlcloseNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (is_windows or count < 1 or args[0] == null) return api.JSValueMakeBoolean(c, false);
    const handle_num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(handle_num) or handle_num <= 0) return api.JSValueMakeBoolean(c, false);
    const handle: *anyopaque = @ptrFromInt(@as(usize, @intFromFloat(handle_num)));
    return api.JSValueMakeBoolean(c, PosixDl.dlclose(handle) == 0);
}

fn typedArrayAddress(ctx: *types.JSContextRef, val: ?*types.JSValue, extra_offset: usize, exception: api.ExceptionRef) ?usize {
    const kind = api.JSValueGetTypedArrayType(ctx, val, exception);
    if (kind == .kJSTypedArrayTypeNone or kind == .kJSTypedArrayTypeArrayBuffer) return null;
    const obj = api.JSValueToObject(ctx, val, exception) orelse return null;
    const byte_len = api.JSObjectGetTypedArrayByteLength(ctx, obj, exception);
    const view_offset = api.JSObjectGetTypedArrayByteOffset(ctx, obj, exception);
    if (extra_offset > byte_len) return null;
    if (byte_len == 0 and extra_offset == 0) {
        const base = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, null) orelse return 0;
        return @intFromPtr(base) + view_offset;
    }
    const base = api.JSObjectGetTypedArrayBytesPtr(ctx, obj, exception) orelse return 0;
    return @intFromPtr(base) + view_offset + extra_offset;
}

fn ptrNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 1 or args[0] == null) return api.JSValueMakeNull(c);
    var extra: usize = 0;
    if (count >= 2 and args[1] != null and !api.JSValueIsUndefined(c, args[1])) {
        const off = api.JSValueToNumber(c, args[1], exception);
        if (!std.math.isFinite(off) or off < 0) return api.JSValueMakeNull(c);
        extra = @intFromFloat(off);
    }
    const addr = typedArrayAddress(c, args[0], extra, exception) orelse return api.JSValueMakeNull(c);
    return api.JSValueMakeNumber(c, @floatFromInt(addr));
}

fn readBytesNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 3 or args[0] == null or args[1] == null or args[2] == null) return api.JSValueMakeNull(c);
    const base_num = api.JSValueToNumber(c, args[0], exception);
    const off_num = api.JSValueToNumber(c, args[1], exception);
    const len_num = api.JSValueToNumber(c, args[2], exception);
    if (!std.math.isFinite(base_num) or base_num <= 0 or !std.math.isFinite(off_num)) return api.JSValueMakeNull(c);
    const base_addr: usize = @intFromFloat(base_num);
    const signed_off: isize = @intFromFloat(off_num);
    const target_addr: usize = if (signed_off >= 0)
        base_addr + @as(usize, @intCast(signed_off))
    else
        base_addr - @as(usize, @intCast(-signed_off));
    if (target_addr == 0) return api.JSValueMakeNull(c);

    const slice: []const u8 = if (len_num < 0)
        std.mem.span(@as([*:0]const u8, @ptrFromInt(target_addr)))
    else blk: {
        const byte_len: usize = @intFromFloat(len_num);
        const raw: [*]const u8 = @ptrFromInt(target_addr);
        break :blk raw[0..byte_len];
    };

    const ta = api.JSObjectMakeTypedArray(c, .kJSTypedArrayTypeUint8Array, slice.len, exception) orelse return api.JSValueMakeNull(c);
    if (slice.len > 0) {
        const dst_raw = api.JSObjectGetTypedArrayBytesPtr(c, ta, exception) orelse return api.JSValueMakeNull(c);
        const dst_off = api.JSObjectGetTypedArrayByteOffset(c, ta, exception);
        const dst: [*]u8 = @ptrCast(dst_raw);
        @memcpy(dst[dst_off..][0..slice.len], slice);
    }
    return @ptrCast(ta);
}

fn readScalarNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 3 or args[0] == null or args[1] == null or args[2] == null) return api.JSValueMakeUndefined(c);
    const base_num = api.JSValueToNumber(c, args[0], exception);
    const off_num = api.JSValueToNumber(c, args[1], exception);
    const kind_num = api.JSValueToNumber(c, args[2], exception);
    if (!std.math.isFinite(base_num) or base_num <= 0 or !std.math.isFinite(off_num) or !std.math.isFinite(kind_num)) {
        return api.JSValueMakeUndefined(c);
    }
    const base_addr: usize = @intFromFloat(base_num);
    const signed_off: isize = @intFromFloat(off_num);
    const addr: usize = if (signed_off >= 0)
        base_addr + @as(usize, @intCast(signed_off))
    else
        base_addr - @as(usize, @intCast(-signed_off));
    const src: [*]const u8 = @ptrFromInt(addr);
    const kind: u8 = @intFromFloat(kind_num);

    var dec_buf: [32]u8 = undefined;
    switch (kind) {
        FFI_I8 => {
            const v: i8 = @bitCast(src[0]);
            return api.JSValueMakeNumber(c, @floatFromInt(v));
        },
        FFI_U8 => return api.JSValueMakeNumber(c, @floatFromInt(src[0])),
        FFI_I16 => {
            var b: [2]u8 = undefined;
            @memcpy(&b, src[0..2]);
            return api.JSValueMakeNumber(c, @floatFromInt(@as(i16, @bitCast(b))));
        },
        FFI_U16 => {
            var b: [2]u8 = undefined;
            @memcpy(&b, src[0..2]);
            return api.JSValueMakeNumber(c, @floatFromInt(@as(u16, @bitCast(b))));
        },
        FFI_I32 => {
            var b: [4]u8 = undefined;
            @memcpy(&b, src[0..4]);
            return api.JSValueMakeNumber(c, @floatFromInt(@as(i32, @bitCast(b))));
        },
        FFI_U32 => {
            var b: [4]u8 = undefined;
            @memcpy(&b, src[0..4]);
            return api.JSValueMakeNumber(c, @floatFromInt(@as(u32, @bitCast(b))));
        },
        FFI_I64 => {
            var b: [8]u8 = undefined;
            @memcpy(&b, src[0..8]);
            const v: i64 = @bitCast(b);
            const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return api.JSValueMakeUndefined(c);
            return fs.text(c, s);
        },
        FFI_U64 => {
            var b: [8]u8 = undefined;
            @memcpy(&b, src[0..8]);
            const v: u64 = @bitCast(b);
            const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return api.JSValueMakeUndefined(c);
            return fs.text(c, s);
        },
        FFI_F32 => {
            var b: [4]u8 = undefined;
            @memcpy(&b, src[0..4]);
            const v: f32 = @bitCast(b);
            return api.JSValueMakeNumber(c, @floatCast(v));
        },
        FFI_F64 => {
            var b: [8]u8 = undefined;
            @memcpy(&b, src[0..8]);
            const v: f64 = @bitCast(b);
            return api.JSValueMakeNumber(c, v);
        },
        FFI_PTR => {
            var b: [@sizeOf(usize)]u8 = undefined;
            @memcpy(&b, src[0..@sizeOf(usize)]);
            const v: usize = @bitCast(b);
            return api.JSValueMakeNumber(c, @floatFromInt(v));
        },
        else => return api.JSValueMakeUndefined(c),
    }
}

fn parseIntArg(ctx: *types.JSContextRef, val: ?*types.JSValue, signed: bool, arena: std.mem.Allocator, exception: api.ExceptionRef) !u64 {
    if (val == null or api.JSValueIsNull(ctx, val) or api.JSValueIsUndefined(ctx, val)) return 0;
    if (api.JSValueIsBoolean(ctx, val)) return if (api.JSValueToBoolean(ctx, val)) 1 else 0;
    if (api.JSValueIsString(ctx, val)) {
        const s = fs.string(ctx, val, arena) orelse return error.InvalidArgument;
        if (signed or (s.len > 0 and s[0] == '-')) {
            const iv = try std.fmt.parseInt(i64, s, 10);
            return @bitCast(iv);
        }
        return try std.fmt.parseInt(u64, s, 10);
    }
    const n = api.JSValueToNumber(ctx, val, exception);
    if (!std.math.isFinite(n)) return 0;
    if (n < 0) {
        const iv: i64 = @intFromFloat(n);
        return @bitCast(iv);
    }
    return @intFromFloat(n);
}

fn marshalGprArg(
    ctx: *types.JSContextRef,
    val: ?*types.JSValue,
    code: u8,
    arena: std.mem.Allocator,
    exception: api.ExceptionRef,
) !usize {
    switch (code) {
        FFI_BOOL => {
            if (val == null or api.JSValueIsNull(ctx, val) or api.JSValueIsUndefined(ctx, val)) return 0;
            return if (api.JSValueToBoolean(ctx, val)) 1 else 0;
        },
        FFI_CHAR, FFI_I8 => {
            const bits = try parseIntArg(ctx, val, true, arena, exception);
            const v: i8 = @bitCast(@as(u8, @truncate(bits)));
            return @bitCast(@as(isize, v));
        },
        FFI_U8 => {
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @as(usize, @as(u8, @truncate(bits)));
        },
        FFI_I16 => {
            const bits = try parseIntArg(ctx, val, true, arena, exception);
            const v: i16 = @bitCast(@as(u16, @truncate(bits)));
            return @bitCast(@as(isize, v));
        },
        FFI_U16 => {
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @as(usize, @as(u16, @truncate(bits)));
        },
        FFI_I32 => {
            const bits = try parseIntArg(ctx, val, true, arena, exception);
            const v: i32 = @bitCast(@as(u32, @truncate(bits)));
            return @bitCast(@as(isize, v));
        },
        FFI_U32 => {
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @as(usize, @as(u32, @truncate(bits)));
        },
        FFI_I64, FFI_I64_FAST => {
            const bits = try parseIntArg(ctx, val, true, arena, exception);
            return @truncate(bits);
        },
        FFI_U64, FFI_U64_FAST, FFI_BUFFER_LEN => {
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @truncate(bits);
        },
        FFI_PTR, FFI_FUNCTION, FFI_NAPI_ENV, FFI_NAPI_VALUE, FFI_BUFFER => {
            if (val == null or api.JSValueIsNull(ctx, val) or api.JSValueIsUndefined(ctx, val)) return 0;
            if (typedArrayAddress(ctx, val, 0, null)) |addr| return addr;
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @truncate(bits);
        },
        FFI_CSTRING => {
            if (val == null or api.JSValueIsNull(ctx, val) or api.JSValueIsUndefined(ctx, val)) return 0;
            if (typedArrayAddress(ctx, val, 0, null)) |addr| return addr;
            if (api.JSValueIsString(ctx, val)) {
                const s = fs.string(ctx, val, arena) orelse return error.OutOfMemory;
                const z = try dupeZ(arena, s);
                return @intFromPtr(z.ptr);
            }
            const bits = try parseIntArg(ctx, val, false, arena, exception);
            return @truncate(bits);
        },
        else => return error.UnsupportedType,
    }
}

fn invokeGprToUsize(fn_addr: usize, n: usize, a: [12]usize) usize {
    return switch (n) {
        0 => (@as(*const fn () callconv(.c) usize, @ptrFromInt(fn_addr)))(),
        1 => (@as(*const fn (usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0]),
        2 => (@as(*const fn (usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1]),
        3 => (@as(*const fn (usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2]),
        4 => (@as(*const fn (usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3]),
        5 => (@as(*const fn (usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4]),
        6 => (@as(*const fn (usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5]),
        7 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6]),
        8 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]),
        9 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]),
        10 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9]),
        11 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10]),
        12 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) usize, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10], a[11]),
        else => unreachable,
    };
}

fn invokeGprToVoid(fn_addr: usize, n: usize, a: [12]usize) void {
    switch (n) {
        0 => (@as(*const fn () callconv(.c) void, @ptrFromInt(fn_addr)))(),
        1 => (@as(*const fn (usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0]),
        2 => (@as(*const fn (usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1]),
        3 => (@as(*const fn (usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2]),
        4 => (@as(*const fn (usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3]),
        5 => (@as(*const fn (usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4]),
        6 => (@as(*const fn (usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5]),
        7 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6]),
        8 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]),
        9 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8]),
        10 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9]),
        11 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10]),
        12 => (@as(*const fn (usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize, usize) callconv(.c) void, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10], a[11]),
        else => unreachable,
    }
}

fn invokeGprToF64(fn_addr: usize, n: usize, a: [12]usize) f64 {
    return switch (n) {
        0 => (@as(*const fn () callconv(.c) f64, @ptrFromInt(fn_addr)))(),
        1 => (@as(*const fn (usize) callconv(.c) f64, @ptrFromInt(fn_addr)))(a[0]),
        2 => (@as(*const fn (usize, usize) callconv(.c) f64, @ptrFromInt(fn_addr)))(a[0], a[1]),
        3 => (@as(*const fn (usize, usize, usize) callconv(.c) f64, @ptrFromInt(fn_addr)))(a[0], a[1], a[2]),
        4 => (@as(*const fn (usize, usize, usize, usize) callconv(.c) f64, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3]),
        else => 0,
    };
}

fn invokeGprToF32(fn_addr: usize, n: usize, a: [12]usize) f32 {
    return switch (n) {
        0 => (@as(*const fn () callconv(.c) f32, @ptrFromInt(fn_addr)))(),
        1 => (@as(*const fn (usize) callconv(.c) f32, @ptrFromInt(fn_addr)))(a[0]),
        2 => (@as(*const fn (usize, usize) callconv(.c) f32, @ptrFromInt(fn_addr)))(a[0], a[1]),
        3 => (@as(*const fn (usize, usize, usize) callconv(.c) f32, @ptrFromInt(fn_addr)))(a[0], a[1], a[2]),
        4 => (@as(*const fn (usize, usize, usize, usize) callconv(.c) f32, @ptrFromInt(fn_addr)))(a[0], a[1], a[2], a[3]),
        else => 0,
    };
}

fn ffiTypeByteWidth(code: u8) usize {
    return switch (code) {
        FFI_CHAR, FFI_I8, FFI_U8, FFI_BOOL => 1,
        FFI_I16, FFI_U16 => 2,
        FFI_I32, FFI_U32, FFI_F32 => 4,
        else => 8,
    };
}

const Aarch64CallPack = extern struct {
    gpr: [8]u64 align(16) = @splat(0),
    fpr: [8]u64 align(16) = @splat(0),
    stack: [128]u8 align(16) = @splat(0),
    fn_addr: u64 = 0,
    ret_x0: u64 = 0,
    ret_d0: u64 = 0,
};

comptime {
    std.debug.assert(@offsetOf(Aarch64CallPack, "gpr") == 0);
    std.debug.assert(@offsetOf(Aarch64CallPack, "fpr") == 64);
    std.debug.assert(@offsetOf(Aarch64CallPack, "stack") == 128);
    std.debug.assert(@offsetOf(Aarch64CallPack, "fn_addr") == 256);
    std.debug.assert(@offsetOf(Aarch64CallPack, "ret_x0") == 264);
    std.debug.assert(@offsetOf(Aarch64CallPack, "ret_d0") == 272);
}

fn invokeAarch64CAbi(pack: *Aarch64CallPack) void {
    if (comptime !is_aarch64) unreachable;
    asm volatile (
        \\ sub sp, sp, #128
        \\ ldp x9, x10, [%[p], #128]
        \\ stp x9, x10, [sp, #0]
        \\ ldp x9, x10, [%[p], #144]
        \\ stp x9, x10, [sp, #16]
        \\ ldp x9, x10, [%[p], #160]
        \\ stp x9, x10, [sp, #32]
        \\ ldp x9, x10, [%[p], #176]
        \\ stp x9, x10, [sp, #48]
        \\ ldp x9, x10, [%[p], #192]
        \\ stp x9, x10, [sp, #64]
        \\ ldp x9, x10, [%[p], #208]
        \\ stp x9, x10, [sp, #80]
        \\ ldp x9, x10, [%[p], #224]
        \\ stp x9, x10, [sp, #96]
        \\ ldp x9, x10, [%[p], #240]
        \\ stp x9, x10, [sp, #112]
        \\ ldp d0, d1, [%[p], #64]
        \\ ldp d2, d3, [%[p], #80]
        \\ ldp d4, d5, [%[p], #96]
        \\ ldp d6, d7, [%[p], #112]
        \\ ldr x16, [%[p], #256]
        \\ mov x19, %[p]
        \\ ldp x0, x1, [x19, #0]
        \\ ldp x2, x3, [x19, #16]
        \\ ldp x4, x5, [x19, #32]
        \\ ldp x6, x7, [x19, #48]
        \\ blr x16
        \\ str x0, [x19, #264]
        \\ str d0, [x19, #272]
        \\ add sp, sp, #128
        :
        : [p] "r" (pack),
        : .{
            .x0 = true,
            .x1 = true,
            .x2 = true,
            .x3 = true,
            .x4 = true,
            .x5 = true,
            .x6 = true,
            .x7 = true,
            .x8 = true,
            .x9 = true,
            .x10 = true,
            .x11 = true,
            .x12 = true,
            .x13 = true,
            .x14 = true,
            .x15 = true,
            .x16 = true,
            .x17 = true,
            .x19 = true,
            .x30 = true,
            .v0 = true,
            .v1 = true,
            .v2 = true,
            .v3 = true,
            .v4 = true,
            .v5 = true,
            .v6 = true,
            .v7 = true,
            .v16 = true,
            .v17 = true,
            .v18 = true,
            .v19 = true,
            .v20 = true,
            .v21 = true,
            .v22 = true,
            .v23 = true,
            .v24 = true,
            .v25 = true,
            .v26 = true,
            .v27 = true,
            .v28 = true,
            .v29 = true,
            .v30 = true,
            .v31 = true,
            .nzcv = true,
            .memory = true,
        }
    );
}

fn writeStackArg(stack: *[128]u8, stack_off: *usize, bits: u64, width: usize) !void {
    const align_to: usize = if (comptime is_darwin) width else 8;
    const slot_size: usize = if (comptime is_darwin) width else 8;
    const aligned = std.mem.alignForward(usize, stack_off.*, align_to);
    if (aligned + slot_size > stack.len) return error.StackOverflow;
    if (comptime is_darwin) {
        switch (width) {
            1 => stack[aligned] = @truncate(bits),
            2 => std.mem.writeInt(u16, stack[aligned..][0..2], @truncate(bits), .little),
            4 => std.mem.writeInt(u32, stack[aligned..][0..4], @truncate(bits), .little),
            8 => std.mem.writeInt(u64, stack[aligned..][0..8], bits, .little),
            else => unreachable,
        }
    } else {
        std.mem.writeInt(u64, stack[aligned..][0..8], bits, .little);
    }
    stack_off.* = aligned + slot_size;
}

fn marshalGprReturn(ctx: *types.JSContextRef, ret_type: u8, raw: usize) ?*types.JSValue {
    const obj = makeResultObj(ctx) orelse return null;
    var dec_buf: [32]u8 = undefined;
    switch (ret_type) {
        FFI_VOID => {
            fs.set(ctx, obj, "value", api.JSValueMakeUndefined(ctx));
        },
        FFI_BOOL => {
            fs.set(ctx, obj, "value", api.JSValueMakeBoolean(ctx, (raw & 0xff) != 0));
        },
        FFI_CHAR, FFI_I8 => {
            const v: i8 = @bitCast(@as(u8, @truncate(raw)));
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_U8 => {
            const v: u8 = @truncate(raw);
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_I16 => {
            const v: i16 = @bitCast(@as(u16, @truncate(raw)));
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_U16 => {
            const v: u16 = @truncate(raw);
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_I32 => {
            const v: i32 = @bitCast(@as(u32, @truncate(raw)));
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_U32 => {
            const v: u32 = @truncate(raw);
            fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
        },
        FFI_I64 => {
            const v: i64 = @bitCast(@as(u64, raw));
            const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return errResult(ctx, "FormatFailed");
            fs.set(ctx, obj, "bigint", fs.text(ctx, s));
        },
        FFI_U64, FFI_BUFFER_LEN => {
            const v: u64 = raw;
            const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return errResult(ctx, "FormatFailed");
            fs.set(ctx, obj, "bigint", fs.text(ctx, s));
        },
        FFI_I64_FAST => {
            const v: i64 = @bitCast(@as(u64, raw));
            if (v >= -9007199254740991 and v <= 9007199254740991) {
                fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
            } else {
                const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return errResult(ctx, "FormatFailed");
                fs.set(ctx, obj, "bigint", fs.text(ctx, s));
            }
        },
        FFI_U64_FAST => {
            const v: u64 = raw;
            if (v <= 9007199254740991) {
                fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(v)));
            } else {
                const s = std.fmt.bufPrint(&dec_buf, "{d}", .{v}) catch return errResult(ctx, "FormatFailed");
                fs.set(ctx, obj, "bigint", fs.text(ctx, s));
            }
        },
        FFI_PTR, FFI_FUNCTION, FFI_NAPI_ENV, FFI_NAPI_VALUE, FFI_BUFFER => {
            if (raw == 0) {
                fs.set(ctx, obj, "value", api.JSValueMakeNull(ctx));
            } else {
                fs.set(ctx, obj, "value", api.JSValueMakeNumber(ctx, @floatFromInt(raw)));
            }
        },
        FFI_CSTRING => {
            if (raw == 0) {
                fs.set(ctx, obj, "value", fs.text(ctx, ""));
            } else {
                const slice = std.mem.span(@as([*:0]const u8, @ptrFromInt(raw)));
                fs.set(ctx, obj, "value", fs.text(ctx, slice));
            }
        },
        else => return unsupportedResult(ctx, "Unsupported bun:ffi return type"),
    }
    return @ptrCast(obj);
}

fn callNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    count: usize,
    args: [*c]const ?*types.JSValue,
    exception: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    if (count < 4 or args[0] == null or args[1] == null or args[2] == null or args[3] == null) {
        return errResult(c, "Invalid FFI call arguments");
    }
    const fn_num = api.JSValueToNumber(c, args[0], exception);
    if (!std.math.isFinite(fn_num) or fn_num <= 0) return errResult(c, "Null or invalid FFI function pointer");
    const fn_addr: usize = @intFromFloat(fn_num);

    const ret_num = api.JSValueToNumber(c, args[1], exception);
    if (!std.math.isFinite(ret_num)) return errResult(c, "Invalid FFI return type");
    const ret_type: u8 = @intFromFloat(ret_num);

    const types_obj = api.JSValueToObject(c, args[2], exception) orelse return errResult(c, "Invalid arg types");
    const vals_obj = api.JSValueToObject(c, args[3], exception) orelse return errResult(c, "Invalid arg values");

    const len_key = api.JSStringCreateWithUTF8CString("length") orelse return errResult(c, "OutOfMemory");
    defer api.JSStringRelease(len_key);
    const len_val = api.JSObjectGetProperty(c, types_obj, len_key, exception);
    const argc_f = api.JSValueToNumber(c, len_val, exception);
    if (!std.math.isFinite(argc_f) or argc_f < 0) return errResult(c, "Invalid arg count");
    const argc: usize = @intFromFloat(argc_f);
    const max_params: usize = if (comptime is_aarch64) 16 else 12;
    if (argc > max_params) return unsupportedResult(c, "Home bun:ffi parameter count exceeds trampoline limit");

    var arg_codes: [16]u8 = undefined;
    var has_float_arg = false;
    var i: usize = 0;
    while (i < argc) : (i += 1) {
        const tv = api.JSObjectGetPropertyAtIndex(c, types_obj, @intCast(i), exception);
        const code: u8 = @intFromFloat(api.JSValueToNumber(c, tv, exception));
        arg_codes[i] = code;
        if (isFloatType(code)) {
            has_float_arg = true;
        } else if (!isSupportedGprType(code)) {
            return unsupportedResult(c, "Unsupported bun:ffi parameter type");
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    if (comptime is_aarch64) {
        if (ret_type != FFI_VOID and ret_type != FFI_F64 and ret_type != FFI_F32 and !isSupportedGprType(ret_type)) {
            return unsupportedResult(c, "Unsupported bun:ffi return type");
        }
        var pack = Aarch64CallPack{ .fn_addr = fn_addr };
        var ngrn: usize = 0;
        var nsrn: usize = 0;
        var nsaa: usize = 0;
        i = 0;
        while (i < argc) : (i += 1) {
            const code = arg_codes[i];
            const av = api.JSObjectGetPropertyAtIndex(c, vals_obj, @intCast(i), exception);
            if (code == FFI_F64) {
                const fv = api.JSValueToNumber(c, av, exception);
                const bits: u64 = @bitCast(fv);
                if (nsrn < 8) {
                    pack.fpr[nsrn] = bits;
                    nsrn += 1;
                } else {
                    writeStackArg(&pack.stack, &nsaa, bits, 8) catch return unsupportedResult(c, "FFI stack frame exceeded 128 bytes");
                }
            } else if (code == FFI_F32) {
                const fv: f32 = @floatCast(api.JSValueToNumber(c, av, exception));
                const bits: u64 = @as(u32, @bitCast(fv));
                if (nsrn < 8) {
                    pack.fpr[nsrn] = bits;
                    nsrn += 1;
                } else {
                    writeStackArg(&pack.stack, &nsaa, bits, 4) catch return unsupportedResult(c, "FFI stack frame exceeded 128 bytes");
                }
            } else {
                const raw_val = marshalGprArg(c, av, code, arena, exception) catch |err| {
                    return errResult(c, @errorName(err));
                };
                const bits: u64 = raw_val;
                if (ngrn < 8) {
                    pack.gpr[ngrn] = bits;
                    ngrn += 1;
                } else {
                    writeStackArg(&pack.stack, &nsaa, bits, ffiTypeByteWidth(code)) catch return unsupportedResult(c, "FFI stack frame exceeded 128 bytes");
                }
            }
        }
        invokeAarch64CAbi(&pack);
        if (ret_type == FFI_VOID) {
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeUndefined(c));
            return @ptrCast(obj);
        }
        if (ret_type == FFI_F64) {
            const r: f64 = @bitCast(pack.ret_d0);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, r));
            return @ptrCast(obj);
        }
        if (ret_type == FFI_F32) {
            const low32: u32 = @truncate(pack.ret_d0);
            const r: f32 = @bitCast(low32);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, @floatCast(r)));
            return @ptrCast(obj);
        }
        return marshalGprReturn(c, ret_type, @intCast(pack.ret_x0));
    }

    // Exact typed trampolines for common floating-point signatures
    if (has_float_arg) {
        if (argc == 1 and arg_codes[0] == FFI_F64 and ret_type == FFI_F64) {
            const x = api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 0, exception), exception);
            const r = (@as(*const fn (f64) callconv(.c) f64, @ptrFromInt(fn_addr)))(x);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, r));
            return @ptrCast(obj);
        }
        if (argc == 2 and arg_codes[0] == FFI_F64 and arg_codes[1] == FFI_F64 and ret_type == FFI_F64) {
            const x = api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 0, exception), exception);
            const y = api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 1, exception), exception);
            const r = (@as(*const fn (f64, f64) callconv(.c) f64, @ptrFromInt(fn_addr)))(x, y);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, r));
            return @ptrCast(obj);
        }
        if (argc == 1 and arg_codes[0] == FFI_F32 and ret_type == FFI_F32) {
            const x: f32 = @floatCast(api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 0, exception), exception));
            const r = (@as(*const fn (f32) callconv(.c) f32, @ptrFromInt(fn_addr)))(x);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, @floatCast(r)));
            return @ptrCast(obj);
        }
        if (argc == 2 and arg_codes[0] == FFI_F32 and arg_codes[1] == FFI_F32 and ret_type == FFI_F32) {
            const x: f32 = @floatCast(api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 0, exception), exception));
            const y: f32 = @floatCast(api.JSValueToNumber(c, api.JSObjectGetPropertyAtIndex(c, vals_obj, 1, exception), exception));
            const r = (@as(*const fn (f32, f32) callconv(.c) f32, @ptrFromInt(fn_addr)))(x, y);
            const obj = makeResultObj(c) orelse return null;
            fs.set(c, obj, "value", api.JSValueMakeNumber(c, @floatCast(r)));
            return @ptrCast(obj);
        }
        return unsupportedResult(c, "Home bun:ffi does not yet implement this floating-point parameter combination");
    }

    var gpr: [12]usize = @splat(0);
    i = 0;
    while (i < argc) : (i += 1) {
        const av = api.JSObjectGetPropertyAtIndex(c, vals_obj, @intCast(i), exception);
        gpr[i] = marshalGprArg(c, av, arg_codes[i], arena, exception) catch |err| {
            return errResult(c, @errorName(err));
        };
    }

    if (ret_type == FFI_VOID) {
        invokeGprToVoid(fn_addr, argc, gpr);
        const obj = makeResultObj(c) orelse return null;
        fs.set(c, obj, "value", api.JSValueMakeUndefined(c));
        return @ptrCast(obj);
    }
    if (ret_type == FFI_F64) {
        if (argc > 4) return unsupportedResult(c, "Home bun:ffi supports up to 4 GPR args with f64 return");
        const r = invokeGprToF64(fn_addr, argc, gpr);
        const obj = makeResultObj(c) orelse return null;
        fs.set(c, obj, "value", api.JSValueMakeNumber(c, r));
        return @ptrCast(obj);
    }
    if (ret_type == FFI_F32) {
        if (argc > 4) return unsupportedResult(c, "Home bun:ffi supports up to 4 GPR args with f32 return");
        const r = invokeGprToF32(fn_addr, argc, gpr);
        const obj = makeResultObj(c) orelse return null;
        fs.set(c, obj, "value", api.JSValueMakeNumber(c, @floatCast(r)));
        return @ptrCast(obj);
    }

    const raw = invokeGprToUsize(fn_addr, argc, gpr);
    return marshalGprReturn(c, ret_type, raw);
}

const install_glue = @embedFile("tool_ffi.js");

fn initFfiNative(
    ctx: ?*types.JSContextRef,
    _: ?*types.JSObject,
    _: ?*types.JSObject,
    _: usize,
    _: [*c]const ?*types.JSValue,
    _: api.ExceptionRef,
) callconv(.c) ?*types.JSValue {
    const c = ctx orelse return null;
    const global: *types.JSGlobalObject = @ptrCast(api.JSContextGetGlobalObject(c) orelse return api.JSValueMakeBoolean(c, false));
    callback.registerCallback(c, global, "__home_tool_ffi_dlopen", dlopenNative);
    callback.registerCallback(c, global, "__home_tool_ffi_dlsym", dlsymNative);
    callback.registerCallback(c, global, "__home_tool_ffi_dlclose", dlcloseNative);
    callback.registerCallback(c, global, "__home_tool_ffi_ptr", ptrNative);
    callback.registerCallback(c, global, "__home_tool_ffi_read_bytes", readBytesNative);
    callback.registerCallback(c, global, "__home_tool_ffi_read_scalar", readScalarNative);
    callback.registerCallback(c, global, "__home_tool_ffi_call", callNative);
    const res = evaluate.evaluateUtf8Detailed(std.heap.page_allocator, c, install_glue, "home:tool-ffi-install", 1) catch return api.JSValueMakeBoolean(c, false);
    defer res.deinit(std.heap.page_allocator);
    return api.JSValueMakeBoolean(c, res.exception == null);
}

pub fn install(allocator: std.mem.Allocator, ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_ffi_init", initFfiNative);
    const lazy_stub = "(()=>{const b=globalThis.__home_tool_builtins;const init=globalThis.__home_tool_ffi_init;delete globalThis.__home_tool_ffi_init;if(!b||typeof init!=='function')return;let loaded=false,val;const load=()=>{if(!loaded){loaded=true;Object.defineProperty(b,'bun:ffi',{value:undefined,writable:true,enumerable:true,configurable:true});globalThis.__home_tool_ffi_target=b;try{init();}finally{delete globalThis.__home_tool_ffi_target;}val=b['bun:ffi'];}return val;};Object.defineProperty(b,'bun:ffi',{get:load,set(v){loaded=true;val=v;Object.defineProperty(b,'bun:ffi',{value:v,writable:true,enumerable:true,configurable:true});},enumerable:true,configurable:true});})();";
    const res = evaluate.evaluateUtf8Detailed(allocator, ctx, lazy_stub, null, 1) catch return;
    res.deinit(allocator);
}
