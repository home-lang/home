//! Streaming compression handles over the system's zlib, brotli and zstd: the
//! native half of node:zlib. The work each mode does, and the error it reports,
//! follow Bun's src/runtime/node/zlib/Native{Zlib,Brotli,Zstd}.zig.
const std = @import("std");
const api = @import("extern_fns.zig");
const types = @import("opaques.zig");
const callback = @import("callback.zig");

const allocator = std.heap.c_allocator;

/// `z_stream` in <zlib.h>.
const ZStream = extern struct {
    next_in: ?[*]const u8 = null,
    avail_in: c_uint = 0,
    total_in: c_ulong = 0,
    next_out: ?[*]u8 = null,
    avail_out: c_uint = 0,
    total_out: c_ulong = 0,
    msg: ?[*:0]const u8 = null,
    state: ?*anyopaque = null,
    zalloc: ?*const anyopaque = null,
    zfree: ?*const anyopaque = null,
    user: ?*anyopaque = null,
    data_type: c_int = 0,
    adler: c_ulong = 0,
    reserved: c_ulong = 0,
};
extern "c" fn zlibVersion() [*:0]const u8;
extern "c" fn deflateInit2_(strm: *ZStream, level: c_int, method: c_int, window_bits: c_int, mem_level: c_int, strategy: c_int, version: [*:0]const u8, stream_size: c_int) c_int;
extern "c" fn inflateInit2_(strm: *ZStream, window_bits: c_int, version: [*:0]const u8, stream_size: c_int) c_int;
extern "c" fn deflate(strm: *ZStream, flush: c_int) c_int;
extern "c" fn inflate(strm: *ZStream, flush: c_int) c_int;
extern "c" fn deflateEnd(strm: *ZStream) c_int;
extern "c" fn inflateEnd(strm: *ZStream) c_int;
extern "c" fn deflateReset(strm: *ZStream) c_int;
extern "c" fn inflateReset(strm: *ZStream) c_int;
extern "c" fn deflateParams(strm: *ZStream, level: c_int, strategy: c_int) c_int;
extern "c" fn deflateSetDictionary(strm: *ZStream, dictionary: [*]const u8, length: c_uint) c_int;
extern "c" fn inflateSetDictionary(strm: *ZStream, dictionary: [*]const u8, length: c_uint) c_int;
extern "c" fn crc32(crc: c_ulong, bytes: ?[*]const u8, length: c_uint) c_ulong;

extern "c" fn BrotliEncoderCreateInstance(alloc: ?*const anyopaque, free: ?*const anyopaque, user: ?*anyopaque) ?*anyopaque;
extern "c" fn BrotliEncoderDestroyInstance(state: *anyopaque) void;
extern "c" fn BrotliEncoderSetParameter(state: *anyopaque, key: c_uint, value: u32) c_int;
extern "c" fn BrotliEncoderCompressStream(state: *anyopaque, operation: c_uint, avail_in: *usize, next_in: *?[*]const u8, avail_out: *usize, next_out: *?[*]u8, total_out: ?*usize) c_int;
extern "c" fn BrotliDecoderCreateInstance(alloc: ?*const anyopaque, free: ?*const anyopaque, user: ?*anyopaque) ?*anyopaque;
extern "c" fn BrotliDecoderDestroyInstance(state: *anyopaque) void;
extern "c" fn BrotliDecoderSetParameter(state: *anyopaque, key: c_uint, value: u32) c_int;
extern "c" fn BrotliDecoderDecompressStream(state: *anyopaque, avail_in: *usize, next_in: *?[*]const u8, avail_out: *usize, next_out: *?[*]u8, total_out: ?*usize) c_uint;
extern "c" fn BrotliDecoderGetErrorCode(state: *anyopaque) c_int;

const ZstdBuffer = extern struct { ptr: ?*const anyopaque = null, size: usize = 0, pos: usize = 0 };
extern "c" fn ZSTD_createCCtx() ?*anyopaque;
extern "c" fn ZSTD_freeCCtx(state: *anyopaque) usize;
extern "c" fn ZSTD_CCtx_setPledgedSrcSize(state: *anyopaque, size: c_ulonglong) usize;
extern "c" fn ZSTD_CCtx_setParameter(state: *anyopaque, key: c_uint, value: c_int) usize;
extern "c" fn ZSTD_compressStream2(state: *anyopaque, output: *ZstdBuffer, input: *ZstdBuffer, end: c_uint) usize;
extern "c" fn ZSTD_createDCtx() ?*anyopaque;
extern "c" fn ZSTD_freeDCtx(state: *anyopaque) usize;
extern "c" fn ZSTD_DCtx_setParameter(state: *anyopaque, key: c_uint, value: c_int) usize;
extern "c" fn ZSTD_decompressStream(state: *anyopaque, output: *ZstdBuffer, input: *ZstdBuffer) usize;
extern "c" fn ZSTD_isError(code: usize) c_uint;
extern "c" fn ZSTD_getErrorCode(code: usize) c_uint;
extern "c" fn ZSTD_getErrorString(code: c_uint) [*:0]const u8;

/// `node_zlib_mode`.
const Mode = enum(u8) {
    none,
    deflate,
    inflate,
    gzip,
    gunzip,
    deflate_raw,
    inflate_raw,
    unzip,
    brotli_decode,
    brotli_encode,
    zstd_compress,
    zstd_decompress,
};

const z_finish = 4;
const z_stream_end = 1;
const z_need_dict = 2;
const z_data_error = -3;
const z_buf_error = -5;

/// JavaScript names a brotli or zstd code from its own constants table, so
/// those leave `code` empty.
const Failure = struct { message: [*:0]const u8, errno: c_int, code: [*:0]const u8 = "" };

const Handle = struct {
    mode: Mode,
    z: ZStream = .{},
    status: c_int = 0,
    flush: c_int = 0,
    dictionary: []u8 = &.{},
    gzip_id_bytes_read: u8 = 0,
    /// The brotli or zstd state.
    state: ?*anyopaque = null,
    pledged_size: u64 = std.math.maxInt(u64),
    /// What the last zstd call returned.
    remaining: usize = 0,
    avail_in: usize = 0,
    avail_out: usize = 0,

    fn initZlib(self: *Handle, window_bits: c_int, level: c_int, mem_level: c_int, strategy: c_int) ?Failure {
        const bits = switch (self.mode) {
            .deflate, .inflate => window_bits,
            .gzip, .gunzip => window_bits + 16,
            .unzip => window_bits + 32,
            .deflate_raw, .inflate_raw => -window_bits,
            else => return zlibFailure(self, "Initialization failed"),
        };
        self.status = switch (self.mode) {
            .deflate, .gzip, .deflate_raw => deflateInit2_(&self.z, level, 8, bits, mem_level, strategy, zlibVersion(), @sizeOf(ZStream)),
            else => inflateInit2_(&self.z, bits, zlibVersion(), @sizeOf(ZStream)),
        };
        if (self.status != 0) {
            const failure = zlibFailure(self, "Initialization failed");
            self.mode = .none;
            return failure;
        }
        return self.useDictionary();
    }

    fn useDictionary(self: *Handle) ?Failure {
        if (self.dictionary.len == 0) return null;
        self.status = switch (self.mode) {
            .deflate, .deflate_raw => deflateSetDictionary(&self.z, self.dictionary.ptr, @intCast(self.dictionary.len)),
            .inflate_raw => inflateSetDictionary(&self.z, self.dictionary.ptr, @intCast(self.dictionary.len)),
            // The others are asked for theirs by the stream, in `inflateOnce`.
            else => 0,
        };
        return if (self.status == 0) null else zlibFailure(self, "Failed to set dictionary");
    }

    fn setParams(self: *Handle, level: c_int, strategy: c_int) ?Failure {
        self.status = switch (self.mode) {
            .deflate, .deflate_raw => deflateParams(&self.z, level, strategy),
            else => 0,
        };
        if (self.status == 0 or self.status == z_buf_error) return null;
        return zlibFailure(self, "Failed to set parameters");
    }

    fn openState(self: *Handle) bool {
        self.state = switch (self.mode) {
            .brotli_encode => BrotliEncoderCreateInstance(null, null, null),
            .brotli_decode => BrotliDecoderCreateInstance(null, null, null),
            .zstd_compress => ZSTD_createCCtx(),
            .zstd_decompress => ZSTD_createDCtx(),
            else => null,
        };
        const state = self.state orelse return false;
        if (self.mode == .zstd_compress and ZSTD_isError(ZSTD_CCtx_setPledgedSrcSize(state, self.pledged_size)) != 0) {
            self.closeState();
            return false;
        }
        return true;
    }

    fn closeState(self: *Handle) void {
        const state = self.state orelse return;
        self.state = null;
        switch (self.mode) {
            .brotli_encode => BrotliEncoderDestroyInstance(state),
            .brotli_decode => BrotliDecoderDestroyInstance(state),
            .zstd_compress => _ = ZSTD_freeCCtx(state),
            .zstd_decompress => _ = ZSTD_freeDCtx(state),
            else => {},
        }
    }

    fn setStateParam(self: *Handle, key: c_uint, value: u32) bool {
        const state = self.state orelse return false;
        return switch (self.mode) {
            .brotli_encode => BrotliEncoderSetParameter(state, key, value) != 0,
            .brotli_decode => BrotliDecoderSetParameter(state, key, value) != 0,
            .zstd_compress => ZSTD_isError(ZSTD_CCtx_setParameter(state, key, @bitCast(value))) == 0,
            .zstd_decompress => ZSTD_isError(ZSTD_DCtx_setParameter(state, key, @bitCast(value))) == 0,
            else => false,
        };
    }

    fn reset(self: *Handle) ?Failure {
        switch (self.mode) {
            .none => return null,
            .brotli_encode, .brotli_decode, .zstd_compress, .zstd_decompress => {
                self.closeState();
                if (self.openState()) return null;
                return .{ .message = "Could not initialize instance", .errno = -1, .code = "ERR_ZLIB_INITIALIZATION_FAILED" };
            },
            .deflate, .gzip, .deflate_raw => self.status = deflateReset(&self.z),
            .inflate, .gunzip, .inflate_raw => self.status = inflateReset(&self.z),
            .unzip => {
                self.status = inflateReset(&self.z);
                self.gzip_id_bytes_read = 0;
            },
        }
        if (self.status != 0) return zlibFailure(self, "Failed to reset stream");
        return self.useDictionary();
    }

    fn work(self: *Handle, flush: c_int, input: []const u8, output: []u8) ?Failure {
        self.flush = flush;
        self.avail_in = input.len;
        self.avail_out = output.len;
        switch (self.mode) {
            .none => return null,
            .brotli_encode, .brotli_decode => return self.workBrotli(input, output),
            .zstd_compress, .zstd_decompress => return self.workZstd(input, output),
            else => {},
        }
        self.z.next_in = input.ptr;
        self.z.avail_in = @intCast(input.len);
        self.z.next_out = output.ptr;
        self.z.avail_out = @intCast(output.len);
        switch (self.mode) {
            .deflate, .gzip, .deflate_raw => self.status = deflate(&self.z, flush),
            .unzip => {
                self.detectContainer(input);
                self.inflateMembers();
            },
            else => self.inflateMembers(),
        }
        self.avail_in = self.z.avail_in;
        self.avail_out = self.z.avail_out;
        return switch (self.status) {
            0, z_buf_error => if (self.z.avail_out != 0 and flush == z_finish) zlibFailure(self, "unexpected end of file") else null,
            z_stream_end => null,
            z_need_dict => zlibFailure(self, if (self.dictionary.len == 0) "Missing dictionary" else "Bad dictionary"),
            else => zlibFailure(self, "Zlib error"),
        };
    }

    /// Only a gzip stream may be followed by another member, so `unzip` settles
    /// which container it has from the first two bytes, however they arrive.
    fn detectContainer(self: *Handle, input: []const u8) void {
        var rest = input;
        if (self.gzip_id_bytes_read == 0) {
            if (rest.len == 0) return;
            if (rest[0] != 0x1f) {
                self.mode = .inflate;
                return;
            }
            self.gzip_id_bytes_read = 1;
            rest = rest[1..];
        }
        if (rest.len == 0) return;
        if (rest[0] == 0x8b) {
            self.gzip_id_bytes_read = 2;
            self.mode = .gunzip;
        } else self.mode = .inflate;
    }

    fn inflateMembers(self: *Handle) void {
        self.inflateOnce();
        // Zero bytes after a member are padding.
        while (self.z.avail_in > 0 and self.mode == .gunzip and self.status == z_stream_end and self.z.next_in.?[0] != 0) {
            _ = self.reset();
            self.status = inflate(&self.z, self.flush);
        }
    }

    fn inflateOnce(self: *Handle) void {
        self.status = inflate(&self.z, self.flush);
        if (self.mode == .inflate_raw or self.status != z_need_dict or self.dictionary.len == 0) return;
        self.status = inflateSetDictionary(&self.z, self.dictionary.ptr, @intCast(self.dictionary.len));
        if (self.status == 0) {
            self.status = inflate(&self.z, self.flush);
        } else if (self.status == z_data_error) {
            // The checksum in the stream names another dictionary.
            self.status = z_need_dict;
        }
    }

    fn workBrotli(self: *Handle, input: []const u8, output: []u8) ?Failure {
        const state = self.state orelse return null;
        var next_in: ?[*]const u8 = input.ptr;
        var next_out: ?[*]u8 = output.ptr;
        if (self.mode == .brotli_encode) {
            const done = BrotliEncoderCompressStream(state, @intCast(self.flush), &self.avail_in, &next_in, &self.avail_out, &next_out, null);
            return if (done != 0) null else .{ .message = "Compression failed", .errno = -1, .code = "ERR_BROTLI_COMPRESSION_FAILED" };
        }
        const needs_more_input = 2;
        return switch (BrotliDecoderDecompressStream(state, &self.avail_in, &next_in, &self.avail_out, &next_out, null)) {
            0 => .{ .message = "Decompression failed", .errno = BrotliDecoderGetErrorCode(state) },
            needs_more_input => if (self.flush == 2)
                .{ .message = "unexpected end of file", .errno = z_buf_error, .code = "Z_BUF_ERROR" }
            else
                null,
            else => null,
        };
    }

    fn workZstd(self: *Handle, input: []const u8, output: []u8) ?Failure {
        const state = self.state orelse return null;
        var in: ZstdBuffer = .{ .ptr = input.ptr, .size = input.len };
        var out: ZstdBuffer = .{ .ptr = output.ptr, .size = output.len };
        self.remaining = if (self.mode == .zstd_compress)
            ZSTD_compressStream2(state, &out, &in, @intCast(self.flush))
        else
            ZSTD_decompressStream(state, &out, &in);
        self.avail_in = in.size - in.pos;
        self.avail_out = out.size - out.pos;
        const code = ZSTD_getErrorCode(self.remaining);
        return if (code == 0) null else .{ .message = ZSTD_getErrorString(code), .errno = @intCast(code) };
    }

    fn close(self: *Handle) void {
        switch (self.mode) {
            .none => {},
            .deflate, .gzip, .deflate_raw => _ = deflateEnd(&self.z),
            .inflate, .gunzip, .inflate_raw, .unzip => _ = inflateEnd(&self.z),
            .brotli_encode, .brotli_decode, .zstd_compress, .zstd_decompress => self.closeState(),
        }
        self.mode = .none;
        allocator.free(self.dictionary);
        self.dictionary = &.{};
    }
};

fn zlibFailure(handle: *const Handle, default: [*:0]const u8) Failure {
    return .{
        .message = handle.z.msg orelse default,
        .errno = handle.status,
        .code = switch (handle.status) {
            0 => "Z_OK",
            1 => "Z_STREAM_END",
            2 => "Z_NEED_DICT",
            -1 => "Z_ERRNO",
            -3 => "Z_DATA_ERROR",
            -4 => "Z_MEM_ERROR",
            -5 => "Z_BUF_ERROR",
            -6 => "Z_VERSION_ERROR",
            else => "Z_STREAM_ERROR",
        },
    };
}

// --- JavaScript bindings ---

/// `JSClassDefinition` in <JavaScriptCore/JSObjectRef.h>.
const ClassDefinition = extern struct {
    version: c_int = 0,
    attributes: c_uint = 0,
    class_name: [*:0]const u8,
    parent_class: ?*anyopaque = null,
    static_values: ?*const anyopaque = null,
    static_functions: ?*const anyopaque = null,
    initialize: ?*const anyopaque = null,
    finalize: ?*const fn (?*types.JSObject) callconv(.c) void = null,
    has_property: ?*const anyopaque = null,
    get_property: ?*const anyopaque = null,
    set_property: ?*const anyopaque = null,
    delete_property: ?*const anyopaque = null,
    get_property_names: ?*const anyopaque = null,
    call_as_function: ?*const anyopaque = null,
    call_as_constructor: ?*const anyopaque = null,
    has_instance: ?*const anyopaque = null,
    convert_to_type: ?*const anyopaque = null,
};
extern "c" fn JSClassCreate(definition: *const ClassDefinition) ?*anyopaque;
extern "c" fn JSObjectGetPrivate(object: ?*types.JSObject) ?*anyopaque;
extern "c" fn JSValueIsObjectOfClass(ctx: ?*types.JSContextRef, value: ?*types.JSValue, class: ?*anyopaque) bool;

var handle_class: std.atomic.Value(?*anyopaque) = .init(null);

fn handleClass() ?*anyopaque {
    if (handle_class.load(.acquire)) |class| return class;
    const created = JSClassCreate(&.{ .class_name = "CompressionHandle", .finalize = finalizeHandle });
    return handle_class.cmpxchgStrong(null, created, .acq_rel, .acquire) orelse created;
}

fn finalizeHandle(object: ?*types.JSObject) callconv(.c) void {
    const handle: *Handle = @ptrCast(@alignCast(JSObjectGetPrivate(object) orelse return));
    handle.close();
    allocator.destroy(handle);
}

const Args = struct {
    ctx: *types.JSContextRef,
    count: usize,
    values: [*c]const ?*types.JSValue,

    fn number(self: Args, comptime T: type, index: usize) T {
        if (index >= self.count) return 0;
        return std.math.lossyCast(T, api.JSValueToNumber(self.ctx, self.values[index], null));
    }

    fn handle(self: Args) ?*Handle {
        if (self.count == 0 or !JSValueIsObjectOfClass(self.ctx, self.values[0], handleClass())) return null;
        return @ptrCast(@alignCast(JSObjectGetPrivate(api.JSValueToObject(self.ctx, self.values[0], null))));
    }

    /// The bytes of a typed array argument, or null for any other value.
    fn bytes(self: Args, index: usize) ?[]u8 {
        if (index >= self.count) return null;
        switch (api.JSValueGetTypedArrayType(self.ctx, self.values[index], null)) {
            .kJSTypedArrayTypeUint8Array, .kJSTypedArrayTypeUint32Array => {},
            else => return null,
        }
        const object = api.JSValueToObject(self.ctx, self.values[index], null) orelse return null;
        const length = api.JSObjectGetTypedArrayByteLength(self.ctx, object, null);
        if (length == 0) return &.{};
        const base: [*]u8 = @ptrCast(api.JSObjectGetTypedArrayBytesPtr(self.ctx, object, null) orelse return null);
        return base[api.JSObjectGetTypedArrayByteOffset(self.ctx, object, null)..][0..length];
    }

    /// Bytes from `offset`, `length` of them, or null when they are not all there.
    fn range(self: Args, index: usize) ?[]u8 {
        const all = self.bytes(index) orelse return null;
        const offset = self.number(usize, index + 1);
        const length = self.number(usize, index + 2);
        if (offset > all.len or length > all.len - offset or length > std.math.maxInt(c_uint)) return null;
        return all[offset..][0..length];
    }
};

fn string(ctx: *types.JSContextRef, text: [*:0]const u8) ?*types.JSValue {
    const value = api.JSStringCreateWithUTF8CString(text);
    defer api.JSStringRelease(value);
    return api.JSValueMakeString(ctx, value);
}

/// null, or [message, errno, code].
fn outcome(ctx: *types.JSContextRef, failure: ?Failure) ?*types.JSValue {
    const failed = failure orelse return api.JSValueMakeNull(ctx);
    const parts = [_]?*types.JSValue{
        string(ctx, failed.message),
        api.JSValueMakeNumber(ctx, @floatFromInt(failed.errno)),
        string(ctx, failed.code),
    };
    return @ptrCast(api.JSObjectMakeArray(ctx, parts.len, &parts, null));
}

const Native = fn (Args) ?*types.JSValue;

fn wrap(comptime native: Native) api.JSObjectCallAsFunctionCallback {
    return struct {
        fn call(ctx: ?*types.JSContextRef, _: ?*types.JSObject, _: ?*types.JSObject, count: usize, values: [*c]const ?*types.JSValue, _: api.ExceptionRef) callconv(.c) ?*types.JSValue {
            const c = ctx orelse return null;
            return native(.{ .ctx = c, .count = count, .values = values }) orelse api.JSValueMakeUndefined(c);
        }
    }.call;
}

/// (mode) => handle
fn createNative(args: Args) ?*types.JSValue {
    const mode = args.number(u8, 0);
    if (mode < 1 or mode > 11) return null;
    const handle = allocator.create(Handle) catch return null;
    handle.* = .{ .mode = @fromBackingInt(mode) };
    const object = api.JSObjectMake(args.ctx, handleClass(), handle) orelse {
        allocator.destroy(handle);
        return null;
    };
    return @ptrCast(object);
}

/// (handle, windowBits, level, memLevel, strategy, dictionary) => outcome
fn initZlibNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    if (args.bytes(5)) |dictionary| handle.dictionary = allocator.dupe(u8, dictionary) catch return null;
    return outcome(args.ctx, handle.initZlib(args.number(c_int, 1), args.number(c_int, 2), args.number(c_int, 3), args.number(c_int, 4)));
}

/// (handle, parameters, pledgedSize) => whether brotli or zstd took them all.
/// 0xffffffff marks a parameter that was not given.
fn initStateNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    if (args.count > 2) handle.pledged_size = args.number(u64, 2);
    const parameters = args.bytes(1) orelse return null;
    if (!handle.openState()) return api.JSValueMakeBoolean(args.ctx, false);
    var key: c_uint = 0;
    while (key < parameters.len / 4) : (key += 1) {
        const value = std.mem.readInt(u32, parameters[key * 4 ..][0..4], @import("builtin").cpu.arch.endian());
        if (value == std.math.maxInt(u32)) continue;
        if (!handle.setStateParam(key, value)) {
            handle.closeState();
            return api.JSValueMakeBoolean(args.ctx, false);
        }
    }
    return api.JSValueMakeBoolean(args.ctx, true);
}

/// (handle, state, flush, in, inOffset, inLength, out, outOffset, outLength)
/// => outcome, or false when a range is outside its buffer. `state` receives
/// the output space and the input left over.
fn workNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    const state = args.bytes(1) orelse return null;
    const no_input = args.count > 3 and api.JSValueIsNull(args.ctx, args.values[3]);
    const input: []const u8 = if (no_input) &.{} else args.range(3) orelse return api.JSValueMakeBoolean(args.ctx, false);
    const output = args.range(6) orelse return api.JSValueMakeBoolean(args.ctx, false);
    if (state.len < 8) return api.JSValueMakeBoolean(args.ctx, false);
    const failure = handle.work(args.number(c_int, 2), input, output);
    const endian = @import("builtin").cpu.arch.endian();
    std.mem.writeInt(u32, state[0..4], @intCast(handle.avail_out), endian);
    std.mem.writeInt(u32, state[4..8], @intCast(handle.avail_in), endian);
    return outcome(args.ctx, failure);
}

/// (handle, level, strategy) => outcome
fn paramsNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    return outcome(args.ctx, handle.setParams(args.number(c_int, 1), args.number(c_int, 2)));
}

/// (handle) => outcome
fn resetNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    return outcome(args.ctx, handle.reset());
}

/// (handle) => whether zstd still expects input to finish the frame
fn pendingNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    return api.JSValueMakeBoolean(args.ctx, handle.remaining != 0);
}

fn closeNative(args: Args) ?*types.JSValue {
    const handle = args.handle() orelse return null;
    handle.close();
    return null;
}

/// (bytes, crc) => crc
fn crc32Native(args: Args) ?*types.JSValue {
    var rest: []const u8 = args.bytes(0) orelse return null;
    var crc: c_ulong = args.number(u32, 1);
    while (rest.len > 0) {
        const step = @min(rest.len, 1 << 30);
        crc = crc32(crc, rest.ptr, @intCast(step));
        rest = rest[step..];
    }
    return api.JSValueMakeNumber(args.ctx, @floatFromInt(crc));
}

fn versionNative(args: Args) ?*types.JSValue {
    return string(args.ctx, zlibVersion());
}

pub fn install(ctx: *types.JSContextRef, global: *types.JSGlobalObject) void {
    callback.registerCallback(ctx, global, "__home_tool_compression_create", wrap(createNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_init_zlib", wrap(initZlibNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_init_state", wrap(initStateNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_work", wrap(workNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_params", wrap(paramsNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_reset", wrap(resetNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_pending", wrap(pendingNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_close", wrap(closeNative));
    callback.registerCallback(ctx, global, "__home_tool_compression_crc32", wrap(crc32Native));
    callback.registerCallback(ctx, global, "__home_tool_compression_version", wrap(versionNative));
}

fn expectRoundTrip(compress: Mode, decompress: Mode, finish: c_int) !void {
    const repeated: [4000][5]u8 = @splat("home ".*);
    const input: []const u8 = std.mem.asBytes(&repeated);
    var packed_bytes: [4096]u8 = undefined;
    var plain: [4000 * 5 + 16]u8 = undefined;
    var lengths: [2]usize = undefined;
    for ([_]Mode{ compress, decompress }, 0..) |mode, step| {
        var handle: Handle = .{ .mode = mode };
        defer handle.close();
        switch (mode) {
            .brotli_encode, .brotli_decode, .zstd_compress, .zstd_decompress => try std.testing.expect(handle.openState()),
            else => try std.testing.expect(handle.initZlib(15, 6, 8, 0) == null),
        }
        const in: []const u8 = if (step == 0) input else packed_bytes[0..lengths[0]];
        const out: []u8 = if (step == 0) &packed_bytes else &plain;
        try std.testing.expect(handle.work(finish, in, out) == null);
        try std.testing.expectEqual(@as(usize, 0), handle.avail_in);
        lengths[step] = out.len - handle.avail_out;
    }
    try std.testing.expectEqualStrings(input, plain[0..lengths[1]]);
}

test "every codec round trips" {
    try expectRoundTrip(.gzip, .gunzip, z_finish);
    try expectRoundTrip(.gzip, .unzip, z_finish);
    try expectRoundTrip(.deflate, .unzip, z_finish);
    try expectRoundTrip(.deflate, .inflate, z_finish);
    try expectRoundTrip(.deflate_raw, .inflate_raw, z_finish);
    try expectRoundTrip(.brotli_encode, .brotli_decode, 2);
    try expectRoundTrip(.zstd_compress, .zstd_decompress, 2);
}

test "damaged input is reported by its own library" {
    var out: [64]u8 = undefined;
    var zlib: Handle = .{ .mode = .gunzip };
    defer zlib.close();
    try std.testing.expect(zlib.initZlib(15, 6, 8, 0) == null);
    try std.testing.expectEqualStrings("incorrect header check", std.mem.span(zlib.work(z_finish, "not gzip", &out).?.message));
    var zstd: Handle = .{ .mode = .zstd_decompress };
    defer zstd.close();
    try std.testing.expect(zstd.openState());
    try std.testing.expectEqual(@as(c_int, 10), zstd.work(2, "not zstd", &out).?.errno);
}
